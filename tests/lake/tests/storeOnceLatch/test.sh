#!/usr/bin/env bash
source ../common.sh
export LEAN_ABORT_ON_PANIC=1 LAKE_RESIDENT=0
set +e

rm -rf work
copy_to_work lakefile.lean module alias started edges cross check.py

cases=(oneCreation-facet oneCreation-target failShared-facet failShared-target
       differentKeys-facet differentKeys-target joinReturns-facet joinReturns-target
       syncBoundary-overlap syncBoundary-noOverlap replacedElabArts-input
       replacedElabArts-importInfo replacedMetaDeps cycleAfterCreation
       aliasedJobForced forwardedHit
       forwardedStarted-failedJob forwardedStarted-failedMap
       forwardedStarted-finishedJob forwardedStarted-finishedMap
       startedWorkEdge-failed startedWorkEdge-finished
       rawTaskJoin-inside rawTaskJoin-after rawTaskJoin-afterJobM rawTaskJoin-byHand fallbackEnds
       boundWorkJoin snapshotFinished snapshotFinishedHeld snapshotUnfinished snapshotUnfinishedReordered snapshotHeldDetached
       snapshotThroughMap snapshotThroughZip snapshotThroughCollection snapshotThroughPureMap snapshotThroughBind
       snapshotForwarded snapshotRegistered siblingEndedJoin siblingAwaitingJoin
       handedOnByBind handedOnByZip handedOnByCollection handedOnTwice laterHold laterHoldChain
       laterHoldChain-three innerCombineHold handedOnAcrossKeys-storedFirst
       handedOnAcrossKeys-joinFirst handedOnAcrossKeys-joinDuringCreation
       handedOnAcrossKeys-joinDuringCreation-chain handedOnAcrossKeys-joinDuringCreation-chainRevived
       handedOnAcrossKeys-holdWhileRunning handedOnAcrossKeys-holdWhileRunning-joiningKey
       handedOnAcrossKeys-outerKey handedOnAcrossKeys-holderChain handedOnAcrossKeys-zipHolder
       handedOnAcrossKeys-secondHolder handedOnAcrossKeys-chainCycle
       handedOnAcrossKeys-fetchesEndedKey handedOnAcrossKeys-fetchesEndedChain
       handedOnAcrossKeys-storeHitHolder
       tokenlessJob forwardedJoinedJob detachedEdgeEnds rawWorkEdge fallbackSnapshot leaseOwnerCreationEdge
       internalRunnerEndedJoin-async internalRunnerEndedJoin-mapM internalRunnerEndedJoin-bindM
       internalRunnerEndedJoin-sync internalRunnerEndedJoin-ensureJob
       internalRunnerEndedJoin-runFetchM internalRunnerEndedJoin-runJobM internalRunnerEndedJoin-runSpawnM
       outerEndedKey handedOffJoin rawEscapedWait awaitedInBody
       publicationCycle sameRecordEdgeRevival concurrentPublicRevival
       holderFailurePrecedence noJoinWaitCycle crossBuildRetainedJob rejectedInnerRollback)
failed=0
selected=0

finish_case() {
  if [ -f "$STORE_ONCE_GATE_DIR/events.log" ]; then
    cat "$STORE_ONCE_GATE_DIR/events.log" >>"$log"
  fi
  cat "$log"
  if ! python3 check.py "$name" "$rc" "$log" "$@"; then failed=1; fi
}

