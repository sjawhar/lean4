package fixtureloopback

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"maps"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	repb "github.com/bazelbuild/remote-apis/build/bazel/remote/execution/v2"
	"github.com/bazelbuild/remote-apis-sdks/go/pkg/digest"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

const (
	usagePortPackage = "usageport"
	usagePortA       = "def a : Nat := 1\n"
	usagePortUnused  = "def unrelated : Nat := 13\n"
	usagePortMarker  = "usage-port-diag a="
)

type usageKeepGeneration struct {
	Generation int
}

type usageDecision struct {
	Record, Module, Identity, Verdict, Rule, Question, Entry string
	Provider                                               string
	Generation, Candidates                                 int
}

type usageStoreEntry struct {
	Module, Identity, Trace, Contrib string
	Name                            string `json:"-"`
	Outputs                         map[string]string
}

type usageReadRecord struct {
	Version         int
	Known, Recorded bool
	First, Staged   []string
	Checks          [][]string
}

func usageStore(cache string) string {
	return filepath.Join(cache, "usage", "v1")
}

func usageSetControl(t *testing.T, cache string, enabled bool, generation int) {
	t.Helper()
	dir := filepath.Join(usageStore(cache), "ctl")
	integrityOK(t, os.MkdirAll(dir, 0755))
	nativeRouteWrite(t, filepath.Join(dir, "cutoff"), fmt.Sprintf(
		`{"at":null,"commit":null,"enabled":%t,"generation":%d,"reason":"test","toolchain":null}`, enabled, generation), 0644)
}

func usageDecisionRows(t *testing.T, log string) map[string]usageDecision {
	t.Helper()
	decisions := map[string]usageDecision{}
	for _, line := range bytes.Split(bytes.TrimSpace(integrityRead(t, log)), []byte("\n")) {
		if len(line) == 0 {
			continue
		}
		var row usageDecision
		integrityOK(t, json.Unmarshal(line, &row))
		if row.Record != "decision" {
			continue
		}
		if row.Module == "" || decisions[row.Module].Module != "" {
			t.Fatalf("missing or duplicate module in %s: %s", log, line)
		}
		decisions[row.Module] = row
	}
	return decisions
}

func usageRequireDecision(t *testing.T, log, mod, verdict, rule string) usageDecision {
	t.Helper()
	row := usageDecisionRows(t, log)[mod]
	if row.Verdict != verdict || row.Rule != rule || (verdict == "keep" && row.Entry == "") {
		t.Fatalf("%s decision = %+v, want %s %s", mod, row, verdict, rule)
	}
	return row
}

func usageStoreEntries(t *testing.T, cache string) map[string][]usageStoreEntry {
	t.Helper()
	store := usageStore(cache)
	files, err := os.ReadDir(filepath.Join(store, "idx"))
	integrityOK(t, err)
	entries := map[string][]usageStoreEntry{}
	for _, index := range files {
		if strings.Contains(index.Name(), ".tmp.") {
			continue
		}
		for _, name := range usagePortRead[[]string](t, filepath.Join(store, "idx", index.Name())) {
			data := integrityRead(t, filepath.Join(store, "cas", name))
			var entry usageStoreEntry
			integrityOK(t, json.Unmarshal(data, &entry))
			if entry.Module == "" || entry.Identity != index.Name() || digest.NewFromBlob(data).Hash != name {
				t.Fatalf("bad binding for store entry %s in index %s: %+v", name, index.Name(), entry)
			}
			entry.Name = name
			entries[entry.Module] = append(entries[entry.Module], entry)
		}
	}
	if len(entries) == 0 {
		t.Fatalf("%s contains no indexed compile", store)
	}
	return entries
}

func usagePortRecords(t *testing.T, stem string) map[string][]byte {
	t.Helper()
	parts := map[string][]byte{}
	for _, ext := range []string{"qtrace", "qcontrib", "qtimes"} {
		parts[ext] = integrityRead(t, stem+"."+ext)
		if len(parts[ext]) == 0 {
			t.Fatalf("%s.%s is empty", stem, ext)
		}
	}
	return parts
}

func usagePortReadCheck(t *testing.T, stem string, known bool) {
	t.Helper()
	r := usagePortRead[usageReadRecord](t, stem+".reads.json")
	if r.Version != 3 || !r.Recorded || r.Known != known || r.Checks == nil || r.Staged == nil ||
		(known && (len(r.First) != 0 || len(r.Staged) != 0)) || (len(r.First) != 0 && len(r.First) != 2) {
		t.Fatalf("%s normalized read record = %+v, want known=%t, recorded version 3", stem, r, known)
	}
	integrityAbsent(t, stem+".service-reads.json")
}

func usageRequireEntry(t *testing.T, cache, mod, stem, oleanDigest string) usageStoreEntry {
	t.Helper()
	trace := digest.NewFromBlob(integrityRead(t, stem+".qtrace")).Hash
	contrib := digest.NewFromBlob(integrityRead(t, stem+".qcontrib")).Hash
	for _, entry := range usageStoreEntries(t, cache)[mod] {
		if entry.Trace != trace || entry.Contrib != contrib || entry.Outputs["olean"] != oleanDigest {
			continue
		}
		for ext, hash := range map[string]string{"qtrace": entry.Trace, "qcontrib": entry.Contrib} {
			integrityEqual(t, filepath.Join(usageStore(cache), "cas", hash), integrityRead(t, stem+"."+ext))
		}
		return entry
	}
	t.Fatalf("%s has no store entry for its question records and .olean %s", mod, oleanDigest)
	return usageStoreEntry{}
}

type usagePortTrace struct {
	DepHash, LocalHash string
	FromArchive        bool
	Outputs            map[string]json.RawMessage
	Remote             *nativeMigrationRecord
	UsageKeep          *usageKeepGeneration
}

type usagePortMapping struct {
	Data      map[string]json.RawMessage
	Remote    *nativeMigrationRecord
	UsageKeep *usageKeepGeneration
}

func usagePortRead[T any](t *testing.T, file string) T {
	t.Helper()
	var value T
	integrityOK(t, json.Unmarshal(integrityRead(t, file), &value))
	return value
}

func usagePortStem(root, mod string) string {
	return filepath.Join(root, ".lake/build/lib/lean", strings.ReplaceAll(mod, ".", "/"))
}

func usagePortChain(t *testing.T) string {
	t.Helper()
	return writeCacheTestTree(t, usagePortPackage, map[string]string{
		"P/A.lean": usagePortA,
		"P/B.lean": "import P.A\ndef b : Nat := a + 1\n#eval s!\"" + usagePortMarker + "{a}\"\n",
		"P/C.lean": "import P.B\ndef c : Nat := b + a\n",
	})
}

func usagePortBuild(t *testing.T, c *cachePolicyCase, root string, service bool, extra []string, args ...string) (string, map[string]nativeRouteRow) {
	t.Helper()
	log := filepath.Join(t.TempDir(), "lake.jsonl")
	env := append([]string{"LAKE_REMOTE_EXEC_FALLBACK=fail", "LAKE_REMOTE_EXEC_INSTANCE=lean",
		"LAKE_REMOTE_EXEC_SKIP_CACHE=0", "LAKE_REMOTE_EXEC_LOG=" + log}, extra...)
	out, err := c.run(t, root, service, env, append([]string{"build", "-v"}, args...)...)
	if err != nil {
		t.Fatalf("lake build %v (service=%v): %v\n%s", args, service, err, out)
	}
	if !service {
		integrityAbsent(t, log)
		return out, nil
	}
	return out, nativeRouteLog(t, log)
}

func usagePortTraceAt(t *testing.T, root, mod string) usagePortTrace {
	t.Helper()
	trace := usagePortRead[usagePortTrace](t, usagePortStem(root, mod)+".trace")
	if trace.DepHash == "" {
		t.Fatalf("%s has no input hash", mod)
	}
	return trace
}

func usageRequireKeptRow(t *testing.T, rows map[string]nativeRouteRow, mod string) {
	t.Helper()
	row := logOutcomeAssert(t, rows, mod, "kept", "")
	if row.ExitCode != nil || row.Action != nil || len(row.Outputs) != 0 {
		t.Fatalf("keep for %s reported a new service result: %+v", mod, row)
	}
}

func usageRequireNoEntry(t *testing.T, cache, control, mod string) {
	t.Helper()
	entries := usageStoreEntries(t, cache)
	if len(entries[control]) != 1 || len(entries[mod]) != 0 {
		t.Fatalf("want one entry for %s and none for %s, got %+v", control, mod, entries)
	}
}

func usagePortSummary(t *testing.T, out, state string, executed, cached, kept int) {
	t.Helper()
	remote := fmt.Sprintf("lake: remote: %s; %d cached (0 from manifest), %d executed, 0 local; other actions: 0 cached, 0 executed, 0 local", state, cached, executed)
	usage := fmt.Sprintf("lake: usage: %d executed, %d cached, 0 local, %d kept", executed, cached, kept)
	if strings.Count(out, "lake: remote: ") != 1 || strings.Count(out, "lake: usage: ") != 1 || !strings.Contains(out, remote+"\n"+usage+"\n") {
		t.Errorf("want one adjacent pair of summaries:\n%s\n%s\ngot:\n%s", remote, usage, out)
	}
}

func usagePortRows(t *testing.T, rows map[string]nativeRouteRow, want map[string]string) {
	t.Helper()
	if len(rows) != len(want) {
		t.Fatalf("outcomes = %+v, want exactly %v", rows, want)
	}
	for mod, result := range want {
		if result == "kept" {
			usageRequireKeptRow(t, rows, mod)
			continue
		}
		r := logOutcomeAssert(t, rows, mod, result, "")
		if result == "executed" || result == "cached" {
			if r.ExitCode == nil || *r.ExitCode != 0 || r.Action == nil || len(r.Outputs) == 0 {
				t.Fatalf("missing successful compiler result for %s: %+v", mod, r)
			}
		} else if r.ExitCode != nil {
			t.Fatalf("replayed %s acquired a compiler exit: %+v", mod, r)
		}
	}
}

func usagePortRowRecord(t *testing.T, row nativeRouteRow, record *nativeMigrationRecord) {
	t.Helper()
	if record == nil || record.Action == "" || len(record.Outputs) == 0 || row.Action == nil || *row.Action != record.Action {
		t.Fatalf("outcome does not name the same compile as the saved record: row=%+v record=%+v", row, record)
	}
	want := make(map[string]string, len(record.Outputs))
	for ext, output := range record.Outputs {
		want[ext] = output.Digest
	}
	if !maps.Equal(row.Outputs, want) {
		t.Fatalf("outcome output digests = %v, want %v", row.Outputs, want)
	}
}

func usagePortTargets(t *testing.T, calls []nativeRouteCall, want ...string) {
	t.Helper()
	var got []string
	for _, call := range calls {
		args := call.command.GetArguments()
		if i := slices.Index(args, "--setup"); i >= 0 && i+1 < len(args) {
			if name, ok := strings.CutPrefix(args[i+1], "setup/"); ok && strings.HasSuffix(name, ".json") {
				got = append(got, "src/"+strings.TrimSuffix(name, ".json")+".lean")
			}
		}
	}
	if !slices.Equal(got, want) {
		t.Fatalf("module Execute calls = %v, want %v", got, want)
	}
}

func TestOrdinaryWriterPushesAliasForKeptServiceCompile(t *testing.T) {
	c := startCachePolicyCase(t)
	root := usagePortChain(t)
	_, seedRows := usagePortBuild(t, c, root, true, nil, "+P.B")
	usagePortRows(t, seedRows, map[string]string{"P.A": "executed", "P.B": "executed"})
	stem := usagePortStem(root, "P.B")
	before := usagePortTraceAt(t, root, "P.B")
	entry := usageRequireEntry(t, c.cache, "P.B", stem, digest.NewFromBlob(integrityRead(t, stem+".olean")).Hash)
	old := integrityRead(t, stem+".olean")
	var mu sync.Mutex
	objects := map[string][]byte{}
	bucket := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPut {
			body, err := io.ReadAll(r.Body)
			if err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			mu.Lock()
			objects[r.URL.Path] = body
			mu.Unlock()
			w.WriteHeader(http.StatusOK)
			return
		}
		http.NotFound(w, r)
	}))
	defer bucket.Close()
	config := filepath.Join(t.TempDir(), "lake.toml")
	integrityOK(t, os.WriteFile(config, []byte(fmt.Sprintf(`[[cache.service]]
name = "test"
type = "s3"
artifactEndpoint = %q
revisionEndpoint = %q
`, bucket.URL+"/a", bucket.URL+"/r")), 0644))
	flags := []string{"LAKE_CONFIG=" + config, "LAKE_REMOTE_CACHE=test", "LAKE_REMOTE_CACHE_QUEUE=true",
		"LAKE_REMOTE_CACHE_CLAIMS=false", "LAKE_CACHE_KEY=mock:key"}
	const generation = 3
	usageSetControl(t, c.cache, true, generation)
	log := filepath.Join(t.TempDir(), "decisions.jsonl")
	nativeRouteWrite(t, filepath.Join(root, "P/A.lean"), usagePortA+usagePortUnused, 0644)
	out, _ := usagePortBuild(t, c, root, false, append(slices.Clone(flags), "LAKE_USAGE_DECISIONS="+log), "+P.B")
	if !strings.Contains(out, "Replayed P.B") {
		t.Fatalf("ordinary writer did not replay P.B:\n%s", out)
	}
	after := usagePortTraceAt(t, root, "P.B")
	integrityEqual(t, stem+".olean", old)
	row := usageRequireDecision(t, log, "P.B", "keep", "")
	if after.DepHash == before.DepHash || row.Generation != generation || after.UsageKeep == nil ||
		after.UsageKeep.Generation != generation ||
		digest.NewFromBlob(integrityRead(t, stem+".qtrace")).Hash != entry.Trace {
		t.Fatalf("ordinary writer did not keep the service compile under the new inputs: %+v, %+v", after, row)
	}
	type publication struct {
		Target, InputHash, SrcHash string
		UsageKeep                  *usageKeepGeneration
		Data                      map[string]json.RawMessage
	}
	var queued publication
	count := 0
	for line := range bytes.SplitSeq(integrityRead(t, filepath.Join(c.cache, "push.jsonl")), []byte("\n")) {
		if len(bytes.TrimSpace(line)) == 0 {
			continue
		}
		var entry publication
		integrityOK(t, json.Unmarshal(line, &entry))
		if entry.Target == "P.B" {
			count++
			queued = entry
		}
	}
	if count != 1 || queued.InputHash != after.DepHash || queued.SrcHash == "" || queued.UsageKeep == nil ||
		queued.UsageKeep.Generation != generation || len(queued.Data["o"]) == 0 {
		t.Fatalf("want one generation-qualified P.B publication for %s, got %d %+v", after.DepHash, count, queued)
	}
	out, err := c.run(t, root, false, flags, "cache", "push", "--wait")
	if err != nil {
		t.Fatalf("cache push: %v\n%s", err, out)
	}
	mu.Lock()
	defer mu.Unlock()
	count = 0
	for path, blob := range objects {
		if strings.HasPrefix(path, "/a/v1/") && strings.HasSuffix(path, "/"+usagePortPackage+"/in/"+after.DepHash+".json") {
			count++
			var pushed struct {
				InputHash, SHA256 string
				UsageKeep         *usageKeepGeneration
			}
			integrityOK(t, json.Unmarshal(blob, &pushed))
			if pushed.InputHash != after.DepHash || pushed.SHA256 == "" || pushed.UsageKeep == nil || pushed.UsageKeep.Generation != generation {
				t.Fatalf("uploaded mapping lost the kept generation or outputs: %+v", pushed)
			}
		}
	}
	if count != 1 {
		t.Fatalf("push did not publish exactly one generation-qualified mapping for %s: %v\n%s", after.DepHash, slices.Sorted(maps.Keys(objects)), out)
	}
}

