package fixtureloopback

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"

	"github.com/bazelbuild/remote-apis-sdks/go/pkg/digest"
	repb "github.com/bazelbuild/remote-apis/build/bazel/remote/execution/v2"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

// Capture the transport for the read-record capability. The loopback worker refuses this
// compile: the test covers the Action layout, not execution of --reads on the test toolchain.
func TestServiceReadRecordUsesPackageSourcePath(t *testing.T) {
	for _, tc := range []struct {
		name, srcDir string
		reads        bool
	}{
		{"r25", "pkg-src", false},
		{"package-relative", "pkg-src", true},
		{"already-canonical", "src", true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			c := startCachePolicyCase(t)
			const source = "def sourceLayout : Nat := 9385\n"
			pkgPath := tc.srcDir + "/P.lean"
			root := writeCacheTestTree(t, "sourceLayout", map[string]string{pkgPath: source})
			lakefile := filepath.Join(root, "lakefile.toml")
			config := append(integrityRead(t, lakefile), []byte(fmt.Sprintf("srcDir = %q\n", tc.srcDir))...)
			integrityOK(t, os.WriteFile(lakefile, config, 0644))

			// Use the real compiler for revision verification, with an isolated installation
			// inventory for the two capability branches. The compile below is not executed.
			install := t.TempDir()
			integrityOK(t, os.Symlink(filepath.Dir(c.lean), filepath.Join(install, "bin")))
			if tc.reads {
				marker := filepath.Join(install, "lib/lean/Lean/Util/ReadRecord.olean")
				integrityOK(t, os.MkdirAll(filepath.Dir(marker), 0755))
				integrityOK(t, os.WriteFile(marker, nil, 0644))
			}
			var mu sync.Mutex
			var command *repb.Command
			var staged map[string]digest.Digest
			worker := c.fake.handler
			c.fake.handler = func(req *repb.ExecuteRequest) (*repb.ExecuteResponse, error) {
				a, cmd := new(repb.Action), new(repb.Command)
				if err := c.fake.object(req.GetActionDigest(), a); err != nil {
					return nil, err
				}
				if err := c.fake.object(a.GetCommandDigest(), cmd); err != nil {
					return nil, err
				}
				if argv := cmd.GetArguments(); len(argv) == 2 && argv[1] == "--githash" {
					return worker(req)
				}
				files, err := archivePromotionInputs(c, a.GetInputRootDigest(), cmd.GetWorkingDirectory())
				if err != nil {
					return nil, err
				}
				mu.Lock()
				defer mu.Unlock()
				if command != nil {
					return nil, status.Error(codes.InvalidArgument, "unexpected retry of the source layout")
				}
				command, staged = cmd, files
				return nil, status.Error(codes.InvalidArgument, "captured the source layout; no compile executed")
			}
			out, err := c.run(t, root, true, []string{"LAKE_OVERRIDE_LEAN=1", "LEAN_SYSROOT=" + install}, "build", "+P")
			if err == nil || !strings.Contains(out, "captured the source layout; no compile executed") {
				t.Fatalf("the action was not captured: %v\n%s", err, out)
			}
			mu.Lock()
			defer mu.Unlock()
			if command == nil {
				t.Fatal("no module Command recorded")
			}
			const canonical = "src/P.lean"
			wantSource := digest.NewFromBlob([]byte(source))
			if staged[canonical] != wantSource {
				t.Fatalf("missing or wrong canonical source: %v", staged)
			}
			if tc.reads {
				if staged[pkgPath] != wantSource {
					t.Errorf("package-relative source does not share the canonical blob: %v", staged)
				}
				args := command.GetArguments()
				tail := []string{"--setup", "setup/P.json", "--json", "--reads-handed", "--reads=reads.json"}
				if !slices.Contains(args, "./"+pkgPath) || slices.Contains(args, pkgPath) ||
					!slices.Contains(command.GetOutputPaths(), "reads.json") ||
					len(args) < len(tail) || !slices.Equal(args[len(args)-len(tail):], tail) {
					t.Errorf("compiler source path or read record is wrong: %v", command)
				}
				if pkgPath != canonical && (slices.Contains(args, canonical) || slices.Contains(args, "./"+canonical)) {
					t.Errorf("compiler was handed the canonical staging path instead of %q", pkgPath)
				}
			} else if _, found := staged[pkgPath]; found || !slices.Contains(command.GetArguments(), canonical) ||
				slices.Contains(command.GetArguments(), "--reads-handed") ||
				slices.Contains(command.GetArguments(), "--reads=reads.json") || slices.Contains(command.GetOutputPaths(), "reads.json") {
				t.Errorf("r25 action changed: %v; staged %v", command, staged)
			}
		})
	}
}

