import Lake
/-! The rules of a module's setup (`Lake.UsagePlan`), on records: the owning library and the provider order, the right
bias of a setup's options, the slot template, eligibility for the usage cutoff, and the slot walk at each importer level.
-/
open Lean Lake Lake.UsagePlan

-- the owner is the last library that can build the module; the providers come in package order, and an import takes
-- the first
#guard ownerOf? `A #[(1, `A), (2, `B), (3, `A)] some (fun d mod => d.2 == mod) (fun d _ => d.1) == some 3
#guard providersOf #[1, 2, 3, 4] (fun p => if p % 2 == 0 then some (p * 10) else none) == #[20, 40]
#guard firstProviderOf? #[1, 2, 3, 4] (fun p => if p % 2 == 0 then some (p * 10) else none) == some 20
#guard directProvider `A {module := `A} #[1, 2] matches .self
#guard directProvider `A {module := `B} (#[] : Array Nat) matches .none
#guard match directProvider `A {module := `B} #[7, 8] with
  | .some ps _ => ps == #[7, 8]
  | _ => false
#guard providersAgree #[1, 1, 1] && !providersAgree #[1, 2, 1] && providersAgree (#[] : Array Nat)
-- a mention of the module itself, or one that no module of the workspace provides, does not reach the walk
#guard (DirectImport.ofMention? `A {module := `A} (some `A)).isNone
#guard (DirectImport.ofMention? `A {module := `T} (none : Option Name)).isNone
#guard (DirectImport.ofMention? `A {module := `B} (some `B)).isSome

-- a setup's options: the overrides win
def optA (v : Nat) : LeanOptions := {values := ({} : NameMap LeanOptionValue).insert `a (.ofNat v)}
#guard toJson (setupOptions {module := optA 1, overrides := optA 2}) == toJson (optA 2)
#guard toJson (setupOptions {module := optA 1, overrides := {}}) == toJson (optA 1)

-- the slot template
#guard (SlotFiles.legacy "o").slot false == #[#["o"]]
#guard (SlotFiles.legacy "o").slot true == #[#["o"]]
#guard (SlotFiles.module "o" "s" "p" "g" "i").slot false == #[#["o", "s"], #["g", "i"]]
#guard (SlotFiles.module "o" "s" "p" "g" "i").slot true == #[#["o", "s", "p"], #["g", "i"]]
#guard slotKind ((SlotFiles.legacy "o").slot true) == SlotKind.legacy
#guard slotKind ((SlotFiles.module "o" "s" "p" "g" "i").slot false) == SlotKind.module
#guard slotKind ((SlotFiles.module "o" "s" "p" "g" "i").slot true) == SlotKind.all

-- eligibility for the usage cutoff: neither a module-system file nor a precompiled module
#guard usageEligible .legacy false
#guard !usageEligible .legacy true
#guard !usageEligible .module false
#guard !usageEligible .moduleAtServer false
#guard importerLevel true == ImporterLevel.module && importerLevel false == ImporterLevel.legacy
-- the `.server` level: only a module-system file, with `Elab.inServer` from the options, else from the arguments' last
-- `-D`
#guard importerLevel true (atServer := true) == ImporterLevel.moduleAtServer
#guard importerLevel false (atServer := true) == ImporterLevel.legacy
#guard importsAtServerLevel true {} #["-DElab.inServer=true"]
#guard !importsAtServerLevel false {} #["-DElab.inServer=true"]
#guard !importsAtServerLevel true {} #["-DElab.inServer=true", "-DElab.inServer=false"]
#guard !importsAtServerLevel true (LeanOptions.mk ((∅ : NameMap LeanOptionValue).insert `Elab.inServer (.ofBool false)))
  #["-DElab.inServer=true"]

/-- A workspace of records: each module, whether it is a module-system file, and its header's mentions. -/
def ws : List (Name × Bool × Array Import) := [
  (`X, true, #[{module := `G, isExported := false}]),
  (`IA, true, #[{module := `G, importAll := true, isExported := false}]),
  (`P, true, #[{module := `G, isExported := false}]),
  (`G, true, #[{module := `Init}])]

def isModuleOf (n : Name) : Bool := (ws.find? (·.1 == n)).any (·.2.1)

/-- The slot walk over `ws`: a module's slot is its kind (`SlotFiles.slot` on the module's own file names). -/
def recWalk : SlotWalk Id Name Import (Array (Array String)) where
  name := id
  imports n := ((ws.find? (·.1 == n)).map (·.2.2)).getD #[]
  target imp := if ws.any (·.1 == imp.module) then some imp.module else none
  importAll := (·.importAll)
  isExported := (·.isExported)
  isMeta := (·.isMeta)
  slot n all :=
    let f := n.toString
    (if isModuleOf n then SlotFiles.module f (f ++ "S") (f ++ "P") (f ++ "G") (f ++ "I") else .legacy f).slot all
  kind := slotKind

def kinds (level : ImporterLevel) (self : Name) (mentions : Array Import) : List (Name × SlotKind) :=
  let direct := mentions.filterMap fun imp =>
    DirectImport.ofMention? self imp (if ws.any (·.1 == imp.module) then some imp.module else none)
  let slots := (Id.run <| walkSlots recWalk level direct).foldl (fun acc n s => acc.push (n, slotKind s)) #[]
  (slots.qsort fun a b => a.1.toString < b.1.toString).toList

-- an importer that is not a module-system file reaches every module at the private level, also a module's private import
#guard kinds .legacy `N #[{module := `X}] == [(`G, SlotKind.all), (`X, SlotKind.all)]
-- a module-system file does not reach a private import
#guard kinds .module `K #[{module := `X}] == [(`X, SlotKind.module)]
-- a `meta import` of a module that has `G` by `import all` reaches `G` at the public level: `import all` passes on only
-- through an `import all`
#guard kinds .module `K #[{module := `IA, isMeta := true}] == [(`G, SlotKind.module), (`IA, SlotKind.module)]
#guard kinds .module `K #[{module := `IA, importAll := true}] == [(`G, SlotKind.all), (`IA, SlotKind.all)]
-- an importer at the `.server` level reaches its direct imports' private imports
#guard kinds .moduleAtServer `K #[{module := `P}] == [(`G, SlotKind.module), (`P, SlotKind.module)]
#guard kinds .module `K #[{module := `P}] == [(`P, SlotKind.module)]
-- a later plain `import` does not demote an `import all`, and the module itself gets no slot
#guard kinds .module `K #[{module := `G, importAll := true}, {module := `G}] == [(`G, SlotKind.all)]
#guard kinds .module `G #[{module := `G}, {module := `X}] == [(`X, SlotKind.module)]
