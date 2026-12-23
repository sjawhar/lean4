package fixtureloopback

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"testing"

	repb "github.com/bazelbuild/remote-apis/build/bazel/remote/execution/v2"
	"github.com/bazelbuild/remote-apis-sdks/go/pkg/digest"
	"google.golang.org/grpc/codes"
)

func shellReaderCommand(c *cachePolicyCase, t *testing.T, root, stdin string, env []string, args ...string) (string, error) {
	t.Helper()
	cmd := exec.CommandContext(t.Context(), c.lake, args...)
	cmd.Dir = root
	cmd.Stdin = strings.NewReader(stdin)
	cmd.Env = append(os.Environ(), "LEAN_SYSROOT="+filepath.Dir(filepath.Dir(c.lean)), "GOMAXPROCS=2",
		"LAKE_REMOTE_EXEC=grpc://"+c.fake.address, "LAKE_REMOTE_EXEC_TOOLCHAIN=sha256:"+strings.Repeat("0", 64),
		"LAKE_REMOTE_EXEC_LAUNCHER="+c.launcher, "LAKE_REMOTE_EXEC_RECLIENT_DIR="+c.tools,
		"LAKE_REMOTE_EXEC_LAZY=1", "LAKE_REMOTE_EXEC_FALLBACK=fail", "LAKE_USAGE_CUTOFF=0",
		"LAKE_ARTIFACT_CACHE=1", "LAKE_RESTORE_ARTIFACTS=1", "LAKE_NO_BUILD_LOCK=0", "LEAN_PATH=", "LEAN_SRC_PATH=")
	cmd.Env = append(cmd.Env, env...)
	out, err := cmd.CombinedOutput()
	return string(out), err
}

func TestLazyReaderStdinAndServerStartup(t *testing.T) {
	f := startLazyReaderFixture(t)
	eagerRoot, eagerEnv := f.checkout(t)
	eagerEnv = append(eagerEnv, "LAKE_REMOTE_EXEC_LAZY=0")
	f.runReader(t, eagerRoot, eagerEnv, f.paths, "build", "+M:elabArts", "+P:elabArts", "+Q:elabArts")
	const editorSource = "module\nimport Q\n/-! The supplied editor header must take precedence. -/\n"
	readerWrite(t, eagerRoot, "Read.lean", editorSource)
	for _, noBuild := range []bool{false, true} {
		t.Run(fmt.Sprintf("setup-stdin/no-build=%t", noBuild), func(t *testing.T) {
			root, env := f.checkout(t)
			readerWrite(t, root, "Read.lean", editorSource)
			args := []string{"-q", "setup-file", "Read.lean", "-"}
			if noBuild {
				args = append(args, "--no-build", "--no-cache")
			}
			const header = `{"isModule":true,"imports":[{"module":"M","isMeta":false,"isExported":false,"importAll":true}]}`
			before, compiles := f.readCounts(), f.compiles.Load()
			out, err := shellReaderCommand(f.cachePolicyCase, t, root, header+"\n", env, args...)
			if err != nil || f.compiles.Load() != compiles {
				t.Fatalf("editor stdin must restore imports without rebuilding: %v\n%s", err, out)
			}
			want := readerPaths("M", readerImportExts)
			f.checkReads(t, before, want)
			f.checkFiles(t, root, want)
			var setup struct{ ImportArts map[string][][]string }
			integrityOK(t, json.Unmarshal([]byte(out), &setup))
			parts := setup.ImportArts["M"]
			if len(setup.ImportArts) != 1 || len(parts) != 2 || len(parts[0]) != 3 || len(parts[1]) != 2 {
				t.Fatalf("wrong import artifacts for the supplied header: %s", out)
			}
			for i, path := range append(slices.Clone(parts[0]), parts[1]...) {
				readerQueryPath(t, root, path, filepath.Join(readerBuildDir, want[i]))
			}
			before = f.readCounts()
			eager, err := shellReaderCommand(f.cachePolicyCase, t, eagerRoot, header+"\n", eagerEnv, args...)
			if err != nil || strings.ReplaceAll(eager, eagerRoot, "<checkout>") != strings.ReplaceAll(out, root, "<checkout>") ||
				f.compiles.Load() != compiles {
				t.Fatalf("eager and lazy editor setup differ: %v\nlazy: %s\neager: %s", err, out, eager)
			}
			f.checkReads(t, before, nil)
		})
	}
	t.Run("setup-module-from-file", func(t *testing.T) {
		root, env := f.checkout(t)
		readerWrite(t, root, "Read.lean", "module\nimport all M\n/-! An editor file using every import part. -/\nexample : readerValue = 2 := rfl\n")
		want := readerPaths("M", readerImportExts)
		out := f.runReader(t, root, env, want, "-q", "setup-file", "Read.lean", "--no-build", "--no-cache")
		var setup struct{ ImportArts map[string][][]string }
		integrityOK(t, json.Unmarshal([]byte(out), &setup))
		parts := setup.ImportArts["M"]
		if len(parts) != 2 || len(parts[0]) != 3 || len(parts[1]) != 2 {
			t.Fatalf("file header did not restore every import part: %s", out)
		}
		for i, path := range append(slices.Clone(parts[0]), parts[1]...) {
			readerQueryPath(t, root, path, filepath.Join(readerBuildDir, want[i]))
		}
	})
	t.Run("env-shell-wrapper", func(t *testing.T) {
		root, env := f.checkout(t)
		readerWrite(t, root, "Read.lean", "module\nimport all M\n/-! A shell wrapper can run the real Lean reader. -/\nexample : readerValue = 2 := rfl\n")
		f.runReader(t, root, env, readerPaths("M", readerImportExts), "env", "sh", "-c", `exec "$1" "$2"`, "reader", f.lean, "Read.lean")
	})
	t.Run("serve", func(t *testing.T) {
		root, env := f.checkout(t)
		prefix := shellReaderToolchain(t, f.cachePolicyCase, true)
		marker := filepath.Join(t.TempDir(), "entered")
		env = append(env, "LAKE_OVERRIDE_LEAN=1", "LEAN_SYSROOT="+prefix, "READER_SERVER_MARKER="+marker, "READER_REAL_LEAN="+f.lean)
		nativeRouteWrite(t, filepath.Join(prefix, "bin", "lean"), `#!/bin/sh
set -eu
if [ "${1:-}" = --server ]; then
  for m in M P Q; do test -s ".lake/build/lib/lean/$m.ilean" || exit 97; done
  printf '%s\n' ready >> "$READER_SERVER_MARKER"
fi
exec "$READER_REAL_LEAN" "$@"
`, 0755)
		out, err := shellReaderCommand(f.cachePolicyCase, t, root, "", append(env, "LAKE_REMOTE_EXEC="), "serve")
		nativeRouteExit(t, out, err, 97)
		integrityAbsent(t, marker)

		before, compiles := f.readCounts(), f.compiles.Load()
		out, err = shellReaderCommand(f.cachePolicyCase, t, root, "", env, "serve")
		nativeRouteExit(t, out, err, 1)
		if !strings.Contains(out, "Watchdog error") || f.compiles.Load() != compiles {
			t.Fatalf("Lake must reach the real watchdog on closed stdin without recompiling:\n%s", out)
		}
		want := []string{"lib/lean/M.ilean", "lib/lean/P.ilean", "lib/lean/Q.ilean"}
		f.checkFiles(t, root, want)
		f.checkReads(t, before, want)
		lock := filepath.Join(root, ".lake", "build.lock")
		integrityOK(t, os.Remove(lock))
		before, executes := f.readCounts(), f.fake.executeCount.Load()
		eager, err := shellReaderCommand(f.cachePolicyCase, t, root, "", append(env, "LAKE_REMOTE_EXEC_LAZY=0"), "serve")
		nativeRouteExit(t, eager, err, 1)
		if eager != out || f.fake.executeCount.Load() != executes {
			t.Fatalf("warm serve changed the watchdog transcript or contacted the worker:\nfirst: %s\nsecond: %s", out, eager)
		}
		f.checkReads(t, before, nil)
		integrityAbsent(t, lock)
		integrityEqual(t, marker, []byte("ready\nready\n"))
	})
}

