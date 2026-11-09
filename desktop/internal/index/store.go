package index

import (
	"crypto/rand"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"

	"photosmove/desktop/internal/syncdecider"

	_ "modernc.org/sqlite"
)

// Store is the desktop sync index inside the chosen folder.
type Store struct {
	root string
	db   *sql.DB
}

type Device struct {
	FolderID string `json:"folderId"`
	Protocol int    `json:"protocol"`
	Token    string `json:"token"`
}

func Open(root string) (*Store, error) {
	dir := filepath.Join(root, ".photosmove")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return nil, err
	}
	db, err := sql.Open("sqlite", filepath.Join(dir, "index.sqlite"))
	if err != nil {
		return nil, err
	}
	s := &Store{root: root, db: db}
	if err := s.migrate(); err != nil {
		db.Close()
		return nil, err
	}
	if err := s.ensureDevice(); err != nil {
		db.Close()
		return nil, err
	}
	return s, nil
}

func (s *Store) Close() error { return s.db.Close() }

func (s *Store) Root() string { return s.root }

func (s *Store) migrate() error {
	_, err := s.db.Exec(`
CREATE TABLE IF NOT EXISTS pairs (
  pair_id TEXT PRIMARY KEY,
  local_generation INTEGER NOT NULL,
  remote_acked_local_generation INTEGER NOT NULL,
  applied_remote_generation INTEGER NOT NULL,
  album_titles TEXT NOT NULL,
  favorite INTEGER NOT NULL,
  creation_date INTEGER NOT NULL,
  phone_local_id TEXT NOT NULL DEFAULT '',
  present INTEGER NOT NULL,
  unacked_content INTEGER NOT NULL,
  unacked_delete INTEGER NOT NULL,
  deleted_hashes TEXT NOT NULL,
  managed INTEGER NOT NULL DEFAULT 0
);
CREATE TABLE IF NOT EXISTS resources (
  pair_id TEXT NOT NULL,
  role TEXT NOT NULL,
  sha256 TEXT NOT NULL,
  size INTEGER NOT NULL,
  filename TEXT NOT NULL,
  relative_path TEXT NOT NULL,
  PRIMARY KEY (pair_id, role)
);
CREATE TABLE IF NOT EXISTS file_hash (
  relative_path TEXT PRIMARY KEY,
  size INTEGER NOT NULL,
  mod_time INTEGER NOT NULL,
  sha256 TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS created_dirs (
  relative_path TEXT PRIMARY KEY
);
`)
	return err
}

func (s *Store) ensureDevice() error {
	path := filepath.Join(s.root, ".photosmove", "device.json")
	if _, err := os.Stat(path); err == nil {
		return nil
	}
	device := Device{FolderID: newID(), Protocol: 1}
	return writeJSON(path, device)
}

func (s *Store) Device() (Device, error) {
	var device Device
	err := readJSON(filepath.Join(s.root, ".photosmove", "device.json"), &device)
	return device, err
}

func (s *Store) SetToken(token string) error {
	device, err := s.Device()
	if err != nil {
		return err
	}
	device.Token = token
	device.Protocol = 1
	return writeJSON(filepath.Join(s.root, ".photosmove", "device.json"), device)
}

