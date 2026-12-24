/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Build.Usage.Contracts

/-!
# The control (C4): the store's `ctl/cutoff`
-/

open Lean

namespace Lake.Usage

/-- `ctl/cutoff` (C4). Disabling sets `enabled := false` and raises `generation`; enabling raises it again. -/
public structure Control where
  enabled : Bool := true
  generation : Nat := 0
  reason : Option String := none
  commit : Option String := none
  toolchain : Option String := none
  changedAt : Option String := none

def controlKeys : Array String := #["at", "commit", "enabled", "generation", "reason", "toolchain"]

public def Control.toJson (c : Control) : Json :=
  Json.mkObj [("enabled", Lean.toJson c.enabled), ("generation", Lean.toJson c.generation),
    ("reason", optJson c.reason), ("commit", optJson c.commit), ("toolchain", optJson c.toolchain),
    ("at", optJson c.changedAt)]

public def Control.fromJson? (j : Json) : Except String Control := do
  exactKeys "ctl/cutoff" j controlKeys
  return {
    enabled := ← j.getObjValAs? Bool "enabled"
    generation := ← j.getObjValAs? Nat "generation"
    reason := ← optField j "reason"
    commit := ← optField j "commit"
    toolchain := ← optField j "toolchain"
    changedAt := ← optField j "at"
  }

end Lake.Usage
