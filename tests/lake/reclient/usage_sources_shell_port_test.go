package fixtureloopback

import (
	"bytes"
	"encoding/json"
	"fmt"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/bazelbuild/remote-apis-sdks/go/pkg/digest"
	repb "github.com/bazelbuild/remote-apis/build/bazel/remote/execution/v2"
	"google.golang.org/grpc/codes"
)

func usageSourceBuild(t *testing.T, c *cachePolicyCase, root string, service bool, extra []string, targets ...string) string {
	t.Helper()
	flags := append([]string{"LAKE_REMOTE_EXEC_FALLBACK=fail", "LAKE_REMOTE_EXEC_SKIP_CACHE=1"}, extra...)
	out, err := c.run(t, root, service, flags, append([]string{"build", "-v"}, targets...)...)
	if err != nil {
		t.Fatalf("lake build %v: %v\n%s", targets, err, out)
	}
	return out
}

func usageSourceCalls(calls []nativeRouteCall) []nativeRouteCall {
	var out []nativeRouteCall
	for _, call := range calls {
		if args := call.command.GetArguments(); len(args) > 1 && args[1] == "tools/lean_messages.py" {
			out = append(out, call)
		}
	}
	return out
}

func usageSourceNode(t *testing.T, c *cachePolicyCase, call nativeRouteCall, rel string) *repb.FileNode {
	t.Helper()
	path := strings.Split(strings.TrimPrefix(call.command.GetWorkingDirectory()+"/"+rel, "./"), "/")
	key := call.action.GetInputRootDigest()
	for _, part := range path[:len(path)-1] {
		dir := new(repb.Directory)
		integrityOK(t, c.fake.object(key, dir))
		key = nil
		for _, node := range dir.GetDirectories() {
			if node.GetName() == part {
				key = node.GetDigest()
				break
			}
		}
		if key == nil {
			return nil
		}
	}
	dir := new(repb.Directory)
	integrityOK(t, c.fake.object(key, dir))
	for _, node := range dir.GetFiles() {
		if node.GetName() == path[len(path)-1] {
			return node
		}
	}
	return nil
}

func requireUsageSourceNode(t *testing.T, c *cachePolicyCase, call nativeRouteCall, rel, text string, executable bool) {
	t.Helper()
	node := usageSourceNode(t, c, call, rel)
	if node == nil || digest.NewFromProtoUnvalidated(node.GetDigest()) != digest.NewFromBlob([]byte(text)) || node.GetIsExecutable() != executable {
		t.Errorf("input %s: got %v, want bytes %q with executable=%t", rel, node, text, executable)
	}
}

func TestServiceStagesExplicitImportSourceAndSourceMode(t *testing.T) {
	c := startCachePolicyCase(t)
	calls := observeNativeRoute(c, nil)
	const a = "def a : Nat := 1\n"
	const reader = `import P.A
#eval show IO Unit from do
  unless (← IO.FS.readFile "P/A.lean") == "def a : Nat := 1\n" do
    throw (IO.userError "unexpected imported source")
  IO.println "read declared import source"
def b := a + 1
`
	var actions []digest.Digest
	for i, executable := range []bool{false, true, true} {
		root := writeCacheTestTree(t, "usagesources", map[string]string{"P/A.lean": a, "Reader.lean": reader})
		nativeRouteWrite(t, filepath.Join(root, "lakefile.toml"), `name = "usagesources"
[[input_file]]
name = "sourceA"
path = "P/A.lean"
[[lean_lib]]
name = "P"
[[lean_lib]]
name = "Reader"
needs = ["sourceA"]
`, 0644)
		if executable {
			integrityOK(t, os.Chmod(filepath.Join(root, "Reader.lean"), 0755))
		}
		start := len(calls())
		cache := t.TempDir()
		out := usageSourceBuild(t, c, root, true, []string{"LAKE_CACHE_DIR=" + cache}, "+Reader")
		if !strings.Contains(out, "read declared import source") {
			t.Fatalf("worker did not read the typed source input:\n%s", out)
		}
		got := usageSourceCalls(calls()[start:])
		if len(got) != 2 {
			t.Fatalf("want producer and reader compiles, got %d", len(got))
		}
		producer := nativeRouteAction(t, got, "src/P/A.lean")
		consumer := nativeRouteAction(t, got, "src/Reader.lean")
		requireUsageSourceNode(t, c, producer, "src/P/A.lean", a, false)
		requireUsageSourceNode(t, c, consumer, "src/Reader.lean", reader, executable)
		requireUsageSourceNode(t, c, consumer, "P/A.lean", a, false)
		// The declared need P/A.lean is below Reader's srcDir ("."), so it is also staged at src/P/A.lean, where a
		// module that finds it from its own file name looks.
		requireUsageSourceNode(t, c, consumer, "src/P/A.lean", a, false)
		if strings.Contains(consumer.command.String(), root) {
			t.Fatal("declaring an import source leaked checkout-specific paths")
		}
		nativeRouteInput(t, c, consumer, "lib/usagesources/P/A.olean", producer.output(t, "lib/usagesources/P/A.olean"))
		stem := filepath.Join(root, ".lake/build/lib/lean/Reader")
		usagePortReadCheck(t, stem, true)
		key := consumer.output(t, "reads.json")
		raw, ok := c.fake.CAS.Get(key)
		if !ok || digest.NewFromBlob(raw) != key {
			t.Fatalf("service did not supply the compiler read record %s", key)
		}
		var record struct{ Reads [][]string }
		integrityOK(t, json.Unmarshal(raw, &record))
		if !slices.ContainsFunc(record.Reads, func(read []string) bool {
			return len(read) > 0 && strings.HasSuffix(read[0], "/P/A.lean")
		}) {
			t.Fatalf("compiler did not record its read of the staged source: %s", raw)
		}
		usageRequireEntry(t, cache, "Reader", stem, consumer.output(t, "lib/usagesources/Reader.olean").Hash)
		actions = append(actions, consumer.id)
		if i == 2 && actions[1] != actions[2] {
			t.Errorf("equivalent executable sources in two checkouts got different actions: %v", actions)
		}
	}
	if actions[0] == actions[1] {
		t.Error("changing the source executable bit did not change the action")
	}
}

