#!/usr/bin/env bash
# wrap-lean.sh TOOLCHAIN: renames TOOLCHAIN/bin/lean (a hard link) to lean.real and puts a wrapper in its place that
# appends its arguments to $STORE_RACE_LEAN_LOG when that is set. Renames only this toolchain's directory entries.
set -euo pipefail
B=$1/bin
[ -e "$B/lean.real" ] || mv "$B/lean" "$B/lean.real"
rm -f "$B/lean"
cat > "$B/lean" <<'EOF'
#!/bin/sh
if [ -n "$STORE_RACE_LEAN_LOG" ]; then printf '%s\n' "$*" >> "$STORE_RACE_LEAN_LOG"; fi
exec "${0%/*}/lean.real" "$@"
EOF
chmod +x "$B/lean"
"$B/lean" --githash
