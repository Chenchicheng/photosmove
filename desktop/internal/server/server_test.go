package server

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"

	"photosmove/desktop/internal/index"
	"photosmove/desktop/internal/syncdecider"
)

func testServer(t *testing.T) (*Server, *index.Store) {
	t.Helper()
	store, err := index.Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { store.Close() })
	srv := New(store)
	srv.PIN = "1234"
	return srv, store
}

func pair(t *testing.T, srv *Server) string {
	t.Helper()
	body := bytes.NewBufferString(`{"protocol":1,"pin":"1234"}`)
	req := httptest.NewRequest(http.MethodPost, "/v1/pair", body)
	rec := httptest.NewRecorder()
	srv.Handler().ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("pair status %d %s", rec.Code, rec.Body.String())
	}
	var resp struct {
		Token string `json:"token"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil {
		t.Fatal(err)
	}
	if len(resp.Token) != 64 {
		t.Fatalf("token length %d", len(resp.Token))
	}
	return resp.Token
}

func authed(req *http.Request, token string) {
	req.Header.Set("Authorization", "Bearer "+token)
}

func TestProtocolMismatch(t *testing.T) {
	srv, _ := testServer(t)
	req := httptest.NewRequest(http.MethodPost, "/v1/pair", bytes.NewBufferString(`{"protocol":2,"pin":"1234"}`))
	rec := httptest.NewRecorder()
	srv.Handler().ServeHTTP(rec, req)
	if rec.Code != http.StatusConflict || !bytes.Contains(rec.Body.Bytes(), []byte("E_PROTOCOL")) {
		t.Fatalf("status %d body %s", rec.Code, rec.Body.String())
	}
}

func TestPINLockout(t *testing.T) {
	srv, _ := testServer(t)
	for i := 0; i < 5; i++ {
		req := httptest.NewRequest(http.MethodPost, "/v1/pair", bytes.NewBufferString(`{"protocol":1,"pin":"0000"}`))
		rec := httptest.NewRecorder()
		srv.Handler().ServeHTTP(rec, req)
		if rec.Code != http.StatusUnauthorized {
			t.Fatalf("attempt %d status %d", i, rec.Code)
		}
	}
	req := httptest.NewRequest(http.MethodPost, "/v1/pair", bytes.NewBufferString(`{"protocol":1,"pin":"1234"}`))
	rec := httptest.NewRecorder()
	srv.Handler().ServeHTTP(rec, req)
	if rec.Code != http.StatusTooManyRequests || !bytes.Contains(rec.Body.Bytes(), []byte("E_LOCKOUT")) {
		t.Fatalf("lockout status %d body %s", rec.Code, rec.Body.String())
	}
}

func TestDeleteFailureLeavesIndex(t *testing.T) {
	srv, store := testServer(t)
	token := pair(t, srv)
	err := store.SavePair(syncdecider.Record{PairID: "p", Present: true, LocalGeneration: 1, Resources: []syncdecider.Resource{{Role: "file", SHA256: "abc", Size: 3, Filename: "a.jpg"}}}, []index.SavedResource{{
		Role: "file", SHA256: "abc", Size: 3, Filename: "a.jpg", RelativePath: "Trip/missing.jpg",
	}}, true)
	if err != nil {
		t.Fatal(err)
	}
	req := httptest.NewRequest(http.MethodPost, "/v1/delete", bytes.NewBufferString(`{"pairId":"p"}`))
	authed(req, token)
	rec := httptest.NewRecorder()
	srv.Handler().ServeHTTP(rec, req)
	if rec.Code != http.StatusConflict || !bytes.Contains(rec.Body.Bytes(), []byte("E_DELETE")) {
		t.Fatalf("status %d body %s", rec.Code, rec.Body.String())
	}
	records, err := store.Records()
	if err != nil {
		t.Fatal(err)
	}
	if len(records) != 1 || !records[0].Present {
		t.Fatalf("index changed after failed delete: %#v", records)
	}
}

func TestUploadRejectsTraversalAndBadHash(t *testing.T) {
	srv, store := testServer(t)
	token := pair(t, srv)
	req := httptest.NewRequest(http.MethodPost, "/v1/reserve", bytes.NewBufferString(`{"pairId":"p","resources":[{"role":"file","filename":"../a.jpg","sha256":"abc","size":1}]}`))
	authed(req, token)
	rec := httptest.NewRecorder()
	srv.Handler().ServeHTTP(rec, req)
	if rec.Code != http.StatusBadRequest || !bytes.Contains(rec.Body.Bytes(), []byte("E_PATH")) {
		t.Fatalf("traversal status %d body %s", rec.Code, rec.Body.String())
	}

	sum := "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824" // sha256("hello")
	req = httptest.NewRequest(http.MethodPost, "/v1/reserve", bytes.NewBufferString(`{"pairId":"p2","albumTitles":["Trip"],"resources":[{"role":"file","filename":"a.jpg","sha256":"`+sum+`","size":5}]}`))
	authed(req, token)
	rec = httptest.NewRecorder()
	srv.Handler().ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("reserve %d %s", rec.Code, rec.Body.String())
	}
	req = httptest.NewRequest(http.MethodPut, "/v1/blobs/p2/file", bytes.NewBufferString("nope!"))
	req.Header.Set("X-Offset", "0")
	authed(req, token)
	rec = httptest.NewRecorder()
	srv.Handler().ServeHTTP(rec, req)
	if rec.Code != http.StatusConflict || !bytes.Contains(rec.Body.Bytes(), []byte("E_HASH")) {
		t.Fatalf("bad hash status %d body %s", rec.Code, rec.Body.String())
	}
	if _, err := os.Stat(filepath.Join(store.Root(), "Trip", "a.jpg")); !os.IsNotExist(err) {
		t.Fatalf("bad upload became a file: %v", err)
	}
}