func TestServiceInvalidSourceEncodingIsNeverSubmitted(t *testing.T) {
	c := startCachePolicyCase(t)
	calls := observeNativeRoute(c, nil)
	root := writeCacheTestTree(t, "badencoding", map[string]string{
		"P/A.lean": "def a : Nat := 1\n", "P/B.lean": "import P.A\ndef b := a\n-- \xff\n",
	})
	usageSourceBuild(t, c, root, true, nil, "+P.A")
	if got := usageSourceCalls(calls()); len(got) != 1 || !moduleAction(got[0].command.GetArguments(), "src/P/A.lean") {
		t.Fatal("valid source control did not reach the remote compiler")
	}
	before := len(calls())
	out, err := c.run(t, root, true, []string{"LAKE_REMOTE_EXEC_FALLBACK=fail"}, "build", "+P.B")
	nativeRouteExit(t, out, err, 1)
	if !strings.Contains(out, "containing non UTF-8 data") || !strings.Contains(out, "build failed") {
		t.Fatalf("invalid UTF-8 did not produce the source diagnostic:\n%s", out)
	}
	if got := usageSourceCalls(calls()[before:]); len(got) != 0 {
		t.Fatalf("invalid source reached Execute: %v", got)
	}
	for _, ext := range []string{"olean", "trace", "qtrace", "qcontrib", "qtimes", "reads.json"} {
		integrityAbsent(t, archivePromotionOutput(root, "B", ext))
	}
	usageRequireNoEntry(t, c.cache, "P.A", "P.B")
}

