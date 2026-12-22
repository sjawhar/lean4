import Gen.G

/-! LINUX-2856: unedited importer and executable root above a generated module. -/

def main : IO Unit := IO.println s!"needs {gValue}"
