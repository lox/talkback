package main

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestTokenMintsSecretWithEpisodeContext(t *testing.T) {
	var upstreamBody map[string]any
	openai := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/v1/realtime/client_secrets" || r.Header.Get("Authorization") != "Bearer sk-server" {
			t.Errorf("unexpected upstream request %s %q", r.URL.Path, r.Header.Get("Authorization"))
		}
		json.NewDecoder(r.Body).Decode(&upstreamBody)
		w.Write([]byte(`{"value":"ek_123","expires_at":1765000000,"session":{}}`))
	}))
	defer openai.Close()

	srv := httptest.NewServer(newServer(config{
		AppToken: "phone-token", OpenAIKey: "sk-server", OpenAIBase: openai.URL,
		Model: "gpt-realtime-2.1", Voice: "marin", DataDir: t.TempDir(),
	}).routes())
	defer srv.Close()

	ctx := `{"show":"Dwarkesh Podcast","title":"How great powers lose wars","speakers":"Sarah Paine","position_seconds":2530,"duration_seconds":7380}`

	// Without the app token, nothing is minted.
	resp, _ := http.Post(srv.URL+"/realtime/token", "application/json", strings.NewReader(ctx))
	if resp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("unauthenticated status = %d, want 401", resp.StatusCode)
	}

	req, _ := http.NewRequest(http.MethodPost, srv.URL+"/realtime/token", strings.NewReader(ctx))
	req.Header.Set("Authorization", "Bearer phone-token")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	raw, _ := io.ReadAll(resp.Body)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("status = %d: %s", resp.StatusCode, raw)
	}
	var got map[string]any
	json.Unmarshal(raw, &got)
	if got["value"] != "ek_123" || got["model"] != "gpt-realtime-2.1" {
		t.Errorf("response = %s", raw)
	}
	if strings.Contains(string(raw), "sk-server") {
		t.Errorf("response leaks the server key: %s", raw)
	}

	session := upstreamBody["session"].(map[string]any)
	instr := session["instructions"].(string)
	for _, want := range []string{`"How great powers lose wars"`, "Dwarkesh Podcast", "Sarah Paine", "at 42:10 of 2:03:00"} {
		if !strings.Contains(instr, want) {
			t.Errorf("instructions missing %q:\n%s", want, instr)
		}
	}
	if session["model"] != "gpt-realtime-2.1" {
		t.Errorf("session model = %v", session["model"])
	}

	// A session opened ahead of Talk has no position yet; the app adds it later.
	early := instructions(episodeContext{Show: "Dwarkesh Podcast", Title: "How great powers lose wars", DurationSeconds: 7380})
	if strings.Contains(early, "0:00") || strings.Contains(early, " at ") {
		t.Errorf("instructions without a position mention one:\n%s", early)
	}
}

func TestParseFeed(t *testing.T) {
	feed := `<?xml version="1.0"?>
<rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd" xmlns:podcast="https://podcastindex.org/namespace/1.0">
<channel>
  <title>Dwarkesh Podcast</title>
  <itunes:author>Dwarkesh Patel</itunes:author>
  <image><title>Image title</title></image>
  <item>
    <itunes:title>Short title</itunes:title>
    <title>Sarah Paine – How great powers lose wars</title>
    <itunes:duration>2:03:00</itunes:duration>
    <podcast:person role="host">Dwarkesh Patel</podcast:person>
    <podcast:person role="guest">Sarah Paine</podcast:person>
    <podcast:person role="producer">Someone Else</podcast:person>
    <enclosure url="https://example.com/a.mp3" type="audio/mpeg"/>
  </item>
  <item><title>Trailer without audio</title></item>
  <item>
    <title>Older episode</title>
    <itunes:duration>754</itunes:duration>
    <enclosure url="https://example.com/b.mp3" type="audio/mpeg"/>
  </item>
</channel>
</rss>`
	eps, err := parseFeed(strings.NewReader(feed))
	if err != nil {
		t.Fatal(err)
	}
	if len(eps) != 2 {
		t.Fatalf("got %d episodes, want 2: %+v", len(eps), eps)
	}
	want := episode{Show: "Dwarkesh Podcast", Title: "Sarah Paine – How great powers lose wars", Speakers: "Dwarkesh Patel, Sarah Paine", AudioURL: "https://example.com/a.mp3", DurationSeconds: 7380}
	if eps[0] != want {
		t.Errorf("first episode = %+v\nwant %+v", eps[0], want)
	}
	if eps[1].Speakers != "Dwarkesh Patel" || eps[1].DurationSeconds != 754 {
		t.Errorf("second episode = %+v", eps[1])
	}
}