func TestServiceSourceRaceDoesNotPublishUsageKey(t *testing.T) {
	for _, arm := range []string{"after-snapshot", "before-snapshot", "cutoff-off"} {
		t.Run(arm, func(t *testing.T) {
			c := startCachePolicyCase(t)
			const a = "def a : Nat := 1\n"
			const b = "import P.A\ndef b := a + 1\n#eval IO.println \"original source marker\"\n"
			const replacement = "import P.A\ndef b := a + 2\n#eval IO.println \"replacement source marker\"\n"
			files := map[string]string{"P/A.lean": a, "P/B.lean": b}
			root := writeCacheTestTree(t, "usagesourcerace", files)
			path := filepath.Join(root, "P/B.lean")
			mtime := time.Unix(946684800, 0)
			integrityOK(t, os.Chtimes(path, mtime, mtime))
			before, err := os.Stat(path)
			integrityOK(t, err)
			rewrite := func(text string) error {
				if err := os.WriteFile(path, []byte(text), 0644); err != nil {
					return err
				}
				return os.Chtimes(path, mtime, mtime)
			}
			armed, restored := new(atomic.Bool), new(atomic.Bool)
			armed.Store(true)
			worker := c.fake.handler
			c.fake.handler = func(req *repb.ExecuteRequest) (*repb.ExecuteResponse, error) {
				action, cmd := new(repb.Action), new(repb.Command)
				if err := c.fake.object(req.GetActionDigest(), action); err != nil {
					return nil, err
				}
				if err := c.fake.object(action.GetCommandDigest(), cmd); err != nil {
					return nil, err
				}
				if arm == "before-snapshot" && armed.Load() && moduleAction(cmd.GetArguments(), "src/P/A.lean") {
					if err := rewrite(replacement); err != nil {
						return nil, err
					}
				}
				if !moduleAction(cmd.GetArguments(), "src/P/B.lean") || !armed.CompareAndSwap(true, false) {
					return worker(req)
				}
				if arm != "before-snapshot" {
					if err := rewrite(replacement); err != nil {
						return nil, err
					}
				}
				result, runErr := worker(req)
				if err := rewrite(b); err != nil {
					return nil, err
				}
				restored.Store(true)
				return result, runErr
			}
			calls := observeNativeRoute(c, nil)
			if arm == "cutoff-off" {
				usageSetControl(t, c.cache, false, 1)
			}
			decisions := filepath.Join(t.TempDir(), "decisions.jsonl")
			out := usageSourceBuild(t, c, root, true, []string{"LAKE_USAGE_DECISIONS=" + decisions}, "+P.B")
			wantText, marker := b, "original source marker"
			if arm == "before-snapshot" {
				wantText, marker = replacement, "replacement source marker"
			}
			if !restored.Load() || !strings.Contains(out, marker) {
				t.Fatalf("did not exercise the expected source snapshot:\n%s", out)
			}
			integrityEqual(t, path, []byte(b))
			after, err := os.Stat(path)
			integrityOK(t, err)
			if !os.SameFile(before, after) || !before.ModTime().Equal(after.ModTime()) {
				t.Fatal("the source was not restored to the same inode and mtime")
			}
			call := nativeRouteAction(t, usageSourceCalls(calls()), "src/P/B.lean")
			requireUsageSourceNode(t, c, call, "src/P/B.lean", wantText, false)
			stem := filepath.Join(root, ".lake/build/lib/lean/P/B")
			usagePortReadCheck(t, stem, false)
			usageRequireNoEntry(t, c.cache, "P.A", "P.B")
			if arm == "cutoff-off" {
				usageRequireDecision(t, decisions, "P.B", "compile", "cutoff-disabled")
				reference := writeCacheTestTree(t, "usagesourcerace", files)
				localCache := t.TempDir()
				usageSetControl(t, localCache, false, 1)
				usageSourceBuild(t, c, reference, false, []string{"LAKE_CACHE_DIR=" + localCache}, "+P.B")
				for _, rel := range []string{"lib/lean/P/A.olean", "lib/lean/P/A.ilean", "ir/P/A.c",
					"lib/lean/P/B.olean", "lib/lean/P/B.ilean", "ir/P/B.c"} {
					integrityEqual(t, filepath.Join(root, ".lake/build", rel), integrityRead(t, filepath.Join(reference, ".lake/build", rel)))
				}
				return
			}
			if arm == "before-snapshot" {
				integrityAbsent(t, stem+".trace")
				a := readUsageSourceTrace(t, filepath.Join(root, ".lake/build/lib/lean/P/A"))
				mappings := snapshotFiles(t, filepath.Join(c.cache, "outputs"))
				wantMapping := filepath.Join(c.cache, "outputs", "usagesourcerace", a.DepHash+".json")
				if _, ok := mappings[wantMapping]; !ok || len(mappings) != 1 {
					t.Errorf("expected only the unchanged producer's mapping %s, got %v", wantMapping, mappings)
				}
			}
			files["P/A.lean"] += "def unused : Nat := 0\n"
			nativeRouteWrite(t, filepath.Join(root, "P/A.lean"), files["P/A.lean"], 0644)
			start := len(calls())
			usageSourceBuild(t, c, root, true, nil, "+P.B")
			got := usageSourceCalls(calls()[start:])
			if len(got) != 2 {
				t.Fatalf("unused dependency edit must rebuild both modules after the race, got %d", len(got))
			}
			nativeRouteAction(t, got, "src/P/B.lean")
			reference := writeCacheTestTree(t, "usagesourcerace", files)
			usageSourceBuild(t, c, reference, false, []string{"LAKE_CACHE_DIR=" + t.TempDir()}, "+P.B")
			integrityEqual(t, stem+".olean", integrityRead(t, archivePromotionOutput(reference, "B", "olean")))
		})
	}
}

