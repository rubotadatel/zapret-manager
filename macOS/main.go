package main

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"embed"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"mime"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"time"
)

const (
	tpwsDigest     = "441524a76f52597a0e5c816d25ed1adfd93e5c34cc56c56e0dc00533929d1761"
	tgwsDiskDigest = "566c470e6eafef5c7d37dfb7d2829863c4e1666f00b888f248b619e793be334d"
)

//go:embed VERSION
var bundledVersion string

var appVersion = strings.TrimSpace(bundledVersion)

//go:embed ui/index.html ui/style.css ui/app.js ui/logo.png
var ui embed.FS

func verifyVendorFile(path, expected string) error {
	info, err := os.Lstat(path)
	if err != nil || !info.Mode().IsRegular() {
		return fmt.Errorf("не найден встроенный файл %s", filepath.Base(path))
	}
	file, err := os.Open(path)
	if err != nil {
		return err
	}
	defer file.Close()
	hash := sha256.New()
	if _, err := io.Copy(hash, file); err != nil {
		return err
	}
	if hex.EncodeToString(hash.Sum(nil)) != expected {
		return fmt.Errorf("контрольная сумма %s не совпадает", filepath.Base(path))
	}
	return nil
}

func prepareTpws(_ context.Context, resources string) (string, error) {
	path := filepath.Join(resources, "vendor", "zapret", "tpws")
	return path, verifyVendorFile(path, tpwsDigest)
}

func tgwsDisk(resources string) string {
	return filepath.Join(resources, "vendor", "tgws", "TgWsProxy_macos_universal.dmg")
}

func apiReply(w http.ResponseWriter, code int, value any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(value)
}

func replyUpdate(w http.ResponseWriter, r *http.Request, check *updateCheck) {
	update, err := check.wait(r.Context())
	if err != nil {
		apiReply(w, http.StatusBadGateway, map[string]string{"error": err.Error()})
		return
	}
	apiReply(w, http.StatusOK, update)
}

func dashboard(c *controller, address, token string, quit context.CancelFunc, updates *appUpdateChecker) http.Handler {
	base := "/" + token + "/"
	origin := "http://" + address
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("Referrer-Policy", "no-referrer")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("Content-Security-Policy", "default-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'")
		route, ok := strings.CutPrefix(r.URL.Path, base)
		if r.Host != address || !ok {
			http.NotFound(w, r)
			return
		}

		switch {
		case r.Method == http.MethodGet && route == "api/status":
			apiReply(w, http.StatusOK, c.status())
		case r.Method == http.MethodGet && route == "api/update-status":
			replyUpdate(w, r, updates.current())
		case r.Method == http.MethodPost && (route == "api/action" || route == "api/update-check"):
			mediaType, _, _ := mime.ParseMediaType(r.Header.Get("Content-Type"))
			if r.Header.Get("Origin") != origin || mediaType != "application/json" {
				http.Error(w, "Недопустимый источник запроса.", http.StatusForbidden)
				return
			}
			if route == "api/update-check" {
				replyUpdate(w, r, updates.start())
				return
			}
			var request struct {
				Component string
				Operation string
			}
			input := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1024))
			input.DisallowUnknownFields()
			if err := input.Decode(&request); err != nil || input.Decode(new(any)) != io.EOF {
				http.Error(w, "Недопустимое действие.", http.StatusBadRequest)
				return
			}
			if request.Operation == "quit" && request.Component == "" {
				apiReply(w, http.StatusOK, map[string]bool{"closing": true})
				quit()
				return
			}
			if (request.Component != "zapret" && request.Component != "tgws") ||
				(request.Operation != "start" && request.Operation != "stop") {
				http.Error(w, "Недопустимое действие.", http.StatusBadRequest)
				return
			}
			ctx, cancel := context.WithTimeout(r.Context(), 30*time.Second)
			defer cancel()
			if err := c.action(ctx, request.Component, request.Operation); err != nil {
				apiReply(w, http.StatusConflict, map[string]string{"error": err.Error()})
				return
			}
			apiReply(w, http.StatusOK, c.status())
		case r.Method == http.MethodGet:
			filename := route
			if filename == "" {
				filename = "index.html"
			}
			data, err := ui.ReadFile("ui/" + filename)
			if err != nil {
				http.NotFound(w, r)
				return
			}
			w.Header().Set("Content-Type", mime.TypeByExtension(filepath.Ext(filename)))
			_, _ = w.Write(data)
		default:
			http.NotFound(w, r)
		}
	})
}

