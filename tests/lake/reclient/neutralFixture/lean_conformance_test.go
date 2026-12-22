package conformance_test

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"testing/fstest"
	"time"

	repb "github.com/bazelbuild/remote-apis/build/bazel/remote/execution/v2"
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/types/known/durationpb"
)

type leanFixture struct {
	WorkingDirectory string                `json:"working_directory"`
	Environment      map[string]string     `json:"environment"`
	Platform         map[string]string     `json:"platform"`
	TimeoutSeconds   int64                 `json:"timeout_seconds"`
	Actions          map[string]leanAction `json:"actions"`
}

type leanAction struct {
	Argv             []string          `json:"argv"`
	OutputPaths      []string          `json:"output_paths"`
	Files            []string          `json:"files"`
	InputDirectories []string          `json:"input_directories"`
	InputDigests     map[string]string `json:"input_digests"`
	Digests          struct {
		Action    string `json:"action"`
		Command   string `json:"command"`
		InputRoot string `json:"input_root"`
	} `json:"digests"`
}

func TestNeutralLeanDigests(t *testing.T) {
	for _, test := range []struct {
		name, dir, manifest string
		modules             [2]string
	}{
		{"routing", "routing", "actions.json", [2]string{"Leaf", "Importer"}},
		{"compile", "compile", "actions.json", [2]string{"Leaf", "Importer"}},
		{"compile-legacy", "compile", "legacy-actions.json", [2]string{"Neutral.Leaf", "Neutral.Importer"}},
		{"format6", "format6", "actions.json", [2]string{"Leaf", "Importer"}},
		{"format6-legacy", "format6", "legacy-actions.json", [2]string{"Neutral.Leaf", "Neutral.Importer"}},
	} {
		t.Run(test.name, func(t *testing.T) {
			dir := filepath.Join("testdata", test.dir)
			if test.dir == "format6" {
				dir = os.Getenv("V28_PARITY_ROOT")
				if !filepath.IsAbs(dir) {
					t.Fatal("V28_PARITY_ROOT must be an absolute fixture directory")
				}
			}
			root := os.DirFS(dir)
			data, err := fs.ReadFile(root, test.manifest)
			if err != nil {
				t.Fatal(err)
			}
			var fixture leanFixture
			if err := json.Unmarshal(data, &fixture); err != nil {
				t.Fatal(err)
			}
			for _, module := range test.modules {
				t.Run(module, func(t *testing.T) {
					action, ok := fixture.Actions[module]
					if !ok {
						t.Fatalf("module missing from %s", test.manifest)
					}
					checkLeanDigests(t, root, fixture, action)
					if test.name == "routing" && module == "Leaf" {
						t.Run("source-byte-change", func(t *testing.T) {
							const source = "w/src/Leaf.lean"
							data, err := fs.ReadFile(root, source)
							if err != nil {
								t.Fatal(err)
							}
							if !bytes.HasSuffix(data, []byte("9385\n")) {
								t.Fatal("routing Leaf source does not end in 9385")
							}
							data[len(data)-2] = '6'
							action.Digests.Action = "f8a4158d03b7ab39ea747611c956811e5669dd1f4dcbb158481a844d223fd09c/298"
							action.Digests.InputRoot = "1899fe40e910d224c6f08c8f390dcdae08d5efe84797cd8fb82269d14b5a6110/76"
							// Remote Bazel can present inputs with executable host permissions.
							checkLeanDigests(t, fstest.MapFS{source: {Data: data, Mode: 0555}}, fixture, action)
						})
					}
				})
			}
		})
	}
}

