from pathlib import Path

root = Path("fixtures")
root.mkdir()
padding = "x" * (1024 * 1024 + 4096)
for name, imports, value in [
    ("StartupD", "", "D"),
    ("StartupA", "import StartupD\n", "A"),
    ("StartupB", "", "B"),
    ("StartupC", "", "C"),
    ("StartupE", "", "E"),
]:
    source = imports + f'\n/-! Legacy modules keep data and IR in one observed artifact. -/\ndef {name}.value : String := "{value}"\n'
    if name in {"StartupA", "StartupB", "StartupD"}:
        source += f'def {name}.padding : String := "{padding}"\n'
    (root / f"{name}.lean").write_text(source)

shadow = Path("shadow")
shadow.mkdir()
(shadow / "StartupA.lean").write_text("import StartupE\n")
