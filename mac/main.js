// HOPE Dome Sim – macOS app: a window with the same index.html as the web version, Syphon and OSC built in.
// Created by Sonarkon – https://github.com/sonarkon/Dome-Sim – MIT License
//
// The page talks to this process like to the Syphon bridge (bridge/syphon-bridge.m): JSON commands in, JSON messages
// and OSC packets out. Pictures do not travel through these messages but stay on the GPU (native/syphon.mm):
//   Syphon server → IOSurface → sharedTexture → VideoFrame in the page
//   page → canvases in an invisible window (host) → IOSurface → Syphon servers
// The host window opens the main window, not the other way round: Electron cannot give the pictures of an offscreen window
// that was opened by a page to the GPU, and the page may only draw into windows it is related to.
const { app, BrowserWindow, Menu, dialog, ipcMain, protocol, session, shell, sharedTexture, systemPreferences, desktopCapturer, screen } = require('electron');
const dgram = require('node:dgram'), fs = require('node:fs'), os = require('node:os'), path = require('node:path');

const PAGE = [path.join(__dirname, 'index.html'), path.join(__dirname, '..', 'index.html')].find(f => fs.existsSync(f));   // packaged app / working copy
const ORIGIN = 'dome://app';
const HOST = `<!doctype html><title>Output</title><style>html,body{margin:0;background:#000;overflow:hidden}canvas{position:absolute;left:0}</style><body><script>open('${ORIGIN}/index.html', 'hope-dome-sim')</script>`;
const native = require(app.isPackaged ? path.join(process.resourcesPath, 'syphon.node') : './build/syphon.node');

let win = null, host = null;   // main window, invisible window for the outputs
const send = data => { if (win && !win.isDestroyed()) win.webContents.send('dome', data); };
const sendJSON = o => send(JSON.stringify(o));

/* ───── Syphon → page ───── */
const subs = new Map();      // layer slot → { slot, uuid, interval, source, last, flying, missed, timer, size }
const sources = new Map();   // uuid → { id, subs } – one Syphon client per server, shared by all layers that show it
let serverList = '';
function sendServers(force) {
  const list = native.servers();
  if (list === serverList && !force) return;
  serverList = list; send(`{"type":"servers","servers":${list}}`);
}
function subscribe({ slot, uuid, fps }) {
  let s = subs.get(slot);
  if (s && s.uuid !== uuid) { unsubscribe(slot); s = null; }
  if (!s) {
    let src = sources.get(uuid);
    if (!src) {
      const id = native.openSource(uuid);
      if (!id) { sendJSON({ type: 'error', slot, code: 'server_not_found', message: 'Syphon server not found' }); return; }
      sources.set(uuid, src = { id, subs: new Set(), closing: 0 });
    }
    clearTimeout(src.closing);
    s = { slot, uuid, source: src, last: 0, flying: 0, missed: false, timer: 0 };
    subs.set(slot, s); src.subs.add(s);
  }
  s.interval = 1000 / Math.min(Math.max(fps || 30, 5), 120); s.size = '';   // the size is announced (again) with the next frame
  native.fetch(s.source.id);   // the current picture, also if the source is standing still
}
function unsubscribe(slot) {
  const s = subs.get(slot);
  if (!s) return;
  const src = s.source;
  clearTimeout(s.timer); subs.delete(slot); src.subs.delete(s);
  // kept for a moment: the same source is often needed again right away (changed settings, undo, project switch)
  if (!src.subs.size) src.closing = setTimeout(() => { native.closeSource(src.id); sources.delete(s.uuid); }, 3000);
}
function onFrame(sourceId, frame, surface, width, height) {
  const src = [...sources.values()].find(x => x.id === sourceId), now = performance.now();
  let users = 1;
  const done = () => { if (--users === 0) native.releaseFrame(frame); };
  for (const s of src ? src.subs : []) {
    // Page still busy or too early for the chosen frame rate: ask again later, so that the last frame of a source that
    // stops is never missing
    if (s.flying >= 3) { s.missed = true; continue; }
    const wait = s.last + s.interval - 4 - now;
    if (wait > 0) { if (!s.timer) s.timer = setTimeout(() => { s.timer = 0; native.fetch(src.id); }, wait); continue; }
    s.last = Math.max(s.last + s.interval, now - s.interval);
    if (s.size !== width + 'x' + height) { s.size = width + 'x' + height; sendJSON({ type: 'info', slot: s.slot, w: width, h: height }); }
    let shared;
    users++;
    try {
      shared = sharedTexture.importSharedTexture({
        textureInfo: { pixelFormat: 'bgra', codedSize: { width, height }, colorSpace: { primaries: 'bt709', transfer: 'iec61966-2-1', matrix: 'rgb', range: 'full' }, handle: { ioSurface: surface } },
        allReferencesReleased: done,
      });
    } catch (e) { done(); console.error(e); continue; }
    s.flying++;
    sharedTexture.sendSharedTexture({ frame: win.webContents.mainFrame, importedSharedTexture: shared }, s.slot)
      .catch(() => {})   // fails while the page is loading
      .finally(() => { s.flying--; shared.release(); if (s.missed && subs.get(s.slot) === s) { s.missed = false; native.fetch(src.id); } });
  }
  done();
}

