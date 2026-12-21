#!/usr/bin/env bash
# LINUX-2693: output that an import callback writes while N imports M (a `dbgTrace` in a fold, a `panic!` on an entry
# it does not expect, a message from a scoped extension's `finalizeImport`) is part of N's compile output, which Lake
# replays for a kept N. Such a callback is the registrant's own code, so the import of an extension registered by a
# workspace records a read of its imported entries, whatever the simple helpers' default policy says: an edit of the
# entries compiles N again, and N's output is a fresh build's. The cases are the red-team lane RedChannels'
# (RedChannels-01, -06), with a callback that starts printing and one that stops; each but the controls kept a stale N
# on the first sealed-reads round (86e72731f7).
#
# Cases (CASES, default all), each with the outcome it requires:
#   dbgtrace        NO GAP  E's simple extension (`registerSimplePersistentEnvExtension`) has an `addImportedFn` that
#                           writes `EXT-SEEN <count of imported entries>` with `dbgTrace`; M adds entries; N imports M
#                           and reads nothing of it; the edit adds an entry
#   panic           NO GAP  E's simple scoped extension's `addEntry`, which the import runs on every imported entry,
#                           panics on the entry "m2", which the edit adds
#   finalizeimport  NO GAP  E's simple scoped extension's `finalizeImport` writes `FIN-SEEN <entry count>`
#   startsprint     NO GAP  E's simple extension's callback writes `CB-SAYS loud` only when an imported entry is
#                           "loud", which the edit adds
#   stopsprint      NO GAP  the same callback; M has the entry "loud" and the edit removes it (startsprint and
#                           stopsprint are dbgtrace's two directions)
#   panicstop       NO GAP  panic's extension; M has the entry "m2", so the import panics, and the edit removes it
#   finstart        NO GAP  E's simple scoped extension's `finalizeImport` writes `FIN-SAYS loud` only when the state
#                           holds "loud", which the edit adds
#   finstop         NO GAP  the same; M has "loud" and the edit removes it
#   genericprint    NO GAP  control: a generic extension, whose callback is not declared pure, writes `GEXT-SEEN`
#   initprint       NO GAP  control: M's `initialize` blocks print at N's import; the edit adds one
#   initchange      NO GAP  control: M's `initialize` prints the value of `T.msg`; the edit changes the value
#   stateread       NO GAP  control: E's simple extension prints nothing; N logs its state
#   precompiled     NO GAP  dbgtrace's extension in a precompiled workspace library (TK, `precompileModules`), whose
#                           initializers run when Lake hands the library to `lean` (`--load-dynlib` runs them at the
#                           import, `--plugin` while options load): its registration is the workspace's all the same
#   precompiledctl  NO GAP  control: the generic extension of genericprint in the precompiled library
#   heartbeats      KEPT    N prints `IO.getNumHeartbeats` (RedChannels-04): the edit gives M a `@[simp]` theorem N does
#                           not read. The count starts at the end of the import, so it does not grow with what the
#                           import allocated, and a fresh build prints what the kept N printed
: "${CASES=dbgtrace panic finalizeimport startsprint stopsprint panicstop finstart finstop genericprint initprint initchange stateread precompiled precompiledctl heartbeats}"
here=$(cd "$(dirname "$0")" && pwd)

required() { case "$1" in heartbeats) echo KEPT ;; *) echo "NO GAP" ;; esac; }

extract() {
  case "$1" in
    dbgtrace|precompiled) grep -oE 'EXT-SEEN [0-9]+' | sort -t' ' -k2,2n | tail -n 1 ;;
    panic|panicstop) if grep -q 'PANIC-SEEN'; then echo panicked; else echo quiet; fi ;;
    finstart|finstop) if grep -q 'FIN-SAYS loud'; then echo loud; else echo quiet; fi ;;
    finalizeimport) grep -oE 'FIN-SEEN [0-9]+' | sort -t' ' -k2,2n | tail -n 1 ;;
    startsprint|stopsprint) if grep -q 'CB-SAYS loud'; then echo loud; else echo quiet; fi ;;
    genericprint|precompiledctl) grep -oE 'GEXT-SEEN [0-9]+' | sort -t' ' -k2,2n | tail -n 1 ;;
    initprint|initchange) grep -oE 'INIT-SAYS [a-z0-9]+' | sort -u ;;
    stateread) grep -oE 'STATE .*' | tail -n 1 ;;
    heartbeats) grep -oE 'HB [0-9]+' | tail -n 1 ;;
  esac
}

# A precompiled case runs as it should only when Lake built TK's native library for its importers' `lean` (a shared
# library in the package's build directory; Lake builds one for a module only to hand it to an importer's compile)
precondition() {
  case "$1" in
    precompiled*) find "${2%.out}/.lake/build" \( -name '*.so' -o -name '*.dylib' -o -name '*.dll' \) | grep -q . ;;
    *) true ;;
  esac
}

