package capture

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	repb "github.com/bazelbuild/remote-apis/build/bazel/remote/execution/v2"
	"github.com/bazelbuild/remote-apis-sdks/go/pkg/digest"
	"github.com/theorem-labs/agent-infra/build-service/build-remote/pkg/fakeremote"
	"google.golang.org/protobuf/proto"
)

type action struct {
	Argv []string `json:"argv"`
	Outputs []string `json:"output_paths"`
	Files []string `json:"files"`
	Dirs []string `json:"input_directories"`
	Inputs map[string]string `json:"input_digests,omitempty"`
	Digests map[string]string `json:"digests,omitempty"`
}

type fixture struct {
	WorkingDirectory string `json:"working_directory"`
	Environment map[string]string `json:"environment"`
	TimeoutSeconds int `json:"timeout_seconds"`
	Usage bool `json:"usage"`
	UsekeyPartFormat int `json:"usekey_part_format"`
	Platform map[string]string `json:"platform"`
	Actions map[string]action `json:"actions"`
}

func require(t *testing.T, err error) {
	t.Helper()
	if err != nil { t.Fatal(err) }
}

func read(t *testing.T, path string) []byte {
	t.Helper()
	b, err := os.ReadFile(path)
	require(t, err)
	return b
}

func stage(t *testing.T, fixtureRoot string, a action) string {
	t.Helper()
	root := t.TempDir()
	for _, d := range a.Dirs { require(t, os.MkdirAll(filepath.Join(root, d), 0755)) }
	for _, f := range a.Files {
		name := filepath.Join(root, f)
		require(t, os.MkdirAll(filepath.Dir(name), 0755))
		require(t, os.WriteFile(name, read(t, filepath.Join(fixtureRoot, f)), 0644))
	}
	return root
}

func run(t *testing.T, root string, argv ...string) {
	t.Helper()
	cmd := exec.CommandContext(t.Context(), argv[0], argv[1:]...)
	cmd.Dir = filepath.Join(root, "w")
	cmd.Env = append(os.Environ(), "LEAN_PATH=lib/neutral")
	out, err := cmd.CombinedOutput()
	if err != nil { t.Fatalf("%q: %v\n%s", argv, err, out) }
}

