#!/usr/bin/env node
// Drive the official ZCode Desktop renderer through Chromium DevTools Protocol
// from inside the guest. Run with Electron's Node runtime:
//
//   ELECTRON_RUN_AS_NODE=1 /opt/zcode-desktop/zcode-preview \
//       /usr/bin/official_gui_drive.mjs --prompt "..." \
//       --result-file /tmp/zcode_gui_api.txt --expected "..." \
//       --timeout 1200000
//
// The official app must be started with --remote-debugging-port=9222
// (loopback is fine because this driver runs inside the guest).
import fs from "node:fs";

function arg(name, def) {
  const i = process.argv.indexOf(`--${name}`);
  return i >= 0 ? process.argv[i + 1] : def;
}
const ports = (arg("ports", arg("port", "9222")) || "9222")
  .split(",")
  .map((s) => s.trim())
  .filter(Boolean);
const prompt = arg("prompt", "");
const resultFile = arg("result-file", "/tmp/zcode_gui_api.txt");
const expected = arg("expected", "hello from official zcode gui");
const timeoutMs = Number(arg("timeout", "1200000"));
const dumpEvery = Number(arg("dump-every", "0"));
const start = Date.now();
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const log = (...a) => console.log("OFFICIAL_DRIVE:", ...a);

async function getTargets() {
  let lastErr = "";
  for (const p of ports) {
    try {
      const r = await fetch(`http://127.0.0.1:${p}/json/list`);
      if (!r.ok) throw new Error(`HTTP ${r.status}`);
      return await r.json();
    } catch (e) {
      lastErr = `${p}: ${e.message}`;
    }
  }
  throw new Error(lastErr);
}

async function connect() {
  const deadline = Date.now() + timeoutMs;
  let lastErr = "";
  let lastLog = 0;
  while (Date.now() < deadline) {
    try {
      const list = await getTargets();
      const target =
        list.find((t) => t.type === "page" && t.url.includes("/out/renderer/index.html")) ||
        list.find((t) => t.type === "page");
      if (target?.webSocketDebuggerUrl) {
        const ws = new WebSocket(target.webSocketDebuggerUrl);
        await new Promise((resolve, reject) => {
          ws.addEventListener("open", resolve, { once: true });
          ws.addEventListener("error", (e) => reject(new Error("ws error")), { once: true });
        });
        log("connected", target.title || "", target.url.slice(0, 120));
        return ws;
      }
    } catch (e) {
      lastErr = e.message;
    }
    const now = Date.now();
    if (now - lastLog > 30000) {
      lastLog = now;
      log(`waiting for CDP target t=${Math.round((now - start) / 1000)}s (${lastErr})`);
    }
    await sleep(2000);
  }
  throw new Error(`CDP target not available: ${lastErr}`);
}

const ws = await connect();
let nextId = 1;
const pending = new Map();
const netEvents = [];
ws.addEventListener("message", (ev) => {
  let msg;
  try {
    msg = JSON.parse(ev.data);
  } catch {
    return;
  }
  if (msg.id && pending.has(msg.id)) {
    const { resolve, reject } = pending.get(msg.id);
    pending.delete(msg.id);
    if (msg.error) reject(new Error(JSON.stringify(msg.error)));
    else resolve(msg.result);
    return;
  }
  if (msg.method === "Network.requestWillBeSent") {
    const u = msg.params?.request?.url || "";
    if (u.includes("deepseek") || u.includes("chat/completions")) {
      netEvents.push(`REQ ${msg.params.request.method} ${u.slice(0, 160)}`);
    }
  } else if (msg.method === "Network.responseReceived") {
    const u = msg.params?.response?.url || "";
    if (u.includes("deepseek") || u.includes("chat/completions")) {
      netEvents.push(`RESP ${msg.params.response.status} ${u.slice(0, 160)}`);
    }
  }
});
function send(method, params = {}) {
  const id = nextId++;
  return new Promise((resolve, reject) => {
    pending.set(id, { resolve, reject });
    ws.send(JSON.stringify({ id, method, params }));
  });
}
async function ev(expression) {
  const res = await send("Runtime.evaluate", {
    expression,
    awaitPromise: true,
    returnByValue: true,
  });
  if (res.exceptionDetails) {
    throw new Error("eval: " + JSON.stringify(res.exceptionDetails).slice(0, 500));
  }
  return res.result?.value;
}
await send("Network.enable", {});

