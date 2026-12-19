#!/usr/bin/env bash
# The usage cutoff's refusals (LINUX-2693 step 2): a module whose `.usage` says `noskip`, or whose `.usage`, `.resolved`
# or `.usekey` is missing or describes other outputs, compiles again; so does one whose closure loses a module it
# names, or for which a new declaration shadows a name it resolved, or which read data that changed through one of the
# paths the cases after `rf_shadow` name (each is described in ../usageCutoffCompiled/reads.sh). A module whose record
# lacks a module of its closure, whose records are a sibling's, whose import's records are stale, or whose resource is
# renamed compiles again too (the cases from `rf_closure_row`). Each `*_control` case keeps its module after a similar
# edit, so each refusal is what makes its case compile.
export CASES=${CASES:-"rf_control rf_no_usage rf_no_resolved rf_no_usekey rf_foreign_usage rf_foreign_resolved
  rf_foreign_usekey rf_foreign_olean rf_noskip rf_noskip_control rf_noskip_only rf_noskip_only_control
  rf_closure_loss rf_shadow rf_found_binder rf_found_binder_control rf_found_reached rf_tag_direct
  rf_tag_direct_control rf_init_attr rf_table_hint rf_table_hint_control rf_outlevel rf_pos_only rf_pos_content
  rf_async_proof rf_worker_read rf_closure_order rf_closure_order_control rf_init_state rf_import_read
  rf_import_read_control rf_import_throw rf_import_throw_control rf_import_entry rf_import_entry_control
  rf_import_entries_raw rf_import_entries_raw_control rf_replay_filter rf_replay_filter_control rf_init_new
  rf_init_new_control rf_init_unused rf_init_unused_control rf_init_body rf_nskey
  rf_nskey_owned rf_nskey_control rf_modstate rf_modstate_control rf_allentries rf_allentries_control rf_specentries
  rf_specentries_control rf_owntable rf_owntable_control rf_hb_caught rf_hb_caught_control
  rf_closure_row rf_closure_row_unread rf_closure_row_control rf_sibling_record rf_sibling_record_olean
  rf_sibling_record_local rf_stale_iface rf_stale_iface_unread rf_stale_iface_control rf_resource_rename
  rf_resource_rename_import"}
source ../usageCutoffCompiled/harness.sh
