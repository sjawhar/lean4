#!/usr/bin/env bash
# Slice 2 of 4 of the stored toolchain index's rows (README.md, `../rows.sh`): rejected blobs and keys, and unnamed blobs.
SLICE_CASES="reject_tamper reject_missing reject_key reject_format gc key_code"
source ../rows.sh
