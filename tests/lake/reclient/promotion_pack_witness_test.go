package fixtureloopback

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"

	"github.com/bazelbuild/remote-apis-sdks/go/pkg/digest"
)

// The declared option is present only for the ordinary seed. The Lean sources
// stay byte-for-byte unchanged and the service and ordinary reference use the
// same config. The promotion tests still check the old and new outputs/actions.
func withPromotionSeedOption(t *testing.T, root string, build func()) {
	t.Helper()
	file := filepath.Join(root, "lakefile.toml")
	config := integrityRead(t, file)
	nativeRouteWrite(t, file, string(config)+"\n[lean_lib.leanOptions]\npp.universes = true\n", 0644)
	defer func() { integrityOK(t, os.WriteFile(file, config, 0644)) }()
	build()
}

func TestEnvReadingUsesItsOwnResolverRecord(t *testing.T) {
	for _, tc := range []struct {
		pkg, source  string
		ordinaryOnly []string
	}{
		{"promotedreaders", `import Lean
/-! The ordinary and service compilers produce different values. -/
elab "promotionValue" : term => do
  let path := (← IO.getEnv "LEAN_PATH").getD ""
  return Lean.mkNatLit (if (path.splitOn ":").any (·.endsWith "/ordinary-seed/.lake/build/lib/lean") then 1 else 2)
def a : Nat := promotionValue
`, []string{"980c9a40f236565b45293bfc5d7e8e43", "d7dcb6f78bfc327be2ac88c6f6aeaeee", "ea4a0933b6502cec227411f1c4b7c330"}},
		{"usagesourceretrace", `import Lean
elab "seedValue" : term => do
  let path := (← IO.getEnv "LEAN_PATH").getD ""
  return Lean.mkNatLit (if (path.splitOn ":").any (·.endsWith "/ordinary-seed/.lake/build/lib/lean") then 1 else 2)
def a : Nat := seedValue
`, []string{"0f750c2651047b8d20907c883d86140a", "70974f7194bb56ae3ef8adee94b4b6ab", "e43add1c6b8a2b511942df25a42f4bde"}},
	} {
		t.Run(tc.pkg, func(t *testing.T) {
			c := startCachePolicyCase(t)
			calls := observeNativeRoute(c, nil)
			files := map[string]string{"P/A.lean": tc.source, "Check.lean": "import P.A\nexample : a = 2 := rfl\n"}
			ordinary := writeCacheTestTree(t, tc.pkg, files)
			service := writeCacheTestTree(t, tc.pkg, files)
			usageSourceBuild(t, c, ordinary, false, []string{"LAKE_CACHE_DIR=" + t.TempDir()}, "+P.A:elabArts")
			if len(calls()) != 0 {
				t.Fatal("ordinary compiler contacted the service")
			}
			usageSourceBuild(t, c, service, true, nil, "+P.A:elabArts")
			got := usageSourceCalls(calls())
			if len(got) != 1 {
				t.Fatalf("want exactly one service compile, got %d", len(got))
			}
			call := nativeRouteAction(t, got, "src/P/A.lean")
			wire := "lib/" + tc.pkg + "/P/A."
			ordinaryStem := strings.TrimSuffix(archivePromotionOutput(ordinary, "A", "olean"), ".olean")
			serviceStem := strings.TrimSuffix(archivePromotionOutput(service, "A", "olean"), ".olean")
			oTrace, sTrace := readUsageSourceTrace(t, ordinaryStem), readUsageSourceTrace(t, serviceStem)
			if oTrace.Remote.Action != "" {
				t.Fatal("ordinary trace records a service Action")
			}
			requireUsageSourceAction(t, c, call, tc.pkg, "P/A", tc.source, sTrace)
			oPack := usageSourcePack(t, ordinaryStem, oTrace)
			sPack := usageSourcePack(t, serviceStem, sTrace, c.fake.CAS.Get)
			integrityEqual(t, serviceStem+".olean", integrityRead(t, ordinaryStem+".olean"))
			if d := digest.NewFromBlob(integrityRead(t, serviceStem+".olean")); d != call.output(t, wire+"olean") {
				t.Fatalf("installed .olean = %s, want original Action output", d)
			}
			for _, root := range []string{ordinary, service} {
				if out, err := c.run(t, root, false, nil, "env", c.lean, "Check.lean"); err != nil {
					t.Fatalf("compiled value check in %s: %v\n%s", root, err, out)
				}
			}
			for tag, ext := range map[string]string{"u": "usage", "v": "resolved", "w": "usekey.views"} {
				path := wire + ext
				if tag == "w" {
					path = ext
				}
				if d := digest.NewFromBlob(sPack[tag]); d != call.output(t, path) {
					t.Errorf("service pack part %s = %s; Action output %s disagrees", tag, d, path)
				}
			}
			if !bytes.Equal(sPack["w"], oPack["w"]) {
				t.Fatal("env-reading fixture changed more than the resolver record and its digest chain: views differ")
			}
			for _, part := range []struct{ tag, field, target string }{{"k", "usage", "u"}, {"u", "resolvedDigest", "v"}} {
				otherFields := func(pack map[string][]byte) map[string]json.RawMessage {
					t.Helper()
					var fields map[string]json.RawMessage
					integrityOK(t, json.Unmarshal(pack[part.tag], &fields))
					var hash string
					integrityOK(t, json.Unmarshal(fields[part.field], &hash))
					want := digest.NewFromBlob(pack[part.target]).Hash[:32]
					if hash != want {
						t.Fatalf("%s.%s = %s, want %s from its own %s part", part.tag, part.field, hash, want, part.target)
					}
					delete(fields, part.field)
					return fields
				}
				if bytes.Equal(sPack[part.tag], oPack[part.tag]) || !reflect.DeepEqual(otherFields(sPack), otherFields(oPack)) {
					t.Errorf("expected only the verified digest field %s.%s to differ", part.tag, part.field)
				}
			}
			if bytes.Equal(sPack["v"], oPack["v"]) {
				t.Fatal("old byte-equality oracle unexpectedly accepts both env-reader resolver records")
			}
			dir := t.TempDir()
			readerWrite(t, dir, "Resolve.lean", resolverRecordComparison)
			integrityOK(t, os.WriteFile(filepath.Join(dir, "service.resolved"), sPack["v"], 0600))
			integrityOK(t, os.WriteFile(filepath.Join(dir, "ordinary.resolved"), oPack["v"], 0600))
			out, err := c.run(t, ordinary, false, nil, "env", c.lean, "--run",
				filepath.Join(dir, "Resolve.lean"), filepath.Join(dir, "service.resolved"), filepath.Join(dir, "ordinary.resolved"))
			if err != nil {
				t.Fatalf("resolver record comparison: %v\n%s", err, out)
			}
			rows := strings.Fields(out)
			slices.Sort(rows)
			if !slices.Equal(rows, tc.ordinaryOnly) {
				t.Fatalf("ordinary-only no-provider resolver identities = %v; want %v", rows, tc.ordinaryOnly)
			}
		})
	}
}

