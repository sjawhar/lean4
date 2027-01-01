# The `lost` group of test.sh, which sources it: the daemon's last answer to a `run` whose inputs the service kept
# losing, rows LW, LL, LF and UW, UL, UF, one for each fallback. Lake says in `hello` that it reads the code
# `LOST_INPUTS` (`acceptsLostInputs`), and the daemon answers so only such a Lake; any other Lake gets `UNAVAILABLE`
# for the same loss. The service answered, so a `LOST_INPUTS` answer leaves the service in use for every other job, and
# only the job of the lost request takes the fallback: `wait` sends the request again at once, with no probe (LW);
# `local` builds that module here, while its importers still go to the service (LL); `fail` fails that module alone,
# with exit code 75 and the line's state `ok` (LF). The rows UW, UL and UF give the `UNAVAILABLE` answer that a Lake
# without the key gets, and check only that the build recovers as it did before the daemon had the code: `wait` waits
# for the service and sends the request again (UW), `local` builds the module here (UL), `fail` exits with code 75 (UF).
# In each row the fake answers Rx.B's `run` so (FAKE_ERROR_TARGET), once in the rows where Lake sends it again.

export LAKE_REMOTE_EXEC=grpc://fake:1
unset LAKE_REMOTE_EXEC_TIMEOUT LAKE_ARTIFACT_CACHE LAKE_RESTORE_ARTIFACTS FAKE_ERROR_TARGET FAKE_ERROR_ONCE

# lost_build ROW ARGS...: `lake build ARGS...` in the row's directory, stopped after 300 s; its output in
# $GW/ROW.out, and RC its exit code (124 when it had not ended by then)
lost_build() {
  local out="$GW/$1.out"; shift
  echo '$' lake build "$@"
  RC=0; timeout 300 "$LAKE" build "$@" > "$out" 2>&1 || RC=$?
  cat "$out"; echo "Lake exited with code $RC"
}
# lost_check ROW PYTHON: runs the checks PYTHON on the fake's log, with `es` its entries, `hellos` its `hello`
# requests, `runs_of(t)` the `run` requests of target `t`, and `need(cond, what)`
lost_check() {
  test_cmd "$PYTHON" -c 'import json, os, sys
es = [json.loads(l) for l in open(os.environ["FAKE_LOG"]) if l.strip()] if os.path.exists(os.environ["FAKE_LOG"]) else []
hellos = [e for e in es if e.get("method") == "hello"]
def runs_of(t): return [e for e in es if e.get("method") == "run" and e["params"].get("target") == t]
failed = []
def need(cond, what):
    print(("ok: " if cond else "FAILED: ") + what)
    if not cond: failed.append(what)
'"$1"'
if failed:
    for e in es: print("  " + json.dumps(e, sort_keys=True)[:240])
sys.exit(1 if failed else 0)'
}
# Every `hello` of the build says that this Lake reads `LOST_INPUTS`
DECLARES='need(hellos and all(h["params"].get("acceptsLostInputs") is True for h in hellos),
     "each of the %d hello requests has acceptsLostInputs: true" % len(hellos))'

# LW: under `wait`, Rx.B's first `run` answers LOST_INPUTS. Lake sends it again at once: no probe, so the build says
# `hello` only twice (its decision and its connection), and nothing waits for the service. Every module comes from
# the service, the line says `ok`, and the one restart counts as a retry.
row_LW() (
  enter LW; logs LW
  FAKE_ERROR_TARGET=Rx.B:LOST_INPUTS FAKE_ERROR_ONCE=1 LAKE_REMOTE_EXEC_FALLBACK=wait lost_build LW Rx
  test_exp "$RC" = 0
  test_cmd grep -xF "lake: remote: ok; 0 cached (0 from manifest), 5 executed, 0 local; other actions: 0 cached, 0 executed, 0 local" "$GW/LW.out"
  test_cmd grep -xF "lake: retries: 1" "$GW/LW.out"
  no_match_text "waiting for the build service" "$GW/LW.out"
  lost_check "$DECLARES"'
need(len(runs_of("Rx.B")) == 2, "Rx.B was sent twice: %d" % len(runs_of("Rx.B")))
need(len(hellos) == 2, "two hello requests (no probe): %d" % len(hellos))'
  check_lines "$LAKE_REMOTE_EXEC_LOG" --modules Rx,Rx.A,Rx.B,Rx.C,Rx.M --expect '*:kind=lean,result=executed,exitCode=0'
)

