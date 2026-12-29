package fixtureloopback

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/bazelbuild/remote-apis-sdks/go/pkg/digest"
	repb "github.com/bazelbuild/remote-apis/build/bazel/remote/execution/v2"
	"google.golang.org/grpc"
)

func TestLazyCacheHitPreservesOrdinaryModuleReuse(t *testing.T) {
	var mu sync.Mutex
	hits := map[digest.Digest]int{}
	c := startCachePolicyCase(t, grpc.UnaryInterceptor(func(ctx context.Context, request any, _ *grpc.UnaryServerInfo, next grpc.UnaryHandler) (any, error) {
		response, err := next(ctx, request)
		if req, ok := request.(*repb.GetActionResultRequest); ok && err == nil {
			mu.Lock()
			hits[digest.NewFromProtoUnvalidated(req.GetActionDigest())]++
			mu.Unlock()
		}
		return response, err
	}))
	calls := observeNativeRoute(c, nil)
	hitCount := func(action digest.Digest) int {
		mu.Lock()
		defer mu.Unlock()
		return hits[action]
	}
	const pkg = "warmmember"
	const source = "def a : Nat := 37\n"
	const dep = "+P.A:elabArts"
	const target = "+P.B:elabArts"
	newTree := func(t *testing.T, a string, postpone bool) string {
		root := writeCacheTestTree(t, pkg, map[string]string{"P/A.lean": a, "P/B.lean": "import P.A\ndef b : Nat := a\n"})
		if postpone {
			config := filepath.Join(root, "lakefile.toml")
			options := []byte("\n[lean_lib.leanOptions]\ncompiler.postponeCompile = true\n")
			integrityOK(t, os.WriteFile(config, append(integrityRead(t, config), options...), 0644))
		}
		return root
	}
	common := []string{
		"LAKE_CONFIG=" + filepath.Join(t.TempDir(), "no-config.toml"), "LAKE_REMOTE_CACHE=",
		"LAKE_ARTIFACT_CACHE=0", "LAKE_RESTORE_ARTIFACTS=0", "LEAN_PATH=", "LEAN_SRC_PATH=",
		"LAKE_REMOTE_EXEC_INSTANCE=lean", "LAKE_REMOTE_EXEC_FALLBACK=fail", "LAKE_REMOTE_EXEC_SKIP_CACHE=0",
	}
	run := func(t *testing.T, root, lazy, timeout, log string, args ...string) string {
		t.Helper()
		env := append(slices.Clone(common), "LAKE_REMOTE_EXEC_TIMEOUT="+timeout, "LAKE_REMOTE_EXEC_LOG="+log)
		if lazy != "" {
			env = append(env, "LAKE_REMOTE_EXEC_LAZY="+lazy)
		}
		out, err := c.run(t, root, lazy != "", env, args...)
		if err != nil {
			t.Fatalf("lake %v: %v\n%s", args, err, out)
		}
		return out
	}
	type artifact struct {
		path, wire string
		key        digest.Digest
		hash       []byte
		executable bool
	}
	seedService := func(t *testing.T, postpone bool, timeout string) (nativeRouteCall, map[string]artifact) {
		t.Helper()
		seed, seedLog := newTree(t, source, postpone), filepath.Join(t.TempDir(), "seed.jsonl")
		before := len(calls())
		run(t, seed, "0", timeout, seedLog, "build", dep)
		producer := nativeRouteAction(t, calls()[before:], "src/P/A.lean")
		seedRow := nativeRouteLog(t, seedLog)["P.A"]
		if seedRow.Result != "executed" || seedRow.Action == nil || *seedRow.Action != producer.id.String() {
			t.Fatalf("seed did not populate the service: %+v", seedRow)
		}
		if postpone {
			inputs, err := archivePromotionInputs(c, producer.action.GetInputRootDigest(), producer.command.GetWorkingDirectory())
			integrityOK(t, err)
			setup, ok := c.fake.CAS.Get(inputs["setup/P/A.json"])
			if !ok {
				t.Fatal("configured worker action did not contain its Lean setup")
			}
			var config struct {
				IsModule bool
				Options  map[string]any
			}
			integrityOK(t, json.Unmarshal(setup, &config))
			if config.IsModule || config.Options["compiler.postponeCompile"] != true {
				t.Fatalf("expected plain source with postponeCompile enabled: %s", setup)
			}
		}
		outputs := map[string]artifact{}
		for ext, logged := range seedRow.Outputs {
			dir, wireDir := "lib/lean", "lib"
			if ext == "c" || ext == "bc" {
				dir, wireDir = "ir", "ir"
			}
			rel := filepath.Join(".lake", "build", dir, "P", "A."+ext)
			wire := wireDir + "/" + pkg + "/P/A." + ext
			key := producer.output(t, wire)
			file := filepath.Join(seed, rel)
			if key.String() != logged || digest.NewFromBlob(integrityRead(t, file)) != key {
				t.Fatalf("seed %s does not match the compiler output %s", file, key)
			}
			hash := integrityRead(t, file+".hash")
			if len(hash) == 0 {
				t.Fatalf("empty seed hash at %s.hash", file)
			}
			for _, output := range producer.reply.GetResult().GetOutputFiles() {
				if output.GetPath() == wire {
					executable := output.GetIsExecutable()
					if (integrityStat(t, file).Mode()&0111 != 0) != executable {
						t.Fatalf("seed %s has a different executable bit from the service", file)
					}
					outputs[ext] = artifact{rel, wire, key, hash, executable}
					break
				}
			}
		}
		for _, ext := range []string{"olean", "ilean", "c"} {
			if _, ok := outputs[ext]; !ok {
				t.Fatalf("service seed has no .%s output", ext)
			}
		}
		return producer, outputs
	}
	seedProducer, seedOutputs := seedService(t, false, "21600")

	for i, name := range []string{"empty", "prior-remote", "changed-bytes", "changed-mode", "stale-input", "malformed-trace", "ordinary", "stale-input-default-timeout", "ordinary-writable-cache", "malformed-remote-record", "plain-source-with-postpone-compile"} {
		t.Run(name, func(t *testing.T) {
			writable := name == "ordinary-writable-cache"
			postpone := name == "plain-source-with-postpone-compile"
			ordinary := name == "ordinary" || writable || postpone
			defaultTimeout := name == "stale-input-default-timeout"
			staleInput := name == "stale-input" || defaultTimeout
			timeout, expectedAction := "21600", seedProducer.id
			outputs := seedOutputs
			if defaultTimeout {
				timeout = ""
				cold, coldOutputs := seedService(t, false, timeout)
				if cold.id == seedProducer.id {
					t.Fatal("default timeout did not populate a distinct service action")
				}
				for ext, o := range outputs {
					if got := coldOutputs[ext].key; got != o.key {
						t.Fatalf("default-timeout seed .%s digest is %s, want %s", ext, got, o.key)
					}
				}
				expectedAction = cold.id
			} else if postpone {
				configured, configuredOutputs := seedService(t, true, timeout)
				if configured.id == seedProducer.id {
					t.Fatal("postponeCompile did not populate a distinct service action")
				}
				expectedAction, outputs = configured.id, configuredOutputs
			}
			root := newTree(t, source, postpone)
			config := filepath.Join(root, "lakefile.toml")
			var originalConfig []byte
			if staleInput {
				originalConfig = integrityRead(t, config)
				integrityOK(t, os.WriteFile(config, append([]byte("moreLeanArgs = [\"-DmaxRecDepth=700\"]\n"), originalConfig...), 0644))
			}
			trace := filepath.Join(root, ".lake/build/lib/lean/P/A.trace")
			switch name {
			case "empty":
				integrityAbsent(t, trace)
			case "prior-remote":
				run(t, root, "0", timeout, filepath.Join(t.TempDir(), "prior.jsonl"), "build", dep)
				fields := archiveBridgeObject(t, trace)
				if len(fields["remote"]) == 0 {
					t.Fatal("missing prior service record")
				}
				// Bypass current-trace replay while preserving the genuine service record.
				fields["depHash"] = json.RawMessage(`"0000000000000000"`)
				data, err := json.Marshal(fields)
				integrityOK(t, err)
				integrityOK(t, os.WriteFile(trace, data, 0644))
			default:
				out := run(t, root, "", "", "", "build", "-v", target)
				if got := warmMemberCompiles(out, c.lean, root); got != [2]int{1, 1} {
					t.Fatalf("ordinary seed compiled (P.A, P.B) %v, want (1, 1)\n%s", got, out)
				}
				if fields := archiveBridgeObject(t, trace); len(fields["remote"]) != 0 || len(fields["fromArchive"]) != 0 {
					t.Fatalf("expected ordinary provenance, got %s", integrityRead(t, trace))
				}
			}
			ilean := filepath.Join(root, outputs["ilean"].path)
			if staleInput {
				integrityOK(t, os.WriteFile(config, originalConfig, 0644))
			}
			switch name {
			case "changed-bytes":
				integrityOK(t, os.WriteFile(ilean, append(integrityRead(t, ilean), 0), 0644))
			case "changed-mode":
				integrityOK(t, os.Chmod(ilean, integrityStat(t, ilean).Mode().Perm()^0111))
			case "malformed-trace":
				nativeRouteWrite(t, trace, `{"depHash":`, 0644)
			case "malformed-remote-record":
				fields := archiveBridgeObject(t, trace)
				fields["remote"] = json.RawMessage("false")
				data, err := json.Marshal(fields)
				integrityOK(t, err)
				integrityOK(t, os.WriteFile(trace, data, 0644))
			}
			resident := map[string]os.FileInfo{}
			reads := map[string]int{}
			for ext, o := range outputs {
				path := filepath.Join(root, o.path)
				reads[ext] = c.fake.CAS.BlobReads(o.key)
				if name == "empty" {
					integrityAbsent(t, path)
					integrityAbsent(t, path+".hash")
					continue
				}
				fd, err := os.Open(path)
				integrityOK(t, err)
				// Keep the old inode live so replacing a matching file cannot look like retention.
				defer fd.Close()
				info, err := fd.Stat()
				integrityOK(t, err)
				if digest.NewFromBlob(integrityRead(t, path)) == o.key && (info.Mode()&0111 != 0) == o.executable {
					integrityEqual(t, path+".hash", o.hash)
					resident[ext] = info
				}
			}
			if (ordinary || name == "prior-remote" || name == "malformed-trace" || name == "malformed-remote-record" || staleInput) &&
				len(resident) != len(outputs) ||
				(name == "changed-bytes" || name == "changed-mode") && (resident["ilean"] != nil || len(resident) != len(outputs)-1) {
				t.Fatalf("could not establish %s precondition: %d matching outputs of %d", name, len(resident), len(outputs))
			}

			beforeWorker, beforeHit := len(calls()), hitCount(expectedAction)
			log := filepath.Join(t.TempDir(), "lazy.jsonl")
			edit := func(n int) {
				nativeRouteWrite(t, filepath.Join(root, "P/B.lean"), fmt.Sprintf("import P.A\ndef b : Nat := a + %d\nexample : b = %d := rfl\n", n, 37+n), 0644)
			}
			edit(100 + i)
			run(t, root, "1", timeout, log, "build", target)
			rows := nativeRouteLog(t, log)
			if row := rows["P.A"]; row.Result != "cached" || row.Action == nil || *row.Action != expectedAction.String() ||
				row.ExitCode == nil || *row.ExitCode != 0 || hitCount(expectedAction) <= beforeHit {
				t.Fatalf("expected a successful native cache hit for P.A action %s, got %+v", expectedAction, row)
			}
			events := calls()[beforeWorker:]
			for _, event := range events {
				if moduleAction(event.command.GetArguments(), "src/P/A.lean") {
					t.Fatalf("P.A also executed on the worker: %s", event.id)
				}
			}
			importer := nativeRouteAction(t, events, "src/P/B.lean")
			if row := rows["P.B"]; row.Result != "executed" || row.Action == nil || *row.Action != importer.id.String() {
				t.Fatalf("P.B did not execute its edited target: %+v", row)
			}
			nativeRouteInput(t, c, importer, outputs["olean"].wire, outputs["olean"].key)
			importer.output(t, "lib/"+pkg+"/P/B.olean")

			for ext, o := range outputs {
				path := filepath.Join(root, o.path)
				downloads := c.fake.CAS.BlobReads(o.key) - reads[ext]
				if name == "empty" || defaultTimeout {
					integrityAbsent(t, path)
					integrityAbsent(t, path+".hash")
					if name == "empty" {
						importerPath := filepath.Join(root, strings.Replace(o.path, "/P/A.", "/P/B.", 1))
						integrityAbsent(t, importerPath)
						integrityAbsent(t, importerPath+".hash")
					}
					if downloads != 0 {
						t.Errorf("%s fetched P.A.%s %d times", name, ext, downloads)
					}
					continue
				}
				info, err := os.Lstat(path)
				if before := resident[ext]; before != nil {
					if err != nil || !os.SameFile(before, info) || before.Mode() != info.Mode() || downloads != 0 {
						t.Errorf("cache hit did not retain matching P.A.%s with its file mode and without a download: %v, %d reads", ext, err, downloads)
					}
				} else if os.IsNotExist(err) {
					integrityAbsent(t, path+".hash")
					continue
				}
				if err == nil {
					if digest.NewFromBlob(integrityRead(t, path)) != o.key || (info.Mode()&0111 != 0) != o.executable {
						t.Errorf("cache hit left a stale occupant at %s", path)
					}
					if hash, err := os.ReadFile(path + ".hash"); err != nil || !bytes.Equal(hash, o.hash) {
						t.Errorf("cache hit left an incorrect hash for %s: %q (%v)", path, hash, err)
					}
				} else if !os.IsNotExist(err) {
					t.Fatal(err)
				}
			}
			if name == "empty" {
				return
			}
			if name == "ordinary" && !t.Failed() {
				warmMemberSidecarReplay(t, c, root, dep, ilean, common)
			}
			edit(200 + i)
			var out string
			if writable && !t.Failed() {
				out = warmMemberWritableCache(t, c, root, target, ilean, outputs["ilean"].hash, common)
			} else {
				out = run(t, root, "", "", "", "build", "-v", target)
			}
			wantA := 1
			if ordinary {
				wantA = 0
			}
			got := warmMemberCompiles(out, c.lean, root)
			t.Logf("local compiler invocations: P.A=%d P.B=%d", got[0], got[1])
			if got != [2]int{wantA, 1} {
				t.Errorf("ordinary edit compiled (P.A, P.B) %v, want (%d, 1)\n%s", got, wantA, out)
			}
			if postpone {
				o := outputs["c"]
				path := filepath.Join(root, o.path)
				info, err := os.Lstat(path)
				integrityOK(t, err)
				if !os.SameFile(resident["c"], info) || resident["c"].Mode() != info.Mode() {
					t.Errorf("ordinary edit replaced the retained C file or changed its mode")
				}
				if got := digest.NewFromBlob(integrityRead(t, path)); got != o.key {
					t.Errorf("ordinary edit changed the retained C digest to %s, want %s", got, o.key)
				}
				integrityEqual(t, path+".hash", o.hash)
			}
			if staleInput {
				for _, o := range outputs {
					path := filepath.Join(root, o.path)
					if got := digest.NewFromBlob(integrityRead(t, path)); got != o.key {
						t.Errorf("local rebuild of %s has digest %s, want %s", path, got, o.key)
					}
					info, err := os.Lstat(path)
					integrityOK(t, err)
					if mode := info.Mode(); !mode.IsRegular() || (mode&0111 != 0) != o.executable {
						t.Errorf("local rebuild of %s has mode %v, want a regular file with executable=%t", path, mode, o.executable)
					}
					sidecar, err := os.Lstat(path + ".hash")
					integrityOK(t, err)
					if !sidecar.Mode().IsRegular() {
						t.Errorf("local rebuild of %s did not leave a regular hash sidecar", path)
					}
					integrityEqual(t, path+".hash", o.hash)
				}
			}
			nativeRouteWrite(t, filepath.Join(root, "Reader.lean"), fmt.Sprintf("import P.B\nexample : b = %d := rfl\n", 237+i), 0644)
			run(t, root, "", "", "", "env", c.lean, "Reader.lean")
		})
	}
}

