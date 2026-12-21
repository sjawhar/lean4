package fixtureloopback

import (
	"encoding/json"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"testing"

	"github.com/bazelbuild/remote-apis-sdks/go/pkg/digest"
	repb "github.com/bazelbuild/remote-apis/build/bazel/remote/execution/v2"
	"google.golang.org/protobuf/proto"
)

type compileFixture struct {
	Platform map[string]string `json:"platform"`
	Actions  map[string]struct {
		Argv    []string          `json:"argv"`
		Outputs []string          `json:"output_paths"`
		Digests map[string]string `json:"digests"`
	} `json:"actions"`
}

// Accept the exact stock action on the loopback server, but return compiler outputs built separately.
// This checks Lake's actual module-action construction without assuming the recording server is a worker.
func TestPlainLakeFixture(t *testing.T) {
	fixture := os.Getenv("FIXTURE")
	lean := os.Getenv("LEAN_BIN")
	lake := os.Getenv("LAKE_BIN")
	tools := os.Getenv("RECLIENT_BIN")
	if fixture == "" || lean == "" || lake == "" || tools == "" {
		t.Fatal("set FIXTURE, LEAN_BIN, LAKE_BIN and RECLIENT_BIN")
	}
	prefix := filepath.Dir(filepath.Dir(lean))
	version, err := exec.Command(lean, "--githash").Output()
	if err != nil {
		t.Fatal(err)
	}
	for _, manifest := range []string{"actions.json", "legacy-actions.json"} {
		t.Run(manifest, func(t *testing.T) {
			var profile compileFixture
			blob, err := os.ReadFile(filepath.Join(fixture, manifest))
			if err != nil {
				t.Fatal(err)
			}
			if err := json.Unmarshal(blob, &profile); err != nil {
				t.Fatal(err)
			}
			if len(profile.Actions) != 2 {
				t.Fatalf("need two fixture compiles, got %d", len(profile.Actions))
			}
			work := t.TempDir()
			oracle := filepath.Join(work, "oracle")
			src := filepath.Join(fixture, "w")
			if err := filepath.WalkDir(src, func(path string, d fs.DirEntry, err error) error {
				if err != nil {
					return err
				}
				relative, err := filepath.Rel(src, path)
				if err != nil {
					return err
				}
				dst := filepath.Join(oracle, relative)
				if d.IsDir() {
					return os.MkdirAll(dst, 0755)
				}
				data, err := os.ReadFile(path)
				if err != nil {
					return err
				}
				return os.WriteFile(dst, data, 0644)
			}); err != nil {
				t.Fatal(err)
			}
			fake := startRecorder(t, "lean")
			outputs := map[string][]*repb.OutputFile{}
			names := []string{}
			for name := range profile.Actions {
				names = append(names, name)
			}
			sort.Sort(sort.Reverse(sort.StringSlice(names))) // Leaf before Importer.
			for _, name := range names {
				a := profile.Actions[name]
				for _, path := range a.Outputs {
					if err := os.MkdirAll(filepath.Join(oracle, filepath.Dir(path)), 0755); err != nil {
						t.Fatal(err)
					}
				}
				argv := append([]string(nil), a.Argv[1:]...)
				argv[3] = lean
				compile := exec.Command(a.Argv[0], argv...)
				compile.Dir = oracle
				compile.Env = append(os.Environ(), "LEAN_PATH=lib/neutral")
				if data, err := compile.CombinedOutput(); err != nil {
					t.Fatalf("compiler control %s: %v\n%s", name, err, data)
				}
				for _, path := range a.Outputs {
					data, err := os.ReadFile(filepath.Join(oracle, path))
					if err != nil {
						t.Fatal(err)
					}
					outputs[name] = append(outputs[name], &repb.OutputFile{Path: path, Digest: fake.CAS.Put(data).ToProto()})
				}
			}
			hashScript := filepath.Join(oracle, "hash.lean")
			script := `import Lean.Util.ModuleUsage.Basic
def main (args : List String) : IO Unit := do
  for rel in args do
    let bytes ← IO.FS.readBinFile (System.FilePath.mk rel)
    IO.println s!"{rel}\t{hash bytes}\t{(Lean.ModuleUsage.fileDigestOfBytes bytes).hex}"
`
			if err := os.WriteFile(hashScript, []byte(script), 0644); err != nil {
				t.Fatal(err)
			}
			reads := func() int {
				sum := 0
				for _, group := range outputs {
					for _, o := range group {
						sum += fake.CAS.BlobReads(digest.NewFromProtoUnvalidated(o.Digest))
					}
				}
				return sum
			}
			var builds atomic.Int64
			fake.handler = func(req *repb.ExecuteRequest) (*repb.ExecuteResponse, error) {
				d := digest.NewFromProtoUnvalidated(req.GetActionDigest())
				data, ok := fake.CAS.Get(d)
				if !ok {
					return nil, fmt.Errorf("missing Action %v", d)
				}
				a := new(repb.Action)
				if err := proto.Unmarshal(data, a); err != nil {
					return nil, err
				}
				cmdDigest := digest.NewFromProtoUnvalidated(a.GetCommandDigest())
				data, ok = fake.CAS.Get(cmdDigest)
				if !ok {
					return nil, fmt.Errorf("missing Command %v", cmdDigest)
				}
				c := new(repb.Command)
				if err := proto.Unmarshal(data, c); err != nil {
					return nil, err
				}
				if len(c.GetArguments()) == 2 && c.GetArguments()[1] == "--githash" {
					return &repb.ExecuteResponse{Result: &repb.ActionResult{StdoutRaw: version}}, nil
				}
				if a := c.GetArguments(); len(a) > 3 && a[1] == "--run" && a[2] == "lakehash.lean" {
					hash := exec.Command(lean, append([]string{"--run", hashScript}, a[3:]...)...)
					hash.Dir = oracle
					out, err := hash.Output()
					if err != nil {
						return nil, err
					}
					return &repb.ExecuteResponse{Result: &repb.ActionResult{StdoutRaw: out}}, nil
				}
				for name, f := range profile.Actions {
					for _, arg := range c.GetArguments() {
						if arg != "src/"+strings.ReplaceAll(name, ".", "/")+".lean" {
							continue
						}
						actual := map[string]string{"action": d.String(), "command": cmdDigest.String(), "input_root": digest.NewFromProtoUnvalidated(a.GetInputRootDigest()).String()}
						for k, want := range f.Digests {
							if actual[k] != want {
								t.Errorf("%s %s: got %s, want %s", name, k, actual[k], want)
							}
						}
						builds.Add(1)
						return &repb.ExecuteResponse{Result: &repb.ActionResult{OutputFiles: outputs[name]}}, nil
					}
				}
				return nil, fmt.Errorf("unrecognized Lake action: %v", c.GetArguments())
			}
			config := "name = \"neutral\"\nsrcDir = \"src\"\n"
			if manifest == "legacy-actions.json" {
				config += "\n[[lean_lib]]\nname = \"Neutral\"\n"
			} else {
				config += "\n[[lean_lib]]\nname = \"Leaf\"\n\n[[lean_lib]]\nname = \"Importer\"\n"
			}
			env := append(os.Environ(), "LEAN_SYSROOT="+prefix, "LAKE_USAGE_CUTOFF=0", "LAKE_REMOTE_EXEC_LAZY=1",
				"LAKE_REMOTE_EXEC=grpc://"+fake.address, "LAKE_REMOTE_EXEC_SYSROOT=/theorem/lean4-release-507b0038b9",
				"LAKE_REMOTE_EXEC_FALLBACK=fail", "LAKE_REMOTE_EXEC_TOOLCHAIN="+profile.Platform["toolchain"],
				"LAKE_REMOTE_EXEC_RECLIENT_DIR="+tools, "LAKE_REMOTE_EXEC_LAUNCHER="+filepath.Join(src, "tools", "lean_messages.py"),
				"GOMAXPROCS=4", "LEAN_NUM_THREADS=4", "LAKE_REMOTE_EXEC_RECLIENT_LOG_DIR="+filepath.Join(work, "logs"),
				"LAKE_CACHE_DIR="+filepath.Join(work, "shared"), "LAKE_ARTIFACT_CACHE=1", "LAKE_RESTORE_ARTIFACTS=1")
			run := func(tree string, args ...string) error {
				cmd := exec.CommandContext(t.Context(), lake, args...)
				cmd.Dir = tree
				cmd.Env = env
				out, err := cmd.CombinedOutput()
				if err != nil {
					return fmt.Errorf("%s: %w\n%s", args, err, out)
				}
				return nil
			}
			importer := strings.ReplaceAll(names[len(names)-1], ".", "/") + ".lean"
			outputName := strings.ReplaceAll(names[0], ".", "/") + ".olean"
			missingFile := func(tree string) string { return filepath.Join(tree, ".lake", "build", "lib", "lean", outputName) }
			trees := make([]string, 10)
			for i := range trees {
				tree := filepath.Join(work, fmt.Sprintf("checkout-%d", i+1))
				trees[i] = tree
				for _, name := range names {
					p := strings.ReplaceAll(name, ".", "/") + ".lean"
					file := filepath.Join(tree, "src", p)
					if err := os.MkdirAll(filepath.Dir(file), 0755); err != nil {
						t.Fatal(err)
					}
					data, err := os.ReadFile(filepath.Join(src, "src", p))
					if err != nil {
						t.Fatal(err)
					}
					if err := os.WriteFile(file, data, 0644); err != nil {
						t.Fatal(err)
					}
				}
				if err := os.WriteFile(filepath.Join(tree, "lakefile.toml"), []byte(config), 0644); err != nil {
					t.Fatal(err)
				}
			}
			if err := run(trees[0], "build", "+"+names[len(names)-1]); err != nil {
				t.Fatal(err)
			}
			if builds.Load() != 2 {
				t.Fatalf("got %d module compiles, want both fixture compiles", builds.Load())
			}
			var group sync.WaitGroup
			for _, tree := range trees[1:] {
				group.Go(func() {
					if err := run(tree, "build", "+"+names[len(names)-1]); err != nil {
						t.Error(err)
					}
				})
			}
			group.Wait()
			for _, tree := range trees {
				if _, err := os.Stat(missingFile(tree)); !os.IsNotExist(err) {
					t.Fatalf("build fetched an unread output: %v", err)
				}
			}
			if reads() != 0 {
				t.Fatalf("build sent %d blob reads before a local reader", reads())
			}
			leanPlain := func(tree string) error {
				cmd := exec.CommandContext(t.Context(), lean, filepath.Join("src", importer))
				cmd.Dir = tree
				cmd.Env = append(os.Environ(), "LEAN_PATH="+filepath.Join(tree, ".lake", "build", "lib", "lean"))
				out, err := cmd.CombinedOutput()
				if err != nil {
					return fmt.Errorf("%w: %s", err, out)
				}
				return nil
			}
			if err := leanPlain(trees[9]); err == nil || !strings.Contains(err.Error(), ".olean") {
				t.Fatalf("missing-output control did not fail for the required import: %v", err)
			}
			cold := make(chan struct{})
			for _, tree := range trees[8:] {
				group.Go(func() {
					<-cold
					if err := run(tree, "fetch-imports", filepath.Join("src", importer)); err != nil {
						t.Error(err)
						return
					}
					if err := leanPlain(tree); err != nil {
						t.Error(err)
					}
				})
			}
			close(cold)
			group.Wait()
			for _, out := range outputs[names[0]] {
				d := digest.NewFromProtoUnvalidated(out.Digest)
				if n := fake.CAS.BlobReads(d); n > 1 {
					t.Errorf("concurrent cold readers fetched %q %d times", out.Path, n)
				}
			}
			afterFirst := reads()
			if afterFirst == 0 {
				t.Fatal("first reader fetched nothing")
			}
			first, err := os.Stat(missingFile(trees[9]))
			if err != nil {
				t.Fatal(err)
			}
			for _, tree := range trees[:8] {
				group.Go(func() {
					if err := run(tree, "fetch-imports", filepath.Join("src", importer)); err != nil {
						t.Error(err)
						return
					}
					if err := leanPlain(tree); err != nil {
						t.Error(err)
					}
					info, err := os.Stat(missingFile(tree))
					if err != nil || !os.SameFile(first, info) {
						t.Errorf("checkout lacks the shared inode: %s %v", tree, err)
					}
				})
			}
			group.Wait()
			if second, err := os.Stat(missingFile(trees[8])); err != nil || !os.SameFile(first, second) {
				t.Errorf("concurrent cold checkouts lack a shared inode: %v", err)
			}
			for i, args := range [][]string{
				{"env", "lean", filepath.Join("src", importer)},
				{"lean", filepath.Join("src", importer)},
				{"setup-file", filepath.Join("src", importer)},
			} {
				file := missingFile(trees[i])
				if err := os.Remove(file); err != nil {
					t.Fatal(err)
				}
				if err := run(trees[i], args...); err != nil {
					t.Fatal(err)
				}
				if got, err := os.Stat(file); err != nil || !os.SameFile(first, got) {
					t.Fatalf("%s did not prepare the shared import: %v", args[0], err)
				}
			}
			if reads() != afterFirst {
				t.Errorf("first reader fetched %d blobs; subsequent readers fetched %d", afterFirst, reads()-afterFirst)
			}
			// Put an identical private file in one checkout. A successful build must
			// restore the shared inode, not merely observe that the bytes match.
			private := missingFile(trees[0])
			bytes, err := os.ReadFile(private)
			if err != nil {
				t.Fatal(err)
			}
			tmp, err := os.CreateTemp(filepath.Dir(private), "relink-control-")
			if err != nil {
				t.Fatal(err)
			}
			if _, err := tmp.Write(bytes); err != nil {
				t.Fatal(err)
			}
			if err := tmp.Close(); err != nil {
				t.Fatal(err)
			}
			if err := os.Rename(tmp.Name(), private); err != nil {
				t.Fatal(err)
			}
			if file, err := os.Stat(private); err != nil || os.SameFile(first, file) {
				t.Fatalf("private-copy control did not split the inode: %v", err)
			}
			if err := run(trees[0], "build", "+"+names[len(names)-1]); err != nil {
				t.Fatal(err)
			}
			if file, err := os.Stat(private); err != nil || !os.SameFile(first, file) {
				t.Errorf("an up-to-date build left a private copy: %v", err)
			}
			var entry string
			err = filepath.WalkDir(filepath.Join(work, "shared", "artifacts"), func(path string, d fs.DirEntry, err error) error {
				if err != nil || d.IsDir() {
					return err
				}
				info, err := d.Info()
				if err == nil && os.SameFile(first, info) {
					entry = path
					return fs.SkipAll
				}
				return err
			})
			if err != nil || entry == "" {
				t.Fatalf("did not find the output's shared cache entry: %v", err)
			}
			if err := os.WriteFile(entry+".bad", []byte("not the digest that Lake expects"), 0644); err != nil {
				t.Fatal(err)
			}
			if err := os.Rename(entry+".bad", entry); err != nil {
				t.Fatal(err)
			}
			if err := os.Remove(private); err != nil {
				t.Fatal(err)
			}
			if err := run(trees[0], "fetch-imports", filepath.Join("src", importer)); err != nil {
				t.Fatal(err)
			}
			if verified, err := os.ReadFile(private); err != nil || digest.NewFromBlob(verified) != digest.NewFromBlob(bytes) {
				t.Fatalf("reader accepted an invalid cache entry: %v", err)
			}
			if reads() != afterFirst+1 {
				t.Errorf("replacing one bad cache entry caused %d network reads", reads()-afterFirst)
			}
			t.Logf("concurrent checkout builds downloaded no artifacts; all ten local readers used one shared inode")
		})
	}
}