func TestServiceInvalidCapturedSourceRetriesWithoutUsagePublication(t *testing.T) {
	c := startCachePolicyCase(t)
	var refused atomic.Bool
	calls := observeNativeRoute(c, func(cmd *repb.Command) *repb.ExecuteResponse {
		if moduleAction(cmd.GetArguments(), "src/P/B.lean") && refused.CompareAndSwap(false, true) {
			return sessionReply(codes.InvalidArgument, "fixture refused the first source request")
		}
		return nil
	})
	root := writeCacheTestTree(t, "usagesourceretry", map[string]string{
		"P/A.lean": "def a : Nat := 1\n", "P/B.lean": "import P.A\ndef b := a\n",
	})
	export := filepath.Join(t.TempDir(), "outputs.jsonl")
	out := usageSourceBuild(t, c, root, true, nil, "+P.B", "-o", export)
	got := usageSourceCalls(calls())
	if len(got) != 3 || !moduleAction(got[0].command.GetArguments(), "src/P/A.lean") ||
		!moduleAction(got[1].command.GetArguments(), "src/P/B.lean") || got[1].id != got[2].id ||
		got[1].reply.GetStatus().GetCode() != int32(codes.InvalidArgument) {
		t.Fatalf("want one producer and one retry of the refused action, got %v\n%s", got, out)
	}
	got[2].output(t, "lib/usagesourceretry/P/B.olean")
	stem := filepath.Join(root, ".lake/build/lib/lean/P/B")
	integrityAbsent(t, stem+".trace")
	usagePortReadCheck(t, stem, false)
	usageRequireNoEntry(t, c.cache, "P.A", "P.B")
	if data, err := os.ReadFile(export); !os.IsNotExist(err) {
		integrityOK(t, err)
		// Exports carry input hashes, not module names.
		var trace struct{ DepHash string }
		integrityOK(t, json.Unmarshal(integrityRead(t, archivePromotionOutput(root, "A", "trace")), &trace))
		rows := bytes.Split(bytes.TrimSpace(data), []byte("\n"))
		for _, row := range rows[1:] {
			var mapping []string
			integrityOK(t, json.Unmarshal(row, &mapping))
			if len(mapping) != 2 || mapping[0] != trace.DepHash || filepath.Ext(mapping[1]) != ".ltar" {
				t.Fatalf("the untraced retry was exported: %s", data)
			}
		}
		if len(rows) > 2 {
			t.Fatalf("duplicate producer exports: %s", data)
		}
	}
	nativeRouteWrite(t, filepath.Join(root, "P/A.lean"), "def a : Nat := 1\ndef unused := 0\n", 0644)
	start := len(calls())
	usageSourceBuild(t, c, root, true, nil, "+P.B")
	if rebuilt := usageSourceCalls(calls()[start:]); len(rebuilt) != 2 {
		t.Fatalf("unused edit after the retry must rebuild both modules, got %d", len(rebuilt))
	}
}

type usageSourceTrace struct {
	DepHash, LocalHash string
	Outputs            map[string]json.RawMessage
	Remote             nativeMigrationRecord
}

func readUsageSourceTrace(t *testing.T, stem string) usageSourceTrace {
	t.Helper()
	var trace usageSourceTrace
	integrityOK(t, json.Unmarshal(integrityRead(t, stem+".trace"), &trace))
	if trace.DepHash == "" || trace.LocalHash == "" {
		t.Fatalf("missing cutoff trace hashes for %s: %+v", stem, trace)
	}
	return trace
}

