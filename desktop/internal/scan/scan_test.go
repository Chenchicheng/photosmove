package scan

import (
	"os"
	"path/filepath"
	"testing"

	"photosmove/desktop/internal/index"
	"photosmove/desktop/internal/syncdecider"
)

func TestMissingFileBecomesDelete(t *testing.T) {
	root := t.TempDir()
	previous := []syncdecider.Record{{
		PairID: "p", Present: true,
		Resources: []syncdecider.Resource{{Role: "file", SHA256: "abc", Size: 3, Filename: "a.jpg"}},
	}}
	known := []index.KnownFile{{PairID: "p", Role: "file", RelativePath: "Trip/a.jpg", SHA256: "abc", Size: 3}}
	records, err := Build(root, previous, known, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	if len(records) != 1 || records[0].Present || !records[0].UnackedDelete {
		t.Fatalf("records = %#v", records)
	}
	if len(records[0].DeletedHashes) == 0 {
		t.Fatal("missing deleted hashes")
	}
}

func TestUnchangedSizeAndTimeSkipsRehash(t *testing.T) {
	root := t.TempDir()
	if err := os.MkdirAll(filepath.Join(root, "Trip"), 0o755); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(root, "Trip", "a.jpg")
	if err := os.WriteFile(path, []byte("abc"), 0o644); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	known := []index.KnownFile{{PairID: "p", Role: "file", RelativePath: "Trip/a.jpg", SHA256: "cached", Size: info.Size()}}
	cache := func(rel string, size, mod int64) (string, bool) {
		if rel == "Trip/a.jpg" && size == info.Size() && mod == info.ModTime().UnixNano() {
			return "cached", true
		}
		return "", false
	}
	records, err := Build(root, []syncdecider.Record{{PairID: "p", Present: true}}, known, cache, func(string, int64, int64, string) error {
		t.Fatal("rehash was not required")
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	if len(records) != 1 || records[0].UnackedContent {
		t.Fatalf("records = %#v", records)
	}
}

func TestNewMediaFileIsUnpaired(t *testing.T) {
	root := t.TempDir()
	if err := os.WriteFile(filepath.Join(root, "new.jpg"), []byte("hello"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "note.txt"), []byte("nope"), 0o644); err != nil {
		t.Fatal(err)
	}
	records, err := Build(root, nil, nil, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	if len(records) != 1 || records[0].PairID != "" || !records[0].Present {
		t.Fatalf("records = %#v", records)
	}
}