func TestServiceKeepReplaysLogAndPreservesCompileForImporter(t *testing.T) {
	c := startCachePolicyCase(t)
	calls := observeNativeRoute(c, nil)
	service, ordinary := usagePortChain(t), usagePortChain(t)
	flags := []string{"LAKE_ARTIFACT_CACHE=0", "LAKE_RESTORE_ARTIFACTS=0", "LAKE_REMOTE_EXEC_LAZY=0"}
	localCache := t.TempDir()
	localFlags := append(slices.Clone(flags), "LAKE_CACHE_DIR="+localCache)
	usagePortBuild(t, c, service, true, flags, "+P.C")
	usagePortBuild(t, c, ordinary, false, localFlags, "+P.C")
	seed := usagePortTraceAt(t, service, "P.B")
	old := integrityRead(t, usagePortStem(ordinary, "P.B")+".olean")
	if digest.NewFromBlob(old).String() != seed.Remote.Outputs["olean"].Digest {
		t.Fatal("ordinary control did not agree with the original service compile")
	}
	original := usageRequireEntry(t, c.cache, "P.B", usagePortStem(service, "P.B"), digest.NewFromBlob(old).Hash)
	const generation = 3
	usageSetControl(t, c.cache, true, generation)
	usageSetControl(t, localCache, true, generation)
	for _, tc := range []struct{ name, source string }{
		{"unused", usagePortA + usagePortUnused}, {"used", "def a : Nat := 2\n"}, {"revert", usagePortA},
	} {
		t.Run(tc.name, func(t *testing.T) {
			before := len(calls())
			modules := []string{"P.A", "P.B", "P.C"}
			for _, root := range []string{service, ordinary} {
				nativeRouteWrite(t, filepath.Join(root, "P/A.lean"), tc.source, 0644)
			}
			serviceDecisions := filepath.Join(t.TempDir(), "service.jsonl")
			localDecisions := filepath.Join(t.TempDir(), "ordinary.jsonl")
			out, rows := usagePortBuild(t, c, service, true, append(slices.Clone(flags), "LAKE_USAGE_DECISIONS="+serviceDecisions), "+P.C")
			localOut, _ := usagePortBuild(t, c, ordinary, false, append(slices.Clone(localFlags), "LAKE_USAGE_DECISIONS="+localDecisions), "+P.C")
			if len(rows) != len(modules) {
				t.Fatalf("expected a row for each module, got %+v", rows)
			}
			ordinaryRows := usageDecisionRows(t, localDecisions)
			remoteRows := usageDecisionRows(t, serviceDecisions)
			for _, mod := range modules {
				if ordinaryRows[mod].Verdict != remoteRows[mod].Verdict ||
					(rows[mod].Result == "kept") != (ordinaryRows[mod].Verdict == "keep") {
					t.Fatalf("service and ordinary mode disagree about %s: rows=%+v\nordinary:\n%s\nservice:\n%s", mod, rows, localOut, out)
				}
			}
			if tc.name == "unused" {
				if rows["P.B"].Result != "kept" || !strings.Contains(out, "Replayed P.B") || strings.Count(out, usagePortMarker+"1") != 1 {
					t.Fatalf("unused edit did not replay B's diagnostic exactly once:\n%s", out)
				}
				a := nativeRouteAction(t, calls()[before:], "src/P/A.lean")
				row := logOutcomeAssert(t, rows, "P.A", "executed", "")
				usagePortRowRecord(t, row, usagePortTraceAt(t, service, "P.A").Remote)
				r25LostRowAction(t, row, a.id.String())
				for _, call := range calls()[before:] {
					if moduleAction(call.command.GetArguments(), "src/P/B.lean") {
						t.Fatal("the eager keep submitted B")
					}
				}
				bStem := usagePortStem(service, "P.B")
				after := usagePortTraceAt(t, service, "P.B")
				decision := usageRequireDecision(t, serviceDecisions, "P.B", "keep", "")
				if after.DepHash == seed.DepHash || after.Remote != nil || after.UsageKeep == nil ||
					after.UsageKeep.Generation != generation || decision.Generation != generation || decision.Entry != original.Name {
					t.Fatalf("eager keep did not use the original entry under generation %d: trace=%+v decision=%+v", generation, after, decision)
				}
				integrityEqual(t, bStem+".olean", old)
				integrityEqual(t, usagePortStem(ordinary, "P.B")+".olean", old)
				keptTrace := integrityRead(t, bStem+".trace")
				before = len(calls())
				replayDecisions := filepath.Join(t.TempDir(), "replay.jsonl")
				out, replay := usagePortBuild(t, c, service, true, append(slices.Clone(flags), "LAKE_USAGE_DECISIONS="+replayDecisions), "+P.B")
				usagePortTargets(t, calls()[before:])
				usagePortRows(t, replay, map[string]string{"P.A": "local-cache", "P.B": "local-cache"})
				nativeRouteReplay(t, replay["P.B"])
				if row := usageDecisionRows(t, replayDecisions)["P.B"]; row.Module != "" {
					t.Fatalf("current B reopened its keep decision: %+v", row)
				}
				integrityEqual(t, bStem+".trace", keptTrace)
				integrityEqual(t, bStem+".olean", old)
				if !strings.Contains(out, "Replayed P.B") {
					t.Fatalf("current B did not replay:\n%s", out)
				}
				consumerRoot := filepath.Join(t.TempDir(), "importer")
				integrityOK(t, os.CopyFS(consumerRoot, os.DirFS(service)))
				before = len(calls())
				const editedC = "import P.B\ndef c : Nat := b + a\ndef cEdit := c + 1\n"
				nativeRouteWrite(t, filepath.Join(consumerRoot, "P/C.lean"), editedC, 0644)
				_, importer := usagePortBuild(t, c, consumerRoot, true, flags, "+P.C")
				logOutcomeAssert(t, importer, "P.C", "executed", "")
				usagePortTargets(t, calls()[before:], "src/P/B.lean", "src/P/C.lean")
				b := nativeRouteAction(t, calls()[before:], "src/P/B.lean")
				call := nativeRouteAction(t, calls()[before:], "src/P/C.lean")
				const bPath = "lib/usageport/P/B.olean"
				key := b.output(t, bPath)
				if want := digest.NewFromBlob(old); key != want {
					t.Fatalf("promoted B returned %s, want the kept bytes %s", key, want)
				}
				nativeRouteInput(t, c, call, bPath, key)
				promoted := usagePortTraceAt(t, consumerRoot, "P.B")
				if promoted.Remote == nil || promoted.Remote.Action != b.id.String() {
					t.Fatalf("the importer did not record B's promotion: %+v", promoted)
				}
				integrityEqual(t, usagePortStem(consumerRoot, "P.B")+".olean", old)
				ordinaryRoot := filepath.Join(t.TempDir(), "ordinary-importer")
				integrityOK(t, os.CopyFS(ordinaryRoot, os.DirFS(ordinary)))
				nativeRouteWrite(t, filepath.Join(ordinaryRoot, "P/C.lean"), editedC, 0644)
				usagePortBuild(t, c, ordinaryRoot, false, localFlags, "+P.C")
				integrityEqual(t, usagePortStem(consumerRoot, "P.C")+".olean",
					integrityRead(t, usagePortStem(ordinaryRoot, "P.C")+".olean"))
			} else if tc.name == "used" {
				usagePortTargets(t, calls()[before:], "src/P/A.lean", "src/P/B.lean", "src/P/C.lean")
				usagePortRows(t, rows, map[string]string{"P.A": "executed", "P.B": "executed", "P.C": "executed"})
				usageRequireDecision(t, serviceDecisions, "P.B", "compile", "question")
			}
		})
	}
}

var usagePortRecordModules = []string{"P.A", "P.B", "M", "Postponed"}
var usagePortRecordTargets = []string{"P.A:elabArts", "P.B:elabArts", "M:elabArts", "Postponed:elabArts"}

func usagePortRecordsTree(t *testing.T) string {
	t.Helper()
	root := writeCacheTestTree(t, usagePortPackage, map[string]string{
		"P/A.lean":     usagePortA,
		"P/B.lean":     "import P.A\ndef b : Nat := a + 1\n",
		"M.lean":       "module\npublic def m : Nat := 2\n",
		"Postponed.lean": "module\npublic def p : Nat := 3\n",
	})
	file := filepath.Join(root, "lakefile.toml")
	nativeRouteWrite(t, file, string(integrityRead(t, file))+`
[[lean_lib]]
name = "M"

[[lean_lib]]
name = "Postponed"
[lean_lib.leanOptions]
compiler.postponeCompile = true
`, 0644)
	return root
}

func usagePortRecordAction(t *testing.T, c *cachePolicyCase, call nativeRouteCall, mod, source string, module, postponed bool) {
	t.Helper()
	rel := strings.ReplaceAll(mod, ".", "/")
	lib := "lib/usageport/" + rel
	args, outputs := call.command.GetArguments(), call.command.GetOutputPaths()
	if slices.Contains(args, "-c") == postponed || slices.Contains(outputs, lib+".olean.private") != module {
		t.Errorf("%s: wrong C or private olean policy: %v outputs=%v", mod, args, outputs)
	}
	for _, ext := range []string{"qtrace", "qcontrib", "qtimes"} {
		path := lib + "." + ext
		if !slices.Contains(args, "--"+ext+"="+path) || !slices.Contains(outputs, path) {
			t.Errorf("%s: missing record flag or output for %s", mod, path)
		}
	}
	at := slices.Index(args, "--qtrace="+lib+".qtrace")
	if at < 0 || at+3 >= len(args) || args[at+1] != "--qcontrib="+lib+".qcontrib" ||
		args[at+2] != "--qtimes="+lib+".qtimes" || !strings.HasPrefix(args[at+3], "--qtrace-identity=") ||
		len(strings.TrimPrefix(args[at+3], "--qtrace-identity=")) != 64 {
		t.Errorf("%s: record arguments did not carry one compile identity: %v", mod, args)
	}
	if !slices.Contains(args, "--reads=reads.json") || !slices.Contains(outputs, "reads.json") {
		t.Errorf("%s: action does not request the compiler read record", mod)
	}
	requireUsageSourceNode(t, c, call, rel+".lean", source, false)
	inputs, err := archivePromotionInputs(c, call.action.GetInputRootDigest(), call.command.GetWorkingDirectory())
	integrityOK(t, err)
	if got, want := inputs["src/"+rel+".lean"], digest.NewFromBlob([]byte(source)); got != want {
		t.Errorf("%s: neutral input tree names source digest %s, want %s", mod, got, want)
	}
	var imports []string
	for path := range inputs {
		if strings.HasPrefix(path, "lib/usageport/") {
			imports = append(imports, path)
		}
	}
	if mod == "P.B" {
		if !slices.Contains(imports, "lib/usageport/P/A.olean") {
			t.Errorf("%s: input tree is missing its workspace import: %v", mod, imports)
		}
	} else if len(imports) != 0 {
		t.Errorf("%s: unexpected workspace imports: %v", mod, imports)
	}
}

