package pathutil

import (
	"fmt"
	"path"
	"strings"
	"unicode"
)

// SanitizeAlbum normalizes a Photos user-album title for use as one path segment.
func SanitizeAlbum(title string) string {
	title = strings.TrimSpace(title)
	title = strings.TrimLeft(title, ".")
	title = replaceUnsafe(title)
	title = strings.TrimSpace(title)
	title = strings.TrimLeft(title, ".")
	if title == "" {
		return "Album"
	}
	return title
}

// SanitizeFilename keeps only the final path segment and rejects traversal.
func SanitizeFilename(name string) (string, error) {
	if name == "" || strings.ContainsAny(name, `/\`) || strings.Contains(name, "..") {
		return "", fmt.Errorf("unsafe filename")
	}
	if path.IsAbs(name) || strings.HasPrefix(name, "/") {
		return "", fmt.Errorf("absolute filename")
	}
	cleaned := replaceUnsafe(strings.TrimSpace(name))
	if cleaned == "" || cleaned == "." || cleaned == ".." {
		return "", fmt.Errorf("empty filename")
	}
	return cleaned, nil
}

// PrimaryAlbum is the lexicographically smallest sanitized user-album title.
// An asset with no user album is stored in Recents.
func PrimaryAlbum(titles []string) string {
	best := ""
	for _, title := range titles {
		sanitized := SanitizeAlbum(title)
		if best == "" || sanitized < best {
			best = sanitized
		}
	}
	if best == "" {
		return "Recents"
	}
	return best
}

// CollisionName inserts "-" and the first 8 characters of pairID before the extension.
func CollisionName(filename, pairID string) string {
	return insertBeforeExt(filename, "-"+short(pairID))
}

// PhoneConflictName inserts ".phone-" and the first 8 hash characters before the extension.
func PhoneConflictName(filename, hash string) string {
	return insertBeforeExt(filename, ".phone-"+short(hash))
}

// JoinRelative builds album/filename and rejects paths that escape the folder.
func JoinRelative(album, filename string) (string, error) {
	safeName, err := SanitizeFilename(filename)
	if err != nil {
		return "", err
	}
	rel := SanitizeAlbum(album) + "/" + safeName
	if !IsSafeRelative(rel) {
		return "", fmt.Errorf("unsafe relative path")
	}
	return rel, nil
}

// IsSafeRelative reports whether rel stays inside the sync folder.
func IsSafeRelative(rel string) bool {
	if rel == "" || path.IsAbs(rel) || strings.HasPrefix(rel, "/") || strings.Contains(rel, `\`) {
		return false
	}
	cleaned := path.Clean(rel)
	if cleaned == ".." || strings.HasPrefix(cleaned, "../") || strings.HasPrefix(cleaned, "/") {
		return false
	}
	return !strings.Contains(cleaned, "..")
}

func replaceUnsafe(value string) string {
	var b strings.Builder
	for _, r := range value {
		if r == '/' || r == '\\' || r == ':' || unicode.IsControl(r) {
			b.WriteByte('_')
			continue
		}
		b.WriteRune(r)
	}
	return b.String()
}

func insertBeforeExt(filename, infix string) string {
	ext := path.Ext(filename)
	stem := strings.TrimSuffix(filename, ext)
	return stem + infix + ext
}

func short(value string) string {
	if len(value) > 8 {
		return value[:8]
	}
	return value
}
