/-!
The control of `ShortWrite.c`, run with `lean --run` in the directory where it writes: `IO.FS.writeFile` leaves a file
without its last byte and reports nothing, and a write that is flushed reports the refused bytes.
-/

def main : IO Unit := do
  IO.FS.writeFile "unchecked.txt" "0123456789"
  let h ← IO.FS.Handle.mk "flushed.txt" .write
  h.putStr "0123456789"
  try
    h.flush
    IO.println "flushed: no error"
  catch e =>
    IO.println s!"flushed: error: {e}"