func TestServiceReadRecordRequiresMatchingToolchain(t *testing.T) {
	for _, match := range []bool{true, false} {
		t.Run(fmt.Sprintf("matched=%t", match), func(t *testing.T) {
			c := startCachePolicyCase(t)
			physical, err := filepath.EvalSymlinks(filepath.Dir(filepath.Dir(c.lean)))
			integrityOK(t, err)
			logical := physical
			if !match {
				logical = filepath.Join(t.TempDir(), "foreign-toolchain")
			}
			root := writeCacheTestTree(t, "readToolchain", map[string]string{"P.lean": "def p : Nat := 9385\n"})
			calls := observeNativeRoute(c, nil)
			flags := []string{"LAKE_REMOTE_EXEC_SYSROOT=" + logical, "LAKE_REMOTE_EXEC_LAZY=1", "LAKE_REMOTE_EXEC_SKIP_CACHE=0"}
			out, err := c.run(t, root, true, flags, "build", "+P")
			if err != nil {
				t.Fatalf("a read record must not discard the successful compile: %v\n%s", err, out)
			}
			action := nativeRouteAction(t, calls(), "src/P.lean")
			raw, present := c.fake.CAS.Get(action.output(t, "reads.json"))
			if !present {
				t.Fatal("the worker did not publish a real read record")
			}
			var header struct {
				Sysroot string
				LibDir  string
			}
			integrityOK(t, json.Unmarshal(raw, &header))
			if header.Sysroot != physical || header.LibDir != filepath.Join(physical, "lib", "lean") ||
				(header.Sysroot == logical) != match {
				t.Fatalf("test did not exercise the intended sysroot boundary: worker=%+v Action sysroot=%q", header, logical)
			}
			stem := filepath.Join(root, ".lake/build/lib/lean/P")
			var verdict struct {
				Known *bool
				First []string
			}
			integrityOK(t, json.Unmarshal(integrityRead(t, stem+".reads.json"), &verdict))
			if verdict.Known == nil || *verdict.Known != match {
				t.Fatalf("wrong read verdict for Action sysroot %q: %+v", logical, verdict)
			}
			if !match {
				if len(verdict.First) != 2 || verdict.First[1] != "toolchain" {
					t.Fatalf("foreign record refused for the wrong reason: %+v", verdict)
				}
				integrityAbsent(t, filepath.Join(c.cache, "outputs", "readToolchain"))
			}
			if got := lazyCoreTraceAt(t, root, "P").Remote.Action; got != action.id.String() {
				t.Fatalf("record handling lost service provenance: %q", got)
			}
			integrityAbsent(t, stem+".olean")
			if match {
				return
			}
			archiveBridgeCommand(t, c, root, true, flags, "build", "+P:olean")
			olean := stem + ".olean"
			want := action.output(t, "lib/readToolchain/P.olean")
			if got := digest.NewFromBlob(integrityRead(t, olean)); got != want {
				t.Fatalf("explicit reader did not install the Action's .olean: %s, want %s", got, want)
			}
			for _, corrupt := range []bool{false, true} {
				t.Run(fmt.Sprintf("corrupt-present=%t", corrupt), func(t *testing.T) {
					if corrupt {
						archivePromotionReplace(t, olean, []byte("wrong compiled bytes"))
					}
					before := c.fake.CAS.BlobReads(want)
					compiles := c.compiles.Load()
					sideReads := map[digest.Digest]int{}
					for _, path := range []string{"lib/readToolchain/P.ilean", "ir/readToolchain/P.c"} {
						blob := action.output(t, path)
						sideReads[blob] = c.fake.CAS.BlobReads(blob)
					}
					log := filepath.Join(t.TempDir(), "actions.jsonl")
					out := archiveBridgeCommand(t, c, root, true,
						append(slices.Clone(flags), "LAKE_REMOTE_EXEC_LOG="+log), "build", "+P")
					if row := nativeRouteLog(t, log)["P"]; row.Result != "cached" || c.compiles.Load() != compiles {
						t.Fatalf("foreign toolchain record did not require a repeat Action-cache decision: %+v\n%s", row, out)
					}
					if got := digest.NewFromBlob(integrityRead(t, olean)); got != want {
						t.Fatalf("repeat Action-cache hit lost the verified present output: %s, want %s", got, want)
					}
					if delta := c.fake.CAS.BlobReads(want) - before; (!corrupt && delta != 0) || (corrupt && delta == 0) {
						t.Fatalf("repeat Action performed %d .olean reads; corrupt=%t", delta, corrupt)
					}
					for blob, count := range sideReads {
						if c.fake.CAS.BlobReads(blob) != count {
							t.Fatalf("repeat Action fetched previously absent output %s", blob)
						}
					}
					integrityAbsent(t, stem+".ilean")
					integrityAbsent(t, filepath.Join(root, ".lake/build/ir/P.c"))
					integrityAbsent(t, filepath.Join(c.cache, "outputs", "readToolchain"))
				})
			}
		})
	}
}
