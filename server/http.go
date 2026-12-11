package main

// http/send sends one HTTP request for devtools-http and replies with
// the response.  Like query/execute, it takes a runId, which
// query/cancel cancels, and a timeoutMs.  Redirects are followed; the
// reply has the URL that answered.  A body that is not UTF-8 comes back
// in base64, with binary set.  userAgent is the User-Agent sent when the
// headers have none, "" for none; without it, Go's default is sent.

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
)

// defaultMaxBodyBytes is how much of a response body is read when the
// request does not say; the rest is dropped and truncated set.
const defaultMaxBodyBytes = 10 << 20

type sendParams struct {
	RunID        string      `json:"runId"`
	Method       string      `json:"method"`
	URL          string      `json:"url"`
	Headers      [][2]string `json:"headers"`
	Body         string      `json:"body"`
	TimeoutMs    int64       `json:"timeoutMs"`
	Insecure     bool        `json:"insecure"`
	MaxBodyBytes int64       `json:"maxBodyBytes"`
	UserAgent    *string     `json:"userAgent"`
}

func newHTTPClient(insecure bool) *http.Client {
	transport := http.DefaultTransport.(*http.Transport).Clone()
	if insecure {
		transport.TLSClientConfig = &tls.Config{InsecureSkipVerify: true}
	}
	return &http.Client{Transport: transport}
}

var (
	httpClient         = newHTTPClient(false)
	insecureHTTPClient = newHTTPClient(true)
)

func (s *server) send(ctx context.Context, raw json.RawMessage) (any, error) {
	var params sendParams
	if err := decodeParams(raw, &params); err != nil {
		return nil, err
	}
	if err := checkTimeout(params.TimeoutMs); err != nil {
		return nil, err
	}
	target, err := url.Parse(params.URL)
	if err != nil || (target.Scheme != "http" && target.Scheme != "https") || target.Host == "" {
		return nil, &rpcError{Code: codeInvalidParams, Message: "not an http or https URL: " + params.URL}
	}
	method := strings.ToUpper(params.Method)
	if method == "" {
		method = http.MethodGet
	}
	maxBody := params.MaxBodyBytes
	if maxBody <= 0 {
		maxBody = defaultMaxBodyBytes
	}

	ctx, done := s.startRun(ctx, params.RunID)
	defer done()
	ctx, cancel := withTimeout(ctx, params.TimeoutMs)
	defer cancel()

	var body io.Reader
	if params.Body != "" {
		body = strings.NewReader(params.Body)
	}
	req, err := http.NewRequestWithContext(ctx, method, target.String(), body)
	if err != nil {
		return nil, &rpcError{Code: codeInvalidParams, Message: err.Error()}
	}
	for _, header := range params.Headers {
		if strings.EqualFold(header[0], "Host") {
			req.Host = header[1]
		} else {
			req.Header.Add(header[0], header[1])
		}
	}
	// net/http sends no User-Agent for an empty one, not even its own.
	if _, ok := req.Header["User-Agent"]; !ok && params.UserAgent != nil {
		req.Header.Set("User-Agent", *params.UserAgent)
	}

	client := httpClient
	if params.Insecure {
		client = insecureHTTPClient
	}
	started := time.Now()
	resp, err := client.Do(req)
	if err != nil {
		return nil, httpError(ctx, err, params.TimeoutMs)
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(io.LimitReader(resp.Body, maxBody+1))
	if err != nil {
		return nil, httpError(ctx, err, params.TimeoutMs)
	}
	elapsed := time.Since(started)
	truncated := int64(len(data)) > maxBody
	if truncated {
		data = data[:maxBody]
	}

	reply := map[string]any{
		"status":     resp.StatusCode,
		"statusText": strings.TrimSpace(strings.TrimPrefix(resp.Status, strconv.Itoa(resp.StatusCode))),
		"proto":      resp.Proto,
		"headers":    responseHeaders(resp.Header),
		"size":       len(data),
		"truncated":  truncated,
		"elapsedMs":  elapsed.Milliseconds(),
		"url":        resp.Request.URL.String(),
	}
	// A body cut in the middle of a character is still text.
	if utf8.Valid(data) || (truncated && utf8.Valid(trimPartialRune(data))) {
		reply["body"] = string(bytes.ToValidUTF8(data, nil))
		reply["binary"] = false
	} else {
		reply["body"] = base64.StdEncoding.EncodeToString(data)
		reply["binary"] = true
	}
	return reply, nil
}

// trimPartialRune drops the bytes of an incomplete character at the end
// of data.
func trimPartialRune(data []byte) []byte {
	for i := 1; i < utf8.UTFMax && i <= len(data); i++ {
		if utf8.RuneStart(data[len(data)-i]) {
			if !utf8.FullRune(data[len(data)-i:]) {
				return data[:len(data)-i]
			}
			break
		}
	}
	return data
}

// responseHeaders returns the headers as [name, value] pairs, sorted by
// name, a header given several times once per value.
func responseHeaders(header http.Header) [][2]string {
	names := make([]string, 0, len(header))
	for name := range header {
		names = append(names, name)
	}
	sort.Strings(names)
	pairs := [][2]string{}
	for _, name := range names {
		for _, value := range header[name] {
			pairs = append(pairs, [2]string{name, value})
		}
	}
	return pairs
}

// httpError returns the reply for err, the error of a request under ctx
// with a timeout of ms milliseconds, saying whether the timeout or
// query/cancel stopped it.
func httpError(ctx context.Context, err error, ms int64) *rpcError {
	switch {
	case ms > 0 && errors.Is(ctx.Err(), context.DeadlineExceeded):
		return &rpcError{Code: codeHTTPError, Message: "request timed out (devtools timeout " + formatTimeout(ms) + ")",
			Data: map[string]any{"timeout": true}}
	case errors.Is(ctx.Err(), context.Canceled):
		return &rpcError{Code: codeHTTPError, Message: "request cancelled", Data: map[string]any{"cancelled": true}}
	}
	return &rpcError{Code: codeHTTPError, Message: err.Error()}
}
