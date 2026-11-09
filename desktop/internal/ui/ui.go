package ui

import (
	"embed"
	"encoding/json"
	"io/fs"
	"net/http"
	"os"
	"os/exec"
	"runtime"
	"strings"
)

//go:embed index.html
var pages embed.FS

type FolderApp interface {
	OpenFolder(path string) error
	Status() map[string]any
	Browse() (string, error)
}

func Handler(app FolderApp) http.Handler {
	mux := http.NewServeMux()
	sub, _ := fs.Sub(pages, ".")
	mux.Handle("GET /", http.FileServer(http.FS(sub)))
	mux.HandleFunc("GET /local/status", func(w http.ResponseWriter, r *http.Request) {
		writeJSON(w, app.Status())
	})
	mux.HandleFunc("POST /local/folder", func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			Path string `json:"path"`
		}
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil || strings.TrimSpace(body.Path) == "" {
			http.Error(w, "path required", http.StatusBadRequest)
			return
		}
		if err := app.OpenFolder(strings.TrimSpace(body.Path)); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		writeJSON(w, app.Status())
	})
	mux.HandleFunc("POST /local/browse", func(w http.ResponseWriter, r *http.Request) {
		path, err := app.Browse()
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		if path != "" {
			if err := app.OpenFolder(path); err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
		}
		writeJSON(w, app.Status())
	})
	return mux
}

func BrowseFolder() (string, error) {
	switch runtime.GOOS {
	case "windows":
		out, err := exec.Command("powershell", "-NoProfile", "-Command", "Add-Type -AssemblyName System.Windows.Forms; $d = New-Object System.Windows.Forms.FolderBrowserDialog; if ($d.ShowDialog() -eq 'OK') { $d.SelectedPath }").Output()
		if err != nil {
			return "", err
		}
		return strings.TrimSpace(string(out)), nil
	case "darwin":
		out, err := exec.Command("osascript", "-e", "POSIX path of (choose folder)").Output()
		if err != nil {
			return "", err
		}
		return strings.TrimSpace(string(out)), nil
	default:
		return "", os.ErrInvalid
	}
}

func writeJSON(w http.ResponseWriter, value any) {
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(value)
}
