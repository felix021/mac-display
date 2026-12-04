"use strict";

const byId = (id) => document.getElementById(id);
const nav = [...document.querySelectorAll("[data-page]")];
const editor = byId("rule-editor");
let wifi = { ssid: "", rules: [], results: {} };
let activeRule = "";
let displayedBindings = "";
let displayedRules = "";
let displayedLanguage = "";
let strings = {};
const t = (key) => strings[key] || key;

function showError(message) {
  const banner = byId("error");
  banner.textContent = message;
  banner.hidden = !message;
}

async function send(action, fields = {}) {
  showError("");
  try {
    const state = await window.webkit.messageHandlers.settings.postMessage({ action, ...fields });
    window.applySettings(state);
    return true;
  } catch (error) {
    showError(error.message || t("MacControl could not update this setting."));
    return false;
  }
}

function makeCombo(id, { onChange, parse } = {}) {
  const input = byId(id);
  const combo = input.closest(".combo");
  const trigger = combo.querySelector(".combo-trigger");
  const popup = byId(input.getAttribute("aria-controls"));
  let options = [];
  let matches = [];
  let selected = "";
  let active = -1;
  const label = () => options.find(({ value }) => value === selected)?.label ?? selected;
  const normalize = (value) => value.trim().normalize("NFKC").toLocaleLowerCase();

  function close() {
    popup.hidden = true;
    input.setAttribute("aria-expanded", "false");
    input.removeAttribute("aria-activedescendant");
  }

  function open(filter = "") {
    const query = normalize(filter);
    matches = options.filter(({ label, value }) => normalize(label).includes(query) || normalize(value).includes(query));
    active = -1;
    input.removeAttribute("aria-activedescendant");
    popup.textContent = "";
    matches.forEach((option, index) => {
      const item = document.createElement("li");
      item.id = `${popup.id}-${index}`;
      item.setAttribute("role", "option");
      item.setAttribute("aria-selected", String(option.value === selected));
      item.textContent = option.label;
      item.addEventListener("click", () => commit(option.value));
      popup.append(item);
    });
    if (!matches.length) {
      const empty = document.createElement("li");
      empty.className = "combo-empty";
      empty.textContent = t("No matching options");
      popup.append(empty);
    }
    popup.hidden = false;
    input.setAttribute("aria-expanded", "true");
  }

  function move(step) {
    if (popup.hidden) open();
    if (!matches.length) return;
    if (active >= 0) popup.children[active].classList.remove("active");
    active = active === -1 && step < 0 ? matches.length - 1 : Math.max(0, Math.min(matches.length - 1, active + step));
    const item = popup.children[active];
    item.classList.add("active");
    input.setAttribute("aria-activedescendant", item.id);
    item.scrollIntoView({ block: "nearest" });
  }

  async function commit(value) {
    close();
    if (value == null) {
      input.setAttribute("aria-invalid", "true");
      showError(t(parse ? "Enter a positive whole number of minutes." : "Choose one of the available options."));
      return;
    }
    if (input.hasAttribute("aria-invalid")) showError("");
    input.removeAttribute("aria-invalid");
    const previous = selected;
    selected = value;
    input.value = label();
    if (previous !== value && (await onChange(value)) === false && selected === value) {
      selected = previous;
      input.value = label();
    }
  }

  function commitInput() {
    if (input.value === label()) {
      commit(selected);
      return true;
    }
    const query = normalize(input.value);
    const option = options.find(({ label, value }) => query === normalize(label) || query === normalize(value));
    const value = option?.value ?? (parse ? parse(query) : null);
    commit(value);
    return value != null;
  }

  trigger.addEventListener("mousedown", (event) => event.preventDefault());
  popup.addEventListener("mousedown", (event) => event.preventDefault());
  trigger.addEventListener("click", () => {
    input.focus();
    if (popup.hidden) open();
    else close();
  });
  input.addEventListener("input", () => {
    if (!parse) open(input.value);
  });
  input.addEventListener("blur", commitInput);
  input.addEventListener("keydown", (event) => {
    if (event.isComposing || event.keyCode === 229) return;
    if (event.key === "ArrowDown" || event.key === "ArrowUp") {
      event.preventDefault();
      move(event.key === "ArrowDown" ? 1 : -1);
    } else if (event.key === "Enter") {
      event.preventDefault();
      if (!popup.hidden && active >= 0) commit(matches[active].value);
      else commitInput();
    } else if (event.key === "Escape" && (!popup.hidden || input.value !== label())) {
      event.preventDefault();
      input.value = label();
      if (input.hasAttribute("aria-invalid")) showError("");
      input.removeAttribute("aria-invalid");
      close();
    }
  });

  return {
    get value() { return selected; },
    confirm: commitInput,
    set(value, entries) {
      const previousLabel = label();
      const hasDraft = input.value !== previousLabel;
      if (entries) options = entries;
      const changed = selected !== value;
      selected = value;
      if (changed || !hasDraft) input.value = label();
      input.disabled = trigger.disabled = false;
      trigger.setAttribute("aria-label", t("Show options"));
      popup.setAttribute("aria-label", input.labels[0]?.textContent ?? "");
      if (!popup.hidden && (changed || previousLabel !== label())) close();
    },
    reset(value) {
      selected = value;
      input.value = label();
      input.removeAttribute("aria-invalid");
      close();
    },
  };
}