func usagePortCheckRecordTree(t *testing.T, c *cachePolicyCase, root string, cacheWrites bool, records map[string]nativeRouteRow) {
	t.Helper()
	entries := usageStoreEntries(t, c.cache)
	if len(entries) != len(usagePortRecordModules) {
		t.Fatalf("want an entry for each of %v, got %+v", usagePortRecordModules, entries)
	}
	for _, mod := range usagePortRecordModules {
		stem := usagePortStem(root, mod)
		parts := usagePortRecords(t, stem)
		usagePortReadCheck(t, stem, true)
		trace := readUsageSourceTrace(t, stem)
		parts["olean"] = integrityRead(t, stem+".olean")
		usageRequireEntry(t, c.cache, mod, stem, digest.NewFromBlob(parts["olean"]).Hash)
		if len(entries[mod]) != 1 {
			t.Fatalf("%s: want one store entry, got %+v", mod, entries[mod])
		}
		if records == nil {
			if trace.Remote.Action != "" {
				t.Errorf("ordinary %s gained a service compile record: %+v", mod, trace.Remote)
			}
		} else {
			usagePortRowRecord(t, records[mod], &trace.Remote)
			for ext, data := range parts {
				got := trace.Remote.Outputs[ext]
				if want := digest.NewFromBlob(data).String(); got.Digest != want || got.Executable {
					t.Errorf("%s.%s service record = %+v, want non-executable %s", mod, ext, got, want)
				}
			}
		}
		if cacheWrites {
			requireUsageSourceCache(t, c.cache, usagePortPackage, mod, stem, trace, false)
		} else {
			integrityAbsent(t, filepath.Join(c.cache, "outputs", usagePortPackage, trace.DepHash+".json"))
		}
	}
	wantMappings := 0
	if cacheWrites {
		wantMappings = len(usagePortRecordModules)
	}
	if files := integrityFiles(t, filepath.Join(c.cache, "outputs", usagePortPackage), ".json"); len(files) != wantMappings {
		t.Errorf("artifact cache contains %d mappings, want %d: %v", len(files), wantMappings, files)
	}
}

func TestUsagePacksAgreeAcrossOrdinaryServiceAndActionCache(t *testing.T) {
	for _, tc := range []struct {
		name, write, restore string
	}{{"restored", "1", "1"}, {"restore-off", "1", "0"}, {"writes-off", "0", "1"}} {
		t.Run(tc.name, func(t *testing.T) {
			c := startCachePolicyCase(t)
			calls := observeNativeRoute(c, nil)
			flags := []string{"LAKE_ARTIFACT_CACHE="+tc.write, "LAKE_RESTORE_ARTIFACTS="+tc.restore}
			root := usagePortRecordsTree(t)
			out, rows := usagePortBuild(t, c, root, true, flags, usagePortRecordTargets...)
			usagePortSummary(t, out, "ok", 4, 0, 0)
			want := make(map[string]string)
			for _, mod := range usagePortRecordModules {
				want[mod] = "executed"
			}
			usagePortRows(t, rows, want)
			usagePortCheckRecordTree(t, c, root, tc.write == "1", rows)
			for _, mod := range usagePortRecordModules {
				rel := strings.ReplaceAll(mod, ".", "/")+".lean"
				call := nativeRouteAction(t, calls(), "src/"+rel)
				usagePortRecordAction(t, c, call, mod, string(integrityRead(t, filepath.Join(root, rel))),
					mod == "M" || mod == "Postponed", mod == "Postponed")
				if rows[mod].Action == nil || *rows[mod].Action != call.id.String() {
					t.Fatalf("%s row is not tied to Execute request %s", mod, call.id)
				}
				record := usagePortTraceAt(t, root, mod).Remote
				path := strings.TrimSuffix(rel, ".lean")
				if record == nil {
					t.Fatalf("%s: trace has no service record", mod)
				}
				count := 0
				for _, output := range call.reply.GetResult().GetOutputFiles() {
					switch output.GetPath() {
					case "lib/usageport/" + path + ".messages", "lib/usageport/" + path + ".digests.json":
						continue
					}
					count++
					ext, ok := strings.CutPrefix(output.GetPath(), "lib/usageport/"+path+".")
					if !ok {
						ext, ok = strings.CutPrefix(output.GetPath(), "ir/usageport/"+path+".")
					}
					if output.GetPath() == "reads.json" {
						ext, ok = "reads", true
					}
					d := digest.NewFromProtoUnvalidated(output.GetDigest())
					saved := record.Outputs[ext]
					if !ok || !slices.Contains(call.command.GetOutputPaths(), output.GetPath()) || saved.Digest != d.String() || saved.Executable != output.GetIsExecutable() {
						t.Errorf("%s: recorded output differs from the declared worker output %v: %+v", mod, output, saved)
					}
				}
				if len(record.Outputs) != count {
					t.Errorf("%s: trace has %d outputs, worker returned %d build artifacts", mod, len(record.Outputs), count)
				}
			}
			ordinary := usagePortRecordsTree(t)
			c.cache = filepath.Join(t.TempDir(), "ordinary-cache")
			usagePortBuild(t, c, ordinary, false, flags, usagePortRecordTargets...)
			usagePortCheckRecordTree(t, c, ordinary, tc.write == "1", nil)
			for _, mod := range usagePortRecordModules {
				remoteStem, ordinaryStem := usagePortStem(root, mod), usagePortStem(ordinary, mod)
				integrityEqual(t, remoteStem+".olean", integrityRead(t, ordinaryStem+".olean"))
				for _, ext := range []string{"qtrace", "qcontrib"} {
					integrityEqual(t, remoteStem+"."+ext, integrityRead(t, ordinaryStem+"."+ext))
				}
			}
			if tc.name != "restored" {
				return
			}

			cached := usagePortRecordsTree(t)
			c.cache = filepath.Join(t.TempDir(), "action-hit-cache")
			before := len(calls())
			out, hits := usagePortBuild(t, c, cached, true, flags, usagePortRecordTargets...)
			usagePortTargets(t, calls()[before:])
			usagePortSummary(t, out, "ok", 0, 4, 0)
			for _, mod := range usagePortRecordModules {
				want[mod] = "cached"
				usagePortRowRecord(t, hits[mod], usagePortTraceAt(t, root, mod).Remote)
				stem := usagePortStem(cached, mod)
				for _, ext := range []string{"qtrace", "qcontrib", "qtimes", "reads.json"} {
					integrityEqual(t, stem+"."+ext, integrityRead(t, usagePortStem(root, mod)+"."+ext))
				}
				integrityEqual(t, stem+".olean", integrityRead(t, usagePortStem(root, mod)+".olean"))
			}
			usagePortRows(t, hits, want)
			usagePortCheckRecordTree(t, c, cached, true, hits)

			nativeRouteWrite(t, filepath.Join(cached, "P/A.lean"), usagePortA+usagePortUnused, 0644)
			before = len(calls())
			out, edited := usagePortBuild(t, c, cached, true, flags, "+P.B")
			usagePortTargets(t, calls()[before:], "src/P/A.lean")
			usagePortRows(t, edited, map[string]string{"P.A": "executed", "P.B": "kept"})
			usagePortSummary(t, out, "ok", 1, 0, 1)
			integrityEqual(t, usagePortStem(cached, "P.B")+".qtrace", integrityRead(t, usagePortStem(root, "P.B")+".qtrace"))
		})
	}
}

func TestUsageKeepSwitchDoesNotChangeServiceActionIdentity(t *testing.T) {
	c := startCachePolicyCase(t)
	calls := observeNativeRoute(c, nil)
	var seed, seedCache string
	first := map[string]digest.Digest{}
	for _, mode := range []string{"default", "enabled-generation", "disabled", "malformed"} {
		t.Run(mode, func(t *testing.T) {
			root := usagePortRecordsTree(t)
			c.cache = filepath.Join(t.TempDir(), "cache")
			rule := "no-entry"
			switch mode {
			case "enabled-generation":
				usageSetControl(t, c.cache, true, 3)
			case "disabled":
				usageSetControl(t, c.cache, false, 4)
				rule = "cutoff-disabled"
			case "malformed":
				usageSetControl(t, c.cache, true, 3)
				nativeRouteWrite(t, filepath.Join(usageStore(c.cache), "ctl", "cutoff"), `{"enabled":"typo"}`, 0644)
				rule = "store-unreadable"
			}
			log := filepath.Join(t.TempDir(), "decisions.jsonl")
			flags := []string{"LAKE_REMOTE_EXEC_SKIP_CACHE=1"}
			before := len(calls())
			out, rows := usagePortBuild(t, c, root, true, append(slices.Clone(flags), "LAKE_USAGE_DECISIONS="+log), usagePortRecordTargets...)
			usagePortSummary(t, out, "ok", 4, 0, 0)
			usageRequireDecision(t, log, "P.A", "compile", rule)
			want := map[string]string{}
			for _, mod := range usagePortRecordModules {
				want[mod] = "executed"
				rel := strings.ReplaceAll(mod, ".", "/") + ".lean"
				call := nativeRouteAction(t, calls()[before:], "src/"+rel)
				usagePortRecordAction(t, c, call, mod, string(integrityRead(t, filepath.Join(root, rel))),
					mod == "M" || mod == "Postponed", mod == "Postponed")
				if mode == "default" {
					first[mod] = call.id
				} else if first[mod] != call.id {
					t.Errorf("control %s changed %s's action: got %s, want %s", mode, mod, call.id, first[mod])
				}
			}
			usagePortRows(t, rows, want)
			if mode == "default" {
				seed, seedCache = root, c.cache
			}
			if mode == "disabled" {
				nativeRouteWrite(t, filepath.Join(root, "P/A.lean"), usagePortA+usagePortUnused, 0644)
				before = len(calls())
				editLog := filepath.Join(t.TempDir(), "edit.jsonl")
				_, edited := usagePortBuild(t, c, root, true, append(flags, "LAKE_USAGE_DECISIONS="+editLog), "+P.B")
				usageRequireDecision(t, editLog, "P.B", "compile", "cutoff-disabled")
				usagePortTargets(t, calls()[before:], "src/P/A.lean", "src/P/B.lean")
				usagePortRows(t, edited, map[string]string{"P.A": "executed", "P.B": "executed"})
			}
		})
	}
	c.cache = seedCache
	for _, tc := range []struct {
		root       string
		enabled    bool
		generation int
	}{
		{usagePortRecordsTree(t), false, 1}, {seed, false, 1}, {seed, true, 2},
	} {
		usageSetControl(t, c.cache, tc.enabled, tc.generation)
		before := len(calls())
		log := filepath.Join(t.TempDir(), "replay.jsonl")
		_, replay := usagePortBuild(t, c, tc.root, true, []string{"LAKE_USAGE_DECISIONS="+log}, "+P.B")
		usagePortTargets(t, calls()[before:])
		if decisions := usageDecisionRows(t, log); len(decisions) != 0 {
			t.Fatalf("current compiled outputs required a decision: %+v", decisions)
		}
		for _, mod := range []string{"P.A", "P.B"} {
			want := "stamp"
			if tc.root != seed {
				want = "local-cache"
			}
			usagePortRowRecord(t, logOutcomeAssert(t, replay, mod, want, ""), usagePortTraceAt(t, seed, mod).Remote)
		}
	}
	nativeRouteWrite(t, filepath.Join(seed, "P/A.lean"), usagePortA+usagePortUnused, 0644)
	before := len(calls())
	log := filepath.Join(t.TempDir(), "re-enabled.jsonl")
	out, rows := usagePortBuild(t, c, seed, true, []string{"LAKE_REMOTE_EXEC_SKIP_CACHE=1", "LAKE_USAGE_DECISIONS="+log}, "+P.B")
	usagePortTargets(t, calls()[before:], "src/P/A.lean")
	usagePortRows(t, rows, map[string]string{"P.A": "executed", "P.B": "kept"})
	if row := usageRequireDecision(t, log, "P.B", "keep", ""); row.Generation != 2 || !strings.Contains(out, "Replayed P.B") {
		t.Fatalf("re-enabled cutoff did not keep at generation 2: %+v\n%s", row, out)
	}
}

func usagePortNoRecords(t *testing.T, stem string) {
	t.Helper()
	for _, ext := range []string{"qtrace", "qcontrib", "qtimes", "reads.json", "service-reads.json"} {
		integrityAbsent(t, stem+"."+ext)
	}
}

func TestUsageKeepSwitchGatesOrdinaryCheckerAndReplay(t *testing.T) {
	for _, tc := range []struct {
		name, source, edited, value, verdict, rule string
		enabled                                    bool
	}{
		{"unused-off", usagePortA, usagePortA + usagePortUnused, "1", "compile", "cutoff-disabled", false},
		{"unused-on", usagePortA, usagePortA + usagePortUnused, "1", "keep", "", true},
		{"changed-answer-on", "def a : Nat := 1 - 1\n", "def a : Nat := 2 - 2\n", "0", "compile", "question", true},
		{"changed-answer-off", "def a : Nat := 1 - 1\n", "def a : Nat := 2 - 2\n", "0", "compile", "cutoff-disabled", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			c := startCachePolicyCase(t)
			root := writeCacheTestTree(t, usagePortPackage, map[string]string{
				"P/A.lean": tc.source,
				"P/B.lean": "import P.A\ntheorem b : a = " + tc.value + " := rfl\n",
			})
			usagePortBuild(t, c, root, false, nil, "+P.B")
			stem := usagePortStem(root, "P.B")
			seed := integrityRead(t, stem+".olean")
			usageSetControl(t, c.cache, tc.enabled, 1)
			log := filepath.Join(t.TempDir(), "decision.jsonl")
			nativeRouteWrite(t, filepath.Join(root, "P/A.lean"), tc.edited, 0644)
			out, _ := usagePortBuild(t, c, root, false, []string{"LAKE_USAGE_DECISIONS="+log}, "+P.B")
			row := usageRequireDecision(t, log, "P.B", tc.verdict, tc.rule)
			trace := usagePortTraceAt(t, root, "P.B")
			if row.Generation != 1 || c.fake.executeCount.Load() != 0 {
				t.Fatalf("ordinary decision used the wrong generation or service: %+v\n%s", row, out)
			}
			if tc.verdict == "keep" {
				if !strings.Contains(out, "Replayed P.B") || trace.UsageKeep == nil || trace.UsageKeep.Generation != 1 {
					t.Fatalf("ordinary keep was not published:\n%s", out)
				}
				integrityEqual(t, stem+".olean", seed)
			} else if !strings.Contains(out, "Built P.B") || trace.UsageKeep != nil {
				t.Fatalf("ordinary compile published a keep:\n%s", out)
			}
		})
	}
}

