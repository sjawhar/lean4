import Test.A
import Test.B

/-! Test equal results of one-shot and retained builds with independent dependencies. -/

def result : Nat := testA + testB
