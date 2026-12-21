#!/usr/bin/env node
// Open a Figma file in the bridge's own Chrome and start the agent in it, over the DevTools
// protocol. Its window opens in the background; nothing is clicked, typed or brought to the front.
//
//   node cdp.mjs <devtools port> <figma url> <loader expression>
//
// Exit 0: the loader ran. Exit 3: the tab has no plugin API (not logged in, or view access only).
const [port, url, loader] = process.argv.slice(2);
const WAIT = Number(process.env.FIGMA_BRIDGE_LOAD_WAIT || 60) * 1000;
const key = (u) => (String(u).match(/figma\.com\/(?:design|file|board)\/([^/?#]+)/) || [])[1];

const { webSocketDebuggerUrl } = await (await fetch(`http://127.0.0.1:${port}/json/version`)).json();
const ws = new WebSocket(webSocketDebuggerUrl);
await new Promise((ok, no) => { ws.onopen = ok; ws.onerror = () => no(new Error(`cdp.mjs: Chrome refused the DevTools connection on port ${port}`)); });
let seq = 0;
const waiting = new Map();
ws.onmessage = (m) => {
  const d = JSON.parse(m.data);
  const w = waiting.get(d.id);
  if (!w) return;
  waiting.delete(d.id);
  if (d.error) w.no(new Error(d.error.message)); else w.ok(d.result);
};
const send = (method, params = {}, sessionId) => new Promise((ok, no) => {
  const id = ++seq;
  waiting.set(id, { ok, no });
  ws.send(JSON.stringify({ id, method, params, sessionId }));
});

// A fresh one every time: an old one can hold a stale copy of the document. Tabs this
// browser no longer needs (the empty start tab, a login page that has been dealt with, and
// further down an older tab of the same file) are closed, so the window does not fill up.
const old = (await send('Target.getTargets')).targetInfos.filter((t) => t.type === 'page');
// Always a window of its own: Figma exposes the plugin API only in a visible tab, and a
// background tab behind another one never becomes visible.
const { targetId } = await send('Target.createTarget', { url, background: true, newWindow: true });
for (const t of old) {
  const stale = /^(about:blank|chrome:\/\/(newtab|new-tab-page)\/?)$/.test(t.url) || /figma\.com\/(login|signup)/.test(t.url);
  if (stale) await send('Target.closeTarget', { targetId: t.targetId }).catch(() => {});
}
// figma.com has to reach the local server; without this Chrome asks in a prompt.
// The permission was renamed between Chrome versions, so try each name.
for (const p of ['localNetworkAccess', 'localNetwork', 'loopbackNetwork']) {
  await send('Browser.grantPermissions', { origin: 'https://www.figma.com', permissions: [p] }).catch(() => {});
}

const { sessionId } = await send('Target.attachToTarget', { targetId, flatten: true });
const evaluate = async (expression, awaitPromise = false) => {
  const r = await send('Runtime.evaluate', { expression, awaitPromise, returnByValue: true }, sessionId);
  if (r.exceptionDetails) throw new Error(r.exceptionDetails.exception?.description || r.exceptionDetails.text);
  return r.result.value;
};
let state = {};
for (const end = Date.now() + WAIT; Date.now() < end;) {
  try { state = JSON.parse(await evaluate('JSON.stringify({ figma: typeof figma, path: location.pathname })')); } catch { /* the page is still navigating */ }
  if (state.figma === 'object' || /^\/(login|signup)/.test(state.path || '')) break;
  await new Promise((r) => setTimeout(r, 500));
}
if (state.figma !== 'object') {
  console.error(`connect.sh: the bridge's Chrome window has no plugin API for this file (it shows ${state.path || 'nothing yet'}).
It is either not logged in to Figma or the account can only view the file. Ask the user to switch to
the bridge's Chrome window (on macOS a second Chrome icon in the Dock; the file is already open), log in to
Figma there once, and then run connect.sh again. The login stays in that profile.`);
  process.exit(3);
}
await evaluate(loader, true);
// An older tab of this file is done with when it ran this channel, or no agent at all. Tabs
// of other channels stay: another agent may be working in them. A busy tab stays too.
const TAG = `window.__fb ? window.__fb.port + '/' + window.__fb.ch : typeof figma`;
const mine = await evaluate(TAG);
for (const t of old.filter((t) => key(url) && key(t.url) === key(url))) {
  const tag = await Promise.race([
    send('Target.attachToTarget', { targetId: t.targetId, flatten: true })
      .then((a) => send('Runtime.evaluate', { expression: TAG, returnByValue: true }, a.sessionId))
      .then((r) => r.result.value),
    new Promise((r) => setTimeout(r, 3000).unref()),
  ]).catch(() => {});
  if (tag === mine || tag === 'object') await send('Target.closeTarget', { targetId: t.targetId }).catch(() => {});
}
ws.close();
