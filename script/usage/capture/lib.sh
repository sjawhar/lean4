# lib.sh: what submit.sh and kernel_facts_submit.sh share (README.md). Sourced; the caller sets HERE, BUCKET, IN,
# source_from and die().
KF_IN=in/linux/LINUX-2693/kernel-facts
KF_OUT=out/linux/LINUX-2693/kernel-facts

gs() { echo "gs://$BUCKET/$1"; }
exists() { gcloud storage objects describe "$(gs "$1")" --format='value(name)' > /dev/null 2>&1; }
describe() { gcloud storage objects describe "$(gs "$1")" --format="value($2)"; }

# The sources: flat `git archive` trees as tar.zst under in/
github_archive() {  # SHA OBJECT: the GitHub tarball of SHA, its top directory stripped, stored as OBJECT
  # streamed through this machine and stored under a name of its own first: a failed stream leaves no OBJECT behind.
  # A long path is a pax `path` record, which tarfile writes over a member's new name: the records go with the prefix.
  local partial=$2.partial.$$
  if agent-secrets GITHUB_READ --target theorem-labs/machcsl-riscv \
    --reason "LINUX-2693 usage capture: the source archive of machcsl-riscv $1" -- \
    sh -c 'curl -fsSL -H "Authorization: Bearer $GITHUB_READ" "https://api.github.com/repos/theorem-labs/machcsl-riscv/tarball/$1"' \
    - "$1" |
    python3 -c 'import sys, tarfile
src = tarfile.open(fileobj=sys.stdin.buffer, mode="r|gz")
dst = tarfile.open(fileobj=sys.stdout.buffer, mode="w|", format=tarfile.PAX_FORMAT)
for m in src:
    top, sep, rest = m.name.partition("/")
    if not sep or not rest:
        continue
    m.name = rest
    m.pax_headers.pop("path", None)
    if m.islnk():
        m.linkname = m.linkname.partition("/")[2]
        m.pax_headers.pop("linkpath", None)
    dst.addfile(m, src.extractfile(m) if m.isfile() else None)
dst.close()' | zstd -q -T0 -3 | gcloud storage cp -q - "$(gs "$partial")"; then
    gcloud storage mv -q "$(gs "$partial")" "$(gs "$2")"
  else
    gcloud storage rm -q "$(gs "$partial")" 2> /dev/null
    return 1
  fi
}
src_obj() {  # SHA: the object of SHA's source archive under in/, stored first when missing
  local mine=$IN/src/src-$1.tar.zst
  [ "$source_from" = github ] && mine=$IN/src/src-$1.github.tar.zst
  if ! exists "$mine"; then
    if [ "$source_from" = store ] && exists "in/linux/LINUX-4034/src/src-$1.tar.zst"; then
      gcloud storage cp -q "$(gs "in/linux/LINUX-4034/src/src-$1.tar.zst")" "$(gs "$mine")" >&2
    else
      github_archive "$1" "$mine" >&2 || die "cannot store the GitHub tarball of $1"
    fi
  fi
  echo "$mine"
}

# KernelFacts without the build service (kernel_facts.py)
kf_key() {  # SOURCE_OBJECT DIR: DIR/digest, the commit's kernel-input digest, and DIR/pin.json, its tools/ut/BUCK pin,
  # read from the files of the source archive that the digest reads (two passes over the archive's stream)
  local mode
  mkdir -p "$2"
  for mode in programs inputs; do
    gcloud storage cat "$(gs "$1")" | zstd -dc -q | python3 -IB "$HERE/kernel_facts.py" subset "$2" "$mode" 2> /dev/null ||
      die "cannot read the KernelFacts inputs of $1 ($mode)"
  done
  python3 -IB "$HERE/kernel_facts.py" digest "$2" > "$2/digest" || die "$1: no kernel-input digest"
  python3 -IB "$HERE/kernel_facts.py" pin "$2" > "$2/pin.json" || die "$1: tools/ut/BUCK gives no KernelFacts pin"
}
kf_package() {  # DIGEST: `OBJECT GENERATION SHA256` of the package under in/ for DIGEST, copied there first from a
  # producer Job's outputs whose manifest says ok; nothing (exit 1) when no producer made one
  local obj=$KF_IN/$1/kernel-facts.tar m sha url
  if ! exists "$obj"; then
    for m in $(gcloud storage ls "$(gs "$KF_OUT/$1/*/manifest.json")" 2> /dev/null); do
      sha=$(gcloud storage cat "$m" | python3 -c 'import json, sys
m = json.load(sys.stdin)
print(m["package_sha256"] if m.get("status") == "ok" else "")')
      [ -n "$sha" ] || continue
      url=${m%/manifest.json}/kernel-facts.tar
      gcloud storage cp -q "$url" "$(gs "$obj.partial.$$")" &&
        [ "$(gcloud storage cat "$(gs "$obj.partial.$$")" | sha256sum | cut -c1-64)" = "$sha" ] &&
        gcloud storage mv -q "$(gs "$obj.partial.$$")" "$(gs "$obj")" && break
      gcloud storage rm -q "$(gs "$obj.partial.$$")" 2> /dev/null
    done
  fi
  exists "$obj" || return 1
  echo "$obj $(describe "$obj" generation) $(gcloud storage cat "$(gs "$obj")" | sha256sum | cut -c1-64)"
}