func shellReaderToolchain(t *testing.T, c *cachePolicyCase, wrapLean bool) string {
	t.Helper()
	root := t.TempDir()
	sysroot := filepath.Dir(filepath.Dir(c.lean))
	for _, sub := range []string{"", "bin"} {
		integrityOK(t, os.MkdirAll(filepath.Join(root, sub), 0755))
		entries, err := os.ReadDir(filepath.Join(sysroot, sub))
		integrityOK(t, err)
		for _, entry := range entries {
			name := entry.Name()
			if (sub == "" && name == "bin") || (sub == "bin" && (name == "lake" || (name == "lean" && wrapLean))) {
				continue
			}
			integrityOK(t, os.Symlink(filepath.Join(sysroot, sub, name), filepath.Join(root, sub, name)))
		}
	}
	lake := filepath.Join(root, "bin", "lake")
	if err := os.Link(c.lake, lake); err != nil {
		integrityOK(t, os.WriteFile(lake, integrityRead(t, c.lake), 0755))
	}
	return root
}

func TestLazyReaderUploadAndCacheCommands(t *testing.T) {
	f := startLazyReaderFixture(t)
	t.Run("upload", func(t *testing.T) {
		root, env := f.checkout(t)
		bin := t.TempDir()
		archive := filepath.Join(t.TempDir(), "uploaded.tar.gz")
		nativeRouteWrite(t, filepath.Join(bin, "gh"), `#!/bin/sh
set -eu
test "$1 $2 $3" = 'release upload fixture-tag'
test -s "$4"
cp "$4" "$READER_UPLOADED_ARCHIVE"
`, 0755)
		f.runReader(t, root, append(env, "PATH="+bin+":"+os.Getenv("PATH"), "READER_UPLOADED_ARCHIVE="+archive), f.paths, "upload", "fixture-tag")
		unpacked, unpackEnv := f.checkout(t)
		f.lakeOK(t, unpacked, false, unpackEnv, "unpack", archive)
		f.checkFiles(t, unpacked, f.paths)
	})

	root, env := f.checkout(t)
	mappings := filepath.Join(t.TempDir(), "outputs.jsonl")
	f.lakeOK(t, root, true, env, "build", "+P", "-o", mappings)
	if len(bytes.Split(bytes.TrimSpace(integrityRead(t, mappings)), []byte("\n"))) < 2 {
		t.Fatal("archive map has no entries")
	}
	for _, test := range []struct {
		name, diagnostic string
		args             []string
	}{
		{"stage", "artifact not found in cache", []string{mappings, "staged"}},
		{"put", "artifact not found in cache", []string{mappings, "--scope=fixture"}},
		{"add", "", []string{mappings}},
		{"push", "", nil},
		{"unstage", "output artifact not found in staging directory", []string{"staged"}},
		{"get", "not-a-configured-service", []string{"--scope=fixture", "--service=not-a-configured-service"}},
		{"put-staged", "artifact not found in cache", []string{"staged", "--scope=fixture", "--rev=deadbeef"}},
	} {
		t.Run(test.name, func(t *testing.T) {
			root, env := f.checkout(t)
			env = append(env, "LAKE_CACHE_KEY=test:test", "LAKE_CACHE_ARTIFACT_ENDPOINT=http://127.0.0.1:1/artifacts",
				"LAKE_CACHE_REVISION_ENDPOINT=http://127.0.0.1:1/revisions")
			switch test.name {
			case "put":
				readerWrite(t, root, ".gitignore", ".lake/\n")
				for _, args := range [][]string{{"init", "-q"}, {"add", "."}, {"-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false", "commit", "-qm", "fixture"}} {
					cmd := exec.CommandContext(t.Context(), "git", args...)
					cmd.Dir = root
					if out, err := cmd.CombinedOutput(); err != nil {
						t.Fatalf("git %v: %v\n%s", args, err, out)
					}
				}
			case "unstage", "put-staged":
				integrityOK(t, os.Mkdir(filepath.Join(root, "staged"), 0755))
				readerWrite(t, root, "staged/outputs.jsonl", string(integrityRead(t, mappings)))
			}
			before, executes := f.readCounts(), f.fake.executeCount.Load()
			out, err := f.lakeRun(t, root, true, env, append([]string{"cache", test.name}, test.args...)...)
			if test.diagnostic != "" {
				nativeRouteExit(t, out, err, 1)
				requireReaderFailure(t, out, err, test.diagnostic)
			} else if err != nil {
				t.Fatalf("cache %s: %v\n%s", test.name, err, out)
			}
			f.checkReads(t, before, nil)
			f.checkFiles(t, root, nil)
			if f.fake.executeCount.Load() != executes {
				t.Fatal("cache command contacted the build worker")
			}
		})
	}
}

func TestLazyUntracedModuleOutputsRemainReadable(t *testing.T) {
	c := startCachePolicyCase(t)
	var refusedM, refusedN atomic.Bool
	calls := observeNativeRoute(c, func(cmd *repb.Command) *repb.ExecuteResponse {
		args := cmd.GetArguments()
		if (moduleAction(args, "src/M.lean") && refusedM.CompareAndSwap(false, true)) ||
			(moduleAction(args, "src/N.lean") && refusedN.CompareAndSwap(false, true)) {
			return sessionReply(codes.InvalidArgument, "fixture refused inline source")
		}
		return nil
	})
	root := writeCacheTestTree(t, "untracedreader", map[string]string{
		"M.lean":    "module\n/-! The by-path retry cannot use a captured usage key. -/\n@[expose] public def m : Nat := 2\n",
		"N.lean":    "module\npublic import M\n/-! A service importer of the untraced producer. -/\n@[expose] public def n : Nat := m + 1\n",
		"Read.lean": "module\nimport all M\nimport all N\n/-! A later reader has no traces to look up. -/\nexample : m = 2 := rfl\nexample : n = 3 := rfl\n",
	})
	readerWrite(t, root, "lakefile.toml", "name = \"untracedreader\"\n[[lean_lib]]\nname = \"M\"\n[[lean_lib]]\nname = \"N\"\n")
	env := []string{"LAKE_USAGE_CUTOFF=1", "LAKE_REMOTE_EXEC_LAZY=1", "LAKE_REMOTE_EXEC_FALLBACK=fail"}
	integrityBuild(t, c, root, env, "+M:elabArts", "+N:elabArts")
	got := shellReaderCompileCalls(calls())
	if len(got) != 4 {
		t.Fatalf("want one refusal and successful retry of each module, got %v", got)
	}
	reads := map[digest.Digest]int{}
	for i, module := range []string{"M", "N"} {
		const lib = "lib/untracedreader/"
		initial, retry := got[2*i], got[2*i+1]
		if !moduleAction(initial.command.GetArguments(), "src/"+module+".lean") ||
			initial.reply.GetStatus().GetCode() != int32(codes.InvalidArgument) || initial.id != retry.id {
			t.Fatalf("want a refusal and a by-path retry of %s, got %v and %v", module, initial, retry)
		}
		retry.output(t, lib+module+".olean")
		if module == "N" {
			nativeRouteInput(t, c, retry, lib+"M.olean", got[1].output(t, lib+"M.olean"))
		}
		stem := filepath.Join(root, readerBuildDir, "lib/lean", module)
		integrityAbsent(t, stem+".trace")
		pack := nativeMigrationPack(t, stem+".usepack", c.fake.CAS.Get)
		if len(pack["k"]) != 0 {
			t.Fatalf("the untraced %s compile published a portable key", module)
		}
		integrityAbsent(t, stem+".usekey")
		integrityAbsent(t, stem+".usebind")
		for _, output := range shellReaderArtifacts(retry) {
			path := output.GetPath()
			key := digest.NewFromProtoUnvalidated(output.GetDigest())
			if path == "usekey.part" || path == "usage.compact" {
				// These worker outputs have fixed Action-relative names, not checkout paths.
				// With no traced key they are neither installed nor published as a key or index.
				data, present := c.fake.CAS.Get(key)
				if !present || digest.NewFromBlob(data) != key {
					t.Fatalf("untraced %s did not produce the named worker-only %s: %s", module, path, key)
				}
				integrityAbsent(t, stem+"."+path)
				reads[key] = c.fake.CAS.BlobReads(key)
				continue
			}
			if got := digest.NewFromBlob(shellReaderOutput(t, root, path, pack)); got != key {
				t.Errorf("untraced output %s = %s, want service digest %s", path, got, key)
			}
			reads[key] = c.fake.CAS.BlobReads(key)
		}
		for _, ext := range readerImportExts {
			integrityStat(t, filepath.Join(root, readerBuildDir, readerOutputPath(module, ext)))
		}
	}
	executes := c.fake.executeCount.Load()
	if out, err := c.run(t, root, true, env, "env", c.lean, "Read.lean"); err != nil {
		t.Fatalf("reading the untraced module: %v\n%s", err, out)
	}
	if c.fake.executeCount.Load() != executes {
		t.Fatal("reading the untraced module contacted the worker")
	}
	for key, before := range reads {
		if c.fake.CAS.BlobReads(key) != before {
			t.Errorf("later reader downloaded %s again", key)
		}
	}
}

