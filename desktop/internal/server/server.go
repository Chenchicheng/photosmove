package server

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"photosmove/desktop/internal/files"
	"photosmove/desktop/internal/index"
	"photosmove/desktop/internal/partial"
	"photosmove/desktop/internal/pathutil"
	"photosmove/desktop/internal/scan"
	"photosmove/desktop/internal/syncdecider"
)

const ProtocolVersion = 1

type Server struct {
	Store *index.Store
	PIN   string

	mu      sync.Mutex
	fails   map[string]*pinFail
	uploads map[string]*upload
}

type pinFail struct {
	count       int
	lockedUntil time.Time
}

type upload struct {
	PairID   string
	Albums   []string
	Favorite bool
	Creation int64
	Roles    map[string]*uploadRole
}

type uploadRole struct {
	Filename  string
	SHA256    string
	Total     int64
	Confirmed int64
}

func New(store *index.Store) *Server {
	return &Server{
		Store:   store,
		PIN:     newPIN(),
		fails:   map[string]*pinFail{},
		uploads: map[string]*upload{},
	}
}

func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /v1/info", s.handleInfo)
	mux.HandleFunc("POST /v1/pair", s.handlePair)
	mux.HandleFunc("POST /v1/session", s.auth(s.handleSession))
	mux.HandleFunc("POST /v1/index", s.auth(s.handleIndex))
	mux.HandleFunc("POST /v1/reserve", s.auth(s.handleReserve))
	mux.HandleFunc("PUT /v1/blobs/", s.auth(s.handlePutBlob))
	mux.HandleFunc("GET /v1/blobs/", s.auth(s.handleGetBlob))
	mux.HandleFunc("POST /v1/delete", s.auth(s.handleDelete))
	mux.HandleFunc("POST /v1/ack", s.auth(s.handleAck))
	mux.HandleFunc("POST /v1/metadata", s.auth(s.handleMetadata))
	return mux
}

func (s *Server) handleInfo(w http.ResponseWriter, r *http.Request) {
	device, err := s.Store.Device()
	if err != nil {
		writeCode(w, http.StatusInternalServerError, "E_INDEX")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"protocol": ProtocolVersion, "folderId": device.FolderID, "paired": device.Token != ""})
}

func (s *Server) handlePair(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Protocol int    `json:"protocol"`
		PIN      string `json:"pin"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeCode(w, http.StatusBadRequest, "E_BODY")
		return
	}
	if body.Protocol != ProtocolVersion {
		writeCode(w, http.StatusConflict, "E_PROTOCOL")
		return
	}
	ip := clientIP(r)
	s.mu.Lock()
	state := s.fails[ip]
	if state != nil && time.Now().Before(state.lockedUntil) {
		s.mu.Unlock()
		writeCode(w, http.StatusTooManyRequests, "E_LOCKOUT")
		return
	}
	if subtle.ConstantTimeCompare([]byte(body.PIN), []byte(s.PIN)) != 1 {
		if state == nil {
			state = &pinFail{}
			s.fails[ip] = state
		}
		state.count++
		if state.count >= 5 {
			state.lockedUntil = time.Now().Add(10 * time.Minute)
		}
		s.mu.Unlock()
		writeCode(w, http.StatusUnauthorized, "E_PIN")
		return
	}
	delete(s.fails, ip)
	s.mu.Unlock()
	token, err := newToken()
	if err != nil {
		writeCode(w, http.StatusInternalServerError, "E_TOKEN")
		return
	}
	if err := s.Store.SetToken(token); err != nil {
		writeCode(w, http.StatusInternalServerError, "E_INDEX")
		return
	}
	device, _ := s.Store.Device()
	writeJSON(w, http.StatusOK, map[string]any{"protocol": ProtocolVersion, "token": token, "folderId": device.FolderID})
}

func (s *Server) handleSession(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Protocol int `json:"protocol"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeCode(w, http.StatusBadRequest, "E_BODY")
		return
	}
	if body.Protocol != ProtocolVersion {
		writeCode(w, http.StatusConflict, "E_PROTOCOL")
		return
	}
	device, err := s.Store.Device()
	if err != nil {
		writeCode(w, http.StatusInternalServerError, "E_INDEX")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"protocol": ProtocolVersion, "folderId": device.FolderID})
}