func TestCaptureRealCompile(t *testing.T) {
	work := os.Getenv("CAPTURE_WORK")
	fixtureRoot := os.Getenv("CAPTURE_FIXTURE")
	localLean := os.Getenv("LEAN_BIN")
	for _, path := range []string{work, fixtureRoot, localLean} {
		if !filepath.IsAbs(path) { t.Fatal("CAPTURE_WORK, CAPTURE_FIXTURE, and LEAN_BIN must be absolute") }
	}
	version, err := exec.CommandContext(t.Context(), localLean, "--githash").Output()
	require(t, err)
	expected := os.Getenv("CAPTURE_COMPILER_COMMIT")
	if len(expected) != 40 || strings.TrimSpace(string(version)) != expected {
		t.Fatalf("paired compiler git hash: got %q, want %q", version, expected)
	}
	var f fixture
	manifest := "actions.json"
	leaf, importer, importPath := "Leaf", "Importer", "w/lib/neutral/Leaf.olean"
	if os.Getenv("CAPTURE_LEGACY") == "1" {
		manifest = "legacy-actions.json"
		leaf, importer, importPath = "Neutral.Leaf", "Neutral.Importer", "w/lib/neutral/Neutral/Leaf.olean"
	}
	require(t, json.Unmarshal(read(t, filepath.Join(fixtureRoot, manifest)), &f))
	if f.WorkingDirectory != "w" || len(f.Environment) != 1 || f.Environment["LEAN_PATH"] != "lib/neutral" ||
		f.TimeoutSeconds != 3600 || !f.Usage || f.UsekeyPartFormat != 6 || len(f.Actions) != 2 {
		t.Fatalf("unexpected neutral fixture profile: %+v", f)
	}
	fake := fakeremote.Start(t)
	socketDir := t.TempDir()
	require(t, os.Chmod(socketDir, 0700)) // Goma refuses group or other access to its session directory.
	socket := "unix://" + filepath.Join(socketDir, "r.sock")
	logDir := filepath.Join(work, manifest+"-proxy")
	require(t, os.Mkdir(logDir, 0755))
	common := []string{"--server_address=" + socket, "--output_dir=" + logDir,
		"--log_dir=" + logDir, "--service_no_auth"}
	env := append(os.Environ(), "RBE_server_address="+socket, "RBE_service="+fake.Addr(),
		"RBE_instance=lean", "RBE_service_no_security=true", "RBE_enable_deps_cache=false",
		"RBE_remote_disabled=false", "RBE_proxy_log_dir="+logDir, "RBE_log_dir="+logDir,
		"GOMA_TMP_DIR="+socketDir)
	bootstrap := filepath.Join(work, "bootstrap")
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		cmd := exec.CommandContext(ctx, bootstrap, append(slices.Clone(common), "--shutdown", "--shutdown_seconds=10")...)
		cmd.Env = env
		out, err := cmd.CombinedOutput()
		require(t, os.WriteFile(filepath.Join(logDir, "bootstrap-stop.log"), out, 0600))
		if err != nil {
			t.Errorf("bootstrap shutdown: %v\n%s", err, out)
		}
	})
	cmd := exec.CommandContext(t.Context(), bootstrap, append(slices.Clone(common), "--re_proxy="+filepath.Join(work, "reproxy"))...)
	cmd.Env = env
	start, err := cmd.CombinedOutput()
	require(t, os.WriteFile(filepath.Join(logDir, "bootstrap-start.log"), start, 0600))
	if err != nil {
		t.Fatalf("bootstrap start: %v\n%s", err, start)
	}
	var platform []string
	for k, v := range f.Platform { platform = append(platform, k+"="+v) }
	slices.Sort(platform)
	var olean []byte
	for _, module := range []string{leaf, importer} {
		a, ok := f.Actions[module]; if !ok { t.Fatal("missing action for "+module) }
		localRoot, wireRoot := stage(t,fixtureRoot,a), stage(t,fixtureRoot,a)
		args := []string{filepath.Join(work,"rewrapper"), "--server_address="+socket, "--exec_root="+wireRoot,
			"--inputs="+strings.Join(append(slices.Clone(a.Files),a.Dirs...),","), "--env_var_allowlist=LEAN_PATH",
			"--exec_strategy=remote", "--exec_timeout=3600s", "--reclient_timeout=15s", "--remote_accept_cache=false",
			"--download_outputs=false", "--platform="+strings.Join(platform,",")}
		var outputs []string
		for _, output := range a.Outputs { outputs = append(outputs,"w/"+output) }
		args = append(args,"--output_files="+strings.Join(outputs,","))
		if module == importer {
			a.Inputs = map[string]string{importPath: digest.NewFromBlob(olean).String()}
			localFile := filepath.Join(localRoot,importPath)
			require(t,os.MkdirAll(filepath.Dir(localFile),0755))
			require(t,os.WriteFile(localFile,olean,0644))
			args=append(args,"--virtual_inputs=path="+importPath+",digest="+digest.NewFromBlob(olean).String())
		}
		localArgv := slices.Clone(a.Argv); localArgv[4] = localLean
		run(t,localRoot,localArgv...)
		checker := exec.CommandContext(t.Context(), "/usr/bin/python3", filepath.Join(work, "check_speed_fixture.py"),
			filepath.Join(fixtureRoot, manifest), module, localRoot)
		if out, err := checker.CombinedOutput(); err != nil {
			t.Fatalf("independent output check for %s: %v\n%s", module, err, out)
		} else {
			t.Log(string(out))
		}
		for _, output := range outputs {
			b:=read(t,filepath.Join(localRoot,output))
			t.Logf("compiled %s %s %s",module,output,digest.NewFromBlob(b))
			if module == leaf && output == importPath { olean = b }
		}
		if len(olean)==0 { t.Fatal("no Leaf.olean bytes") }
		fake.CAS.Put(olean)
		before := fake.Exec.ExecuteCalls()
		run(t,wireRoot,append(append(args,"--"),a.Argv...)...)
		if n:=fake.Exec.ExecuteCalls()-before; n!=1 { t.Fatalf("%s Execute calls = %d",module,n) }
		if _,err:=os.Stat(filepath.Join(wireRoot,importPath)); !errors.Is(err,os.ErrNotExist) {
			t.Fatalf("%s wire stage has unexpected physical Leaf.olean: %v",module,err)
		}
		act:=new(repb.Action)
		d:=fake.Exec.LastRequest().GetActionDigest()
		fetch:=func(d *repb.Digest) []byte {
			b,ok:=fake.CAS.Get(digest.NewFromProtoUnvalidated(d))
			if !ok || fmt.Sprintf("%x/%d",sha256.Sum256(b),len(b)) != digest.NewFromProtoUnvalidated(d).String() { t.Fatalf("missing or wrong bytes for %v",d) }
			return b
		}
		require(t,proto.Unmarshal(fetch(d),act))
		for name, key:=range map[string]*repb.Digest{"action":d,"command":act.CommandDigest,"root":act.InputRootDigest} {
			require(t,os.WriteFile(filepath.Join(work,module+"-"+name+".pb"),fetch(key),0600))
		}
		a.Digests = map[string]string{
			"action": digest.NewFromProtoUnvalidated(d).String(),
			"command": digest.NewFromProtoUnvalidated(act.CommandDigest).String(),
			"input_root": digest.NewFromProtoUnvalidated(act.InputRootDigest).String(),
		}
		f.Actions[module] = a
		t.Logf("stock reclient %s action=%s command=%s input-root=%s",module,digest.NewFromProtoUnvalidated(d),digest.NewFromProtoUnvalidated(act.CommandDigest),digest.NewFromProtoUnvalidated(act.InputRootDigest))
	}
	encoded, err := json.MarshalIndent(f, "", "  ")
	require(t, err)
	require(t, os.WriteFile(filepath.Join(work, manifest), append(encoded, '\n'), 0600))
}