func (s *Store) Records() ([]syncdecider.Record, error) {
	rows, err := s.db.Query(`SELECT pair_id, local_generation, remote_acked_local_generation, applied_remote_generation, album_titles, favorite, creation_date, phone_local_id, present, unacked_content, unacked_delete, deleted_hashes FROM pairs`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var records []syncdecider.Record
	for rows.Next() {
		var rec syncdecider.Record
		var albums, deleted string
		var favorite, present, content, del int
		if err := rows.Scan(&rec.PairID, &rec.LocalGeneration, &rec.RemoteAckedLocalGeneration, &rec.AppliedRemoteGeneration, &albums, &favorite, &rec.CreationDate, &rec.LocalKey, &present, &content, &del, &deleted); err != nil {
			return nil, err
		}
		rec.Favorite = favorite == 1
		rec.Present = present == 1
		rec.UnackedContent = content == 1
		rec.UnackedDelete = del == 1
		_ = json.Unmarshal([]byte(albums), &rec.AlbumTitles)
		_ = json.Unmarshal([]byte(deleted), &rec.DeletedHashes)
		resources, err := s.resources(rec.PairID)
		if err != nil {
			return nil, err
		}
		rec.Resources = resources
		records = append(records, rec)
	}
	return records, rows.Err()
}

func (s *Store) resources(pairID string) ([]syncdecider.Resource, error) {
	rows, err := s.db.Query(`SELECT role, sha256, size, filename FROM resources WHERE pair_id = ? ORDER BY role`, pairID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []syncdecider.Resource
	for rows.Next() {
		var res syncdecider.Resource
		if err := rows.Scan(&res.Role, &res.SHA256, &res.Size, &res.Filename); err != nil {
			return nil, err
		}
		out = append(out, res)
	}
	return out, rows.Err()
}

type SavedResource struct {
	Role         string
	SHA256       string
	Size         int64
	Filename     string
	RelativePath string
}

func (s *Store) SavePair(rec syncdecider.Record, resources []SavedResource, managed bool) error {
	albums, _ := json.Marshal(rec.AlbumTitles)
	deleted, _ := json.Marshal(rec.DeletedHashes)
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	_, err = tx.Exec(`INSERT INTO pairs(pair_id, local_generation, remote_acked_local_generation, applied_remote_generation, album_titles, favorite, creation_date, phone_local_id, present, unacked_content, unacked_delete, deleted_hashes, managed)
		VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)
		ON CONFLICT(pair_id) DO UPDATE SET
		local_generation=excluded.local_generation,
		remote_acked_local_generation=excluded.remote_acked_local_generation,
		applied_remote_generation=excluded.applied_remote_generation,
		album_titles=excluded.album_titles,
		favorite=excluded.favorite,
		creation_date=excluded.creation_date,
		phone_local_id=excluded.phone_local_id,
		present=excluded.present,
		unacked_content=excluded.unacked_content,
		unacked_delete=excluded.unacked_delete,
		deleted_hashes=excluded.deleted_hashes,
		managed=excluded.managed`,
		rec.PairID, rec.LocalGeneration, rec.RemoteAckedLocalGeneration, rec.AppliedRemoteGeneration, string(albums), boolInt(rec.Favorite), rec.CreationDate, rec.LocalKey, boolInt(rec.Present), boolInt(rec.UnackedContent), boolInt(rec.UnackedDelete), string(deleted), boolInt(managed))
	if err != nil {
		return err
	}
	if _, err := tx.Exec(`DELETE FROM resources WHERE pair_id = ?`, rec.PairID); err != nil {
		return err
	}
	for _, resource := range resources {
		if _, err := tx.Exec(`INSERT INTO resources(pair_id, role, sha256, size, filename, relative_path) VALUES(?,?,?,?,?,?)`, rec.PairID, resource.Role, resource.SHA256, resource.Size, resource.Filename, resource.RelativePath); err != nil {
			return err
		}
	}
	return tx.Commit()
}

func (s *Store) ResourcePaths(pairID string) ([]string, error) {
	rows, err := s.db.Query(`SELECT relative_path FROM resources WHERE pair_id = ?`, pairID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var paths []string
	for rows.Next() {
		var rel string
		if err := rows.Scan(&rel); err != nil {
			return nil, err
		}
		paths = append(paths, rel)
	}
	return paths, rows.Err()
}

func (s *Store) CreatedDirs() ([]string, error) {
	rows, err := s.db.Query(`SELECT relative_path FROM created_dirs`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var dirs []string
	for rows.Next() {
		var rel string
		if err := rows.Scan(&rel); err != nil {
			return nil, err
		}
		dirs = append(dirs, rel)
	}
	return dirs, rows.Err()
}

func (s *Store) AddCreatedDir(rel string) error {
	_, err := s.db.Exec(`INSERT INTO created_dirs(relative_path) VALUES(?) ON CONFLICT(relative_path) DO NOTHING`, rel)
	return err
}

func (s *Store) KnownFiles() ([]KnownFile, error) {
	rows, err := s.db.Query(`SELECT pair_id, role, relative_path, sha256, size FROM resources`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var files []KnownFile
	for rows.Next() {
		var file KnownFile
		if err := rows.Scan(&file.PairID, &file.Role, &file.RelativePath, &file.SHA256, &file.Size); err != nil {
			return nil, err
		}
		files = append(files, file)
	}
	return files, rows.Err()
}

type KnownFile struct {
	PairID       string
	Role         string
	RelativePath string
	SHA256       string
	Size         int64
}

func (s *Store) CachedHash(rel string, size, modTime int64) (string, bool) {
	var sha string
	var cachedSize, cachedMod int64
	err := s.db.QueryRow(`SELECT size, mod_time, sha256 FROM file_hash WHERE relative_path = ?`, rel).Scan(&cachedSize, &cachedMod, &sha)
	if err != nil || cachedSize != size || cachedMod != modTime {
		return "", false
	}
	return sha, true
}

func (s *Store) PutHash(rel string, size, modTime int64, sha string) error {
	_, err := s.db.Exec(`INSERT INTO file_hash(relative_path, size, mod_time, sha256) VALUES(?,?,?,?)
		ON CONFLICT(relative_path) DO UPDATE SET size=excluded.size, mod_time=excluded.mod_time, sha256=excluded.sha256`, rel, size, modTime, sha)
	return err
}

func (s *Store) Forget(pairID string) error {
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err := tx.Exec(`DELETE FROM resources WHERE pair_id = ?`, pairID); err != nil {
		return err
	}
	if _, err := tx.Exec(`DELETE FROM pairs WHERE pair_id = ?`, pairID); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) Align(pairID string) error {
	_, err := s.db.Exec(`UPDATE pairs SET
		local_generation = local_generation + 1,
		remote_acked_local_generation = local_generation + 1,
		applied_remote_generation = local_generation + 1,
		unacked_content = 0,
		unacked_delete = 0
		WHERE pair_id = ?`, pairID)
	return err
}

func (s *Store) MarkDeleted(pairID string, hashes []string) error {
	raw, _ := json.Marshal(hashes)
	_, err := s.db.Exec(`UPDATE pairs SET present = 0, unacked_delete = 0, unacked_content = 0, deleted_hashes = ?, local_generation = local_generation + 1, remote_acked_local_generation = local_generation + 1, applied_remote_generation = local_generation + 1 WHERE pair_id = ?`, string(raw), pairID)
	return err
}

func boolInt(v bool) int {
	if v {
		return 1
	}
	return 0
}

func newID() string {
	buf := make([]byte, 16)
	_, _ = rand.Read(buf)
	return hex.EncodeToString(buf)
}

func writeJSON(path string, value any) error {
	raw, err := json.MarshalIndent(value, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(path, raw, 0o600)
}

func readJSON(path string, dest any) error {
	raw, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	return json.Unmarshal(raw, dest)
}