func (s *Server) handleIndex(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Protocol int                   `json:"protocol"`
		Records  []syncdecider.Record  `json:"records"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeCode(w, http.StatusBadRequest, "E_BODY")
		return
	}
	if body.Protocol != ProtocolVersion {
		writeCode(w, http.StatusConflict, "E_PROTOCOL")
		return
	}
	desktopRecords, err := s.desktopRecords()
	if err != nil {
		writeCode(w, http.StatusInternalServerError, "E_INDEX")
		return
	}
	actions := syncdecider.Decide(body.Records, desktopRecords, func() string {
		id, err := newToken()
		if err != nil {
			return ""
		}
		return id
	})
	if err := s.persistPlan(actions, desktopRecords, body.Records); err != nil {
		writeCode(w, http.StatusInternalServerError, "E_INDEX")
		return
	}
	refreshed, err := s.desktopRecords()
	if err != nil {
		writeCode(w, http.StatusInternalServerError, "E_INDEX")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"actions": actions, "records": refreshed})
}

func (s *Server) persistPlan(actions []syncdecider.Action, desktopRecords, phoneRecords []syncdecider.Record) error {
	desktopByKey := map[string]syncdecider.Record{}
	desktopByID := map[string]syncdecider.Record{}
	for _, rec := range desktopRecords {
		if rec.LocalKey != "" {
			desktopByKey[rec.LocalKey] = rec
		}
		if rec.PairID != "" {
			desktopByID[rec.PairID] = rec
		}
	}
	phoneByKey := map[string]syncdecider.Record{}
	for _, rec := range phoneRecords {
		if rec.LocalKey != "" {
			phoneByKey[rec.LocalKey] = rec
		}
	}
	for _, action := range actions {
		switch action.Kind {
		case syncdecider.KindImport:
			rec, ok := desktopByKey[action.LocalKey]
			if !ok {
				rec, ok = desktopByID[action.PairID]
			}
			if !ok {
				continue
			}
			rec.PairID = action.PairID
			rec.Present = true
			rec.LocalGeneration = 1
			rec.RemoteAckedLocalGeneration = 1
			rec.AppliedRemoteGeneration = 1
			saved := make([]index.SavedResource, 0, len(rec.Resources))
			for _, resource := range rec.Resources {
				saved = append(saved, index.SavedResource{Role: resource.Role, SHA256: resource.SHA256, Size: resource.Size, Filename: resource.Filename, RelativePath: action.LocalKey})
			}
			if err := s.Store.SavePair(rec, saved, false); err != nil {
				return err
			}
		case syncdecider.KindConflictSplit:
			rec, ok := desktopByID[action.PairID]
			if !ok || action.NewPairID == "" {
				continue
			}
			paths, err := s.Store.ResourcePaths(action.PairID)
			if err != nil {
				return err
			}
			saved := make([]index.SavedResource, 0, len(rec.Resources))
			for i, resource := range rec.Resources {
				rel := ""
				if i < len(paths) {
					rel = paths[i]
				}
				saved = append(saved, index.SavedResource{Role: resource.Role, SHA256: resource.SHA256, Size: resource.Size, Filename: resource.Filename, RelativePath: rel})
			}
			rec.PairID = action.NewPairID
			rec.Present = true
			rec.LocalGeneration = 1
			rec.RemoteAckedLocalGeneration = 1
			rec.AppliedRemoteGeneration = 1
			if err := s.Store.SavePair(rec, saved, true); err != nil {
				return err
			}
			if err := s.Store.Forget(action.PairID); err != nil {
				return err
			}
		case syncdecider.KindLink:
			rec, ok := desktopByID[action.PairID]
			if !ok {
				continue
			}
			rec.LocalKey = action.LocalKey
			rec.Present = true
			if phone, found := phoneByKey[action.LocalKey]; found {
				rec.AlbumTitles = phone.AlbumTitles
				rec.Favorite = phone.Favorite
				rec.CreationDate = phone.CreationDate
			}
			paths, err := s.Store.ResourcePaths(action.PairID)
			if err != nil {
				return err
			}
			saved := make([]index.SavedResource, 0, len(rec.Resources))
			for i, resource := range rec.Resources {
				rel := ""
				if i < len(paths) {
					rel = paths[i]
				}
				saved = append(saved, index.SavedResource{Role: resource.Role, SHA256: resource.SHA256, Size: resource.Size, Filename: resource.Filename, RelativePath: rel})
			}
			if err := s.Store.SavePair(rec, saved, false); err != nil {
				return err
			}
		}
	}
	return nil
}

func (s *Server) handleMetadata(w http.ResponseWriter, r *http.Request) {
	var body struct {
		PairID       string   `json:"pairId"`
		AlbumTitles  []string `json:"albumTitles"`
		Favorite     bool     `json:"favorite"`
		CreationDate int64    `json:"creationDate"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil || body.PairID == "" {
		writeCode(w, http.StatusBadRequest, "E_BODY")
		return
	}
	records, err := s.Store.Records()
	if err != nil {
		writeCode(w, http.StatusInternalServerError, "E_INDEX")
		return
	}
	var rec syncdecider.Record
	found := false
	for _, item := range records {
		if item.PairID == body.PairID {
			rec = item
			found = true
		}
	}
	if !found {
		writeCode(w, http.StatusNotFound, "E_NOT_FOUND")
		return
	}
	rec.AlbumTitles = body.AlbumTitles
	rec.Favorite = body.Favorite
	rec.CreationDate = body.CreationDate
	known, err := s.Store.KnownFiles()
	if err != nil {
		writeCode(w, http.StatusInternalServerError, "E_INDEX")
		return
	}
	saved := make([]index.SavedResource, 0)
	for _, file := range known {
		if file.PairID == body.PairID {
			saved = append(saved, index.SavedResource{Role: file.Role, SHA256: file.SHA256, Size: file.Size, Filename: filepath.Base(file.RelativePath), RelativePath: file.RelativePath})
		}
	}
	if err := s.Store.SavePair(rec, saved, true); err != nil {
		writeCode(w, http.StatusInternalServerError, "E_INDEX")
		return
	}
	if err := s.Store.Align(body.PairID); err != nil {
		writeCode(w, http.StatusInternalServerError, "E_INDEX")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"updated": true})
}