func TestServiceUsageIndexRequiresUsableRecordAndKeepEnabled(t *testing.T) {
	for _, tc := range []struct {
		name, refused                 string
		serviceSeed, sameTree, broken bool
	}{
		{name: "fresh-service-entry", serviceSeed: true},
		{name: "fresh-control-off", serviceSeed: true, refused: "cutoff-disabled"},
		{name: "fresh-ordinary-entry"},
		{name: "invalid-service-trace", serviceSeed: true, sameTree: true, broken: true},
		{name: "invalid-ordinary-trace", sameTree: true, broken: true},
		{name: "stale-ordinary-trace", sameTree: true},
		{name: "missing-question-trace", serviceSeed: true, refused: "store-unreadable"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			c := startCachePolicyCase(t)
			calls := observeNativeRoute(c, nil)
			seed := usagePortChain(t)
			flags := []string{"LAKE_REMOTE_EXEC_SKIP_CACHE=1"}
			usagePortBuild(t, c, seed, tc.serviceSeed, flags, "+P.B")
			stem := usagePortStem(seed, "P.B")
			original := usagePortTraceAt(t, seed, "P.B")
			olean := integrityRead(t, stem+".olean")
			entry := usageRequireEntry(t, c.cache, "P.B", stem, digest.NewFromBlob(olean).Hash)
			mappingDir := filepath.Join(c.cache, "outputs", usagePortPackage)
			mapping := usagePortRead[usagePortMapping](t, filepath.Join(mappingDir, original.DepHash+".json"))
			if (original.Remote != nil) != tc.serviceSeed || !reflect.DeepEqual(mapping.Remote, original.Remote) || mapping.Data["qc"] == nil {
				t.Fatal("the seed mapping did not bind B's contribution and compile provenance")
			}
			root := usagePortChain(t)
			if tc.sameTree {
				root = seed
			} else {
				integrityAbsent(t, usagePortStem(root, "P.B")+".trace")
			}
			if tc.broken {
				nativeRouteWrite(t, stem+".trace", "not a trace", 0644)
			}
			if tc.name == "fresh-ordinary-entry" {
				control := usagePortChain(t)
				cache := filepath.Join(t.TempDir(), "ordinary-cache")
				integrityOK(t, os.CopyFS(cache, os.DirFS(c.cache)))
				log := filepath.Join(t.TempDir(), "ordinary.jsonl")
				nativeRouteWrite(t, filepath.Join(control, "P/A.lean"), usagePortA+usagePortUnused, 0644)
				usagePortBuild(t, c, control, false, []string{"LAKE_CACHE_DIR="+cache, "LAKE_USAGE_DECISIONS="+log}, "+P.B")
				if decision := usageRequireDecision(t, log, "P.B", "keep", ""); decision.Entry != entry.Name {
					t.Fatalf("ordinary control kept a different entry: %+v", decision)
				}
				integrityEqual(t, usagePortStem(control, "P.B")+".olean", olean)
			}
			switch tc.refused {
			case "cutoff-disabled":
				usageSetControl(t, c.cache, false, 1)
			case "store-unreadable":
				integrityOK(t, os.Remove(filepath.Join(usageStore(c.cache), "cas", entry.Trace)))
			}
			mapsBefore := snapshotFiles(t, mappingDir)
			nativeRouteWrite(t, filepath.Join(root, "P/A.lean"), usagePortA+usagePortUnused, 0644)
			before := len(calls())
			log := filepath.Join(t.TempDir(), "decisions.jsonl")
			_, rows := usagePortBuild(t, c, root, true, append(flags, "LAKE_USAGE_DECISIONS="+log), "+P.B")
			trace := usagePortTraceAt(t, root, "P.B")
			if trace.DepHash == original.DepHash {
				t.Fatal("unused edit did not change the input hash")
			}
			file := filepath.Join(mappingDir, trace.DepHash+".json")
			if _, ok := mapsBefore[file]; ok {
				t.Fatalf("new input hash was already mapped: %s", file)
			}
			updated := usagePortRead[usagePortMapping](t, file)
			if tc.refused == "" {
				decision := usageRequireDecision(t, log, "P.B", "keep", "")
				usagePortTargets(t, calls()[before:], "src/P/A.lean")
				usagePortRows(t, rows, map[string]string{"P.A": "executed", "P.B": "kept"})
				if decision.Entry != entry.Name || updated.UsageKeep == nil || updated.UsageKeep.Generation != decision.Generation {
					t.Fatalf("new mapping used the wrong entry or generation: %+v, %+v", decision, updated)
				}
				integrityEqual(t, usagePortStem(root, "P.B")+".olean", olean)
			} else {
				usageRequireDecision(t, log, "P.B", "compile", tc.refused)
				usagePortTargets(t, calls()[before:], "src/P/A.lean", "src/P/B.lean")
				usagePortRows(t, rows, map[string]string{"P.A": "executed", "P.B": "executed"})
				if updated.UsageKeep != nil {
					t.Fatalf("the replacement compile published a keep: %+v", updated)
				}
			}
		})
	}
}

func TestServiceUsageKeepNoBuildDoesNotPublish(t *testing.T) {
	for _, edit := range []string{"unused", "used"} {
		t.Run(edit, func(t *testing.T) {
			c := startCachePolicyCase(t)
			traffic := observeSession(c, nil)
			root := usagePortChain(t)
			usagePortBuild(t, c, root, true, nil, "+P.B")
			original := usagePortTraceAt(t, root, "P.B")
			source := usagePortA + usagePortUnused
			if edit == "used" {
				source = "def a : Nat := 5\n"
			}
			nativeRouteWrite(t, filepath.Join(root, "P/A.lean"), source, 0644)
			usagePortBuild(t, c, root, true, nil, "+P.A")
			ranges := []string{filepath.Join(c.cache, "outputs"), usageStore(c.cache)}
			priorCache := snapshotFiles(t, ranges...)
			stem := usagePortStem(root, "P.B")
			priorFiles := usagePortModuleFiles(t, stem)
			beforeA, beforeB := len(traffic.requests("P.A")), len(traffic.requests("P.B"))
			c.probeUnavailable.Store(true)
			log := filepath.Join(t.TempDir(), "lake.jsonl")
			decisions := filepath.Join(t.TempDir(), "no-build.jsonl")
			out, err := runSessionBuild(t, c, root, t.TempDir(), "fail", []string{
				"LAKE_ARTIFACT_CACHE=1", "LAKE_RESTORE_ARTIFACTS=1", "LAKE_REMOTE_EXEC_LOG="+log,
				"LAKE_USAGE_DECISIONS="+decisions}, "-v", "--no-build", "+P.B")
			requireSessionExit(t, out, err, 3, 0)
			if !maps.Equal(priorCache, snapshotFiles(t, ranges...)) || len(traffic.requests("P.A")) != beforeA || len(traffic.requests("P.B")) != beforeB {
				t.Fatalf("--no-build submitted a compile or modified artifact mappings or usage entries:\n%s", out)
			}
			if after := usagePortModuleFiles(t, stem); !maps.EqualFunc(priorFiles, after, bytes.Equal) {
				t.Fatalf("--no-build modified B's saved trace, records or outputs:\n%s", out)
			}
			if row := usageDecisionRows(t, decisions)["P.B"]; row.Module != "" {
				t.Fatalf("--no-build decided a stale B: %+v", row)
			}
			rows := nativeRouteLog(t, log)
			logOutcomeAssert(t, rows, "P.A", "stamp", "")
			logOutcomeAssert(t, rows, "P.B", "error", "no-build")
			if edit == "unused" {
				log := filepath.Join(t.TempDir(), "normal.jsonl")
				_, rows := usagePortBuild(t, c, root, true, []string{"LAKE_USAGE_DECISIONS="+log}, "+P.B")
				usageRequireKeptRow(t, rows, "P.B")
				usageRequireDecision(t, log, "P.B", "keep", "")
				if trace := usagePortTraceAt(t, root, "P.B"); trace.DepHash == original.DepHash ||
					trace.UsageKeep == nil || len(traffic.requests("P.B")) != beforeB {
					t.Fatal("normal fail-policy build did not commit the keep without compiling B")
				}
				integrityEqual(t, stem+".olean", priorFiles[stem+".olean"])
			}
		})
	}
}

func TestServiceUsageLogSummarizesMixedAndQuietBuilds(t *testing.T) {
	c := startCachePolicyCase(t)
	calls := observeNativeRoute(c, nil)
	tree := func() string {
		root := usagePortChain(t)
		for rel, source := range map[string]string{
			"Hit": "def cachedLeaf : Nat := 7\n",
			"Run": "def executedLeaf : Nat := 8\n",
			"Mixed": "import P.Hit\nimport P.Run\ndef mixed := cachedLeaf + executedLeaf\n",
		} {
			nativeRouteWrite(t, filepath.Join(root, "P", rel+".lean"), source, 0644)
		}
		return root
	}
	prefill := tree()
	_, cached := usagePortBuild(t, c, prefill, true, []string{"LAKE_ARTIFACT_CACHE=0", "LAKE_CACHE_DIR="+t.TempDir()}, "+P.Hit")
	usagePortRows(t, cached, map[string]string{"P.Hit": "executed"})
	root := tree()
	_, seed := usagePortBuild(t, c, root, true, nil, "+P.B")
	nativeRouteWrite(t, filepath.Join(root, "P/A.lean"), usagePortA+usagePortUnused, 0644)
	usagePortBuild(t, c, root, true, nil, "+P.A")
	a, b := usagePortTraceAt(t, root, "P.A"), usagePortTraceAt(t, root, "P.B")
	before := len(calls())
	log := filepath.Join(t.TempDir(), "decisions.jsonl")
	out, rows := usagePortBuild(t, c, root, true, []string{"LAKE_USAGE_DECISIONS="+log}, "+P.B", "+P.Mixed")
	usageRequireDecision(t, log, "P.B", "keep", "")
	usagePortTargets(t, calls()[before:], "src/P/Run.lean", "src/P/Mixed.lean")
	usagePortRows(t, rows, map[string]string{"P.A": "stamp", "P.B": "kept", "P.Hit": "cached", "P.Run": "executed", "P.Mixed": "executed"})
	usagePortSummary(t, out, "ok", 2, 1, 1)
	for mod, record := range map[string]*nativeMigrationRecord{
		"P.A": a.Remote, "P.Hit": usagePortTraceAt(t, prefill, "P.Hit").Remote,
		"P.Run": usagePortTraceAt(t, root, "P.Run").Remote,
	} {
		usagePortRowRecord(t, rows[mod], record)
		if rows[mod].Outputs["qtrace"] == "" || rows[mod].Outputs["qcontrib"] == "" || rows[mod].Outputs["reads"] == "" {
			t.Errorf("%s log is missing compiler record digests", mod)
		}
	}
	usagePortRowRecord(t, seed["P.B"], b.Remote)
	fresh := tree()
	nativeRouteWrite(t, filepath.Join(fresh, "P/A.lean"), usagePortA+usagePortUnused, 0644)
	before = len(calls())
	_, restored := usagePortBuild(t, c, fresh, true, nil, "+P.A")
	usagePortTargets(t, calls()[before:])
	usagePortRows(t, restored, map[string]string{"P.A": "local-cache"})
	usagePortRowRecord(t, restored["P.A"], a.Remote)

	for _, service := range []bool{true, false} {
		fresh := tree()
		nativeRouteWrite(t, filepath.Join(fresh, "P/A.lean"), "def a : Nat := 67\n", 0644)
		before := len(calls())
		args := []string{"build", "+P.A"}
		if service {
			args = []string{"build", "-q", "+P.A"}
		}
		out, err := c.run(t, fresh, service, []string{"LAKE_REMOTE_EXEC_SKIP_CACHE=1"}, args...)
		if err != nil || strings.Contains(out, "lake: remote: ") || strings.Contains(out, "lake: usage: ") {
			t.Fatalf("quiet service or ordinary build printed a service summary: %v\n%s", err, out)
		}
		requireSessionOutput(t, fresh, "P.A", true)
		if service {
			usagePortTargets(t, calls()[before:], "src/P/A.lean")
		} else {
			usagePortTargets(t, calls()[before:])
		}
	}
}

