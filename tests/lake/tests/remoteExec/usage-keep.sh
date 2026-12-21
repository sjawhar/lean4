# Assertions for fixtures driven by usage-cutoff.sh.

remote_status() {
  local want=$1 status=0
  shift
  remote_build "$@" || status=$?
  test_exp "$status" = "$want"
}

hello_only() {
  # The startup hello and any retry probes are allowed, but no action or materialization.
  test_exp "$(fake_methods "$1" | sort -u)" = hello
}

fetch_only() {
  # As hello_only, but fetches of usage records by digest (`materialize` into a temporary file, `Lake.fetchServiceBlob`)
  # are allowed: a keep reads the records that its pack names by the service's digests. Still no action.
  test_exp "$(fake_methods "$1" | grep -vx materialize | sort -u)" = hello
  test_cmd_eq '' run_targets "$1"
}

key_input() {
  usepack_part "$1.usepack" k | "$PYTHON" -c 'import json, sys; print(json.load(sys.stdin)["input"])'
}
