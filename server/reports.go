package main

import (
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"net/http"
	"os"
	"path/filepath"
	"time"
)

// handleReportPost appends one Talk test record from the phone to
// reports.jsonl in the data directory (a Fly volume in production).
func (s *server) handleReportPost(w http.ResponseWriter, r *http.Request) {
	raw, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 256<<10))
	if err != nil || !json.Valid(raw) {
		http.Error(w, "report must be JSON", http.StatusBadRequest)
		return
	}
	line, _ := json.Marshal(map[string]any{
		"received_at": time.Now().UTC(),
		"report":      json.RawMessage(raw),
	})
	s.reportsMu.Lock()
	defer s.reportsMu.Unlock()
	if err := os.MkdirAll(s.cfg.DataDir, 0o755); err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	f, err := os.OpenFile(s.reportsPath(), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644)
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	defer f.Close()
	if _, err := f.Write(append(line, '\n')); err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// handleReportList returns every stored report as JSON lines.
func (s *server) handleReportList(w http.ResponseWriter, r *http.Request) {
	s.reportsMu.Lock()
	defer s.reportsMu.Unlock()
	w.Header().Set("Content-Type", "application/x-ndjson")
	f, err := os.Open(s.reportsPath())
	if errors.Is(err, fs.ErrNotExist) {
		return
	}
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	defer f.Close()
	io.Copy(w, f)
}

func (s *server) reportsPath() string {
	return filepath.Join(s.cfg.DataDir, "reports.jsonl")
}
