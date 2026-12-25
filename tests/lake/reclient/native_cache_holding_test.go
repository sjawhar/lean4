package fixtureloopback

import (
	"encoding/json"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/bazelbuild/remote-apis-sdks/go/pkg/digest"
)

func nativeHoldingTree(t *testing.T) string {
	t.Helper()
	root := writeCacheTestTree(t, "neutral", map[string]string{
		"Leaf.lean":     "module\n@[expose] public def sample : Nat := 9385\n",
		"Importer.lean": "module\npublic import Leaf\npublic theorem result : sample = 9385 := rfl\n",
	})
	nativeRouteWrite(t, filepath.Join(root, "lakefile.toml"), `name = "neutral"
precompileModules = true
[[lean_lib]]
name = "Leaf"
[[lean_lib]]
name = "Importer"
`, 0644)
	return root
}

func nativeHoldingPrematureWrites(root string, outputs map[string]digest.Digest) []string {
	written := []string{}
	for path := range outputs {
		file := filepath.Join(root, ".lake/build", path)
		for _, expectedAbsent := range []string{file, file + ".hash"} {
			if _, err := os.Lstat(expectedAbsent); err == nil || !os.IsNotExist(err) {
				written = append(written, expectedAbsent)
			}
		}
	}
	return written
}

func TestCachedNativeOutputsStayOnServiceUntilRead(t *testing.T) {
	c := startCachePolicyCase(t)
	calls := observeNativeRoute(c, nil)
	build := func(root, lazy, log string, args ...string) string {
		t.Helper()
		env := append(slices.Clone(lazyCoreService), "LAKE_REMOTE_EXEC_LAZY="+lazy,
			"LAKE_REMOTE_EXEC_LOG="+log, "LAKE_REMOTE_EXEC_PATH="+os.Getenv("PATH"))
		out, err := c.run(t, root, true, env, args...)
		if err != nil {
			t.Fatalf("lake %v (lazy=%s): %v\n%s", args, lazy, err, out)
		}
		return out
	}
	build(nativeHoldingTree(t), "0", filepath.Join(t.TempDir(), "eager-seed.jsonl"), "build", "+Importer")
	seed := calls()
	outputs := map[string]digest.Digest{}
	var libName, libAction string
	for _, call := range seed {
		for _, file := range call.reply.GetResult().GetOutputFiles() {
			path := file.GetPath()
			switch {
			case strings.HasPrefix(path, "native/neutral/library/") && strings.HasSuffix(path, ".so"):
				if libName != "" {
					t.Fatalf("the seed built two different shared libraries: %s, %s", libName, path)
				}
				libName = filepath.Base(path)
				libAction = call.id.String()
				outputs["lib/"+libName] = digest.NewFromProtoUnvalidated(file.GetDigest())
			case strings.HasPrefix(path, "ir/neutral/Leaf.c.o."):
				outputs["ir/"+filepath.Base(path)] = digest.NewFromProtoUnvalidated(file.GetDigest())
			}
		}
	}
	if libName == "" || len(outputs) < 2 {
		t.Fatalf("the eager seed must produce a native object and a shared library: %v", outputs)
	}
	readCounts := map[string]int{}
	for path, d := range outputs {
		readCounts[path] = c.fake.CAS.BlobReads(d)
	}
	root := nativeHoldingTree(t)
	c.cache = filepath.Join(t.TempDir(), "lazy-cache")
	log := filepath.Join(t.TempDir(), "native.jsonl")
	build(root, "1", log, "build", "+Importer")
	rows := nativeRouteLog(t, log)
	var nativeHits int
	for target, row := range rows {
		if !strings.Contains(target, ":c.o") && !strings.HasSuffix(target, ":shared") {
			continue
		}
		nativeHits++
		if row.Result != "cached" {
			t.Fatalf("native action %s did not hit the service cache: %+v", target, row)
		}
	}
	if nativeHits != len(outputs) || c.compiles.Load() != 2 {
		t.Fatalf("the lazy arm did not take the intended warm-cache path: %d native hits, %d compiler executions", nativeHits, c.compiles.Load())
	}
	for _, call := range calls()[len(seed):] {
		argv := call.command.GetArguments()
		if !nativeRouteProbe(call.command) && (len(argv) < 4 || argv[1] != "--run" || argv[2] != "lakehash.lean") {
			t.Fatalf("the warm-cache build executed a non-hash build action: %v", argv)
		}
	}
	premature := nativeHoldingPrematureWrites(root, outputs)
	for path, d := range outputs {
		if c.fake.CAS.BlobReads(d) != readCounts[path] {
			premature = append(premature, "read:"+path)
		}
	}
	slices.Sort(premature)
	libPath := "lib/" + libName
	lib := filepath.Join(root, ".lake/build", libPath)
	readerLog := filepath.Join(t.TempDir(), "reader.jsonl")
	build(root, "1", readerLog, "build", "--no-build", "Leaf:shared")
	if row := nativeRouteLog(t, readerLog)["neutral/Leaf:shared"]; row.Result != "local-cache" ||
		row.Action == nil || *row.Action != libAction {
		t.Errorf("the native reader did not reuse the held library from %s: %+v", libAction, row)
	}
	if len(premature) == 0 && c.fake.CAS.BlobReads(outputs[libPath]) != readCounts[libPath]+1 {
		t.Errorf("the explicit native reader must fetch the held library exactly once")
	}
	if actual := digest.NewFromBlob(nativeRouteRead(t, lib)); actual != outputs[libPath] {
		t.Errorf("the explicit reader received %s, want %s", actual, outputs[libPath])
	}
	c.cache = filepath.Join(t.TempDir(), "eager-control-cache")
	eagerRoot := nativeHoldingTree(t)
	build(eagerRoot, "0", filepath.Join(t.TempDir(), "eager-control.jsonl"), "build", "+Importer")
	for path, d := range outputs {
		if actual := digest.NewFromBlob(nativeRouteRead(t, filepath.Join(eagerRoot, ".lake/build", path))); actual != d {
			t.Errorf("non-lazy build wrote %s as %s, want %s", path, actual, d)
		}
	}
	record, err := json.Marshal(struct {
		NativeCacheHits int      `json:"native_cache_hits"`
		Premature       []string `json:"premature_writes_or_fetches"`
		Library         string   `json:"library_digest"`
	}{nativeHits, premature, outputs[libPath].String()})
	integrityOK(t, err)
	t.Logf("NATIVE_CACHE_HOLDING %s", record)
	if len(premature) != 0 {
		t.Errorf("the cache-answered lazy build wrote or fetched native artifacts before a reader: %v", premature)
	}
}
