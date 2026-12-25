package fixtureloopback

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"
	"testing"

	"github.com/bazelbuild/remote-apis-sdks/go/pkg/digest"
	repb "github.com/bazelbuild/remote-apis/build/bazel/remote/execution/v2"
)

type compileFixture struct {
	Platform map[string]string `json:"platform"`
	Actions  map[string]struct {
		Argv    []string          `json:"argv"`
		Outputs []string          `json:"output_paths"`
	} `json:"actions"`
}

func copyFixtureTree(source, destination string) error {
	return filepath.WalkDir(source, func(path string, entry fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		rel, err := filepath.Rel(source, path)
		if err != nil {
			return err
		}
		dst := filepath.Join(destination, rel)
		if entry.IsDir() {
			return os.MkdirAll(dst, 0755)
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		return os.WriteFile(dst, data, 0644)
	})
}

func checkS1FixtureAction(command *repb.Command, modulePath, relativeSource, workerLean string, isModule bool) error {
	lib, ir := "lib/neutral/"+modulePath, "ir/neutral/"+modulePath
	setup := "setup/" + modulePath + ".json"
	if err := checkServiceSourceArgs(command, relativeSource, "src/"+modulePath+".lean", setup); err != nil {
		return err
	}
	wantArgs := []string{"/usr/bin/python3", "tools/lean_messages.py", lib + ".messages", lib + ".digests.json",
		workerLean, "./" + relativeSource, "-o", lib + ".olean", "-i", lib + ".ilean", "-c", ir + ".c"}
	wantOutputs := []string{lib + ".messages", lib + ".digests.json", lib + ".olean", lib + ".ilean", ir + ".c", "reads.json"}
	if isModule {
		wantOutputs = append(wantOutputs, lib+".olean.server", lib+".olean.private", lib+".ir.sig", lib+".ir")
	}
	args := command.GetArguments()
	if slices.Contains(args, "-b") {
		wantArgs = append(wantArgs, "-b", ir+".bc")
		wantOutputs = append(wantOutputs, ir+".bc")
	}
	wantArgs = append(wantArgs, "--setup", setup, "--json", "--reads=reads.json", "--reads-handed")
	for _, ext := range []string{"qtrace", "qcontrib", "qtimes"} {
		path := lib + "." + ext
		wantArgs = append(wantArgs, "--"+ext+"="+path)
		wantOutputs = append(wantOutputs, path)
	}
	if len(args) != len(wantArgs)+1 || !slices.Equal(args[:len(wantArgs)], wantArgs) {
		return fmt.Errorf("%s: unexpected S1 argv %q, want %q followed by the question-trace identity", modulePath, args, wantArgs)
	}
	identity, found := strings.CutPrefix(args[len(wantArgs)], "--qtrace-identity=")
	if _, err := hex.DecodeString(identity); !found || len(identity) != 64 || err != nil {
		return fmt.Errorf("%s: invalid question-trace identity %q", modulePath, args[len(wantArgs)])
	}
	slices.Sort(wantOutputs)
	if !slices.Equal(command.GetOutputPaths(), wantOutputs) {
		return fmt.Errorf("%s: declared outputs %q, want %q", modulePath, command.GetOutputPaths(), wantOutputs)
	}
	return nil
}

// Run Lake's current requests on the loopback worker in both recorded source profiles.
// TestStockFixture separately checks the archived Action, Command and input-root digests.
func TestPlainLakeFixture(t *testing.T) {
	fixture := os.Getenv("FIXTURE")
	lean := os.Getenv("LEAN_BIN")
	lake := os.Getenv("LAKE_BIN")
	tools := os.Getenv("RECLIENT_BIN")
	if fixture == "" || lean == "" || lake == "" || tools == "" {
		t.Fatal("set FIXTURE, LEAN_BIN, LAKE_BIN and RECLIENT_BIN")
	}
	lake, err := exec.LookPath(lake)
	if err != nil {
		t.Fatal(err)
	}
	lake, err = filepath.Abs(lake)
	if err != nil {
		t.Fatal(err)
	}
	lake, err = filepath.EvalSymlinks(lake)
	if err != nil {
		t.Fatal(err)
	}
	binary, err := os.Open(lake)
	if err != nil {
		t.Fatal(err)
	}
	hash := sha256.New()
	_, err = io.Copy(hash, binary)
	closeErr := binary.Close()
	if err != nil {
		t.Fatal(err)
	}
	if closeErr != nil {
		t.Fatal(closeErr)
	}
	receipt, err := json.Marshal(struct {
		Path   string `json:"path"`
		SHA256 string `json:"sha256"`
	}{lake, fmt.Sprintf("%x", hash.Sum(nil))})
	if err != nil {
		t.Fatal(err)
	}
	fmt.Printf("LAKE_FIXTURE_EXECUTABLE %s\n", receipt)
	prefix := filepath.Dir(filepath.Dir(lean))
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
			src := filepath.Join(fixture, "w")
			launcher := filepath.Join(src, "tools", "lean_messages.py")
			launcherBytes := integrityRead(t, launcher)
			sourceDir, remoteSysroot := "", ""
			sources := make(map[string]string, len(profile.Actions))
			sourceBytes := make(map[string][]byte, len(profile.Actions))
			names := make([]string, 0, len(profile.Actions))
			for name, action := range profile.Actions {
				if len(action.Argv) < 6 || !strings.HasSuffix(action.Argv[4], "/bin/lean") {
					t.Fatalf("%s fixture lacks the worker's Lean path: %v", name, action.Argv)
				}
				sysroot := strings.TrimSuffix(action.Argv[4], "/bin/lean")
				if remoteSysroot != "" && sysroot != remoteSysroot {
					t.Fatalf("%s fixture selects a different worker sysroot: %s", name, sysroot)
				}
				remoteSysroot = sysroot
				moduleSource := strings.ReplaceAll(name, ".", "/") + ".lean"
				for _, arg := range action.Argv[5:] {
					arg = strings.TrimPrefix(arg, "./")
					dir, found := strings.CutSuffix(arg, "/"+moduleSource)
					if arg == moduleSource {
						dir, found = ".", true
					}
					if !found {
						continue
					}
					if !filepath.IsLocal(arg) || (sourceDir != "" && sourceDir != dir) || sources[name] != "" {
						t.Fatalf("%s fixture has inconsistent source paths: %v", name, action.Argv)
					}
					sourceDir, sources[name] = dir, arg
				}
				if sources[name] == "" {
					t.Fatalf("%s fixture lacks a package-relative source: %v", name, action.Argv)
				}
				sourceBytes[name] = integrityRead(t, filepath.Join(src, sources[name]))
				names = append(names, name)
			}
			sort.Sort(sort.Reverse(sort.StringSlice(names))) // Leaf before Importer.
			leaf, consumer := names[0], names[1]
			leafPath := "lib/neutral/" + strings.ReplaceAll(leaf, ".", "/") + ".olean"
			metadataOnly := func(path string) bool {
				return path == "reads.json" || strings.HasSuffix(path, ".messages") ||
					strings.HasSuffix(path, ".digests.json") || strings.HasSuffix(path, ".qtrace") ||
					strings.HasSuffix(path, ".qcontrib") || strings.HasSuffix(path, ".qtimes")
			}
			work := t.TempDir()
			worker := t.TempDir()
			fake := startRecorder(t, "lean")
			type compileResult struct {
				action digest.Digest
				files  []*repb.OutputFile
			}
			var mu sync.Mutex
			var completed []string
			results := map[string]compileResult{}
			ordinary := map[digest.Digest]struct{}{}
			reads := func() int {
				mu.Lock()
				defer mu.Unlock()
				sum := 0
				for d := range ordinary {
					sum += fake.CAS.BlobReads(d)
				}
				return sum
			}
			fake.handler = func(req *repb.ExecuteRequest) (*repb.ExecuteResponse, error) {
				action := new(repb.Action)
				if err := fake.object(req.GetActionDigest(), action); err != nil {
					return nil, err
				}
				command := new(repb.Command)
				if err := fake.object(action.GetCommandDigest(), command); err != nil {
					return nil, err
				}
				args := command.GetArguments()
				if (len(args) == 2 && args[1] == "--githash") ||
					(len(args) > 3 && args[1] == "--run" && args[2] == "lakehash.lean") {
					return fake.runCompiler(t.Context(), worker, lean, req)
				}
				name := ""
				for mod, rel := range sources {
					if slices.Contains(args, "./"+rel) {
						if name != "" {
							return nil, fmt.Errorf("request compiles both %s and %s: %v", name, mod, args)
						}
						name = mod
					}
				}
				if name == "" {
					return nil, fmt.Errorf("unrecognized Lake action: %v", args)
				}
				modulePath := strings.ReplaceAll(name, ".", "/")
				isModule := slices.Contains(profile.Actions[name].Outputs, "lib/neutral/"+modulePath+".olean.private")
				if err := checkS1FixtureAction(command, modulePath, sources[name], remoteSysroot+"/bin/lean", isModule); err != nil {
					return nil, err
				}
				staged, err := archivePromotionInputs(&cachePolicyCase{fake: fake}, action.GetInputRootDigest(), command.GetWorkingDirectory())
				if err != nil {
					return nil, err
				}
				for path, want := range map[string][]byte{
					"src/" + modulePath + ".lean": sourceBytes[name],
					sources[name]:               sourceBytes[name],
					"tools/lean_messages.py":    launcherBytes,
				} {
					d := staged[path]
					data, found := fake.CAS.Get(d)
					if d != digest.NewFromBlob(want) || !found || !bytes.Equal(data, want) {
						return nil, fmt.Errorf("%s: incorrect staged bytes at %s", name, path)
					}
				}
				if name == consumer {
					mu.Lock()
					producer := results[leaf]
					mu.Unlock()
					olean := slices.IndexFunc(producer.files, func(f *repb.OutputFile) bool { return f.GetPath() == leafPath })
					if olean < 0 || staged[leafPath] != digest.NewFromProtoUnvalidated(producer.files[olean].GetDigest()) {
						return nil, fmt.Errorf("%s: import does not name the preceding %s output", name, leaf)
					}
				} else if _, found := staged[leafPath]; found {
					return nil, fmt.Errorf("%s: request includes its own output as an input at %s", name, leafPath)
				}
				reply, err := fake.runCompiler(t.Context(), worker, lean, req)
				if err != nil {
					return nil, err
				}
				result := reply.GetResult()
				if result == nil || result.GetExitCode() != 0 {
					return nil, fmt.Errorf("%s: worker compile failed: %s%s", name, result.GetStdoutRaw(), result.GetStderrRaw())
				}
				paths := make([]string, 0, len(result.GetOutputFiles()))
				for _, f := range result.GetOutputFiles() {
					path := f.GetPath()
					paths = append(paths, path)
					d := digest.NewFromProtoUnvalidated(f.GetDigest())
					data, found := fake.CAS.Get(d)
					if !found || digest.NewFromBlob(data) != d {
						return nil, fmt.Errorf("%s: worker output %s does not match %s", name, path, d)
					}
					if (path == "reads.json" || strings.HasSuffix(path, ".digests.json")) && !json.Valid(data) {
						return nil, fmt.Errorf("%s: worker output %s is not JSON", name, path)
					}
					if (strings.HasSuffix(path, ".qtrace") || strings.HasSuffix(path, ".qcontrib") ||
						strings.HasSuffix(path, ".qtimes")) && len(data) == 0 {
						return nil, fmt.Errorf("%s: worker wrote an empty %s", name, path)
					}
				}
				if !slices.Equal(paths, command.GetOutputPaths()) {
					return nil, fmt.Errorf("%s: worker outputs %q differ from the declared paths %q", name, paths, command.GetOutputPaths())
				}
				mu.Lock()
				defer mu.Unlock()
				completed = append(completed, name)
				if _, found := results[name]; !found {
					results[name] = compileResult{digest.NewFromProtoUnvalidated(req.GetActionDigest()), result.GetOutputFiles()}
				}
				for _, f := range result.GetOutputFiles() {
					if !metadataOnly(f.GetPath()) {
						ordinary[digest.NewFromProtoUnvalidated(f.GetDigest())] = struct{}{}
					}
				}
				return reply, nil
			}
			config := "name = \"neutral\"\nsrcDir = " + strconv.Quote(sourceDir) + "\n"
			if manifest == "legacy-actions.json" {
				config += "\n[[lean_lib]]\nname = \"Neutral\"\n"
			} else {
				config += "\n[[lean_lib]]\nname = \"Leaf\"\n\n[[lean_lib]]\nname = \"Importer\"\n"
			}
			env := append(os.Environ(), "LEAN_SYSROOT="+prefix, "LAKE_REMOTE_EXEC_LAZY=1",
				"LAKE_REMOTE_EXEC=grpc://"+fake.address, "LAKE_REMOTE_EXEC_SYSROOT="+remoteSysroot,
				"LAKE_REMOTE_EXEC_FALLBACK=fail", "LAKE_REMOTE_EXEC_TOOLCHAIN="+profile.Platform["toolchain"],
				"LAKE_REMOTE_EXEC_RECLIENT_DIR="+tools, "LAKE_REMOTE_EXEC_LAUNCHER="+launcher,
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
			importer := filepath.FromSlash(sources[consumer])
			outputName := strings.ReplaceAll(leaf, ".", "/") + ".olean"
			missingFile := func(tree string) string { return filepath.Join(tree, ".lake", "build", "lib", "lean", outputName) }
			trees := make([]string, 10)
			for i := range trees {
				tree := filepath.Join(work, fmt.Sprintf("checkout-%d", i+1))
				trees[i] = tree
				for _, name := range names {
					file := filepath.Join(tree, filepath.FromSlash(sources[name]))
					if err := os.MkdirAll(filepath.Dir(file), 0755); err != nil {
						t.Fatal(err)
					}
					if err := os.WriteFile(file, sourceBytes[name], 0644); err != nil {
						t.Fatal(err)
					}
				}
				if err := os.WriteFile(filepath.Join(tree, "lakefile.toml"), []byte(config), 0644); err != nil {
					t.Fatal(err)
				}
			}
			if err := run(trees[0], "build", "+"+consumer); err != nil {
				t.Fatal(err)
			}
			mu.Lock()
			firstOrder := slices.Clone(completed)
			mu.Unlock()
			if !slices.Equal(firstOrder, []string{leaf, consumer}) {
				t.Fatalf("cold build worker order = %v, want %s then %s", firstOrder, leaf, consumer)
			}
			for _, name := range names {
				result := results[name]
				stem := strings.ReplaceAll(name, ".", "/")
				trace := lazyCoreTraceAt(t, trees[0], stem)
				if trace.Remote.Action != result.action.String() {
					t.Fatalf("%s trace records action %q, worker ran %s", name, trace.Remote.Action, result.action)
				}
				retained := 0
				for _, f := range result.files {
					path := f.GetPath()
					if strings.HasSuffix(path, ".messages") || strings.HasSuffix(path, ".digests.json") {
						continue
					}
					ext := strings.TrimPrefix(path, "lib/neutral/"+stem+".")
					ext = strings.TrimPrefix(ext, "ir/neutral/"+stem+".")
					if path == "reads.json" {
						ext = "reads"
					}
					got, found := trace.Remote.Outputs[ext]
					if !found || got.Digest != digest.NewFromProtoUnvalidated(f.GetDigest()).String() ||
						got.Executable != f.GetIsExecutable() {
						t.Errorf("%s trace does not describe worker output %s: %+v", name, path, got)
					}
					retained++
				}
				if len(trace.Remote.Outputs) != retained {
					t.Errorf("%s trace records %d outputs, want %d retained worker outputs", name, len(trace.Remote.Outputs), retained)
				}
			}
			var group sync.WaitGroup
			for _, tree := range trees[1:] {
				group.Go(func() {
					if err := run(tree, "build", "+"+consumer); err != nil {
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
				cmd := exec.CommandContext(t.Context(), lean, importer)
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
					if err := run(tree, "fetch-imports", importer); err != nil {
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
			var leafDigest digest.Digest
			for _, out := range results[leaf].files {
				if metadataOnly(out.Path) {
					continue
				}
				d := digest.NewFromProtoUnvalidated(out.Digest)
				if out.GetPath() == leafPath {
					leafDigest = d
					if n := fake.CAS.BlobReads(d); n != 1 {
						t.Fatalf("concurrent cold readers fetched %q %d times, want one", out.Path, n)
					}
				}
				if n := fake.CAS.BlobReads(d); n > 1 {
					t.Errorf("concurrent cold readers fetched %q %d times", out.Path, n)
				}
			}
			if leafDigest == (digest.Digest{}) {
				t.Fatalf("worker did not produce %s", leafPath)
			}
			afterFirst := reads()
			if afterFirst == 0 {
				t.Fatal("first reader fetched nothing")
			}
			first, err := os.Stat(missingFile(trees[9]))
			if err != nil {
				t.Fatal(err)
			}
			if got := digest.NewFromBlob(integrityRead(t, missingFile(trees[9]))); got != leafDigest {
				t.Fatalf("cold reader materialized %s, want worker output %s", got, leafDigest)
			}
			for _, tree := range trees[:8] {
				group.Go(func() {
					if err := run(tree, "fetch-imports", importer); err != nil {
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
				{"env", "lean", importer},
				{"lean", importer},
				{"setup-file", importer},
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
			if err := run(trees[0], "build", "+"+consumer); err != nil {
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
			if err := run(trees[0], "fetch-imports", importer); err != nil {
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
