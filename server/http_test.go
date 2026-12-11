package main

import (
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

type sendReply struct {
	Status     int         `json:"status"`
	StatusText string      `json:"statusText"`
	Proto      string      `json:"proto"`
	Headers    [][2]string `json:"headers"`
	Body       string      `json:"body"`
	Binary     bool        `json:"binary"`
	Truncated  bool        `json:"truncated"`
	Size       int         `json:"size"`
	URL        string      `json:"url"`
}

func decodeSend(t *testing.T, r reply) sendReply {
	t.Helper()
	if r.Error != nil {
		t.Fatalf("http/send: %+v", r.Error)
	}
	var got sendReply
	if err := json.Unmarshal(r.Result, &got); err != nil {
		t.Fatal(err)
	}
	return got
}

func header(pairs [][2]string, name string) string {
	for _, pair := range pairs {
		if pair[0] == name {
			return pair[1]
		}
	}
	return ""
}

// The request goes as given, method, headers and body, and the reply
// has the response's status, headers and body.
func TestSendEchoes(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		w.Header().Set("Content-Type", "application/json")
		w.Header().Add("X-Many", "a")
		w.Header().Add("X-Many", "b")
		w.WriteHeader(http.StatusCreated)
		json.NewEncoder(w).Encode(map[string]string{
			"method": r.Method, "path": r.URL.RequestURI(), "auth": r.Header.Get("Authorization"),
			"host": r.Host, "body": string(body),
		})
	}))
	defer ts.Close()
	c := startServer(t)
	got := decodeSend(t, c.call("http/send", map[string]any{
		"method":  "post",
		"url":     ts.URL + "/orders?x=1",
		"headers": [][2]string{{"Authorization", "Bearer t0k"}, {"Host", "api.test"}},
		"body":    `{"customer":"acme"}`,
	}))
	if got.Status != 201 || got.StatusText != "Created" || got.Proto != "HTTP/1.1" || got.Binary || got.Truncated {
		t.Fatalf("unexpected reply %+v", got)
	}
	if header(got.Headers, "Content-Type") != "application/json" {
		t.Errorf("headers %v", got.Headers)
	}
	var many []string
	for _, pair := range got.Headers {
		if pair[0] == "X-Many" {
			many = append(many, pair[1])
		}
	}
	if strings.Join(many, ",") != "a,b" {
		t.Errorf("repeated header: %v", got.Headers)
	}
	var echo map[string]string
	if err := json.Unmarshal([]byte(got.Body), &echo); err != nil {
		t.Fatal(err)
	}
	want := map[string]string{"method": "POST", "path": "/orders?x=1", "auth": "Bearer t0k",
		"host": "api.test", "body": `{"customer":"acme"}`}
	for key, value := range want {
		if echo[key] != value {
			t.Errorf("%s: got %q, want %q", key, echo[key], value)
		}
	}
	if got.Size != len(got.Body) || got.URL != ts.URL+"/orders?x=1" {
		t.Errorf("size %d, url %s", got.Size, got.URL)
	}
}

func TestSendFollowsRedirects(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/old" {
			http.Redirect(w, r, "/new", http.StatusFound)
			return
		}
		io.WriteString(w, "here")
	}))
	defer ts.Close()
	got := decodeSend(t, startServer(t).call("http/send", map[string]any{"url": ts.URL + "/old"}))
	if got.Status != 200 || got.Body != "here" || got.URL != ts.URL+"/new" {
		t.Fatalf("unexpected reply %+v", got)
	}
}

func TestSendBinaryAndTruncated(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/binary":
			w.Write([]byte{0xff, 0xfe, 0x00, 0x01})
		case "/long":
			io.WriteString(w, strings.Repeat("x", 100))
		case "/accent":
			io.WriteString(w, "aé")
		}
	}))
	defer ts.Close()
	c := startServer(t)
	got := decodeSend(t, c.call("http/send", map[string]any{"url": ts.URL + "/binary"}))
	if decoded, _ := base64.StdEncoding.DecodeString(got.Body); !got.Binary || string(decoded) != "\xff\xfe\x00\x01" {
		t.Errorf("binary body: %+v", got)
	}
	got = decodeSend(t, c.call("http/send", map[string]any{"url": ts.URL + "/long", "maxBodyBytes": 10}))
	if !got.Truncated || got.Body != strings.Repeat("x", 10) || got.Size != 10 {
		t.Errorf("truncated body: %+v", got)
	}
	// Cut inside é: still text, without the broken character.
	got = decodeSend(t, c.call("http/send", map[string]any{"url": ts.URL + "/accent", "maxBodyBytes": 2}))
	if got.Binary || !got.Truncated || got.Body != "a" {
		t.Errorf("body cut in a character: %+v", got)
	}
}