mk() {
  pkg "$1"
  printf 'import T.M\ntheorem T.n1 : True := trivial\n' > "$1/T/N.lean"
  case "$2" in
    precompiled|precompiledctl)
      # the extension's module E moves to the precompiled library TK
      mk "$1" "$([ "$2" = precompiled ] && echo dbgtrace || echo genericprint)" 0
      mkdir -p "$1/TK"
      sed 's/^initialize T\./initialize TK./' "$1/T/E.lean" > "$1/TK/E.lean"; rm "$1/T/E.lean"
      sed -e 's/^import T\.E$/import TK.E/' -e 's/(T\.\(g\?\)ext\.addEntry/(TK.\1ext.addEntry/' "$1/T/M.lean" > "$1/T/M.lean.tmp"
      mv "$1/T/M.lean.tmp" "$1/T/M.lean"
      printf '\n[[lean_lib]]\nname = "TK"\nroots = ["TK.E"]\nprecompileModules = true\n' >> "$1/lakefile.toml" ;;
    dbgtrace)
      cat > "$1/T/E.lean" <<'EOF'
import Lean
open Lean

/-- A workspace extension whose import callback writes the count of imported entries to stderr. -/
initialize T.ext : SimplePersistentEnvExtension String (Array String) ←
  registerSimplePersistentEnvExtension {
    name := `T.ext
    addEntryFn := Array.push
    addImportedFn := fun ess => dbgTrace s!"EXT-SEEN {ess.foldl (fun n es => n + es.size) 0}" fun _ => #[]
  }
EOF
      printf 'import T.E\nrun_cmd Lean.modifyEnv (T.ext.addEntry · "m1")\n' > "$1/T/M.lean" ;;
    panic|panicstop)
      cat > "$1/T/E.lean" <<'EOF'
import Lean
open Lean

/-- A simple scoped workspace extension whose `addEntry`, which the import runs on every imported entry, panics on
the entry "m2". -/
initialize T.sext : SimpleScopedEnvExtension String (Array String) ←
  registerSimpleScopedEnvExtension {
    name := `T.sext
    initial := #[]
    addEntry := fun s e => if e == "m2" then panic! "PANIC-SEEN m2" else s.push e
  }
EOF
      printf 'import T.E\nrun_cmd Lean.modifyEnv (T.sext.addEntry · "m1")\n' > "$1/T/M.lean"
      [ "$2" = panicstop ] && printf 'run_cmd Lean.modifyEnv (T.sext.addEntry · "m2")\n' >> "$1/T/M.lean" ;;
    finstart|finstop)
      cat > "$1/T/E.lean" <<'EOF'
import Lean
open Lean

/-- A simple scoped workspace extension whose `finalizeImport` writes a line only when the state holds "loud". -/
initialize T.fext : SimpleScopedEnvExtension String (Array String) ←
  registerSimpleScopedEnvExtension {
    name := `T.fext
    initial := #[]
    addEntry := fun s e => s.push e
    finalizeImport := fun s => if s.contains "loud" then dbgTrace "FIN-SAYS loud" fun _ => s else s
  }
EOF
      printf 'import T.E\nrun_cmd Lean.modifyEnv (T.fext.addEntry · "m1")\n' > "$1/T/M.lean"
      [ "$2" = finstop ] && printf 'run_cmd Lean.modifyEnv (T.fext.addEntry · "loud")\n' >> "$1/T/M.lean" ;;
    finalizeimport)
      cat > "$1/T/E.lean" <<'EOF'
import Lean
open Lean

/-- A simple scoped workspace extension whose `finalizeImport` writes the count of imported entries to stderr. -/
initialize T.fext : SimpleScopedEnvExtension String (Array String) ←
  registerSimpleScopedEnvExtension {
    name := `T.fext
    initial := #[]
    addEntry := fun s e => s.push e
    finalizeImport := fun s => dbgTrace s!"FIN-SEEN {s.size}" fun _ => s
  }
EOF
      printf 'import T.E\nrun_cmd Lean.modifyEnv (T.fext.addEntry · "m1")\n' > "$1/T/M.lean" ;;
    startsprint|stopsprint)
      cat > "$1/T/E.lean" <<'EOF'
import Lean
open Lean