const languageCombo = makeCombo("language", { onChange: (language) => send("setLanguage", { language }) });
const idleCombo = makeCombo("guard-idle-delay", {
  onChange: (minutes) => send("setIdleDelay", { minutes: Number(minutes) }),
  parse: (text) => /^\d+$/.test(text) && Number(text) > 0 && Number(text) <= 2147483647 ? String(Number(text)) : null,
});
const ruleActionCombo = makeCombo("rule-action", { onChange: showCommandField });

function makeRow(label, note, button) {
  const row = document.createElement("div");
  row.className = "row";
  const detail = document.createElement("div");
  const title = document.createElement("h2");
  title.textContent = label;
  detail.append(title);
  if (note) {
    const hint = document.createElement("p");
    hint.textContent = note;
    detail.append(hint);
  }
  row.append(detail, button);
  return row;
}

function renderBindings(bindings) {
  const snapshot = JSON.stringify(bindings);
  if (snapshot === displayedBindings) return;
  displayedBindings = snapshot;
  const list = byId("bindings");
  list.textContent = "";
  bindings.forEach(({ name, keys }, index) => {
    const button = document.createElement("button");
    button.type = "button";
    button.className = "keys";
    const spacedKeys = keys.replace(/^[⌃⌥⇧⌘]+/, (modifiers) => `${[...modifiers].join(" ")} `);
    button.textContent = spacedKeys;
    button.setAttribute("aria-label", `${name} · ${spacedKeys}`);
    button.addEventListener("click", () => send("recordShortcut", { index }));
    list.append(makeRow(name, "", button));
  });
}

function showCommandField() {
  const commandAction = ruleActionCombo.value === "command";
  byId("command-field").hidden = !commandAction;
  byId("rule-command").required = commandAction;
}

function editRule(rule) {
  activeRule = rule?.id || "";
  byId("rule-ssid").value = rule?.ssid || "";
  ruleActionCombo.reset(rule?.action || "mute");
  byId("rule-command").value = rule?.command || "";
  byId("rule-enabled").checked = rule?.enabled ?? true;
  byId("delete-rule").hidden = !activeRule;
  showCommandField();
  editor.hidden = false;
  byId("rule-ssid").focus();
}

function closeEditor() {
  editor.hidden = true;
  activeRule = "";
  byId("add-rule").focus();
}

function renderWiFi(state) {
  wifi = state;
  byId("ssid").textContent = wifi.ssid || wifi.status;
  byId("wifi-signal").classList.toggle("connected", Boolean(wifi.ssid));
  byId("location").hidden = !wifi.needsLocation;
  byId("use-current").disabled = !wifi.ssid;

  const snapshot = JSON.stringify([document.documentElement.lang, wifi.rules, wifi.results]);
  if (snapshot === displayedRules) return;
  displayedRules = snapshot;
  const list = byId("rules");
  list.textContent = "";
  if (wifi.rules.length === 0) {
    const empty = document.createElement("p");
    empty.className = "empty";
    empty.textContent = t("Add a rule for a Wi-Fi network you use.");
    list.append(empty);
    return;
  }
  wifi.rules.forEach((rule) => {
    const button = document.createElement("button");
    button.type = "button";
    button.textContent = t("Edit");
    button.setAttribute("aria-label", `${t("Edit")} · ${rule.ssid}`);
    button.addEventListener("click", () => editRule(rule));
    const action = rule.action === "command" ? t("Run a shell command") : t("Set built-in speaker volume to zero");
    const note = [action, rule.enabled ? t("On") : t("Off"), wifi.results[rule.id]].filter(Boolean).join(" · ");
    list.append(makeRow(rule.ssid, note, button));
  });
}