func (s *Server) handleReserve(w http.ResponseWriter, r *http.Request) {
	var body struct {
		PairID       string                   `json:"pairId"`
		AlbumTitles  []string                 `json:"albumTitles"`
		Favorite     bool                     `json:"favorite"`
		CreationDate int64                    `json:"creationDate"`
		Resources    []syncdecider.Resource   `json:"resources"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeCode(w, http.StatusBadRequest, "E_BODY")
		return
	}
	if body.PairID == "" || strings.Contains(body.PairID, "/") || strings.Contains(body.PairID, "..") {
		writeCode(w, http.StatusBadRequest, "E_PATH")
		return
	}
	up := &upload{PairID: body.PairID, Albums: body.AlbumTitles, Favorite: body.Favorite, Creation: body.CreationDate, Roles: map[string]*uploadRole{}}
	for _, resource := range body.Resources {
		if _, err := pathutil.SanitizeFilename(resource.Filename); err != nil {
			writeCode(w, http.StatusBadRequest, "E_PATH")
			return
		}
		up.Roles[resource.Role] = &uploadRole{Filename: resource.Filename, SHA256: strings.ToLower(resource.SHA256), Total: resource.Size}
	}
	s.mu.Lock()
	s.uploads[body.PairID] = up
	s.mu.Unlock()
	writeJSON(w, http.StatusOK, map[string]any{"pairId": body.PairID})
}

func (s *Server) handlePutBlob(w http.ResponseWriter, r *http.Request) {
	pairID, role := blobIDs(r.URL.Path)
	if pairID == "" || role == "" {
		writeCode(w, http.StatusBadRequest, "E_PATH")
		return
	}
	s.mu.Lock()
	up := s.uploads[pairID]
	s.mu.Unlock()
	if up == nil || up.Roles[role] == nil {
		writeCode(w, http.StatusNotFound, "E_NOT_FOUND")
		return
	}
	item := up.Roles[role]
	offset, _ := strconv.ParseInt(r.Header.Get("X-Offset"), 10, 64)
	partialPath := filepath.Join(s.Store.Root(), ".photosmove", "partials", pairID, role+".partial")
	info, statErr := os.Stat(partialPath)
	partialSize := int64(0)
	if statErr == nil {
		partialSize = info.Size()
	}
	prefixOK := offset == 0 || hashPrefix(partialPath, offset, r.Header.Get("X-Prefix-SHA256"))
	resumeAt, restart := partial.Resume(partialSize, offset, item.Total, prefixOK)
	if restart {
		_ = os.Remove(partialPath)
		resumeAt = 0
		if offset != 0 {
			writeCode(w, http.StatusConflict, "E_HASH")
			return
		}
	}
	if offset != resumeAt {
		writeCode(w, http.StatusConflict, "E_HASH")
		return
	}
	if err := os.MkdirAll(filepath.Dir(partialPath), 0o755); err != nil {
		writeCode(w, http.StatusInternalServerError, "E_IO")
		return
	}
	f, err := os.OpenFile(partialPath, os.O_CREATE|os.O_WRONLY, 0o644)
	if err != nil {
		writeCode(w, http.StatusInternalServerError, "E_IO")
		return
	}
	if _, err := f.Seek(offset, io.SeekStart); err != nil {
		f.Close()
		writeCode(w, http.StatusInternalServerError, "E_IO")
		return
	}
	n, err := io.Copy(f, r.Body)
	if err != nil {
		f.Close()
		writeCode(w, http.StatusInternalServerError, "E_IO")
		return
	}
	if err := f.Sync(); err != nil {
		f.Close()
		writeCode(w, http.StatusInternalServerError, "E_IO")
		return
	}
	f.Close()
	item.Confirmed = offset + n
	if !s.uploadComplete(up) {
		writeJSON(w, http.StatusOK, map[string]any{"offset": item.Confirmed, "complete": false})
		return
	}
	if err := s.finalize(up); err != nil {
		writeCode(w, http.StatusConflict, "E_HASH")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"offset": item.Confirmed, "complete": true})
}

func (s *Server) handleGetBlob(w http.ResponseWriter, r *http.Request) {
	pairID, role := blobIDs(r.URL.Path)
	paths, err := s.Store.ResourcePaths(pairID)
	if err != nil {
		writeCode(w, http.StatusInternalServerError, "E_INDEX")
		return
	}
	rels, err := s.pathsByRole(pairID)
	if err != nil || rels[role] == "" || !pathutil.IsSafeRelative(rels[role]) {
		_ = paths
		writeCode(w, http.StatusNotFound, "E_NOT_FOUND")
		return
	}
	http.ServeFile(w, r, filepath.Join(s.Store.Root(), filepath.FromSlash(rels[role])))
}

func (s *Server) handleDelete(w http.ResponseWriter, r *http.Request) {
	var body struct {
		PairID string `json:"pairId"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil || body.PairID == "" {
		writeCode(w, http.StatusBadRequest, "E_BODY")
		return
	}
	paths, err := s.Store.ResourcePaths(body.PairID)
	if err != nil {
		writeCode(w, http.StatusInternalServerError, "E_INDEX")
		return
	}
	dirs, err := s.Store.CreatedDirs()
	if err != nil {
		writeCode(w, http.StatusInternalServerError, "E_INDEX")
		return
	}
	records, err := s.Store.Records()
	if err != nil {
		writeCode(w, http.StatusInternalServerError, "E_INDEX")
		return
	}
	var hashes []string
	for _, rec := range records {
		if rec.PairID == body.PairID {
			hashes = syncdecider.HashParts(rec.Resources)
		}
	}
	if err := files.DeleteManaged(s.Store.Root(), paths, dirs); err != nil {
		writeCode(w, http.StatusConflict, "E_DELETE")
		return
	}
	if err := s.Store.MarkDeleted(body.PairID, hashes); err != nil {
		writeCode(w, http.StatusInternalServerError, "E_INDEX")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"deleted": true})
}