func requireUsageSourceAction(t *testing.T, c *cachePolicyCase, call nativeRouteCall, pkg, module, source string, trace usageSourceTrace) {
	t.Helper()
	lib := "lib/" + pkg + "/" + module
	ir := "ir/" + pkg + "/" + module
	command := call.command
	args, outputs := command.GetArguments(), command.GetOutputPaths()
	for _, ext := range []string{"qtrace", "qcontrib", "qtimes"} {
		path := lib + "." + ext
		if !slices.Contains(args, "--"+ext+"="+path) || !slices.Contains(outputs, path) {
			t.Errorf("%s did not declare its %s output: %v", module, ext, command)
		}
	}
	at := slices.Index(args, "--qtimes="+lib+".qtimes")
	if !slices.Contains(args, "-c") || slices.Contains(outputs, lib+".olean.private") ||
		at < 0 || at+1 >= len(args) || !strings.HasPrefix(args[at+1], "--qtrace-identity=") ||
		len(strings.TrimPrefix(args[at+1], "--qtrace-identity=")) != 64 {
		t.Errorf("%s is not an ordinary Lean action with an identified question trace: %v", module, command)
	}
	requireUsageSourceNode(t, c, call, "src/"+module+".lean", source, false)
	result := call.reply.GetResult()
	if call.reply.GetStatus().GetCode() != 0 || result == nil || result.GetExitCode() != 0 || trace.Remote.Action != call.id.String() {
		t.Fatalf("%s trace/action mismatch: trace=%+v response=%v", module, trace, call.reply)
	}
	seen := 0
	for _, file := range result.GetOutputFiles() {
		path := file.GetPath()
		if !slices.Contains(outputs, path) {
			t.Errorf("%s returned an undeclared output %s", module, path)
		}
		ext := strings.TrimPrefix(strings.TrimPrefix(path, lib+"."), ir+".")
		switch {
		case path == "reads.json":
			ext = "reads"
		case ext == "messages" || ext == "digests.json":
			continue
		}
		seen++
		if record := trace.Remote.Outputs[ext]; record.Digest != digest.NewFromProtoUnvalidated(file.GetDigest()).String() ||
			record.Executable != file.GetIsExecutable() {
			t.Errorf("%s trace does not describe the worker's %s", module, path)
		}
	}
	if seen != len(trace.Remote.Outputs) {
		t.Errorf("%s trace describes %d outputs, worker returned %d retained outputs", module, len(trace.Remote.Outputs), seen)
	}
}

func requireUsageSourceCache(t *testing.T, cache, pkg, mod, stem string, trace usageSourceTrace, indexed bool) {
	t.Helper()
	type entry struct {
		Data   map[string]json.RawMessage
		Remote nativeMigrationRecord
	}
	file := filepath.Join(cache, "outputs", pkg, trace.DepHash+".json")
	mapping := usagePortRead[entry](t, file)
	if mapping.Remote.Action != trace.Remote.Action || !maps.Equal(mapping.Remote.Outputs, trace.Remote.Outputs) {
		t.Errorf("%s does not describe the trace's service record", file)
	}
	for ext, key := range map[string]string{"qcontrib": "qc", "reads.json": "rd"} {
		var artifact string
		integrityOK(t, json.Unmarshal(mapping.Data[key], &artifact))
		if filepath.Base(artifact) != artifact || !strings.HasSuffix(artifact, "."+ext) {
			t.Fatalf("%s has an invalid %s cache artifact: %q", stem, ext, artifact)
		}
		integrityEqual(t, stem+"."+ext, integrityRead(t, filepath.Join(cache, "artifacts", artifact)))
	}
	var contribSHA string
	integrityOK(t, json.Unmarshal(mapping.Data["qcs"], &contribSHA))
	if contribSHA != digest.NewFromBlob(integrityRead(t, stem+".qcontrib")).Hash {
		t.Errorf("%s mapping does not bind the contribution bytes", stem)
	}
	delete(mapping.Data, "l")
	want := maps.Clone(trace.Outputs)
	delete(want, "l")
	if !maps.EqualFunc(mapping.Data, want, func(a, b json.RawMessage) bool { return bytes.Equal(a, b) }) {
		t.Errorf("%s cache descriptors differ from the saved trace", file)
	}
	if indexed {
		usageRequireEntry(t, cache, mod, stem, digest.NewFromBlob(integrityRead(t, stem+".olean")).Hash)
	}
}

