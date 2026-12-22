package fixtureloopback

import (
	"encoding/json"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"sync"
	"sync/atomic"
	"testing"
)

func TestServiceDoesNotReadBlobsFromRetainedBucketMapping(t *testing.T) {
	c := startCachePolicyCase(t)
	var mu sync.Mutex
	objects := map[string][]byte{}
	var reads atomic.Int64
	bucket := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.Method {
		case http.MethodPut:
			bytes, err := io.ReadAll(r.Body)
			if err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			mu.Lock()
			objects[r.URL.Path] = bytes
			mu.Unlock()
		case http.MethodGet, http.MethodHead:
			reads.Add(1)
			mu.Lock()
			value, ok := objects[r.URL.Path]
			mu.Unlock()
			if !ok {
				http.NotFound(w, r)
				return
			}
			w.Header().Set("Content-Length", strconv.Itoa(len(value)))
			if r.Method == http.MethodGet {
				_, _ = w.Write(value)
			}
		default:
			http.Error(w, "unexpected command", http.StatusMethodNotAllowed)
		}
	}))
	defer bucket.Close()
	config := filepath.Join(t.TempDir(), "lake.toml")
	body := fmt.Sprintf("[[cache.service]]\nname = \"test\"\ntype = \"s3\"\nartifactEndpoint = %q\nrevisionEndpoint = %q\n", bucket.URL+"/a", bucket.URL+"/r")
	if err := os.WriteFile(config, []byte(body), 0644); err != nil {
		t.Fatal(err)
	}
	service := []string{"LAKE_CONFIG=" + config, "LAKE_REMOTE_CACHE=test", "LAKE_CACHE_TOKEN_CMD=echo test-token", "LAKE_REMOTE_CACHE_CLAIMS=false"}
	source := map[string]string{"P.lean": "def p : Nat := 7\n"}
	seed := writeCacheTestTree(t, "retained", source)
	if out, err := c.run(t, seed, false, append(service, "LAKE_REMOTE_CACHE_QUEUE=true"), "build", "P"); err != nil {
		t.Fatalf("seed local output: %v\n%s", err, out)
	}
	if out, err := c.run(t, seed, false, service, "cache", "push"); err != nil {
		t.Fatalf("publish seed: %v\n%s", err, out)
	}
	mu.Lock()
	count := len(objects)
	mu.Unlock()
	if count == 0 {
		t.Fatal("the cache push control published no fixture objects")
	}
	for _, writable := range []string{"0", "1"} {
		t.Run("writable="+writable, func(t *testing.T) {
			root := writeCacheTestTree(t, "retained", source)
			c.cache = filepath.Join(t.TempDir(), "cache")
			value := ""
			if writable == "1" {
				value = "1"
			}
			settings := append(append([]string{}, service...), "LAKE_ARTIFACT_CACHE="+value)
			reads.Store(0)
			if out, err := c.run(t, root, false, settings, "build", "P"); err != nil {
				t.Fatalf("populate mapping by bucket read: %v\n%s", err, out)
			}
			if reads.Load() == 0 {
				t.Fatal("the control did not perform a bucket read")
			}
			maps := 0
			if err := filepath.WalkDir(filepath.Join(c.cache, "outputs"), func(path string, d fs.DirEntry, err error) error {
				if err != nil || d.IsDir() || filepath.Ext(path) != ".json" {
					return err
				}
				b, err := os.ReadFile(path)
				if err != nil {
					return err
				}
				var mapping struct {
					Service string
					SHA256  json.RawMessage
				}
				if err := json.Unmarshal(b, &mapping); err != nil {
					return err
				}
				if (writable == "0") != (mapping.Service == "test" && len(mapping.SHA256) > 0) {
					return fmt.Errorf("mapping metadata: %s", b)
				}
				maps++
				return nil
			}); err != nil {
				t.Fatal(err)
			}
			if maps == 0 {
				t.Fatal("bucket read produced no input mapping")
			}
			if err := os.RemoveAll(filepath.Join(root, ".lake", "build")); err != nil {
				t.Fatal(err)
			}
			if err := os.RemoveAll(filepath.Join(c.cache, "artifacts")); err != nil {
				t.Fatal(err)
			}
			before := c.compiles.Load()
			reads.Store(0)
			if out, err := c.run(t, root, true, append(settings, "LAKE_REMOTE_EXEC_SKIP_CACHE=1"), "build", "P"); err != nil {
				t.Fatalf("reclient with a retained bucket mapping: %v\n%s", err, out)
			}
			if reads.Load() != 0 || c.compiles.Load() != before+1 {
				t.Errorf("retained mapping: bucket reads %d, service compiles %d", reads.Load(), c.compiles.Load()-before)
			}
		})
	}
}
