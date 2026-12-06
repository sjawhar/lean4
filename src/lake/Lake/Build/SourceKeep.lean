/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lean.Util.ModuleUsage
import Lean.Parser.Extension

/-!
# Lake's source verdict

Lake's verdict of a module's new source text against the record of the compile whose outputs are present
(`Lean.ModuleUsage.SourceRecord`, which Lean writes into the module's `.usage`): `same` when the new text gives that
compile the bytes it read, at the byte offsets it read them, and `differs` with a reason otherwise.

A text that the verdict calls `same` keeps every token's bytes and every token's byte offset, so the compile of the
new text reads what the compile of the old one read: only the bytes of a comment run or of the unparsed tail that the
old compile never read may differ, and each of them keeps its class, so that no position moves.
-/

namespace Lake.SourceKeep

open Lean ModuleUsage

/--
Lake's source verdict for the normalized text `source` against the record `record` of a compile whose masked source
digest is `expected` (the `.usekey`'s `smask`): `ok` when the new text gives that compile the bytes it read.

`changed retained bytes` when a byte the compile read changed, or an unread byte changed its class (`SourceRecord.mask`);
`relex at <byte>` when Lean's `whitespace`, started at a recorded run's first byte with the whole text as its input
bound, does not stop where the compile stopped, errors, or the run no longer opens the kind of comment the record
names (`Lean.ModuleUsage.SourceCommentOpener.classify?`, the rule that put the run in the record). The unparsed tail
is not lexed: no token of the compile reaches it.
-/
public def check (source : String) (record : SourceRecord) (expected : Digest) :
    IO (Except String Unit) := do
  match record.mask source with
  | .error reason => return .error reason
  | .ok digest => unless digest == expected do return .error "changed retained bytes"
  if record.comments.isEmpty then return .ok ()
  let byteAt (i : Nat) : UInt8 :=
    if h : (⟨i⟩ : String.Pos.Raw) < source.rawEndPos then source.getUTF8Byte ⟨i⟩ h else 0
  -- `whitespace` scans as the compile's did only with the whole text as its bound and no error before it. It reads
  -- the input string and that bound alone, so the line table of a `FileMap` would be built and never read.
  let ictx := Parser.InputContext.mk source "<source keep>" (fileMap := default)
  let pmctx : Parser.ParserModuleContext := {env := ← mkEmptyEnvironment, options := {}}
  let state := Parser.mkParserState source
  for c in record.comments do
    let scan := Parser.whitespace.run ictx pmctx {} {state with pos := ⟨c.start⟩}
    if scan.hasError || scan.pos.byteIdx != c.stop ||
        SourceCommentOpener.classify? byteAt c.start c.stop != some c.opener then
      return .error s!"relex at {c.start}"
  return .ok ()

end Lake.SourceKeep