func TestServicePrecompiledModuleRebuildsAfterUnusedEdit(t *testing.T) {
	c := startCachePolicyCase(t)
	calls := observeNativeRoute(c, nil)
	const pkg = "usageprecompiled"
	tree := func() string {
		root := writeCacheTestTree(t, pkg, map[string]string{
			"U.lean":        "def u : Nat := 1\n",
			"P.lean":        "import U\ndef p : Nat := u + 1\n",
			"Importer.lean": "import P\ndef b : Nat := p + u\n",
		})
		syslib := filepath.Join(filepath.Dir(filepath.Dir(c.lean)), "lib")
		nativeRouteWrite(t, filepath.Join(root, "lakefile.toml"), fmt.Sprintf(`name = %q
[[lean_lib]]
name = "P"
precompileModules = true
weakLinkArgs = ["-L", %q]
[[lean_lib]]
name = "U"
weakLinkArgs = ["-L", %q]
[[lean_lib]]
name = "Importer"
`, pkg, syslib, syslib), 0644)
		return root
	}
	root, local := tree(), tree()
	cc := newNativeRouteCC(t, true)
	// Keep the selected toolchain's linker on PATH when cc processes Lake's linker flags.
	nativeRouteWrite(t, cc.path, "#!/bin/sh\nexec env -i PATH=\"$PATH\" /usr/bin/cc \"$@\"\n", 0755)
	remoteLog := filepath.Join(t.TempDir(), "cold.jsonl")
	localCache := t.TempDir()
	flags := []string{"LAKE_REMOTE_EXEC_SKIP_CACHE=1"}
	out := nativeRouteOK(t, c, root, cc, true, append(slices.Clone(flags), "LAKE_REMOTE_EXEC_LOG="+remoteLog), "build", "+Importer")
	if !strings.Contains(out, "0 cached (0 from manifest), 3 executed, 0 local; other actions: 0 cached, 4 executed, 0 local") {
		t.Fatalf("wrong cold compile and native action counts:\n%s", out)
	}
	rows := nativeRouteLog(t, remoteLog)
	actions := calls()
	nativeOutputs := []nativeRouteOutput{
		{"U:c.o.export", "ir/U.c.o.export", "ir/" + pkg + "/U.c.o.export"},
		{"P:c.o.export", "ir/P.c.o.export", "ir/" + pkg + "/P.c.o.export"},
		{pkg + "/U:shared", "lib/lib" + pkg + "_U.so", "native/" + pkg + "/library/lib" + pkg + "_U.so"},
		{pkg + "/P:shared", "lib/lib" + pkg + "_P.so", "native/" + pkg + "/library/lib" + pkg + "_P.so"},
	}
	nativeRouteNativeResults(t, root, actions, rows, nativeOutputs)
	before := c.fake.executeCount.Load()
	nativeRouteOK(t, c, local, cc, false, append(slices.Clone(flags), "LAKE_CACHE_DIR="+localCache), "build", "+Importer")
	if before != c.fake.executeCount.Load() {
		t.Fatal("ordinary precompiled build contacted the service")
	}
	for _, mod := range []string{"U", "P", "Importer"} {
		serviceStem := filepath.Join(root, ".lake/build/lib/lean", mod)
		localStem := filepath.Join(local, ".lake/build/lib/lean", mod)
		serviceTrace, localTrace := readUsageSourceTrace(t, serviceStem), readUsageSourceTrace(t, localStem)
		serviceParts, localParts := usagePortRecords(t, serviceStem), usagePortRecords(t, localStem)
		usagePortReadCheck(t, serviceStem, true)
		usagePortReadCheck(t, localStem, true)
		call := nativeRouteAction(t, actions, "src/"+mod+".lean")
		requireUsageSourceAction(t, c, call, pkg, mod, string(integrityRead(t, filepath.Join(root, mod+".lean"))), serviceTrace)
		for _, ext := range []string{"qtrace", "qcontrib", "qtimes"} {
			if digest.NewFromBlob(serviceParts[ext]).String() != serviceTrace.Remote.Outputs[ext].Digest {
				t.Errorf("%s local record %s does not match the service output", mod, ext)
			}
		}
		if rows[mod].Result != "executed" || serviceTrace.Remote.Action != call.id.String() || localTrace.Remote.Action != "" {
			t.Errorf("unexpected %s service or ordinary provenance", mod)
		}
		for _, ext := range []string{"qtrace", "qcontrib"} {
			if !bytes.Equal(serviceParts[ext], localParts[ext]) {
				t.Errorf("%s %s differs between service and ordinary compilation", mod, ext)
			}
		}
		integrityEqual(t, serviceStem+".olean", integrityRead(t, localStem+".olean"))
		requireUsageSourceCache(t, c.cache, pkg, mod, serviceStem, serviceTrace, mod != "P")
		requireUsageSourceCache(t, localCache, pkg, mod, localStem, localTrace, mod != "P")
	}
	for _, edit := range []struct {
		body string
		want []string
	}{
		{"def u : Nat := 2\n", []string{"U", "P", "Importer"}},
		{"def u : Nat := 2\ndef unused : Nat := 0\n", []string{"U", "P"}},
	} {
		start := len(calls())
		nativeRouteWrite(t, filepath.Join(root, "U.lean"), edit.body, 0644)
		log := filepath.Join(t.TempDir(), "decisions.jsonl")
		nativeRouteOK(t, c, root, cc, true, append(slices.Clone(flags), "LAKE_USAGE_DECISIONS="+log), "build", "+Importer")
		usageRequireDecision(t, log, "P", "compile", "ineligible")
		got := usageSourceCalls(calls()[start:])
		if len(got) != len(edit.want) {
			t.Fatalf("got %d module executes, want %v", len(got), edit.want)
		}
		for _, mod := range edit.want {
			nativeRouteAction(t, got, "src/"+mod+".lean")
		}
	}
}