func checkLeanDigests(t *testing.T, root fs.FS, fixture leanFixture, action leanAction) {
	t.Helper()
	platform := &repb.Platform{}
	for key, value := range fixture.Platform {
		platform.Properties = append(platform.Properties, &repb.Platform_Property{Name: key, Value: value})
	}
	slices.SortFunc(platform.Properties, func(a, b *repb.Platform_Property) int { return strings.Compare(a.Name, b.Name) })
	cmd := &repb.Command{
		Arguments:        action.Argv,
		WorkingDirectory: fixture.WorkingDirectory,
		OutputPaths:      slices.Clone(action.OutputPaths),
		Platform:         platform,
	}
	slices.Sort(cmd.OutputPaths)
	for key, value := range fixture.Environment {
		cmd.EnvironmentVariables = append(cmd.EnvironmentVariables, &repb.Command_EnvironmentVariable{Name: key, Value: value})
	}
	slices.SortFunc(cmd.EnvironmentVariables, func(a, b *repb.Command_EnvironmentVariable) int { return strings.Compare(a.Name, b.Name) })
	commandDigest := messageDigest(t, cmd)

	var tree directory
	for _, dir := range action.InputDirectories {
		tree.at(dir)
	}
	for _, file := range action.Files {
		b, err := fs.ReadFile(root, file)
		if err != nil {
			t.Fatal(err)
		}
		tree.add(file, blobDigest(b))
	}
	for file, key := range action.InputDigests {
		digest := new(repb.Digest)
		if n, err := fmt.Sscanf(key, "%64s/%d", &digest.Hash, &digest.SizeBytes); n != 2 || err != nil || digestString(digest) != key {
			t.Fatalf("invalid input digest for %s: %q", file, key)
		}
		tree.add(file, digest)
	}
	rootDigest := tree.digest(t)
	actionDigest := messageDigest(t, &repb.Action{
		CommandDigest:   commandDigest,
		InputRootDigest: rootDigest,
		Timeout:         durationpb.New(time.Duration(fixture.TimeoutSeconds) * time.Second),
		Platform:        platform,
	})
	for _, check := range []struct {
		name string
		got  *repb.Digest
		want string
	}{
		{"Action", actionDigest, action.Digests.Action},
		{"Command", commandDigest, action.Digests.Command},
		{"input-root", rootDigest, action.Digests.InputRoot},
	} {
		if actual := digestString(check.got); actual != check.want {
			t.Errorf("%s digest: got %s, want %s", check.name, actual, check.want)
		}
	}
}

type directory struct {
	children map[string]*directory
	files    []*repb.FileNode
}

func (d *directory) at(p string) *directory {
	if p == "." {
		return d
	}
	for name := range strings.SplitSeq(p, "/") {
		if d.children == nil {
			d.children = make(map[string]*directory)
		}
		if d.children[name] == nil {
			d.children[name] = new(directory)
		}
		d = d.children[name]
	}
	return d
}

func (d *directory) add(file string, digest *repb.Digest) {
	dir := d.at(path.Dir(file))
	dir.files = append(dir.files, &repb.FileNode{Name: path.Base(file), Digest: digest})
}

func (d *directory) digest(t *testing.T) *repb.Digest {
	t.Helper()
	node := &repb.Directory{Files: d.files}
	slices.SortFunc(node.Files, func(a, b *repb.FileNode) int { return strings.Compare(a.Name, b.Name) })
	for name, child := range d.children {
		node.Directories = append(node.Directories, &repb.DirectoryNode{Name: name, Digest: child.digest(t)})
	}
	slices.SortFunc(node.Directories, func(a, b *repb.DirectoryNode) int { return strings.Compare(a.Name, b.Name) })
	return messageDigest(t, node)
}

func messageDigest(t *testing.T, message proto.Message) *repb.Digest {
	t.Helper()
	b, err := (proto.MarshalOptions{Deterministic: true}).Marshal(message)
	if err != nil {
		t.Fatal(err)
	}
	return blobDigest(b)
}

func blobDigest(b []byte) *repb.Digest {
	return &repb.Digest{Hash: fmt.Sprintf("%x", sha256.Sum256(b)), SizeBytes: int64(len(b))}
}

func digestString(d *repb.Digest) string {
	return fmt.Sprintf("%s/%d", d.Hash, d.SizeBytes)
}