func shellReaderOutput(t *testing.T, root, wire string, pack map[string][]byte) []byte {
	t.Helper()
	if wire == "usekey.views" && pack != nil {
		views, ok := pack["w"]
		if !ok {
			t.Fatal("worker returned usekey.views but the usage pack has no views")
		}
		return views
	}
	_, path, _ := strings.Cut(wire, "/")
	_, rel, ok := strings.Cut(path, "/")
	if !ok || rel == "" {
		t.Fatalf("compile output path %q is not a checkout artifact", wire)
	}
	for ext, part := range map[string]string{".usage": "u", ".resolved": "v"} {
		if strings.HasSuffix(rel, ext) {
			return pack[part]
		}
	}
	dir := "lib/lean"
	if strings.HasPrefix(wire, "ir/") {
		dir = "ir"
	}
	return integrityRead(t, filepath.Join(root, readerBuildDir, dir, rel))
}

func TestLazyReaderNativeAliasesAndDrivers(t *testing.T) {
	f := startLazyReaderFixture(t)
	calls := observeNativeRoute(f.cachePolicyCase, nil)
	cc := newNativeRouteCC(t, true)
	for _, facet := range []string{"c.o", "c.o.export", "c.o.noexport", "o", "o.export", "o.noexport", "dynlib", "linkInfoExport", "linkInfoNoExport"} {
		t.Run(facet, func(t *testing.T) {
			root, env := f.checkout(t)
			before, reads, compiles := len(calls()), f.readCounts(), f.compiles.Load()
			out := nativeRouteOK(t, f.cachePolicyCase, root, cc, true, append(env, "LAKE_REMOTE_EXEC_LAZY=1", "LAKE_REMOTE_EXEC_SKIP_CACHE=1"), "-q", "query", "+M:"+facet)
			obj := "M.c.o.export"
			if strings.HasSuffix(facet, "noexport") {
				obj = "M.c.o.noexport"
			}
			wire := "ir/readers/" + obj
			built := calls()[before:]
			action := shellReaderActionWriting(t, built, wire)
			object := action.output(t, wire)
			nativeRouteInput(t, f.cachePolicyCase, action, "ir/readers/M.c", f.outputs["ir/M.c"])
			if f.compiles.Load() != compiles {
				t.Fatal("native reader recompiled a held Lean module")
			}
			if facet == "dynlib" {
				const plugin = "native/readers/module/readers_M.so"
				link := shellReaderActionWriting(t, built, plugin)
				nativeRouteInput(t, f.cachePolicyCase, link, wire, object)
				want := link.output(t, plugin)
				if got := digest.NewFromBlob(integrityRead(t, filepath.Join(root, readerBuildDir, "lib/lean/readers_M.so"))); got != want {
					t.Errorf("requested module plugin = %s, want %s", got, want)
				}
			} else if !strings.HasPrefix(facet, "linkInfo") {
				readerQueryPath(t, root, out, filepath.Join(readerBuildDir, "ir", obj))
				if facet != "o" && facet != "c.o" {
					if got := digest.NewFromBlob(integrityRead(t, filepath.Join(root, readerBuildDir, "ir", obj))); got != object {
						t.Errorf("query returned an object with digest %s, want %s", got, object)
					}
				}
			}
			f.checkReads(t, reads, nil)
			f.checkFiles(t, root, nil)
		})
	}
	if _, llvm := f.outputs["ir/M.bc"]; llvm {
		t.Run("bitcode-object", func(t *testing.T) {
			root, env := f.checkout(t)
			reads, compiles := f.readCounts(), f.compiles.Load()
			nativeRouteOK(t, f.cachePolicyCase, root, cc, true, append(env, "LAKE_REMOTE_EXEC_LAZY=1", "LEAN_CC=clang"), "build", "+M:bc.o")
			f.checkReads(t, reads, []string{"ir/M.bc"})
			f.checkFiles(t, root, []string{"ir/M.bc"})
			if f.compiles.Load() != compiles || integrityStat(t, filepath.Join(root, readerBuildDir, "ir/M.bc.o")).Size() == 0 {
				t.Fatal("bitcode reader did not compile the held bitcode into an object")
			}
		})
	}

	for _, service := range []bool{false, true} {
		t.Run(fmt.Sprintf("driver/service=%t", service), func(t *testing.T) {
			cc := shellReaderDriverCC(t)
			root, env := f.checkout(t)
			env = append(env, "LAKE_REMOTE_EXEC_LAZY=1")
			readerWrite(t, root, "lakefile.toml", `name = "readers"
testDriver = "Driver"
defaultTargets = ["P"]
[[lean_lib]]
name = "M"
[[lean_lib]]
name = "P"
[[lean_lib]]
name = "Q"
[lean_lib.leanOptions]
compiler.postponeCompile = true
[[lean_exe]]
name = "Driver"
`)
			readerWrite(t, root, "Driver.lean", "import P\n/-! A driver that needs the native result of its imports. -/\ndef main : IO Unit := IO.println s!\"native result: {readerRoot}\"\n")
			heldBefore := f.readCounts()
			nativeRouteOK(t, f.cachePolicyCase, root, cc, service, env, "build", "P", "Driver")
			if service {
				f.checkReads(t, heldBefore, nil)
			}
			if integrityStat(t, filepath.Join(root, readerBuildDir, "bin/Driver")).Mode()&0111 == 0 {
				t.Fatal("linked Driver is not executable")
			}
			localCalls := cc.calls(t)
			if !strings.Contains(localCalls, "link\t"+filepath.Join(root, readerBuildDir, "bin/Driver")) {
				t.Fatal("Lake did not link Driver through the fixture compiler")
			}
			reads, executes := f.readCounts(), f.fake.executeCount.Load()
			for _, args := range [][]string{{"exe", "Driver"}, {"exec", "Driver"}, {"test"}} {
				if out := nativeRouteOK(t, f.cachePolicyCase, root, cc, service, env, args...); !strings.Contains(out, "native result: 3") {
					t.Errorf("lake %v did not run the driver:\n%s", args, out)
				}
			}
			bin := t.TempDir()
			nativeRouteWrite(t, filepath.Join(bin, "samply"), `#!/bin/sh
set -eu
test "$1 $2 $3" = 'record --save-only -o'
profile=$4
shift 4
test "$1 $2 $3" = '--rate 123 --'
shift 3
test "$#" = 3
test "$2" = 'an argument with spaces'
test "$3" = '--flag'
case ":$LEAN_PATH:" in
  *":$PWD/.lake/build/lib/lean:"*) ;;
  *) exit 98 ;;
esac
"$@" | gzip > "$profile"
`, 0755)
			profile := filepath.Join(root, "profile.json.gz")
			if out := nativeRouteOK(t, f.cachePolicyCase, root, cc, service,
				append(env, "PATH="+bin+":"+os.Getenv("PATH")), "samply", "--raw", "-o", profile, "Driver",
				"--", "--rate", "123", "--", "an argument with spaces", "--flag"); integrityStat(t, profile).Size() == 0 {
				t.Fatalf("samply did not write a profile:\n%s", out)
			}
			profileContents := exec.CommandContext(t.Context(), "gzip", "-dc", profile)
			body, err := profileContents.Output()
			if err != nil || string(body) != "native result: 3\n" {
				t.Fatalf("samply did not run Driver: %v, %q", err, body)
			}
			nativeRouteOK(t, f.cachePolicyCase, root, cc, service, env, "check-build")
			f.checkReads(t, reads, nil)
			if f.fake.executeCount.Load() != executes || cc.calls(t) != localCalls {
				t.Fatal("the already built executable or check-build reran a compiler or contacted the worker")
			}
			if service {
				f.checkFiles(t, root, nil)
			}

			for _, spec := range []string{"P:default", "P:modules", "P:elabArts", "P:irArts", "P:leanArts", "P:static",
				"P:static.export", "P:shared", "P:extraDep", "Driver:default", "Driver:exe", ":deps", ":transDeps", ":defaultModules", ":extraDep"} {
				before := f.readCounts()
				nativeRouteOK(t, f.cachePolicyCase, root, cc, service, env, "-q", "query", spec)
				f.checkReads(t, before, nil)
				if service {
					f.checkFiles(t, root, nil)
					for _, ext := range []string{"olean", "ilean", "c"} {
						integrityAbsent(t, filepath.Join(root, readerBuildDir, readerOutputPath("Driver", ext)))
					}
				}
			}
		})
	}
}

