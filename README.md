# HOPE Dome Sim

**A browser-based dome projection simulator** – preview 2D content, panoramas and pre-rendered fulldome material on a dome, check it from any seat, and send the result on as a domemaster via Syphon – or output it directly to an external monitor.

Created by **Sonarkon** · <https://github.com/sonarkon/Dome-Sim>

🔗 **[Try it online](https://sonarkon.github.io/Dome-Sim/)** – runs in the browser, no install (Syphon in/out is available only in the local macOS version, see [Quick start](#quick-start)).

*Deutsche Kurzfassung weiter unten.*

![HOPE Dome Sim – inside view with layers, corner handles and the control panels](docs/images/inside-view.png)

*Inside view from a seat: layers with corner handles, grid with cell IDs (A1 …), view & dome settings, domemaster window and Syphon options.*

<p align="center">
  <img src="docs/images/domemaster-window.png" alt="The separate domemaster window showing the 1:1 fisheye output" width="520">
</p>

*The separate domemaster window (1:1 fisheye, front at the bottom) with grid, cell IDs and tools switched on – ready to drag to an external monitor and go fullscreen.*

---

## What it does

- **Three views:** inside (from a seat, rectilinear or fisheye), outside (cut-away) and the flat **domemaster** (1:1 fisheye).
- **Up to 8 layers** with order (drag & drop), lock, visibility, opacity and blend modes (over / add / subtract / multiply / screen).
- **Placement:** flat screen, quad in domemaster plane, quad in azimuth/elevation, 360° panorama band, full domemaster. Corner-pin warp, keystone, per-side edge feather with falloff curve, source crop, flips.
- **Edge extension** for videos on a solid background (stretch edge pixels or fill with the median edge color).
- **Grid overlay** with adjustable resolution (45°/30° down to 10°/5°) and optional labels: cell IDs (A1 …) or az/el coordinates. Toggle and strength sit in the toolbar; the grid can also be shown in the domemaster window and the domemaster Syphon output.
- **Audience position:** eye height, dome rim height (springline offset), seat distance/angle, draggable seat in the outside view.
- **Tilted domes and front direction:** *Dome tilt* (0–45°, front rim down) for the 3D views; *Rotate content* turns all layers together around the zenith, in the views and in every output.
- **Scenes:** save the look of all layers (position, mapping, opacity, order …) and crossfade between looks; **blackout** with its own fade time. The sources belong to the layers and stay the same in all scenes.
- **OSC input** (via the bridge, macOS) for scenes, blackout and layer values, see [OSC](#osc-macos-only).
- **Sources:** Syphon (via the bridge, macOS), camera / virtual cam, window / screen capture, video files (loop, play/pause, scrub timeline) and still images, built-in test patterns (16:9, 2:1 equirect, 1:1 domemaster).
- **Projects:** saved automatically, with a list of recent projects to switch between. Save and open them as files (`Cmd/Ctrl+S`, `Cmd/Ctrl+O`), or export one file including all videos and images for another computer.
- **Outputs:** Syphon servers for the domemaster and/or the current view, plus a separate **domemaster window** for an external monitor.
- **Show mode:** throttles only the local preview so outputs get more GPU.
- English and German UI (English by default; switch in the top left).

Domemaster orientation follows the [IMERSA guidelines](https://imersa.org/guidelines): zenith in the center, horizon on the edge, **front at the bottom**, left/right as seen from the dome center.

## Requirements

| Part | Platform |
|---|---|
| **Simulator** (`index.html`) | Any current browser with WebGL2 (Chrome, Edge, Safari, Firefox) on **macOS, Windows and Linux**. |
| **Syphon bridge** (`bridge/`) | **macOS only** (Syphon exists only there). Needs the Xcode Command Line Tools and a `Syphon.framework`. |

Without the bridge everything except Syphon in/out works on every platform: camera / virtual cam (e.g. OBS Virtual Camera, also useful with Spout on Windows), window / screen capture, video files and the domemaster window.

## Built with

No frameworks, no npm, no build step – the whole project is plain files you can read and edit.

| Part | Language | What it uses |
|---|---|---|
| **Simulator** – `index.html` (single file: HTML + CSS + JavaScript) | JavaScript (ES2020), GLSL ES 3.00 | Browser APIs only: **WebGL2** (dome raycasting, layers, blending and warping run in a fragment shader), Canvas 2D (overlays, test patterns), `getUserMedia` / `getDisplayMedia` (camera, window / screen), `WebSocket` (bridge), `localStorage` / IndexedDB (state, media files). No third-party libraries. |
| **Syphon bridge** – `bridge/syphon-bridge.m` | Objective-C (macOS) | Apple system frameworks (Foundation, Metal, CoreImage, ImageIO, CommonCrypto) plus **Syphon.framework**, loaded at runtime. Its small HTTP/WebSocket server is hand-written on BSD sockets – no extra dependencies. Compiled with `clang` from the Xcode Command Line Tools (`bridge/build.sh`). |
| **Launchers** – `start.command`, `start.sh`, `start.bat` | Bash / batch | `python3 -m http.server` serves the folder when the bridge is not used – Python 3 is the only runtime dependency, and only for this static server. |

## Quick start

```bash
git clone https://github.com/sonarkon/Dome-Sim.git
cd Dome-Sim
```

Then start it with one double-click (or from the terminal):

| System | Start | What happens |
|---|---|---|
| **macOS** | `start.command` | Builds and runs the Syphon bridge and opens <http://localhost:8766>. Without the Xcode Command Line Tools it falls back to the plain server below. |
| **Windows** | `start.bat` | Plain local server, opens <http://localhost:8765/index.html> (needs Python 3). |
| **Linux / macOS without Syphon** | `./start.sh` | Plain local server, opens <http://localhost:8765/index.html> (needs Python 3). |

You can also open `index.html` directly in Chrome; a local server is more robust (e.g. for Safari and camera permissions).

### Syphon (macOS only)

1. Run `start.command` (first run builds the bridge; needs the Xcode Command Line Tools: `xcode-select --install`).
2. The bridge needs a **`Syphon.framework`**. It looks next to the binary (`bridge/Syphon.framework`), in `/Library/Frameworks`, in `$SYPHON_FRAMEWORK`, and inside installed apps (Millumin, Resolume, VDMX …). If you have none of those, download the framework from the [Syphon releases](https://github.com/Syphon/Syphon-Framework/releases) and drop `Syphon.framework` into `bridge/`.
3. In the app choose *Syphon (via bridge)* for a layer and pick the server; enable *Syphon output* to publish the domemaster.
4. Input and output run at 30 fps by default. For 60 fps set *Frame rate* in the layer's source settings and under *Syphon output*; this costs more CPU and GPU.

Nothing from Syphon is redistributed here. The bridge listens on `127.0.0.1` only (the OSC port can be opened to the local network, see below).

### OSC (macOS only)

Start the bridge, then choose *From this computer* or *From the network* under *OSC input* and set the UDP port (default 8000). The app shows the address to send to and the last message received. OSC has no password: with *From the network*, everybody in the same network can control the app. The setting belongs to the browser, not to the project.

| Address | Value | Effect |
|---|---|---|
| `/scene/3` or `/scene 3` | – / number | start scene 3 |
| `/scene "Intro"` | text | start a scene by its name |
| `/scene/next`, `/scene/prev` | – | next / previous scene |
| `/fade` | 0 – 20 | scene fade in seconds |
| `/blackout` | 1 / 0, or none | on / off, or toggle |
| `/rotate` | degrees | turn all layers around the zenith |
| `/layer/2/opacity` | 0 – 1 | opacity |
| `/layer/2/azimuth`, `…/elevation`, `…/roll`, `…/size` | degrees | placement |
| `/layer/2/on` | 1 / 0 | show / hide |
| `/layer/2/play`, `/layer/2/restart` | 1 / 0, – | videos: play / pause, start from the beginning |

Layers are addressed by number (1 = A) or letter (`/layer/B/opacity`). Scene and restart commands ignore the value 0, which many controllers send when a button is released.

> **Downloaded the ZIP instead of cloning?** macOS may block the double-click (“unidentified developer”). Run once: `xattr -dr com.apple.quarantine .` in the project folder, or right-click → Open.

## Controls (short)

| Action | Gesture |
|---|---|
| Look around / orbit | drag |
| Eye height / walk around the dome (inside view) | two-finger scroll ↑↓ / ←→ |
| Seat distance | Cmd + two-finger scroll (macOS) or the slider |
| Zoom | pinch, `+` / `−` |
| Move layer / warp corners | drag surface / drag corner handles |
| Scale layer | Alt + scroll |
| Views | `1` `2` `3` |
| Show/hide frames | `R` |
| Show/hide grid | `G` |
| Columns | `[` `]` `H` |
| Show mode | `S` |
| Domemaster window | `D` (double-click or `F` in it for fullscreen) |
| Undo / redo (layers) | `Cmd/Ctrl+Z` / `Shift+Cmd/Ctrl+Z` |
| Save project as a file / save as … | `Cmd/Ctrl+S` / `Shift+Cmd/Ctrl+S` |
| Open project file | `Cmd/Ctrl+O` or drop the file on the page |
| Add video or image | drop the file on the page (new layer) or on a layer row (replace its source) |

## Good to know

- **Projects live in the browser.** Every project is saved automatically in this browser, separately for each address (`localhost:8766` and the hosted page have their own lists). Clearing the browser data removes them, so save important projects as a file.
- **Project files:** *Save* writes a small `.json` with all settings, but without media. In Chrome and Edge, saving again updates the same file; other browsers download a new copy each time. *Export with media* writes a `.domesim` file that also contains the videos and images (up to 4 GB in total). It is an ordinary ZIP archive: rename it to `.zip` to get at the files.
- **Media files are remembered.** Videos and images up to 500 MB are kept in the browser's own storage on this computer, so layers survive a reload. Larger files, and `.json` projects opened on another computer, ask for the file again. Nothing is uploaded.
- **Video codecs** depend on the browser: H.264 MP4 and VP9/AV1 WebM are safe choices, ProRes and HAP do not play.
- **Transparency:** the alpha channel of images (PNG, WebP) and of WebM videos is used, so logos, frames and masks can be placed on top. A mask is a square domemaster image with a transparent hole, as the top layer with the mapping *Full domemaster*. For Syphon sources switch on *Alpha channel* in the layer's source settings (*straight alpha* if semi-transparent areas look too bright); it is off by default because some apps send an unusable alpha channel.
- **Still image:** *Save domemaster as PNG* writes the current domemaster in the resolution chosen under *Max. resolution*.
- **During a show** the Syphon outputs keep running when the browser window is covered or in the background, the display is kept awake, and the browser asks before the page is closed.

## Credits & licenses

- **HOPE Dome Sim** – © 2026 Sonarkon · <https://github.com/sonarkon/Dome-Sim> · [MIT License](LICENSE)
- **Syphon** – © the Syphon contributors, BSD 2-clause. <https://github.com/Syphon/Syphon-Framework> · <https://syphon.github.io/>
- Domemaster conventions: [IMERSA guidelines](https://imersa.org/guidelines).

## Support

HOPE Dome Sim is free and open source. If it helps your work, you can support its development on **Ko-fi**:

[![Support on Ko-fi](https://img.shields.io/badge/Ko--fi-Support%20Sonarkon-ff5e5b?logo=ko-fi&logoColor=white)](https://ko-fi.com/sonarkon)

---

## Kurzfassung (Deutsch)

**HOPE Dome Sim** ist ein Kuppelprojektions-Simulator im Browser von **Sonarkon**: 2D-Inhalte, Panoramen und vorgerendertes Fulldome-Material auf der Kuppel ansehen, von jedem Sitzplatz prüfen und den Domemaster per Syphon weitergeben – oder direkt auf einen externen Monitor ausgeben.

- ☕ **Unterstützen:** <https://ko-fi.com/sonarkon>
- 🔗 **Online ausprobieren:** <https://sonarkon.github.io/Dome-Sim/> (ohne Syphon; das gibt es nur lokal unter macOS).
- Der **Simulator** läuft in jedem aktuellen Browser auf **macOS, Windows und Linux**.
- Die **Syphon-Brücke** (`bridge/`) gibt es nur für **macOS**. Ohne Brücke funktionieren Kamera/Virtual Cam, Fenster-Aufnahme, Videodatei und das Domemaster-Fenster überall.
- Start mit Syphon: `./bridge/start.command`, ohne Syphon: `python3 -m http.server 8765`.
- **Technik:** der Simulator ist reines HTML/CSS/JavaScript mit WebGL2 (keine Bibliotheken, kein Build); die Brücke ist Objective-C mit Syphon.framework; Python 3 wird nur als einfacher lokaler Webserver verwendet.
- Videos und Bilder lassen sich auf die Seite ziehen und bleiben nach dem Neuladen erhalten (bis 500 MB, nur lokal im Browser). Rückgängig mit `Cmd/Strg+Z`, Standbild über *Domemaster als PNG speichern*.
- **Projekte** werden automatisch im Browser gespeichert und stehen unter *Zuletzt verwendet*. `Cmd/Strg+S` speichert eine Projektdatei (ohne Medien), `Cmd/Strg+O` öffnet sie. *Export mit Medien* packt alles samt Videos und Bildern in eine Datei für einen anderen Rechner (bis 4 GB).
- **Geneigte Kuppeln:** *Kuppelneigung* (0–45°, vorderer Rand unten) für die 3D-Ansichten; *Inhalt drehen* dreht alle Layer gemeinsam um den Zenit, auch in den Ausgaben.
- **Szenen und OSC:** Stände aller Layer als Szenen sichern und überblenden, dazu Blackout. Über die Brücke auch per OSC steuerbar (`/scene/3`, `/blackout 1`, `/layer/2/opacity 0.5`), alle Befehle stehen oben unter [OSC](#osc-macos-only).
- **Transparenz:** Der Alphakanal von Bildern (PNG, WebP) und WebM-Videos wird berücksichtigt, z. B. für Logos und Masken. Für Syphon-Quellen in den Quellen-Einstellungen des Layers *Alphakanal* einschalten (*Straight Alpha*, falls halbtransparente Stellen zu hell sind).
- Die Oberfläche ist zweisprachig (Standard Englisch, DE/EN-Umschalter oben links).
