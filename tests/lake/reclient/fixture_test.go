package fixtureloopback

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/bazelbuild/remote-apis-sdks/go/pkg/digest"
	repb "github.com/bazelbuild/remote-apis/build/bazel/remote/execution/v2"
	"google.golang.org/protobuf/proto"
)

func TestStockFixture(t *testing.T) {
	fixtureDir := os.Getenv("FIXTURE")
	driver := os.Getenv("LAKE_TEST_TRANSPORT_DRIVER")
	lean := os.Getenv("LEAN_BIN")
	tools := os.Getenv("RECLIENT_BIN")
	if fixtureDir == "" || driver == "" || lean == "" || tools == "" {
		t.Fatal("set FIXTURE, LAKE_TEST_TRANSPORT_DRIVER, LEAN_BIN and RECLIENT_BIN")
	}
	var fixture struct {
		Actions map[string]struct {
			Digests map[string]string `json:"digests"`
			Inputs  map[string]string `json:"input_digests"`
		} `json:"actions"`
	}
	data, err := os.ReadFile(filepath.Join(fixtureDir, "actions.json"))
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(data, &fixture); err != nil {
		t.Fatal(err)
	}
	fake := startRecorder(t, "lean")
	tmp := t.TempDir()
	t.Logf("logs: %s", tmp)
	leaf := filepath.Join(tmp, "Leaf.olean")
	compile := exec.Command(lean, "src/Leaf.lean", "-o", leaf, "--setup", "setup/Leaf.json")
	compile.Dir = filepath.Join(fixtureDir, "w")
	compile.Env = append(os.Environ(), "LEAN_PATH=")
	if out, err := compile.CombinedOutput(); err != nil {
		t.Fatalf("compile fixture Leaf bytes: %s: %s", err, out)
	}
	bytes, err := os.ReadFile(leaf)
	if err != nil {
		t.Fatal(err)
	}
	leafDigest := fake.CAS.Put(bytes)
	if got, want := leafDigest.String(), fixture.Actions["Importer"].Inputs["w/lib/neutral/Leaf.olean"]; got != want {
		t.Fatalf("fixture Leaf bytes: got %s, want %s", got, want)
	}
	type digests struct{ action, command, root string }
	seen := make(chan digests, 7)
	mutantBytes := append([]byte(nil), bytes...)
	mutantBytes[len(mutantBytes)-1] ^= 1
	mutant := fake.CAS.Put(mutantBytes)
	other := fake.CAS.Put([]byte("another fixture output"))
	reads := func() int { return fake.CAS.BlobReads(leafDigest) + fake.CAS.BlobReads(other) }
	var checkedLarge atomic.Bool
	fake.handler = func(req *repb.ExecuteRequest) (*repb.ExecuteResponse, error) {
		count := fake.executeCount.Load()
		wantReads := 0
		if count == 7 {
			wantReads = 1
		}
		if count <= 7 && reads() != wantReads {
			t.Errorf("before Execute %d: got %d blob reads, want %d", count, reads(), wantReads)
		}
		d := req.GetActionDigest()
		b, ok := fake.CAS.Get(digest.NewFromProtoUnvalidated(d))
		action := new(repb.Action)
		if !ok || proto.Unmarshal(b, action) != nil {
			t.Error("missing action blob")
			return nil, nil
		}
		b, ok = fake.CAS.Get(digest.NewFromProtoUnvalidated(action.GetCommandDigest()))
		command := new(repb.Command)
		if !ok || proto.Unmarshal(b, command) != nil {
			t.Error("missing command blob")
			return nil, nil
		}
		if len(command.Arguments) == 1 && command.Arguments[0] == "/bin/true" {
			node := digest.NewFromProtoUnvalidated(action.GetInputRootDigest())
			for _, part := range []string{"w", "lib", "neutral"} {
				data, ok := fake.CAS.Get(node)
				dir := new(repb.Directory)
				if !ok || proto.Unmarshal(data, dir) != nil || len(dir.Directories) != 1 || dir.Directories[0].Name != part {
					t.Errorf("missing large fixture directory %s", part)
					return &repb.ExecuteResponse{}, nil
				}
				node = digest.NewFromProtoUnvalidated(dir.Directories[0].GetDigest())
			}
			data, ok := fake.CAS.Get(node)
			dir := new(repb.Directory)
			if !ok || proto.Unmarshal(data, dir) != nil || len(dir.Files) != 34238 {
				t.Errorf("large fixture has %d files, want 34238", len(dir.Files))
			} else {
				checkedLarge.Store(true)
			}
			return &repb.ExecuteResponse{Result: &repb.ActionResult{}}, nil
		}
		seen <- digests{digest.NewFromProtoUnvalidated(d).String(), digest.NewFromProtoUnvalidated(action.GetCommandDigest()).String(), digest.NewFromProtoUnvalidated(action.GetInputRootDigest()).String()}
		var outputs []*repb.OutputFile
		for _, path := range command.GetOutputPaths() {
			switch {
			case strings.HasSuffix(path, ".olean"):
				outputs = append(outputs, &repb.OutputFile{Path: path, Digest: leafDigest.ToProto()})
			case strings.HasSuffix(path, ".ilean"):
				outputs = append(outputs, &repb.OutputFile{Path: path, Digest: other.ToProto()})
			}
		}
		return &repb.ExecuteResponse{Result: &repb.ActionResult{OutputFiles: outputs}}, nil
	}
	cmd := exec.CommandContext(t.Context(), driver, "grpc://"+fake.address, tools, fixtureDir, tmp, mutant.String())
	cmd.Env = append(os.Environ(), "GOMAXPROCS=4")
	out, err := cmd.CombinedOutput()
	t.Logf("%s", out)
	if err != nil {
		t.Fatal(err)
	}
	if !checkedLarge.Load() {
		t.Fatal("the large action did not reach Execute")
	}
	staged := map[string]string{}
	for _, line := range strings.Split(string(out), "\n") {
		launch, root, ok := strings.Cut(line, " (exec_root=")
		if !ok {
			continue
		}
		_, target, ok := strings.Cut(launch, " for ")
		if ok {
			staged[strings.TrimSpace(target)] = filepath.Base(strings.TrimSuffix(root, ")"))
		}
	}
	if staged["Leaf"] == "" || staged["Leaf source"] == "" || staged["Leaf"] == staged["Leaf source"] {
		t.Fatalf("editing the same source did not produce a distinct content-named root: %v", staged)
	}
	close(seen)
	cases := []struct {
		name, mutant string
		wrong        string
	}{
		{"Leaf", "", ""}, {"Leaf", "source", "Action,input root"},
		{"Importer", "digest", "Action,input root"}, {"Importer", "flag", "Action,Command"},
		{"Importer", "setup", "Action,input root"}, {"Importer", "", ""},
		{"Leaf", "eager", ""},
	}
	if len(seen) != len(cases) {
		t.Fatalf("Execute count %d; want %d", len(seen), len(cases))
	}
	for _, c := range cases {
		got := <-seen
		want := fixture.Actions[c.name].Digests
		wrong := []string{}
		if got.action != want["action"] {
			wrong = append(wrong, "Action")
		}
		if got.command != want["command"] {
			wrong = append(wrong, "Command")
		}
		if got.root != want["input_root"] {
			wrong = append(wrong, "input root")
		}
		t.Logf("%s (%s): action=%s command=%s root=%s mismatches=%v", c.name, c.mutant, got.action, got.command, got.root, wrong)
		if strings.Join(wrong, ",") != c.wrong {
			t.Errorf("got mismatch %v, want %q", wrong, c.wrong)
		}
	}
}

func TestReclientActionLog(t *testing.T) {
	driver := os.Getenv("LAKE_TEST_LOG_DRIVER")
	if driver == "" {
		t.Fatal("set LAKE_TEST_LOG_DRIVER")
	}
	if out, err := exec.CommandContext(t.Context(), driver).CombinedOutput(); err != nil {
		t.Fatalf("parse stock rewrapper action logs: %v\n%s", err, out)
	}
}
