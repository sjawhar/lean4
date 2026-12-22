package fixtureloopback

import (
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"github.com/bazelbuild/remote-apis-sdks/go/pkg/digest"
)

const (
	nativePackA     = "ca978112ca1bbdcafac231b39a23dc4da786eff8147c4e72b9807785afee48bb"
	nativePackB     = "3e23e8160039594a33894f6564e1b1348bbd7a0088d42c4acb73eeaed59c009d"
	nativePackC     = "2e7d2c03a9507ae265ecf5b5356885a53393a2029d241394997265a1a25aefc6"
	nativePackD     = "18ac3e7343f016890c510e93f935261169d9e3f565436429830faf0934f4f8e4"
	nativePackEmpty = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
)

func TestNativeMigrationPackHeld(t *testing.T) {
	for _, tc := range []struct {
		name, contents string
		want           map[string][]byte
	}{
		{
			name:     "r25",
			contents: "lake-usepack 1 k=1:" + nativePackA[:32] + " u=1:" + nativePackC[:32] + " v=1:" + nativePackD[:32] + "\nacd",
			want:     map[string][]byte{"k": {'a'}, "u": {'c'}, "v": {'d'}},
		},
		{
			name:     "v27",
			contents: "lake-usepack 2 k=1:" + nativePackA[:32] + " u=1:" + nativePackC[:32] + " v=1:" + nativePackD[:32] + "\nacd",
			want:     map[string][]byte{"k": {'a'}, "u": {'c'}, "v": {'d'}},
		},
		{
			name:     "v28",
			contents: "lake-usepack 3 k=1:" + nativePackA[:32] + " w=1:" + nativePackB[:32] + " u=1:" + nativePackC[:32] + " v=1:" + nativePackD[:32] + "\nabcd",
			want:     map[string][]byte{"k": {'a'}, "w": {'b'}, "u": {'c'}, "v": {'d'}},
		},
		{
			name:     "v28-empty-views",
			contents: "lake-usepack 3 k=- w=0:" + nativePackEmpty[:32] + " u=1:" + nativePackC[:32] + " v=1:" + nativePackD[:32] + "\ncd",
			want:     map[string][]byte{"w": {}, "u": {'c'}, "v": {'d'}},
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			file := filepath.Join(t.TempDir(), "M.usepack")
			if err := os.WriteFile(file, []byte(tc.contents), 0600); err != nil {
				t.Fatal(err)
			}
			if got := nativeMigrationPack(t, file); !reflect.DeepEqual(got, tc.want) {
				t.Fatalf("pack parts = %q, want %q", got, tc.want)
			}
			if tc.want["k"] != nil {
				cacheSiblingPack(t, filepath.Join(filepath.Dir(file), "M.olean"), true)
			}
		})
	}
}

func TestNativeMigrationPackExternal(t *testing.T) {
	blobs := map[digest.Digest][]byte{
		{Hash: nativePackB, Size: 1}:     {'b'},
		{Hash: nativePackC, Size: 1}:     {'c'},
		{Hash: nativePackD, Size: 1}:     {'d'},
		{Hash: nativePackEmpty, Size: 0}: {},
	}
	for _, tc := range []struct {
		name, contents string
		want           map[string][]byte
	}{
		{
			name:     "v27",
			contents: "lake-usepack 2 k=- u=1@" + nativePackC + " v=1:" + nativePackD[:32] + "\nd",
			want:     map[string][]byte{"u": {'c'}, "v": {'d'}},
		},
		{
			name:     "v28",
			contents: "lake-usepack 3 k=- w=1@" + nativePackB + " u=1:" + nativePackC[:32] + " v=1@" + nativePackD + "\nc",
			want:     map[string][]byte{"w": {'b'}, "u": {'c'}, "v": {'d'}},
		},
		{
			name:     "v28-empty-views",
			contents: "lake-usepack 3 k=- w=0@" + nativePackEmpty + " u=1:" + nativePackC[:32] + " v=1:" + nativePackD[:32] + "\ncd",
			want:     map[string][]byte{"w": {}, "u": {'c'}, "v": {'d'}},
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			file := filepath.Join(t.TempDir(), "M.usepack")
			if err := os.WriteFile(file, []byte(tc.contents), 0600); err != nil {
				t.Fatal(err)
			}
			got := nativeMigrationPack(t, file, func(key digest.Digest) ([]byte, bool) {
				blob, ok := blobs[key]
				return blob, ok
			})
			if !reflect.DeepEqual(got, tc.want) {
				t.Fatalf("pack parts = %q, want %q", got, tc.want)
			}
		})
	}
}

