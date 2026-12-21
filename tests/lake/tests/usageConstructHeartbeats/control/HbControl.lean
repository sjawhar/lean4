/-!
The absolute controls of LINUX-2693's getter heartbeat microprobe (hbprobe-r4, Job `linux2693-hbprobe-lzg4z`, generated
`Probe.lean` sha256 48a7b42f…; the tester's recompute: dispatch://LINUX-2693/artifact/tester-hbprobe-r4-recompute-tar-gz),
which LINUX-4034's c-heartbeats check names as its probe: `control.empty` (`empty`, no allocation: 0 heartbeats per call)
and `control.small` (`allocateOne`, one `Token` constructor: exactly 1 heartbeat per call). The functions, the step,
the loop and the measured bracket are the probe's (`Probe.lean` and `run.py`'s generated declarations), compiled
natively. Each line printed is `PATH N REPEAT BEFORE AFTER CHECKSUM`; ../test.sh fits each path's per-call slope.
-/

@[export hbprobe_empty, noinline, never_extract] def empty (_ : Nat) : Nat := 0

structure Token where
  value : Nat
  mark : Nat

@[export hbprobe_allocate_one, noinline, never_extract] def allocateOne (i : Nat) : Token := ⟨i, i⟩

@[export hbprobe_consume_token, noinline] def consumeToken (token : Token) : Nat := token.value + token.mark

@[export hbcontrol_step_empty, noinline, never_extract]
def stepEmpty (i : Nat) : Nat :=
  let value := empty i
  value + i

@[export hbcontrol_step_small, noinline, never_extract]
def stepSmall (i : Nat) : Nat :=
  let value := allocateOne i
  consumeToken value + i

@[export hbcontrol_loop_empty, noinline]
def loopEmpty : Nat → Nat → Nat
  | 0, acc => acc
  | n + 1, acc => loopEmpty n (acc + stepEmpty (n + 1))

@[export hbcontrol_loop_small, noinline]
def loopSmall : Nat → Nat → Nat
  | 0, acc => acc
  | n + 1, acc => loopSmall n (acc + stepSmall (n + 1))

@[export hbcontrol_invoke_empty, noinline]
def invokeEmpty (n : Nat) : BaseIO Nat := pure (loopEmpty n 0)

@[export hbcontrol_invoke_small, noinline]
def invokeSmall (n : Nat) : BaseIO Nat := pure (loopSmall n 0)

@[noinline]
def measureControl (invoke : Nat → BaseIO Nat) (n : Nat) : BaseIO (Nat × Nat × Nat) := do
  let before ← IO.getNumHeartbeats
  let checksum ← invoke n
  let after ← IO.getNumHeartbeats
  return (before, after, checksum)

def main : IO Unit := do
  for (path, invoke) in [("control.empty", invokeEmpty), ("control.small", invokeSmall)] do
    for repeat_ in [0, 1, 2] do
      for n in [0, 1, 10, 100, 1000, 10000] do
        let (before, after, checksum) ← measureControl invoke n
        IO.println s!"{path} {n} {repeat_} {before} {after} {checksum}"
