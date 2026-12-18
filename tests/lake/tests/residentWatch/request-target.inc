
-- Internal facets such as `header` are queryable but not CLI build targets. Fetch them through a lakefile target,
-- exactly as residentReuse's countProbe fetches source/header/imports. Its request file is outside the watched tree;
-- only this never-kept target reads it, so changing the request neither changes the key nor reloads the workspace.
target watchProbe pkg : Unit := do
  let requests ← IO.FS.readFile (pkg.dir / ".." / "request.txt")
  let mut job := Job.nil
  for request in requests.splitOn " " do
    unless request.isEmpty do
      let key ← IO.ofExcept <| PartialBuildKey.parse request
      job := job.mix (← key.fetchIn pkg)
  return job