/* ───── Page → Syphon ───── */
const outs = new Map();      // output id → { server, rect } – rect: its part of the host window, set by the page
const painted = new Map();   // token → { texture, users } being published
let nextToken = 1, layout = { w: 0, h: 0 };
function startOutput({ id, name }) {
  const o = outs.get(id) || { rect: null };
  if (o.server) native.closeServer(o.server);
  o.server = native.openServer(name || 'HOPE Dome Sim');
  outs.set(id, o);
  if (!o.server) sendJSON({ type: 'error', code: 'server_create_failed', message: 'Syphon server could not be created' });
  else host.webContents.startPainting();
  sendJSON({ type: 'out', id, active: !!o.server });
  sendServers();
}
function stopOutput(id) {
  const o = outs.get(id);
  if (o) { native.closeServer(o.server); outs.delete(id); }
  if (!outs.size && host && !host.isDestroyed()) host.webContents.stopPainting();
  sendJSON({ type: 'out', id, active: false });
}
const isSize = n => Number.isInteger(n) && n > 0 && n <= 16384;
function setLayout({ w, h, rects }) {
  if (!isSize(w) || !isSize(h) || !rects) return;
  layout = { w, h };
  for (const [id, o] of outs) { const r = rects[id]; o.rect = Array.isArray(r) && r.every(Number.isInteger) ? r : null; }
  host.setContentSize(w, h);
}
function onPaint(e) {
  const t = e.texture;
  if (!t) return;
  const { codedSize: size, handle } = t.textureInfo, token = nextToken++;
  let users = 1;
  painted.set(token, () => { if (--users === 0) { painted.delete(token); t.release(); } });
  // While the size changes, the window may still deliver pictures with the old arrangement: left out
  if (size.width === layout.w && size.height === layout.h) {
    for (const o of outs.values()) if (o.server && o.rect && native.publish(o.server, handle.ioSurface, token, ...o.rect)) users++;
  }
  onPublished(token);
}
function onPublished(token) { const done = painted.get(token); if (done) done(); }

/* ───── OSC → page (packets as they are, first byte 0x7F) ───── */
let osc = null;
function stopOsc() { if (osc) { osc.removeAllListeners(); osc.on('error', () => {}); try { osc.close(); } catch (e) {} osc = null; } }
function startOsc({ port, net }) {
  stopOsc();
  const s = osc = dgram.createSocket('udp4');
  s.on('error', () => { if (osc === s) stopOsc(); sendJSON({ type: 'osc', active: false, port }); });
  s.on('message', m => { if (m.length >= 4 && m.length <= 8192) send(Buffer.concat([Buffer.from([0x7f]), m])); });
  s.bind(port, net ? '0.0.0.0' : '127.0.0.1', () => {
    const own = Object.values(os.networkInterfaces()).flat().filter(a => a.family === 'IPv4' && !a.internal).map(a => a.address);
    sendJSON({ type: 'osc', active: true, port, addresses: net ? own : ['127.0.0.1'] });
  });
}

