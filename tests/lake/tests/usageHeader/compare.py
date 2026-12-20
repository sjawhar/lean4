#!/usr/bin/env python3
"""compare.py RECORD QUERY_JSON: compares one header record (`lake usage-header`) with Lake's header facet for the same
source (`lake query +M:header --json`): the same `module` keyword, and the same mentions in the same order, each with
the same module and flags. A record's module is a component array and the facet's a dotted name, so a component that
holds a dot cannot be compared here (the test checks that record on its own). Prints the first difference; exit 0 only
when they match and there is at least one mention."""
import json
import sys

record = json.load(open(sys.argv[1]))
query = json.loads(open(sys.argv[2]).read().strip().splitlines()[-1])
mine = [(".".join(m["module"]), m["importAll"], m["isExported"], m["isMeta"]) for m in record["imports"]]
lakes = [(m["module"], m.get("importAll", False), m.get("isExported", True), m.get("isMeta", False))
         for m in query["imports"]]
if record["isModule"] != query["isModule"]:
    print(f"isModule: record {record['isModule']}, header facet {query['isModule']}")
    sys.exit(1)
if not mine:
    print("UNKNOWN: the record has no mention")
    sys.exit(2)
if mine != lakes:
    for i, (a, b) in enumerate(zip(mine + [None] * len(lakes), lakes + [None] * len(mine))):
        if a != b:
            print(f"mention {i}: record {a}, header facet {b}")
            break
    sys.exit(1)
print(f"same: {len(mine)} mentions, isModule {record['isModule']}")