func TestLazyReaderLocalTargetsAndPackageArchives(t *testing.T) {
	f := startLazyReaderFixture(t)
	for _, facet := range []string{"optCache", "cache", "optBarrel", "barrel", "optRelease", "release"} {
		t.Run(facet, func(t *testing.T) {
			root, env := f.checkout(t)
			reads, executes := f.readCounts(), f.fake.executeCount.Load()
			out, err := f.lakeRun(t, root, true, append(env, "RESERVOIR_API_URL=http://127.0.0.1:1"), "query", ":"+facet)
			if strings.HasPrefix(facet, "opt") {
				if err != nil {
					t.Fatalf("optional archive facet: %v\n%s", err, out)
				}
			} else {
				nativeRouteExit(t, out, err, 1)
			}
			f.checkReads(t, reads, nil)
			f.checkFiles(t, root, nil)
			if f.fake.executeCount.Load() != executes {
				t.Fatal("a package archive facet contacted the build worker")
			}
		})
	}
	t.Run("external-facets", func(t *testing.T) {
		root, env := f.checkout(t)
		readerWrite(t, root, "external.lean", `import Lake
open System Lake DSL
package readers
lean_lib M
lean_lib P
lean_lib Q where
  leanOptions := #[⟨`+"`compiler.postponeCompile"+`, true⟩]
input_file anInput where
  path := "ext.c"
input_dir inputs where
  path := "input"
target ext.o pkg : FilePath := do
  let src ← inputTextFile (pkg.dir / "ext.c")
  buildO (pkg.buildDir / "ir" / "ext.o") src #[] #["-fPIC"] "cc" getLeanTrace
extern_lib libleanext pkg := do
  buildStaticLib (pkg.staticLibDir / nameToStaticLib "leanext") #[← ext.o.fetch]
`)
		readerWrite(t, root, "ext.c", "int lake_reader_external(void) { return 17; }\n")
		reads, compiles := f.readCounts(), f.compiles.Load()
		for _, facet := range []string{"default", "static", "shared", "dynlib"} {
			f.lakeOK(t, root, true, env, "-q", "-f", "external.lean", "query", "libleanext:"+facet)
		}
		path := f.lakeOK(t, root, true, env, "-q", "-f", "external.lean", "query", "anInput:default")
		readerQueryPath(t, root, path, "ext.c")
		out := f.lakeOK(t, root, true, env, "-q", "-f", "external.lean", "--json", "query", "inputs:default")
		var paths []string
		integrityOK(t, json.Unmarshal([]byte(out), &paths))
		if len(paths) != 2 {
			t.Fatalf("input directory query returned %v", paths)
		}
		f.checkReads(t, reads, nil)
		f.checkFiles(t, root, nil)
		if f.compiles.Load() != compiles {
			t.Fatal("local targets recompiled a Lean module")
		}
	})
}

func TestLazyReaderSandboxedAndUnsandboxedExports(t *testing.T) {
	c := startCachePolicyCase(t)
	prefix := shellReaderToolchain(t, c, false)
	c.lake = filepath.Join(prefix, "bin", "lake")
	bwrap, err := filepath.Abs("../tests/fake-bwrap.sh")
	integrityOK(t, err)
	for _, fixture := range []struct {
		name, dir, verdict string
		args, modules      []string
	}{
		{"check", "check-audit", "Lean default kernel accepts the solution", []string{"check"}, []string{"Solution"}},
		{"comparator", "challenge-def-hole", "Your solution is okay!", []string{"comparator", "--config", "config.json"}, []string{"Challenge", "Solution"}},
	} {
		t.Run(fixture.name, func(t *testing.T) {
			for _, sandboxed := range []bool{true, false} {
				t.Run(fmt.Sprintf("sandboxed=%t", sandboxed), func(t *testing.T) {
					var expected string
					for _, lazy := range []string{"0", "1"} {
						root := t.TempDir()
						src := filepath.Join("..", "tests", fixture.dir)
						for _, name := range append([]string{"lakefile.toml"}, fixture.modules...) {
							if name != "lakefile.toml" {
								name += ".lean"
							}
							readerWrite(t, root, name, string(integrityRead(t, filepath.Join(src, name))))
						}
						if fixture.name == "comparator" {
							readerWrite(t, root, "config.json", string(integrityRead(t, filepath.Join(src, "config.json"))))
						}
						env := []string{"LEAN_SYSROOT=" + prefix, "COMPARATOR_BWRAP=" + bwrap, "LAKE_CACHE_DIR=" + t.TempDir(),
							"LAKE_REMOTE_EXEC_LAZY=" + lazy, "LAKE_REMOTE_EXEC_FALLBACK=fail"}
						if out, err := c.run(t, root, false, env, "resolve-deps"); err != nil {
							t.Fatalf("fixture manifest: %v\n%s", err, out)
						}
						integrityBuild(t, c, root, env, fixture.modules...)
						args := slices.Clone(fixture.args)
						if !sandboxed {
							args = append(args, "--inadvisably-no-sandbox")
						}
						reads := map[digest.Digest]int{}
						for _, module := range fixture.modules {
							path := filepath.Join(root, readerBuildDir, "lib/lean", module+".olean")
							var trace struct{ Remote integrityServiceRecord }
							integrityOK(t, json.Unmarshal(integrityRead(t, strings.TrimSuffix(path, ".olean")+".trace"), &trace))
							blob, err := digest.NewFromString(trace.Remote.Outputs["olean"].Digest)
							integrityOK(t, err)
							reads[blob] = c.fake.CAS.BlobReads(blob)
							if lazy == "1" {
								integrityAbsent(t, path)
							}
						}
						compiles := c.compiles.Load()
						out, err := c.run(t, root, true, env, args...)
						if err != nil || !strings.Contains(out, fixture.verdict) || c.compiles.Load() != compiles {
							t.Fatalf("exporter did not accept the fixture without a service compile: %v\n%s", err, out)
						}
						for _, module := range fixture.modules {
							path := filepath.Join(root, readerBuildDir, "lib/lean", module+".olean")
							got := digest.NewFromBlob(integrityRead(t, path))
							if lazy == "1" && sandboxed && !strings.Contains(out, "Built "+module) {
								t.Errorf("sandboxed child should build %s locally:\n%s", module, out)
							}
							if lazy == "1" && !sandboxed {
								if count, ok := reads[got]; !ok || c.fake.CAS.BlobReads(got)-count != 1 {
									t.Errorf("unsandboxed child did not restore %s from service address %s", module, got)
								}
							}
						}
						if sandboxed {
							for key, count := range reads {
								if c.fake.CAS.BlobReads(key) != count {
									t.Errorf("sandboxed child downloaded held output %s", key)
								}
							}
						}
						if normalized := shellReaderCheckerTranscript(out, root); lazy == "0" {
							expected = normalized
						} else if normalized != expected {
							t.Errorf("checker transcript changed:\neager:\n%s\nlazy:\n%s", expected, normalized)
						}
					}
				})
			}
		})
	}
}