func TestServiceCutoffRetracesPromotedUsageKeys(t *testing.T) {
	c := startCachePolicyCase(t)
	calls := observeNativeRoute(c, nil)
	files := map[string]string{
		"P/A.lean": `import Lean
elab "seedValue" : term => do
  let enabled := (← Lean.getOptions).getBool (Lean.Name.mkStr (Lean.Name.mkSimple "pp") "universes")
  return Lean.mkNatLit (if enabled then 1 else 2)
def a : Nat := seedValue
`,
		"P/I.lean": "import P.A\nelab \"reduceA\" : term => do\n  let value ← Lean.Meta.whnf (Lean.mkConst ``a)\n  return value\ndef i : Nat := reduceA\n",
		"P/M.lean": "import P.I\nexample : i = 2 := rfl\ndef m := i\n",
	}
	root := writeCacheTestTree(t, "usagesourceretrace", files)
	stem := func(tree, mod string) string { return filepath.Join(tree, ".lake/build/lib/lean/P", mod) }
	withR25PromotionSeedOption(t, root, func() {
		usageSourceBuild(t, c, root, false, nil, "+P.I")
	})
	oldTrace := readUsageSourceTrace(t, stem(root, "I"))
	usagePortRecords(t, stem(root, "I"))
	usageRequireEntry(t, c.cache, "P.I", stem(root, "I"), digest.NewFromBlob(integrityRead(t, stem(root, "I")+".olean")).Hash)
	oldA, oldI := integrityRead(t, stem(root, "A")+".olean"), integrityRead(t, stem(root, "I")+".olean")
	if len(calls()) != 0 || oldTrace.Remote.Action != "" {
		t.Fatal("ordinary seed did not precede the service build")
	}
	usageSourceBuild(t, c, root, true, nil, "+P.M")
	got := usageSourceCalls(calls())
	if len(got) != 3 {
		t.Fatalf("want three service compiles after the ordinary seed, got %d", len(got))
	}
	const prefix = "lib/usagesourceretrace/P/"
	a := nativeRouteAction(t, got, "src/P/A.lean")
	i := nativeRouteAction(t, got, "src/P/I.lean")
	m := nativeRouteAction(t, got, "src/P/M.lean")
	nativeRouteInput(t, c, i, prefix+"A.olean", a.output(t, prefix+"A.olean"))
	nativeRouteInput(t, c, m, prefix+"I.olean", i.output(t, prefix+"I.olean"))
	if bytes.Equal(oldA, integrityRead(t, stem(root, "A")+".olean")) || bytes.Equal(oldI, integrityRead(t, stem(root, "I")+".olean")) {
		t.Fatal("the service build did not replace the deliberately different ordinary artifacts")
	}
	finalTrace := readUsageSourceTrace(t, stem(root, "I"))
	if finalTrace.DepHash == oldTrace.DepHash || finalTrace.Remote.Action != i.id.String() {
		t.Fatalf("I's trace did not bind the new action and its new inputs: old=%+v new=%+v", oldTrace, finalTrace)
	}
	reference := writeCacheTestTree(t, "usagesourceretrace", files)
	usageSourceBuild(t, c, reference, false, []string{"LAKE_CACHE_DIR=" + t.TempDir()}, "+P.M")
	for _, mod := range []string{"A", "I", "M"} {
		wire := nativeRouteAction(t, got, "src/P/"+mod+".lean")
		file := stem(root, mod)
		trace := readUsageSourceTrace(t, file)
		requireUsageSourceAction(t, c, wire, "usagesourceretrace", "P/"+mod, files["P/"+mod+".lean"], trace)
		requireUsageSourceCache(t, c.cache, "usagesourceretrace", "P."+mod, file, trace, true)
		current := usagePortRecords(t, file)
		for _, ext := range []string{"qtrace", "qcontrib", "qtimes"} {
			if digest.NewFromBlob(current[ext]).String() != trace.Remote.Outputs[ext].Digest {
				t.Errorf("%s %s does not match its service output", mod, ext)
			}
		}
		ref := stem(reference, mod)
		expected := usagePortRecords(t, ref)
		for _, ext := range []string{"qtrace", "qcontrib"} {
			if !bytes.Equal(current[ext], expected[ext]) {
				t.Errorf("%s %s differs from a clean ordinary build", mod, ext)
			}
		}
		integrityEqual(t, file+".olean", integrityRead(t, ref+".olean"))
	}
}

