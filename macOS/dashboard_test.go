package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestDashboardAcceptsActionsOnlyFromItsSession(t *testing.T) {
	const address = "127.0.0.1:20123"
	const session = "session-secret"
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	handler := dashboard(newController(t.TempDir()), address, session, cancel, nil)

	cases := []struct {
		name, host, origin, path string
		code                     int
	}{
		{"foreign host", "attacker.example", "http://" + address, session, http.StatusNotFound},
		{"foreign origin", address, "https://attacker.example", session, http.StatusForbidden},
		{"missing origin", address, "", session, http.StatusForbidden},
		{"wrong session", address, "http://" + address, "wrong", http.StatusNotFound},
		{"same session", address, "http://" + address, session, http.StatusOK},
	}
	for _, item := range cases {
		t.Run(item.name, func(t *testing.T) {
			r := httptest.NewRequest(http.MethodPost, "http://"+item.host+"/"+item.path+"/api/action", strings.NewReader(`{"component":"","operation":"quit"}`))
			r.Header.Set("Content-Type", "application/json")
			r.Header.Set("Origin", item.origin)
			w := httptest.NewRecorder()
			handler.ServeHTTP(w, r)
			if w.Code != item.code {
				t.Fatalf("got status %d, want %d", w.Code, item.code)
			}
		})
	}
	if ctx.Err() == nil {
		t.Fatal("the valid request should shut down the dashboard")
	}
}

func TestDashboardUpdateCheckRejectsUntrustedRequests(t *testing.T) {
	const address = "127.0.0.1:20124"
	const session = "test-update-token"
	handler := dashboard(newController(t.TempDir()), address, session, func() {}, nil)
	for _, test := range []struct {
		method, path, origin, contentType string
		code                              int
	}{
		{http.MethodGet, session, "http://" + address, "application/json", http.StatusNotFound},
		{http.MethodPost, "foreign-token", "http://" + address, "application/json", http.StatusNotFound},
		{http.MethodPost, session, "https://attacker.invalid", "application/json", http.StatusForbidden},
		{http.MethodPost, session, "", "application/json", http.StatusForbidden},
		{http.MethodPost, session, "http://" + address, "text/plain", http.StatusForbidden},
	} {
		request := httptest.NewRequest(test.method, "http://"+address+"/"+test.path+"/api/update-check", nil)
		request.Header.Set("Origin", test.origin)
		request.Header.Set("Content-Type", test.contentType)
		response := httptest.NewRecorder()
		handler.ServeHTTP(response, request)
		if response.Code != test.code {
			t.Fatalf("got status %d, want %d", response.Code, test.code)
		}
	}

	request := httptest.NewRequest(http.MethodGet, "http://"+address+"/"+session+"/api/status", nil)
	response := httptest.NewRecorder()
	handler.ServeHTTP(response, request)
	var state appState
	if response.Code != http.StatusOK || json.Unmarshal(response.Body.Bytes(), &state) != nil ||
		state.InstalledVersion != appVersion {
		t.Fatalf("dashboard did not report its runtime version: %s", response.Body.String())
	}
}

func TestDashboardUsesStartupUpdateAndRefreshesManually(t *testing.T) {
	const address = "127.0.0.1:20125"
	const session = "test-startup-update-token"
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	var calls atomic.Int32
	updates := newAppUpdateChecker(ctx, func(ctx context.Context) (macUpdate, error) {
		available := calls.Add(1) == 1
		return macUpdate{Installed: appVersion, Available: available}, nil
	})
	if _, err := updates.current().wait(ctx); err != nil {
		t.Fatal(err)
	}
	handler := dashboard(newController(t.TempDir()), address, session, cancel, updates)
	requestUpdate := func(method, route string, expectedAvailable bool, expectedCalls int32) {
		t.Helper()
		r := httptest.NewRequest(method, "http://"+address+"/"+session+"/api/"+route, nil)
		r.Header.Set("Content-Type", "application/json")
		r.Header.Set("Origin", "http://"+address)
		response := httptest.NewRecorder()
		handler.ServeHTTP(response, r.WithContext(ctx))
		var result macUpdate
		if response.Code != http.StatusOK || json.Unmarshal(response.Body.Bytes(), &result) != nil ||
			result.Installed != appVersion || result.Available != expectedAvailable || calls.Load() != expectedCalls {
			t.Fatalf("%s %s: got HTTP %d, body %s, calls %d", method, route, response.Code, response.Body.String(), calls.Load())
		}
	}
	requestUpdate(http.MethodGet, "update-status", true, 1)
	requestUpdate(http.MethodGet, "update-status", true, 1)
	requestUpdate(http.MethodPost, "update-check", false, 2)
	requestUpdate(http.MethodGet, "update-status", false, 2)
}

func TestAppUpdateCheckerSharesInFlightCheck(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	complete := make(chan struct{})
	updates := newAppUpdateChecker(ctx, func(ctx context.Context) (macUpdate, error) {
		select {
		case <-complete:
			return macUpdate{Installed: appVersion}, nil
		case <-ctx.Done():
			return macUpdate{}, ctx.Err()
		}
	})
	startup := updates.current()
	manual := updates.start()
	if startup != manual {
		t.Fatal("manual check must join the in-flight startup check")
	}
	close(complete)
	if result, err := manual.wait(ctx); result.Installed != appVersion || err != nil {
		t.Fatalf("got %+v, %v", result, err)
	}
}
