#!/usr/bin/env bash
# Lake's own usage-store defaults (`Lake.remoteCacheSettings`): with `LAKE_REMOTE_CACHE` and `LAKE_CONFIG` unset and
# both `lake-usage.toml` and `storage-token.sh` regular files in the build service's settings directory, Lake takes the
# remote cache `lake-usage`, that configuration and that token command (unless `LAKE_CACHE_TOKEN_CMD` is set); else
# today's values. `Defaults.lean` runs `Lake.Env.compute` with the directory pointed at `work/settings` (its test-only
# `settingsDir`), under the environment each row sets, and prints the three values.
source ../common.sh
here=$(pwd)
work=$here/work
rm -rf "$work"
mkdir -p "$work/settings" "$work/home"
fails=0
fail() { echo "FAIL: $*"; fails=$((fails + 1)); }
ok() { echo "EXPECT ok: $*"; }
dir=$work/settings
config=$dir/lake-usage.toml
token=$dir/storage-token.sh
home_config=$work/home/.lake/config.toml

# settings ROW [VAR=VALUE...]: the three values, with LAKE_REMOTE_CACHE, LAKE_CONFIG and LAKE_CACHE_TOKEN_CMD unset
# but for the given ones, and HOME at `work/home`
settings() {
  local row=$1
  shift
  "$LAKE" env env -u LAKE_REMOTE_CACHE -u LAKE_CONFIG -u LAKE_CACHE_TOKEN_CMD HOME="$work/home" "$@" \
    lean --run Defaults.lean "$dir" > "$work/$row.out" 2>&1 || true
  cat "$work/$row.out"
}
expect() {
  local row=$1 want=$2 got
  got=$(cat "$work/$row.out")
  if [ "$got" = "$want" ]; then ok "$row: $got"; else fail "$row: '$got', not '$want'"; fi
}
none="remoteCache=- lakeConfig=$home_config tokenCmd=-"
defaults="remoteCache=lake-usage lakeConfig=$config tokenCmd=$token"

# Control: no settings files, no variables: today's values (the user's configuration, no service, no token)
settings no-files > /dev/null
expect no-files "$none"

# One file only: none of the defaults (control of the next row: either file alone does not turn them on)
printf '[[cache.service]]\nname = "lake-usage"\nkind = "s3"\n' > "$config"
settings config-only > /dev/null
expect config-only "$none"
rm "$config"
printf '#!/bin/sh\necho token\n' > "$token"
settings token-only > /dev/null
expect token-only "$none"

# Both files regular: the three defaults
printf '[[cache.service]]\nname = "lake-usage"\nkind = "s3"\n' > "$config"
settings both > /dev/null
expect both "$defaults"

# A file that is not a regular file: a directory named lake-usage.toml turns the defaults off
mv "$config" "$work/config.saved"
mkdir "$config"
settings config-dir > /dev/null
expect config-dir "$none"
rmdir "$config"
mv "$work/config.saved" "$config"

# A caller's LAKE_REMOTE_CACHE or LAKE_CONFIG: none of the defaults
settings remote-set LAKE_REMOTE_CACHE=mine > /dev/null
expect remote-set "remoteCache=mine lakeConfig=$home_config tokenCmd=-"
settings config-set LAKE_CONFIG="$work/mine.toml" > /dev/null
expect config-set "remoteCache=- lakeConfig=$work/mine.toml tokenCmd=-"
# An empty LAKE_CONFIG is set (it names no configuration file, as before): none of the defaults
settings config-empty LAKE_CONFIG= > /dev/null
expect config-empty "remoteCache=- lakeConfig= tokenCmd=-"
# A blank LAKE_REMOTE_CACHE is unset (as before): the defaults
settings remote-blank "LAKE_REMOTE_CACHE= " > /dev/null
expect remote-blank "$defaults"
# LAKE_CONFIG naming the default configuration itself, as a Lake process with the defaults passes it on: the defaults
settings config-default LAKE_CONFIG="$config" > /dev/null
expect config-default "$defaults"

# A caller's LAKE_CACHE_TOKEN_CMD is kept; a blank one is unset (as before)
settings token-set "LAKE_CACHE_TOKEN_CMD=echo mine" > /dev/null
expect token-set "remoteCache=lake-usage lakeConfig=$config tokenCmd=echo mine"
settings token-blank "LAKE_CACHE_TOKEN_CMD= " > /dev/null
expect token-blank "$defaults"

if [ $fails -gt 0 ]; then
  echo "$fails checks failed"
  exit 1
fi
echo "Lake's usage-store defaults hold"
