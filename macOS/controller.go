package main

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

const zapretAddress = "127.0.0.1:16888"

var errTgwsNonLocal = errors.New("TgWs Proxy настроен на сетевой адрес. Укажите в его настройках 127.0.0.1 или ::1.")

type appState struct {
	InstalledVersion string         `json:"installedVersion"`
	Zapret           componentState `json:"zapret"`
	Tgws             componentState `json:"tgws"`
}

type componentState struct {
	Running bool   `json:"running"`
	Address string `json:"address"`
	Link    string `json:"link"`
	Version string `json:"version"`
	Detail  string `json:"detail,omitempty"`
}

type controller struct {
	resources string
	actions   sync.Mutex
	stateMu   sync.RWMutex
	closed    bool
	zapret    macComponent
	tgws      macComponent
}

type macComponent struct {
	state componentState
	child *macChild
	mount string
}

type macChild struct {
	process *os.Process
	done    chan struct{}
	err     error
}

func newController(resources string) *controller {
	return &controller{
		resources: resources,
		zapret:    macComponent{state: componentState{Version: "v72.13"}},
		tgws:      macComponent{state: componentState{Version: "v1.12.0"}},
	}
}

func (c *controller) status() appState {
	c.stateMu.RLock()
	defer c.stateMu.RUnlock()
	return appState{InstalledVersion: appVersion, Zapret: c.zapret.state, Tgws: c.tgws.state}
}

func (c *controller) setComponent(s *macComponent, address, link, detail string) {
	c.stateMu.Lock()
	defer c.stateMu.Unlock()
	s.state.Running = address != ""
	s.state.Address = address
	s.state.Link = link
	s.state.Detail = detail
}

func (c *controller) action(ctx context.Context, component, operation string) error {
	var service *macComponent
	var start func(context.Context, *macComponent) (string, string, error)
	switch component {
	case "zapret":
		service, start = &c.zapret, c.startZapret
	case "tgws":
		service, start = &c.tgws, c.startTgws
	default:
		return errors.New("Неизвестный компонент.")
	}
	if operation != "start" && operation != "stop" {
		return errors.New("Неизвестное действие.")
	}
	if runtime.GOOS != "darwin" {
		return errors.New("Компоненты этой сборки запускаются только на macOS.")
	}

	c.actions.Lock()
	defer c.actions.Unlock()
	if c.closed {
		return errors.New("Zapret Manager завершает работу.")
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	if operation == "stop" {
		return c.stop(service)
	}
	if service.child != nil && !service.child.exited() && service.state.Running {
		return nil
	}
	if err := c.stop(service); err != nil {
		return err
	}

	address, link, err := start(ctx, service)
	if err != nil {
		err = errors.Join(err, c.stop(service))
		c.setComponent(service, "", "", err.Error())
		return err
	}
	child := service.child
	c.setComponent(service, address, link, "")
	go c.watch(service, child)
	return nil
}

func (c *controller) close() error {
	c.actions.Lock()
	defer c.actions.Unlock()
	c.closed = true
	return errors.Join(c.stop(&c.zapret), c.stop(&c.tgws))
}

func (c *controller) startZapret(ctx context.Context, service *macComponent) (string, string, error) {
	binary, err := prepareTpws(ctx, c.resources)
	if err != nil {
		return "", "", err
	}
	args := []string{
		"--socks", "--bind-addr=127.0.0.1", "--port=16888",
		"--filter-tcp=80", "--methodeol", "--new",
		"--filter-tcp=443", "--split-pos=1,midsld", "--disorder",
	}
	check := exec.CommandContext(ctx, binary, append([]string{"--dry-run"}, args...)...)
	if err := check.Run(); err != nil {
		return "", "", fmt.Errorf("tpws не принял параметры SOCKS5: %w", err)
	}
	service.child, err = startMacChild(ctx, binary, "", args...)
	if err != nil {
		return "", "", fmt.Errorf("не удалось запустить tpws: %w", err)
	}
	return waitForMacListener(ctx, service.child, func() (string, string, error) {
		return zapretAddress, "", nil
	})
}

func (c *controller) startTgws(ctx context.Context, service *macComponent) (string, string, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return "", "", errors.New("Не удалось определить домашнюю папку для TgWs Proxy.")
	}
	config := filepath.Join(home, "Library", "Application Support", "TgWsProxy", "config.json")
	if _, _, err := readMacTgwsConfig(config); err != nil && !errors.Is(err, os.ErrNotExist) {
		return "", "", err
	}

	image := tgwsDisk(c.resources)
	if err := verifyVendorFile(image, tgwsDiskDigest); err != nil {
		return "", "", fmt.Errorf("не удалось проверить образ TgWs Proxy: %w", err)
	}
	service.mount, err = os.MkdirTemp("", "zapret-manager-tgws-")
	if err != nil {
		return "", "", fmt.Errorf("не удалось подготовить папку для образа TgWs Proxy: %w", err)
	}
	mountCtx, cancel := context.WithTimeout(ctx, 16*time.Second)
	defer cancel()
	mount := exec.CommandContext(mountCtx, "/usr/bin/hdiutil", "attach", "-readonly",
		"-nobrowse", "-noautoopen", "-mountpoint", service.mount, image)
	if err := mount.Run(); err != nil {
		return "", "", fmt.Errorf("не удалось подключить образ TgWs Proxy: %w", err)
	}
	binary := filepath.Join(service.mount, "TG WS Proxy.app", "Contents", "MacOS", "TgWsProxy")
	service.child, err = startMacChild(ctx, binary, home)
	if err != nil {
		return "", "", fmt.Errorf("не удалось запустить TgWs Proxy: %w", err)
	}
	return waitForMacListener(ctx, service.child, func() (string, string, error) {
		address, secret, err := readMacTgwsConfig(config)
		if err != nil {
			return "", "", err
		}
		if secret == "" {
			return "", "", errors.New("TgWs Proxy ещё не создал ключ подключения.")
		}
		host, port, err := net.SplitHostPort(address)
		if err != nil {
			return "", "", err
		}
		link := "tg://proxy?server=" + url.QueryEscape(host) + "&port=" + port + "&secret=dd" + secret
		return address, link, nil
	})
}

