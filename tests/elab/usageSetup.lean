import Lake
/-! The records of `lake usage-setup` and `lake usage-setup-file` (`Lake.UsagePlan`): each reads back as it was written,
every object of it must have exactly its fields, and the serializer refuses bindings that do not match the plan. -/
open Lean Lake Lake.UsagePlan

def summary : ModuleSummary :=
  {module := `A.B, package := `p, library := `L, isModule := false,
    edges := #[{module := `Init, importAll := false, isExported := true, isMeta := false, workspace := false},
      {module := `A.C, importAll := true, isExported := true, isMeta := false, workspace := true}],
    imports := #["00ff"]}
def library : LibraryRecord :=
  {library := {package := `p, library := `L}, modules := #[(`A.B, "aa"), (`A.C, "bb")],
    deps := #[{package := `p, library := `P1}, {package := `q, library := `P2}]}
def plan : ModulePlan := {
  toolchain := "0123", platform := "x86_64-unknown-linux-gnu", module := `A.B, source := "A/B.lean",
  library := {package := `p, library := `L}, isModule := false,
  mentions := #[{
    module := `A.C, importAll := true, isExported := true, isMeta := false,
    provider? := some {package := `p, library := `L}, shadowed := #[`L0]}],
  slots := #[(`A.C, .legacy), (`A.D, .all), (`A.E, .module)], packageId? := some "p", options := {},
  args := #["-DmaxHeartbeats=1"],
  loads := .ok (#[], #[.lakeShared, .shared {package := `p, library := `P1}, .module `A.C "l_A_C"]),
  ineligible? := none }
def refusedPlan : ModulePlan := {plan with
  loads := .error ({rule := "dynlib-order", module? := `A.B}, "no library record"),
  ineligible? := some {rule := "precompile-modules", module? := `A.B}}

-- the records read back
#guard (ModuleSummary.ofJson? summary.toJson).toOption == some summary
#guard (LibraryRecord.ofJson? library.toJson).toOption == some library
#guard ((ModulePlan.ofJson? plan.toJson).toOption.map (·.toJson)) == some plan.toJson
#guard ((ModulePlan.ofJson? refusedPlan.toJson).toOption.map (·.toJson)) == some refusedPlan.toJson
#guard (ToolchainInventory.ofJson? ({toolchain := "0123", modules := #[`Init, `Lean.Data]} : ToolchainInventory).toJson
  |>.toOption.map (·.modules)) == some #[`Init, `Lean.Data]
#guard (SourceManifest.ofJson? ({sources := #[{path := "A/B.lean", module := `A.B}]} : SourceManifest).toJson
  |>.toOption.map (·.sources)) == some #[{path := "A/B.lean", module := `A.B}]
-- an extra field in a nested object, or another version, is refused
#guard (ModuleSummary.ofJson? (summary.toJson.setObjVal! "edges" (Json.arr #[Json.mkObj [("module", nameToJson `X),
  ("importAll", toJson false), ("isExported", toJson true), ("isMeta", toJson false), ("workspace", toJson true),
  ("extra", toJson (1 : Nat))]]))).toOption.isNone
#guard (LibraryRecord.ofJson? (library.toJson.setObjVal! "version" (toJson (2 : Nat)))).toOption.isNone
#guard (ModulePlan.ofJson? (plan.toJson.setObjVal! "extra" (toJson (1 : Nat)))).toOption.isNone
#guard (ModulePlan.ofJson? (plan.toJson.setObjVal! "kind" (toJson "SetupPlan"))).toOption.isNone

-- the slots
#guard PlanSlot.of false true == PlanSlot.legacy
#guard PlanSlot.of true false == PlanSlot.module
#guard PlanSlot.of true true == PlanSlot.all
-- each is the kind of the slot that the build makes, and has its shape
#guard [(false, true), (true, false), (true, true)].all fun (isModule, all) =>
  let files := if isModule then SlotFiles.module "o" "s" "p" "g" "i" else SlotFiles.legacy "o"
  slotKind (files.slot all) == (PlanSlot.of isModule all).kind &&
    ((files.slot all).toList.map (·.size)) == (PlanSlot.of isModule all).shape
-- a handed module slot has the shape of the rows the build hands (`HandedSlot.rows?`)
#guard [HandedSlot.whole, .olean, .oleanIr, .oleanIrSig, .serverData, .irOnly].all fun h =>
  let slot := (SlotFiles.module "o" "s" "p" "g" "i").slot false
  let rows := (h.rows? #["o"] #["s"] #["g"] #["g", "i"]).getD slot
  rows.toList.map (·.size) == (PlanSlot.module.hand h).shape && (PlanSlot.module.hand h).kind == SlotKind.module
-- any other slot stays as it is
#guard PlanSlot.all.hand .olean == PlanSlot.all && PlanSlot.legacy.hand .irOnly == PlanSlot.legacy

-- the serializer: matching bindings make the setup; any mismatch is refused
def binds : SetupBindings := {
  importArts := #[(`A.C, #[#["C.olean"]]), (`A.D, #[#["D.olean", "D.olean.server", "D.olean.private"],
    #["D.ir.sig", "D.ir"]]), (`A.E, #[#["E.olean", "E.olean.server"], #["E.ir.sig", "E.ir"]])]
  dynlibs := #[], plugins := #["libLake_shared.so", "libP1.so", "l_A_C.so"] }
def ruleOf (r : Except Refusal ModuleSetup) : String :=
  match r with
  | .ok _ => "ok"
  | .error (s, _) => s.rule
#guard ruleOf (serializeSetup plan binds) == "ok"
#guard (SetupBindings.ofJson? binds.toJson).toOption.map (·.plugins) == some binds.plugins
#guard match serializeSetup plan binds with
  | .ok s => s.name == `A.B && s.importArts.size == 3 && s.plugins.size == 3 && s.package? == some "p"
  | .error _ => false
#guard ruleOf (serializeSetup refusedPlan binds) == "dynlib-order"
#guard ruleOf (serializeSetup plan {binds with plugins := binds.plugins.pop}) == "setup-binding"
#guard ruleOf (serializeSetup plan {binds with importArts := binds.importArts.pop}) == "setup-binding"
#guard ruleOf (serializeSetup plan {binds with importArts := binds.importArts.set! 0 (`A.C, #[#["C.olean", "x"]])}) ==
  "setup-binding"
#guard ruleOf (serializeSetup plan {binds with importArts := binds.importArts.push (`A.C, #[#["C.olean"]])}) ==
  "setup-binding"
#guard ruleOf (serializeSetup {plan with options := LeanOptions.mk ((∅ : NameMap LeanOptionValue).insert
  `compiler.postponeCompile (.ofBool true))} binds) == "setup-binding"
