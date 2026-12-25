#!/usr/bin/env bash
source ../common.sh

# `lake usage replay score` on synthetic decisions, truth and module times (`Score.lean`).
test_run env lean --run Score.lean
