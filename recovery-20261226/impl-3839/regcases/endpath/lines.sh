#!/bin/bash
# Usage: lines.sh <log>: the deciding lines of a storeOnceModel log.
log=$1
grep -aE '^(PASS|FAIL)|uncaught exception|^fixed |^system=[^ ]+ (repaired|control|context)|^replay |^replays:|EXPECTED FAILURE|WRONG PROPERTY|did not fail|^endpath |^control-time|peakKiB|ended on memory|^fixed phase' "$log" |
  grep -av '^system={' | cut -c1-2000