window.applySettings = (state) => {
  const language = state.language === "zh" ? "zh-Hans" : state.language;
  const languageChanged = displayedLanguage !== state.language;
  if (languageChanged) {
    displayedLanguage = state.language;
    document.documentElement.lang = language;
    strings = state.strings;
    document.querySelectorAll("[data-i18n]").forEach((element) => {
      element.textContent = t(element.dataset.i18n);
    });
    document.querySelector("nav").setAttribute("aria-label", t("Settings…"));
  }
  if (languageChanged) {
    languageCombo.set(state.languagePreference, [
      { label: t("Follow System"), value: "system" },
      ...state.languages.map(({ code, name }) => ({ label: name, value: code })),
    ]);
    ruleActionCombo.set(ruleActionCombo.value || "mute", [
      { label: t("Set built-in speaker volume to zero"), value: "mute" },
      { label: t("Run a shell command"), value: "command" },
    ]);
  } else {
    languageCombo.set(state.languagePreference);
  }
  byId("login").disabled = !state.loginAvailable;
  byId("login").setAttribute("aria-checked", String(Boolean(state.login)));
  byId("login-note").textContent = state.loginNote || t("Open MacControl when you log in.");
  byId("mouse").disabled = false;
  byId("mouse").setAttribute("aria-checked", String(Boolean(state.mouse)));
  byId("mouse-note").textContent = state.mouseNote;
  const guard = state.sleepGuard;
  byId("guard-paused").hidden = !guard.paused;
  byId("guard-lid").disabled = false;
  byId("guard-lid").setAttribute("aria-checked", String(guard.lid));
  byId("guard-idle").disabled = false;
  byId("guard-idle").setAttribute("aria-checked", String(guard.idle));
  idleCombo.set(String(guard.minutes), guard.delays.map((minutes) => ({ label: String(minutes), value: String(minutes) })));
  byId("accessibility").textContent = state.accessibility
    ? t("Accessibility access granted.")
    : t("Enable MacControl in Accessibility settings to use window shortcuts and reverse mouse scrolling.");
  byId("version").textContent = state.version;
  byId("commit").textContent = state.commit;
  renderBindings(state.shortcuts);
  renderWiFi(state.wifi);
};

nav.forEach((button) => button.addEventListener("click", () => {
  nav.forEach((entry) => {
    const selected = entry === button;
    byId(entry.dataset.page).hidden = !selected;
    if (selected) {
      entry.setAttribute("aria-current", "page");
    } else {
      entry.removeAttribute("aria-current");
    }
  });
  document.querySelector("main").scrollTop = 0;
}));

document.querySelectorAll("[data-native]").forEach((button) => {
  button.addEventListener("click", async () => {
    const action = button.dataset.native;
    if (button.getAttribute("role") !== "switch") {
      await send(action);
      return;
    }
    button.disabled = true;
    if (!await send(action)) button.disabled = false;
  });
});

byId("add-rule").addEventListener("click", () => editRule());
byId("cancel-rule").addEventListener("click", closeEditor);
byId("use-current").addEventListener("click", () => { byId("rule-ssid").value = wifi.ssid; });
byId("delete-rule").addEventListener("click", async () => {
  if (activeRule && await send("removeWiFiRule", { id: activeRule })) closeEditor();
});
editor.addEventListener("submit", async (event) => {
  event.preventDefault();
  if (!ruleActionCombo.confirm()) {
    byId("rule-action").focus();
    return;
  }
  const rule = {
    id: activeRule,
    ssid: byId("rule-ssid").value,
    action: ruleActionCombo.value,
    command: byId("rule-command").value,
    enabled: byId("rule-enabled").checked,
  };
  const save = byId("save-rule");
  save.disabled = true;
  if (await send("saveWiFiRule", { rule })) closeEditor();
  save.disabled = false;
});

send("state");