func warmMemberWritableCache(t *testing.T, c *cachePolicyCase, root, target, ilean string, hash []byte, common []string) string {
	t.Helper()
	payload := integrityRead(t, ilean)
	sidecar := ilean + ".hash"
	integrityEqual(t, sidecar, hash)
	integrityOK(t, os.Chmod(sidecar, 0444))
	originalStamp := integrityStat(t, sidecar).ModTime()
	integrityOK(t, os.Chtimes(sidecar, originalStamp, originalStamp.Add(-time.Hour)))
	wantStamp := integrityStat(t, sidecar).ModTime()
	if wantStamp.Equal(originalStamp) {
		t.Fatalf("could not vary the modification time of %s", sidecar)
	}
	if os.Geteuid() == 0 {
		t.Log("running as root: checking cache publication and sidecar integrity without the permission denial control")
	} else {
		fd, err := os.OpenFile(sidecar, os.O_WRONLY, 0)
		if err == nil {
			integrityOK(t, fd.Close())
			t.Fatalf("0444 sidecar %s still permits writes", sidecar)
		}
		if !os.IsPermission(err) {
			t.Fatalf("expected a permission denial opening %s for writing: %v", sidecar, err)
		}
	}

	cache := t.TempDir()
	entry := filepath.Join(cache, "artifacts", strings.TrimSpace(string(hash))+".ilean")
	integrityAbsent(t, entry)
	env := append(slices.Clone(common), "LAKE_REMOTE_EXEC_TIMEOUT=", "LAKE_REMOTE_EXEC_LOG=",
		"LAKE_ARTIFACT_CACHE=1", "LAKE_CACHE_DIR="+cache)
	out, err := c.run(t, root, false, env, "build", "-v", target)
	if err != nil {
		t.Fatalf("ordinary edit with writable cache: %v\n%s", err, out)
	}
	integrityEqual(t, ilean, payload)
	integrityEqual(t, sidecar, hash)
	info, err := os.Lstat(sidecar)
	integrityOK(t, err)
	if !info.Mode().IsRegular() || info.Mode().Perm() != 0444 {
		t.Errorf("cached dependency changed sidecar mode at %s: got %v, want regular 0444", sidecar, info.Mode())
	}
	if got := info.ModTime(); !got.Equal(wantStamp) {
		t.Errorf("cached dependency rewrote %s: mtime %v, want %v", sidecar, got, wantStamp)
	}
	integrityEqual(t, entry, payload)
	return out
}

