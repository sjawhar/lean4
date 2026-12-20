#!/usr/bin/env bash
# Every input that `lake build` hands a module's compile is in the module's key: weak Lean arguments, the arguments a
# library chosen by ownership gives, the module's source path (`Core.Context.fileName`) and Lake's environment
# (`IO.getEnv`). `driver.py` describes the cases and their results.
source ../common.sh

./clean.sh
python3 driver.py "$@"
