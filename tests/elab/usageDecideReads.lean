import Lake
/-!
The read-record rule of the usage cutoff's decision (`Lake.UsageDecide.readsRefusal?`, LINUX-2693), over reads at hand:
a known empty record keeps; no record (none, an unreadable one, an unknown version) compiles; a recorded path whose
fingerprint changed, that is absent now, that the caller cannot fingerprint, or of a kind no fingerprint describes
(`other`) compiles; a path that was absent and is still absent keeps. The R4 shape: the record names an import's
`.olean`, which the compile's code read through `readModuleData`, and the `.olean` changed since.
-/
open Lake.UsageDecide

def olean := ".lake/build/lib/lean/T/M.olean"

-- a known record with no read keeps
#guard readsRefusal? (some #[]) == none

-- no record, an unreadable one or one of an unknown version compiles
#guard (readsRefusal? none).map (·.1.rule) == some "read-record"

-- R4: the import's .olean read through readModuleData changed since the compile read it
#guard readsRefusal? (some #[{path := olean, recorded := .file "aa", current? := some (.file "bb")}]) ==
  some ({rule := "read-changed", artifact? := olean}, s!"{olean}, which its compile read, changed")

-- control: the same read, unchanged, keeps
#guard readsRefusal? (some #[{path := olean, recorded := .file "aa", current? := some (.file "aa")}]) == none

-- a recorded file that is absent now compiles, with its own reason
#guard readsRefusal? (some #[{path := "data.txt", recorded := .file "aa", current? := some .absent}]) ==
  some ({rule := "read-changed", artifact? := "data.txt"}, "data.txt, which its compile read, is absent now")

-- a path that was absent and is still absent keeps; one that appeared compiles
#guard readsRefusal? (some #[{path := "opt.txt", recorded := .absent, current? := some .absent}]) == none
#guard (readsRefusal? (some #[{path := "opt.txt", recorded := .absent, current? := some (.file "cc")}])).isSome

-- a directory listing that changed compiles; the same listing keeps
#guard (readsRefusal? (some #[{path := "dir", recorded := .dir "d1", current? := some (.dir "d2")}])).isSome
#guard readsRefusal? (some #[{path := "dir", recorded := .dir "d1", current? := some (.dir "d1")}]) == none

-- `other` never matches, even itself
#guard (readsRefusal? (some #[{path := "fifo", recorded := .other, current? := some .other}])).map (·.1.rule) ==
  some "read-changed"

-- a path the caller cannot fingerprint compiles
#guard (readsRefusal? (some #[{path := olean, recorded := .file "aa", current? := none}])).map (·.1.rule) ==
  some "read-unfingerprinted"

-- the first read that refuses is named, after reads that match
#guard (readsRefusal? (some #[{path := "a", recorded := .file "1", current? := some (.file "1")},
  {path := "b", recorded := .file "2", current? := some (.file "3")}])).map (·.1.artifact?) == some (some "b")

-- the record's text: the four kinds, and unknown text as `other`
#guard Fingerprint.ofString "absent" == .absent
#guard Fingerprint.ofString "file:0123" == .file "0123"
#guard Fingerprint.ofString "dir:ab" == .dir "ab"
#guard Fingerprint.ofString "other" == .other
#guard Fingerprint.ofString "socket:1" == .other
