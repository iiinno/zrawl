// Brave か Chromium を 1 つ開き、DevTools の通信だけで操作する（依存を足さないため）
import { spawn } from 'node:child_process';
import { existsSync, mkdtempSync, rmSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';

const found = [process.env.CHROME_PATH, '/usr/bin/brave', '/usr/bin/chromium', '/usr/bin/google-chrome'].find((p) => p && existsSync(p));

export async function open() {
  if (!found) throw new Error('Brave か Chromium が見つからない。CHROME_PATH で場所を渡す');
  const profile = mkdtempSync(path.join(os.tmpdir(), 'site-check-'));
  const env = { ...process.env };
  delete env.LD_PRELOAD;
  const proc = spawn(found, ['--headless=new', '--no-first-run', '--disable-gpu', '--disable-extensions', '--disable-background-networking', '--hide-scrollbars', '--remote-debugging-port=0', `--user-data-dir=${profile}`, 'about:blank'], { env, stdio: ['ignore', 'ignore', 'pipe'], detached: true });
  const close = () => {
    try { process.kill(-proc.pid, 'SIGKILL'); } catch { /* もう終わっている */ }
    rmSync(profile, { recursive: true, force: true, maxRetries: 5 });
  };
  const address = await new Promise((done, fail) => {
    let text = '';
    proc.stderr.on('data', (d) => { text += d; const m = text.match(/ws:\/\/\S+/); if (m) done(m[0]); });
    proc.on('exit', (code) => { close(); fail(new Error(`${found} が起動しない(${code})\n${text}`)); });
  });
  const socket = new WebSocket(address);
  await new Promise((done) => { socket.onopen = done; });
  let id = 0;
  const waiting = new Map();
  const listeners = new Set();
  socket.onmessage = ({ data }) => {
    const message = JSON.parse(data);
    if (!message.id) { listeners.forEach((f) => f(message)); return; }
    const { done, fail } = waiting.get(message.id);
    waiting.delete(message.id);
    message.error ? fail(new Error(message.error.message)) : done(message.result);
  };
  const send = (method, params = {}, sessionId) => new Promise((done, fail) => { waiting.set(++id, { done, fail }); socket.send(JSON.stringify({ id, method, params, sessionId })); });

  async function page({ width, height = 900, scale = 1, reduced = false, scripts = true }) {
    const { targetId } = await send('Target.createTarget', { url: 'about:blank' });
    const { sessionId } = await send('Target.attachToTarget', { targetId, flatten: true });
    const call = (method, params) => send(method, params, sessionId);
    const problems = [];
    const requests = [];
    let loaded;
    listeners.add((m) => {
      if (m.sessionId !== sessionId) return;
      if (m.method === 'Page.loadEventFired') loaded?.();
      if (m.method === 'Runtime.exceptionThrown') problems.push(`例外 ${m.params.exceptionDetails.exception?.description ?? m.params.exceptionDetails.text}`);
      if (m.method === 'Runtime.consoleAPICalled' && ['error', 'warning'].includes(m.params.type)) problems.push(`console ${m.params.args.map((a) => a.value).join(' ')}`);
      if (m.method === 'Log.entryAdded' && ['error', 'warning'].includes(m.params.entry.level)) problems.push(`log ${m.params.entry.text}`);
      if (m.method === 'Network.requestWillBeSent') requests.push(m.params.request.url);
      if (m.method === 'Network.responseReceived' && m.params.response.status >= 400) problems.push(`${m.params.response.status} ${m.params.response.url}`);
    });
    for (const domain of ['Page', 'Runtime', 'Log', 'Network']) await call(`${domain}.enable`);
    await call('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: scale, mobile: width < 700 });
    await call('Emulation.setScriptExecutionDisabled', { value: !scripts });
    if (reduced) await call('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-reduced-motion', value: 'reduce' }] });
    const run = async (expression) => {
      const { result, exceptionDetails } = await call('Runtime.evaluate', { expression: `(async () => { ${expression} })()`, awaitPromise: true, returnByValue: true });
      if (exceptionDetails) throw new Error(exceptionDetails.exception?.description ?? exceptionDetails.text);
      return result.value;
    };
    return {
      problems, requests, call, run,
      async go(url) { const wait = new Promise((done) => { loaded = done; }); await call('Page.navigate', { url }); await wait; if (scripts) await run('await document.fonts.ready; for (let i = 0; i < 100 && [...document.querySelectorAll("main .sec")].some((s) => getComputedStyle(s).contentVisibility === "auto"); i++) await new Promise((r) => setTimeout(r, 20)); await new Promise(requestAnimationFrame);'); },
      async shot(full = false) {
        const clip = full ? { x: 0, y: 0, width, height: (await call('Page.getLayoutMetrics')).cssContentSize.height, scale: 1 } : undefined;
        const { data } = await call('Page.captureScreenshot', { format: 'png', captureBeyondViewport: full, ...(clip && { clip }) });
        return Buffer.from(data, 'base64');
      },
      close: () => send('Target.closeTarget', { targetId }),
    };
  }
  return { page, close };
}
