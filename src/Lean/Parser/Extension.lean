/-
Copyright (c) 2020 Microsoft Corporation. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Leonardo de Moura, Sebastian Ullrich
-/
module

prelude
public import Lean.Parser.Basic
public import Lean.ScopedEnvExtension
public import Lean.Util.ModuleUsage.Kinds.Parser
import all Lean.ScopedEnvExtension  -- for `ScopedEnvExtension.getStateRaw`: the parser's reads record precise questions
import Lean.BuiltinDocAttr
import Lean.Util.UsedByChecks
import Lean.Compiler.MetaAttr
import Lean.ErrorExplanation

public section

/-! Extensible parsing via attributes -/

namespace Lean
namespace Parser

builtin_initialize builtinTokenTable : IO.Ref TokenTable ← IO.mkRef {}

/- Global table with all SyntaxNodeKind's -/
builtin_initialize builtinSyntaxNodeKindSetRef : IO.Ref SyntaxNodeKindSet ← IO.mkRef {}

/--
Refuses a write of the process-wide builtin parser tables (tokens, node kinds, categories, builtin parsers) made after
the toolchain initialized: by a module's initializer, a precompiled library's or a plugin's (`mintToolchainMark` gives
`none`). The builtin tables are a function of `bin/lean`, which every compile identity binds (C3); no module's export
carries such a write. Reads no usage-recording state, so a compile gives the same outcome with recording on or off.
-/
private def checkBuiltinWrite (route : Name) : IO Unit := do
  unless (← mintToolchainMark).isSome do
    throw <| IO.userError s!"error(lean.builtinParserFromModule): `{route}` writes the builtin parser tables, which only \
      the toolchain's own initialization may do; use the non-builtin attribute or command instead"

def registerBuiltinNodeKind (k : SyntaxNodeKind) : IO Unit := do
  checkBuiltinWrite ``registerBuiltinNodeKind
  builtinSyntaxNodeKindSetRef.modify fun s => s.insert k

builtin_initialize
  registerBuiltinNodeKind choiceKind
  registerBuiltinNodeKind identKind
  registerBuiltinNodeKind strLitKind
  registerBuiltinNodeKind numLitKind
  registerBuiltinNodeKind scientificLitKind
  registerBuiltinNodeKind charLitKind
  registerBuiltinNodeKind nameLitKind
  registerBuiltinNodeKind fieldIdxKind
  registerBuiltinNodeKind hexnumKind
  registerBuiltinNodeKind interpolatedStrKind

builtin_initialize builtinParserCategoriesRef : IO.Ref ParserCategories ← IO.mkRef {}

private def throwParserCategoryAlreadyDefined {α} (catName : Name) : ExceptT String Id α :=
  throw s!"parser category `{catName}` has already been defined"

private def addParserCategoryCore (categories : ParserCategories) (catName : Name) (initial : ParserCategory) : Except String ParserCategories :=
  if categories.contains catName then
    throwParserCategoryAlreadyDefined catName
  else
    pure $ categories.insert catName initial

/-- All builtin parser categories are Pratt's parsers -/

private def addBuiltinParserCategory (catName declName : Name) (behavior : LeadingIdentBehavior) : IO Unit := do
  checkBuiltinWrite ``registerBuiltinParserAttribute
  let categories ← builtinParserCategoriesRef.get
  let categories ← IO.ofExcept $ addParserCategoryCore categories catName { declName, behavior }
  builtinParserCategoriesRef.set categories

/-- The tag of a leading-identifier behaviour in a `category` item (`ModuleUsage.Answer.categoryItem`). -/
def LeadingIdentBehavior.usageTag : LeadingIdentBehavior → UInt8
  | .default => 0 | .symbol => 1 | .both => 2

/-- The keys under which the Pratt tables index a parser (`addLeadingParser`, `addTrailingParserAux`): its first tokens
as names, each once, in the order the tables insert them; `none` for a parser the tables keep unindexed
(`leadingParsers`, `trailingParsers`). -/
def ParserInfo.tableKeys? (info : ParserInfo) : Option (List Name) :=
  match info.firstTokens with
  | .tokens tks | .optTokens tks => some (tks.map Name.mkSimple).eraseDups
  | _ => Option.none

namespace ParserExtension

inductive OLeanEntry where
  | token     (val : Token) : OLeanEntry
  | kind      (val : SyntaxNodeKind) : OLeanEntry
  | category  (catName : Name) (declName : Name) (behavior : LeadingIdentBehavior)
  /-- Private, and in the sealed set (`Lean.sealedDataReaders`): only `Entry.toOLeanEntry` exports a parser entry, which
  `addParserEntry` made. -/
  | private parser (catName : Name) (declName : Name) (prio : Nat) : OLeanEntry
  deriving Inhabited

inductive Entry where
  | token     (val : Token) : Entry
  | kind      (val : SyntaxNodeKind) : Entry
  | category  (catName : Name) (declName : Name) (behavior : LeadingIdentBehavior)
  /-- Private, and in the sealed set (`Lean.sealedDataReaders`): `addParserEntry` is the only producer of a parser
  entry, and the import (`OLeanEntry.toEntry`) rebuilds the provider's exports. -/
  | private parser (catName : Name) (declName : Name) (leading : Bool) (p : Parser) (prio : Nat) : Entry
  deriving Inhabited

/-- The exported form of an entry. Private, and in the sealed set (`Lean.sealedDataReaders`): it builds an
`OLeanEntry.parser`. -/
private def Entry.toOLeanEntry : Entry → OLeanEntry
  | token v             => OLeanEntry.token v
  | kind v              => OLeanEntry.kind v
  | category c d b      => OLeanEntry.category c d b
  | parser c d _ _ prio => OLeanEntry.parser c d prio

