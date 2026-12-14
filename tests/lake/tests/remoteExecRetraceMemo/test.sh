#!/usr/bin/env bash
source ../common.sh
./clean.sh
if [ "${RETRACE_CASES:-}" = coverage ]; then
  test_cmd python3 coverage.py
else
  test_cmd python3 retrace.py
  if [ -z "${RETRACE_CASES:-}" ]; then
    test_cmd python3 coverage.py
  fi
fi
