/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lean.Util.ModuleUsage
import Lean.Parser.Extension
import Init.While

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
The reason a compile that read its source outside the runs it records gives for keeping nothing (`SourceRecord.whole`),
as every verdict reports it: `whole: <its reasons>`. `none` where the compile recorded every read.
-/
public def wholeReason? (record : SourceRecord) : Option String :=
  if record.whole.isEmpty then none else some s!"whole: {", ".intercalate record.whole.toList}"

/--
The digest of the normalized source `source` with the bytes the compile `record` describes never read replaced by
their class: a newline stays a newline, and every other code point becomes a marker of its UTF-8 width (which fixes
its UTF-16 width too), so a masked byte can differ only where nothing read it and nothing moves. Masks only inside
the comment runs `record` lists and its unparsed tail, and never a code point any of its reads touches.

`Error` if the record cannot describe `source`: `whole: <its reasons>` for a compile that read the whole source
(`wholeReason?`), `length` for a text of another byte length, `no-record` for a record this Lake cannot read against
it (a run outside the tail, runs out of order, a read run out of order, a range that cuts a code point).
-/
public def mask (source : String) (record : SourceRecord) : Except String Digest := do
  if let some reason := wholeReason? record then throw reason
  unless record.bytes == source.utf8ByteSize do throw "length"
  unless record.tail ≤ record.bytes do throw "no-record"
  let mut readEnd := 0
  for (first, last) in record.reads do
    unless readEnd ≤ first && first < last && last ≤ record.bytes do throw "no-record"
    readEnd := last
  let mut bytes := source.toUTF8
  let mut read := 0
  let mut previous := 0
  -- the comment runs in source order, then the unparsed tail
  for k in [0:record.comments.size + 1] do
    let run := record.comments[k]?
    if let some c := run then
      unless c.start < c.stop && c.stop ≤ record.tail do throw "no-record"
    let start := run.map (·.start) |>.getD record.tail
    let stop := run.map (·.stop) |>.getD record.bytes
    unless previous ≤ start do throw "no-record"
    previous := stop
    let mut i := start
    while i < stop do
      -- a position inside a code point would read as the default character
      unless bytes[i]! &&& 0xc0 != 0x80 do throw "no-record"
      let c := (⟨i⟩ : String.Pos.Raw).get source
      let width := c.utf8Size
      unless i + width ≤ stop do throw "no-record"
      while record.reads[read]?.any (·.2 ≤ i) do read := read + 1
      unless record.reads[read]?.any (·.1 < i + width) do
        bytes := bytes.set! i (if c == '\n' then '\n'.toUInt8 else width.toUInt8)
        for j in [i + 1 : i + width] do bytes := bytes.set! j 0
      i := i + width
  return Digest.ofBytes bytes

/--
Lake's source verdict for the normalized text `source` against the record `record` of a compile whose masked source
digest is `expected` (the `.usekey`'s `smask`): `ok` when the new text gives that compile the bytes it read.

`changed retained bytes` when a byte the compile read changed, or an unread byte changed its class (`mask`);
`relex at <byte>` when Lean's `whitespace`, started at a recorded run's first byte with the whole text as its input
bound, does not stop where the compile stopped, errors, or the run no longer opens the kind of comment the record
names (`Lean.ModuleUsage.SourceCommentOpener.classify?`, the rule that put the run in the record). The unparsed tail
is not lexed: no token of the compile reaches it.
-/
public def check (source : String) (record : SourceRecord) (expected : Digest) :
    IO (Except String Unit) := do
  match mask source record with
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
