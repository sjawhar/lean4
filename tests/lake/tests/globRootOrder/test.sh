#!/usr/bin/env bash
source ../common.sh

./clean.sh

# A library's roots are the modules its globs select, and its modules are the roots plus their
# local imports, walked in order. That walk is the object order of the library's static and
# shared libraries, so it is in their bytes and in their input traces. `Lean.forEachModuleInDir`
# lists a directory in the order the filesystem gives (on tmpfs, newest first; on ext4, the order
# of each volume's directory hash), so a submodule glob must not give its modules in that order.
#
# The project has two libraries:
# - `Order` globs `Order.*`: its modules must come in the order of their name components, the
#   same on every filesystem and for every order in which the files were made;
# - `Hand` lists its roots by hand, not in name order: they must keep the order they are written in.
#
# The test builds the project twice at one path, with the same files made in opposite orders,
# and requires, for each library, the same objects in the same order, the same library bytes and
# the same input trace both times. It also requires the orders themselves, because a filesystem
# that lists both layouts alike (ext4 lists by name hash) cannot show the first requirement
# failing. Without the sort, the name order of `Order` comes out only by chance on such a
# filesystem (for at most 1 in 10! orders of the ten top-level files), and never on one that
# lists by name: there `Sub/` comes before `Sub.lean`, so `Order.Sub.Kilo` comes before
# `Order.Sub`.
#
# Service mode (`LAKE_REMOTE_EXEC`) can sort every root, hand-listed ones included, so the test
# runs in local mode. With the artifact cache on, the response files name cached objects by hash
# instead of by module, so the test turns it off.
unset LAKE_REMOTE_EXEC
export LAKE_ARTIFACT_CACHE=0

mods=(Alpha Bravo Charlie Delta Echo Foxtrot Golf Hotel India Juliet)
order_mods=(Order Order.Alpha Order.Bravo Order.Charlie Order.Delta Order.Echo Order.Foxtrot
  Order.Golf Order.Hotel Order.India Order.Juliet Order.Sub Order.Sub.Kilo Order.Sub.Lima)
hand_mods=(Hand.Zulu Hand.Alpha Hand.Mike)

# make_layout asc|desc: the project in work/proj. The top-level entries of Order/ are made in
# the order of `mods` then Sub/ and Sub.lean (asc), or in the reverse order (desc); Hand's files
# in the order Alpha, Mike, Zulu (asc) or the reverse (desc).
make_layout() {
  rm -rf work/proj
  mkdir -p work/proj/Order work/proj/Hand
  cat > work/proj/lakefile.toml <<'EOF'
name = "order"

[[lean_lib]]
name = "Order"
libName = "Order"
globs = ["Order.*"]

[[lean_lib]]
name = "Hand"
libName = "Hand"
roots = ["Hand.Zulu", "Hand.Alpha", "Hand.Mike"]
EOF
  echo 'def order : Nat := 0' > work/proj/Order.lean
  local entries=("${mods[@]}" Sub/ Sub) hand=(Alpha Mike Zulu) i
  if [ "$1" = desc ]; then
    local rev=()
    for ((i = ${#entries[@]} - 1; i >= 0; i--)); do rev+=("${entries[i]}"); done
    entries=("${rev[@]}")
    hand=(Zulu Mike Alpha)
  fi
  for e in "${entries[@]}"; do
    case $e in
      Sub/) mkdir work/proj/Order/Sub
            echo 'def kilo : Nat := 11' > work/proj/Order/Sub/Kilo.lean
            echo 'def lima : Nat := 12' > work/proj/Order/Sub/Lima.lean ;;
      *) echo "def value$e : Nat := ${#e}" > "work/proj/Order/$e.lean" ;;
    esac
  done
  for e in "${hand[@]}"; do
    echo "def value$e : Nat := ${#e}" > "work/proj/Hand/$e.lean"
  done
}

# build_layout NAME: builds both libraries' static and shared libraries and keeps, under
# work/NAME.*, the listing of Order/, the object order of each library's response files (as
# module names), the libraries' digests and each shared library's input hash.
build_layout() {
  local name=$1 lib=work/proj/.lake/build/lib l a so a_digest so_digest
  ls -U work/proj/Order > "work/$name.listing"
  test_run -d work/proj build Order:static Order:shared Hand:static Hand:shared
  for l in Order Hand; do
    a=$lib/$LIB_PREFIX$l.a so=$lib/$LIB_PREFIX$l.$SHARED_LIB_EXT
    test_exp -f "$a.rsp"
    test_exp -f "$so.rsp"
    # A response file escapes each `\` of a Windows path as `\\`.
    sed -e 's|\\\\|/|g' "$a.rsp" "$so.rsp" | grep -o "ir/$l[^\"]*\.o[^\"]*" |
      sed -e 's|^ir/||' -e 's|\.c\.o.*$||' -e 's|/|.|g' > "work/$name.$l.order"
    a_digest=$(sha256_of "$a")
    so_digest=$(sha256_of "$so")
    test_exp -n "$a_digest" -a -n "$so_digest"
    echo "$a_digest $so_digest" > "work/$name.$l.digests"
    grep -o '"depHash": *"[^"]*"' "$so.trace" > "work/$name.$l.dephash"
    echo "# $name: $l objects in order: $(tr '\n' ' ' < "work/$name.$l.order")"
  done
  echo "# $name: Order/ lists as: $(tr '\n' ' ' < "work/$name.listing")"
}

make_layout asc
build_layout asc
make_layout desc
build_layout desc

if cmp -s work/asc.listing work/desc.listing; then
  echo "# this filesystem lists both layouts alike; only the order checks below can fail here"
else
  echo "# this filesystem lists the two layouts differently"
fi
printf '%s\n' "${order_mods[@]}" "${order_mods[@]}" > work/expected.Order.order
printf '%s\n' "${hand_mods[@]}" "${hand_mods[@]}" > work/expected.Hand.order
for l in Order Hand; do
  test_cmd diff -u "work/asc.$l.order" "work/desc.$l.order"
  test_cmd diff -u "work/expected.$l.order" "work/asc.$l.order"
  test_cmd diff -u "work/asc.$l.digests" "work/desc.$l.digests"
  test_cmd diff -u "work/asc.$l.dephash" "work/desc.$l.dephash"
done

./clean.sh