func (s *Server) handleAck(w http.ResponseWriter, r *http.Request) {
	var body struct {
		PairID string `json:"pairId"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil || body.PairID == "" {
		writeCode(w, http.StatusBadRequest, "E_BODY")
		return
	}
	if err := s.Store.Align(body.PairID); err != nil {
		writeCode(w, http.StatusInternalServerError, "E_INDEX")
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"acked": true})
}

func (s *Server) auth(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		device, err := s.Store.Device()
		if err != nil || device.Token == "" {
			writeCode(w, http.StatusUnauthorized, "E_AUTH")
			return
		}
		header := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
		if subtle.ConstantTimeCompare([]byte(header), []byte(device.Token)) != 1 {
			writeCode(w, http.StatusUnauthorized, "E_AUTH")
			return
		}
		next(w, r)
	}
}

func (s *Server) desktopRecords() ([]syncdecider.Record, error) {
	previous, err := s.Store.Records()
	if err != nil {
		return nil, err
	}
	known, err := s.Store.KnownFiles()
	if err != nil {
		return nil, err
	}
	return scan.Build(s.Store.Root(), previous, known, s.Store.CachedHash, s.Store.PutHash)
}

func (s *Server) uploadComplete(up *upload) bool {
	if len(up.Roles) == 0 {
		return false
	}
	for _, role := range up.Roles {
		if role.Confirmed != role.Total {
			return false
		}
	}
	return true
}

func (s *Server) finalize(up *upload) error {
	resources := make([]index.SavedResource, 0, len(up.Roles))
	deciderResources := make([]syncdecider.Resource, 0, len(up.Roles))
	album := pathutil.PrimaryAlbum(up.Albums)
	for role, item := range up.Roles {
		partialPath := filepath.Join(s.Store.Root(), ".photosmove", "partials", up.PairID, role+".partial")
		sum, size, err := files.HashFile(partialPath)
		if err != nil || sum != item.SHA256 || size != item.Total {
			_ = os.Remove(partialPath)
			return errors.New("hash mismatch")
		}
		filename, err := pathutil.SanitizeFilename(item.Filename)
		if err != nil {
			return err
		}
		rel, err := s.uniquePath(album, filename, up.PairID)
		if err != nil {
			return err
		}
		dest := filepath.Join(s.Store.Root(), filepath.FromSlash(rel))
		if err := os.MkdirAll(filepath.Dir(dest), 0o755); err != nil {
			return err
		}
		if err := s.Store.AddCreatedDir(pathutil.PrimaryAlbum(up.Albums)); err != nil {
			return err
		}
		f, err := os.Open(partialPath)
		if err != nil {
			return err
		}
		if err := files.WriteAtomic(dest, f); err != nil {
			f.Close()
			return err
		}
		f.Close()
		_ = os.Remove(partialPath)
		resources = append(resources, index.SavedResource{Role: role, SHA256: sum, Size: size, Filename: filename, RelativePath: rel})
		deciderResources = append(deciderResources, syncdecider.Resource{Role: role, SHA256: sum, Size: size, Filename: filename})
	}
	rec := syncdecider.Record{
		PairID: up.PairID, Present: true, LocalGeneration: 1, RemoteAckedLocalGeneration: 1, AppliedRemoteGeneration: 1,
		Resources: deciderResources, AlbumTitles: up.Albums, Favorite: up.Favorite, CreationDate: up.Creation,
	}
	if err := s.Store.SavePair(rec, resources, true); err != nil {
		return err
	}
	s.mu.Lock()
	delete(s.uploads, up.PairID)
	s.mu.Unlock()
	return nil
}

func (s *Server) uniquePath(album, filename, pairID string) (string, error) {
	rel, err := pathutil.JoinRelative(album, filename)
	if err != nil {
		return "", err
	}
	known, err := s.Store.KnownFiles()
	if err != nil {
		return "", err
	}
	taken := map[string]string{}
	for _, file := range known {
		taken[file.RelativePath] = file.PairID
	}
	if owner, ok := taken[rel]; !ok || owner == pairID {
		return rel, nil
	}
	return pathutil.JoinRelative(album, pathutil.CollisionName(filename, pairID))
}

func (s *Server) pathsByRole(pairID string) (map[string]string, error) {
	rows := map[string]string{}
	known, err := s.Store.KnownFiles()
	if err != nil {
		return nil, err
	}
	for _, file := range known {
		if file.PairID == pairID {
			rows[file.Role] = file.RelativePath
		}
	}
	return rows, nil
}

func blobIDs(urlPath string) (string, string) {
	parts := strings.Split(strings.TrimPrefix(urlPath, "/v1/blobs/"), "/")
	if len(parts) != 2 {
		return "", ""
	}
	return parts[0], parts[1]
}

func hashPrefix(path string, n int64, want string) bool {
	if want == "" {
		return false
	}
	f, err := os.Open(path)
	if err != nil {
		return false
	}
	defer f.Close()
	h := sha256.New()
	if _, err := io.CopyN(h, f, n); err != nil {
		return false
	}
	return hex.EncodeToString(h.Sum(nil)) == strings.ToLower(want)
}

func writeCode(w http.ResponseWriter, status int, code string) {
	writeJSON(w, status, map[string]string{"code": code})
}

func writeJSON(w http.ResponseWriter, status int, value any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(value)
}

func clientIP(r *http.Request) string {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return r.RemoteAddr
	}
	return host
}

func newPIN() string {
	n := make([]byte, 2)
	_, _ = rand.Read(n)
	value := int(n[0])<<8 | int(n[1])
	return FormatPIN(strconv.Itoa(value % 10000))
}

func newToken() (string, error) {
	buf := make([]byte, 32)
	if _, err := rand.Read(buf); err != nil {
		return "", err
	}
	return hex.EncodeToString(buf), nil
}

// FormatPIN pads a numeric PIN to 4 digits.
func FormatPIN(pin string) string {
	for len(pin) < 4 {
		pin = "0" + pin
	}
	return pin
}
