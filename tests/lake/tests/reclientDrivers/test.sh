#!/usr/bin/env bash
source ../common.sh

# Builds the Lean drivers that tests/lake/reclient/run.sh runs (its `drivers`), which link Lake's modules. Only the
# route-lake recipe runs that suite, so without this test a Lake change that breaks a driver's compile passes CI.
"$LAKE" -d ../.. build checkReclientFixture checkReclientLog promotionGeneration cacheSiblingChecks untracedRetrace