func TestServiceUsageFailureKeepsCompilerDiagnosticWhenPackCannotBeRemoved(t *testing.T) {
	for _, mode := range []string{"cold-error", "stale-worker-exit", "blocked-worker-exit", "stale-deadline", "blocked-deadline", "deadline-cutoff-off"} {
		t.Run(mode, func(t *testing.T) {
			c := startCachePolicyCase(t)
			const stderrText = "worker stopped original Lean process"
			stderr := c.fake.CAS.Put([]byte(stderrText+"\n"))
			deadline := strings.Contains(mode, "deadline")
			traffic := observeSession(c, func(r sessionRequest) (*repb.ExecuteResponse, error) {
				if r.target != "P.A" || r.attempt == 1 {
					return nil, nil
				}
				if deadline {
					return sessionReply(codes.DeadlineExceeded, "usage-port deadline"), nil
				}
				return &repb.ExecuteResponse{Result: &repb.ActionResult{ExitCode: 137, StderrDigest: stderr.ToProto()}}, nil
			})
			calls := observeNativeRoute(c, nil)
			root := usagePortChain(t)
			stem := usagePortStem(root, "P.A")
			exitCode := 137
			var savedTrace, savedQuestion []byte
			if mode == "cold-error" {
				exitCode = 1
				nativeRouteWrite(t, filepath.Join(root, "P/A.lean"), "#check noSuchUsagePortConstant\n", 0644)
			} else {
				if mode == "deadline-cutoff-off" {
					usageSetControl(t, c.cache, false, 1)
				}
				usagePortBuild(t, c, root, true, nil, "+P.A")
				usageRequireEntry(t, c.cache, "P.A", stem, digest.NewFromBlob(integrityRead(t, stem+".olean")).Hash)
				savedTrace = integrityRead(t, stem+".trace")
				savedQuestion = integrityRead(t, stem+".qtrace")
				if strings.HasPrefix(mode, "blocked") {
					integrityOK(t, os.Remove(stem+".qtrace"))
					integrityOK(t, os.Mkdir(stem+".qtrace", 0755))
				}
				nativeRouteWrite(t, filepath.Join(root, "P/A.lean"), usagePortA+usagePortUnused, 0644)
			}
			log := filepath.Join(t.TempDir(), "lake.jsonl")
			out, err := runSessionBuild(t, c, root, t.TempDir(), "fail", []string{"LAKE_REMOTE_EXEC_LOG="+log}, "+P.A")
			requireSessionExit(t, out, err, 1, 0)
			rows := nativeRouteLog(t, log)
			if len(rows) != 1 {
				t.Fatalf("failure did not write exactly one target outcome: %+v", rows)
			}
			if deadline {
				r := logOutcomeAssert(t, rows, "P.A", "timeout", "")
				if r.ExitCode != nil || !strings.Contains(out, "the build service's run of P.A failed") {
					t.Errorf("deadline reported a compiler exit or lost the failure diagnostic: %+v\n%s", r, out)
				}
			} else {
				r := logOutcomeAssert(t, rows, "P.A", "executed", "")
				diagnostic := stderrText
				if mode == "cold-error" {
					diagnostic = "Unknown identifier `noSuchUsagePortConstant`"
				}
				if r.ExitCode == nil || *r.ExitCode != exitCode || !strings.Contains(out, diagnostic) ||
					!strings.Contains(out, "error: build failed") || strings.Contains(out, "unexpected output") {
					t.Errorf("lost original compiler exit %d or diagnostics: %+v\n%s", exitCode, r, out)
				}
			}
			wantRequests := 2
			if mode == "cold-error" {
				wantRequests = 1
				requireSessionOutput(t, root, "P.A", false)
				integrityAbsent(t, stem+".trace")
				call := nativeRouteAction(t, calls(), "src/P/A.lean")
				usagePortRecordAction(t, c, call, "P.A", "#check noSuchUsagePortConstant\n", false, false)
				ordinary := usagePortChain(t)
				nativeRouteWrite(t, filepath.Join(ordinary, "P/A.lean"), "#check noSuchUsagePortConstant\n", 0644)
				log := filepath.Join(t.TempDir(), "ordinary.jsonl")
				before := len(calls())
				out, err := c.run(t, ordinary, false, []string{"LAKE_REMOTE_EXEC_LOG=" + log}, "build", "+P.A")
				nativeRouteExit(t, out, err, 1)
				usagePortTargets(t, calls()[before:])
				integrityAbsent(t, log)
				usagePortNoRecords(t, usagePortStem(ordinary, "P.A"))
				if !strings.Contains(out, "Unknown identifier `noSuchUsagePortConstant`") {
					t.Fatalf("explicit ordinary compile lost its own diagnostic:\n%s", out)
				}
			}
			if len(traffic.requests("P.A")) != wantRequests {
				t.Errorf("failure caused a retry: %v", traffic.requests("P.A"))
			}
			switch {
			case deadline:
				integrityEqual(t, stem+".trace", savedTrace)
				if strings.HasPrefix(mode, "blocked") {
					if !integrityStat(t, stem+".qtrace").IsDir() {
						t.Fatal("the timed-out request changed the blocked question trace path")
					}
				} else {
					integrityEqual(t, stem+".qtrace", savedQuestion)
				}
			case strings.HasPrefix(mode, "blocked"):
				warned := false
				for line := range strings.SplitSeq(out, "\n") {
					warned = warned || strings.Contains(line, "warning: ") && strings.Contains(line, ".qtrace")
				}
				if !integrityStat(t, stem+".qtrace").IsDir() || !warned {
					t.Errorf("blocked unlink did not warn and preserve the original compiler failure:\n%s", out)
				}
				integrityAbsent(t, stem+".trace")
			default:
				usagePortNoRecords(t, stem)
			}
		})
	}
}

func TestServiceRejectsCorruptUsageBlobBeforePublishingPack(t *testing.T) {
	c := startCachePolicyCase(t)
	var key atomic.Pointer[digest.Digest]
	var corruptReads atomic.Int64
	c.fake.CAS.readOverride = func(d digest.Digest) ([]byte, bool) {
		if target := key.Load(); target != nil && d == *target {
			corruptReads.Add(1)
			return []byte("bad usage sidecar bytes"), true
		}
		return nil, false
	}
	worker := c.fake.handler
	c.fake.handler = func(req *repb.ExecuteRequest) (*repb.ExecuteResponse, error) {
		result, err := worker(req)
		for _, output := range result.GetResult().GetOutputFiles() {
			if output.GetPath() == "lib/usageport/P/B.qtrace" {
				d := digest.NewFromProtoUnvalidated(output.GetDigest())
				key.Store(&d)
			}
		}
		return result, err
	}
	root := usagePortChain(t)
	log := filepath.Join(t.TempDir(), "lake.jsonl")
	out, err := runSessionBuild(t, c, root, t.TempDir(), "fail", []string{
		"LAKE_ARTIFACT_CACHE=1", "LAKE_RESTORE_ARTIFACTS=1", "LAKE_REMOTE_EXEC_LOG="+log}, "+P.B")
	requireSessionExit(t, out, err, 1, 0)
	rows := nativeRouteLog(t, log)
	logOutcomeAssert(t, rows, "P.A", "executed", "")
	if b := logOutcomeAssert(t, rows, "P.B", "error", "materialize"); b.ExitCode == nil || *b.ExitCode != 0 || corruptReads.Load() == 0 {
		t.Fatalf("corruption did not fail after the successful compiler exit: %+v, reads=%d\n%s", b, corruptReads.Load(), out)
	}
	stem := usagePortStem(root, "P.B")
	integrityAbsent(t, stem+".trace")
	integrityAbsent(t, stem+".qtrace")
	usageRequireNoEntry(t, c.cache, "P.A", "P.B")
	mapping := filepath.Join(c.cache, "outputs", usagePortPackage, usagePortTraceAt(t, root, "P.A").DepHash+".json")
	if files := integrityFiles(t, filepath.Dir(mapping), ".json"); !slices.Equal(files, []string{mapping}) {
		t.Fatalf("corrupt output published a mapping: %v", files)
	}
}

func TestServiceUsageIndexRestoresAfterRecheckAndOrdinaryAcceptance(t *testing.T) {
	for _, service := range []bool{false, true} {
		t.Run(fmt.Sprintf("recheck-service=%t", service), func(t *testing.T) {
			c := startCachePolicyCase(t)
			calls := observeNativeRoute(c, nil)
			const a = "def a : Nat := 1 - 1\n"
			tree := func() string {
				return writeCacheTestTree(t, usagePortPackage, map[string]string{
					"P/A.lean": a,
					"P/B.lean": "import P.A\ntheorem b : a = 0 := rfl\n",
				})
			}
			root := tree()
			flags := []string{"LAKE_REMOTE_EXEC_SKIP_CACHE=1"}
			usagePortBuild(t, c, root, true, flags, "+P.B")
			seed := usagePortTraceAt(t, root, "P.B")
			stem := usagePortStem(root, "P.B")
			oldOlean := integrityRead(t, stem+".olean")
			old := usageRequireEntry(t, c.cache, "P.B", stem, digest.NewFromBlob(oldOlean).Hash)
			nativeRouteWrite(t, filepath.Join(root, "P/A.lean"), "def a : Nat := 2 - 2\n", 0644)
			before := len(calls())
			log := filepath.Join(t.TempDir(), "recheck.jsonl")
			out, rows := usagePortBuild(t, c, root, service, append(slices.Clone(flags), "LAKE_USAGE_DECISIONS="+log), "+P.B")
			usageRequireDecision(t, log, "P.B", "compile", "question")
			if service {
				usagePortTargets(t, calls()[before:], "src/P/A.lean", "src/P/B.lean")
				usagePortRows(t, rows, map[string]string{"P.A": "executed", "P.B": "executed"})
			} else {
				usagePortTargets(t, calls()[before:])
				if !strings.Contains(out, "Built P.B") {
					t.Fatalf("ordinary recheck did not compile P.B:\n%s", out)
				}
			}
			current := usageRequireEntry(t, c.cache, "P.B", stem, digest.NewFromBlob(integrityRead(t, stem+".olean")).Hash)
			if current.Name == old.Name {
				t.Fatal("the changed answer did not produce a distinct indexed compile")
			}
			nativeRouteWrite(t, filepath.Join(root, "P/A.lean"), a+usagePortUnused, 0644)
			before = len(calls())
			log = filepath.Join(t.TempDir(), "reverted.jsonl")
			lazy := append(slices.Clone(flags), "LAKE_REMOTE_EXEC_LAZY=1")
			usagePortBuild(t, c, root, true, lazy, "+P.A:olean")
			out, rows = usagePortBuild(t, c, root, true, append(slices.Clone(lazy), "LAKE_USAGE_DECISIONS="+log), "+P.B")
			usagePortTargets(t, calls()[before:], "src/P/A.lean")
			usageRequireKeptRow(t, rows, "P.B")
			kept := usageRequireDecision(t, log, "P.B", "keep", "")
			retained := usagePortTraceAt(t, root, "P.B")
			if kept.Candidates != 2 || kept.Entry != old.Name || retained.DepHash == seed.DepHash ||
				retained.Remote != nil || retained.UsageKeep == nil || retained.UsageKeep.Generation != kept.Generation {
				t.Fatalf("earlier compile was not kept under the changed key: %+v\n%s", kept, out)
			}
			integrityEqual(t, stem+".olean", oldOlean)
			before = len(calls())
			_, replay := usagePortBuild(t, c, root, true, lazy, "+P.B")
			usagePortTargets(t, calls()[before:])
			nativeRouteReplay(t, replay["P.B"])
			nativeRouteWrite(t, filepath.Join(root, "P/C.lean"), "import P.B\ndef c : a = 0 := b\n", 0644)
			before = len(calls())
			_, importer := usagePortBuild(t, c, root, true, lazy, "+P.C")
			usagePortTargets(t, calls()[before:], "src/P/B.lean", "src/P/C.lean")
			logOutcomeAssert(t, importer, "P.C", "executed", "")
			call := nativeRouteAction(t, calls()[before:], "src/P/C.lean")
			b := nativeRouteAction(t, calls()[before:], "src/P/B.lean")
			const bPath = "lib/usageport/P/B.olean"
			if got := b.output(t, bPath); got != digest.NewFromBlob(oldOlean) {
				t.Fatalf("promotion changed the kept B bytes: %s", got)
			}
			nativeRouteInput(t, c, call, bPath, digest.NewFromBlob(oldOlean))
			ordinary := tree()
			localCache := filepath.Join(t.TempDir(), "ordinary-cache")
			integrityOK(t, os.CopyFS(localCache, os.DirFS(c.cache)))
			nativeRouteWrite(t, filepath.Join(ordinary, "P/A.lean"), a+usagePortUnused+"def otherUnused := 1\n", 0644)
			log = filepath.Join(t.TempDir(), "ordinary.jsonl")
			usagePortBuild(t, c, ordinary, false, []string{"LAKE_CACHE_DIR="+localCache, "LAKE_USAGE_DECISIONS="+log}, "+P.B")
			if kept := usageRequireDecision(t, log, "P.B", "keep", ""); kept.Entry != old.Name {
				t.Fatalf("ordinary build kept a different entry: %+v", kept)
			}
			integrityEqual(t, usagePortStem(ordinary, "P.B")+".olean", oldOlean)
		})
	}
}

func TestServiceUsageKeepDoesNotUseOutputMtimesAsInputs(t *testing.T) {
	c := startCachePolicyCase(t)
	calls := observeNativeRoute(c, nil)
	root := usagePortChain(t)
	flags := []string{"LAKE_ARTIFACT_CACHE=0", "LAKE_RESTORE_ARTIFACTS=0"}
	usagePortBuild(t, c, root, true, flags, "+P.B")
	stem := usagePortStem(root, "P.B")
	saved := integrityRead(t, stem+".olean")
	a := usagePortStem(root, "P.A")
	old := time.Unix(946684800, 0)
	for _, ext := range []string{".olean", ".qcontrib"} {
		integrityOK(t, os.Chtimes(a+ext, old, old))
	}
	nativeRouteWrite(t, filepath.Join(root, "P/A.lean"), usagePortA+usagePortUnused, 0644)
	usagePortBuild(t, c, root, true, flags, "+P.A")
	for _, ext := range []string{".olean", ".ilean", ".qcontrib", ".qtrace"} {
		before := integrityRead(t, a+ext)
		integrityOK(t, os.Chtimes(a+ext, old, old))
		integrityEqual(t, a+ext, before)
	}
	before := len(calls())
	log := filepath.Join(t.TempDir(), "decisions.jsonl")
	_, rows := usagePortBuild(t, c, root, true, append(flags, "LAKE_USAGE_DECISIONS="+log), "+P.B")
	usagePortTargets(t, calls()[before:])
	usagePortRows(t, rows, map[string]string{"P.A": "local-cache", "P.B": "kept"})
	usageRequireDecision(t, log, "P.B", "keep", "")
	integrityEqual(t, stem+".olean", saved)
}

