package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"strings"
	"time"
)

// episodeContext is what the phone knows about the paused episode.
type episodeContext struct {
	Show            string  `json:"show"`
	Title           string  `json:"title"`
	Speakers        string  `json:"speakers"`
	PositionSeconds float64 `json:"position_seconds"`
	DurationSeconds float64 `json:"duration_seconds"`
}

// Sessions are also opened ahead of each Talk and reopened when they drop.
const mintsPerHour = 120

// handleToken mints a short-lived OpenAI Realtime client secret with the
// session config (prompt, voice, turn detection, tools) chosen here, so the
// phone never holds the API key and the config can change without a new build.
func (s *server) handleToken(w http.ResponseWriter, r *http.Request) {
	var ctx episodeContext
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 16<<10)).Decode(&ctx); err != nil && !errors.Is(err, io.EOF) {
		http.Error(w, "invalid episode context", http.StatusBadRequest)
		return
	}
	if !s.allowMint(time.Now()) {
		http.Error(w, "too many voice sessions this hour", http.StatusTooManyRequests)
		return
	}

	body, _ := json.Marshal(map[string]any{
		// The secret only has to open one session, straight away.
		"expires_after": map[string]any{"anchor": "created_at", "seconds": 60},
		"session":       s.sessionConfig(ctx),
	})
	req, err := http.NewRequestWithContext(r.Context(), http.MethodPost, s.cfg.OpenAIBase+"/v1/realtime/client_secrets", bytes.NewReader(body))
	if err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	req.Header.Set("Authorization", "Bearer "+s.cfg.OpenAIKey)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("OpenAI-Safety-Identifier", "talkback-owner")

	resp, err := s.client.Do(req)
	if err != nil {
		log.Printf("mint: %v", err)
		http.Error(w, "could not reach OpenAI", http.StatusBadGateway)
		return
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode != http.StatusOK {
		log.Printf("mint: OpenAI returned %d: %s", resp.StatusCode, raw)
		http.Error(w, fmt.Sprintf("OpenAI returned %d", resp.StatusCode), http.StatusBadGateway)
		return
	}
	var secret struct {
		Value     string `json:"value"`
		ExpiresAt int64  `json:"expires_at"`
	}
	if err := json.Unmarshal(raw, &secret); err != nil || secret.Value == "" {
		log.Printf("mint: unexpected response: %s", raw)
		http.Error(w, "unexpected response from OpenAI", http.StatusBadGateway)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"value":      secret.Value,
		"expires_at": secret.ExpiresAt,
		"model":      s.cfg.Model,
	})
}

func (s *server) allowMint(now time.Time) bool {
	s.mintMu.Lock()
	defer s.mintMu.Unlock()
	recent := s.mints[:0]
	for _, t := range s.mints {
		if now.Sub(t) < time.Hour {
			recent = append(recent, t)
		}
	}
	s.mints = recent
	if len(s.mints) >= mintsPerHour {
		return false
	}
	s.mints = append(s.mints, now)
	return true
}

func (s *server) sessionConfig(ctx episodeContext) map[string]any {
	pcm := map[string]any{"type": "audio/pcm", "rate": 24000}
	return map[string]any{
		"type":              "realtime",
		"model":             s.cfg.Model,
		"instructions":      instructions(ctx),
		"output_modalities": []string{"audio"},
		"audio": map[string]any{
			"input": map[string]any{
				"format": pcm,
				// The car's cabin microphones are far from the driver.
				"noise_reduction": map[string]any{"type": "far_field"},
				// Transcribes what the model heard, so lox can judge it once parked.
				"transcription": map[string]any{"model": "gpt-transcribe"},
				"turn_detection": map[string]any{
					"type":                "server_vad",
					"threshold":           0.6,
					"silence_duration_ms": 700,
					"create_response":     true,
					"interrupt_response":  true,
				},
			},
			"output": map[string]any{"format": pcm, "voice": s.cfg.Voice},
		},
		"tools": []any{map[string]any{
			"type":        "function",
			"name":        "resume",
			"description": "Resume the podcast. Call when the listener says to carry on, go back to the episode, or that they are done.",
			"parameters":  map[string]any{"type": "object", "properties": map[string]any{}},
		}},
		"tool_choice": "auto",
	}
}

func instructions(ctx episodeContext) string {
	var b strings.Builder
	b.WriteString(`You are Talkback, the voice inside a podcast player. The listener is driving and has paused the episode to ask you something.

Answer in one to three short spoken sentences, then stop. Speak plainly; never read out lists, links or formatting.
If you could not make out what they said, say so in a few words and ask them to repeat it. Don't guess.
You don't have the transcript yet, so answer from what you know about the show and its guests, and say when you're unsure. Don't reveal anything about what happens later in this episode.
When the listener says to carry on, go back, resume, or that they're done, say "Back to it." and call the resume tool.`)
	if ctx.Title != "" {
		fmt.Fprintf(&b, "\n\nThey are listening to %q", ctx.Title)
		if ctx.Show != "" {
			fmt.Fprintf(&b, " from %s", ctx.Show)
		}
		if ctx.Speakers != "" {
			fmt.Fprintf(&b, ", with %s", ctx.Speakers)
		}
		// Sessions opened ahead of Talk have no position yet; the app sends it when Talk is tapped.
		if ctx.PositionSeconds > 0 {
			fmt.Fprintf(&b, ", at %s", clock(ctx.PositionSeconds))
			if ctx.DurationSeconds > 0 {
				fmt.Fprintf(&b, " of %s", clock(ctx.DurationSeconds))
			}
		}
		b.WriteString(".")
	}
	return b.String()
}

func clock(seconds float64) string {
	t := int(seconds)
	if t >= 3600 {
		return fmt.Sprintf("%d:%02d:%02d", t/3600, t/60%60, t%60)
	}
	return fmt.Sprintf("%d:%02d", t/60, t%60)
}
