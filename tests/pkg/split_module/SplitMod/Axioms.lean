module

public import SplitMod.Basic
public import SplitMod.Sorry

/-! A plain importer of a split module holds no proof of its deferred declarations: `#print axioms`
reports each as unknown rather than as an axiom or as discharged. -/

/--
info: 'f_pos' depends on imported declarations whose bodies are not loaded, so its axioms are unknown here; `import all` their modules to load them: [f,
 f_pos]
-/
#guard_msgs in
#print axioms f_pos

public theorem usesFPos (n : Nat) : 0 < f n := f_pos n

/--
info: 'usesFPos' depends on imported declarations whose bodies are not loaded, so its axioms are unknown here; `import all` their modules to load them: [f,
 f_pos]
-/
#guard_msgs in
#print axioms usesFPos

-- A proof by `sorry` in a private file is not visible here, and is not reported as discharged: the
-- public file could not know the axioms of `usesSorryThm`, which uses `sorryThm`, and stored none.
/--
info: 'usesSorryThm' depends on imported declarations whose bodies are not loaded, so its axioms are unknown here; `import all` their modules to load them: [usesSorryThm]
-/
#guard_msgs in
#print axioms usesSorryThm

-- `g` is exposed, but its value calls `f`, whose value lives in the private file.
/--
info: 'g' depends on imported declarations whose bodies are not loaded, so its axioms are unknown here; `import all` their modules to load them: [f]
-/
#guard_msgs in
#print axioms g

-- A declaration with no split-module dependency reports as before.
public def plain : Nat := 1

/-- info: 'plain' does not depend on any axioms -/
#guard_msgs in
#print axioms plain
