package main

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	updateAPI     = "https://api.github.com/repos/rubotadatel/zapret-manager/releases"
	releaseBase   = "https://github.com/rubotadatel/zapret-manager/releases/"
	macAssetName  = "ZapretManager-macOS.zip"
	updatePageLen = 100
	maxUpdatePage = 4 << 20
)

type versionNumber [3]uint64

func parseVersion(value string) (versionNumber, bool) {
	var version versionNumber
	parts := strings.Split(value, ".")
	if len(parts) != len(version) {
		return version, false
	}
	for index, part := range parts {
		if part == "" || len(part) > 1 && part[0] == '0' || strings.Trim(part, "0123456789") != "" {
			return version, false
		}
		number, err := strconv.ParseUint(part, 10, 64)
		if err != nil {
			return version, false
		}
		version[index] = number
	}
	return version, true
}

func (version versionNumber) newerThan(other versionNumber) bool {
	for index := range version {
		if version[index] != other[index] {
			return version[index] > other[index]
		}
	}
	return false
}

type githubAsset struct {
	Name   string `json:"name"`
	State  string `json:"state"`
	Size   int64  `json:"size"`
	Digest string `json:"digest"`
	URL    string `json:"browser_download_url"`
}

type githubRelease struct {
	Tag        string        `json:"tag_name"`
	Draft      *bool         `json:"draft"`
	Prerelease *bool         `json:"prerelease"`
	Assets     []githubAsset `json:"assets"`
}

type macRelease struct {
	Version    string `json:"version"`
	ReleaseURL string `json:"releaseUrl"`
	SHA256     string `json:"sha256"`
	number     versionNumber
	specific   bool
}

type macUpdate struct {
	Installed string      `json:"installedVersion"`
	Available bool        `json:"available"`
	Release   *macRelease `json:"release,omitempty"`
}

type updateCheck struct {
	done   chan struct{}
	result macUpdate
	err    error
}

func (check *updateCheck) wait(ctx context.Context) (macUpdate, error) {
	select {
	case <-check.done:
		return check.result, check.err
	case <-ctx.Done():
		return macUpdate{}, ctx.Err()
	}
}

type appUpdateChecker struct {
	ctx    context.Context
	check  func(context.Context) (macUpdate, error)
	mu     sync.Mutex
	latest *updateCheck
}

func newAppUpdateChecker(ctx context.Context, check func(context.Context) (macUpdate, error)) *appUpdateChecker {
	checker := &appUpdateChecker{ctx: ctx, check: check}
	checker.start()
	return checker
}

func (checker *appUpdateChecker) current() *updateCheck {
	checker.mu.Lock()
	defer checker.mu.Unlock()
	return checker.latest
}

func (checker *appUpdateChecker) start() *updateCheck {
	checker.mu.Lock()
	defer checker.mu.Unlock()
	if previous := checker.latest; previous != nil {
		select {
		case <-previous.done:
		default:
			return previous
		}
	}
	check := &updateCheck{done: make(chan struct{})}
	checker.latest = check
	go func() {
		defer close(check.done)
		check.result, check.err = checker.check(checker.ctx)
	}()
	return check
}

func eligibleMacRelease(release githubRelease) *macRelease {
	if release.Draft == nil || *release.Draft || release.Prerelease == nil || *release.Prerelease {
		return nil
	}
	version, specific := strings.CutPrefix(release.Tag, "macos-v")
	if !specific {
		var ok bool
		version, ok = strings.CutPrefix(release.Tag, "v")
		if !ok {
			return nil
		}
	}
	number, ok := parseVersion(version)
	if !ok {
		return nil
	}

	var archive *githubAsset
	for index := range release.Assets {
		asset := &release.Assets[index]
		if asset.Name == macAssetName {
			if archive != nil {
				return nil
			}
			archive = asset
		}
	}
	if archive == nil || archive.State != "uploaded" || archive.Size <= 0 ||
		archive.URL != releaseBase+"download/"+release.Tag+"/"+macAssetName {
		return nil
	}
	digest, ok := strings.CutPrefix(archive.Digest, "sha256:")
	raw, err := hex.DecodeString(digest)
	if !ok || err != nil || len(raw) != 32 {
		return nil
	}
	return &macRelease{
		Version: version, ReleaseURL: releaseBase + "tag/" + release.Tag,
		SHA256: hex.EncodeToString(raw), number: number, specific: specific,
	}
}

func macReleasePage(ctx context.Context, client *http.Client, page int) ([]githubRelease, error) {
	address := fmt.Sprintf("%s?per_page=%d&page=%d", updateAPI, updatePageLen, page)
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, address, nil)
	if err != nil {
		return nil, err
	}
	request.Header.Set("Accept", "application/vnd.github+json")
	request.Header.Set("X-GitHub-Api-Version", "2026-03-10")
	request.Header.Set("User-Agent", "ZapretManager-macOS/"+appVersion)
	response, err := client.Do(request)
	if err != nil {
		return nil, errors.New("Не удалось связаться с GitHub. Проверьте соединение и повторите.")
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("GitHub не вернул список релизов (HTTP %d). Повторите позже.", response.StatusCode)
	}
	data, err := io.ReadAll(io.LimitReader(response.Body, maxUpdatePage+1))
	var releases []githubRelease
	if err != nil || len(data) > maxUpdatePage || json.Unmarshal(data, &releases) != nil ||
		releases == nil || len(releases) > updatePageLen {
		return nil, errors.New("GitHub вернул некорректный список релизов.")
	}
	return releases, nil
}

func checkMacUpdate(ctx context.Context, installed string, transport http.RoundTripper) (macUpdate, error) {
	result := macUpdate{Installed: installed}
	current, ok := parseVersion(installed)
	if !ok {
		return result, errors.New("Не удалось определить версию приложения.")
	}
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	client := &http.Client{
		Transport: transport,
		CheckRedirect: func(_ *http.Request, _ []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
	for page := 1; ; page++ {
		releases, err := macReleasePage(ctx, client, page)
		if err != nil {
			return result, err
		}
		for _, release := range releases {
			candidate := eligibleMacRelease(release)
			if candidate != nil && (result.Release == nil || candidate.number.newerThan(result.Release.number) ||
				candidate.number == result.Release.number && candidate.specific && !result.Release.specific) {
				result.Release = candidate
			}
		}
		if len(releases) < updatePageLen {
			break
		}
	}
	result.Available = result.Release != nil && result.Release.number.newerThan(current)
	return result, nil
}
