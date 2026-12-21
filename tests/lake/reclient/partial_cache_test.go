package fixtureloopback

import (
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestServicePartialCacheInsertion(t *testing.T) {
	c := startCachePolicyCase(t)
	preload := filepath.Join(t.TempDir(), "no-hard-link.so")
	cc := exec.CommandContext(t.Context(), "cc", "-shared", "-fPIC", "-o", preload, "../tests/cacheInsertPartial/NoHardLink.c")
	if out, err := cc.CombinedOutput(); err != nil {
		t.Fatalf("build existing hard-link fault control: %v\n%s", err, out)
	}
	source := map[string]string{"P.lean": "def p : Nat := 7\n"}
	control := func() ([]string, string) {
		log := filepath.Join(t.TempDir(), "links.log")
		return []string{"LD_PRELOAD=" + preload, "LAKE_TEST_FAIL_LINK=" + filepath.Join(c.cache, "artifacts") + "/", "LAKE_TEST_LINK_LOG=" + log}, log
	}
	checkFault := func(t *testing.T, log, out string) {
		t.Helper()
		data, err := os.ReadFile(log)
		if err != nil || strings.Count(strings.TrimSpace(string(data)), "\n") != 0 ||
			len(data) == 0 || !strings.Contains(out, ": not cached") {
			t.Fatalf("expected one failed hard link, got %q (%v)\n%s", data, err, out)
		}
	}
	scan := func(t *testing.T, dir string, predicate func(string) bool) (matches []string) {
		t.Helper()
		err := filepath.WalkDir(dir, func(path string, info fs.DirEntry, err error) error {
			if err != nil {
				return err
			}
			if !info.IsDir() && predicate(path) {
				matches = append(matches, path)
			}
			return nil
		})
		if err != nil && !os.IsNotExist(err) {
			t.Fatal(err)
		}
		return matches
	}
	t.Run("service-output", func(t *testing.T) {
		root := writeCacheTestTree(t, "partial", source)
		env, log := control()
		out, err := c.run(t, root, true, env, "build", "-v", "+P")
		if err != nil {
			t.Fatalf("build rejected a valid service output when cache insertion was skipped: %v\n%s", err, out)
		}
		checkFault(t, log, out)
		data, err := os.ReadFile(filepath.Join(root, ".lake", "build", "lib", "lean", "P.olean"))
		if err != nil || len(data) == 0 {
			t.Fatalf("local result missing: %v", err)
		}
		if artifacts := scan(t, filepath.Join(c.cache, "artifacts"), func(string) bool { return true }); len(artifacts) != 0 {
			t.Fatalf("unverified artifacts: %v", artifacts)
		}
		if maps := scan(t, filepath.Join(c.cache, "outputs"), func(path string) bool { return filepath.Ext(path) == ".json" }); len(maps) != 0 {
			t.Fatalf("mappings for unavailable artifacts: %v", maps)
		}
	})
	t.Run("archive-only", func(t *testing.T) {
		c.cache = filepath.Join(t.TempDir(), "archive-cache")
		seed := writeCacheTestTree(t, "partial", source)
		manifest := filepath.Join(t.TempDir(), "outputs.jsonl")
		for _, args := range [][]string{{"build", "P", "-o", manifest}, {"cache", "add", manifest}} {
			if out, err := c.run(t, seed, false, nil, args...); err != nil {
				t.Fatalf("seeding an archive %q: %v\n%s", args, err, out)
			}
		}
		for _, file := range scan(t, filepath.Join(c.cache, "artifacts"), func(p string) bool { return filepath.Ext(p) != ".ltar" }) {
			if err := os.Remove(file); err != nil {
				t.Fatal(err)
			}
		}
		maps := scan(t, filepath.Join(c.cache, "outputs"), func(path string) bool { return filepath.Ext(path) == ".json" })
		if len(maps) != 1 {
			t.Fatalf("expected one archive-only mapping, got %v", maps)
		}
		before, err := os.ReadFile(maps[0])
		if err != nil {
			t.Fatal(err)
		}
		root := writeCacheTestTree(t, "partial", source)
		c.probeUnavailable.Store(true)
		executed := c.compiles.Load()
		env, log := control()
		out, err := c.run(t, root, true, env, "build", "-v", "+P")
		if err != nil {
			t.Fatalf("an archive-only hit failed while cache insertion was skipped: %v\n%s", err, out)
		}
		checkFault(t, log, out)
		after, err := os.ReadFile(maps[0])
		if err != nil || string(after) != string(before) {
			t.Fatalf("archive mapping changed: %v", err)
		}
		if artifacts := scan(t, filepath.Join(c.cache, "artifacts"), func(string) bool { return true }); len(artifacts) != 1 || filepath.Ext(artifacts[0]) != ".ltar" {
			t.Fatalf("archive-only cache changed: %v", artifacts)
		}
		for _, name := range []string{"lib/lean/P.olean", "lib/lean/P.ilean", "ir/P.c"} {
			expected, err := os.ReadFile(filepath.Join(seed, ".lake", "build", name))
			if err != nil {
				t.Fatal(err)
			}
			actual, err := os.ReadFile(filepath.Join(root, ".lake", "build", name))
			if err != nil || string(expected) != string(actual) {
				t.Fatalf("restored %s changed: %v", name, err)
			}
		}
		if c.compiles.Load() != executed {
			t.Fatal("archive-only hit sent a service compile")
		}
	})
}