func warmMemberSidecarReplay(t *testing.T, c *cachePolicyCase, root, dep, payload string, common []string) {
	t.Helper()
	env := append(slices.Clone(common), "LAKE_REMOTE_EXEC_TIMEOUT=", "LAKE_REMOTE_EXEC_LOG=")
	hash := payload + ".hash"
	for _, probe := range []struct {
		name   string
		link   func(string, string) error
		rehash bool
	}{
		{"symlink-rehash", os.Symlink, true},
		{"hardlink-default-trust", os.Link, false},
	} {
		t.Run(probe.name, func(t *testing.T) {
			args := []string{"build", "--no-build", "-v", dep}
			out, err := c.run(t, root, false, env, args...)
			if err != nil || warmMemberCompiles(out, c.lean, root) != [2]int{} {
				t.Fatalf("intact dependency did not replay under --no-build: %v\n%s", err, out)
			}
			body, original := integrityRead(t, payload), integrityRead(t, hash)
			info, err := os.Lstat(hash)
			integrityOK(t, err)
			if !info.Mode().IsRegular() || len(original) == 0 || bytes.Equal(body, original) {
				t.Fatalf("expected a genuine, regular hash sidecar at %s", hash)
			}
			backup := hash + ".fixture-original"
			integrityAbsent(t, backup)
			integrityOK(t, os.Rename(hash, backup))
			defer func() {
				integrityOK(t, os.Rename(backup, hash))
				integrityEqual(t, hash, original)
			}()
			integrityOK(t, probe.link(payload, hash))
			alias, err := os.Lstat(hash)
			integrityOK(t, err)
			if probe.rehash {
				args = append(args[:len(args)-1], "--rehash", dep)
			}
			out, err = c.run(t, root, false, env, args...)
			integrityEqual(t, payload, body)
			if current, statErr := os.Lstat(hash); statErr != nil || !os.SameFile(alias, current) {
				t.Errorf("--no-build changed the aliased sidecar %s: %v", hash, statErr)
			}
			nativeRouteExit(t, out, err, 3)
			if !strings.Contains(out, "target is out-of-date and needs to be rebuilt") ||
				warmMemberCompiles(out, c.lean, root) != [2]int{} {
				t.Fatalf("expected out-of-date dependency with no compiler invocation:\n%s", out)
			}
		})
	}
}

// Lake can print the original compiler command under a Replayed job.
func warmMemberCompiles(out, lean, root string) [2]int {
	var counts [2]int
	var built string
	for _, line := range strings.Split(out, "\n") {
		fields := strings.Fields(line)
		if len(fields) >= 4 && strings.HasPrefix(fields[1], "[") && strings.HasSuffix(fields[1], "]") {
			built = ""
			if fields[2] == "Built" {
				built = fields[3]
			}
		}
		if len(fields) < 7 || fields[0] != "trace:" || fields[1] != ".>" || fields[3] != lean {
			continue
		}
		args := fields[4:]
		for idx, mod := range []string{"A", "B"} {
			source := slices.Index(args, filepath.Join(root, "P", mod+".lean"))
			if built == "P."+mod && source >= 0 && source+2 < len(args) && args[source+1] == "-o" &&
				args[source+2] == filepath.Join(root, ".lake/build/lib/lean/P", mod+".olean") {
				counts[idx]++
			}
		}
	}
	return counts
}
