module

import Client.Use
import Dep.Helper

/-! Links the native code of `Client.Use`, which calls helpers of `Dep.Helper` in package `dep`, with
that of `Dep.Helper`, and runs code of `Dep.Helper`. -/

public def main : IO Unit := IO.println (wrapD 2)