for name in "${cases[@]}"; do
  if [ "${STORE_ONCE_CASES+x}" = x ]; then
    case " ${STORE_ONCE_CASES//,/ } " in
      *" $name "*|*" ${name%%-*} "*) ;;
      *) continue ;;
    esac
  fi
  selected=$((selected + 1))
  log="produced.$name.log"
  export STORE_ONCE_GATE_DIR="$PWD/$name"
  rm -rf "$STORE_ONCE_GATE_DIR"
  mkdir -p "$STORE_ONCE_GATE_DIR"
  case "$name" in
    aliasedJobForced|forwardedHit)
      timeout 120 "$LAKE" -d alias build "$name" >"$log" 2>&1
      rc=$?
      finish_case
      ;;
    crossBuildRetainedJob)
      timeout 120 "$LAKE" -d cross script run crossBuildRetainedJob >"$log" 2>&1
      rc=$?
      finish_case
      ;;
    noJoinWaitCycle)
      env LATCH_CASE="$name" "$LAKE" -d edges build run >"$log" 2>&1 &
      pid=$!
      ready=0
      for _ in $(seq 1 300); do
        if [ -f "$STORE_ONCE_GATE_DIR/wait-cycle-ready" ]; then
          ready=1
          break
        fi
        if ! kill -0 "$pid" 2>/dev/null; then
          break
        fi
        sleep 0.1
      done
      if [ "$ready" = 1 ]; then
        sleep 1
        if kill -0 "$pid" 2>/dev/null; then
          echo "watchdog: confirmed permitted no-join wait cycle; terminating subprocess" >>"$STORE_ONCE_GATE_DIR/events.log"
          kill -TERM "$pid" 2>/dev/null || true
          for _ in $(seq 1 30); do
            kill -0 "$pid" 2>/dev/null || break
            sleep 0.1
          done
          kill -KILL "$pid" 2>/dev/null || true
          wait "$pid" 2>/dev/null || true
          rc=0
        else
          wait "$pid"
          rc=$?
          echo "watchdog: subprocess exited prematurely after wait-cycle-ready with rc=$rc" >>"$STORE_ONCE_GATE_DIR/events.log"
        fi
      else
        if kill -0 "$pid" 2>/dev/null; then
          kill -KILL "$pid" 2>/dev/null || true
          wait "$pid" 2>/dev/null || true
          rc=124
        else
          wait "$pid"
          rc=$?
        fi
      fi
      finish_case
      ;;
    snapshotFinished|snapshotFinishedHeld|snapshotUnfinished|snapshotUnfinishedReordered|snapshotHeldDetached|snapshotThroughBind|handedOn*|laterHold*|innerCombineHold|tokenlessJob|forwardedJoinedJob|detachedEdgeEnds|rawWorkEdge|fallbackSnapshot|leaseOwnerCreationEdge|internalRunnerEndedJoin-*|outerEndedKey|handedOffJoin|rawEscapedWait|awaitedInBody|publicationCycle|sameRecordEdgeRevival|concurrentPublicRevival|holderFailurePrecedence|rejectedInnerRollback)
      timeout 120 env LATCH_CASE="$name" "$LAKE" -d edges build run >"$log" 2>&1
      rc=$?
      finish_case
      ;;
    forwardedStarted-*|startedWorkEdge-*|rawTaskJoin-*|fallbackEnds|boundWorkJoin|snapshot*|sibling*)
      timeout 120 env LATCH_CASE="$name" "$LAKE" -d started build run >"$log" 2>&1
      rc=$?
      finish_case
      ;;
    replacedElabArts-*|replacedMetaDeps)
      seed_log="produced.$name.seed.log"
      timeout 120 env LATCH_MODULE=seed "$LAKE" -d module build +T:olean >"$seed_log" 2>&1
      seed_rc=$?
      cat "$seed_log"
      if [ "$seed_rc" != 0 ]; then
        cp "$seed_log" "$log"
        rc=$seed_rc
      else
        case "$name" in
          replacedElabArts-input) variant=elab-input ;;
          replacedElabArts-importInfo) variant=elab-importInfo ;;
          replacedMetaDeps) variant=meta ;;
        esac
        timeout 120 env LATCH_MODULE="$variant" "$LAKE" -d module build run >"$log" 2>&1
        rc=$?
      fi
      finish_case "$seed_rc" "$seed_log"
      ;;
    syncBoundary-*)
      overlap=1
      [ "$name" = syncBoundary-noOverlap ] && overlap=0
      timeout 120 env -u LEAN_ABORT_ON_PANIC LATCH_CASE=syncBoundary LATCH_FORM=facet \
        LATCH_OVERLAP="$overlap" "$LAKE" build run >"$log" 2>&1
      rc=$?
      finish_case
      ;;
    *)
      case_name=${name%%-*}
      form=facet
      [[ "$name" = *-target ]] && form=target
      timeout 120 env LATCH_CASE="$case_name" LATCH_FORM="$form" "$LAKE" build run >"$log" 2>&1
      rc=$?
      finish_case
      ;;
  esac
done
if [ "$selected" = 0 ]; then
  echo "case selection: fail keys=-"
  echo "STORE_ONCE_CASES selected no known storeOnceLatch case"
  failed=1
fi
exit "$failed"
