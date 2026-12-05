// Command talkback is the Talkback backend: it keeps API keys off the phone,
// mints short-lived realtime voice credentials, reads podcast feeds, and
// collects test reports from the iOS app.
package main

import (
	"crypto/subtle"
	"encoding/json"
	"log"
	"net/http"
	"os"
	"sync"
	"time"
)

type config struct {
	Addr       string
	AppToken   string // bearer token the iOS app sends; not an OpenAI key
	OpenAIKey  string
	OpenAIBase string
	Model      string
	Voice      string
	DataDir    string
}

func main() {
	cfg := config{
		Addr:       ":" + env("PORT", "8080"),
		AppToken:   os.Getenv("TALKBACK_TOKEN"),
		OpenAIKey:  os.Getenv("OPENAI_API_KEY"),
		OpenAIBase: env("OPENAI_BASE_URL", "https://api.openai.com"),
		Model:      env("REALTIME_MODEL", "gpt-realtime-2.1"),
		Voice:      env("REALTIME_VOICE", "marin"),
		DataDir:    env("DATA_DIR", "data"),
	}
	if cfg.AppToken == "" || cfg.OpenAIKey == "" {
		log.Fatal("TALKBACK_TOKEN and OPENAI_API_KEY must be set")
	}
	srv := &http.Server{
		Addr:              cfg.Addr,
		Handler:           newServer(cfg).routes(),
		ReadHeaderTimeout: 10 * time.Second,
	}
	log.Printf("talkback listening on %s (model %s)", cfg.Addr, cfg.Model)
	log.Fatal(srv.ListenAndServe())
}

func env(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}

type server struct {
	cfg    config
	client *http.Client

	mintMu sync.Mutex
	mints  []time.Time

	reportsMu sync.Mutex
}

func newServer(cfg config) *server {
	return &server{cfg: cfg, client: &http.Client{Timeout: 20 * time.Second}}
}

func (s *server) routes() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) {
		w.Write([]byte("ok\n"))
	})
	mux.Handle("POST /realtime/token", s.auth(s.handleToken))
	mux.Handle("GET /episodes", s.auth(s.handleEpisodes))
	mux.Handle("POST /spike/reports", s.auth(s.handleReportPost))
	mux.Handle("GET /spike/reports", s.auth(s.handleReportList))
	return logRequests(mux)
}

func (s *server) auth(h http.HandlerFunc) http.Handler {
	want := []byte("Bearer " + s.cfg.AppToken)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if subtle.ConstantTimeCompare([]byte(r.Header.Get("Authorization")), want) != 1 {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		h(w, r)
	})
}

func logRequests(h http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		rec := &statusRecorder{ResponseWriter: w, status: http.StatusOK}
		h.ServeHTTP(rec, r)
		if r.URL.Path != "/healthz" {
			log.Printf("%s %s %d %s", r.Method, r.URL.Path, rec.status, time.Since(start).Round(time.Millisecond))
		}
	})
}

type statusRecorder struct {
	http.ResponseWriter
	status int
}

func (r *statusRecorder) WriteHeader(status int) {
	r.status = status
	r.ResponseWriter.WriteHeader(status)
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	json.NewEncoder(w).Encode(v)
}
