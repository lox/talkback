package main

import (
	"encoding/xml"
	"fmt"
	"io"
	"log"
	"net/http"
	"strconv"
	"strings"
)

type episode struct {
	Show            string  `json:"show"`
	Title           string  `json:"title"`
	Speakers        string  `json:"speakers"`
	AudioURL        string  `json:"audio_url"`
	DurationSeconds float64 `json:"duration_seconds"`
	Published       string  `json:"published"`
}

const maxEpisodes = 25

func (s *server) handleEpisodes(w http.ResponseWriter, r *http.Request) {
	feed := r.URL.Query().Get("feed")
	if !strings.HasPrefix(feed, "https://") && !strings.HasPrefix(feed, "http://") {
		http.Error(w, "feed must be an http(s) URL", http.StatusBadRequest)
		return
	}
	req, err := http.NewRequestWithContext(r.Context(), http.MethodGet, feed, nil)
	if err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	req.Header.Set("User-Agent", "Talkback/0.1")
	resp, err := s.client.Do(req)
	if err != nil {
		log.Printf("feed: %v", err)
		http.Error(w, "could not fetch feed", http.StatusBadGateway)
		return
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		http.Error(w, fmt.Sprintf("feed returned %d", resp.StatusCode), http.StatusBadGateway)
		return
	}
	episodes, err := parseFeed(io.LimitReader(resp.Body, 32<<20))
	if err != nil {
		http.Error(w, "could not parse feed: "+err.Error(), http.StatusBadGateway)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"episodes": episodes})
}

// rssTitles collects every <title>, because encoding/xml also matches
// itunes:title for an un-namespaced tag; the plain RSS title wins.
type rssTitles []struct {
	XMLName xml.Name
	Value   string `xml:",chardata"`
}

func (t rssTitles) String() string {
	for _, v := range t {
		if v.XMLName.Space == "" {
			return strings.TrimSpace(v.Value)
		}
	}
	if len(t) > 0 {
		return strings.TrimSpace(t[0].Value)
	}
	return ""
}

type rssItem struct {
	Title     rssTitles `xml:"title"`
	PubDate   string    `xml:"pubDate"`
	Duration  string    `xml:"http://www.itunes.com/dtds/podcast-1.0.dtd duration"`
	Author    string    `xml:"http://www.itunes.com/dtds/podcast-1.0.dtd author"`
	Enclosure struct {
		URL string `xml:"url,attr"`
	} `xml:"enclosure"`
	Persons []struct {
		Name string `xml:",chardata"`
		Role string `xml:"role,attr"`
	} `xml:"https://podcastindex.org/namespace/1.0 person"`
}

// parseFeed returns the newest playable episodes in an RSS podcast feed.
func parseFeed(r io.Reader) ([]episode, error) {
	var doc struct {
		Channel struct {
			Title  rssTitles `xml:"title"`
			Author string    `xml:"http://www.itunes.com/dtds/podcast-1.0.dtd author"`
			Items  []rssItem `xml:"item"`
		} `xml:"channel"`
	}
	if err := xml.NewDecoder(r).Decode(&doc); err != nil {
		return nil, err
	}
	ch := doc.Channel
	var out []episode
	for _, it := range ch.Items {
		if it.Enclosure.URL == "" {
			continue
		}
		var people []string
		for _, p := range it.Persons {
			if p.Role == "" || strings.EqualFold(p.Role, "host") || strings.EqualFold(p.Role, "guest") {
				people = append(people, strings.TrimSpace(p.Name))
			}
		}
		speakers := strings.Join(people, ", ")
		if speakers == "" {
			speakers = firstNonEmpty(it.Author, ch.Author)
		}
		out = append(out, episode{
			Show:            ch.Title.String(),
			Title:           it.Title.String(),
			Speakers:        strings.TrimSpace(speakers),
			AudioURL:        it.Enclosure.URL,
			DurationSeconds: parseDuration(it.Duration),
			Published:       strings.TrimSpace(it.PubDate),
		})
		if len(out) == maxEpisodes {
			break
		}
	}
	return out, nil
}

// parseDuration reads itunes:duration, which is seconds, MM:SS or HH:MM:SS.
func parseDuration(s string) float64 {
	total := 0.0
	for _, part := range strings.Split(strings.TrimSpace(s), ":") {
		n, err := strconv.ParseFloat(part, 64)
		if err != nil {
			return 0
		}
		total = total*60 + n
	}
	return total
}

func firstNonEmpty(values ...string) string {
	for _, v := range values {
		if strings.TrimSpace(v) != "" {
			return v
		}
	}
	return ""
}