func shellReaderCheckerTranscript(out, root string) string {
	var lines []string
	for _, line := range strings.Split(strings.ReplaceAll(out, root, "<checkout>"), "\n") {
		if strings.HasPrefix(line, "WARNING: THIS IS NOT REAL BWRAP") || strings.HasPrefix(line, "lake: remote:") ||
			strings.HasPrefix(line, "Build completed successfully") || line == "Nothing to build." {
			continue
		}
		if status, _, _ := strings.Cut(line, " "); slices.Contains([]string{"✔", "✖", "ℹ", "⚠", "⊘"}, status) {
			continue
		}
		lines = append(lines, line)
	}
	return strings.Join(lines, "\n")
}

func TestLazyPromotionReplacesLocalOutputsAndRetracesUsageKey(t *testing.T) {
	c := startCachePolicyCase(t)
	const pkg = "promotedreaders"
	files := map[string]string{
		"P/A.lean": `import Lean
/-! The ordinary seed enables the declared option; promoted and ordinary reference compiles do not. -/
elab "promotionValue" : term => do
  let enabled := (← Lean.getOptions).getBool (Lean.Name.mkStr (Lean.Name.mkSimple "pp") "universes")
  return Lean.mkNatLit (if enabled then 1 else 2)
def a : Nat := promotionValue
`,
		"P/I.lean": `import P.A
/-! The importer's cutoff key must bind the promoted value of A. -/
elab "reduceA" : term => do
  let value ← Lean.Meta.whnf (Lean.mkConst `+"``a"+`)
  return value
def i : Nat := reduceA
`,
		"P/W.lean": "import P.I\n/-! A second ordinary dependency to promote. -/\ndef w : Nat := i\n",
		"P/M.lean": "import P.I\nimport P.W\n/-! Promotion must use the service outputs throughout the closure. -/\nexample : i = 2 := rfl\nexample : w = 2 := rfl\ndef m : Nat := i + w\n",
	}
	root := writeCacheTestTree(t, pkg, files)
	env := []string{"LAKE_USAGE_CUTOFF=1", "LAKE_REMOTE_EXEC_FALLBACK=fail"}
	withPromotionSeedOption(t, root, func() {
		if out, err := c.run(t, root, false, env, "build", "+P.W:elabArts"); err != nil {
			t.Fatalf("ordinary seed: %v\n%s", err, out)
		}
	})
	key := func(root, stem string, lookup ...nativeMigrationBlobLookup) string {
		t.Helper()
		pack := nativeMigrationPack(t, archivePromotionOutput(root, stem, "usepack"), lookup...)
		var key struct{ Input, Local string }
		integrityOK(t, json.Unmarshal(pack["k"], &key))
		var trace struct{ DepHash, LocalHash string }
		integrityOK(t, json.Unmarshal(integrityRead(t, archivePromotionOutput(root, stem, "trace")), &trace))
		if key.Input == "" || key.Input != trace.DepHash {
			t.Fatalf("P.%s key input %q does not bind its trace %q", stem, key.Input, trace.DepHash)
		}
		if key.Local == "" || key.Local != trace.LocalHash {
			t.Fatalf("P.%s local usage key %q does not bind its trace %q", stem, key.Local, trace.LocalHash)
		}
		return key.Input
	}
	oldKey := key(root, "I")
	oldA := integrityRead(t, archivePromotionOutput(root, "A", "olean"))
	oldI := integrityRead(t, archivePromotionOutput(root, "I", "olean"))
	openA := filepath.Join(t.TempDir(), "open-A.olean")
	ordinaryCache := map[digest.Digest]bool{}
	for _, file := range integrityFiles(t, filepath.Join(c.cache, "artifacts"), ".ilean") {
		ordinaryCache[digest.NewFromBlob(integrityRead(t, file))] = true
	}
	for _, stem := range []string{"A", "I", "W"} {
		if archivePromotionRecord(t, root, stem) != "" {
			t.Fatalf("ordinary seed P.%s already has a service record", stem)
		}
	}
	integrityOK(t, os.Link(archivePromotionOutput(root, "A", "olean"), openA))
	for name, source := range files {
		integrityEqual(t, filepath.Join(root, name), []byte(source))
	}
	calls := observeNativeRoute(c, nil)
	log := filepath.Join(t.TempDir(), "promoted.jsonl")
	integrityBuild(t, c, root, append(env, "LAKE_REMOTE_EXEC_LAZY=1", "LAKE_REMOTE_EXEC_LOG="+log), "+P.M:elabArts")
	got := shellReaderCompileCalls(calls())
	if len(got) != 4 {
		t.Fatalf("want three promotions and one importer action, got %d", len(got))
	}
	rows := nativeRouteLog(t, log)
	actions := make(map[string]nativeRouteCall)
	oleans := make(map[string]digest.Digest)
	for _, stem := range []string{"A", "I", "W", "M"} {
		call := nativeRouteAction(t, got, "src/P/"+stem+".lean")
		actions[stem] = call
		oleans[stem] = call.output(t, "lib/"+pkg+"/P/"+stem+".olean")
		if action := archivePromotionRecord(t, root, stem); action != call.id.String() {
			t.Errorf("P.%s trace action = %q, want %s", stem, action, call.id)
		}
		row := rows["P."+stem]
		if row.Result != "executed" {
			t.Errorf("P.%s did not execute on the service: %+v", stem, row)
		}
		inputBridgeRecord(t, row, call, oleans[stem])
	}
	for stem, imports := range map[string][]string{"I": {"A"}, "W": {"A", "I"}, "M": {"A", "I", "W"}} {
		for _, dep := range imports {
			nativeRouteInput(t, c, actions[stem], "lib/"+pkg+"/P/"+dep+".olean", oleans[dep])
		}
	}
	if oleans["A"] == digest.NewFromBlob(oldA) || oleans["I"] == digest.NewFromBlob(oldI) {
		t.Fatal("the ordinary and service compilers did not produce the required distinct A and I bytes")
	}
	if rows["P.M"].Result != "executed" || key(root, "I", c.fake.CAS.Get) == oldKey {
		t.Fatalf("importer did not execute, or I reused its ordinary input key: %+v", rows)
	}
	// The new service record invalidates the ordinary bytes. Only the archive
	// readers below should bring the promoted outputs back into this checkout.
	for _, stem := range []string{"A", "I", "W", "M"} {
		integrityAbsent(t, archivePromotionOutput(root, stem, "olean"))
	}
	integrityEqual(t, openA, oldA)
	before := c.compiles.Load()
	integrityBuild(t, c, root, append(env, "LAKE_REMOTE_EXEC_LAZY=1"), "+P.A:ltar", "+P.I:ltar", "+P.W:ltar")
	if c.compiles.Load() != before {
		t.Fatal("archiving already promoted modules ran a new compiler action")
	}
	integrityEqual(t, openA, oldA)
	reference := writeCacheTestTree(t, pkg, files)
	referenceCache := t.TempDir()
	if out, err := c.run(t, reference, false, append(env, "LAKE_CACHE_DIR="+referenceCache), "build", "+P.M:elabArts"); err != nil {
		t.Fatalf("ordinary reference: %v\n%s", err, out)
	}
	for _, stem := range []string{"A", "I", "W", "M"} {
		pack := nativeMigrationPack(t, archivePromotionOutput(root, stem, "usepack"), c.fake.CAS.Get)
		refPack := nativeMigrationPack(t, archivePromotionOutput(reference, stem, "usepack"))
		if got := digest.NewFromBlob(integrityRead(t, archivePromotionOutput(reference, stem, "olean"))); got != oleans[stem] {
			t.Errorf("ordinary P.%s olean = %s, want service digest %s", stem, got, oleans[stem])
		}
		trace, data := readNativeMigrationTrace(t, c, strings.TrimSuffix(archivePromotionOutput(root, stem, "trace"), ".trace"), actions[stem])
		var mapping map[string]json.RawMessage
		integrityOK(t, json.Unmarshal(data, &mapping))
		var packFile string
		integrityOK(t, json.Unmarshal(mapping["p"], &packFile))
		nativeMigrationCheckDescr(t, c, archivePromotionOutput(root, stem, "usepack"), packFile)
		for _, legacy := range []string{"u", "v", "k"} {
			if mapping[legacy] != nil {
				t.Errorf("P.%s mapping contains loose cutoff field %q", stem, legacy)
			}
		}
		if trace.Remote.Outputs["olean"].Digest != oleans[stem].String() {
			t.Errorf("P.%s trace does not record the service olean", stem)
		}
		shellReaderUsageIndex(t, c.cache, root, stem, packFile, trace.Remote.Action)
		shellReaderUsageIndex(t, referenceCache, reference, stem, "", "")
		key(root, stem, c.fake.CAS.Get)
		key(reference, stem)
		for _, part := range []string{"k", "u", "v"} {
			a := bytes.ReplaceAll(pack[part], []byte(root), []byte("<checkout>"))
			b := bytes.ReplaceAll(refPack[part], []byte(reference), []byte("<checkout>"))
			if len(a) == 0 || !bytes.Equal(a, b) {
				t.Errorf("P.%s usage pack part %s differs from the ordinary reference", stem, part)
			}
		}
		if !bytes.Equal(pack["w"], refPack["w"]) {
			t.Errorf("P.%s usage pack views differ from the ordinary reference", stem)
		}
		for _, output := range shellReaderArtifacts(actions[stem]) {
			wire := output.GetPath()
			d := digest.NewFromProtoUnvalidated(output.GetDigest())
			ext := strings.TrimPrefix(filepath.Base(wire), stem+".")
			if recorded := trace.Remote.Outputs[ext]; recorded.Digest != d.String() || recorded.Executable != output.GetIsExecutable() {
				t.Errorf("P.%s trace output %s does not match service digest and mode: %+v", stem, wire, recorded)
			}
			switch wire {
			case "usekey.part", "usage.compact", "usekey.views":
				data, present := c.fake.CAS.Get(d)
				if !present || digest.NewFromBlob(data) != d {
					t.Errorf("P.%s missing or corrupt worker-only %s (%s)", stem, wire, d)
				}
				if wire == "usekey.views" && !bytes.Equal(pack["w"], data) {
					t.Errorf("P.%s usage pack views differ from worker output %s", stem, d)
				}
				continue
			}
			if stem == "M" && !strings.HasSuffix(wire, ".usage") && !strings.HasSuffix(wire, ".resolved") {
				dir, ext := "lib/lean", strings.TrimPrefix(filepath.Base(wire), "M")
				if strings.HasPrefix(wire, "ir/") {
					dir = "ir"
				}
				integrityAbsent(t, filepath.Join(root, readerBuildDir, dir, "P/M"+ext))
				continue
			}
			if got := digest.NewFromBlob(shellReaderOutput(t, root, wire, pack)); got != d {
				t.Errorf("P.%s output %s = %s, want promoted digest %s", stem, wire, got, d)
			}
			held := ext == "usage" || ext == "resolved"
			if !held && d != digest.NewFromBlob(nil) && c.fake.CAS.BlobReads(d) == 0 && !(ext == "ilean" && ordinaryCache[d]) {
				t.Errorf("no service retrieval or matching ordinary cache entry for %s (%s)", wire, d)
			}
		}
	}
}

