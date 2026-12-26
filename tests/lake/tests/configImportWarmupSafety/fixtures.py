import json
from pathlib import Path


root = Path.cwd()
fixtures = root / "fixtures"
artifacts = root / "artifacts"
project = root / "project"
for directory in [fixtures, artifacts, project]:
    directory.mkdir()
padding = "x" * (1048576 + 4096)
for index in range(17):
    name = f"Safe{index:02}"
    (fixtures / f"{name}.lean").write_text(
        f'/-! Independent artifact {name} must not fit in a whole-file bounded read. -/\n'
        f'def {name}.value : Nat := {index + 1}\n'
        f'def {name}.padding : String := "{padding}"\n'
    )
(fixtures / "SafeLeaf.lean").write_text(
    'module\n\n/-! A dependency found only through a module-system source header. -/\n'
    'public def SafeLeaf.value : String := "leaf"\n'
)
(fixtures / "SafeModule.lean").write_text(
    'module\npublic import SafeLeaf\n\n'
    '/-! A private implementation makes the private segment relevant to evaluation. -/\n'
    'private def implementation : String := "sidecar:" ++ SafeLeaf.value\n'
    'public def SafeModule.value : String := implementation\n'
)
imports = "".join(f"import Safe{index:02}\n" for index in range(17))
values = " + ".join(f"Safe{index:02}.value" for index in range(17))
(project / "lakefile.lean").write_text(
    imports + "import SafeModule\nimport Lake\n\n"
    "/-! Real Lake loading evaluates ordinary and module-system constants. -/\n"
    "open Lake DSL\n\npackage startupSafety where\n"
    f'  moreLeanArgs := #[toString ({values}) ++ ":" ++ SafeModule.value]\n'
)
modules = [f"Safe{index:02}" for index in range(17)] + ["SafeModule", "SafeLeaf"]
parts = ["olean", "olean.server", "olean.private", "ir.sig", "ir"]
(root / "manifest.json").write_text(json.dumps({
    "modules": modules,
    "parts": parts,
    "paths": [str(artifacts / f"{module}.{part}") for module in modules for part in parts],
}, indent=2) + "\n")