ipcMain.on('dome', (e, text) => {
  if (!win || e.sender !== win.webContents) return;
  let m; try { m = JSON.parse(text); } catch (x) { return; }
  const slot = m.slot & 7, id = m.id === 1 ? 1 : 0;
  if (m.cmd === 'list') sendServers(true);
  else if (m.cmd === 'subscribe') subscribe({ slot, uuid: String(m.uuid), fps: +m.fps });
  else if (m.cmd === 'unsubscribe') unsubscribe(slot);
  else if (m.cmd === 'out_start') startOutput({ id, name: String(m.name || '').slice(0, 200) });
  else if (m.cmd === 'out_layout') setLayout(m);
  else if (m.cmd === 'out_stop') stopOutput(id);
  else if (m.cmd === 'osc_start') { if (Number.isInteger(m.port) && m.port >= 1024 && m.port <= 65535) startOsc({ port: m.port, net: !!m.net }); }
  else if (m.cmd === 'osc_stop') stopOsc();
  else if (m.cmd === 'hello') { menu(m.lang === 'de'); sendDisplays(); sendJSON({ type: 'fullscreen', on: win.isFullScreen() }); }
  else if (m.cmd === 'dome_fullscreen') domeFullscreen(m.display);
});
function resetPage() {   // the page is (re)loaded or closed: it subscribes to everything again itself
  for (const slot of [...subs.keys()]) unsubscribe(slot);
  for (const id of [...outs.keys()]) stopOutput(id);
  stopOsc();
}

