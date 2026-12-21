# One import removal on F0, checked by a build

The first narrow cut `lake usage-imports` proposes on machcsl-riscv, with the evidence for it and a control. INTERFACE.md gives the files; ARTIFACT.md the toolchain.

- machcsl-riscv input: `a821da127635137a16be9ac01ae25998cdc8475f` (LINUX-3499's F0: the plain files, the closure of `Linux.UnitTest.Early.Audit439.ProofsP1.HubT1.T14.VectorNullA`).
- Toolchain: `e577df7eba96714ccaecd15911e0a08947e7efa6` (INTERFACE.md Revision 13), archive `gs://theorem-build-io/in/linux/release-integration/e577df7eba96714ccaecd15911e0a08947e7efa6/toolchain-e577df7eba96-e44836a96d79.tar.zst` generation `1797868079829047`, SHA-256 `e44836a96d797bfe4b01c41f073e3206734377c492570170790e5ac0e2e840fd`. ARTIFACT.md's toolchain `4664b001e017` has the same `lake usage-imports` code and adds only a seal-census entry and `@[noinline]` on `emitCForDecls`. Its own run, Job `usage-imports-f0imports-sc27r` (result archive `gs://theorem-build-io/out/linux/release-integration/f0probe/4664b001e017a671a4dd717240e1efabcf8264b8/build/usage-imports-f0imports-sc27r-49dfb.tar.zst`), gives the same analysis (8702 analyzed, 212 findings, 212 removals, no addition) and proposes the same removal: its build exits 0 with 4 modules built, and the control's exits 1.
- Job: `usage-imports-f0imports-m58kc` in `builds-linux`; its result archive:
  `gs://theorem-build-io/out/linux/release-integration/f0probe/e577df7eba96714ccaecd15911e0a08947e7efa6/build/usage-imports-f0imports-m58kc-qmpl4.tar.zst`
  (the files below are under `imports/` in it).
- The analysis: status findings analyzed 8702 rows 8702 findings 212 removals 212 additions 0 keeps 42418 errors 0.

## The removal

- File: `Linux/Boot/FrontS4/KernelRefl.lean`.
- Import line removed: `import Lean`.
- The build of `+Linux.UnitTest.Early.Audit439.ProofsP1.HubT1.T14.VectorNullA` after the removal: exit 0 (`imports/pick-build.log`; the edit: `imports/pick.diff`). pick: Linux.Boot.FrontS4.KernelRefl (Linux/Boot/FrontS4/KernelRefl.lean), 1 import lines changed; build of +Linux.UnitTest.Early.Audit439.ProofsP1.HubT1.T14.VectorNullA exit=0, 4 modules built

The analysis row that proposed it, and the read set of the module (names decoded; `imports/pick-evidence.json`):

```json
{
 "row": {
  "unchanged": null,
  "status": "findings",
  "remove": [
   [
    "Lean"
   ]
  ],
  "pinned": [],
  "name": [
   "Linux",
   "Boot",
   "FrontS4",
   "KernelRefl"
  ],
  "keep": [
   {
    "why": "read",
    "import": [
     "MachCSL",
     "KernelRefl"
    ],
    "consumer": null,
    "carries": [
     "MachCSL",
     "KernelRefl"
    ]
   }
  ],
  "incomplete": null,
  "add": []
 },
 "readSet": {
  "classes": [
   "Applicative",
   "Bind",
   "Coe",
   "CoeDep",
   "CoeHTC",
   "CoeHTCT",
   "CoeOTC",
   "CoeT",
   "CoeTC",
   "Decidable",
   "Functor",
   "Monad",
   "MonadExcept",
   "MonadExceptOf",
   "OfNat",
   "Pure",
   "EStateM.Backtrackable",
   "Lean.MonadError",
   "Lean.MonadQuotation",
   "Lean.MonadRef"
  ],
  "closure": "1 modules",
  "complete": true,
  "headers": [],
  "imports": [
   "MachCSL.KernelRefl"
  ],
  "incomplete": null,
  "moduleDigest": "d1924ff27b07290fdc7679dc092d05a4",
  "name": [
   "Linux",
   "Boot",
   "FrontS4",
   "KernelRefl"
  ],
  "readAll": false,
  "reads": [
   "Init.BinderPredicates",
   "Init.ByCases",
   "Init.CbvSimproc",
   "Init.Coe",
   "Init.Conv",
   "Init.Core",
   "Init.Ext",
   "Init.GetElem",
   "Init.Guard",
   "Init.LawfulBEqTactics",
   "Init.MacroTrace",
   "Init.Meta",
   "Init.Notation",
   "Init.NotationExtra",
   "Init.Prelude",
   "Init.RCases",
   "Init.Simproc",
   "Init.Tactics",
   "Init.TacticsExtra",
   "Init.Try",
   "Init.WFTactics",
   "Lean.Exception",
   "Lean.Hygiene",
   "Lean.LabelAttribute",
   "Lean.Message",
   "MachCSL.KernelRefl",
   "Init.Control.Basic",
   "Init.Data.Bool",
   "Init.Data.NeZero",
   "Init.Grind.Annotated",
   "Init.Grind.Attr",
   "Init.Grind.Injective",
   "Init.Grind.Interactive",
   "Init.Grind.Lint",
   "Init.Grind.PP",
   "Init.Grind.Propagator",
   "Init.Grind.Tactics",
   "Init.Grind.Util",
   "Init.Omega.Constraint",
   "Init.System.IO",
   "Lean.Data.Options",
   "Lean.Elab.AuxDef",
   "Lean.Elab.BuiltinCommand",
   "Lean.Elab.Macro",
   "Lean.Elab.MacroRules",
   "Lean.Elab.Quotation",
   "Lean.Elab.Util",
   "Lean.Linter.Sets",
   "Lean.Parser.Command",
   "Lean.Parser.Do",
   "Lean.Parser.Extra",
   "Lean.Parser.Term",
   "Lean.PostprocessTraces.PostprocessTracesCommand",
   "Lean.PostprocessTraces.StoredTraces",
   "Lean.Util.MonadCache",
   "Lean.Util.Reprove",
   "Lean.Util.TestExtern",
   "Lean.Util.Trace",
   "Lean.Widget.Commands",
   "Std.Do.PostCond",
   "Std.Time.Notation",
   "Std.WP.EStack",
   "Std.WP.Tactic",
   "Init.Control.Lawful.Instances",
   "Init.Control.Lawful.Lemmas",
   "Init.Data.Array.Basic",
   "Init.Data.Array.DecidableEq",
   "Init.Data.Array.GetLit",
   "Init.Data.Array.Lemmas",
   "Init.Data.Array.Mem",
   "Init.Data.Array.Perm",
   "Init.Data.Array.Subarray",
   "Init.Data.BitVec.Basic",
   "Init.Data.BitVec.Bootstrap",
   "Init.Data.Fin.Lemmas",
   "Init.Data.Format.Macro",
   "Init.Data.Int.Basic",
   "Init.Data.Int.Lemmas",
   "Init.Data.Int.Linear",
   "Init.Data.Iterators.Basic",
   "Init.Data.List.Basic",
   "Init.Data.List.BasicAux",
   "Init.Data.List.Impl",
   "Init.Data.List.MinMax",
   "Init.Data.List.Monadic",
   "Init.Data.List.Notation",
   "Init.Data.List.TakeDrop",
   "Init.Data.List.ToArray",
   "Init.Data.List.Zip",
   "Init.Data.Nat.Fold",
   "Init.Data.Option.Basic",
   "Init.Data.Option.Lemmas",
   "Init.Data.Range.Basic",
   "Init.Data.Rat.Basic",
   "Init.Data.SInt.Bitwise",
   "Init.Data.SInt.Decidable",
   "Init.Data.SInt.Lemmas",
   "Init.Data.Slice.Notation",
   "Init.Data.String.Defs",
   "Init.Data.String.Iterator",
   "Init.Data.String.Length",
   "Init.Data.String.OrderInstances",
   "Init.Data.String.Slice",
   "Init.Data.String.Termination",
   "Init.Data.ToString.Macro",
   "Init.Data.UInt.Bitwise",
   "Init.Data.UInt.Decidable",
   "Init.Data.UInt.Lemmas",
   "Init.Data.Vector.Basic",
   "Init.Data.Vector.Lemmas",
   "Init.Data.Vector.Perm",
   "Init.Grind.Ring.CommSolver",
   "Init.Grind.Ring.Envelope",
   "Init.Internal.Order.Basic",
   "Init.Internal.Order.Tactic",
   "Init.Sym.DSimp.DSimprocDSL",
   "Init.Sym.Simp.SimprocDSL",
   "Lean.Compiler.LCNF.Basic",
   "Lean.Compiler.LCNF.Types",
   "Lean.Data.Html.Elab",
   "Lean.Data.Html.Syntax",
   "Lean.Data.Json.Basic",
   "Lean.Data.Json.Elab",
   "Lean.Elab.ConfigEval.Commands",
   "Lean.Elab.Tactic.Config",
   "Lean.Linter.EnvLinter.Basic",
   "Lean.Meta.Sym.SymM",
   "Lean.Parser.Term.Basic",
   "Lean.PrettyPrinter.Delaborator.Basic",
   "Lean.Server.Test.Cancel",
   "Std.Data.DHashMap.Basic",
   "Std.Data.DHashMap.Raw",
   "Std.Data.DHashMap.RawDef",
   "Std.Data.DHashMap.RawLemmas",
   "Std.Data.DTreeMap.Basic",
   "Std.Data.DTreeMap.Lemmas",
   "Std.Data.ExtDHashMap.Lemmas",
   "Std.Data.HashMap.Basic",
   "Std.Data.HashMap.Raw",
   "Std.Data.HashSet.Basic",
   "Std.Data.HashSet.Raw",
   "Std.Data.String.ToNat",
   "Std.Data.TreeMap.Basic",
   "Std.Data.TreeSet.Basic",
   "Std.Do.SPred.Notation",
   "Std.Do.Triple.Basic",
   "Std.Do.WP.Basic",
   "Std.Do.WP.SimpLemmas",
   "Std.Internal.Order.Basic",
   "Std.Internal.Order.OfProp",
   "Std.Sat.AIG.Basic",
   "Std.Sat.AIG.CachedLemmas",
   "Std.Tactic.Do.Syntax",
   "Std.Time.Notation.Spec",
   "Std.WP.Monad.Conjunctive",
   "Std.WP.Triple.Basic",
   "Init.Data.Iterators.Consumers.Access",
   "Init.Data.List.Scan.Lemmas",
   "Init.Data.Nat.Div.Basic",
   "Init.Data.Range.Polymorphic.Basic",
   "Init.Data.Range.Polymorphic.GetElemTactic",
   "Init.Data.Range.Polymorphic.Map",
   "Init.Data.Range.Polymorphic.PRange",
   "Init.Data.Range.Polymorphic.RangeIterator",
   "Init.Data.String.Lemmas.Basic",
   "Init.Data.String.Lemmas.Slice",
   "Init.Data.String.Pattern.Basic",
   "Lean.Elab.Tactic.Grind.Basic",
   "Lean.Meta.Sym.DSimp.EvalGround",
   "Lean.Meta.Sym.Simp.EvalGround",
   "Lean.Meta.Sym.Simp.RegisterCommand",
   "Lean.Meta.Tactic.Grind.EMatch",
   "Lean.Meta.Tactic.Grind.RegisterCommand",
   "Lean.Meta.Tactic.Grind.Types",
   "Lean.Meta.Tactic.Simp.RegisterCommand",
   "Std.Data.DHashMap.Internal.Defs",
   "Std.Data.DHashMap.Internal.Raw",
   "Std.Data.DHashMap.Internal.RawLemmas",
   "Std.Data.DTreeMap.Internal.Balancing",
   "Std.Data.DTreeMap.Internal.Def",
   "Std.Data.DTreeMap.Internal.Lemmas",
   "Std.Data.DTreeMap.Internal.Queries",
   "Std.Data.DTreeMap.Raw.Basic",
   "Std.Data.TreeMap.Raw.Basic",
   "Std.Data.TreeSet.Raw.Basic",
   "Std.Do.SPred.Notation.Basic",
   "Init.Data.Iterators.Combinators.Monadic.Take",
   "Init.Data.Iterators.Lemmas.Combinators.FlatMap",
   "Init.Data.Iterators.Lemmas.Consumers.Collect",
   "Init.Data.Iterators.Lemmas.Consumers.Loop",
   "Init.Data.String.Lemmas.Pattern.Basic",
   "Init.Data.String.Lemmas.Pattern.Pred",
   "Lean.Elab.Tactic.Do.ProofMode.Intro",
   "Lean.Meta.Tactic.Simp.BuiltinSimprocs.SInt",
   "Lean.Meta.Tactic.Simp.BuiltinSimprocs.UInt",
   "Init.Data.Iterators.Lemmas.Combinators.Monadic.FilterMap",
   "Init.Data.Iterators.Lemmas.Consumers.Monadic.Collect",
   "Init.Data.String.Lemmas.Pattern.Split.Basic",
   "Init.Data.String.Lemmas.Pattern.Split.Pred",
   "Init.Data.String.Lemmas.Pattern.String.ForwardSearcher",
   "Std.Data.Iterators.Lemmas.Consumers.Monadic.Collect"
  ],
  "resolvedDigest": "da28e2990a7673c225fac4885cb5adc066e9fd30c00de3c14be4d4d7eb29aa97:137524",
  "scopes": [],
  "states": [
   "cbvSimprocExt",
   "Lean.aliasExtension",
   "Lean.attributeExtension",
   "Lean.regularInitAttr",
   "Lean.CodeAction.cmdCodeActionExt",
   "Lean.CodeAction.holeCodeActionExt",
   "Lean.Elab.deprecatedSyntaxExt",
   "Lean.Elab.macroAttribute",
   "Lean.Linter.linterSetsExt",
   "Lean.Linter.unusedVariablesIgnoreFnsExt",
   "Lean.Parser.parserExtension",
   "Lean.PrettyPrinter.categoryParenthesizerAttribute",
   "Lean.PrettyPrinter.formatterAttribute",
   "Lean.PrettyPrinter.parenthesizerAttribute",
   "Lean.Elab.Command.commandElabAttribute",
   "Lean.Elab.Command.inductiveElabAttr",
   "Lean.Elab.Do.controlInfoElemAttribute",
   "Lean.Elab.Do.doElemElabAttribute",
   "Lean.Elab.Tactic.tacticElabAttribute",
   "Lean.Elab.Term.termElabAttribute",
   "Lean.Linter.MissingDocs.missingDocsExt",
   "Lean.Meta.Simp.simprocExtension",
   "Lean.Meta.Simp.simprocSEvalExtension",
   "Lean.PrettyPrinter.Delaborator.appUnexpanderAttribute",
   "Lean.PrettyPrinter.Delaborator.delabAttribute",
   "Lean.Elab.Tactic.Grind.grindTacElabAttribute",
   "Lean.Elab.Tactic.Grind.symDSimprocElabAttribute",
   "Lean.Elab.Tactic.Grind.symDischargerElabAttribute",
   "Lean.Elab.Tactic.Grind.symSimprocElabAttribute",
   "Lean.Elab.Tactic.Try.tryTacticElabAttribute",
   "Lean.Elab.Tactic.VCGen.frameProcExt",
   "Lean.Elab.Term.Quotation.precheckAttribute"
  ],
  "usageDigest": "e7f2f5bb02dce75649c1d48f19ba188904af8e87e3fea5f14eba87bdd584e0e6:7973",
  "verdict": null,
  "provides": {
   "classes": [],
   "scopes": [],
   "states": [
    "Lean.declRangeExt",
    "Lean.deprecatedModuleExt",
    "Lean.docStringExt",
    "_private.Lean.ExtraModUses.0.Lean.extraModUses",
    "_private.Lean.Compiler.MetaAttr.0.Lean.metaExt",
    "_private.Lean.Compiler.ModPkgExt.0.Lean.modPkgExt",
    "_private.Lean.Util.CollectAxioms.0.Lean.exportedAxiomsExt",
    "Lean.Elab.macroAttribute",
    "Lean.IR.declMapExt",
    "Lean.Parser.parserExtension",
    "Lean.Compiler.LCNF.baseExt",
    "Lean.Compiler.LCNF.impureSigExt",
    "Lean.Compiler.LCNF.monoExt",
    "Lean.Compiler.LCNF.UnreachableBranches.functionSummariesExt"
   ]
  },
  "file": "rs-chunk-4.json"
 }
}
```

## The control

The whole edit the analysis proposes for a module, plus the removal of one import it keeps because the module used a declaration of it, which no other import of the edited module reaches. The build must fail.

- Module: `Linux.Boot.FrontS4.KernelRefl`; the edit: `imports/control.diff`.
- The build after it: exit 1 (`imports/control-build.log`). control: Linux.Boot.FrontS4.KernelRefl (Linux/Boot/FrontS4/KernelRefl.lean), 2 import lines changed; build of +Linux.UnitTest.Early.Audit439.ProofsP1.HubT1.T14.VectorNullA exit=1, 0 modules built

```diff
--- a/Linux/Boot/FrontS4/KernelRefl.lean
+++ b/Linux/Boot/FrontS4/KernelRefl.lean
@@ -3,8 +3,6 @@
 elaborator's `rfl` cannot see (it does not unfold a matcher on a stuck discriminant into its recursor) or should not
 try (a concrete computation the kernel evaluates far faster).
 -/
-import Lean
-import MachCSL.KernelRefl
 
 /-- Close `lhs = rhs` by `Eq.refl lhs` checked by the kernel only. -/
 macro "kernel_eq_refl" : tactic => `(tactic| mach_kernel_refl)   -- MachCSL/KernelRefl.lean, the one implementation

```
