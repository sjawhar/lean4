import Lake.Build.Usage.Store

/-!
Trim's second look (`Lake.Usage.trimApply`): a blob that trim planned to remove (`Store.trimPlan`, one link, old
enough at age 0) stays when a link appears between the plan and the removal, as a keep's restore makes one; the
control, with nothing between, removes it.
-/

open Lean Lake Lake.Usage System

def main : IO UInt32 := do
  let dir ← IO.FS.createTempDir
  let store ← Store.ofDir (dir / "store") dir
  IO.FS.createDirAll (store.root / "cas")
  let mut failures := 0
  for linked in [false, true] do
    let blob := store.root / "cas" / s!"blob{linked}"
    IO.FS.writeFile blob s!"bytes {linked}"
    let now := (← blob.metadata).statusChanged
    let plan ← store.trimPlan now {age := 0, heldAge := 0} {}
    unless plan.any (·.path == blob) do
      IO.eprintln s!"FAILURE: the plan does not hold {blob}"
      failures := failures + 1
    if linked then IO.FS.hardLink blob (dir / "build-file")
    discard <| trimApply plan
    let stays ← blob.pathExists
    if stays != linked then
      IO.eprintln s!"FAILURE: linked between plan and removal = {linked}, but the blob {if stays then "stayed" else "went"}"
      failures := failures + 1
    else
      IO.println s!"ok: linked between plan and removal = {linked}: the blob {if stays then "stayed" else "went"}"
  -- A blob that no index entry names (as a compile refused an entry leaves its question trace), with one link: the
  -- whole trim removes it at age 0, and keeps one that a build directory still links
  IO.FS.createDirAll (store.root / "idx")
  let unnamed := store.root / "cas" / "unnamed"
  let held := store.root / "cas" / "held"
  IO.FS.writeFile unnamed "an unnamed blob"
  IO.FS.writeFile held "a blob a build directory links"
  IO.FS.hardLink held (dir / "still-in-a-build-dir")
  let now := (← unnamed.metadata).statusChanged
  let r ← store.trim now {age := 0, heldAge := 0}
  let u ← unnamed.pathExists
  let h ← held.pathExists
  if u || !h then
    IO.eprintln s!"FAILURE: trim at age 0: unnamed blob stayed = {u}, linked blob stayed = {h} ({r.blobs} removed)"
    failures := failures + 1
  else
    IO.println s!"ok: trim removed the unnamed blob and kept the linked one ({r.blobs} removed)"
  IO.FS.removeDirAll dir
  return (if failures == 0 then 0 else 1)
