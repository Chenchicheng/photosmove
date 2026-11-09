package files

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"

	"photosmove/desktop/internal/pathutil"
)

// DeleteManaged removes relative paths inside root.
// Files are renamed into a trash directory first. If any rename fails, the
// renamed files are put back and the original files remain.
func DeleteManaged(root string, rels []string, createdDirs []string) error {
	for _, rel := range rels {
		if !pathutil.IsSafeRelative(rel) {
			return fmt.Errorf("unsafe path")
		}
	}
	trash := filepath.Join(root, ".photosmove", "trash", "pending")
	if err := os.RemoveAll(trash); err != nil {
		return err
	}
	if err := os.MkdirAll(trash, 0o755); err != nil {
		return err
	}
	moved := make([]string, 0, len(rels))
	for _, rel := range rels {
		src := filepath.Join(root, filepath.FromSlash(rel))
		dst := filepath.Join(trash, strings.ReplaceAll(rel, "/", "__"))
		if err := os.Rename(src, dst); err != nil {
			for i := len(moved) - 1; i >= 0; i-- {
				_ = os.Rename(filepath.Join(trash, strings.ReplaceAll(moved[i], "/", "__")), filepath.Join(root, filepath.FromSlash(moved[i])))
			}
			_ = os.RemoveAll(trash)
			return fmt.Errorf("delete %s: %w", rel, err)
		}
		moved = append(moved, rel)
	}
	if err := os.RemoveAll(trash); err != nil {
		return err
	}
	removeEmptyCreated(root, createdDirs)
	return nil
}

func removeEmptyCreated(root string, dirs []string) {
	sorted := append([]string(nil), dirs...)
	for i := 0; i < len(sorted); i++ {
		for j := i + 1; j < len(sorted); j++ {
			if len(sorted[j]) > len(sorted[i]) {
				sorted[i], sorted[j] = sorted[j], sorted[i]
			}
		}
	}
	for _, rel := range sorted {
		if !pathutil.IsSafeRelative(rel) {
			continue
		}
		dir := filepath.Join(root, filepath.FromSlash(rel))
		entries, err := os.ReadDir(dir)
		if err != nil || len(entries) > 0 {
			continue
		}
		_ = os.Remove(dir)
	}
}

// HashFile returns the lowercase hex SHA-256 of path.
func HashFile(path string) (string, int64, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", 0, err
	}
	defer f.Close()
	h := sha256.New()
	n, err := io.Copy(h, f)
	if err != nil {
		return "", 0, err
	}
	return hex.EncodeToString(h.Sum(nil)), n, nil
}

// WriteAtomic writes data to dest and fsyncs the file before rename.
func WriteAtomic(dest string, r io.Reader) error {
	if err := os.MkdirAll(filepath.Dir(dest), 0o755); err != nil {
		return err
	}
	tmp := dest + ".partial"
	f, err := os.OpenFile(tmp, os.O_CREATE|os.O_TRUNC|os.O_WRONLY, 0o644)
	if err != nil {
		return err
	}
	if _, err := io.Copy(f, r); err != nil {
		f.Close()
		return err
	}
	if err := f.Sync(); err != nil {
		f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	return os.Rename(tmp, dest)
}