/-- A workspace extension whose import callback writes a line only when an imported entry is "loud". -/
initialize T.ext : SimplePersistentEnvExtension String (Array String) ←
  registerSimplePersistentEnvExtension {
    name := `T.ext
    addEntryFn := Array.push
    addImportedFn := fun ess =>
      if ess.any (·.contains "loud") then dbgTrace "CB-SAYS loud" fun _ => #[] else #[]
  }
EOF
      if [ "$2" = startsprint ]; then
        printf 'import T.E\nrun_cmd Lean.modifyEnv (T.ext.addEntry · "m1")\n' > "$1/T/M.lean"
      else
        printf 'import T.E\nrun_cmd Lean.modifyEnv (T.ext.addEntry · "m1")\nrun_cmd Lean.modifyEnv (T.ext.addEntry · "loud")\n' \
          > "$1/T/M.lean"
      fi ;;
    genericprint)
      cat > "$1/T/E.lean" <<'EOF'
import Lean
open Lean

/-- A generic workspace extension whose import callback writes the count of imported entries to stderr. -/
initialize T.gext : PersistentEnvExtension String String (Array String) ←
  registerPersistentEnvExtension {
    name := `T.gext
    mkInitial := pure #[]
    addImportedFn := fun ess => do
      IO.eprintln s!"GEXT-SEEN {ess.foldl (fun n es => n + es.size) 0}"
      pure #[]
    addEntryFn := Array.push
    exportEntriesFn := id
  }
EOF
      printf 'import T.E\nrun_cmd Lean.modifyEnv (T.gext.addEntry · "m1")\n' > "$1/T/M.lean" ;;
    initprint)
      printf 'import Lean\ninitialize IO.eprintln "INIT-SAYS m1"\n' > "$1/T/M.lean" ;;
    heartbeats)
      printf 'theorem T.m1 : True := trivial\n' > "$1/T/M.lean"
      printf 'import T.M\n#eval show IO Unit from do IO.println s!"HB {← IO.getNumHeartbeats}"\n' > "$1/T/N.lean" ;;
    initchange)
      printf 'import Lean\ndef T.msg : String := "a"\ninitialize IO.eprintln s!"INIT-SAYS {T.msg}"\n' > "$1/T/M.lean" ;;
    stateread)
      cat > "$1/T/E.lean" <<'EOF'
import Lean
open Lean

/-- A simple workspace extension whose state is every imported entry. -/
initialize T.rext : SimplePersistentEnvExtension String (Array String) ←
  registerSimplePersistentEnvExtension {
    name := `T.rext
    addEntryFn := Array.push
    addImportedFn := fun ess => ess.foldl (· ++ ·) #[]
  }
EOF
      printf 'import T.E\nrun_cmd Lean.modifyEnv (T.rext.addEntry · "m1")\n' > "$1/T/M.lean"
      cat > "$1/T/N.lean" <<'EOF'
import T.M
open Lean

#eval show CoreM Unit from do
  logInfo m!"STATE {T.rext.getState (← getEnv)}"
EOF
      ;;
  esac
  [ "$3" = 1 ] && edit "$1" "$2"
  return 0
}

edit() {
  case "$2" in
    dbgtrace|startsprint) printf 'run_cmd Lean.modifyEnv (T.ext.addEntry · "%s")\n' \
      "$([ "$2" = dbgtrace ] && echo m2 || echo loud)" >> "$1/T/M.lean" ;;
    stopsprint) printf 'import T.E\nrun_cmd Lean.modifyEnv (T.ext.addEntry · "m1")\n' > "$1/T/M.lean" ;;
    panic) printf 'run_cmd Lean.modifyEnv (T.sext.addEntry · "m2")\n' >> "$1/T/M.lean" ;;
    panicstop) printf 'import T.E\nrun_cmd Lean.modifyEnv (T.sext.addEntry · "m1")\n' > "$1/T/M.lean" ;;
    finstart) printf 'run_cmd Lean.modifyEnv (T.fext.addEntry · "loud")\n' >> "$1/T/M.lean" ;;
    finstop) printf 'import T.E\nrun_cmd Lean.modifyEnv (T.fext.addEntry · "m1")\n' > "$1/T/M.lean" ;;
    finalizeimport) printf 'run_cmd Lean.modifyEnv (T.fext.addEntry · "m2")\n' >> "$1/T/M.lean" ;;
    genericprint) printf 'run_cmd Lean.modifyEnv (T.gext.addEntry · "m2")\n' >> "$1/T/M.lean" ;;
    precompiled) printf 'run_cmd Lean.modifyEnv (TK.ext.addEntry · "m2")\n' >> "$1/T/M.lean" ;;
    precompiledctl) printf 'run_cmd Lean.modifyEnv (TK.gext.addEntry · "m2")\n' >> "$1/T/M.lean" ;;
    initprint) printf 'initialize IO.eprintln "INIT-SAYS m2"\n' >> "$1/T/M.lean" ;;
    initchange) sed -i 's/String := "a"/String := "b"/' "$1/T/M.lean" ;;
    stateread) printf 'run_cmd Lean.modifyEnv (T.rext.addEntry · "m2")\n' >> "$1/T/M.lean" ;;
    heartbeats) printf '@[simp] theorem T.m2 : True := trivial\n' >> "$1/T/M.lean" ;;
  esac
}

. "$here/../usageCutoffExtPolicy/harness.sh"
# shellcheck disable=SC2086
run_all $CASES
