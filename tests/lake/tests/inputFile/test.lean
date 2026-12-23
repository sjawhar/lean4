import Std.Data.HashMap

def foo := include_str "inputs" / "foo.txt"
def bar := include_str "inputs" / "barz" / "bar.txt"
def baz := include_str "inputs" / "barz" / "baz.txt"
def boo := include_str "inputs" / "barz" / "bam" / "boo.txt"

def inputs : Std.HashMap String String :=
  (∅ : Std.HashMap ..)
  |>.insert "foo" foo
  |>.insert "bar" bar
  |>.insert "baz" baz
  |>.insert "boo" boo

def main (args : List String) : IO Unit := do
  if args.isEmpty then
    IO.print foo
    IO.print bar
    IO.print baz
    IO.print boo
  else
    let input :: [] := args
      | throw <| .userError "USAGE: lake exe test [input]"
    let some value := inputs[input]?
      | throw <| .userError s!"error: unknown input '{input}'"
    IO.print value
