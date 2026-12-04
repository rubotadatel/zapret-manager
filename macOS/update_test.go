package main

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"testing"
)

type fakeUpdateTransport func(*http.Request) (*http.Response, error)

func (transport fakeUpdateTransport) RoundTrip(request *http.Request) (*http.Response, error) {
	return transport(request)
}

func updateFixture(tag string) githubRelease {
	draft, prerelease := false, false
	return githubRelease{
		Tag: tag, Draft: &draft, Prerelease: &prerelease,
		Assets: []githubAsset{{
			Name: macAssetName, State: "uploaded", Size: 42,
			Digest: "sha256:" + strings.Repeat("AB", 32),
			URL:    releaseBase + "download/" + tag + "/" + macAssetName,
		}},
	}
}

func TestMacUpdateSelectsNewestMatchingStableRelease(t *testing.T) {
	older := updateFixture("v1.9.40")
	generic := updateFixture("v1.10.0")
	platform := updateFixture("macos-v1.10.0")
	windows := updateFixture("v80.0.0")
	windows.Assets[0].Name = "ZapretManager.exe"
	draft := updateFixture("macos-v4.0.0")
	*draft.Draft = true
	prerelease := updateFixture("macos-v3.0.0")
	*prerelease.Prerelease = true
	invalidHash := updateFixture("macos-v7.0.0")
	invalidHash.Assets[0].Digest = "sha256:" + strings.Repeat("G", 64)
	foreignAsset := updateFixture("macos-v6.0.0")
	foreignAsset.Assets[0].URL = "https://attacker.invalid/" + macAssetName
	stageTag := updateFixture("macos-v9.0.0-rc.1")
	missingFlag := updateFixture("macos-v9.0.1")
	missingFlag.Draft = nil
	unfinished := updateFixture("macos-v8.0.0")
	unfinished.Assets[0].State = "new"
	noSize := updateFixture("macos-v8.1.0")
	noSize.Assets[0].Size = 0
	pageOne := []githubRelease{
		older, generic, windows, draft, prerelease, invalidHash, foreignAsset, stageTag, missingFlag, unfinished, noSize,
	}
	for len(pageOne) < updatePageLen {
		pageOne = append(pageOne, githubRelease{Tag: "windows-v90.0.0"})
	}
	pages := map[string][]githubRelease{"1": pageOne, "2": {platform}}
	var queries []string
	transport := fakeUpdateTransport(func(request *http.Request) (*http.Response, error) {
		if request.Method != "GET" || request.URL.Scheme != "https" || request.URL.Host != "api.github.com" ||
			request.URL.Path != "/repos/rubotadatel/zapret-manager/releases" ||
			request.URL.Query().Get("per_page") != "100" || request.Header.Get("Authorization") != "" ||
			request.Header.Get("Accept") != "application/vnd.github+json" {
			t.Fatalf("unexpected GitHub request: %s", request.URL)
		}
		page := request.URL.Query().Get("page")
		fixture, ok := pages[page]
		if !ok {
			t.Fatalf("unexpected page %q", page)
		}
		queries = append(queries, page)
		data, err := json.Marshal(fixture)
		if err != nil {
			return nil, err
		}
		return &http.Response{StatusCode: http.StatusOK, Body: io.NopCloser(bytes.NewReader(data))}, nil
	})
	update, err := checkMacUpdate(context.Background(), "1.0.1", transport)
	if err != nil || update.Installed != "1.0.1" || !update.Available || update.Release == nil {
		t.Fatalf("expected an available update, got %+v, %v", update, err)
	}
	if update.Release.Version != "1.10.0" || update.Release.SHA256 != strings.Repeat("ab", 32) ||
		update.Release.ReleaseURL != releaseBase+"tag/macos-v1.10.0" {
		t.Fatalf("incorrect update metadata: %+v", update.Release)
	}
	if strings.Join(queries, ",") != "1,2" {
		t.Fatalf("unexpected release pagination: %v", queries)
	}
}

func TestMacUpdateDoesNotOfferDowngradesOrUntaggedBuilds(t *testing.T) {
	for _, test := range []struct {
		name    string
		release githubRelease
		wanted  bool
	}{
		{"same", updateFixture("v1.0.1"), true},
		{"older", updateFixture("macos-v1.0.0"), true},
		{"windows tag", updateFixture("windows-v2.0.0"), false},
		{"malformed version", updateFixture("macos-v2.00.0"), false},
	} {
		t.Run(test.name, func(t *testing.T) {
			data, err := json.Marshal([]githubRelease{test.release})
			if err != nil {
				t.Fatal(err)
			}
			transport := fakeUpdateTransport(func(_ *http.Request) (*http.Response, error) {
				return &http.Response{StatusCode: http.StatusOK, Body: io.NopCloser(bytes.NewReader(data))}, nil
			})
			update, err := checkMacUpdate(context.Background(), "1.0.1", transport)
			if err != nil || update.Available || (update.Release != nil) != test.wanted {
				t.Fatalf("unexpected update decision: %+v, %v", update, err)
			}
		})
	}
}

func TestMacUpdateRejectsRedirects(t *testing.T) {
	for _, address := range []string{"https://attacker.invalid/releases", updateAPI + "?other=1"} {
		t.Run(address, func(t *testing.T) {
			calls := 0
			transport := fakeUpdateTransport(func(_ *http.Request) (*http.Response, error) {
				calls++
				header := make(http.Header)
				header.Set("Location", address)
				return &http.Response{
					StatusCode: http.StatusFound, Header: header, Body: io.NopCloser(strings.NewReader("redirect")),
				}, nil
			})
			update, err := checkMacUpdate(context.Background(), "1.0.1", transport)
			if err == nil || update.Available || calls != 1 {
				t.Fatalf("redirect not rejected: %+v, %v, %d requests", update, err, calls)
			}
		})
	}
}

func TestMacUpdateRejectsMalformedAndOversizedResponses(t *testing.T) {
	for _, body := range []string{"null", "[]{}", strings.Repeat(" ", maxUpdatePage+1)} {
		transport := fakeUpdateTransport(func(_ *http.Request) (*http.Response, error) {
			return &http.Response{StatusCode: http.StatusOK, Body: io.NopCloser(strings.NewReader(body))}, nil
		})
		update, err := checkMacUpdate(context.Background(), "1.0.1", transport)
		if err == nil || update.Available {
			t.Fatalf("invalid release response was accepted: %+v, body size %d", update, len(body))
		}
	}
}
