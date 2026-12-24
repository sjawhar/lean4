# The removal controls of the `index` questions (S5a of LINUX-2693, carried from LINUX-4034's c-index items (1) and
# (7)): cases of ../usageCutoffCompiled/treekeys.sh run with test switches, each naming what its run must show
# (`tk_ctl_expect`). `s1/test.sh` runs them (`controls.sh`); `CASES` runs a chosen subset. LINUX-4034's controls of its
# selection rule, shape digest and own-check layers (`tk_rm_*`) have no layer to remove in S5a, whose answers are the
# retrievals' own: the G4 mutants (`linux-2693/s5a-mutant-*`) are their controls.
export SLICED_CASES="tk_rr_bykey_off"