func TestServiceUsageKeepRequiresOriginalCompileAfterArchiveRestore(t *testing.T) {
	c := startCachePolicyCase(t)
	calls := observeNativeRoute(c, nil)
	seed := usagePortChain(t)
	flags := []string{"LAKE_REMOTE_EXEC_SKIP_CACHE=1"}
	manifest := filepath.Join(t.TempDir(), "outputs.jsonl")
	usagePortBuild(t, c, seed, true, flags, "-o", manifest, "+P.B")
	serviceCache := c.cache
	orig := usagePortTraceAt(t, seed, "P.B")
	seedStem := usagePortStem(seed, "P.B")
	seedOlean := integrityRead(t, seedStem+".olean")
	entry := usageRequireEntry(t, serviceCache, "P.B", seedStem, digest.NewFromBlob(seedOlean).Hash)
	stage := requireArchivePromotionExport(t, archivePromotionFixture{c: c, root: seed}, manifest, []string{"A", "B"})
	for _, keepIndex := range []bool{true, false} {
		t.Run(fmt.Sprintf("with-usage-store=%t", keepIndex), func(t *testing.T) {
			root := usagePortChain(t)
			c.cache = filepath.Join(t.TempDir(), "archive-only")
			out, err := c.run(t, root, false, nil, "cache", "unstage", stage)
			if err != nil {
				t.Fatalf("unstage the archive-only cache: %v\n%s", err, out)
			}
			before := len(calls())
			_, rows := usagePortBuild(t, c, root, true, flags, "--no-build", "+P.B")
			usagePortTargets(t, calls()[before:])
			usagePortRows(t, rows, map[string]string{"P.A": "local-cache", "P.B": "local-cache"})
			archive := usagePortTraceAt(t, root, "P.B")
			if !archive.FromArchive || archive.Remote != nil {
				t.Fatalf("unpacked archive was mistaken for a service compile: %+v", archive)
			}
			stem := usagePortStem(root, "P.B")
			integrityEqual(t, stem+".olean", seedOlean)
			integrityEqual(t, stem+".qcontrib", integrityRead(t, seedStem+".qcontrib"))
			integrityAbsent(t, stem+".qtrace")
			c.cache = filepath.Join(t.TempDir(), "service-cache")
			integrityOK(t, os.CopyFS(c.cache, os.DirFS(serviceCache)))
			if !keepIndex {
				integrityOK(t, os.Remove(filepath.Join(usageStore(c.cache), "idx", entry.Identity)))
			}
			nativeRouteWrite(t, filepath.Join(root, "P/A.lean"), usagePortA+usagePortUnused, 0644)
			before = len(calls())
			log := filepath.Join(t.TempDir(), "decisions.jsonl")
			out, rows = usagePortBuild(t, c, root, true, append(slices.Clone(flags), "LAKE_USAGE_DECISIONS="+log), "+P.B")
			if keepIndex {
				usagePortTargets(t, calls()[before:], "src/P/A.lean")
				usagePortRows(t, rows, map[string]string{"P.A": "executed", "P.B": "kept"})
				decision := usageRequireDecision(t, log, "P.B", "keep", "")
				integrityEqual(t, stem+".olean", seedOlean)
				integrityEqual(t, stem+".qtrace", integrityRead(t, seedStem+".qtrace"))
				if decision.Entry != entry.Name || usagePortTraceAt(t, root, "P.B").DepHash == orig.DepHash {
					t.Fatalf("stale archive did not recover the indexed compile:\n%s", out)
				}
			} else {
				usagePortTargets(t, calls()[before:], "src/P/A.lean", "src/P/B.lean")
				usagePortRows(t, rows, map[string]string{"P.A": "executed", "P.B": "executed"})
				usageRequireDecision(t, log, "P.B", "compile", "no-entry")
			}
		})
	}
}

func TestServiceUsageKeepWithRestoreDisabledMatchesOrdinary(t *testing.T) {
	c := startCachePolicyCase(t)
	service, ordinary := usagePortChain(t), usagePortChain(t)
	flags := []string{"LAKE_RESTORE_ARTIFACTS=0"}
	localCache := filepath.Join(t.TempDir(), "ordinary-cache")
	local := append(slices.Clone(flags), "LAKE_CACHE_DIR="+localCache)
	for _, step := range []string{"seed", "edit-importer", "edit-dependency"} {
		for _, root := range []string{service, ordinary} {
			switch step {
			case "edit-importer":
				nativeRouteWrite(t, filepath.Join(root, "P/B.lean"), "import P.A\ndef b : Nat := a + 1\ndef unrelatedB := 0\n", 0644)
			case "edit-dependency":
				nativeRouteWrite(t, filepath.Join(root, "P/A.lean"), usagePortA+usagePortUnused, 0644)
			}
		}
		remoteLog, localLog := filepath.Join(t.TempDir(), "service.jsonl"), filepath.Join(t.TempDir(), "ordinary.jsonl")
		_, rows := usagePortBuild(t, c, service, true, append(slices.Clone(flags), "LAKE_USAGE_DECISIONS="+remoteLog), "+P.C")
		usagePortBuild(t, c, ordinary, false, append(slices.Clone(local), "LAKE_USAGE_DECISIONS="+localLog), "+P.C")
		if step == "edit-importer" {
			logOutcomeAssert(t, rows, "P.B", "executed", "")
		}
		localDecisions, serviceDecisions := usageDecisionRows(t, localLog), usageDecisionRows(t, remoteLog)
		for _, mod := range []string{"P.A", "P.B", "P.C"} {
			s, l := usagePortStem(service, mod), usagePortStem(ordinary, mod)
			for _, ext := range []string{"qtrace", "qcontrib", "olean"} {
				integrityEqual(t, s+"."+ext, integrityRead(t, l+"."+ext))
			}
			olean := digest.NewFromBlob(integrityRead(t, l+".olean")).Hash
			usageRequireEntry(t, localCache, mod, l, olean)
			usageRequireEntry(t, c.cache, mod, s, olean)
			if localDecisions[mod].Verdict != serviceDecisions[mod].Verdict ||
				(rows[mod].Result == "kept") != (localDecisions[mod].Verdict == "keep") {
				t.Fatalf("%s %s: service and ordinary decisions differ: %+v and %+v", step, mod, serviceDecisions[mod], localDecisions[mod])
			}
		}
	}
}

func usagePortShared(t *testing.T, d string, sources map[string]string) (first, second, dep string) {
	t.Helper()
	parent := t.TempDir()
	first, second, dep = filepath.Join(parent, "first"), filepath.Join(parent, "second"), filepath.Join(parent, "dep")
	integrityOK(t, os.MkdirAll(filepath.Join(first, "P"), 0755))
	integrityOK(t, os.Mkdir(second, 0755))
	integrityOK(t, os.Mkdir(dep, 0755))
	for _, root := range []string{first, second} {
		nativeRouteWrite(t, filepath.Join(root, "lakefile.toml"), fmt.Sprintf(`name = %q
[[require]]
name = "shared"
path = "../dep"
[[lean_lib]]
name = "P"
`, filepath.Base(root)), 0644)
	}
	nativeRouteWrite(t, filepath.Join(dep, "lakefile.toml"), "name = \"shared\"\n[[lean_lib]]\nname = \"D\"\n", 0644)
	nativeRouteWrite(t, filepath.Join(dep, "D.lean"), d, 0644)
	for file, body := range sources {
		nativeRouteWrite(t, filepath.Join(first, "P", file+".lean"), body, 0644)
	}
	return first, second, dep
}

func TestServiceUsageKeepSeesSharedInputChangeWithExactOldMtime(t *testing.T) {
	c := startCachePolicyCase(t)
	calls := observeNativeRoute(c, nil)
	first, second, dep := usagePortShared(t, "def sharedValue : Nat := 1\n", map[string]string{
		"B": "import D\ndef b : Nat := sharedValue\n",
	})
	flags := []string{"LAKE_ARTIFACT_CACHE=0", "LAKE_RESTORE_ARTIFACTS=0"}
	usagePortBuild(t, c, first, true, flags, "+P.B")
	stem := usagePortStem(dep, "D")
	original := integrityRead(t, stem+".olean")
	stamps := map[string]time.Time{}
	for _, file := range []string{filepath.Join(dep, "D.lean"), stem+".olean", stem+".ilean", stem+".trace", stem+".qcontrib", stem+".qtrace"} {
		stamps[file] = integrityStat(t, file).ModTime()
	}
	nativeRouteWrite(t, filepath.Join(dep, "D.lean"), "def sharedValue : Nat := 2\n", 0644)
	before := len(calls())
	usagePortBuild(t, c, second, true, flags, "+D")
	usagePortTargets(t, calls()[before:], "src/D.lean")
	if bytes.Equal(original, integrityRead(t, stem+".olean")) {
		t.Fatal("second workspace did not really replace the shared module's output")
	}
	for file, stamp := range stamps {
		integrityOK(t, os.Chtimes(file, stamp, stamp))
		if !integrityStat(t, file).ModTime().Equal(stamp) {
			t.Fatalf("failed to restore %s's exact mtime", file)
		}
	}
	before = len(calls())
	log := filepath.Join(t.TempDir(), "decisions.jsonl")
	_, rows := usagePortBuild(t, c, first, true, append(flags, "LAKE_USAGE_DECISIONS="+log), "+P.B")
	usageRequireDecision(t, log, "P.B", "compile", "question")
	usagePortTargets(t, calls()[before:], "src/P/B.lean")
	logOutcomeAssert(t, rows, "P.B", "executed", "")
}

// FindMissingBlobs rejects a missing virtual input before Execute. The rewrapper input list observes that attempt.
func usagePortWatchSharedInputs(t *testing.T, c *cachePolicyCase) string {
	t.Helper()
	dir := t.TempDir()
	for _, name := range []string{"bootstrap", "reproxy", "remotetool", "rewrapper"} {
		dest := name
		if name == "rewrapper" {
			dest += ".real"
		}
		integrityOK(t, os.Symlink(filepath.Join(c.tools, name), filepath.Join(dir, dest)))
	}
	nativeRouteWrite(t, filepath.Join(dir, "rewrapper"), `#!/usr/bin/env python3
import hashlib, json, os, sys, tempfile
from pathlib import Path

args = sys.argv[1:]
opts = dict(arg[2:].split("=", 1) for arg in args[:args.index("--")] if arg.startswith("--") and "=" in arg)
home = Path(__file__).parent
target = opts["command_id"]
if target in {"P.E", "P.Slow", "P.M"}:
    physical = {}
    for rel in Path(opts["input_list_paths"]).read_text().splitlines():
        if rel.startswith("w/lib/shared/D."):
            data = (Path(opts["exec_root"]) / rel).read_bytes()
            physical[rel] = hashlib.sha256(data).hexdigest() + "/" + str(len(data))
    virtual = {}
    for row in Path(opts["virtual_inputs_list_paths"]).read_text().splitlines():
        rel, key = row.split(",digest=")
        rel = rel.removeprefix("path=")
        if rel.startswith("w/lib/shared/D."):
            virtual[rel] = key
    with tempfile.NamedTemporaryFile(mode="w", dir=home, prefix=target + ".", suffix=".inputs", delete=False) as f:
        json.dump({"physical": physical, "virtual": virtual}, f)
real = home / "rewrapper.real"
os.execv(real, [str(real), *args])
`, 0755)
	c.tools = dir
	return dir
}

func usagePortCheckSharedInputRetries(t *testing.T, dir, target string, want map[string]string, wantPhysical int) {
	t.Helper()
	files, err := filepath.Glob(filepath.Join(dir, target+".*.inputs"))
	integrityOK(t, err)
	var physical, virtual int
	for _, file := range files {
		wire := usagePortRead[struct{ Physical, Virtual map[string]string }](t, file)
		switch {
		case len(wire.Virtual) == 0 && maps.Equal(wire.Physical, want):
			physical++
		case len(wire.Physical) == 0 && maps.Equal(wire.Virtual, want):
			virtual++
		default:
			t.Fatalf("%s has unexpected shared inputs: %+v, want %v by digest or verified physical path", target, wire, want)
		}
	}
	if virtual != 1 || physical != wantPhysical {
		t.Fatalf("%s launched %d virtual and %d recovered physical requests, want one virtual and %d physical", target, virtual, physical, wantPhysical)
	}
}

func usagePortModuleFiles(t *testing.T, stem string) map[string][]byte {
	t.Helper()
	files, err := filepath.Glob(stem + ".*")
	integrityOK(t, err)
	got := make(map[string][]byte, len(files))
	for _, file := range files {
		got[file] = integrityRead(t, file)
	}
	return got
}

type usagePortLostInputs struct {
	byPath   map[string]string
	writes   map[digest.Digest]int64
	reported map[digest.Digest]bool
}

func usagePortCapturedSharedInputs(t *testing.T, c *cachePolicyCase, call nativeRouteCall, recorded map[string]string) map[string]string {
	t.Helper()
	tree, err := archivePromotionInputs(c, call.action.GetInputRootDigest(), call.command.GetWorkingDirectory())
	integrityOK(t, err)
	wanted := make(map[string]string)
	for path, key := range tree {
		if !strings.HasPrefix(path, "lib/shared/D.") {
			continue
		}
		rel := "w/" + path
		if recorded[rel] != key.String() {
			t.Fatalf("seed action takes %s as %s rather than the recorded digest %s", path, key, recorded[rel])
		}
		wanted[rel] = key.String()
	}
	if wanted["w/lib/shared/D.olean"] == "" {
		t.Fatal("seed action did not take D.olean")
	}
	return wanted
}

