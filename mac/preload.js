// Connects the page with the app: the same messages as with the Syphon bridge, plus Syphon frames as VideoFrames.
const { contextBridge, ipcRenderer, sharedTexture } = require('electron');

let onMessage = () => {}, onFrame = () => {};
ipcRenderer.on('dome', (_, data) => onMessage(data));
sharedTexture.setSharedTextureReceiver(async ({ importedSharedTexture: shared }, slot) => {
  try { onFrame(slot, shared.getVideoFrame()); } finally { shared.release(); }   // the VideoFrame keeps the picture alive
});
contextBridge.exposeInMainWorld('domeNative', {
  version: process.versions.electron,
  send: text => ipcRenderer.send('dome', String(text)),
  onMessage: fn => { onMessage = fn; },   // fn(string | Uint8Array)
  onFrame: fn => { onFrame = fn; },       // fn(slot, VideoFrame)
});
