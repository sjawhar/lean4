module

/-! In a module that postpones its code generation, `leanir` compiles each declaration with the
options in effect at the declaration, as a compile during elaboration does: here
`set_option compiler.extract_closed false in` overrides the library's `compiler.extract_closed`, so
`declOptG` gets no extracted closed term. (`textTree` of machcsl-riscv's `Linux.Image.KernelTree`
needs its own `set_option maxRecDepth` in the same way.) -/

@[expose] public section

set_option compiler.extract_closed false in
def declOptG (n : Nat) : Nat := n + (List.range 10).length

end