// Simulate eviction until the first physical upload. An unsuccessful virtual
// launch is observable at rewrapper and FindMissingBlobs, not at Execute.
func usagePortLoseSharedInputs(t *testing.T, c *cachePolicyCase, dep string) *usagePortLostInputs {
	t.Helper()
	stem := usagePortStem(dep, "D")
	eviction := &usagePortLostInputs{map[string]string{}, map[digest.Digest]int64{}, map[digest.Digest]bool{}}
	seed := usagePortTraceAt(t, dep, "D")
	for _, ext := range []string{"olean", "olean.server", "olean.private", "ir.sig", "ir"} {
		record, ok := seed.Remote.Outputs[ext]
		if !ok {
			continue
		}
		key, err := digest.NewFromString(record.Digest)
		integrityOK(t, err)
		if got := digest.NewFromBlob(integrityRead(t, stem+"."+ext)); got != key {
			t.Fatalf("seed D.%s has %s, want %s from its complete service record", ext, got, key)
		}
		eviction.byPath["w/lib/shared/D."+ext] = key.String()
		eviction.writes[key] = int64(c.fake.CAS.BlobWrites(key))
	}
	if _, ok := eviction.byPath["w/lib/shared/D.olean"]; !ok {
		t.Fatal("no recorded D.olean to evict")
	}
	return eviction
}

// Redirect only the staged read of a single recovery pin, after Lake's
// pinLostInput SHA-256 check. Keep its size to exercise the digest check.
func usagePortCorruptStagingRead(t *testing.T, original []byte) (flags []string, marker string) {
	t.Helper()
	dir := t.TempDir()
	src, preload := filepath.Join(dir, "read-pin.c"), filepath.Join(dir, "read-pin.so")
	replacement, marker := filepath.Join(dir, "altered"), filepath.Join(dir, "staged-read")
	altered := bytes.Clone(original)
	altered[len(altered)-1] ^= 1
	integrityOK(t, os.WriteFile(replacement, altered, 0600))
	nativeRouteWrite(t, src, `#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static atomic_uint reads;

static int open_file(const char *symbol, const char *path, int flags, mode_t mode) {
  int (*real_open)(const char *, int, ...) = dlsym(RTLD_NEXT, symbol);
  const char *name = strrchr(path, '/');
  const char *alternate = getenv("LAKE_TEST_ALTERED_PIN");
  const char *marker = getenv("LAKE_TEST_STAGED_READ");
  if (name && alternate && marker && (flags & O_ACCMODE) == O_RDONLY &&
      strcmp(name, "/lost-input-0-checkout") == 0 && atomic_fetch_add(&reads, 1) == 1) {
    int fd = real_open(alternate, flags, mode);
    if (fd < 0) return fd;
    int mark = real_open(marker, O_WRONLY | O_CREAT | O_EXCL, 0600);
    if (mark >= 0) close(mark);
    return fd;
  }
  return real_open(path, flags, mode);
}

#define INTERPOSE(symbol) \
  int symbol(const char *path, int flags, ...) { \
    va_list args; \
    va_start(args, flags); \
    mode_t mode = (flags & O_CREAT) ? va_arg(args, mode_t) : 0; \
    va_end(args); \
    return open_file(#symbol, path, flags, mode); \
  }
INTERPOSE(open)
INTERPOSE(open64)
`, 0600)
	cmd := exec.CommandContext(t.Context(), "cc", "-std=gnu11", "-shared", "-fPIC", "-o", preload, src, "-ldl")
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("build staged-read fault: %v\n%s", err, out)
	}
	return []string{"LD_PRELOAD=" + preload, "LAKE_TEST_ALTERED_PIN=" + replacement, "LAKE_TEST_STAGED_READ=" + marker}, marker
}

func TestServiceUsageKeepUsesItsCapturedSharedDependency(t *testing.T) {
	for _, arm := range []string{"while-preparing-unused", "while-preparing-used", "while-preparing-refusal",
		"unchanged-control", "unsafe-key", "same-build-refusal", "staged-digest-mismatch"} {
		t.Run(arm, func(t *testing.T) {
			var mu sync.Mutex
			var eviction *usagePortLostInputs
			var c *cachePolicyCase
			c = startCachePolicyCase(t, grpc.UnaryInterceptor(func(ctx context.Context, req any, _ *grpc.UnaryServerInfo, next grpc.UnaryHandler) (any, error) {
				reply, err := next(ctx, req)
				find, ok := req.(*repb.FindMissingBlobsRequest)
				if err != nil || !ok {
					return reply, err
				}
				mu.Lock()
				defer mu.Unlock()
				if eviction != nil {
					result := reply.(*repb.FindMissingBlobsResponse)
					for _, candidate := range find.GetBlobDigests() {
						key := digest.NewFromProtoUnvalidated(candidate)
						if baseline, lost := eviction.writes[key]; lost && int64(c.fake.CAS.BlobWrites(key)) <= baseline {
							result.MissingBlobDigests = append(result.MissingBlobDigests, candidate)
							eviction.reported[key] = true
						}
					}
				}
				return reply, nil
			}))
			const old = "def sharedValue : Nat := 1\n"
			newBody := "def sharedValue : Nat := 2\n"
			if arm == "while-preparing-unused" {
				newBody = old + "def unrelated := 0\n"
			}
			const oldProof = "import D\ntheorem m : sharedValue = 1 := rfl\n"
			d := old
			preparing := strings.HasPrefix(arm, "while-preparing-")
			refusal := arm == "same-build-refusal" || arm == "while-preparing-refusal"
			sources := map[string]string{
				"E":    "import D\ndef e : Nat := 0\n",
				"Slow": "import P.E\ndef pause : Nat := 0\n",
				"M":    "import P.Slow\n" + oldProof,
			}
			barrier := "P.Slow"
			if !preparing {
				if arm != "staged-digest-mismatch" {
					d, newBody = "module\npublic "+old, "module\npublic "+newBody
				}
				sources = map[string]string{"M": oldProof}
				barrier = "P.M"
			}
			first, second, dep := usagePortShared(t, d, sources)
			flags := []string{"LAKE_ARTIFACT_CACHE=0",
				"LAKE_RESTORE_ARTIFACTS=0", "LAKE_REMOTE_EXEC_LAZY=0", "LAKE_REMOTE_EXEC_SKIP_CACHE=1",
				"LAKE_REMOTE_EXEC_FALLBACK=fail", "LAKE_REMOTE_EXEC_INSTANCE=lean"}
			var held atomic.Bool
			traffic := observeSession(c, func(r sessionRequest) (*repb.ExecuteResponse, error) {
				if preparing && r.target == "P.E" && r.attempt == 2 {
					// Evict again for Slow, after E's recovery has uploaded and reached Execute.
					mu.Lock()
					for key := range eviction.writes {
						eviction.writes[key] = int64(c.fake.CAS.BlobWrites(key))
					}
					mu.Unlock()
				}
				if r.target != barrier || r.attempt != 2 {
					return nil, nil
				}
				if preparing {
					if _, err := os.Stat(usagePortStem(first, "P.E") + ".qcontrib"); err != nil {
						return nil, status.Errorf(codes.Internal, "E has not finished before Slow: %v", err)
					}
				}
				if arm != "unchanged-control" {
					if err := os.WriteFile(filepath.Join(dep, "D.lean"), []byte(newBody), 0644); err != nil {
						return nil, err
					}
					if out, err := c.run(t, second, true, flags, "build", "+D"); err != nil {
						return nil, fmt.Errorf("replace shared dependency in second workspace: %w\n%s", err, out)
					}
				}
				held.Store(true)
				return nil, nil
			})
			calls := observeNativeRoute(c, nil)
			usagePortBuild(t, c, first, true, flags, "+P.M")
			stem := usagePortStem(first, "P.M")
			initialOlean := integrityRead(t, stem+".olean")
			usageRequireEntry(t, c.cache, "P.M", stem, digest.NewFromBlob(initialOlean).Hash)
			beforeD := usagePortTraceAt(t, dep, "D").Remote.Outputs["olean"].Digest
			beforeOutputs := usagePortTraceAt(t, dep, "D").Remote.Outputs
			capture := usagePortWatchSharedInputs(t, c)
			lost := usagePortLoseSharedInputs(t, c, dep)
			targets := []string{barrier}
			if preparing {
				targets = []string{"P.E", barrier}
			}
			required := make(map[string]map[string]string, len(targets))
			wantReported := make(map[string]bool)
			for _, target := range targets {
				source := "src/" + strings.ReplaceAll(target, ".", "/") + ".lean"
				required[target] = usagePortCapturedSharedInputs(t, c, nativeRouteAction(t, calls(), source), lost.byPath)
				for _, key := range required[target] {
					wantReported[key] = true
				}
			}
			var marker string
			if arm == "staged-digest-mismatch" {
				extra, injected := usagePortCorruptStagingRead(t, integrityRead(t, usagePortStem(dep, "D")+".olean"))
				flags, marker = append(flags, extra...), injected
			}
			mu.Lock()
			eviction = lost
			mu.Unlock()
			if preparing {
				nativeRouteWrite(t, filepath.Join(first, "P/E.lean"), sources["E"]+"def unusedE := 1\n", 0644)
				nativeRouteWrite(t, filepath.Join(first, "P/Slow.lean"), sources["Slow"]+"def unusedSlow := 1\n", 0644)
			}
			if refusal || !preparing {
				proof := oldProof
				if preparing {
					proof = sources["M"]
				}
				if refusal {
					proof = strings.Replace(proof, " = 1", " = 2", 1)
				}
				nativeRouteWrite(t, filepath.Join(first, "P/M.lean"), proof+"\n/- held recovery -/\n", 0644)
			}
			var seedFiles map[string][]byte
			if arm == "staged-digest-mismatch" {
				seedFiles = usagePortModuleFiles(t, stem)
				for _, ext := range []string{"olean", "qtrace", "qcontrib", "reads.json", "trace"} {
					if _, ok := seedFiles[stem+"."+ext]; !ok {
						t.Fatalf("seed build left no %s.%s to compare", stem, ext)
					}
				}
			}
			before := len(calls())
			logfile := filepath.Join(t.TempDir(), "lake.jsonl")
			decisions := filepath.Join(t.TempDir(), "decisions.jsonl")
			out, err := c.run(t, first, true, append(slices.Clone(flags), "LAKE_REMOTE_EXEC_LOG="+logfile,
				"LAKE_USAGE_DECISIONS="+decisions), "build", "-v", "+P.M")
			mu.Lock()
			reported := maps.Clone(lost.reported)
			eviction = nil
			mu.Unlock()
			if arm == "staged-digest-mismatch" {
				nativeRouteExit(t, out, err, 1)
				integrityStat(t, marker)
				usagePortCheckSharedInputRetries(t, capture, barrier, required[barrier], 0)
				if len(reported) != 1 || held.Load() || len(traffic.requests("P.M")) != 1 ||
					!strings.Contains(out, "staged input lib/shared/D.olean does not match "+beforeD) {
					t.Fatalf("corrupted pin must fail expectedDigest before rewrapper or Execute:\n%s", out)
				}
				if after := usagePortModuleFiles(t, stem); !maps.EqualFunc(seedFiles, after, bytes.Equal) {
					t.Fatalf("the failed attempt changed P.M's outputs: seed %v, after %v", slices.Sorted(maps.Keys(seedFiles)), slices.Sorted(maps.Keys(after)))
				}
				return
			}
			rows := nativeRouteLog(t, logfile)
			if !held.Load() || len(reported) != len(wantReported) {
				t.Fatalf("race did not hold the retry after reporting D's inputs lost: held=%t lost=%v, want %v\n%s", held.Load(), reported, wantReported, out)
			}
			for key := range reported {
				if !wantReported[key.String()] {
					t.Fatalf("unexpected missing input %s, want %v", key, wantReported)
				}
			}
			wantD := 2
			if arm == "unchanged-control" {
				wantD = 1
			}
			afterOutputs := usagePortTraceAt(t, dep, "D").Remote.Outputs
			if len(traffic.requests("D")) != wantD {
				t.Fatalf("unexpected shared output replacement: D requests=%v", traffic.requests("D"))
			}
			// The body of a module-system definition is private here, so only its private olean and IR change.
			var wantChanged, wantKept []string
			switch {
			case wantD == 1:
				if len(beforeOutputs) == 0 || !maps.Equal(beforeOutputs, afterOutputs) {
					t.Fatalf("unchanged D's outputs changed: %v -> %v", beforeOutputs, afterOutputs)
				}
			case strings.HasPrefix(d, "module\n"):
				wantChanged, wantKept = []string{"olean.private", "ir"}, []string{"olean", "olean.server"}
			default:
				wantChanged = []string{"olean"}
			}
			for _, ext := range wantChanged {
				if beforeOutputs[ext].Digest == "" || afterOutputs[ext].Digest == "" || beforeOutputs[ext] == afterOutputs[ext] {
					t.Fatalf("rebuilt D did not replace its .%s: %v -> %v", ext, beforeOutputs, afterOutputs)
				}
			}
			for _, ext := range wantKept {
				if beforeOutputs[ext].Digest == "" || beforeOutputs[ext] != afterOutputs[ext] {
					t.Fatalf("rebuilt D changed its public .%s: %v -> %v", ext, beforeOutputs, afterOutputs)
				}
			}
			raceCalls := calls()[before:]
			if preparing {
				e := usagePortStem(first, "P.E")
				usageRequireEntry(t, c.cache, "P.E", e, digest.NewFromBlob(integrityRead(t, e+".olean")).Hash)
			}
			for _, target := range targets {
				usagePortCheckSharedInputRetries(t, capture, target, required[target], 1)
				call := nativeRouteAction(t, raceCalls, "src/"+strings.ReplaceAll(target, ".", "/")+".lean")
				for path, key := range required[target] {
					expected, err := digest.NewFromString(key)
					integrityOK(t, err)
					nativeRouteInput(t, c, call, strings.TrimPrefix(path, "w/"), expected)
				}
			}
			if refusal {
				nativeRouteExit(t, out, err, 1)
				failed := nativeRouteAction(t, raceCalls, "src/P/M.lean").reply.GetResult()
				if !strings.Contains(out, "P/M.lean") ||
					len(traffic.requests("P.M")) != 2 || failed.GetExitCode() == 0 {
					t.Fatalf("held build must fail M's proof against the captured dependency, not keep or retry it: %+v\n%s", rows, out)
				}
				for _, row := range rows {
					if row.Result == "kept" {
						t.Fatalf("a build refusing M unexpectedly kept a module: %+v", row)
					}
				}
				integrityAbsent(t, stem+".olean")
				usagePortNoRecords(t, stem)
				return
			}
			if err != nil {
				t.Fatalf("held recovery build failed: %v\n%s", err, out)
			}
			switch arm {
			case "unchanged-control", "unsafe-key":
				logOutcomeAssert(t, rows, "P.M", "executed", "")
				parts := usagePortRecords(t, stem)
				if arm == "unchanged-control" {
					usageRequireEntry(t, c.cache, "P.M", stem, digest.NewFromBlob(integrityRead(t, stem+".olean")).Hash)
				} else {
					for _, entry := range usageStoreEntries(t, c.cache)["P.M"] {
						if entry.Trace == digest.NewFromBlob(parts["qtrace"]).Hash {
							t.Fatalf("the raced compile acquired an entry: %+v", entry)
						}
					}
				}
			case "while-preparing-unused":
				row := usageRequireDecision(t, decisions, "P.M", "compile", "binding")
				if row.Provider != "D" {
					t.Fatalf("the shared contribution refusal named %q, want D: %+v", row.Provider, row)
				}
				logOutcomeAssert(t, rows, "P.M", "executed", "")
				usagePortTargets(t, raceCalls, "src/P/E.lean", "src/P/Slow.lean", "src/P/M.lean")
				if len(traffic.requests("P.M")) != 2 {
					t.Fatalf("want the seed and one race compile of M, got %d requests", len(traffic.requests("P.M")))
				}
				dStem := usagePortStem(dep, "D")
				contrib := digest.NewFromBlob(integrityRead(t, dStem+".qcontrib")).String()
				if contrib != afterOutputs["qcontrib"].Digest || contrib == beforeOutputs["qcontrib"].Digest {
					t.Fatalf("the race did not replace D's contribution on disk: %s", contrib)
				}
				m := nativeRouteAction(t, raceCalls, "src/P/M.lean")
				oldD, err := digest.NewFromString(beforeD)
				integrityOK(t, err)
				nativeRouteInput(t, c, m, "lib/shared/D.olean", oldD)
				wantQTrace := m.output(t, "lib/first/P/M.qtrace")
				if got := digest.NewFromBlob(integrityRead(t, stem+".qtrace")); got != wantQTrace {
					t.Fatalf("M's question trace did not come from the race compile: got %s, want %s", got, wantQTrace)
				}
				integrityEqual(t, stem+".olean", initialOlean)
			case "while-preparing-used":
				logOutcomeAssert(t, rows, "P.M", "executed", "")
				out, err := c.run(t, first, true, flags, "build", "+P.M")
				nativeRouteExit(t, out, err, 1)
				if !strings.Contains(out, "P/M.lean") || len(traffic.requests("P.M")) != 3 {
					t.Fatalf("next build did not refuse M's proof against the changed dependency:\n%s", out)
				}
			}
		})
	}
}