func TestNativeMigrationPackAbsentEntries(t *testing.T) {
	parts, err := decodeNativeMigrationPack([]byte("lake-usepack 3 k=- w=- u=- v=-\n"), nil)
	if err != nil || parts == nil || len(parts) != 0 {
		t.Fatalf("got parts %q, error %v; want an empty pack", parts, err)
	}
}

func TestNativeMigrationPackRejectsInvalid(t *testing.T) {
	held := "lake-usepack 3 k=- w=1:" + nativePackB[:32] + " u=1:" + nativePackC[:32] + " v=1:" + nativePackD[:32] + "\nbcd"
	remote := "lake-usepack 3 k=- w=- u=1@" + nativePackC + " v=1:" + nativePackD[:32] + "\nd"
	for _, tc := range []struct {
		name, pack, want string
		lookup           nativeMigrationBlobLookup
	}{
		{name: "unknown-version", pack: strings.Replace(held, "usepack 3", "usepack 4", 1), want: "header"},
		{name: "missing-views-field", pack: strings.Replace(held, " w=1:"+nativePackB[:32], "", 1), want: "header"},
		{name: "duplicate-field", pack: strings.Replace(held, "w=", "u=", 1), want: "invalid part"},
		{name: "truncated", pack: held[:len(held)-1], want: "truncated"},
		{name: "trailing-bytes", pack: held + "!", want: "trailing"},
		{name: "corrupt-held-views", pack: held[:len(held)-3] + "xcd", want: "digest mismatch"},
		{name: "legacy-external", pack: "lake-usepack 1 k=- u=1@" + nativePackC + " v=-\n", want: "invalid part"},
		{name: "external-key", pack: strings.Replace(remote, "k=-", "k=1@"+nativePackA, 1), want: "invalid part"},
		{name: "malformed-external", pack: strings.Replace(remote, nativePackC, strings.ToUpper(nativePackC), 1), want: "invalid part"},
		{name: "no-lookup", pack: remote, want: "no blob lookup"},
		{
			name: "missing-empty-views", pack: "lake-usepack 3 k=- w=0@" + nativePackEmpty + " u=- v=-\n", want: "missing blob",
			lookup: func(digest.Digest) ([]byte, bool) { return nil, false },
		},
		{
			name: "missing-blob", pack: remote, want: "missing blob",
			lookup: func(digest.Digest) ([]byte, bool) { return []byte("c"), false },
		},
		{
			name: "wrong-size", pack: strings.Replace(remote, "u=1@", "u=2@", 1), want: "digest mismatch",
			lookup: func(digest.Digest) ([]byte, bool) { return []byte("c"), true },
		},
		{
			name: "same-size-corrupt-blob", pack: remote, want: "digest mismatch",
			lookup: func(digest.Digest) ([]byte, bool) { return []byte("x"), true },
		},
		{
			name: "matching-prefix-only", pack: strings.Replace(remote, nativePackC, nativePackC[:63]+"0", 1), want: "digest mismatch",
			lookup: func(digest.Digest) ([]byte, bool) { return []byte("c"), true },
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			got, err := decodeNativeMigrationPack([]byte(tc.pack), tc.lookup)
			if err == nil || !strings.Contains(err.Error(), tc.want) || got != nil {
				t.Fatalf("got parts %q, error %v; want no parts and error containing %q", got, err, tc.want)
			}
		})
	}
}

func TestUsagePortKeyFieldSets(t *testing.T) {
	for _, tc := range []struct {
		name, key string
		module    bool
	}{
		{
			name: "r25",
			key:  `{"closure":"","extra":[],"importer":{},"input":"input-hash","local":"local-hash","modsys":"","olean":"","usage":"","version":16}`,
		},
		{
			name: "v28-plain",
			key:  `{"closure":"","extra":[],"flat":false,"importer":{},"input":"input-hash","local":"local-hash","log":"","modsys":"","olean":"","pins":[],"usage":"","version":28,"views":{}}`,
		},
		{
			name:   "v28-module",
			key:    `{"closure":"","extra":[],"flat":false,"importer":{},"importerE":{},"input":"input-hash","local":"local-hash","log":"","modsys":"","olean":"","pins":[],"private":"","server":"","usage":"","version":28,"views":{}}`,
			module: true,
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			local, input := usagePortKeyForKind(t, []byte(tc.key), tc.module)
			if local != "local-hash" || input != "input-hash" {
				t.Fatalf("key hashes = %q/%q, want local-hash/input-hash", local, input)
			}
		})
	}
}
