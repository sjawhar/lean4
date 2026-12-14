import os
import pathlib
import re
import subprocess
import sys

name, status, log_path = sys.argv[1:]
text = re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", pathlib.Path(log_path).read_text())
jobs = re.findall(r"\[\d+/\d+\] (?:\(Optional\) )?(\S+) T\.A:dynlib(?:\s|$)", text)
creations = text.count("heldLibrary creation")
if name == "consumer":
    print(f"consumer jobs: T.A:dynlib={len(jobs)} verbs={','.join(jobs) or '-'} heldLibrary={creations} exit={status}")
assert int(status) == 0, f"{name}: lake exited {status}"
assert "PANIC" not in text, text
if name == "consumer":
    libraries = list(pathlib.Path("consumer/.lake/build").rglob("*T_A.so"))
    assert len(libraries) == 1, libraries
    library = libraries[0]
    header = subprocess.check_output(["readelf", "-h", str(library)], text=True)
    print(header, end="")
    assert re.search(r"Type:\s+DYN", header), header
    symbols = subprocess.check_output(["readelf", "--dyn-syms", "--wide", str(library)], text=True)
    assert re.search(r"\binitialize_storeOnceConsumer_T_A\b", symbols), symbols
    print("consumer initializer: initialize_storeOnceConsumer_T_A")
    assert jobs == ["Built"], "expected one built T.A:dynlib job"
    assert creations == 1, "expected one configured target creation"
else:
    actual = "\n".join(line for line in text.splitlines() if line.startswith("export ")) + "\n"
    expected = pathlib.Path(f"{name}.expected").read_text()
    created = (pathlib.Path(os.environ["STORE_ONCE_GATE_DIR"]) / "input-created").exists()
    assert created == name.endswith("-a"), "unexpected input creation"
    print(actual, end="")
    assert actual == expected, f"expected:\n{expected}\nactual:\n{actual}"