func TestServiceImporterUsesOnlyAStillValidProof(t *testing.T) {
	for _, tc := range []struct {
		name, edit, expect string
		fail               bool
	}{
		{"unused-edit", "def a : Nat := 1\ndef unused : Nat := 0\n", "1", false},
		{"used-edit", "def a : Nat := 2\ndef unused : Nat := 0\n", "2", true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			c := startCachePolicyCase(t)
			calls := observeNativeRoute(c, nil)
			root := writeCacheTestTree(t, "usagesourcekeep", map[string]string{
				"P/A.lean": "def a : Nat := 1\n",
				"P/B.lean": "import P.A\ntheorem b : a = 1 := rfl\n",
				"P/M.lean": fmt.Sprintf("import P.B\nexample : a = %s := rfl\nexample : a = 1 := b\n", tc.expect),
			})
			flags := []string{"LAKE_REMOTE_EXEC_SKIP_CACHE=1", "LAKE_REMOTE_EXEC_FALLBACK=fail", "LAKE_REMOTE_EXEC_LAZY=1",
				"LAKE_ARTIFACT_CACHE=0", "LAKE_RESTORE_ARTIFACTS=0"}
			usageSourceBuild(t, c, root, true, flags, "+P.A:olean")
			usageSourceBuild(t, c, root, true, flags, "+P.B")
			initial := usageSourceCalls(calls())
			original := nativeRouteAction(t, initial, "src/P/B.lean")
			const bPath = "lib/usagesourcekeep/P/B.olean"
			key := original.output(t, bPath)
			bStem := usagePortStem(root, "P.B")
			entry := usageRequireEntry(t, c.cache, "P.B", bStem, key.Hash)
			integrityAbsent(t, bStem+".olean")
			integrityAbsent(t, filepath.Join(usageStore(c.cache), "cas", key.Hash))
			reads := c.fake.CAS.BlobReads(key)
			start := len(calls())
			nativeRouteWrite(t, filepath.Join(root, "P/A.lean"), tc.edit, 0644)
			usageSourceBuild(t, c, root, true, flags, "+P.A:olean")
			log := filepath.Join(t.TempDir(), "decisions.jsonl")
			out, err := c.run(t, root, true, append(slices.Clone(flags), "LAKE_USAGE_DECISIONS="+log), "build", "+P.M")
			got := usageSourceCalls(calls()[start:])
			const aPath = "lib/usagesourcekeep/P/A.olean"
			afterA := nativeRouteAction(t, got, "src/P/A.lean").output(t, aPath)
			if got := digest.NewFromBlob(integrityRead(t, usagePortStem(root, "P.A")+".olean")); got != afterA {
				t.Fatalf("explicit reader installed A.olean %s, want %s", got, afterA)
			}
			if afterA == nativeRouteAction(t, initial, "src/P/A.lean").output(t, aPath) {
				t.Fatal("mutation did not change A's compiled bytes")
			}
			if tc.fail {
				usagePortTargets(t, got, "src/P/A.lean", "src/P/B.lean")
				usageRequireDecision(t, log, "P.B", "compile", "question")
				nativeRouteExit(t, out, err, 1)
				b := nativeRouteAction(t, got, "src/P/B.lean")
				nativeRouteInput(t, c, b, aPath, afterA)
				if b.reply.GetResult().GetExitCode() != 1 || !strings.Contains(out, "rfl") {
					t.Fatalf("B did not fail to prove the original equality against the new A:\n%s", out)
				}
				integrityAbsent(t, archivePromotionOutput(root, "M", "olean"))
				return
			}
			if err != nil {
				t.Fatalf("the still-valid proof should build M: %v\n%s", err, out)
			}
			if decision := usageRequireDecision(t, log, "P.B", "keep", ""); decision.Entry != entry.Name {
				t.Fatalf("the importer kept a different proof entry: %+v", decision)
			}
			usagePortTargets(t, got, "src/P/A.lean", "src/P/M.lean")
			m := nativeRouteAction(t, got, "src/P/M.lean")
			integrityAbsent(t, bStem+".olean")
			if c.fake.CAS.BlobReads(key) != reads {
				t.Fatalf("the importer downloaded B's held proof %s", key)
			}
			nativeRouteInput(t, c, m, bPath, key)
			nativeRouteInput(t, c, m, aPath, afterA)
		})
	}
}
