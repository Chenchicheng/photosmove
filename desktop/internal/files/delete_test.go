package files

import (
	"os"
	"path/filepath"
	"testing"
)

func TestDeleteRestoresWhenOneFileIsMissing(t *testing.T) {
	root := t.TempDir()
	if err := os.MkdirAll(filepath.Join(root, "Trip"), 0o755); err != nil {
		t.Fatal(err)
	}
	keep := filepath.Join(root, "Trip", "a.jpg")
	if err := os.WriteFile(keep, []byte("photo"), 0o644); err != nil {
		t.Fatal(err)
	}
	err := DeleteManaged(root, []string{"Trip/a.jpg", "Trip/missing.jpg"}, []string{"Trip"})
	if err == nil {
		t.Fatal("expected delete failure")
	}
	if _, statErr := os.Stat(keep); statErr != nil {
		t.Fatalf("original file was not restored: %v", statErr)
	}
}

func TestDeleteRemovesEmptyCreatedDir(t *testing.T) {
	root := t.TempDir()
	if err := os.MkdirAll(filepath.Join(root, "Trip"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, "Trip", "a.jpg"), []byte("photo"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := DeleteManaged(root, []string{"Trip/a.jpg"}, []string{"Trip"}); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(root, "Trip")); !os.IsNotExist(err) {
		t.Fatalf("created dir still exists: %v", err)
	}
}