/-- Why `env` refuses parser entry `e` when it goes into `env` (`addParserEntry` and every other insertion route,
through the extension's insertion check): its declaration is not in `env`, or, in a `module` file, is not marked
`meta`, so that an importer, which evaluates every imported parser entry, could not run it (`recordedImport`).
Nothing for the other entries, which name no declaration to run. -/
def entryRefusal? (env : Environment) : Entry → Option String
  | .parser catName declName .. =>
    if !env.contains declName then
      some s!"parser `{declName}` of category `{catName}` is not a declaration of the environment it goes into"
    else if env.header.isModule && !isMarkedMeta env declName then
      some s!"parser `{declName}` of category `{catName}` is not marked `meta` in a `module` file"
    else Option.none
  | _ => Option.none

/--
What the imports alone give the parser tables, which the usage writer answers the `token`, `grammar` and `category`
questions from (C1 rows 25 to 27) in time per question (D9). The import builds it beside the tables, from the same
evaluated entries (`ImportIndex.add`, the parser extension's import indexer), only while reads are recorded. The
builtin tables, the module's own entries and activated scoped entries are in no answer: the compile identity, the
source and the `scope` questions fix them.
-/
structure ImportIndex where
  /-- The imported tokens, each its own value. -/
  tokens : Lean.Data.Trie Token := {}
  /-- Per (category, table key, role 0 leading or 1 trailing), `Name.anonymous` the unindexed parsers' key: each
  imported module with parsers there, in import order, with its (declaration, priority) list in its entry order. -/
  grammar : PersistentHashMap (Name × Name × UInt8) (Array (Nat × Array (Name × Nat))) := {}
  /-- The (category, parser declaration) pairs and the (`Name.anonymous`, syntax node kind) pairs the imports list. -/
  members : PersistentHashMap (Name × Name) Unit := {}
  /-- Per category the imports declare, the first declarer's declaration and behaviour (`LeadingIdentBehavior.usageTag`),
  the one the tables keep (`addEntryImpl`). -/
  categories : PersistentHashMap Name (Name × UInt8) := {}
  deriving Inhabited

/-- `ix` with the evaluated entry `e` of the imported module of index `mod`, keyed as the tables key it. -/
def ImportIndex.add (ix : ImportIndex) (mod : Nat) : Entry → ImportIndex
  | .token tk => { ix with tokens := ix.tokens.insert tk tk }
  | .kind k => { ix with members := ix.members.insert (.anonymous, k) () }
  | .category c d b =>
    if ix.categories.contains c then ix else { ix with categories := ix.categories.insert c (d, b.usageTag) }
  | .parser c d leading p prio =>
    let ix := { ix with members := ix.members.insert (c, d) () }
    let role : UInt8 := if leading then 0 else 1
    ((p.info.tableKeys?).getD [.anonymous]).foldl (init := ix) fun ix k =>
      let rows := (ix.grammar.find? (c, k, role)).getD #[]
      let rows := match rows.back? with
        | some (m, es) => if m == mod then rows.pop.push (m, es.push (d, prio)) else rows.push (mod, #[(d, prio)])
        | Option.none => rows.push (mod, #[(d, prio)])
      { ix with grammar := ix.grammar.insert (c, k, role) rows }

/-- Module `mod`'s rows of the parser-table sections (`ModuleUsage.ParserRows`, all but `keyed`), from an index that
holds only that module's entries. -/
def ImportIndex.rowsOf (ix : ImportIndex) (mod : Nat) : ModuleUsage.ParserRows :=
  let grammar := ix.grammar.foldl (init := #[]) fun acc (c, k, r) rows =>
    match rows.find? (·.1 == mod) with
    | some (_, es) => acc.push (c, k, r, ModuleUsage.Answer.grammarItem es)
    | Option.none => acc
  let grammar := ix.members.foldl (init := grammar) fun acc (c, k) _ =>
    acc.push (c, k, 2, ModuleUsage.Answer.grammarMember)
  let categories := ix.categories.foldl (init := #[]) fun acc c (d, b) =>
    acc.push (c, ModuleUsage.Answer.categoryItem d b)
  { tokens := ix.tokens.values.qsort (· < ·), grammar := grammar.qsort ModuleUsage.grammarKeyLt
    categories := categories.qsort (Name.quickLt ·.1 ·.1) }

structure State where
  tokens      : TokenTable := {}
  kinds       : SyntaxNodeKindSet := {}
  categories  : ParserCategories := {}
  /-- What each imported module gave the tables (`ImportIndex`), while reads are recorded. -/
  imported    : ImportIndex := {}
  deriving Inhabited

end ParserExtension

open ParserExtension in
abbrev ParserExtension := ScopedEnvExtension OLeanEntry Entry State

private def ParserExtension.mkInitial : IO ParserExtension.State := do
  let tokens     ← builtinTokenTable.get
  let kinds      ← builtinSyntaxNodeKindSetRef.get
  let categories ← builtinParserCategoriesRef.get
  pure { tokens := tokens, kinds := kinds, categories := categories }

private def addTokenConfig (tokens : TokenTable) (tk : Token) : Except String TokenTable := do
  if tk == "" then throw "invalid empty symbol"
  else pure $ tokens.insert tk tk

def throwUnknownParserCategory {α} (catName : Name) : ExceptT String Id α :=
  throw s!"unknown parser category `{catName}`"

/-- The category `catName` of `categories`. Records the `category` question of `catName` (C1 row 27): whether it
exists, its declaration and its leading-identifier behaviour, which a caller's result can depend on. -/
def getCategory (categories : ParserCategories) (catName : Name) : Option ParserCategory :=
  -- usage selector: loaded
  noteUsageCategory catName (categories.find? catName)

def addLeadingParser (categories : ParserCategories) (catName declName : Name) (p : Parser) (prio : Nat) : Except String ParserCategories :=
  match getCategory categories catName with
  | Option.none =>
    throwUnknownParserCategory catName
  | some cat =>
    let kinds := cat.kinds.insert declName
    match p.info.tableKeys? with
    | some tks =>
      let tables := tks.foldl (init := cat.tables) fun tables tk =>
        { tables with leadingTable := tables.leadingTable.insert tk (p, prio) }
      pure $ categories.insert catName { cat with kinds, tables }
    | Option.none =>
      let tables := { cat.tables with leadingParsers := (p, prio) :: cat.tables.leadingParsers }
      pure $ categories.insert catName { cat with kinds, tables }

private def addTrailingParserAux (tables : PrattParsingTables) (p : TrailingParser) (prio : Nat) : PrattParsingTables :=
  match p.info.tableKeys? with
  | some tks =>
    tks.foldl (init := tables) fun tables tk =>
      { tables with trailingTable := tables.trailingTable.insert tk (p, prio) }
  | Option.none => { tables with trailingParsers := (p, prio) :: tables.trailingParsers }

def addTrailingParser (categories : ParserCategories) (catName declName : Name) (p : TrailingParser) (prio : Nat) : Except String ParserCategories :=
  match getCategory categories catName with
  | none     => throwUnknownParserCategory catName
  | some cat =>
    let kinds := cat.kinds.insert declName
    let tables := addTrailingParserAux cat.tables p prio
    pure $ categories.insert catName { cat with kinds, tables }

def addParser (categories : ParserCategories) (catName declName : Name)
    (leading : Bool) (p : Parser) (prio : Nat) : Except String ParserCategories := do
  match leading, p with
  | true, p  => addLeadingParser categories catName declName p prio
  | false, p => addTrailingParser categories catName declName p prio

def addParserTokens (tokenTable : TokenTable) (info : ParserInfo) : Except String TokenTable :=
  let newTokens := info.collectTokens []
  newTokens.foldlM addTokenConfig tokenTable

private def updateBuiltinTokens (info : ParserInfo) (declName : Name) : IO Unit := do
  checkBuiltinWrite ``updateBuiltinTokens
  let tokenTable ← builtinTokenTable.swap {}
  match addParserTokens tokenTable info with
  | Except.ok tokenTable => builtinTokenTable.set tokenTable
  | Except.error msg     => throw (IO.userError s!"invalid builtin parser `{privateToUserName declName}`, {msg}")

def ParserExtension.addEntryImpl (s : State) (e : Entry) : State :=
  match e with
  | Entry.token tk =>
    match addTokenConfig s.tokens tk with
    | Except.ok tokens => { s with tokens }
    | Except.error e   => panic! s!"ParserExtension.addEntryImpl: {e}"
  | Entry.kind k =>
    { s with kinds := s.kinds.insert k }
  | Entry.category catName declName behavior =>
    if s.categories.contains catName then s
    else { s with
           categories := s.categories.insert catName { declName, behavior } }
  | Entry.parser catName declName leading parser prio =>
    match addParser s.categories catName declName leading parser prio with
    | Except.ok categories => { s with categories }
    | Except.error e       => panic! s!"ParserExtension.addEntryImpl: {e}"

/-- Parser aliases for making `ParserDescr` extensible -/
inductive AliasValue (α : Type) where
  | const  (p : α)
  | unary  (p : α → α)
  | binary (p : α → α → α)

abbrev AliasTable (α) := NameMap (AliasValue α)

def registerAliasCore {α} (mapRef : IO.Ref (AliasTable α)) (aliasName : Name) (value : AliasValue α) : IO Unit := do
  unless (← initializing) do throw ↑"aliases can only be registered during initialization"
  if (← mapRef.get).contains aliasName then
    throw ↑s!"alias `{aliasName}` has already been declared"
  mapRef.modify (·.insert aliasName value)

def getAlias {α} (mapRef : IO.Ref (AliasTable α)) (aliasName : Name) : IO (Option (AliasValue α)) := do
  return (← mapRef.get).find? aliasName

def getConstAlias {α} (mapRef : IO.Ref (AliasTable α)) (aliasName : Name) : IO α := do
  match (← getAlias mapRef aliasName) with
  | some (AliasValue.const v)  => pure v
  | some (AliasValue.unary _)  => throw ↑s!"parser `{aliasName}` is not a constant, it takes one argument"
  | some (AliasValue.binary _) => throw ↑s!"parser `{aliasName}` is not a constant, it takes two arguments"
  | none   => throw ↑s!"parser `{aliasName}` was not found"

def getUnaryAlias {α} (mapRef : IO.Ref (AliasTable α)) (aliasName : Name) : IO (α → α) := do
  match (← getAlias mapRef aliasName) with
  | some (AliasValue.unary v) => pure v
  | some _ => throw ↑s!"parser `{aliasName}` does not take one argument"
  | none   => throw ↑s!"parser `{aliasName}` was not found"

def getBinaryAlias {α} (mapRef : IO.Ref (AliasTable α)) (aliasName : Name) : IO (α → α → α) := do
  match (← getAlias mapRef aliasName) with
  | some (AliasValue.binary v) => pure v
  | some _ => throw ↑s!"parser `{aliasName}` does not take two arguments"
  | none   => throw ↑s!"parser `{aliasName}` was not found"

abbrev ParserAliasValue := AliasValue Parser

structure ParserAliasInfo where
  declName : Name := .anonymous
  /-- Number of syntax nodes produced by this parser. `none` means "sum of input sizes". -/
  stackSz? : Option Nat := some 1
  /-- Whether arguments should be wrapped in `group(·)` if they do not produce exactly one syntax node. -/
  autoGroupArgs : Bool := stackSz?.isSome

builtin_initialize parserAliasesRef : IO.Ref (NameMap ParserAliasValue) ← IO.mkRef {}
builtin_initialize parserAlias2kindRef : IO.Ref (NameMap SyntaxNodeKind) ← IO.mkRef {}
builtin_initialize parserAliases2infoRef : IO.Ref (NameMap ParserAliasInfo) ← IO.mkRef {}

def getParserAliasInfo (aliasName : Name) : IO ParserAliasInfo := do
  return (← parserAliases2infoRef.get).getD aliasName {}

-- Later, we define macro `register_parser_alias` which registers a parser, formatter and parenthesizer
def registerAlias (aliasName declName : Name) (p : ParserAliasValue) (kind? : Option SyntaxNodeKind := none) (info : ParserAliasInfo := {}) : IO Unit := do
  registerAliasCore parserAliasesRef aliasName p
  if let some kind := kind? then
    parserAlias2kindRef.modify (·.insert aliasName kind)
  parserAliases2infoRef.modify (·.insert aliasName { info with declName })

instance : Coe Parser ParserAliasValue := { coe := AliasValue.const }
instance : Coe (Parser → Parser) ParserAliasValue := { coe := AliasValue.unary }
instance : Coe (Parser → Parser → Parser) ParserAliasValue := { coe := AliasValue.binary }

def isParserAlias (aliasName : Name) : IO Bool := do
  match (← getAlias parserAliasesRef aliasName) with
  | some _ => pure true
  | _      => pure false

def getSyntaxKindOfParserAlias? (aliasName : Name) : IO (Option SyntaxNodeKind) :=
  return (← parserAlias2kindRef.get).find? aliasName

def ensureUnaryParserAlias (aliasName : Name) : IO Unit :=
  discard $ getUnaryAlias parserAliasesRef aliasName

def ensureBinaryParserAlias (aliasName : Name) : IO Unit :=
  discard $ getBinaryAlias parserAliasesRef aliasName

def ensureConstantParserAlias (aliasName : Name) : IO Unit :=
  discard $ getConstAlias parserAliasesRef aliasName

unsafe def mkParserOfConstantUnsafe (constName : Name) (compileParserDescr : ParserDescr → ImportM Parser) : ImportM (Bool × Parser) := do
  let env  := (← read).env
  let opts := (← read).opts
  match env.find? constName with
  | none      => throw ↑s!"Unknown constant `{constName}`"
  | some info =>
    match info.type with
    | Expr.const `Lean.Parser.TrailingParser _ =>
      let p ← IO.ofExcept $ env.evalConst Parser opts constName
      pure ⟨false, p⟩
    | Expr.const `Lean.Parser.Parser _ =>
      let p ← IO.ofExcept $ env.evalConst Parser opts constName
      pure ⟨true, p⟩
    | Expr.const `Lean.ParserDescr _ =>
      let d ← IO.ofExcept $ env.evalConst ParserDescr opts constName
      let p ← compileParserDescr d
      pure ⟨true, p⟩
    | Expr.const `Lean.TrailingParserDescr _ =>
      let d ← IO.ofExcept $ env.evalConst TrailingParserDescr opts constName
      let p ← compileParserDescr d
      pure ⟨false, p⟩
    | _ => throw ↑s!"unexpected parser type at `{constName}` (`ParserDescr`, `TrailingParserDescr`, `Parser` or `TrailingParser` expected)"

@[implemented_by mkParserOfConstantUnsafe]
opaque mkParserOfConstantAux (constName : Name) (compileParserDescr : ParserDescr → ImportM Parser) : ImportM (Bool × Parser)

partial def compileParserDescr (categories : ParserCategories) (d : ParserDescr) : ImportM Parser :=
  let rec visit : ParserDescr → ImportM Parser
    | ParserDescr.const n                             => getConstAlias parserAliasesRef n
    | ParserDescr.unary n d                           => return (← getUnaryAlias parserAliasesRef n) (← visit d)
    | ParserDescr.binary n d₁ d₂                      => return (← getBinaryAlias parserAliasesRef n) (← visit d₁) (← visit d₂)
    | ParserDescr.node k prec d                       => return leadingNode k prec (← visit d)
    | ParserDescr.nodeWithAntiquot n k d              => return withCache k (nodeWithAntiquot n k (← visit d) (anonymous := true))
    | ParserDescr.sepBy p sep psep trail              => return sepBy (← visit p) sep (← visit psep) trail
    | ParserDescr.sepBy1 p sep psep trail             => return sepBy1 (← visit p) sep (← visit psep) trail
    | ParserDescr.trailingNode k prec lhsPrec d       => return trailingNode k prec lhsPrec (← visit d)
    | ParserDescr.symbol tk                           => return symbol tk
    | ParserDescr.nonReservedSymbol tk includeIdent   => return nonReservedSymbol tk includeIdent
    | ParserDescr.unicodeSymbol tk asciiTk preserve   => return unicodeSymbol tk asciiTk preserve
    | ParserDescr.parser constName                    => do
      let (_, p) ← mkParserOfConstantAux constName visit;
      pure p
    | ParserDescr.cat catName prec                    =>
      match getCategory categories catName with
      | some _ => pure $ categoryParser catName prec
      | none   => IO.ofExcept $ throwUnknownParserCategory catName
  visit d

def mkParserOfConstant (categories : ParserCategories) (constName : Name) : ImportM (Bool × Parser) :=
  mkParserOfConstantAux constName (compileParserDescr categories)

structure ParserAttributeHook where
  /-- Called after a parser attribute is applied to a declaration. -/
  postAdd (catName : Name) (declName : Name) (builtin : Bool) : AttrM Unit

builtin_initialize parserAttributeHooks : IO.Ref (List ParserAttributeHook) ← IO.mkRef {}

def registerParserAttributeHook (hook : ParserAttributeHook) : IO Unit := do
  parserAttributeHooks.modify fun hooks => hook::hooks

def runParserAttributeHooks (catName : Name) (declName : Name) (builtin : Bool) : AttrM Unit := do
  let hooks ← parserAttributeHooks.get
  hooks.forM fun hook => hook.postAdd catName declName builtin

builtin_initialize
  registerBuiltinAttribute {
    name  := `run_builtin_parser_attribute_hooks
    descr := "explicitly run hooks normally activated by builtin parser attributes"
    add   := fun decl stx _ => do
      Attribute.Builtin.ensureNoArgs stx
      runParserAttributeHooks Name.anonymous decl (builtin := true)
  }

builtin_initialize
  registerBuiltinAttribute {
    name  := `run_parser_attribute_hooks
    descr := "explicitly run hooks normally activated by parser attributes"
    add   := fun decl stx _ => do
      Attribute.Builtin.ensureNoArgs stx
      runParserAttributeHooks Name.anonymous decl (builtin := false)
  }

private def ParserExtension.OLeanEntry.toEntry (s : State) : OLeanEntry → ImportM Entry
  | token tk       => return Entry.token tk
  | kind k         => return Entry.kind k
  | category c d l => return Entry.category c d l
  | parser catName declName prio => do
    let (leading, p) ← mkParserOfConstant s.categories declName
    return Entry.parser catName declName leading p prio

builtin_initialize parserExtension : ParserExtension ← do
  -- the import callback evaluates each entry's declaration (`find?` and the interpreter record those reads) and looks
  -- up its category through the recording `getCategory`: it records what it reads (`recordedImport`)
  let ext ← registerScopedEnvExtensionWithPolicy (usagePolicy := { «scoped» := true, recordedImport := true }) {
    name            := `Lean.Parser.parserExtension
    mkInitial       := ParserExtension.mkInitial
    addEntry        := ParserExtension.addEntryImpl
    toOLeanEntry    := ParserExtension.Entry.toOLeanEntry
    ofOLeanEntry    := ParserExtension.OLeanEntry.toEntry
  }
  ext.registerImportIndexer fun s mod e => { s with imported := s.imported.add mod e }
  -- every insertion route checks a parser entry against the environment it goes into (`entryRefusal?`)
  ext.ext.registerEntryCheck fun env e => match e with
    | .global b | .scoped _ b => ParserExtension.entryRefusal? env b
  return ext

/-- The parser table's state in effect, read without the record of a whole read that `getState` makes: each reader
below records the precise question it asks (`token`, `grammar`, `category`). -/
private def parserStateRaw (env : Environment) : ParserExtension.State :=
  parserExtension.getStateRaw env

/-- Category `catName`, handed out whole: a read of the whole parser table (`getState`). -/
def getParserCategory? (env : Environment) (catName : Name) : Option ParserCategory :=
  (parserExtension.getState env).categories.find? catName

def isParserCategory (env : Environment) (catName : Name) : Bool :=
  (getCategory (parserStateRaw env).categories catName).isSome

/-- The declaration of category `catName`, if it exists. Records the `category` question of `catName`. -/
def getParserCategoryDeclName? (env : Environment) (catName : Name) : Option Name :=
  (getCategory (parserStateRaw env).categories catName).map (·.declName)

/-- Whether parser declaration `k` is one of category `catName`'s (`ParserCategory.kinds`). Records the `category`
question of `catName` and the `grammar` question of role 2 of (`catName`, `k`). -/
def isCategoryKind (env : Environment) (catName k : Name) : Bool :=
  match getCategory (parserStateRaw env).categories catName with
  | some cat =>
    -- usage selector: loaded
    noteUsageGrammar catName k 2 (cat.kinds.contains k)
  | Option.none => false

def addParserCategory (env : Environment) (catName declName : Name) (behavior : LeadingIdentBehavior) : Except String Environment := do
  if isParserCategory env catName then
    throwParserCategoryAlreadyDefined catName
  else
    return parserExtension.addEntry env <| ParserExtension.Entry.category catName declName behavior

def leadingIdentBehavior (env : Environment) (catName : Name) : LeadingIdentBehavior :=
  match getCategory (parserStateRaw env).categories catName with
  | Option.none => LeadingIdentBehavior.default
  | some cat => cat.behavior

unsafe def evalParserConstUnsafe (declName : Name) (evalFallback? : Option ParserFn := none) : ParserFn := fun ctx s => unsafeBaseIO do
  let categories := (parserStateRaw ctx.env).categories
  match (← (mkParserOfConstant categories declName { env := ctx.env, opts := ctx.options }).toBaseIO) with
  | .ok (_, p) =>
    -- We should manually register `p`'s tokens before invoking it as it might not be part of any syntax category (yet)
    return adaptUncacheableContextFn (fun ctx => { ctx with tokens := p.info.collectTokens [] |>.foldl (fun tks tk => tks.insert tk tk) ctx.tokens }) p.fn ctx s
  | .error e   =>
    if let some evalFallback := evalFallback? then
      return evalFallback ctx s
    else
      return s.mkUnexpectedError e.toString

@[implemented_by evalParserConstUnsafe]
opaque evalParserConst (declName : Name) (evalFallback? : Option ParserFn := none) : ParserFn

register_builtin_option internal.parseQuotWithCurrentStage : Bool := {
  defValue := false
  descr    := "(Lean bootstrapping) use parsers from the current stage inside quotations"
}

/-- Interpret `declName` if possible and inside a quotation, or else run `p`. The `ParserInfo` will always be taken from `p`. -/
def evalInsideQuot (declName : Name) : Parser → Parser := withFn fun f c s =>
  if c.quotDepth > 0 && !c.suppressInsideQuot && internal.parseQuotWithCurrentStage.get c.options && c.env.contains declName then
    adaptUncacheableContextFn (fun ctx =>
      { ctx with options := ctx.options.set `interpreter.prefer_native false })
      -- HACK: silently fall back to running compiled `f` on eval error, otherwise parser imported
      -- but not meta imported can lead to silent backtracking and confusing errors such as
      -- "unexpected token `by`". Note that the above `contains` already sets a silent fallback for
      -- "not imported at all".
      (evalParserConst (evalFallback? := some f) declName) c s
  else
    f c s

def addBuiltinParser (catName : Name) (declName : Name) (leading : Bool) (p : Parser) (prio : Nat) : IO Unit := do
  checkBuiltinWrite ``addBuiltinParser
  let p := evalInsideQuot declName p
  let categories ← builtinParserCategoriesRef.get
  let categories ← IO.ofExcept $ addParser categories catName declName leading p prio
  builtinParserCategoriesRef.set categories
  builtinSyntaxNodeKindSetRef.modify p.info.collectKinds
  updateBuiltinTokens p.info declName

def addBuiltinLeadingParser (catName : Name) (declName : Name) (p : Parser) (prio : Nat) : IO Unit :=
  addBuiltinParser catName declName true p prio

def addBuiltinTrailingParser (catName : Name) (declName : Name) (p : TrailingParser) (prio : Nat) : IO Unit :=
  addBuiltinParser catName declName false p prio

def mkCategoryAntiquotParser (kind : Name) : Parser :=
  mkAntiquot kind.toString kind (isPseudoKind := true)

-- helper decl to work around inlining issue https://github.com/leanprover/lean4/commit/3f6de2af06dd9a25f62294129f64bc05a29ea912#r41340377
@[inline] private def mkCategoryAntiquotParserFn (kind : Name) : ParserFn :=
  (mkCategoryAntiquotParser kind).fn

def categoryParserFnImpl (catName : Name) : ParserFn := fun ctx s =>
  let catName := if catName == `syntax then `stx else catName -- temporary Hack
  let categories := (parserStateRaw ctx.env).categories
  match getCategory categories catName with
  | some cat =>
    prattParser catName cat.tables cat.behavior (mkCategoryAntiquotParserFn catName) ctx s
  | none     => s.mkUnexpectedError ("unknown parser category '" ++ toString catName ++ "'")

builtin_initialize
  categoryParserFnRef.set categoryParserFnImpl

def addToken (tk : Token) (kind : AttributeKind) : AttrM Unit := do
  -- Recall that `ParserExtension.addEntry` is pure, and assumes `addTokenConfig` does not fail.
  -- So, we must run it here to handle exception. Its result never depends on the table.
  discard <| ofExcept <| addTokenConfig {} tk
  parserExtension.add (ParserExtension.Entry.token tk) kind

def addSyntaxNodeKind (env : Environment) (k : SyntaxNodeKind) : Environment :=
  parserExtension.addEntry env <| ParserExtension.Entry.kind k

/-- Whether `k` is a syntax node kind. Records the `grammar` question of role 2 of (`Name.anonymous`, `k`). -/
def isValidSyntaxNodeKind (env : Environment) (k : SyntaxNodeKind) : Bool :=
  let kinds := (parserStateRaw env).kinds
  -- accept any constant in stage 1 (i.e. when compiled by stage 0) so that
  -- we can add a built-in parser and its elaborator in the same stage
  -- usage selector: loaded
  noteUsageGrammar .anonymous k 2 (kinds.contains k) || (Internal.isStage0 () && env.contains k)

def getSyntaxNodeKinds (env : Environment) : List SyntaxNodeKind :=
  let kinds := (parserExtension.getState env).kinds
  kinds.foldl (fun ks k _ => k::ks) []

/-- The token table in effect. Every read of it records the `token` question it asks (`TokenTable`), so handing it out
records nothing. -/
def getTokenTable (env : Environment) : TokenTable :=
  (parserStateRaw env).tokens

/-- A module's exported global parser entries `entries` evaluated as an importer evaluates them (`OLeanEntry.toEntry`,
in an import context over `env`, whose categories it reads). Throws when a parser entry's declaration does not evaluate
in `env`. Only the usage writers call it, after the compile's reads are taken. -/
private def usageEntriesOf (env : Environment) (opts : Options) (entries : Array ParserExtension.OLeanEntry) :
    IO (Array ParserExtension.Entry) := do
  let s := parserStateRaw env
  entries.mapM fun e => (ParserExtension.OLeanEntry.toEntry s e) { env, opts }

/-- The parser-table rows (`ModuleUsage.ParserRows`, all but `keyed`) of a module's evaluated entries `entries`, in its
entry order, keyed by `ImportIndex.add`, which every importer's import index uses too, so that an importer's answer and
Lake's answer from these rows fold the same items. -/
private def usageRowsOfEntries (entries : Array ParserExtension.Entry) : ModuleUsage.ParserRows :=
  (entries.foldl (fun ix e => ix.add 0 e) ({} : ParserExtension.ImportIndex)).rowsOf 0

/-- `usageRowsOfEntries` of `usageEntriesOf`. -/
private def usageRowsOf (env : Environment) (opts : Options) (entries : Array ParserExtension.OLeanEntry) :
    IO ModuleUsage.ParserRows :=
  return usageRowsOfEntries (← usageEntriesOf env opts entries)

/-- The module's own exported global parser entries, in its entry order. -/
private def ownUsageEntries (env : Environment) : Array ParserExtension.OLeanEntry :=
  parserExtension.ownGlobalEntriesRaw env

/-- The usage writer's answer to `q`, a `token`, `grammar` or `category` question (C1 rows 25 to 27), in `env`: from
the import index of its parser table (`ImportIndex`), which only the imports fill; `moduleName i` names imported module
`i`. -/
private def usageAnswer (env : Environment) (moduleName : Nat → Name) (q : ModuleUsage.Question) : ModuleUsage.Digest :=
  let ix := (parserStateRaw env).imported
  match q.kind with
  | .token =>
    let w := ModuleUsage.tokenKey q
    let exts := ((ix.tokens.findPrefix w).filter (· != w)).qsort (· < ·) |>.eraseReps
    ModuleUsage.Answer.tokenAnswer (ix.tokens.matchPrefix w 0) exts
  | .grammar =>
    let (c, k) := (q.names[0]!, q.names[1]!)
    let role := (q.words[0]?.getD 0).toUInt8
    if role == 2 then
      ModuleUsage.Answer.member (if ix.members.contains (c, k) then #[(c, ModuleUsage.Answer.grammarMember)] else #[])
    else
      ModuleUsage.Answer.ordered <| ((ix.grammar.find? (c, k, role)).getD #[]).map fun (m, es) =>
        (moduleName m, ModuleUsage.Answer.grammarItem es)
  | .category =>
    ModuleUsage.Answer.first <| ((ix.categories.find? q.names[0]!).map fun (d, b) =>
      (q.names[0]!, ModuleUsage.Answer.categoryItem d b)).toArray
  | _ => ModuleUsage.Digest.absent

set_option linter.unusedVariables.funArgs false in
-- Note: `crlfToLf` preserves logical line and column numbers for each character.
def mkInputContext (input : String) (fileName : String)
    (normalizeLineEndings := true)
    (endPos := input.rawEndPos)
    (endPos_valid : endPos ≤ input.rawEndPos := by simp) :
    InputContext :=
  let text := FileMap.ofString input
  let next := if normalizeLineEndings then
    -- Convert the stop position to a line/column position so crlf translation doesn't invalidate it
    let endPos' := text.toPosition endPos
    let text := FileMap.ofString text.source.crlfToLf
    (text, text.ofPosition endPos')
  else
    (text, endPos)
  let text := next.1
  let endPos' := next.2
  if h : endPos' ≤ text.source.rawEndPos then
    .mk text.source fileName (fileMap := text) (endPos := endPos') (endPos_valid := h)
  else
    .mk text.source fileName (fileMap := text)

def mkParserState (input : String) : ParserState :=
  { cache := initCacheForInput input }

/-- convenience function for testing -/
def runParserCategory (env : Environment) (catName : Name) (input : String) (fileName := "<input>") : Except String Syntax :=
  let p := andthenFn whitespace (categoryParserFnImpl catName)
  let ictx := mkInputContext input fileName
  let s := p.run ictx { env, options := {} } (getTokenTable env) (mkParserState input)
  if !s.allErrors.isEmpty  then
    Except.error (s.toErrorMsg ictx)
  else if ictx.atEnd s.pos then
    Except.ok s.stxStack.back
  else
    Except.error ((s.mkError "end of input").toErrorMsg ictx)

def declareBuiltinParser (addFnName : Name) (catName : Name) (declName : Name) (prio : Nat) : CoreM Unit :=
  let val := mkAppN (mkConst addFnName) #[toExpr catName, toExpr declName, mkConst declName, mkRawNatLit prio]
  declareBuiltin declName val

def declareLeadingBuiltinParser (catName : Name) (declName : Name) (prio : Nat) : CoreM Unit :=
  declareBuiltinParser `Lean.Parser.addBuiltinLeadingParser catName declName prio

def declareTrailingBuiltinParser (catName : Name) (declName : Name) (prio : Nat) : CoreM Unit :=
  declareBuiltinParser `Lean.Parser.addBuiltinTrailingParser catName declName prio

def getParserPriority (args : Syntax) : Except String Nat :=
  match args.getNumArgs with
  | 0 => pure 0
  | 1 => match (args.getArg 0).isNatLit? with
    | some prio => pure prio
    | none => throw s!"Invalid parser attribute: Numeral expected, but found `{args.getArg 0}`"
  | _ => throw "Invalid parser attribute: No argument or numeral expected"

private def BuiltinParserAttribute.add (attrName : Name) (catName : Name)
    (declName : Name) (stx : Syntax) (kind : AttributeKind) : AttrM Unit := do
  let prio ← Attribute.Builtin.getPrio stx
  unless kind == AttributeKind.global do throwAttrMustBeGlobal attrName kind
  let decl ← getConstInfo declName
  match decl.type with
  | Expr.const `Lean.Parser.TrailingParser _ =>
    declareTrailingBuiltinParser catName declName prio
  | Expr.const `Lean.Parser.Parser _ =>
    declareLeadingBuiltinParser catName declName prio
  | _ => throwError "Unexpected type for parser declaration: Parsers must have type `Parser` or \
    `TrailingParser`, but `{.ofConstName declName}` has type{indentExpr decl.type}"
  declareBuiltinDocStringAndRanges declName
  runParserAttributeHooks catName declName (builtin := true)

/--
The parsing tables for builtin parsers are "stored" in the extracted source code.
-/
def registerBuiltinParserAttribute (attrName declName : Name)
    (behavior := LeadingIdentBehavior.default) (ref : Name := by exact decl_name%) : IO Unit := do
  let .str ``Lean.Parser.Category s := declName
    | throw (IO.userError "`declName` should be in Lean.Parser.Category")
  let catName := Name.mkSimple s
  addBuiltinParserCategory catName declName behavior
  registerBuiltinAttribute {
    ref             := ref
    name            := attrName
    descr           := "Builtin parser"
    add             := fun declName stx kind => liftM $ BuiltinParserAttribute.add attrName catName declName stx kind
    applicationTime := AttributeApplicationTime.afterCompilation
  }

/-- Throws the named error of a parser declaration that `env`, the environment its entry goes into, refuses
(`ParserExtension.entryRefusal?`): one it does not hold (`lean.parserDeclUnknown`), or, in a `module` file, one not
marked `meta` (`lean.parserDeclNotMeta`). -/
private def checkParserDecl (catName declName : Name) : AttrM Unit := do
  let env ← getEnv
  unless env.contains declName do
    throwNamedError lean.parserDeclUnknown m!"Cannot add parser `{.ofConstName declName}` to category `{catName}`: \
      it is not a declaration of this environment"
  if env.header.isModule && !isMarkedMeta env declName then
    throwNamedError lean.parserDeclNotMeta m!"Cannot add parser `{.ofConstName declName}` to category `{catName}`: \
      it must be marked as `meta`"

/--
Adds parser `p` of declaration `declName` to category `catName` with priority `prio`, through `kind` (global, scoped or
local): the only producer of a parser entry. It checks the declaration against the environment the entry goes into
(`lean.parserDeclUnknown`, `lean.parserDeclNotMeta`), since every importer evaluates the entry, and that the category
takes the parser.
-/
def addParserEntry (catName declName : Name) (leading : Bool) (p : Parser) (prio : Nat) (kind : AttributeKind) :
    AttrM Unit := do
  checkParserDecl catName declName
  match addParser (parserStateRaw (← getEnv)).categories catName declName leading p prio with
  | Except.error ex => throwError ex
  | Except.ok _     => parserExtension.add (ParserExtension.Entry.parser catName declName leading p prio) kind

private def ParserAttribute.add (_attrName : Name) (catName : Name) (declName : Name) (stx : Syntax) (attrKind : AttributeKind) : AttrM Unit := do
  let prio ← Attribute.Builtin.getPrio stx
  -- before the declaration is evaluated, which a non-`meta` one in a `module` file would fail without naming why
  checkParserDecl catName declName
  let env ← getEnv
  let categories := (parserStateRaw env).categories
  let p ← mkParserOfConstant categories declName
  let leading    := p.1
  let parser     := p.2
  let tokens     := parser.info.collectTokens []
  tokens.forM fun token => do
    try
      addToken token attrKind
    catch
      | Exception.error _   msg => throwError "invalid parser `{.ofConstName declName}`, {msg}"
      | ex => throw ex
  let kinds := parser.info.collectKinds {}
  kinds.forM fun kind _ => modifyEnv fun env => addSyntaxNodeKind env kind
  addParserEntry catName declName leading parser prio attrKind
  runParserAttributeHooks catName declName (builtin := false)

def mkParserAttributeImpl (attrName catName : Name) (ref : Name := by exact decl_name%) : AttributeImpl where
  ref                       := ref
  name                      := attrName
  descr                     := "parser"
  add declName stx attrKind := ParserAttribute.add attrName catName declName stx attrKind
  applicationTime           := AttributeApplicationTime.afterCompilation

/-- A builtin parser attribute that can be extended by users. -/
def registerBuiltinDynamicParserAttribute (attrName catName : Name) (ref : Name := by exact decl_name%) : IO Unit := do
  registerBuiltinAttribute (mkParserAttributeImpl attrName catName ref)

builtin_initialize
  registerAttributeImplBuilder `parserAttr fun ref args =>
    match args with
    | [DataValue.ofName attrName, DataValue.ofName catName] => pure $ mkParserAttributeImpl attrName catName ref
    | _ => throw "invalid parser attribute implementation builder arguments"

def registerParserCategory (env : Environment) (attrName catName : Name)
    (behavior := LeadingIdentBehavior.default) (ref : Name := by exact decl_name%) : IO Environment := do
  let env ← IO.ofExcept $ addParserCategory env catName ref behavior
  registerAttributeOfBuilder env `parserAttr ref [DataValue.ofName attrName, DataValue.ofName catName]

-- declare `term_parser` here since it is used everywhere via antiquotations

builtin_initialize registerBuiltinParserAttribute `builtin_term_parser ``Category.term

builtin_initialize registerBuiltinDynamicParserAttribute `term_parser `term

-- declare `command_parser` to break cyclic dependency
builtin_initialize registerBuiltinParserAttribute `builtin_command_parser ``Category.command

builtin_initialize registerBuiltinDynamicParserAttribute `command_parser `command

@[inline] def commandParser (rbp : Nat := 0) : Parser :=
  categoryParser `command rbp

private def withNamespaces (ids : Array Name) (addOpenSimple : Bool) : ParserFn → ParserFn := adaptUncacheableContextFn fun c =>
  let c := ids.foldl (init := c) fun c id =>
    let nss := ResolveName.resolveNamespace c.env c.currNamespace c.openDecls id
    let (env, openDecls) := nss.foldl (init := (c.env, c.openDecls)) fun (env, openDecls) ns =>
      let openDecls := if addOpenSimple then OpenDecl.simple ns [] :: openDecls else openDecls
      let env := parserExtension.activateScoped env ns
      (env, openDecls)
    { c with env, openDecls }
  let tokens := (parserStateRaw c.env).tokens
  { c with tokens }

def withOpenDeclFnCore (openDeclStx : Syntax) (p : ParserFn) : ParserFn := fun c s =>
  if openDeclStx.getKind == `Lean.Parser.Command.openSimple then
    withNamespaces (openDeclStx[0].getArgs.map fun stx => stx.getId) (addOpenSimple := true) p c s
  else if openDeclStx.getKind == `Lean.Parser.Command.openScoped then
    withNamespaces (openDeclStx[1].getArgs.map fun stx => stx.getId) (addOpenSimple := false) p c s
  else if openDeclStx.getKind == `Lean.Parser.Command.openOnly then
    -- It does not activate scoped attributes, nor affects namespace resolution
    p c s
  else if openDeclStx.getKind == `Lean.Parser.Command.openHiding then
    -- TODO: it does not activate scoped attributes, but it affects namespaces resolution of open decls parsed by `p`.
    p c s
  else
    p c s

/-- If the parsing stack is of the form `#[.., openCommand]`, we process the open command, and execute `p` -/
def withOpenFn (p : ParserFn) : ParserFn := fun c s =>
  if s.stxStack.size > 0 then
    let stx := s.stxStack.back
    if stx.getKind == `Lean.Parser.Command.open then
      withOpenDeclFnCore stx[1] p c s
    else
      p c s
  else
    p c s


@[inline] def withOpen : Parser → Parser := withFn withOpenFn

/-- If the parsing stack is of the form `#[.., openDecl]`, we process the open declaration, and execute `p` -/
def withOpenDeclFn (p : ParserFn) : ParserFn := fun c s =>
  if s.stxStack.size > 0 then
    let stx := s.stxStack.back
    withOpenDeclFnCore stx p c s
  else
    p c s

@[inline] def withOpenDecl : Parser → Parser := withFn withOpenDeclFn

/--
Converts the syntax of a value from a `set_option` to a `DataValue`, matching the forms accepted by
the `optionValue` parser. Returns `none` for an unrecognized value, in which case the option is left
unchanged during parsing and the error is reported during elaboration.
-/
private def optionValueToDataValue? (val : Syntax) : Option DataValue :=
  if let some s := val.isStrLit? then some (.ofString s)
  else if let some n := val.isNatLit? then some (.ofNat n)
  else if let .atom _ "true" := val then some (.ofBool true)
  else if let .atom _ "false" := val then some (.ofBool false)
  else none

/-- Sets the option named by `nameStx` to the value parsed from `valStx` in the parser context. -/
private def withSetOptionValueFnCore (nameStx valStx : Syntax) (p : ParserFn) : ParserFn :=
  match optionValueToDataValue? valStx with
  | some v =>
    adaptUncacheableContextFn (insertOption v) p
  | none => p
where
  insertOption v c := { c with
    options := c.options.insert nameStx.getId.eraseMacroScopes v
  }

/--
If the parsing stack's last element is a `set_option` command, then its value is set in the context
while parsing `p`.
-/
def withSetOptionFn (p : ParserFn) : ParserFn := fun c s =>
  if s.stxStack.size > 0 then
    let stx := s.stxStack.back
    if stx.getKind == `Lean.Parser.Command.set_option then
      withSetOptionValueFnCore stx[1] stx[3] p c s
    else
      p c s
  else
    p c s

@[inline] def withSetOption : Parser → Parser := withFn withSetOptionFn

/--
If the parsing stack ends with an the option name and value, then the option is set in the context
while parsing `p`. The value is the top of the stack and the name is the identifier two entries
below it.
-/
def withSetOptionValueFn (p : ParserFn) : ParserFn := fun c s =>
  let sz := s.stxStack.size
  if sz ≥ 3 then
    withSetOptionValueFnCore (s.stxStack.get! (sz - 3)) s.stxStack.back p c s
  else
    p c s

@[inline] def withSetOptionValue : Parser → Parser := withFn withSetOptionValueFn

/--
Helper environment extension that gives us access to built-in aliases in pure parser functions.
-/
builtin_initialize aliasExtension : EnvExtension (NameMap ParserAliasValue) ←
  registerEnvExtension parserAliasesRef.get

/-- Result of resolving a parser name. -/
inductive ParserResolution where
  /-- Reference to a category. -/
  | category (cat : Name)
  /--
  Reference to a parser declaration in the environment.  A `(Trailing)ParserDescr` if `isDescr` is
  true.
  -/
  | parser (decl : Name) (isDescr : Bool)
  /--
  Reference to a parser alias. Note that as aliases are built-in, a corresponding declaration may
  not be in the environment (yet).
  -/
  | alias (p : ParserAliasValue)

/-- Resolve the given parser name and return a list of candidates. -/
private def resolveParserNameCore (env : Environment) (opts : Options) (currNamespace : Name)
    (openDecls : List OpenDecl) (ident : Ident) : List ParserResolution := Id.run do
  let ⟨.ident (val := val) (preresolved := pre) ..⟩ := ident | return []

  let rec isParser (name : Name) : Option Bool :=
    (env.find? name).bind fun ci =>
      match ci.type with
      | .const ``Parser _ | .const ``TrailingParser _ => some false
      | .const ``ParserDescr _ | .const ``TrailingParserDescr _ => some true
      | _ => none

  for pre in pre do
    if let .decl n [] := pre then
      if let some isDescr := isParser n then
        return [.parser n isDescr]

  let erased := val.eraseMacroScopes

  if isParserCategory env erased then
    return [.category erased]

  let resolved ← ResolveName.resolveGlobalName env opts currNamespace openDecls val |>.filterMap fun
    | (name, []) => (isParser name).map fun isDescr => .parser name isDescr
    | _ => none
  unless resolved.isEmpty do
    return resolved

  -- Aliases are considered global declarations and so should be tried after scope-aware resolution
  if let some alias := aliasExtension.getState env |>.find? erased then
    return [.alias alias]

  return []

/-- Resolve the given parser name and return a list of candidates. -/
def ParserContext.resolveParserName (ctx : ParserContext) (id : Ident) (unsetExporting := false) : List ParserResolution :=
  let env := if unsetExporting then ctx.env.setExporting false else ctx.env
  Parser.resolveParserNameCore env ctx.options ctx.currNamespace ctx.openDecls id

/-- Resolve the given parser name and return a list of candidates. -/
def resolveParserName (id : Ident) : CoreM (List ParserResolution) :=
  return resolveParserNameCore (← getEnv) (← getOptions) (← getCurrNamespace) (← getOpenDecls) id

def parserOfStackFn (offset : Nat) : ParserFn := fun ctx s => Id.run do
  let stack := s.stxStack
  if stack.size < offset + 1 then
    return s.mkUnexpectedError ("failed to determine parser using syntax stack, stack is too small")
  let parserName@(.ident ..) := stack.get! (stack.size - offset - 1)
    | s.mkUnexpectedError ("failed to determine parser using syntax stack, the specified element on the stack is not an identifier")
  let iniSz := s.stackSize
  let s ← match ctx.resolveParserName ⟨parserName⟩ (unsetExporting := true) with
    | [.category cat] =>
      categoryParserFn cat ctx s
    | [.parser parserName _] =>
      adaptUncacheableContextFn (fun ctx =>
        -- static quotations such as `(e) do not use the interpreter unless the above option is set,
        -- so for consistency neither should dynamic quotations using this function
        { ctx with options := ctx.options.set `interpreter.prefer_native (!internal.parseQuotWithCurrentStage.get ctx.options) })
        (evalParserConst parserName) ctx s
    | [.alias alias] =>
      match alias with
      | .const p => p.fn ctx s
      | _ =>
        return s.mkUnexpectedError s!"parser alias {parserName}, must not take parameters"
    | _::_::_ => return s.mkUnexpectedError s!"ambiguous parser name {parserName}"
    | [] => return s.mkUnexpectedError s!"unknown parser {parserName}"
  if !s.hasError && s.stackSize != iniSz + 1 then
    return s.mkUnexpectedError "expected parser to return exactly one syntax object"
  s

def parserOfStack (offset : Nat) (prec : Nat := 0) : Parser where
  fn := adaptCacheableContextFn ({ · with prec }) (parserOfStackFn offset)

end Parser
end Lean