func TestSendTimeout(t *testing.T) {
	release := make(chan struct{})
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		select {
		case <-release:
		case <-r.Context().Done():
		}
	}))
	defer ts.Close()
	defer close(release)
	started := time.Now()
	r := startServer(t).call("http/send", map[string]any{"url": ts.URL, "timeoutMs": 200})
	if r.Error == nil || r.Error.Code != codeHTTPError || r.Error.Message != "request timed out (devtools timeout 200ms)" {
		t.Fatalf("timed out request: %s %+v", r.Result, r.Error)
	}
	if elapsed := time.Since(started); elapsed > 3*time.Second {
		t.Errorf("the timeout took %v", elapsed)
	}
}

func TestSendCancel(t *testing.T) {
	release := make(chan struct{})
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		select {
		case <-release:
		case <-r.Context().Done():
		}
	}))
	defer ts.Close()
	defer close(release)
	c := startServer(t)
	run, _ := runAndCancel(t, c, "http/send", map[string]any{"url": ts.URL})
	if run.Error == nil || run.Error.Code != codeHTTPError || run.Error.Message != "request cancelled" {
		t.Fatalf("cancelled request: %s %+v", run.Result, run.Error)
	}
}

func TestSendErrors(t *testing.T) {
	c := startServer(t)
	for _, params := range []map[string]any{
		{"url": "ftp://example.com/"},
		{"url": "/relative"},
		{"url": "http://example.com/", "method": "BAD METHOD"},
		{"url": "http://example.com/", "timeoutMs": -1},
	} {
		if r := c.call("http/send", params); r.Error == nil || r.Error.Code != codeInvalidParams {
			t.Errorf("%v: got %s %+v, want invalid params", params, r.Result, r.Error)
		}
	}
	// Nothing listens there.
	ts := httptest.NewServer(http.NotFoundHandler())
	addr := ts.URL
	ts.Close()
	if r := c.call("http/send", map[string]any{"url": addr}); r.Error == nil || r.Error.Code != codeHTTPError ||
		!strings.Contains(r.Error.Message, "connection refused") {
		t.Errorf("unreachable server: %s %+v", r.Result, r.Error)
	}
}

// userAgent is sent when the headers have no User-Agent; "" sends none,
// over HTTP/1.1 and HTTP/2, where Go would send its own.
func TestSendUserAgent(t *testing.T) {
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if values, ok := r.Header["User-Agent"]; ok {
			io.WriteString(w, "sent "+strings.Join(values, ","))
		} else {
			io.WriteString(w, "none")
		}
	})
	plain := httptest.NewServer(handler)
	defer plain.Close()
	h2 := httptest.NewUnstartedServer(handler)
	h2.EnableHTTP2 = true
	h2.StartTLS()
	defer h2.Close()
	c := startServer(t)
	for _, ts := range []struct {
		url, proto, goDefault string
	}{
		{plain.URL, "HTTP/1.1", "Go-http-client/1.1"},
		{h2.URL, "HTTP/2.0", "Go-http-client/2.0"},
	} {
		for _, test := range []struct {
			params map[string]any
			want   string
		}{
			{map[string]any{}, "sent " + ts.goDefault},
			{map[string]any{"userAgent": "devtools/1.2"}, "sent devtools/1.2"},
			{map[string]any{"userAgent": ""}, "none"},
			{map[string]any{"userAgent": "devtools/1.2", "headers": [][2]string{{"user-agent", "mine"}}}, "sent mine"},
			{map[string]any{"headers": [][2]string{{"User-Agent", ""}}}, "none"},
		} {
			params := map[string]any{"url": ts.url, "insecure": true}
			for key, value := range test.params {
				params[key] = value
			}
			got := decodeSend(t, c.call("http/send", params))
			if got.Proto != ts.proto || got.Body != test.want {
				t.Errorf("%v over %s: got %s %q, want %q", test.params, ts.proto, got.Proto, got.Body, test.want)
			}
		}
	}
}