func TestLazyReaderFacetInventory(t *testing.T) {
	c := startCachePolicyCase(t)
	root := writeCacheTestTree(t, "readerinventory", nil)
	readerWrite(t, root, "Inventory.lean", `module
import Lake
meta import Lake
/-! Enumerate the facets registered by Lake, before any workspace adds its own. -/
public def main : IO Unit := do
  let rows := Lake.initFacetConfigs.foldl (init := (#[] : Array String)) fun rows name cfg =>
    rows.push s!"{cfg.kind} {name}"
  for row in rows do
    IO.println row
`)
	out, err := c.run(t, root, false, []string{"PATH=" + filepath.Dir(c.lean) + ":" + os.Getenv("PATH")}, "-q", "env", c.lean, "--run", "Inventory.lean")
	if err != nil {
		t.Fatalf("enumerating built-in facets: %v\n%s", err, out)
	}
	got := strings.Split(strings.TrimSpace(out), "\n")
	slices.Sort(got)
	var want []string
	for _, group := range []struct{ kind, facets string }{
		{"module", "input lean header imports transImports precompileImports importInfo presetup setup depTrace depHash deps leanArts elabArts irArts importArts importAllArts exportInfo metaExportInfo ltar olean olean.server olean.private ilean ir.sig ir c bc c.o c.o.export c.o.noexport bc.o o o.export o.noexport linkInfoExport linkInfoNoExport dynlib"},
		{"package", "deps transDeps defaultModules extraDep optCache cache optBarrel barrel optRelease release"},
		{"lean_lib", "default modules elabArts irArts leanArts static static.export shared extraDep"},
		{"lean_exe", "default exe"},
		{"extern_lib", "default static shared dynlib"},
		{"input_file", "default"},
		{"input_dir", "default"},
	} {
		for _, facet := range strings.Fields(group.facets) {
			want = append(want, group.kind+" "+group.kind+"."+facet)
		}
	}
	slices.Sort(want)
	if !slices.Equal(got, want) {
		t.Errorf("built-in facets changed; classify readers in both directions:\ngot: %s\nwant: %s", got, want)
	}
}