func openDashboard(address string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	return exec.CommandContext(ctx, "/usr/bin/open", address).Run()
}

func previousDashboard(control string) (string, error) {
	data, err := os.ReadFile(control)
	if err != nil {
		return "", err
	}
	address := strings.TrimSpace(string(data))
	target, err := url.Parse(address)
	if err != nil || target.Scheme != "http" || target.Hostname() != "127.0.0.1" ||
		target.Port() == "" || target.User != nil || target.RawQuery != "" || target.Fragment != "" {
		return "", errors.New("не удалось открыть панель уже запущенного приложения")
	}
	token, err := hex.DecodeString(strings.Trim(target.Path, "/"))
	if err != nil || len(token) != 24 {
		return "", errors.New("адрес панели приложения повреждён")
	}
	return address, nil
}

func run(resources string) error {
	root, err := os.UserConfigDir()
	if err != nil {
		return err
	}
	root = filepath.Join(root, "Zapret Manager")
	if err := os.MkdirAll(root, 0700); err != nil {
		return err
	}
	lock, owned, err := lockInstance(filepath.Join(root, "instance.lock"))
	if err != nil {
		return err
	}
	defer lock.Close()
	control := filepath.Join(root, "panel")
	if !owned {
		for attempt := 0; attempt < 20; attempt++ {
			address, err := previousDashboard(control)
			if err == nil {
				return openDashboard(address)
			}
			time.Sleep(50 * time.Millisecond)
		}
		return errors.New("не удалось открыть панель уже запущенного приложения")
	}

	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return err
	}
	defer listener.Close()
	var nonce [24]byte
	if _, err := rand.Read(nonce[:]); err != nil {
		return err
	}
	token := hex.EncodeToString(nonce[:])
	address := listener.Addr().String()
	link := "http://" + address + "/" + token + "/"

	state, err := os.CreateTemp(root, ".panel-")
	if err != nil {
		return err
	}
	defer os.Remove(state.Name())
	_, writeErr := io.WriteString(state, link)
	if err := errors.Join(writeErr, state.Close()); err != nil {
		return err
	}
	if err := os.Rename(state.Name(), control); err != nil {
		return err
	}
	defer os.Remove(control)

	controller := newController(resources)
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	updates := newAppUpdateChecker(ctx, func(ctx context.Context) (macUpdate, error) {
		return checkMacUpdate(ctx, appVersion, nil)
	})
	server := &http.Server{
		Handler: dashboard(controller, address, token, stop, updates), ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout: 10 * time.Second, WriteTimeout: 35 * time.Second, IdleTimeout: 45 * time.Second,
	}
	served := make(chan error, 1)
	go func() { served <- server.Serve(listener) }()

	if err := openDashboard(link); err != nil {
		_ = server.Close()
		return errors.Join(fmt.Errorf("не удалось открыть панель: %w", err), controller.close())
	}
	var serveErr error
	select {
	case <-ctx.Done():
	case serveErr = <-served:
		if errors.Is(serveErr, http.ErrServerClosed) {
			serveErr = nil
		}
	}
	cleanup, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	shutdownErr := server.Shutdown(cleanup)
	if shutdownErr != nil {
		_ = server.Close()
	}
	return errors.Join(serveErr, shutdownErr, controller.close())
}

func main() {
	check := flag.Bool("check", false, "check included vendor assets")
	executable, err := os.Executable()
	if err != nil {
		log.Fatal(err)
	}
	resources := flag.String("resources", filepath.Join(filepath.Dir(filepath.Dir(executable)), "Resources"), "bundle resources")
	flag.Parse()
	if *check {
		_, err := prepareTpws(context.Background(), *resources)
		if err := errors.Join(err, verifyVendorFile(tgwsDisk(*resources), tgwsDiskDigest)); err != nil {
			log.Fatal(err)
		}
		fmt.Printf("Zapret Manager %s · tpws + TgWs Proxy verified\n", appVersion)
		return
	}
	if runtime.GOOS != "darwin" {
		log.Fatal("эта сборка предназначена для macOS")
	}
	if err := run(*resources); err != nil {
		_ = exec.Command("/usr/bin/osascript", "-e", "on run argv\n display alert \"Zapret Manager\" message (item 1 of argv)\nend run", err.Error()).Run()
		log.Fatal(err)
	}
}