/* ───── Window ───── */
const openLink = url => { if (/^https:\/\//.test(url)) shell.openExternal(url); };
const DOME_WINDOW = { minWidth: 100, minHeight: 100, title: 'HOPE Dome Sim', backgroundColor: '#000000', webPreferences: { preload: undefined, backgroundThrottling: false } };
const WINDOW = {
  width: 1500, height: 950, minWidth: 900, minHeight: 600, title: 'HOPE Dome Sim', backgroundColor: '#0b0d14',
  titleBarStyle: 'hiddenInset', trafficLightPosition: { x: 16, y: 16 },   // the top bar of the page is the title bar
  webPreferences: { preload: path.join(__dirname, 'preload.js'), backgroundThrottling: false },   // the outputs keep running when the window is covered
};
function createWindows() {
  host = new BrowserWindow({
    width: 64, height: 64, show: false, frame: false, enableLargerThanScreen: true,
    webPreferences: { backgroundThrottling: false, offscreen: { useSharedTexture: true, deviceScaleFactor: 1 } },
  });
  host.webContents.setFrameRate(60); host.webContents.stopPainting();
  host.webContents.on('paint', onPaint);
  host.webContents.setWindowOpenHandler(() => ({ action: 'allow', overrideBrowserWindowOptions: WINDOW }));
  host.webContents.on('did-create-window', setupWindow);
  host.loadURL(ORIGIN + '/host.html');
}
/* ───── Domemaster window on another display ───── */
let domeWin = null;
function sendDisplays() {   // all displays except the one with the main window
  if (!win || win.isDestroyed()) return;
  const own = screen.getDisplayMatching(win.getBounds()).id;
  sendJSON({ type: 'displays', list: screen.getAllDisplays().filter(d => d.id !== own)
    .map(d => ({ id: d.id, name: d.label || 'Display', w: Math.round(d.size.width * d.scaleFactor), h: Math.round(d.size.height * d.scaleFactor) })) });
}
function domeFullscreen(id) {
  const w = domeWin, d = screen.getAllDisplays().find(x => x.id === id);
  if (!w || w.isDestroyed() || !d) return;
  const go = () => {
    if (w.isDestroyed()) return;
    w.setBounds(d.workArea);
    w.webContents.executeJavaScript('document.documentElement.requestFullscreen()', true).catch(() => {});   // the same as F in that window
  };
  if (w.isFullScreen()) { w.once('leave-full-screen', () => setTimeout(go, 100)); w.webContents.executeJavaScript('document.exitFullscreen()').catch(() => w.setFullScreen(false)); } else go();
}
function askClose() {
  const de = app.getLocale().startsWith('de');
  return {
    type: 'question', defaultId: 1, cancelId: 1, buttons: de ? ['Schließen', 'Abbrechen'] : ['Close', 'Cancel'],
    message: de ? 'Es läuft noch eine Ausgabe. Trotzdem schließen?' : 'An output is still running. Close anyway?',
  };
}
function setupWindow(w) {
  win = w;
  const wc = win.webContents;
  wc.setWindowOpenHandler(({ url }) => {
    if (url && url !== 'about:blank') { openLink(url); return { action: 'deny' }; }
    return { action: 'allow', overrideBrowserWindowOptions: { ...DOME_WINDOW } };
  });
  wc.on('did-create-window', w => { domeWin = w; w.on('closed', () => { if (domeWin === w) domeWin = null; }); });
  for (const [ev, on] of [['enter-full-screen', true], ['leave-full-screen', false]]) win.on(ev, () => { sendJSON({ type: 'fullscreen', on }); sendDisplays(); });
  win.on('moved', sendDisplays);
  wc.on('will-navigate', (e, url) => { if (!url.startsWith(ORIGIN + '/')) { e.preventDefault(); openLink(url); } });
  wc.on('did-start-navigation', d => { if (d.isMainFrame && !d.isSameDocument) resetPage(); });
  // While something is being shown or sent: ask first. When closing, without stopping the outputs meanwhile.
  let closing = false;
  win.on('close', async e => {
    if (closing || (!outs.size && BrowserWindow.getAllWindows().length <= 2)) return;
    e.preventDefault();
    const { response } = await dialog.showMessageBox(win, askClose());
    if (response === 0 && win) { closing = true; win.close(); }
  });
  wc.on('will-prevent-unload', e => { if (closing || dialog.showMessageBoxSync(win, askClose()) === 0) e.preventDefault(); });
  win.on('closed', () => { resetPage(); win = null; for (const w of BrowserWindow.getAllWindows()) w.destroy(); });
}
// Menu entries call the functions of the page (window.domeMenu). The page tells its language once it has loaded.
function menu(de) {
  const t = (en, german) => de ? german : en, line = { type: 'separator' };
  const item = (label, key, accelerator) => ({ label, accelerator, click: () => { if (win) win.webContents.executeJavaScript(`window.domeMenu && domeMenu('${key}')`, true).catch(() => {}); } });
  Menu.setApplicationMenu(Menu.buildFromTemplate([
    { label: app.name, submenu: [
      { role: 'about' }, line, item(t('Settings …', 'Einstellungen …'), 'prefs', 'Cmd+,'), line,
      { role: 'services' }, line, { role: 'hide' }, { role: 'hideOthers' }, { role: 'unhide' }, line, { role: 'quit' }] },
    { label: t('File', 'Ablage'), submenu: [
      item(t('New project', 'Neues Projekt'), 'new', 'Cmd+N'), item(t('Open …', 'Öffnen …'), 'open', 'Cmd+O'), line,
      item(t('Save', 'Sichern'), 'save', 'Cmd+S'), item(t('Save as …', 'Sichern unter …'), 'saveAs', 'Shift+Cmd+S'), line,
      item(t('Export with media …', 'Export mit Medien …'), 'export'), item(t('Save domemaster as PNG', 'Domemaster als PNG sichern'), 'png')] },
    { label: t('Edit', 'Bearbeiten'), submenu: [
      item(t('Undo', 'Widerrufen'), 'undo', 'Cmd+Z'), item(t('Redo', 'Wiederholen'), 'redo', 'Shift+Cmd+Z'), line,
      { role: 'cut' }, { role: 'copy' }, { role: 'paste' }, { role: 'selectAll' }] },
    { label: t('View', 'Darstellung'), submenu: [
      item(t('Inside', 'Innen'), 'inside'), item(t('Outside', 'Außen'), 'outside'), item('Domemaster', 'master'), line,
      item(t('Show / hide layers', 'Ebenen ein-/ausblenden'), 'left', 'Alt+Cmd+1'), item(t('Show / hide settings column', 'Einstellungsspalte ein-/ausblenden'), 'right', 'Alt+Cmd+2'),
      item(t('Show / hide frames and names', 'Rahmen und Namen ein-/ausblenden'), 'frames'), item(t('Show / hide grid', 'Raster ein-/ausblenden'), 'grid'), line,
      { label: t('Fullscreen on / off', 'Vollbild ein/aus'), accelerator: 'Ctrl+Cmd+F', click: () => { if (win) win.setFullScreen(!win.isFullScreen()); } }] },
    { label: 'Show', submenu: [
      item(t('Open external window', 'Externes Fenster öffnen'), 'window', 'Cmd+D'), line,
      item(t('Save look as scene', 'Als Szene sichern'), 'addScene'), item(t('Next scene', 'Nächste Szene'), 'next'), item(t('Previous scene', 'Vorige Szene'), 'prev'), line,
      item('Blackout', 'blackout'), item(t('Show mode on / off', 'Show-Modus ein/aus'), 'show')] },
    { role: 'windowMenu' },
    { role: 'help', submenu: [
      item(t('All controls and keys', 'Alle Bedienungen und Tasten'), 'help'), { label: t('HOPE Dome Sim on GitHub', 'HOPE Dome Sim auf GitHub'), click: () => openLink('https://github.com/sonarkon/Dome-Sim') }, line,
      { role: 'reload', accelerator: '' }, { role: 'toggleDevTools' }] },
  ]));
}
// macOS would add its own fullscreen entry to the View menu; the role “togglefullscreen” even appears twice (Fn+F, Ctrl+Cmd+F)
systemPreferences.setUserDefault('NSFullScreenMenuItemEverywhere', 'boolean', false);

protocol.registerSchemesAsPrivileged([{ scheme: 'dome', privileges: { standard: true, secure: true, supportFetchAPI: true } }]);
if (!app.requestSingleInstanceLock()) app.quit();
else {
  app.on('second-instance', () => { if (win) { if (win.isMinimized()) win.restore(); win.focus(); } });
  app.on('window-all-closed', () => app.quit());
  app.whenReady().then(() => {
    protocol.handle('dome', r => {
      const p = new URL(r.url).pathname;
      const html = p === '/index.html' ? fs.readFileSync(PAGE) : p === '/host.html' ? HOST : null;
      return html ? new Response(html, { headers: { 'Content-Type': 'text/html; charset=utf-8' } }) : new Response('404', { status: 404 });
    });
    const ses = session.defaultSession, own = url => String(url).startsWith(ORIGIN);
    ses.setPermissionRequestHandler(async (wc, permission, done, d) => {
      if (!own(d.requestingUrl || wc.getURL()) && wc.getURL() !== 'about:blank') return done(false);
      if (permission === 'media' && (d.mediaTypes || []).includes('video')) return done(await systemPreferences.askForMediaAccess('camera'));
      done(true);
    });
    ses.setDisplayMediaRequestHandler(async (request, done) => {   // only used where macOS has no window picker of its own
      const list = await desktopCapturer.getSources({ types: ['screen'] }).catch(() => []);
      done(list.length ? { video: list[0] } : {});
    }, { useSystemPicker: true });
    if (!native.init(onFrame, onPublished)) console.error('No Metal device');
    setInterval(() => sendServers(false), 800);
    menu(app.getLocale().startsWith('de')); createWindows();
    for (const ev of ['display-added', 'display-removed', 'display-metrics-changed']) screen.on(ev, sendDisplays);
  });
}
