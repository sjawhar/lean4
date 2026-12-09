import Test.A
import Test.B

/-! Test equal results of one-shot and retained builds with independent dependencies (LINUX-3136). -/

def result : Nat := testA + testB
