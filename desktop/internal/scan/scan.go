package scan

import (
	"io/fs"
	"os"
	"path/filepath"
	"strings"

	"photosmove/desktop/internal/files"
	"photosmove/desktop/internal/index"
	"photosmove/desktop/internal/mediaext"
	"photosmove/desktop/internal/syncdecider"
)

// Build merges a folder scan with the stored index.
// A pair whose files are all gone becomes an unacked delete.
// A pair with only some files missing stays unchanged so a partial delete is not propagated.
func Build(root string, previous []syncdecider.Record, known []index.KnownFile, cache func(rel string, size, mod int64) (string, bool), save func(rel string, size, mod int64, sha string) error) ([]syncdecider.Record, error) {
	found := map[string]os.FileInfo{}
	err := filepath.WalkDir(root, func(path string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, relErr := filepath.Rel(root, path)
		if relErr != nil {
			return relErr
		}
		rel = filepath.ToSlash(rel)
		if rel == "." {
			return nil
		}
		if rel == ".photosmove" || strings.HasPrefix(rel, ".photosmove/") {
			if entry.IsDir() {
				return fs.SkipDir
			}
			return nil
		}
		if entry.IsDir() {
			return nil
		}
		if strings.HasSuffix(rel, ".partial") || !mediaext.IsMedia(rel) {
			return nil
		}
		info, infoErr := entry.Info()
		if infoErr != nil {
			return infoErr
		}
		found[rel] = info
		return nil
	})
	if err != nil {
		return nil, err
	}

	byPair := map[string][]index.KnownFile{}
	indexedPath := map[string]bool{}
	for _, file := range known {
		byPair[file.PairID] = append(byPair[file.PairID], file)
		indexedPath[file.RelativePath] = true
	}
	prevByID := map[string]syncdecider.Record{}
	for _, rec := range previous {
		prevByID[rec.PairID] = rec
	}

	var out []syncdecider.Record
	seen := map[string]bool{}
	for pairID, group := range byPair {
		seen[pairID] = true
		prev := prevByID[pairID]
		missing := 0
		var resources []syncdecider.Resource
		changed := false
		for _, file := range group {
			info, ok := found[file.RelativePath]
			if !ok {
				missing++
				continue
			}
			sha, hashErr := hashOf(root, file.RelativePath, info, cache, save)
			if hashErr != nil {
				return nil, hashErr
			}
			if sha != strings.ToLower(file.SHA256) || info.Size() != file.Size {
				changed = true
			}
			resources = append(resources, syncdecider.Resource{Role: file.Role, SHA256: sha, Size: info.Size(), Filename: filepath.Base(file.RelativePath)})
		}
		if missing == len(group) {
			prev.PairID = pairID
			prev.Present = false
			prev.UnackedDelete = true
			prev.UnackedContent = false
			prev.DeletedHashes = syncdecider.HashParts(prev.Resources)
			if len(prev.DeletedHashes) == 0 {
				prev.DeletedHashes = hashesOf(group)
			}
			prev.Resources = nil
			out = append(out, prev)
			continue
		}
		if missing > 0 {
			prev.PairID = pairID
			prev.Present = true
			out = append(out, prev)
			continue
		}
		prev.PairID = pairID
		prev.Present = true
		prev.Resources = resources
		prev.UnackedDelete = false
		if changed {
			prev.UnackedContent = true
		}
		out = append(out, prev)
	}

	for _, rec := range previous {
		if rec.PairID == "" || seen[rec.PairID] {
			continue
		}
		if !rec.Present && rec.UnackedDelete {
			out = append(out, rec)
		}
	}

	for rel, info := range found {
		if indexedPath[rel] {
			continue
		}
		sha, err := hashOf(root, rel, info, cache, save)
		if err != nil {
			return nil, err
		}
		out = append(out, syncdecider.Record{
			Present:      true,
			Resources:    []syncdecider.Resource{{Role: "file", SHA256: sha, Size: info.Size(), Filename: filepath.Base(rel)}},
			CreationDate: info.ModTime().Unix(),
			LocalKey:     rel,
		})
	}
	return out, nil
}

func hashOf(root, rel string, info os.FileInfo, cache func(rel string, size, mod int64) (string, bool), save func(rel string, size, mod int64, sha string) error) (string, error) {
	mod := info.ModTime().UnixNano()
	if cache != nil {
		if sha, ok := cache(rel, info.Size(), mod); ok {
			return sha, nil
		}
	}
	sha, _, err := files.HashFile(filepath.Join(root, filepath.FromSlash(rel)))
	if err != nil {
		return "", err
	}
	if save != nil {
		if err := save(rel, info.Size(), mod, sha); err != nil {
			return "", err
		}
	}
	return sha, nil
}

func hashesOf(group []index.KnownFile) []string {
	resources := make([]syncdecider.Resource, 0, len(group))
	for _, file := range group {
		resources = append(resources, syncdecider.Resource{Role: file.Role, SHA256: file.SHA256})
	}
	return syncdecider.HashParts(resources)
}