const deadline = start + timeoutMs;
let sent = false;
let lastPrint = 0;
let promptSet = false;
let lastBody = "";
let lastVisKey = "";
let welcomeAttempted = false;
let modelSelectAttempted = false;
let sendDisabledSince = 0;
let lastOnboardingAction = 0;
let onboardingActions = 0;
let lastPermissionAction = 0;
let lastSentStatusLog = 0;
let lastFileOkLog = 0;

const stateExpr = `(() => {
  const composer = document.querySelector('[data-testid="v4-composer-input"]') ||
                   document.querySelector('[data-testid="chat-input"]');
  const sendBtn = document.querySelector('[data-testid="v4-composer-send"]') ||
                  document.querySelector('[data-testid="chat-send-button"]');
  const modelTrigger = document.querySelector('[data-testid="chat-model-select-trigger"]');
  const timeline = document.querySelector('[data-testid="v4-timeline"]');
  const body = document.body ? document.body.innerText || '' : '';
  const permission = !!document.querySelector('button[role="option"][data-permission-option-kind]');
  const visibleTextids = [...document.querySelectorAll('[data-testid]')]
    .filter(e => { const r = e.getBoundingClientRect(); return r.width > 0 && r.height > 0; })
    .map(e => e.dataset.testid);
  return {
    url: location.href,
    readyState: document.readyState,
    bodyTail: body.slice(-800),
    timelineTail: timeline ? (timeline.innerText || '').slice(-900) : '',
    composer: !!composer,
    composerEditable: composer ? composer.isContentEditable === true : false,
    composerBridge: !!(composer && composer.__zcodeLexicalInputE2E),
    sendDisabled: sendBtn ? !!sendBtn.disabled : null,
    sendLabel: sendBtn ? (sendBtn.getAttribute('aria-label') || '') : null,
    modelTrigger: !!modelTrigger,
    modelLabel: modelTrigger ? (modelTrigger.innerText || modelTrigger.getAttribute('aria-label') || '').slice(0, 120) : null,
    visibleTestids: visibleTextids.slice(0, 80),
    permission,
    startupSilent: document.querySelector('[data-testid="database-startup-silent"]')?.outerHTML?.slice(0,300) || null,
    startupStatus: document.querySelector('[data-testid="database-startup-status"]')?.outerHTML?.slice(0,400) || null,
  };
})()`;