func TestLazyReaderCommandInventoryAndNonReaders(t *testing.T) {
	f := startLazyReaderFixture(t)
	const consumers = "build query exe samply check-build test lint shake comparator check env lean fetch-imports pack upload cache script setup-file exec serve cache:get cache:put cache:push cache:add cache:stage cache:unstage cache:put-staged"
	nonReaders := []struct {
		name string
		code int
		args []string
	}{
		{"new", 0, []string{"new", "fixture", "lib.toml", "--offline"}},
		{"init", 0, []string{"-d", "sample", "init", "fixture", "lib.toml", "--offline"}},
		{"check-test", 1, []string{"check-test"}},
		{"check-lint", 1, []string{"check-lint"}},
		{"clean", 0, []string{"clean"}},
		{"update", 0, []string{"update"}},
		{"unpack", 0, []string{"unpack", "ordinary.tar.gz"}},
		{"scripts", 0, []string{"-f", "script.lean", "scripts"}},
		{"run", 0, []string{"-f", "script.lean", "run", "driver"}},
		{"translate-config", 0, []string{"translate-config", "lean", "translated.lean"}},
		{"query-kind", 0, []string{"query-kind", "+M:olean"}},
		{"upgrade", 0, []string{"upgrade"}},
		{"resolve-deps", 0, []string{"resolve-deps"}},
		{"reservoir-config", 0, []string{"reservoir-config"}},
		{"version-tags", 0, []string{"version-tags"}},
		{"self-check", 0, []string{"self-check"}},
		{"help", 0, []string{"help"}},
		{"cache:clean", 0, []string{"cache", "clean"}},
		{"cache:services", 0, []string{"cache", "services"}},
		{"cache:help", 0, []string{"cache", "help"}},
		{"script:list", 0, []string{"-f", "script.lean", "script", "list"}},
		{"script:run", 0, []string{"-f", "script.lean", "script", "run", "driver"}},
		{"script:doc", 1, []string{"-f", "script.lean", "script", "doc", "driver"}},
		{"script:help", 0, []string{"script", "help"}},
	}
	ordinary, ordinaryEnv := f.checkout(t)
	f.lakeOK(t, ordinary, false, ordinaryEnv, "build", "+M", "+P", "+Q")
	archive := filepath.Join(t.TempDir(), "ordinary.tar.gz")
	f.lakeOK(t, ordinary, false, ordinaryEnv, "pack", archive)
	for _, tc := range nonReaders {
		t.Run(tc.name, func(t *testing.T) {
			root, env := f.checkout(t)
			args := slices.Clone(tc.args)
			switch tc.name {
			case "init":
				integrityOK(t, os.Mkdir(filepath.Join(root, "sample"), 0755))
			case "unpack":
				args[1] = archive
			case "scripts", "run", "script:list", "script:run", "script:doc":
				readerWrite(t, root, "script.lean", `import Lake
open Lake DSL
package readers
lean_lib M
script driver args do
  IO.println s!"script: {args}"
  return 0
`)
			}
			reads, executes := f.readCounts(), f.fake.executeCount.Load()
			out, err := f.lakeRun(t, root, true, env, args...)
			if tc.code != 0 {
				nativeRouteExit(t, out, err, tc.code)
			} else if err != nil {
				t.Fatalf("lake %v: %v\n%s", args, err, out)
			}
			if strings.Contains(out, "unknown command") {
				t.Fatalf("Lake did not dispatch %s:\n%s", tc.name, out)
			}
			f.checkReads(t, reads, nil)
			if f.fake.executeCount.Load() != executes {
				t.Fatal("a non-reader command contacted the build worker")
			}
			if tc.name != "unpack" {
				f.checkFiles(t, root, nil)
			}
		})
	}
	want := strings.Fields(consumers)
	for _, tc := range nonReaders {
		want = append(want, tc.name)
	}
	root, env := f.checkout(t)
	got := []string{"query-kind", "upgrade", "resolve-deps", "setup-file", "exec", "reservoir-config", "version-tags", "self-check", "help", "cache:help", "script:help"}
	for _, help := range []struct {
		args   []string
		prefix string
	}{{[]string{"help"}, ""}, {[]string{"cache", "help"}, "cache:"}, {[]string{"help", "script"}, "script:"}} {
		inCommands := false
		for _, line := range strings.Split(f.lakeOK(t, root, false, env, help.args...), "\n") {
			if line == "COMMANDS:" || line == "STAGING COMMANDS:" {
				inCommands = true
				continue
			}
			words := strings.Fields(line)
			if len(words) == 0 {
				continue
			}
			if !strings.HasPrefix(line, " ") {
				inCommands = false
			}
			if inCommands {
				got = append(got, help.prefix+words[0])
			}
		}
	}
	slices.Sort(got)
	slices.Sort(want)
	if got = slices.Compact(got); !slices.Equal(got, want) {
		t.Errorf("public commands changed; classify readers in both directions:\ngot: %s\nwant: %s", got, want)
	}
}

func TestLazyReaderPackMatchesEagerArchive(t *testing.T) {
	f := startLazyReaderFixture(t)
	eager, eagerEnv := f.checkout(t)
	lazy, lazyEnv := f.checkout(t)
	f.runReader(t, eager, append(eagerEnv, "LAKE_REMOTE_EXEC_LAZY=0"), f.paths, "build", "+M:elabArts", "+P:elabArts", "+Q:elabArts")
	refArchive, lazyArchive := filepath.Join(t.TempDir(), "eager.tar.gz"), filepath.Join(t.TempDir(), "lazy.tar.gz")
	reads, executes := f.readCounts(), f.fake.executeCount.Load()
	f.lakeOK(t, eager, true, append(eagerEnv, "LAKE_REMOTE_EXEC_LAZY=0"), "pack", refArchive)
	f.checkReads(t, reads, nil)
	if f.fake.executeCount.Load() != executes {
		t.Fatal("the eager pack contacted the build worker")
	}
	f.runReader(t, lazy, lazyEnv, f.paths, "pack", lazyArchive)
	snapshot := func(archive string) map[string][]byte {
		t.Helper()
		root := writeCacheTestTree(t, "readers", nil)
		readerWrite(t, root, "lakefile.toml", string(integrityRead(t, filepath.Join(f.seed, "lakefile.toml"))))
		f.lakeOK(t, root, false, []string{"LAKE_CACHE_DIR=" + t.TempDir()}, "unpack", archive)
		contents := map[string][]byte{}
		lib := filepath.Join(root, readerBuildDir, "lib")
		integrityOK(t, filepath.WalkDir(lib, func(path string, entry fs.DirEntry, err error) error {
			if err != nil || entry.IsDir() {
				return err
			}
			rel, err := filepath.Rel(lib, path)
			if err != nil {
				return err
			}
			data := integrityRead(t, path)
			if filepath.Ext(path) == ".trace" {
				for _, from := range []string{f.seed, eager, lazy} {
					data = bytes.ReplaceAll(data, []byte(from), []byte("<checkout>"))
				}
			}
			contents[rel] = data
			return nil
		}))
		if len(contents) == 0 {
			t.Fatal("archive contained no library files")
		}
		return contents
	}
	want, got := snapshot(refArchive), snapshot(lazyArchive)
	if len(want) != len(got) {
		t.Errorf("archive member count differs: eager=%d lazy=%d", len(want), len(got))
	}
	for path, data := range want {
		if actual, ok := got[path]; !ok || !bytes.Equal(actual, data) {
			t.Errorf("archive member %s has different bytes or is missing (present=%t)", path, ok)
		}
	}
}

func shellReaderCompileCalls(calls []nativeRouteCall) []nativeRouteCall {
	return slices.DeleteFunc(calls, func(call nativeRouteCall) bool {
		args := call.command.GetArguments()
		return len(args) < 2 || args[1] != "tools/lean_messages.py"
	})
}

func TestLazyPrecompiledReaderKeepsLeanInputsOnService(t *testing.T) {
	c := startCachePolicyCase(t)
	calls := observeNativeRoute(c, nil)
	cc := newNativeRouteCC(t, false)
	eagerReads := map[digest.Digest]int{}
	for _, lazy := range []string{"0", "1"} {
		t.Run("lazy="+lazy, func(t *testing.T) {
			root := nativeRouteTree(t, "")
			start := len(calls())
			nativeRouteOK(t, c, root, cc, true, []string{"LAKE_CACHE_DIR=" + t.TempDir(),
				"LAKE_REMOTE_EXEC_LAZY=" + lazy, "LAKE_REMOTE_EXEC_SKIP_CACHE=1"}, "build", "Use2", "Nat0:shared")
			got := calls()[start:]
			use := nativeRouteAction(t, got, "src/Use2.lean")
			nat := nativeRouteAction(t, got, "src/Nat0.lean")
			if lazy == "1" {
				lib := shellReaderActionWriting(t, got, nativeRouteLibrary)
				nativeRouteInput(t, c, use, "lib/native/Nat0.olean", nat.output(t, "lib/native/Nat0.olean"))
				nativeRouteInput(t, c, use, nativeRouteLibrary, lib.output(t, nativeRouteLibrary))
			}
			for _, mod := range []string{"Nat0", "Nat0/Tac", "Nat0/Use", "Use2"} {
				producer := nativeRouteAction(t, got, "src/"+mod+".lean")
				producer.output(t, "lib/native/"+mod+".olean")
				for _, output := range shellReaderArtifacts(producer) {
					wire := output.GetPath()
					key := digest.NewFromProtoUnvalidated(output.GetDigest())
					count := c.fake.CAS.BlobReads(key)
					if lazy == "0" {
						eagerReads[key] = count
						data := shellReaderOutput(t, root, wire, nil)
						if digest.NewFromBlob(data) != key {
							t.Errorf("eager output %s does not match %s", wire, key)
						}
						continue
					}
					if count != eagerReads[key] {
						t.Errorf("lazy precompiled build downloaded %s (%s): before=%d after=%d", wire, key, eagerReads[key], count)
					}
					dir := "lib/lean"
					if strings.HasPrefix(wire, "ir/") {
						dir = "ir"
					}
					_, rel, ok := strings.Cut(wire, "/native/")
					if !ok {
						t.Fatalf("unexpected compiled module output %s", wire)
					}
					integrityAbsent(t, filepath.Join(root, readerBuildDir, dir, rel))
				}
			}
		})
	}
}