// Use the compiler's decoder, including validation of group and entry identities.
// Report only entries missing from the service record, and refuse any change to
// a shared entry or any service-only entry. Neither pack is rewritten.
const resolverRecordComparison = `import Lean.Util.ModuleUsage
open Lean.ModuleUsage

def loadResolved (path : System.FilePath) : IO ResolvedTable := do
  match ResolvedTable.decode? (← IO.FS.readBinFile path) with
  | .ok table => pure table
  | .error message => throw (IO.userError message)

def main (args : List String) : IO Unit := do
  let [servicePath, ordinaryPath] := args | throw (IO.userError "expected two resolved records")
  let service ← loadResolved servicePath
  let ordinary ← loadResolved ordinaryPath
  unless service.modules == ordinary.modules do
    throw (IO.userError "resolver groups differ")
  for (identity, entry) in service.entries.toList do
    unless ordinary.entries[identity]? == some entry do
      throw (IO.userError s!"service-only or changed resolver entry: {identity.hex}")
  for (identity, (group, kinds)) in ordinary.entries.toList do
    unless service.entries.contains identity do
      unless kinds == 0 && ordinary.modules[group]? == some none do
        throw (IO.userError s!"unexpected missing resolver entry: {identity.hex}")
      IO.println identity.hex
`