while (Date.now() < deadline) {
  let snap;
  try {
    snap = await ev(stateExpr);
  } catch (e) {
    await sleep(3000);
    continue;
  }
  lastBody = snap.bodyTail || "";
  const now = Date.now();
  if (now - lastPrint > 15000) {
    lastPrint = now;
    const sec = Math.round((now - start) / 1000);
    log(`t=${sec}s ready=${snap.readyState} composer=${snap.composer} bridge=${snap.composerBridge} sendDisabled=${snap.sendDisabled} sendLabel=${JSON.stringify(snap.sendLabel || "")} modelTrigger=${snap.modelTrigger} modelLabel=${JSON.stringify(snap.modelLabel || "")} bodyTail=${JSON.stringify((snap.bodyTail || "").slice(-200))}`);
    const visKey = (snap.visibleTestids || []).slice(0, 40).join(",");
    if (visKey !== lastVisKey) {
      lastVisKey = visKey;
      log("visibleTestids:", visKey);
    }
    if (dumpEvery > 0 && sec % dumpEvery < 16) {
      if (snap.startupSilent) log("startupSilent:", snap.startupSilent);
      if (snap.startupStatus) log("startupStatus:", snap.startupStatus.slice(0, 200));
    }
  }

  // First-run welcome/login screen: switch to the API key form and skip it so
  // the main UI loads. The personal provider config in ~/.zcode/v2 remains
  // configured for the agent.
  if (!welcomeAttempted && (snap.visibleTestids || []).includes("login-use-api-key-button")) {
    welcomeAttempted = true;
    log("WELCOME_SCREEN detected; switching to API key form and skipping");
    await ev(`(() => { const b = document.querySelector('[data-testid="login-use-api-key-button"]'); if (b) b.click(); return !!b; })()`);
    let skipped = false;
    for (let i = 0; i < 30; i++) {
      await sleep(1000);
      skipped = await ev(`(() => { const b = document.querySelector('[data-testid="login-api-key-skip-button"]'); if (b && !b.disabled) { b.click(); return true; } return false; })()`);
      if (skipped) break;
    }
    log("welcome skip clicked:", skipped);
  }

  // Occupation onboarding (3 steps) blocks the composer on a fresh profile.
  // Use the product's Skip button; after a few attempts fall back to Escape.
  if ((snap.visibleTestids || []).includes("onboarding-page") && Date.now() - lastOnboardingAction > 2500) {
    lastOnboardingAction = Date.now();
    if (onboardingActions < 3) {
      onboardingActions++;
      const clicked = await ev(`(() => {
        const b = [...document.querySelectorAll('button')].find(el => /^(Skip|跳过)$/.test((el.innerText || '').trim()));
        if (b) { b.click(); return true; }
        return false;
      })()`);
      log("onboarding Skip click", onboardingActions, clicked);
    } else if (onboardingActions === 3) {
      onboardingActions++;
      await send("Input.dispatchKeyEvent", {
        type: "keyDown",
        key: "Escape",
        code: "Escape",
        windowsVirtualKeyCode: 27,
        nativeVirtualKeyCode: 27,
      });
      await send("Input.dispatchKeyEvent", {
        type: "keyUp",
        key: "Escape",
        code: "Escape",
        windowsVirtualKeyCode: 27,
        nativeVirtualKeyCode: 27,
      });
      log("onboarding Escape fallback dispatched");
    }
  }

  // Permission approval dialog: approve "Allow only this time" so the agent can
  // create the requested file through the official UI.
  if (snap.permission && Date.now() - lastPermissionAction > 15000) {
    lastPermissionAction = Date.now();
    const res = await ev(`(async () => {
      const options = [...document.querySelectorAll('button[role="option"][data-permission-option-kind]')];
      if (!options.length) return { ok: false, reason: 'no-options' };
      const allow = options.find(o => o.getAttribute('data-permission-option-kind') === 'allowOnce') ||
                    options.find(o => /allow/i.test((o.getAttribute('aria-label') || '') + ' ' + (o.innerText || ''))) ||
                    options[0];
      const label = (allow.getAttribute('aria-label') || allow.innerText || '').trim().slice(0, 80);
      const wasSelected = allow.getAttribute('aria-selected') === 'true';
      allow.click();
      if (wasSelected) return { ok: true, label, via: 'option-direct' };
      for (let i = 0; i < 20; i++) {
        await new Promise(r => setTimeout(r, 500));
        if (!document.querySelector('button[role="option"][data-permission-option-kind]')) {
          return { ok: true, label, via: 'gone' };
        }
        const buttons = [...document.querySelectorAll('button')];
        const confirm = buttons.find(b => (b.getAttribute('aria-label') || '') === 'Confirm' || (b.innerText || '').trim() === 'Confirm');
        if (confirm && !confirm.disabled) { confirm.click(); return { ok: true, label, via: 'confirm' }; }
      }
      return { ok: false, label, via: 'confirm', reason: 'confirm-timeout' };
    })()`);
    log("permission action:", JSON.stringify(res));
  }

  if (!promptSet && snap.composer && snap.composerBridge) {
    promptSet = true;
    const setRes = await ev(`(async () => {
      const el = document.querySelector('[data-testid="v4-composer-input"]') ||
                 document.querySelector('[data-testid="chat-input"]');
      const bridge = el && el.__zcodeLexicalInputE2E;
      if (!bridge) return { ok: false, reason: 'bridge-missing' };
      bridge.focus();
      bridge.setText(${JSON.stringify(prompt)});
      for (let i = 0; i < 30; i++) {
        await new Promise(r => setTimeout(r, 500));
        if (bridge.getText().trim() === ${JSON.stringify(prompt.trim())}) {
          return { ok: true, text: bridge.getText() };
        }
      }
      return { ok: false, reason: 'text-not-set', text: bridge.getText() };
    })()`);
    log("set prompt:", JSON.stringify(setRes));
    if (!setRes?.ok) {
      promptSet = false;
      await sleep(2000);
      continue;
    }
  }

  if (promptSet && !sent && snap.composer) {
    if (snap.sendDisabled) {
      if (!sendDisabledSince) sendDisabledSince = Date.now();
      const waited = Date.now() - sendDisabledSince;
      if (waited > 15000 && snap.modelTrigger && !modelSelectAttempted) {
        modelSelectAttempted = true;
        log("send disabled; trying to select a model from", JSON.stringify(snap.modelLabel || ""));
        await ev(`(() => { const t = document.querySelector('[data-testid="chat-model-select-trigger"]'); if (t) t.click(); return !!t; })()`);
        await sleep(1500);
        const picked = await ev(`(() => {
          const items = [...document.querySelectorAll('[data-testid="chat-model-select-item"]')];
          const pick = items.find(e => /deepseek/i.test(e.innerText || '')) ||
                       items.find(e => !(e.disabled || e.getAttribute('aria-disabled') === 'true')) || items[0];
          if (pick) { pick.click(); return (pick.innerText || '').slice(0, 80); }
          return null;
        })()`);
        log("picked model item:", JSON.stringify(picked));
      }
    } else {
      const res = await ev(`(() => {
        const btn = document.querySelector('[data-testid="v4-composer-send"]') ||
                    document.querySelector('[data-testid="chat-send-button"]');
        if (!btn) return { ok: false, reason: 'no-button' };
        if (btn.disabled) return { ok: false, reason: 'disabled' };
        btn.click();
        return { ok: true };
      })()`);
      if (res?.ok) {
        sent = true;
        sendDisabledSince = 0;
        log("clicked send at t=" + Math.round((Date.now() - start) / 1000) + "s");
      } else {
        log("send attempt failed:", JSON.stringify(res));
      }
    }
  }

  if (sent) {
    for (const evt of netEvents.splice(0)) log("NET", evt);
    let fileOk = false;
    let fileContent = null;
    try {
      if (fs.existsSync(resultFile)) {
        fileContent = fs.readFileSync(resultFile, "utf8").trim();
        if (fileContent === expected) fileOk = true;
      }
    } catch (e) {
      log("result file read error:", e.message);
    }
    const timelineText = snap.timelineTail || "";
    const assistantDone = /(^|\n)\s*DONE\s*(\n|$)/.test(timelineText || lastBody || "");
    if (!fileOk && Date.now() - lastSentStatusLog > 15000) {
      lastSentStatusLog = Date.now();
      log(`waiting for agent: file=${JSON.stringify(fileContent)} assistantDone=${assistantDone} timelineTail=${JSON.stringify(timelineText.slice(-200))}`);
    }
    if (fileOk && Date.now() - lastFileOkLog > 15000) {
      lastFileOkLog = Date.now();
      log(`result file matches expected; waiting assistantDone=${assistantDone} timelineTail=${JSON.stringify(timelineText.slice(-300))}`);
    }
    if (fileOk && assistantDone) {
      log("assistant replied DONE in official UI");
      await sleep(3000);
      log("OFFICIAL_GUI_API_OK");
      process.exit(0);
    }
  }
  await sleep(3000);
}

for (const evt of netEvents.splice(0)) log("NET", evt);
log("OFFICIAL_GUI_API_FAIL: timeout; last body tail=", JSON.stringify((lastBody || "").slice(-600)));
process.exit(1);