func TestLazyReaderLintShakeAndPostponedArtifactsMatchEager(t *testing.T) {
	f := startLazyReaderFixture(t)
	eager, eagerEnv := f.checkout(t)
	eagerEnv = append(eagerEnv, "LAKE_REMOTE_EXEC_LAZY=0")
	f.runReader(t, eager, eagerEnv, f.paths, "build", "+M:elabArts", "+P:elabArts", "+Q:elabArts")
	want := append(readerPaths("M", readerImportExts), readerPaths("P", readerImportExts)...)
	for _, args := range [][]string{{"lint", "--builtin-only", "P"}, {"shake", "--force", "--keep-public", "P"}} {
		t.Run(args[0], func(t *testing.T) {
			root, env := f.checkout(t)
			eagerOut := f.lakeOK(t, eager, true, eagerEnv, args...)
			lazyOut := f.runReader(t, root, env, want, args...)
			eagerOut, lazyOut = shellReaderCheckerTranscript(eagerOut, eager), shellReaderCheckerTranscript(lazyOut, root)
			if eagerOut != lazyOut {
				t.Errorf("reader diagnostics differ:\neager:\n%s\nlazy:\n%s", eagerOut, lazyOut)
			}
		})
	}
	t.Run("shake-public-import-suggestion", func(t *testing.T) {
		root, env := f.checkout(t)
		args := []string{"shake", "--force", "P"}
		before, compiles := f.readCounts(), f.compiles.Load()
		lazyOut, err := f.lakeRun(t, root, true, env, args...)
		nativeRouteExit(t, lazyOut, err, 1)
		if !strings.Contains(lazyOut, "remove #[public import M]") || !strings.Contains(lazyOut, "add #[import M]") {
			t.Fatalf("Shake did not report the fixture's redundant public import:\n%s", lazyOut)
		}
		f.checkReads(t, before, want)
		f.checkFiles(t, root, want)
		before = f.readCounts()
		eagerOut, err := f.lakeRun(t, eager, true, eagerEnv, args...)
		nativeRouteExit(t, eagerOut, err, 1)
		f.checkReads(t, before, nil)
		if f.compiles.Load() != compiles || shellReaderCheckerTranscript(eagerOut, eager) != shellReaderCheckerTranscript(lazyOut, root) {
			t.Errorf("Shake recompiled or changed import suggestions:\neager:\n%s\nlazy:\n%s", eagerOut, lazyOut)
		}
	})

	f.lakeOK(t, eager, true, eagerEnv, "build", "+Q:irArts")
	for _, facet := range []string{"leanArts", "irArts"} {
		t.Run(facet, func(t *testing.T) {
			root, env := f.checkout(t)
			f.runReader(t, root, env, readerPaths("Q", []string{"olean", "olean.server", "olean.private"}), "build", "+Q:"+facet)
			for _, ext := range []string{"ir", "ir.sig", "c"} {
				rel := filepath.Join(readerBuildDir, readerOutputPath("Q", ext))
				integrityEqual(t, filepath.Join(root, rel), integrityRead(t, filepath.Join(eager, rel)))
			}
		})
	}
}

func shellReaderArtifacts(call nativeRouteCall) []*repb.OutputFile {
	return slices.DeleteFunc(slices.Clone(call.reply.GetResult().GetOutputFiles()), func(out *repb.OutputFile) bool {
		path := out.GetPath()
		return path == "reads.json" || strings.HasSuffix(path, ".messages") || strings.HasSuffix(path, ".digests.json")
	})
}

func shellReaderUsageIndex(t *testing.T, cache, root, stem, packFile, action string) {
	t.Helper()
	tracePath := archivePromotionOutput(root, stem, "trace")
	var trace struct{ LocalHash string }
	integrityOK(t, json.Unmarshal(integrityRead(t, tracePath), &trace))
	entries, err := filepath.Glob(filepath.Join(cache, "usage-index", "*", trace.LocalHash, "*.json"))
	integrityOK(t, err)
	matches := 0
	for _, path := range entries {
		var item struct {
			Data   struct{ P string }
			Remote nativeMigrationRecord
		}
		integrityOK(t, json.Unmarshal(integrityRead(t, path), &item))
		if item.Remote.Action == action && (packFile == "" || packFile == item.Data.P) {
			nativeMigrationCheckDescr(t, &cachePolicyCase{cache: cache}, archivePromotionOutput(root, stem, "usepack"), item.Data.P)
			matches++
		}
	}
	if trace.LocalHash == "" || matches != 1 || (action == "" && len(entries) != 1) {
		t.Errorf("P.%s usage index has %d current entries out of %d, want one (Action %q)", stem, matches, len(entries), action)
	}
}

func shellReaderActionWriting(t *testing.T, calls []nativeRouteCall, path string) nativeRouteCall {
	t.Helper()
	var result nativeRouteCall
	count := 0
	for _, call := range calls {
		if slices.Contains(call.command.GetOutputPaths(), path) {
			result = call
			count++
		}
	}
	if count != 1 {
		t.Fatalf("saw %d service actions declaring %s as an output, want one", count, path)
	}
	return result
}

func shellReaderDriverCC(t *testing.T) nativeRouteCC {
	t.Helper()
	dir := t.TempDir()
	cc := nativeRouteCC{filepath.Join(dir, "cc"), filepath.Join(dir, "calls")}
	nativeRouteWrite(t, cc.log, "", 0644)
	// Keep Lake's own object files and executable link command, but use the
	// paired shared runtime instead of re-linking r25's static bitcode.
	nativeRouteWrite(t, cc.path, `#!/bin/sh
set -eu
case "$1" in
  -c|-shared) printf '%s\t%s\n' "$1" "$3" >> "$NATIVE_ROUTE_CC_LOG" ;;
  -o)
    case "$3" in
      @*) ;;
      *) exit 96 ;;
    esac
    printf 'link\t%s\n' "$2" >> "$NATIVE_ROUTE_CC_LOG"
    exec /usr/bin/python3 "$(dirname "$0")/link.py" "$2" "${3#@}"
    ;;
esac
exec /usr/bin/cc -g "$@" -L "$LEAN_SYSROOT/lib"
`, 0755)
	nativeRouteWrite(t, filepath.Join(dir, "link.py"), `import os
import shlex
import sys
from pathlib import Path

output, response = sys.argv[1:]
static = {"-lleancpp", "-lLean", "-lStd", "-lInit", "-lleanrt", "-lcadical", "-lLake", "-lLeanExport"}
args = [arg for arg in shlex.split(Path(response).read_text()) if arg not in static]
if not any(Path(arg).name.startswith("Driver.c.o") for arg in args):
    raise RuntimeError("Lake's Driver object is missing from its link response")
lib = Path(os.environ["LEAN_SYSROOT"]) / "lib" / "lean"
cc = "/usr/bin/cc"
os.execv(cc, [cc, "-o", output, *args, f"-L{lib}", "-lleanshared", "-lInit_shared", f"-Wl,-rpath,{lib}"])
`, 0644)
	return cc
}
