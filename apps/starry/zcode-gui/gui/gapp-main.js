// Electron probe: writes diagnostics to a file because Chromium replaces the
// process stdio once the browser starts.
const fs = require('fs');
const { app, BrowserWindow } = require('electron');

const OUT = '/tmp/gapp-diag.txt';
const log = (...a) => {
  try { fs.appendFileSync(OUT, a.join(' ') + '\n'); } catch (_) {}
};

// Chromium's child-process bootstrap dies on this kernel (fork/exec of the
// zygote hits a V8 CHECK), so run everything in-process: no zygote, no GPU
// process, no sandbox.
for (const s of ['no-sandbox', 'no-zygote', 'in-process-gpu', 'disable-gpu',
                 'disable-gpu-compositing', 'disable-dev-shm-usage',
                 'disable-setuid-sandbox', 'disable-features=VizDisplayCompositor']) {
  app.commandLine.appendSwitch(s);
}
app.disableHardwareAcceleration();

log('MAIN_ENTER wayland=' + (process.env.WAYLAND_DISPLAY || 'none'));

app.whenReady().then(async () => {
  log('APP_READY');
  // Electron sandboxes renderers by default. As root with --no-sandbox, a
  // sandboxed renderer still gets `--enable-sandbox` appended, which makes
  // IsSandboxEnabled() true again and the renderer aborts with the
  // "Running as root without --no-sandbox" FATAL. Turn the renderer sandbox
  // off explicitly so the child gets `--no-sandbox` only.
  const win = new BrowserWindow({
    show: true,
    width: 900,
    height: 620,
    webPreferences: { sandbox: false },
  });
  win.webContents.on('render-process-gone', (_e, d) => log('RENDERER_GONE ' + JSON.stringify(d)));
  win.webContents.on('did-finish-load', () => log('DID_FINISH_LOAD'));
  win.webContents.on('did-fail-load', (_e, c, desc) => log('DID_FAIL_LOAD ' + c + ' ' + desc));
  win.webContents.on('paint', (_e, _d, img) => log('PAINT ' + JSON.stringify(img.getSize())));

  // A tiny interactive page so a recording can show real input handling.
  const html = `<!doctype html>
<html><body style="margin:0;background:#0b1220;color:#eaf2ff;font:700 36px sans-serif">
  <div style="padding:32px 48px">
    <div style="color:#7fd1ff">ZCode on StarryOS</div>
    <div id="n" style="font-size:64px;margin:18px 0">0</div>
    <button id="b" style="font:700 30px sans-serif;padding:14px 28px;border-radius:12px;
      border:0;background:#2b6cff;color:#fff">Click me</button>
    <div id="k" style="margin-top:18px;color:#9fe6a0;font-size:30px"></div>
  </div>
  <script>
    let n = 0;
    const el = document.getElementById('n');
    document.getElementById('b').addEventListener('click', () => {
      el.textContent = String(++n);
    });
    window.addEventListener('keydown', (e) => {
      if (e.key.length === 1) document.getElementById('k').textContent += e.key;
    });
  </script>
</body></html>`;
  try {
    await win.loadURL('data:text/html,' + encodeURIComponent(html));
    log('LOAD_RESOLVED');
  } catch (e) {
    log('LOAD_REJECTED ' + e.message);
  }

  setTimeout(async () => {
    try {
      const img = await win.webContents.capturePage();
      log('CAPTURED empty=' + img.isEmpty() + ' bytes=' + img.toPNG().length +
          ' size=' + JSON.stringify(img.getSize()));
    } catch (e) {
      log('CAPTURE_FAILED ' + e.message);
    }
    log('VERSIONS ' + JSON.stringify(process.versions).slice(0, 220));
  }, 10000);

  setTimeout(() => { log('APP_EXIT'); app.quit(); }, 200000);
});