func readMacTgwsConfig(path string) (address, secret string, err error) {
	file, err := os.Stat(path)
	if err != nil {
		return "", "", err
	}
	if !file.Mode().IsRegular() || file.Size() > 1<<20 {
		return "", "", errors.New("Неподдерживаемый файл настроек TgWs Proxy.")
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return "", "", errors.New("Не удалось прочитать настройки TgWs Proxy.")
	}
	var config map[string]json.RawMessage
	if err := json.Unmarshal(data, &config); err != nil || config == nil {
		return "", "", errors.New("Не удалось разобрать настройки TgWs Proxy.")
	}
	host := "127.0.0.1"
	if raw, ok := config["host"]; ok {
		host = ""
		if err := json.Unmarshal(raw, &host); err != nil {
			return "", "", errTgwsNonLocal
		}
	}
	if strings.EqualFold(host, "localhost") {
		host = "127.0.0.1"
	}
	ip, err := netip.ParseAddr(host)
	if err != nil || !ip.IsLoopback() {
		return "", "", errTgwsNonLocal
	}
	portText := "1443"
	if raw, ok := config["port"]; ok {
		portText = string(raw)
		if raw[0] == '"' {
			if err := json.Unmarshal(raw, &portText); err != nil {
				return "", "", errors.New("Не удалось прочитать порт TgWs Proxy.")
			}
		}
	}
	port, err := strconv.ParseUint(portText, 10, 16)
	if err != nil || port == 0 {
		return "", "", errors.New("В настройках TgWs Proxy указан недопустимый порт.")
	}
	var key string
	if json.Unmarshal(config["secret"], &key) == nil && len(key) == 32 {
		if _, err := hex.DecodeString(key); err == nil {
			secret = strings.ToLower(key)
		}
	}
	return netip.AddrPortFrom(ip, uint16(port)).String(), secret, nil
}

func startMacChild(ctx context.Context, binary, directory string, args ...string) (*macChild, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	// The operation context is only for startup; the controller owns the child afterwards.
	cmd := exec.Command(binary, args...)
	cmd.Dir = directory
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	child := &macChild{process: cmd.Process, done: make(chan struct{})}
	go func() {
		child.err = cmd.Wait()
		close(child.done)
	}()
	return child, nil
}

func (p *macChild) exited() bool {
	select {
	case <-p.done:
		return true
	default:
		return false
	}
}

