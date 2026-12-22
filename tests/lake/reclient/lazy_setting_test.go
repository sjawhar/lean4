package fixtureloopback

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/bazelbuild/remote-apis-sdks/go/pkg/digest"
)

func TestLazyServiceSettingAndEagerReplay(t *testing.T) {
	c := startCachePolicyCase(t)
	sources := map[string]string{
		"P/A.lean": "def a : Nat := 7\n",
		"P/B.lean": "import P.A\ndef b : Nat := a + 1\n",
		"P/C.lean": "import P.B\nexample : b = 8 := rfl\n",
	}
	path := func(root, module string) string {
		return filepath.Join(root, integrityBuildDir, "lib/lean/P", module+".olean")
	}
	invalid := writeCacheTestTree(t, "lazysetting", sources)
	out, err := c.run(t, invalid, true, []string{"LAKE_REMOTE_EXEC_LAZY=nope"}, "build", "+P.C")
	if err == nil || !strings.Contains(out, "LAKE_REMOTE_EXEC_LAZY") || c.fake.executeCount.Load() != 0 {
		t.Fatalf("the invalid service setting was not refused before worker verification: %v\n%s", err, out)
	}
	var local [3][]byte
	for _, mode := range []string{"0", "1", "nope"} {
		tree := writeCacheTestTree(t, "lazysetting", sources)
		out, err := c.run(t, tree, false, []string{"LAKE_REMOTE_EXEC_LAZY=" + mode}, "build", "+P.C")
		if err != nil {
			t.Fatalf("local build with lazy=%s: %v\n%s", mode, err, out)
		}
		for i, mod := range []string{"A", "B", "C"} {
			if mode == "0" {
				local[i] = integrityRead(t, path(tree, mod))
			} else {
				integrityEqual(t, path(tree, mod), local[i])
			}
		}
	}
	if n := c.fake.executeCount.Load(); n != 0 {
		t.Fatalf("ordinary builds sent %d Execute requests", n)
	}

	// Omit the setting from the real Lake process to test the default, not the explicit lazy mode.
	tree := writeCacheTestTree(t, "lazysetting", sources)
	c.cache = filepath.Join(t.TempDir(), "cache")
	cmd := exec.CommandContext(t.Context(), c.lake, "build", "+P.C")
	cmd.Dir = tree
	cmd.Env = append(slices.DeleteFunc(os.Environ(), func(s string) bool {
		return strings.HasPrefix(s, "LAKE_REMOTE_EXEC_LAZY=")
	}), "LEAN_SYSROOT="+filepath.Dir(filepath.Dir(c.lean)), "GOMAXPROCS=2", "LAKE_USAGE_CUTOFF=0",
		"LAKE_REMOTE_EXEC=grpc://"+c.fake.address, "LAKE_REMOTE_EXEC_INSTANCE=lean", "LAKE_REMOTE_EXEC_FALLBACK=fail",
		"LAKE_REMOTE_EXEC_TOOLCHAIN=sha256:"+strings.Repeat("0", 64), "LAKE_REMOTE_EXEC_LAUNCHER="+c.launcher,
		"LAKE_REMOTE_EXEC_RECLIENT_DIR="+c.tools, "LAKE_CACHE_DIR="+c.cache, "LAKE_ARTIFACT_CACHE=1", "LAKE_RESTORE_ARTIFACTS=1")
	if out, err := cmd.CombinedOutput(); err != nil || c.compiles.Load() != 3 {
		t.Fatalf("default service build: %v, compiles=%d\n%s", err, c.compiles.Load(), out)
	}
	keys := map[string]digest.Digest{}
	for _, mod := range []string{"A", "B", "C"} {
		integrityAbsent(t, path(tree, mod))
		var trace struct{ Remote integrityServiceRecord }
		integrityOK(t, json.Unmarshal(integrityRead(t, strings.TrimSuffix(path(tree, mod), ".olean")+".trace"), &trace))
		key, err := digest.NewFromString(trace.Remote.Outputs["olean"].Digest)
		integrityOK(t, err)
		if n := c.fake.CAS.BlobReads(key); n != 0 {
			t.Fatalf("default service build downloaded %s %d times", mod, n)
		}
		keys[mod] = key
	}

	out, err = c.run(t, tree, true, []string{"LAKE_REMOTE_EXEC_LAZY=0"}, "build", "+P.C")
	if err != nil || c.compiles.Load() != 3 || !strings.Contains(out, "0 cached (0 from manifest), 0 executed") {
		t.Fatalf("switching to eager mode reran a compile instead of restoring held outputs: %v\n%s", err, out)
	}
	for mod, key := range keys {
		got := digest.NewFromBlob(integrityRead(t, path(tree, mod)))
		if got != key || c.fake.CAS.BlobReads(key) != 1 {
			t.Errorf("eager replay of %s: got %s (%d reads), want %s (one read)", mod, got, c.fake.CAS.BlobReads(key), key)
		}
	}
}
