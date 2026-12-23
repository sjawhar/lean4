/-!
Reads two files that no `needs` declares: one outside every input target, and one in `barz` that its filter leaves
out.
-/

def untraced := include_str "inputs" / "untraced.txt"
def untracedBarz := include_str "inputs" / "barz" / "untraced.txt"

def main : IO Unit := do
  IO.print untraced
  IO.print untracedBarz
