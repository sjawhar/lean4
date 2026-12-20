#!/usr/bin/env python3
"""Removal controls of the usage cutoff for module files: each mutation removes one check, and each Lake test case it
names must then fail (the design's control table). `mutations.py TREE NAME` applies mutation NAME to the lean4 tree
TREE in place (each pattern must occur exactly once); `mutations.py --list` prints `NAME TESTS CASES...`, TESTS being
the test directories that hold the cases, comma-separated.
"""
import sys

LAKE = 'src/lake/Lake/Build/UsageCutoff.lean'
LEAN = 'src/Lean/Util/ModuleUsage.lean'
ENV = 'src/Lean/Environment.lean'
MODS = ['usageCutoffModules']

# the exported own rows' key and fallback, which the instance controls remove
INST_KEY = ("    match (ext.entryKey?.map fun k e => some (k e)) <|> ownTableKey? ext.name <|> compiledCacheKey? ext.name <|>\n"
            "        instanceKey? ext.name with\n")
NO_INST_KEY = "    match (ext.entryKey?.map fun k e => some (k e)) <|> ownTableKey? ext.name <|> compiledCacheKey? ext.name with\n"
WHOLE = "    | none =>\n      whole := whole.push (ext.name, values.size)\n      values := values.push (nonScalar entries)\n"
MUTATIONS = {
    # IR pins limited to recorded machinery: no module is pinned for its IR alone
    'no-ir-pins': (MODS, ['md_t8_unused_ir', 'md_t12_init'], [
        (LAKE, "      else if r.hasIR then pins := pins.push (m, false)\n", "      else pure ()\n")]),
    # IR pins selected by the IR availability phase instead of the loader's IR load
    'pins-by-phase': (MODS, ['md_t23_no_ir_pin'], [
        (LAKE, "      else if r.hasIR then pins := pins.push (m, false)\n",
         "      else if r.irPhases ≥ 0 then pins := pins.push (m, false)\n")]),
    # the flat closure without the header imports of each module
    'flat-no-headers': (MODS, ['md_t13_reexport_lost', 'md_t39_new_path'], [
        (LAKE, "    unless row.imports? == some imp.imports do return some s!\"the header imports of {row.module} changed\"\n",
         "")]),
    # the exported table built from the private compiler tables instead of their exported output
    'e-from-private': (MODS, ['md_t6_runtime'], [
        (LEAN, "  (ext.exportedEntriesForOutput env).exported\n", "  (ext.exportedEntriesForOutput env).«private»\n")]),
    # the exported table without the compiler-only names its compiler tables export (the line of `exportedNodes`,
    # which the `whole` line after it tells apart from `ownNodes`'s)
    'e-kernel-names-only': (MODS, ['md_t14_private_meta'], [
        (LEAN, "  let names := consts.map (·.1) ++ (folded.toArray.filterMap fun (n, _) => if kernel.contains n then none else some n)\n"
               "  return names.map fun n => Id.run do\n    let k? := kernel[n]?\n"
               "    let axs? := (axioms.binSearch (n, #[]) (Name.quickLt ·.1 ·.1)).map (·.2)\n"
               "    let e := ({} : Enc).opt pkg Enc.str |>.opt k? (fun e (ci, _) => e.digest (localHash ci))\n"
               "      |>.opt axs? (·.array · Enc.name) |>.array whole",
         "  let names := consts.map (·.1)\n"
         "  return names.map fun n => Id.run do\n    let k? := kernel[n]?\n"
         "    let axs? := (axioms.binSearch (n, #[]) (Name.quickLt ·.1 ·.1)).map (·.2)\n"
         "    let e := ({} : Enc).opt pkg Enc.str |>.opt k? (fun e (ci, _) => e.digest (localHash ci))\n"
         "      |>.opt axs? (·.array · Enc.name) |>.array whole")]),
    # an exported instance entry in no exported node digest (the instance extension has no entry key, and an unkeyed
    # own table is dropped): a reader of an instance's attribute, or a compile that inlines by instance status, is kept
    # with the old answer
    'e-instances-dropped': (['usageCutoffModulesCompiled/s6', 'usageCutoffModulesCompiled/s7', 'usageCutoffModulesReads'],
                            ['local_inst_own', 'erase_inst_own', 'rd_instprio'], [
        (LEAN, INST_KEY, NO_INST_KEY), (LEAN, WHOLE, "    | none => continue\n")]),
    # exported instance entries in every node digest of their module (no instance key): a reader of another of the
    # module's declarations compiles again
    'e-no-instance-key': (MODS, ['md_t26_inst_other'], [(LEAN, INST_KEY, NO_INST_KEY)]),
    # an `import all` reader's reads of the exported view not checked against it (`usedE`, `foundE`): T29's change is
    # in the exported view alone
    'no-exported-reads': (MODS, ['md_t29_private_in_public', 'md_t29b_exposed_private'], [
        (LAKE, "  for (m, consts) in usage.usedE do\n", "  for (m, consts) in (#[] : Array (Name × Array (Name × ModuleUsage.Digest))) do\n"),
        (LAKE, "  for (m, n, recorded) in usage.foundE do\n",
         "  for (m, n, recorded) in (#[] : Array (Name × Name × ModuleUsage.Digest)) do\n")]),
    # by-name reads of a `module` file elided when a digest of another view reaches them: T9 and T10 are kept with the
    # old answer (the kernel's lookup of the unfolded declaration is a by-name read; the level guard is removed, R3.9)
    'elide-across-views': (MODS, ['md_t9_guard_nonmodule', 'md_t10_guard_module'], [
        (LEAN, "    if (usedNames.contains n || covered.contains n) && !moduleFiles.contains m then\n",
         "    if (usedNames.contains n || covered.contains n) && (!moduleFiles.contains m || true) then\n")]),
    # name resolution under `import all` recorded as a read of all imported data: an `import all` reader is never kept
    'module-declares-all': (MODS, ['md_t7_ctl'], [
        (ENV, "  | some idx => env.header.moduleDataSealed.get[idx.toNat]?.any fun d => d.constTrie.find? n |>.isSome\n",
         "  | some idx => env.header.moduleData[idx.toNat]?.any fun d => d.constTrie.find? n |>.isSome\n")]),
    # name resolution's ask of an `import all` module's own tree unrecorded: a private name that the state-0 compile
    # missed and the module now declares (T48) leaves the importer kept with the old resolution
    'module-declares-unrecorded': (MODS, ['md_t48_absent'], [
        (ENV, "  noteFound n <| match env.header.moduleName2Idx[mod]? with\n",
         "  match env.header.moduleName2Idx[mod]? with\n")]),
    # a read of every imported declaration not checked: a body reached by iteration (T30) is covered by that record
    # alone
    'no-found-all': (MODS, ['md_t30_iteration'], [
        (LAKE, "    if let some recorded := usage.foundAll then\n",
         "    if let some recorded := (none : Option ModuleUsage.Digest) then\n")]),
    # an exported-view miss of an `import all` reader matches whatever the exported view now holds
    'no-found-absent': (MODS, ['md_t33_absent_found'], [
        # an exported-view miss recorded absent matches whatever the exported view holds now
        (LAKE, "    let current := (imp.own.find? n).map (ModuleUsage.kernelReadDigest · exact) |>.getD ModuleUsage.absentEntryDigest\n    unless current.vouchedEq recorded do\n",
         "    let current := (imp.own.find? n).map (ModuleUsage.kernelReadDigest · exact) |>.getD ModuleUsage.absentEntryDigest\n    unless current.vouchedEq recorded || recorded.vouchedEq ModuleUsage.absentEntryDigest do\n")]),
    # the exported names of an `import all` module not checked: a presence query in the public scope is kept stale
    'no-digested-e': (MODS, ['md_t34_exported_contains'], [
        (LAKE, "    unless imp.providesDigest == recorded do\n      return .compile s!\"the exported names of {m}",
         "    unless imp.providesDigest == recorded || true do\n      return .compile s!\"the exported names of {m}")]),
    # (branch linux-2693/import-callbacks) no read recorded before an import callback that is not pure: B is kept
    # while a fresh import of A's entry throws
    'no-import-record': (['usageCutoffRefusals'], ['rf_import_entry', 'rf_import_entries_raw'], [
        ('src/Lean/Environment.lean',
         "        noteUsageState extDescr.toEnvExtension.idx extDescr.name usageStateWrapper env else env\n"
         "      let newState ← extDescr.addImportedFn",
         "        env else env\n      let newState ← extDescr.addImportedFn")]),
    # (branch linux-2693/import-callbacks) no read recorded before a replay that is not pure: B keeps the entry a fresh
    # replay drops
    'no-replay-record': (['usageCutoffRefusals'], ['rf_replay_filter'], [
        (ENV, "              kenv := noteUsageState ext.idx ext.name usageStateWrapper kenv\n",
         "              kenv := kenv\n")]),
    # (branch linux-2693/import-callbacks) the simple helpers force purity at import, overriding `some false`: the
    # reads test's declined extensions are not recorded (a CTest case, run through CTEST_REGEX)
    'simple-forced-pure': (['ctest:elab/moduleUsageReads'], ['elab/moduleUsageReads.lean'], [
        ('src/Lean/EnvExtension.lean',
         "      (usagePolicy := { usagePolicy with pureImport := some (usagePolicy.pureImport.getD true) })\n",
         "      (usagePolicy := { usagePolicy with pureImport := some true })\n"),
        ('src/Lean/ScopedEnvExtension.lean',
         "      (usagePolicy := { usagePolicy with pureImport := some (usagePolicy.pureImport.getD true) }) {\n",
         "      (usagePolicy := { usagePolicy with pureImport := some true }) {\n")]),
    # a module loaded for its IR only (a row without data) not pinned (design R5.3): P of T36 is kept while a fresh
    # build of it loads M's changed IR; covered by T40
    'ir-only-unpinned': (MODS, ['md_t40_ir_only_edit'], [
        (LAKE, "      if !r.hasData then pins := pins.push (m, true)\n", "      if !r.hasData then pure ()\n")]),
    # T37 and T38 change the header of K, which P meta-imports, so both K's row (header imports) and K's IR pin catch
    # them: removing one alone keeps them compiling, so their control removes both
    'flat-no-headers-no-ir-pins': (MODS, ['md_t37_turns_public', 'md_t38_import_all'], [
        (LAKE, "    unless row.imports? == some imp.imports do return some s!\"the header imports of {row.module} changed\"\n", ""),
        (LAKE, "      else if r.hasIR then pins := pins.push (m, false)\n", "      else pure ()\n")]),
    # (design R5.7) the composed closure of a plain importer not compared: T42 and T43 keep P when its load order changes
    'composed-unchecked': (MODS, ['md_t42_reorder'], [
        (LAKE, "  unless key.flat do\n    if let some changed ← changedDirectImport?",
         "  unless true do\n    if let some changed ← changedDirectImport?")]),
    # (design R5.7) every closure that holds a `module` file checked row by row again: T41 and T41b compile P
    'flat-any-module': (MODS, ['md_t41_ineffective_add', 'md_t41b_ineffective_remove'], [
        (LAKE, "  else presetup.directImports.any fun i => (importArts.find? i.module).any (·.oleanServer?.isSome)\n",
         "  else importArts.any fun _ arts => arts.oleanServer?.isSome\n")]),
    # T29 and T29b are caught by the exported-view reads, by the exported names (`digestedE`) and, without the axiom
    # backport, by the exported-axioms rows of the private and exported node digests: this control removes all three
    'no-exported-reads-no-digested-e': (MODS, ['md_t29_private_in_public', 'md_t29b_exposed_private'], [
        (LAKE, "    unless imp.providesDigest == recorded do\n      return .compile s!\"the exported names of {m}",
         "    unless imp.providesDigest == recorded || true do\n      return .compile s!\"the exported names of {m}"),
        (LAKE, "  for (m, consts) in usage.usedE do\n", "  for (m, consts) in (#[] : Array (Name × Array (Name × ModuleUsage.Digest))) do\n"),
        (LAKE, "  for (m, n, recorded) in usage.foundE do\n",
         "  for (m, n, recorded) in (#[] : Array (Name × Name × ModuleUsage.Digest)) do\n"),
        (LEAN, "  let lc := LocalCompiled.ofEnv env\n  let axioms := (storedExportedAxioms? env).getD #[]\n",
         "  let lc := LocalCompiled.ofEnv env\n  let axioms := ((storedExportedAxioms? env).getD #[]).filter fun _ => false\n"),
        (LEAN, "    (extra : Array Name) (tables : Array (Array (Name × Digest))) : Array Node := Id.run do\n  let axioms := (storedExportedAxioms? env).getD #[]\n",
         "    (extra : Array Name) (tables : Array (Array (Name × Digest))) : Array Node := Id.run do\n  let axioms := ((storedExportedAxioms? env).getD #[]).filter fun _ => false\n")]),
    # round 3 (runs/controls-head-round2.result): each case below has more catchers than the earlier controls removed
    # T33: the absent `foundE` row and the exported names (`digestedE`), which the name entering the exported view changes
    'no-found-absent-no-digested-e': (MODS, ['md_t33_absent_found'], [
        (LAKE, "    let current := (imp.own.find? n).map (ModuleUsage.kernelReadDigest · exact) |>.getD ModuleUsage.absentEntryDigest\n    unless current.vouchedEq recorded do\n", "    let current := (imp.own.find? n).map (ModuleUsage.kernelReadDigest · exact) |>.getD ModuleUsage.absentEntryDigest\n    unless current.vouchedEq recorded || recorded.vouchedEq ModuleUsage.absentEntryDigest do\n"),
        (LAKE, "    unless imp.providesDigest == recorded do\n      return .compile s!\"the exported names of {m}", "    unless imp.providesDigest == recorded || true do\n      return .compile s!\"the exported names of {m}"),
        (LEAN, "  let lc := LocalCompiled.ofEnv env\n  let axioms := (storedExportedAxioms? env).getD #[]\n",
         "  let lc := LocalCompiled.ofEnv env\n  let axioms := ((storedExportedAxioms? env).getD #[]).filter fun _ => false\n"),
        (LEAN, "    (extra : Array Name) (tables : Array (Array (Name × Digest))) : Array Node := Id.run do\n  let axioms := (storedExportedAxioms? env).getD #[]\n",
         "    (extra : Array Name) (tables : Array (Array (Name × Digest))) : Array Node := Id.run do\n  let axioms := ((storedExportedAxioms? env).getD #[]).filter fun _ => false\n")]),
    # T43: the composed closure, coverage (the new module has no digests in the record), and `resolvedUnchanged` (a new
    # provider)
    'composed-coverage-resolved': (MODS, ['md_t43_new_load'], [
        (LAKE, "  unless key.flat do\n    if let some changed ← changedDirectImport?", "  unless true do\n    if let some changed ← changedDirectImport?"),
        (LAKE, "  if let some m := usage.uncoveredModule? importArts key.flat then\n    return .compile s!\"a module of its closure had no usage digests when it was compiled ({m})\"\n", "  if let some m := (none : Option Name) then\n    return .compile s!\"a module of its closure had no usage digests when it was compiled ({m})\"\n"),
        (LAKE, "  unless (← usage.resolvedUnchanged presetup files.resolved? hashes importArts key.flat) do\n", "  unless (← usage.resolvedUnchanged presetup files.resolved? hashes importArts key.flat) || true do\n")]),
    # (review of 0799d8b2db, finding 1) the closure strategy the key was written with not checked against the import
    # kinds now: T45b (a plain importer whose unused import becomes a `module` file)
    'no-strategy-recheck': (MODS, ['md_t45b_kind_to_module'], [
        (LAKE, "  unless key.flat == flatClosure presetup importArts do\n", "  unless key.flat == flatClosure presetup importArts || true do\n")]),
    # the module kind left out of the header digest as well: T45 and T45b
    'no-kind-no-strategy': (MODS, ['md_t45_kind_to_plain', 'md_t45b_kind_to_module'], [
        (LAKE, "  unless key.flat == flatClosure presetup importArts do\n", "  unless key.flat == flatClosure presetup importArts || true do\n"),
        (LEAN, "  (({} : Enc).bool isModule |>.array imports fun e imp =>\n", "  (({} : Enc).bool (isModule && false) |>.array imports fun e imp =>\n")]),
    # (finding 2) a composed closure's rows of its `module` files not checked: the race of usageCutoffModulesRace keeps P
    'composed-no-module-rows': (['usageCutoffModulesRace'], ['usageCutoffModulesRace'], [
        (LAKE, "    if let some why ← usage.flatClosureMismatch? hashes importArts (moduleFilesOnly := true) then\n", "    if let some why := (none : Option String) then\n")]),
    # (v5's seal fix, part 1 on the module branch) the verdict's seal check removed: a module file whose import all reaches
    # a sealed module (T47, and v4's seal test in usageCutoff) or that imports such a module (T47b) is kept
    'seal-unchecked': (MODS + ['usageCutoff'], ['md_t47_chain', 'md_t47b_public', 'usageCutoff'], [
        (LAKE, "  if let some (m, s) := presetup.sealBreach? then\n",
         "  if let some (m, s) := (none : Option (Name × Name)) then\n")]),
    # closure rows only for the modules with digests again (design R5): a module loaded without digests, or for its IR
    # only, has no row, so P of T36 (whose closure holds such a module only if it was loaded) is judged as before
    'rows-digested-only': (MODS, ['md_t40_ir_only_edit'], [
        (LEAN, "  let loadedRows := env.header.moduleNames.zipIdx.filter fun (m, i) => s.hasEntries i || workspace.contains m\n",
         "  let loadedRows := env.header.moduleNames.zipIdx.filter fun (m, i) => s.hasEntries i || (workspace.contains m && false)\n")]),
    # the same removal on the module branch: T32 in both forms keeps N while a fresh import throws
    'no-import-record-modules': (MODS, ['md_t32_callback_plain', 'md_t32_callback_module'], [
        (ENV,
         "        noteUsageState extDescr.toEnvExtension.idx extDescr.name usageStateWrapper env else env\n"
         "      let newState ← extDescr.addImportedFn",
         "        env else env\n      let newState ← extDescr.addImportedFn")]),
}


def main():
    if sys.argv[1:] == ['--list']:
        for name, (tests, cases, _) in MUTATIONS.items():
            print(name, ','.join(tests), *cases)
        return
    tree, name = sys.argv[1:]
    for path, old, new in MUTATIONS[name][2]:
        p = f'{tree}/{path}'
        text = open(p).read()
        n = text.count(old)
        if n != 1:
            sys.exit(f'{name}: {path}: the pattern occurs {n} times')
        open(p, 'w').write(text.replace(old, new))


main()
