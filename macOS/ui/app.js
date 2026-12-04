"use strict";

const names = { zapret: "Zapret", tgws: "TgWs Proxy" };
const controls = Object.fromEntries(Object.keys(names).map((id) => {
  const card = document.getElementById(id);
  return [id, {
    state: card.querySelector("[data-state]"),
    address: card.querySelector("[data-address]"),
    detail: card.querySelector("[data-detail]"),
    toggle: card.querySelector("[data-toggle]"),
    copy: card.querySelector("[data-copy]"),
    telegram: card.querySelector("[data-telegram]"),
  }];
}));
const quit = document.getElementById("quit");
const notice = document.getElementById("status");
const update = {
  button: document.getElementById("check-update"),
  available: document.getElementById("update-available"),
  availableLink: document.getElementById("update-available-link"),
  installed: document.getElementById("installed-version"),
  status: document.getElementById("update-status"),
  release: document.getElementById("update-release"),
  checksum: document.getElementById("update-checksum"),
  link: document.getElementById("update-link"),
};
let state;
let busy = false;
let closed = false;
let disconnected = false;
let checkingUpdate = false;

function message(text, error = false) {
  notice.textContent = text;
  notice.hidden = !text;
  notice.classList.toggle("error", error);
}

function render() {
  const blocked = !state || busy || closed || disconnected;
  quit.disabled = blocked;
  update.button.disabled = closed || disconnected || checkingUpdate;
  if (state?.installedVersion) update.installed.textContent = state.installedVersion;
  for (const [id, card] of Object.entries(controls)) {
    const item = state?.[id];
    card.toggle.disabled = blocked;
    if (!item) continue;
    card.state.textContent = item.running ? "Работает" : "Остановлен";
    card.state.classList.toggle("running", item.running);
    card.toggle.textContent = `${item.running ? "Остановить" : "Запустить"} ${names[id]}`;
    card.address.textContent = item.address || (id === "zapret" ? "127.0.0.1:16888" : "Ссылка появится после запуска");
    card.detail.hidden = !item.detail;
    card.detail.textContent = item.detail || "";
    if (id === "tgws") {
      const link = item.running && item.link?.startsWith("tg://proxy?") ? item.link : "";
      card.telegram.hidden = !link;
      if (link) card.telegram.href = link;
      else card.telegram.removeAttribute("href");
      card.copy.hidden = !link;
    }
  }
}

function updateMessage(text, error = false) {
  update.status.textContent = text;
  update.status.hidden = !text;
  update.status.classList.toggle("error", error);
}

async function checkUpdate(automatic = false) {
  if (closed || disconnected || checkingUpdate) return;
  checkingUpdate = true;
  render();
  update.available.hidden = true;
  update.release.hidden = true;
  update.link.removeAttribute("href");
  updateMessage(automatic ? "" : "Проверяю релизы GitHub…");
  try {
    const result = automatic
      ? await request("api/update-status")
      : await request("api/update-check", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
      });
    if (closed) return;
    const release = result.release;
    if (!release) {
      if (!automatic) updateMessage("Стабильный архив для macOS пока не опубликован.");
      return;
    }
    if (!result.available) {
      if (!automatic) updateMessage("Новых версий для macOS нет.");
      return;
    }
    const releaseURL = /^https:\/\/github\.com\/rubotadatel\/zapret-manager\/releases\/tag\/(?:macos-)?v\d+\.\d+\.\d+$/;
    if (!releaseURL.test(release.releaseUrl) || !/^[a-f0-9]{64}$/.test(release.sha256)) {
      throw new Error("Не удалось проверить сведения о релизе.");
    }
    updateMessage("Доступна версия " + release.version + ".");
    update.checksum.textContent = release.sha256;
    update.link.href = release.releaseUrl;
    update.release.hidden = false;
    if (automatic) {
      update.availableLink.textContent = `Доступно обновление Zapret Manager ${release.version}`;
      update.available.hidden = false;
    }
  } catch (error) {
    if (!closed && !automatic) updateMessage(error.message, true);
  } finally {
    checkingUpdate = false;
    render();
  }
}

async function request(path, options) {
  const response = await fetch(path, { ...options, cache: "no-store" });
  if (!response.ok) {
    const data = await response.json().catch(() => ({}));
    throw new Error(data.error || "Команда не выполнена.");
  }
  return response.json();
}

async function refresh() {
  if (closed || busy) return;
  try {
    const snapshot = await request("api/status");
    if (closed || busy) return;
    state = snapshot;
    if (disconnected) message("");
    disconnected = false;
  } catch {
    if (busy || closed) return;
    disconnected = true;
    message("Панель потеряла связь с приложением. Откройте Zapret Manager из Finder.", true);
  }
  render();
}

async function action(component, operation) {
  if (busy || closed || disconnected) return;
  busy = true;
  render();
  message(operation === "start" ? `Запускаю ${names[component]}…` : "Останавливаю компоненты…");
  try {
    const result = await request("api/action", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ component, operation }),
    });
    if (result.closing) {
      closed = true;
      message("Приложение завершает работу. Эту вкладку можно закрыть.");
    } else {
      state = result;
      message("");
    }
  } catch (error) {
    message(error.message, true);
  } finally {
    busy = false;
    render();
  }
}

for (const [id, card] of Object.entries(controls)) {
  card.toggle.addEventListener("click", () => action(id, state[id].running ? "stop" : "start"));
  card.copy.addEventListener("click", async () => {
    const value = id === "zapret" ? state?.zapret?.address || "127.0.0.1:16888" : state?.tgws?.link;
    if (!value) return;
    try {
      await navigator.clipboard.writeText(value);
      message(id === "zapret" ? "Адрес SOCKS5 скопирован." : "Ссылка Telegram скопирована.");
    } catch {
      const field = document.createElement("textarea");
      field.value = value;
      field.readOnly = true;
      notice.replaceChildren(field);
      notice.hidden = false;
      notice.classList.remove("error");
      field.select();
    }
  });
}

quit.addEventListener("click", () => action("", "quit"));
update.button.addEventListener("click", () => checkUpdate());
checkUpdate(true);
refresh();
setInterval(refresh, 2800);
