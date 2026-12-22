package fixtureloopback

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestS3PairedV28UsebindProducer(t *testing.T) {
	c := startCachePolicyCase(t)
	root := writeCacheTestTree(t, "serviceUsebindFixture", map[string]string{
		"P.lean": `#eval show IO Unit from do
  if ← (System.FilePath.mk "undeclared.txt").pathExists then
    throw (IO.userError "the unknown path must be absent")
def p : Nat := 9385
`,
		"P/Consumer.lean": "import P\ndef q := p\n",
	})
	settings := []string{
		"LAKE_REMOTE_EXEC_SYSROOT=" + filepath.Dir(filepath.Dir(c.lean)),
		"LAKE_USAGE_CUTOFF=1", "LAKE_ARTIFACT_CACHE=0", "LAKE_REMOTE_EXEC_SKIP_CACHE=1",
	}
	// A prior local output makes the service writer materialize the importer views in its pack.
	if out, err := c.run(t, root, false, settings, "build", "+P"); err != nil {
		t.Fatalf("local seed: %v\n%s", err, out)
	}
	calls := observeNativeRoute(c, nil)
	logs := t.TempDir()
	settings = append(settings, "LAKE_REMOTE_EXEC_RECLIENT_LOG_DIR="+logs)
	out, err := c.run(t, root, true, settings, "build", "+P.Consumer")
	if err != nil {
		t.Fatalf("S3 service producer: %v\n%s", err, out)
	}
	producer := nativeRouteAction(t, calls(), "src/P.lean")
	consumer := nativeRouteAction(t, calls(), "src/P/Consumer.lean")
	pOutput := "lib/serviceUsebindFixture/P.olean"
	key := producer.output(t, pOutput)
	nativeRouteInput(t, c, consumer, pOutput, key)
	trace := lazyCoreTraceAt(t, root, "P")
	if trace.Remote.Action != producer.id.String() {
		t.Fatalf("S3 trace does not name the actual P action: %+v", trace.Remote)
	}
	if !strings.Contains(out, "undeclared.txt") {
		t.Fatalf("fixture did not exercise a compile with an unknown read:\n%s", out)
	}
	source := filepath.Join(root, ".lake/build/lib/lean")
	var binding struct {
		Version int
		Views   json.RawMessage
	}
	integrityOK(t, json.Unmarshal(integrityRead(t, filepath.Join(source, "P.usebind")), &binding))
	if binding.Version != 28 || len(binding.Views) == 0 {
		t.Fatalf("S3 published wrong binding version/views: %+v", binding)
	}
	integrityAbsent(t, filepath.Join(source, "P.usekey"))
	var receipt struct{ Kind, Action, Output, Digest string }
	matches, err := filepath.Glob(filepath.Join(logs, "lake-re.*", "read-record-*.json"))
	integrityOK(t, err)
	found := false
	for _, match := range matches {
		integrityOK(t, json.Unmarshal(integrityRead(t, match), &receipt))
		if receipt.Kind == "lean-read-record" && receipt.Action == producer.id.String() &&
			receipt.Output == "reads.json" && receipt.Digest == producer.output(t, "reads.json").String() {
			found = true
		}
	}
	if !found {
		t.Fatal("S3 did not verify the producer's read metadata")
	}
	evidence := os.Getenv("USEBIND_EVIDENCE_DIR")
	if !filepath.IsAbs(evidence) {
		t.Fatal("USEBIND_EVIDENCE_DIR must name a private absolute directory for the paired reader")
	}
	integrityOK(t, os.MkdirAll(evidence, 0755))
	files, err := filepath.Glob(filepath.Join(source, "P.*"))
	integrityOK(t, err)
	for _, file := range files {
		integrityOK(t, os.WriteFile(filepath.Join(evidence, filepath.Base(file)), integrityRead(t, file), 0644))
	}
	integrityOK(t, os.WriteFile(filepath.Join(evidence, "lakefile.toml"), integrityRead(t, filepath.Join(root, "lakefile.toml")), 0644))
	t.Logf("S3 producer=%s consumer=%s input=%s binding-version=%d", producer.id, consumer.id, key, binding.Version)
}