# LL: under `local`, Rx.B's first `run` answers LOST_INPUTS. Rx.B compiles here, and the service stays in use: no
# re-probe timer starts (two `hello` requests in all), Rx.C and Rx, which import Rx.B, are sent to the service, and
# the line says `ok` with the one module that compiled here.
row_LL() (
  enter LL; logs LL
  FAKE_ERROR_TARGET=Rx.B:LOST_INPUTS FAKE_ERROR_ONCE=1 LAKE_REMOTE_EXEC_FALLBACK=local lost_build LL Rx
  test_exp "$RC" = 0
  match_pat "^lake: remote: ok; 0 cached \(0 from manifest\), [0-9]+ executed, 1 local;" "$GW/LL.out"
  test_exp -e .lake/build/lib/lean/Rx/B.olean
  lost_check "$DECLARES"'
need(len(hellos) == 2, "two hello requests (no re-probe timer): %d" % len(hellos))
need(runs_of("Rx.C") and runs_of("Rx"), "Rx.C and Rx were sent to the service")'
  check_lines "$LAKE_REMOTE_EXEC_LOG" --modules Rx,Rx.A,Rx.B,Rx.C,Rx.M \
    --expect 'Rx.B:kind=lean,result=local,exitCode=0' --expect 'Rx|Rx.A|Rx.C|Rx.M:result=executed,exitCode=0'
)

# LF: under `fail`, every `run` of Rx.B answers LOST_INPUTS. Rx.B fails with that code after one request, and no new
# `hello` asks whether the service answers; Rx.A and Rx.M come from the service. Lake exits with code 75, and the line
# says `ok`.
row_LF() (
  enter LF; logs LF
  FAKE_ERROR_TARGET=Rx.B:LOST_INPUTS LAKE_REMOTE_EXEC_FALLBACK=fail lost_build LF Rx
  test_exp "$RC" = 75
  match_text "the build service's run of Rx.B failed: Rx.B: the service answered LOST_INPUTS" "$GW/LF.out"
  test_cmd grep -xF "lake: remote: ok; 0 cached (0 from manifest), 2 executed, 0 local; other actions: 0 cached, 0 executed, 0 local" "$GW/LF.out"
  test_cmd grep -xF "lake: retries: 0" "$GW/LF.out"
  test_exp ! -e .lake/build/lib/lean/Rx/B.olean
  lost_check "$DECLARES"'
need(len(runs_of("Rx.B")) == 1, "Rx.B was sent once: %d" % len(runs_of("Rx.B")))
need(len(hellos) == 2, "two hello requests (no new hello): %d" % len(hellos))'
  check_lines "$LAKE_REMOTE_EXEC_LOG" --modules Rx,Rx.A,Rx.B,Rx.C,Rx.M --expect 'Rx.A|Rx.M:result=executed' \
    --expect 'Rx.B:result=error,code=LOST_INPUTS' --expect 'Rx.C|Rx:result=import-failed,rest=null'
)

# UW: under `wait`, Rx.B's first `run` answers UNAVAILABLE. Lake waits for the service, which a probe finds, and
# sends Rx.B again; the build succeeds and compiles nothing here.
row_UW() (
  enter UW; logs UW
  FAKE_ERROR_TARGET=Rx.B:UNAVAILABLE FAKE_ERROR_ONCE=1 LAKE_REMOTE_EXEC_FALLBACK=wait lost_build UW Rx
  test_exp "$RC" = 0
  match_pat "^lake: remote: ok; 0 cached \(0 from manifest\), [0-9]+ executed, 0 local;" "$GW/UW.out"
  test_exp -e .lake/build/lib/lean/Rx/B.olean
  lost_check '
need(len(runs_of("Rx.B")) == 2, "Rx.B was sent twice: %d" % len(runs_of("Rx.B")))
need(len(hellos) >= 3, "a probe said hello: %d hello requests" % len(hellos))'
)

# UL: under `local`, every `run` of Rx.B answers UNAVAILABLE. Rx.B compiles here, and the build succeeds.
row_UL() (
  enter UL; logs UL
  FAKE_ERROR_TARGET=Rx.B:UNAVAILABLE LAKE_REMOTE_EXEC_FALLBACK=local lost_build UL Rx
  test_exp "$RC" = 0
  test_exp -e .lake/build/lib/lean/Rx/B.olean
  check_lines "$LAKE_REMOTE_EXEC_LOG" --modules Rx,Rx.A,Rx.B,Rx.C,Rx.M --expect 'Rx.B:kind=lean,result=local,exitCode=0'
)

# UF: under `fail`, every `run` of Rx.B answers UNAVAILABLE. Rx.B fails, and Lake exits with code 75.
row_UF() (
  enter UF; logs UF
  FAKE_ERROR_TARGET=Rx.B:UNAVAILABLE LAKE_REMOTE_EXEC_FALLBACK=fail lost_build UF Rx
  test_exp "$RC" = 75
  match_text "the build service's run of Rx.B failed: Rx.B: the service answered UNAVAILABLE" "$GW/UF.out"
  test_exp ! -e .lake/build/lib/lean/Rx/B.olean
)

run_rows LW LL LF UW UL UF
