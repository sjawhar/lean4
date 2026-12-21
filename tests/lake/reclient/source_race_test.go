package fixtureloopback

import (
	"bytes"
	"encoding/json"
	"io/fs"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/bazelbuild/remote-apis-sdks/go/pkg/digest"
	repb "github.com/bazelbuild/remote-apis/build/bazel/remote/execution/v2"
)

func changeSourceOnExecute(c *cachePolicyCase, remotePath, localPath, replacement string) *atomic.Bool {
	edited := new(atomic.Bool)
	run := c.fake.handler
	c.fake.handler = func(req *repb.ExecuteRequest) (*repb.ExecuteResponse, error) {
		a := new(repb.Action)
		if err := c.fake.object(req.ActionDigest, a); err != nil {
			return nil, err
		}
		cmd := new(repb.Command)
		if err := c.fake.object(a.CommandDigest, cmd); err != nil {
			return nil, err
		}
		for _, arg := range cmd.Arguments {
			// The input blob and its Merkle path already reached the service.
			if arg == remotePath && edited.CompareAndSwap(false, true) {
				if err := os.WriteFile(localPath, []byte(replacement), 0644); err != nil {
					return nil, err
				}
			}
		}
		return run(req)
	}
	return edited
}

func readRaceLog(t *testing.T, file string) map[string]struct{ Target, Result, Code string } {
	t.Helper()
	log, err := os.ReadFile(file)
	if err != nil {
		t.Fatal(err)
	}
	rows := map[string]struct{ Target, Result, Code string }{}
	for _, line := range bytes.Split(bytes.TrimSpace(log), []byte("\n")) {
		var row struct{ Target, Result, Code string }
		if err := json.Unmarshal(line, &row); err != nil {
			t.Fatal(err)
		}
		if row.Target == "" {
			t.Fatalf("target missing from %s", line)
		}
		if _, ok := rows[row.Target]; ok {
			t.Fatalf("duplicate log row for %s", row.Target)
		}
		rows[row.Target] = row
	}
	return rows
}

func snapshotFiles(t *testing.T, dirs ...string) map[string]digest.Digest {
	t.Helper()
	files := map[string]digest.Digest{}
	for _, dir := range dirs {
		err := filepath.WalkDir(dir, func(name string, e fs.DirEntry, err error) error {
			if err != nil {
				return err
			}
			if e.IsDir() {
				return nil
			}
			data, err := os.ReadFile(name)
			if err != nil {
				return err
			}
			files[name] = digest.NewFromBlob(data)
			return nil
		})
		if err != nil && !os.IsNotExist(err) {
			t.Fatal(err)
		}
	}
	return files
}

func TestServiceSourceRace(t *testing.T) {
	c := startCachePolicyCase(t)
	tree := writeCacheTestTree(t, "race", map[string]string{"P.lean": "def result : Nat := 9385\n"})
	edited := changeSourceOnExecute(c, "src/P.lean", filepath.Join(tree, "P.lean"), "def result : Nat := 9386\n")
	export := filepath.Join(t.TempDir(), "outputs.jsonl")
	log := filepath.Join(t.TempDir(), "race.jsonl")
	out, err := c.run(t, tree, true, []string{"LAKE_REMOTE_EXEC_LOG=" + log}, "build", "P", "-o", export)
	if !edited.Load() || err == nil || !strings.Contains(out, "source file was modified during the build") {
		t.Fatalf("in-flight source edit not refused: edited=%v %v\n%s", edited.Load(), err, out)
	}
	for _, ext := range []string{"olean", "trace"} {
		if _, err := os.Stat(filepath.Join(tree, ".lake", "build", "lib", "lean", "P."+ext)); !os.IsNotExist(err) {
			t.Fatalf("source race left a %s: %v", ext, err)
		}
	}
	if files := snapshotFiles(t, filepath.Join(c.cache, "outputs")); len(files) != 0 {
		t.Fatalf("source race published cache mappings: %v", files)
	}
	if data, err := os.ReadFile(export); !os.IsNotExist(err) && (err != nil || len(bytes.Split(bytes.TrimSpace(data), []byte("\n"))) > 1) {
		t.Fatalf("source race exported a build result: %q, %v", data, err)
	}
	rows := readRaceLog(t, log)
	if len(rows) != 1 || rows["P"].Result != "error" || rows["P"].Code != "source-changed" {
		t.Fatalf("wrong source-race result: %v", rows)
	}
	if out, err := c.run(t, tree, true, nil, "build", "P"); err != nil {
		t.Fatalf("building the new source failed: %v\n%s", err, out)
	}
}

func TestServicePromotionSourceRace(t *testing.T) {
	c := startCachePolicyCase(t)
	tree := writeCacheTestTree(t, "promo", map[string]string{
		"P/A.lean": "def a : Nat := 9385\n", "P/B.lean": "import P.A\ndef b := a\n",
	})
	manifest := filepath.Join(t.TempDir(), "seed.jsonl")
	if out, err := c.run(t, tree, false, nil, "build", "+P.A", "-o", manifest); err != nil {
		t.Fatalf("local producer seed: %v\n%s", err, out)
	}
	expected, err := os.ReadFile(manifest)
	if err != nil {
		t.Fatal(err)
	}
	dirs := []string{filepath.Join(tree, ".lake", "build", "lib"), filepath.Join(tree, ".lake", "build", "ir"), filepath.Join(c.cache, "outputs"), filepath.Join(c.cache, "artifacts")}
	before := snapshotFiles(t, dirs...)
	if len(before) == 0 || !bytes.Contains(expected, []byte("ltar")) {
		t.Fatal("control did not create local outputs and an export")
	}
	edited := changeSourceOnExecute(c, "src/P/A.lean", filepath.Join(tree, "P", "A.lean"), "def a : Nat := 9386\n")
	export := filepath.Join(t.TempDir(), "raced.jsonl")
	log := filepath.Join(t.TempDir(), "race.jsonl")
	out, err := c.run(t, tree, true, []string{"LAKE_REMOTE_EXEC_LOG=" + log}, "build", "+P.B", "-o", export)
	if !edited.Load() || err == nil || !strings.Contains(out, "promoting P.A:") || !strings.Contains(out, "source file was modified during the build") {
		t.Fatalf("in-flight producer edit not refused as a promotion race: edited=%v %v\n%s", edited.Load(), err, out)
	}
	rows := readRaceLog(t, log)
	if len(rows) != 2 || rows["P.A"].Result != "local-cache" || rows["P.B"].Result != "error" || rows["P.B"].Code != "request" {
		t.Fatalf("wrong promotion-race results: %v", rows)
	}
	if after := snapshotFiles(t, dirs...); !reflect.DeepEqual(before, after) {
		t.Fatal("failed promotion modified existing outputs or local cache")
	}
	if data, err := os.ReadFile(export); err != nil || !bytes.Equal(data, expected) {
		t.Fatalf("failed promotion modified the prior export: %v\n%s", err, data)
	}
	if out, err := c.run(t, tree, true, nil, "build", "+P.B"); err != nil {
		t.Fatalf("building after modifying the producer: %v\n%s", err, out)
	}
	if err := os.WriteFile(filepath.Join(tree, "Reader.lean"), []byte("import P.B\nexample : b = 9386 := rfl\n"), 0644); err != nil {
		t.Fatal(err)
	}
	if out, err := c.run(t, tree, false, nil, "env", c.lean, "Reader.lean"); err != nil {
		t.Fatalf("consumer cannot read the replacement outputs: %v\n%s", err, out)
	}
}