func waitForMacListener(ctx context.Context, child *macChild, endpoint func() (string, string, error)) (string, string, error) {
	readyCtx, cancel := context.WithTimeout(ctx, 12*time.Second)
	defer cancel()
	ticker := time.NewTicker(250 * time.Millisecond)
	defer ticker.Stop()

	var lastError error
	for {
		address, link, err := endpoint()
		if errors.Is(err, errTgwsNonLocal) {
			return "", "", err
		}
		if err != nil {
			lastError = err
		} else {
			lastError = nil
			if macChildOwnsListener(readyCtx, child.process.Pid, address) && !child.exited() && readyCtx.Err() == nil {
				return address, link, nil
			}
		}
		select {
		case <-readyCtx.Done():
			if err := ctx.Err(); err != nil {
				return "", "", err
			}
			if lastError != nil && !errors.Is(lastError, os.ErrNotExist) {
				return "", "", lastError
			}
			if errors.Is(lastError, os.ErrNotExist) {
				return "", "", errors.New("TgWs Proxy не создал файл настроек за отведённое время.")
			}
			return "", "", errors.New("Компонент не открыл локальный порт за отведённое время.")
		case <-child.done:
			if child.err != nil {
				return "", "", fmt.Errorf("Компонент завершился при запуске: %w", child.err)
			}
			return "", "", errors.New("Компонент завершился при запуске.")
		case <-ticker.C:
		}
	}
}

func macChildOwnsListener(ctx context.Context, pid int, address string) bool {
	target, err := netip.ParseAddrPort(address)
	if err != nil {
		return false
	}
	probeCtx, cancel := context.WithTimeout(ctx, time.Second)
	defer cancel()
	port := strconv.Itoa(int(target.Port()))
	probe := exec.CommandContext(probeCtx, "/usr/sbin/lsof", "-nP", "-a", "-p",
		strconv.Itoa(pid), "-iTCP:"+port, "-sTCP:LISTEN", "-Fn")
	output, err := probe.Output()
	if err != nil {
		return false
	}
	for _, line := range strings.Split(string(output), "\n") {
		if name, ok := strings.CutPrefix(line, "n"); ok {
			listener, err := netip.ParseAddrPort(name)
			if err == nil && listener.Port() == target.Port() && listener.Addr().Unmap() == target.Addr().Unmap() {
				return true
			}
		}
	}
	return false
}

func (c *controller) watch(service *macComponent, child *macChild) {
	<-child.done
	c.actions.Lock()
	defer c.actions.Unlock()
	if service.child != child {
		return
	}
	detail := "Компонент завершил работу."
	if child.err != nil {
		detail = fmt.Sprintf("Компонент завершил работу: %v", child.err)
	}
	if err := c.stop(service); err != nil {
		detail += " " + err.Error()
	}
	c.setComponent(service, "", "", detail)
}

func (c *controller) stop(service *macComponent) error {
	if service.child != nil {
		if err := stopMacChild(service.child); err != nil {
			return err
		}
		service.child = nil
	}
	c.setComponent(service, "", "", "")
	if service.mount != "" {
		if err := detachMacTgws(service.mount); err != nil {
			c.setComponent(service, "", "", err.Error())
			return err
		}
		service.mount = ""
	}
	return nil
}

func stopMacChild(child *macChild) error {
	if child.exited() {
		return nil
	}
	_ = child.process.Signal(syscall.SIGTERM)
	grace := time.NewTimer(3 * time.Second)
	defer grace.Stop()
	select {
	case <-child.done:
		return nil
	case <-grace.C:
	}
	if err := child.process.Kill(); err != nil && !errors.Is(err, os.ErrProcessDone) {
		return fmt.Errorf("не удалось остановить компонент: %w", err)
	}
	timeout := time.NewTimer(3 * time.Second)
	defer timeout.Stop()
	select {
	case <-child.done:
		return nil
	case <-timeout.C:
		return errors.New("Не удалось дождаться завершения компонента.")
	}
}

func detachMacTgws(mount string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()
	detach := exec.CommandContext(ctx, "/usr/bin/hdiutil", "detach", mount)
	detachErr := detach.Run()
	removeErr := os.Remove(mount)
	if removeErr == nil || errors.Is(removeErr, os.ErrNotExist) {
		return nil
	}
	return fmt.Errorf("не удалось отключить образ TgWs Proxy: %w", errors.Join(detachErr, removeErr))
}