func TestServiceUsageKeepSurvivesVerifiedRetryAndUnverifiedWorker(t *testing.T) {
	for _, mode := range []string{"wait", "refused"} {
		t.Run(mode, func(t *testing.T) {
			c := startCachePolicyCase(t)
			root, logs := usagePortChain(t), t.TempDir()
			var armed atomic.Bool
			traffic := observeSession(c, func(req sessionRequest) (*repb.ExecuteResponse, error) {
				if !armed.Load() {
					return nil, nil
				}
				if mode == "refused" && req.target == sessionProbe {
					return &repb.ExecuteResponse{Result: &repb.ActionResult{}}, nil
				}
				if mode == "wait" && req.target == "P.B" {
					launches, err := sessionTargetLaunchCount(logs, req.target)
					if err != nil {
						return nil, err
					}
					if launches == 1 {
						return sessionReply(codes.Unavailable, "fixture worker temporarily unavailable"), nil
					}
				}
				return nil, nil
			})
			flags := []string{"LAKE_REMOTE_EXEC_SKIP_CACHE=1"}
			usagePortBuild(t, c, root, true, flags, "+P.C")
			stem := usagePortStem(root, "P.B")
			original := integrityRead(t, stem+".olean")
			var policy string
			var exit, retries int
			args := []string{"-v"}
			if mode == "wait" {
				nativeRouteWrite(t, filepath.Join(root, "P/A.lean"), "def a : Nat := 4\n", 0644)
				policy, exit, retries = "wait", 0, 1
				args = append(args, "+P.B")
			} else {
				nativeRouteWrite(t, filepath.Join(root, "P/A.lean"), usagePortA+usagePortUnused, 0644)
				usagePortBuild(t, c, root, true, flags, "+P.A")
				nativeRouteWrite(t, filepath.Join(root, "P/C.lean"), "import P.B\ndef c := b + 10\n", 0644)
				policy, exit, retries = "fail", 1, 0
				args = append(args, "+P.C")
			}
			beforeB, beforeC := len(traffic.requests("P.B")), len(traffic.requests("P.C"))
			armed.Store(true)
			log := filepath.Join(t.TempDir(), "lake.jsonl")
			decisions := filepath.Join(t.TempDir(), "decisions.jsonl")
			out, err := runSessionBuild(t, c, root, logs, policy, []string{"LAKE_USAGE_DECISIONS="+decisions,
				"LAKE_ARTIFACT_CACHE=1", "LAKE_RESTORE_ARTIFACTS=1", "LAKE_REMOTE_EXEC_LOG=" + log}, args...)
			requireSessionExit(t, out, err, exit, retries)
			rows := nativeRouteLog(t, log)
			b := traffic.requests("P.B")[beforeB:]
			if mode == "wait" {
				requireSessionLaunches(t, out, "P.B", 2)
				usagePortRows(t, rows, map[string]string{"P.A": "executed", "P.B": "executed"})
				usageRequireDecision(t, decisions, "P.B", "compile", "question")
				if len(b) < 2 || b[0].digest != b[len(b)-1].digest || b[0].probes >= b[len(b)-1].probes {
					t.Fatalf("retry did not send the same action after one cutoff decision and a new verification: %v\n%s", b, out)
				}
			} else {
				usageRequireKeptRow(t, rows, "P.B")
				usageRequireDecision(t, decisions, "P.B", "keep", "")
				integrityEqual(t, stem+".olean", original)
				r := logOutcomeAssert(t, rows, "P.C", "error", "toolchain-unverified")
				if r.ExitCode != nil || len(b) != 0 || len(traffic.requests("P.C")) != beforeC || !strings.Contains(out, "did not verify its toolchain") {
					t.Fatalf("unverified worker received a compile or masked the keep: %+v\n%s", rows, out)
				}
			}
		})
	}
}

func TestServiceUsageReplayWithoutPackDoesNotKeepStaleModule(t *testing.T) {
	c := startCachePolicyCase(t)
	calls := observeNativeRoute(c, nil)
	root := usagePortChain(t)
	flags := []string{"LAKE_ARTIFACT_CACHE=0", "LAKE_RESTORE_ARTIFACTS=0"}
	usagePortBuild(t, c, root, true, flags, "+P.B")
	original := usagePortTraceAt(t, root, "P.B")
	stem := usagePortStem(root, "P.B")
	entry := usageRequireEntry(t, c.cache, "P.B", stem, digest.NewFromBlob(integrityRead(t, stem+".olean")).Hash)
	path := filepath.Join(usageStore(c.cache), "cas", entry.Trace)
	integrityOK(t, os.Remove(path))
	integrityAbsent(t, path)
	before := len(calls())
	out, rows := usagePortBuild(t, c, root, true, flags, "+P.B")
	usagePortTargets(t, calls()[before:])
	usagePortRows(t, rows, map[string]string{"P.A": "local-cache", "P.B": "local-cache"})
	usagePortRowRecord(t, rows["P.B"], original.Remote)
	if !strings.Contains(out, "Replayed P.B") {
		t.Fatalf("unchanged output did not replay after its store blob was removed:\n%s", out)
	}
	nativeRouteWrite(t, filepath.Join(root, "P/A.lean"), usagePortA+usagePortUnused, 0644)
	before = len(calls())
	log := filepath.Join(t.TempDir(), "decisions.jsonl")
	_, rows = usagePortBuild(t, c, root, true, append(flags, "LAKE_USAGE_DECISIONS="+log), "+P.B")
	usageRequireDecision(t, log, "P.B", "compile", "store-unreadable")
	usagePortTargets(t, calls()[before:], "src/P/A.lean", "src/P/B.lean")
	usagePortRows(t, rows, map[string]string{"P.A": "executed", "P.B": "executed"})
	usageRequireEntry(t, c.cache, "P.B", stem, digest.NewFromBlob(integrityRead(t, stem+".olean")).Hash)
}

func TestServiceUsageOutputArrivalRetriesAndQuarantinesBadBytes(t *testing.T) {
	dir := t.TempDir()
	source, preload := filepath.Join(dir, "mutate.c"), filepath.Join(dir, "mutate.so")
	// The retry must encounter independently corrupted bytes too.
	fault := strings.Replace(integrityPreload, "static atomic_flag fired = ATOMIC_FLAG_INIT;", "static atomic_uint fired;", 1)
	fault = strings.Replace(fault, "if (atomic_flag_test_and_set(&fired)) return;", "if (atomic_fetch_add(&fired, 1) >= 2) return;", 1)
	integrityOK(t, os.WriteFile(source, []byte(fault), 0600))
	cc := exec.CommandContext(t.Context(), "cc", "-shared", "-fPIC", "-o", preload, source, "-ldl")
	if out, err := cc.CombinedOutput(); err != nil {
		t.Fatalf("compile arrival fault fixture: %v\n%s", err, out)
	}
	for _, tc := range []struct{ ext, writable, quarantine string }{
		{"olean", "0", "off"}, {"olean", "1", "directory"}, {"olean", "1", "blocked"}, {"qtrace", "0", "off"},
	} {
		t.Run(tc.ext+"/"+tc.quarantine, func(t *testing.T) {
			c := startCachePolicyCase(t)
			root, err := filepath.EvalSymlinks(usagePortChain(t))
			integrityOK(t, err)
			stem := usagePortStem(root, "P.B")
			scratch := t.TempDir()
			bad, fired := filepath.Join(scratch, "bad"), filepath.Join(scratch, "fired")
			const badBytes = "corrupted after valid download"
			nativeRouteWrite(t, bad, badBytes, 0644)
			quarantine := filepath.Join(c.cache, "quarantine")
			if tc.quarantine == "blocked" {
				integrityOK(t, os.MkdirAll(c.cache, 0755))
				nativeRouteWrite(t, quarantine, "not a directory", 0644)
			}
			log := filepath.Join(scratch, "lake.jsonl")
			out, err := runSessionBuild(t, c, root, t.TempDir(), "fail", []string{
				"LAKE_ARTIFACT_CACHE="+tc.writable,
				"LAKE_RESTORE_ARTIFACTS="+tc.writable, "LAKE_REMOTE_EXEC_LOG="+log,
				"LD_PRELOAD="+preload, "LAKE_TEST_MUTATE_FILE="+stem+"."+tc.ext, "LAKE_TEST_MUTATE_AT=materialize",
				"LAKE_TEST_MUTATE_HOW=write", "LAKE_TEST_MUTATE_FROM="+bad, "LAKE_TEST_MUTATE_LOG="+fired}, "+P.B")
			requireSessionExit(t, out, err, 1, 0)
			integrityEqual(t, fired, []byte("materialize"))
			rows := nativeRouteLog(t, log)
			logOutcomeAssert(t, rows, "P.A", "executed", "")
			r := logOutcomeAssert(t, rows, "P.B", "error", "materialize")
			if r.ExitCode == nil || *r.ExitCode != 0 || !strings.Contains(out, "P.B: integrity error") ||
				!strings.Contains(out, "they still differ after Lake fetched them again") {
				t.Fatalf("arrival and refetch corruption lost the successful compiler exit or integrity failure:\n%s", out)
			}
			integrityAbsent(t, stem+"."+tc.ext)
			integrityAbsent(t, stem+".trace")
			usageRequireNoEntry(t, c.cache, "P.A", "P.B")
			switch tc.quarantine {
			case "off":
				integrityAbsent(t, quarantine)
			case "directory":
				for _, suffix := range []string{".0", ".1"} {
					integrityEqual(t, filepath.Join(quarantine, "B.olean"+suffix), []byte(badBytes))
				}
				if entries, err := os.ReadDir(quarantine); err != nil || len(entries) != 2 {
					t.Fatalf("want exactly two quarantined versions, got %v (%v)", entries, err)
				}
			case "blocked":
				integrityEqual(t, quarantine, []byte("not a directory"))
				if !strings.Contains(out, "could not move it into quarantine") || !strings.Contains(out, "removed it, failing the job") {
					t.Fatalf("blocked quarantine did not remove the bad output and warn:\n%s", out)
				}
			}
			if tc.writable == "1" {
				mapping := filepath.Join(c.cache, "outputs", usagePortPackage, usagePortTraceAt(t, root, "P.A").DepHash+".json")
				if files := integrityFiles(t, filepath.Dir(mapping), ".json"); !slices.Equal(files, []string{mapping}) {
					t.Fatalf("rejected B output published a cache mapping: %v", files)
				}
			}
		})
	}
}
