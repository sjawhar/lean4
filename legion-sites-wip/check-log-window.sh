#!/usr/bin/env bash
# MAX_ALLOCS=1 check-log-window.sh LIB [PATTERN...]
#
# For each function of LIB (an arm's libLake_shared.so) whose symbol contains one of the patterns
# (default: settleFast's lambdas, one of which is its admitted act; the lambda's number differs
# between arms), lists every call between each `lean_st_ref_take` and the next `lean_st_ref_put`
# (a call or a tail jump), in address order. A ref's slot is empty between the two, so every
# thread that takes the same ref waits through whatever runs there.
# PASS when at least one listed function takes a ref and every window holds allocation calls only,
# at most MAX_ALLOCS of them (default 1: the cons cell of a push).
lib=$1
shift
if [ "$#" -eq 0 ]; then
  set -- '_StoreReservations_settleFast___lam__'
fi
bad=0
found=0
for pattern in "$@"; do
  syms=$(nm --defined-only "$lib" | awk -v p="$pattern" '$2 ~ /^[Tt]$/ && index($3, p) && $3 !~ /___boxed$/ {print $1 " " $3}')
  if [ -z "$syms" ]; then
    echo "== no symbol containing $pattern"
    bad=1
    continue
  fi
  while read -r start sym; do
    stop=$(nm -n --defined-only "$lib" | awk -v a="$start" '($1 "") > (a "") && $2 ~ /^[TtWw]$/ {print $1; exit}')
    echo "== $sym [0x$start, 0x$stop)"
    objdump -d --no-show-raw-insn --start-address="0x$start" --stop-address="0x$stop" "$lib" |
      awk -v max="${MAX_ALLOCS:-1}" '
        /(call|jmp)[ \t]+[0-9a-f]+ <lean_st_ref_take@plt>/ { if (inwin) bad = 1; inwin = 1; allocs = 0; n++; print "  window " n ": take at " $1; next }
        /(call|jmp)[ \t]+[0-9a-f]+ <lean_st_ref_put@plt>/ { if (inwin) print "    put at " $1; inwin = 0; next }
        inwin && /(call|jmp)[ \t]+[0-9a-f]+ </ {
          target = $0; sub(/.*</, "", target); sub(/>.*/, "", target)
          if ($0 ~ /jmp/ && target !~ /@plt/) next
          ok = target ~ /^lean_alloc_(small_object_core|small|object|ctor_memory)@plt$/
          if (ok && ++allocs > max) { ok = 0; target = target " (allocation " allocs ", over " max ")" }
          print "    " (ok ? "alloc " : "OTHER ") $1 " " target
          if (!ok) bad = 1
        }
        END { if (n == 0) { print "  no take"; exit 2 } print "  windows: " n (bad ? ", FAIL inside" : ", allocations only, at most " max " each"); exit bad }'
    case $? in
      0) found=1 ;;
      1) found=1; bad=1 ;;
    esac
  done <<< "$syms"
done
if [ "$found" -eq 0 ]; then bad=1; fi
echo "verdict: $([ "$bad" -eq 0 ] && echo PASS || echo FAIL)"
exit $bad
