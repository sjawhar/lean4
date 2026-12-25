/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module
prelude
public import Lean.Util.ModuleUsage.Question
public section

/-!
The items of the parser-table and keyed-table questions (C1 rows 25 to 28: `token`, `grammar`, `category`, `keyed`),
which a module's own entries give, and how a module's rows of them compute. The compile's writer (from the import
index the tables keep, `Lean.Parser.ParserExtension.ImportIndex`), the contribution writer (from the module's own
entries) and Lake's answerer (from the `.qcontrib` sections 25 to 28) build every item with these definitions, so that
the self-check compares like with like (D8).
-/

namespace Lean.ModuleUsage

/-- Whether questions of kind `k` ask of the parser table or a keyed attribute table (C1 rows 25 to 28). -/
def QKind.isParserTable : QKind → Bool
  | .token | .grammar | .category | .keyed => true
  | _ => false

/-- The role word of a `grammar` question: 0 leading, 1 trailing, 2 member. -/
abbrev GrammarRole := UInt8

/-- A module's rows of the four parser-table sections in one view, before the view is attached: its exported global
token entries; per (category, key, role) its item (`Answer.grammarItem` for roles 0 and 1, `Answer.grammarMember` for
role 2); per category it declares, its item (`Answer.categoryItem`); per (keyed table, key), its item
(`Answer.keyedItem`). Each array sorted by key (`Name.quickLt` of each name in turn, then the role), each key once. -/
structure ParserRows where
  tokens : Array String := #[]
  grammar : Array (Name × Name × GrammarRole × Digest) := #[]
  categories : Array (Name × Digest) := #[]
  keyed : Array (Name × Name × Digest) := #[]
  deriving Inhabited

namespace Answer

/-- A module's `grammar` item for roles 0 and 1 (C1 row 26): its (declaration, priority) list under the key, in its
entry order. -/
def grammarItem (entries : Array (Name × Nat)) : Digest :=
  tagged "grammar" (·.varray entries fun e (d, p) => e.name d |>.nat p)

/-- A module's `grammar` item for role 2: it lists the key (a parser declaration of the category, or a syntax node
kind). -/
def grammarMember : Digest := tagged "grammar.member" id

/-- A module's `category` item (C1 row 27): the category's declaration and its leading-identifier behaviour's tag. -/
def categoryItem (decl : Name) (behavior : UInt8) : Digest := tagged "category" (·.name decl |>.u8 behavior)

/-- A module's `keyed` item (C1 row 28): its declarations under the key, in its entry order. -/
def keyedItem (decls : Array Name) : Digest := tagged "keyed" (·.varray decls Enc.name)

/-- The answer of a `token` question (C1 row 25) of key `w`: the longest imported token that is a prefix of `w`, and
the imported tokens that have `w` as a proper prefix, in byte order, each once; `Digest.absent` when there is neither
(R1). A set answer: which module gives a token, and in what order, never counts. -/
def tokenAnswer (longest? : Option String) (extensions : Array String) : Digest :=
  if longest?.isNone && extensions.isEmpty then .absent
  else tagged "token" (·.opt longest? Enc.str |>.varray extensions Enc.str)

/-- The item a module's token row gives the `token` question of that very token: it gives the token. Lake folds the
holders of every prefix of a question's key and of every token that extends it into the answer (`tokenAnswerOf`). -/
def tokenRow : Digest := tagged "tokenRow" id

end Answer

/-- The string a `token` question's key names (`Name.mkSimple w`). -/
def tokenKey (q : Question) : String :=
  match q.names[0]? with
  | some (.str .anonymous w) => w
  | _ => ""

/-- The prefixes of `w` that end at a code point boundary, longest first, `w` itself included and `""` excluded: the
strings a token that is a prefix of `w` can be. -/
def tokenPrefixes (w : String) : Array String := Id.run do
  let mut out := #[]
  let mut acc := ""
  for c in w.toList do
    acc := acc.push c
    out := out.push acc
  return out.reverse

/-- The `token` answer of `w` from the imported tokens that `isImported` says some closure module gives, and
`extensions`, the imported tokens that have `w` as a prefix (`w` itself among them or not). -/
def tokenAnswerOf (w : String) (isImported : String → Bool) (extensions : Array String) : Digest :=
  let longest? := (tokenPrefixes w).find? isImported
  let exts := (extensions.filter (· != w)).qsort (· < ·) |>.eraseReps
  Answer.tokenAnswer longest? exts

/-- `rows` grouped by key: `entries` in their order, each as (key, value), give per key the values in that order; keys
sorted by `lt`. -/
def groupByKey {κ α : Type} [BEq κ] [Hashable κ] (entries : Array (κ × α)) (lt : κ → κ → Bool) : Array (κ × Array α) :=
  Id.run do
    let mut idx : Std.HashMap κ Nat := {}
    let mut groups : Array (κ × Array α) := #[]
    for (k, a) in entries do
      match idx[k]? with
      | some i => groups := groups.modify i fun (k, as) => (k, as.push a)
      | none =>
        idx := idx.insert k groups.size
        groups := groups.push (k, #[a])
    return groups.qsort fun a b => lt a.1 b.1

/-- The order of `grammar` keys: category, key, role. -/
def grammarKeyLt (a b : Name × Name × GrammarRole) : Bool :=
  Name.quickLt a.1 b.1 || (a.1 == b.1 && (Name.quickLt a.2.1 b.2.1 || (a.2.1 == b.2.1 && a.2.2 < b.2.2)))

/-- The order of two-name keys. -/
def namePairLt (a b : Name × Name) : Bool :=
  Name.quickLt a.1 b.1 || (a.1 == b.1 && Name.quickLt a.2 b.2)

end Lean.ModuleUsage
