#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/lazy.sh
export LAKE_REMOTE_EXEC_LAZY=1

# The store loses A's held .olean, so B's request makes Lake replay A's action, and that replay meets an
# outage. An eager build would upload its own copy of A, which the outage fails as UNAVAILABLE: the replay
# must take LAKE_REMOTE_EXEC_FALLBACK in the same way (`local` builds A and B here, `fail` refuses B).
failures=0
for fallback in fail local; do
  for code in unavailable timeout; do
    name="replay-$code-$fallback"
    # A background subshell keeps `set -e`, which a subshell tested by `||` loses, and lets every case run.
    (
      # B must miss the action cache before it can discover its missing input.
      export FAKE_CAS="$W/$name-cas"
      fresh_chain "$name" T.A
      a=$(remote_digest "$W/$name" T.A olean)
      held_only "$W/$name" T.A
      test_cmd rm -- "$FAKE_CAS/${a%%/*}"
      export LAKE_REMOTE_EXEC_FALLBACK=$fallback
      if [ "$code" = unavailable ]; then
        export FAKE_UNAVAILABLE_TARGET=T.A
      else
        export FAKE_TIMEOUT_TARGET=T.A
      fi
      if [ "$fallback" = fail ]; then
        remote_status 75 "$name-read" "$W/$name" T.B
        test_cmd "$PYTHON" "$REMOTE_FIXTURES/lines_check.py" "$W/$name-read.jsonl" --modules T.A,T.B \
          --expect 'T.A:result=local-cache' --expect 'T.B:result=error,code=UNAVAILABLE'
        # Under `fail` the job sends its request once more after a new hello found the service (`remoteFailAttempts`).
        test_cmd_eq $'T.B\nT.A!\nT.B\nT.A!' module_runs "$name-read"
      else
        remote_status 0 "$name-read" "$W/$name" T.B
        test_cmd_eq $'local T.A\nlocal T.B' remote_results "$name-read"
        match_text '0 cached (0 from manifest), 0 executed, 2 local;' "$W/$name-read.out"
        test_exp -f "$W/$name/$OUT/A.olean"
        test_exp -f "$W/$name/$OUT/B.olean"
        test_cmd_eq $'T.B\nT.A!\nT.A!' module_runs "$name-read"
      fi
    ) &
    wait "$!" || failures=$((failures + 1))
  done
done
test_exp "$failures" = 0
