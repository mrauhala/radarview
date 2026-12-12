# 12. Reference

- [Key bindings and gestures](#key-bindings-and-gestures)
- [Command line](#command-line)
- [File formats](#file-formats)
- [Conventions](#conventions)
- [Troubleshooting](#troubleshooting)
- [Glossary](#glossary)
- [Data and map credits](#data-and-map-credits)

## Key bindings and gestures

These tables were generated from the app's binding table. The same table drives the keyboard, the menus and
**Help ▸ Keyboard & Gestures** (⌘?), so the window in the app is always current. "menu" marks a command that
is in the menus but has no key. Letter keys are shown as capitals but pressed without Shift unless ⇧ is shown;
⇧ is Shift, ⌥ Option, ⌘ Command, ⌃ Control.

Quantity keys and most view keys act on the focused viewport (the one under the pointer, or chosen with Tab).

### Data

| Keys | Action |
|---|---|
| `Z` | Reflectivity DBZH |
| `T` | Total reflectivity TH |
| `V` | Radial velocity (dealiased VRADDH by default; ⇧V: raw) |
| `W` | Spectrum width WRADH |
| `D` | Differential reflectivity ZDR |
| `C` | Correlation RHOHV |
| `K` | Specific differential phase KDP |
| `P` | Differential phase PHIDP |
| `H` | Hydrometeor class HCLASS |
| `N` | Signal-to-noise SNR |
| `Q` | Signal quality SQIH |
| `↑` | Higher elevation (all linked PPIs) |
| `↓` | Lower elevation (all linked PPIs) |
| `1` | Elevation 1 of the quantity |
| `2` | Elevation 2 of the quantity |
| `3` | Elevation 3 of the quantity |
| `4` | Elevation 4 of the quantity |
| `5` | Elevation 5 of the quantity |
| `6` | Elevation 6 of the quantity |
| `7` | Elevation 7 of the quantity |
| `8` | Elevation 8 of the quantity |
| `9` | Elevation 9 of the quantity |

### Time

| Keys | Action |
|---|---|
| `←` | Previous volume |
| `→` | Next volume |
| `Space` | Play / pause the loop |
| `⇧Space` | Rock (back and forth) on / off |
| `[` | Shorter loop (drop the oldest frame) |
| `]` | Longer loop |
| `-` | Slower loop |
| `=` or `+` | Faster loop |

### View and layout

| Keys | Action |
|---|---|
| `⌘1` | Single PPI |
| `⌘2` | Dual-pol 2 × 2 (DBZH / VRADH / ZDR / RHOHV) |
| `⌘3` | Quality control 2 × 2 (TH / DBZH / SQI or SNR / WRADH) |
| `⌘4` | Interrogation 1 + 3 (PPI, CAPPI, section, MAX) |
| `⌘5` | PPI + vertical section |
| `⌘6` | MPR 2 × 2 (PPI, CAPPI, W–E and S–N sections through the cursor) |
| `⌘7` | 3D quad 2 × 2 (PPI, CAPPI, section, 3D) |
| `⌘8` | 3D volume |
| `⌘9` | Multi-radar 2 × 2 (radar A, radar B, composite, 3D composite) |
| `Tab` | Focus the next viewport |
| `⇧Tab` | Focus the previous viewport |
| `0` or `⌘0` | Reset view (fit the radar) |
| `⌘+` | Zoom in |
| `⌘-` | Zoom out |
| `R` | Range rings on / off |
| `⌥S` | Display smoothing (never for velocity) |
| `⇧⌘D` | Debug HUD |
| `⌃⌘F` | Full screen |

### Colour

| Keys | Action |
|---|---|
| `⌥1` | Reflectivity range: Standard -15…75 dBZ |
| `⌥2` | Reflectivity range: Snow / winter -10…40 dBZ |
| `⌥3` | Reflectivity range: Clear air -25…20 dBZ |
| `⌥W` (hold) | Window/level: hold and drag (→ wider, ↑ higher), or drag with the right button |
| `⌥W` (double-tap) | Reset the colour range |

### Sections, CAPPI and MAX

| Keys | Action |
|---|---|
| `X` | Draw a section: press, then drag in a plan view (⇧ snaps to a radial through the radar) |
| `I` | Sampling: beam → interpolated → nearest (section, CAPPI, MAX panels) |
| `B` | Beam-centre lines in a section |
| `,` | Section height axis: lower top |
| `.` | Section height axis: higher top |
| `A` | Section height axis: fit the highest echo (auto) |
| `F` | Pseudo-CAPPI fill (hatched) on / off |
| `G` | Sweep set: all → low-PRF → Doppler |
| `E` | Echo top in a plan view (again: back) |
| `L` | VIL in a plan view (again: back) |
| `⌥⇧H` | Hail map in a plan view: POH → MESH → back |
| menu | POH map in a plan view (again: back) |
| menu | MESH map in a plan view (again: back) |
| `⌥⇧R` | Rotation track in a plan view: 0–2 km → 3–6 km → back |
| menu | Rotation track 0–2 km in a plan view (again: back) |
| menu | Rotation track 3–6 km in a plan view (again: back) |
| menu | Rotation track: cyclonic ↔ anticyclonic |
| `M` | Sections follow the cursor (MPR) |
| menu | MAX side panels |
| menu | MAX layer 0–12 km |
| menu | MAX layer 0–3 km |
| menu | MAX layer 3–8 km |
| menu | MAX layer 8–20 km |
| menu | MAX operator: max |
| menu | Section slab: max |
| menu | MAX operator: mean of echo gates (dB mean for reflectivity) |
| menu | Section slab: mean of echo gates (dB mean for reflectivity) |
| menu | MAX operator: min |
| menu | Section slab: min |
| menu | Sweep set: all sweeps |
| menu | Sweep set: low-PRF |
| menu | Sweep set: Doppler |
| menu | PPI |
| menu | Vertical section |
| menu | CAPPI |
| menu | MAX |
| menu | Echo top |
| menu | VIL |
| menu | 3D |
| menu | Hail map (POH, MESH) |
| menu | Rotation track |

### 3D view

| Keys | Action |
|---|---|
| `Y` | 3D mode: DVR → MIP (min-IP for RHOHV) → isosurfaces |
| `U` | Next transfer-function preset of the quantity |
| `⇧U` | Previous preset |
| `O` | Canonical views: top → S → E → N → W → oblique 30° |
| `J` | Clip plane on / off (scroll moves it along its normal) |
| `⇧J` | The active vertical section is the clip plane |
| `⌥J` | Turn the clip plane 15° |
| `⌥F` | 3D region: 60 × 60 km, 0–15 km around the cursor |
| `⌥⇧F` | 3D region: the whole coverage |
| `⌥=` | More vertical exaggeration |
| `⌥-` | Less vertical exaggeration |
| `⌥Q` | Brick 512 × 512 × 96 ↔ 1024 × 1024 × 128 |
| `⌥V` | Colour isosurfaces by: level → velocity → ZDR → height |
| `⌥H` | Ground shadow of the echo on / off |
| `⌥K` | Lowest and highest beam cones on / off |
| `⌥C` | Floor and ceiling heights… |

### Cursor and tools

| Keys | Action |
|---|---|
| `⌥` (hold) | Gate loupe over a PPI |
| `Esc` | Release the pinned cursor |

### Map overlays and annotations

| Keys | Action |
|---|---|
| `⌥P` | Place names: normal → dense (villages sooner as you zoom in) → off |
| `⌥O` | Observer at the cursor: bearing rays and range rings around it… |
| `⌥⇧O` | Clear the map annotations (observer, points, rays, rings) |
| `⌥L` | Lightning around the volume time on / off (FMI open data; × ground stroke, + cloud) |
| menu | Lightning time window ±N minutes… |
| menu | Lightning coloured by age on / off |
| `⌥⇧S` | Surface station observations at the volume time on / off (FMI open data; wind barb in m/s, full barb 5, G gust m/s, T and Td °C) |

### Analysis

| Keys | Action |
|---|---|
| `⇧V` | Velocity: dealiased VRADDH (default) ↔ raw VRADH |
| `⌥⇧V` | Dim low-confidence dealiased gates (VCONF < 50 %) in VRADDH and SRV on / off, in every view (PPI, sections, CAPPI, MAX, composites, 3D, loupe) |
| `⌥⇧D` | Dealiasing details panel (grade, references, confidence, input checks per sweep) |
| menu | Dealiasing chained to the previous volume on / off |
| `⌥⇧A` | LLSD shear confidence mask: auto (on below NI 25 m/s) → on → off |
| menu | LLSD shear kernel: standard (2.5 × 0.75 km, 3×3 median) ↔ fine (1.0 × 0.5 km, no median; noisier) |
| menu | Velocity colours: adaptive range (99th percentile of the echo's \|V\|, ±8…±100 m/s) on / off; else ±max(NI, 32) |
| `⌥⇧Z` | Freezing level for POH… (empty: the bright-band estimate) |
| `S` | Storm-relative velocity SRV (derived; storm motion: ⇧M, ⌥M, ⌥⇧M) |
| `⇧F` | Fold numbers VFOLD: what dealiasing changed (derived) |
| `⇧O` | Dealiasing confidence VCONF, 0–100 % per gate (derived) |
| `⇧A` | Azimuthal shear ASHR, LLSD (derived) |
| `⇧D` | Radial divergence RSHR, LLSD (derived) |
| `⇧T` | TH − DBZH: clutter removed THMDBZH (derived) |
| `⇧M` | Storm motion: the tracked cell under the cursor |
| `⌥⇧M` | Storm motion: VAD mean wind (when its levels reach 4 km AGL) |
| `⌥M` | Storm motion… |
| `⇧C` | Cell outlines and tracks on / off |
| `⇧Z` | Cell threshold: 35 → 40 → 45 dBZ |
| `⌥⇧C` | Cell table and trends panel |
| `⇧W` | Trends like with like (common sweeps only) on / off |
| `⇧L` | Follow the selected cell during the loop |
| menu | Section through the selected cell's core (Analysis menu) |
| `⇧R` | Couplet caliper: click near a couplet, or drag between two gates, on a velocity PPI |
| `⌥R` | Remove the couplet measurements |
| `⇧H` | Wind profile panel (VAD hodograph and time–height) |
| `⇧Q` | Quasi-vertical profile panel (QVP) |
| `⌥⇧E` | Fetch the environment (model profile, soundings) for the shown radar and loaded times |
| `⇧E` | Environment panel: source, isotherms, shear, Bunkers, SRH, CAPE, T/Td and hodograph, soundings |
| `⌥I` | Isotherms 0/−10/−20 °C in sections, 3D and time–height images on / off |
| menu | Environment fetch policy: ask once per case (default), always, only when asked |
| menu | Environment sources on / off (FMI MEPS, ERA5, Open-Meteo, FMI soundings, IGRA soundings); nearest soundings on / off |
| menu | Freezing level from the nearest sounding instead of the model |
| menu | Dealiasing first guess from the model wind: off (default), where the VAD has no reference, instead of the VAD references |
| menu | Storm motion: Bunkers right mover (model), Bunkers left mover (model), model mean wind 0–6 km |

### File and help

| Keys | Action |
|---|---|
| `⌘O` | Open files… |
| `⌘B` | Radar sources… |
| `⌘L` | Load the latest volume |
| `⇧⌘L` | Load the last hour |
| `⇧⌘S` | Save event as…: what is loaded and the view, under a name (chapter 2) |
| `⌘,` | Settings…: custom sources (S3, SFTP, folders), their Keychain keys and a test listing (chapter 2) |
| menu | File ▸ Saved Events: the 12 newest saved events, Manage Saved Events… (rename, duplicate, delete, note, export), Import Saved Event… |
| `⌘?` | Keyboard & Gestures |

### Live mode and events

| Keys | Action |
|---|---|
| `⌥⌘L` | Live mode on / off (the radar on screen; sweeps appear as they are scanned) |
| `⇧→` | Return to live (follow the latest sweeps again) |
| `⌥⌘P` | Live panel: feeds, sweeps and their ages |
| `⌘E` | Open event: place or radar and a UTC range… |
| `⌘.` | Cancel loading |

### Multi-radar and composites

| Keys | Action |
|---|---|
| `⇧N` | Next radar in the focused viewport (the session's radars, then the composite) |
| `⌥N` | Previous radar in the focused viewport |
| `⇧K` | Composite of all radars in the focused viewport on / off |
| `⇧G` | Composite method: max → nearest radar → lowest beam → linear-Z mean across radars (velocity: never averaged) |
| menu | Composite method: max |
| menu | Composite method: nearest radar |
| menu | Composite method: lowest beam |
| menu | Composite method: linear-Z mean across radars |
| `⇧I` | Composite shows: value → source radar → lowest beam height → radars measuring → A − B |
| menu | Composite shows: value |
| menu | Composite shows: source radar |
| menu | Composite shows: lowest beam height |
| menu | Composite shows: radars measuring |
| menu | Composite shows: difference A − B |
| menu | Composite time tolerance ±3 min |
| menu | Composite time tolerance ±5 min |
| menu | Composite time tolerance ±10 min |
| menu | Composite time tolerance ±15 min |
| `⇧P` | The focused viewport's radar in composites on / off |
| `⇧B` | Dual-Doppler lobes (30°–150° beam crossing) on / off |
| `⌥⌘R` | Radars panel: visibility, weights, time offsets |

### Pointer gestures

| Device | Gesture | Modifiers | Action |
|---|---|---|---|
| Mouse wheel | Scroll | – | Third dimension: elevation (PPI), height (CAPPI), slide (section) |
| Mouse wheel | Scroll | `⌥` | Zoom about the pointer |
| Mouse wheel | Scroll | `⌘` | Zoom about the pointer |
| Mouse wheel | Scroll | `⌃` | Zoom about the pointer |
| Trackpad | Two-finger scroll | – | Pan |
| Trackpad | Two-finger scroll | `⌥` | Third dimension: elevation (PPI), height (CAPPI), slide (section) |
| Trackpad | Two-finger scroll | `⌘` | Zoom about the pointer |
| Trackpad | Two-finger scroll | `⌃` | Zoom about the pointer |
| Any | Scroll | `⇧` | Scrub time |
| Trackpad | Pinch | – | Zoom about the pointer |
| Trackpad | Smart zoom (two-finger double tap) | – | Zoom in ×2 |
| Any | Drag | – | Pan (linked plan views follow) |
| Any | Click | – | Pin the 4D cursor (Esc releases) |
| Any | Double-click | – | Zoom in ×2 |
| Any | Right-button drag | – | Window/level: → wider span, ↑ higher centre |
| Any | Pointer over a viewport | – | Focuses it and moves the 4D cursor |
| Any | Click or drag in the timeline | – | Scrub time |
| Any | Drag in 3D | – | Orbit (turntable, north up) |
| Any | Drag in 3D | `⇧` | Pan the 3D camera |
| Trackpad | Pinch in 3D | – | Zoom about what is under the pointer |
| Trackpad | Rotate in 3D | – | Orbit in azimuth |
| Any | Double-click in 3D | – | Orbit about the first opaque hit |
| Any | Third-dimension scroll in 3D | – | Move the clip plane along its normal (zoom when there is none) |
| Any | Drag a 3D region outline on a map | – | Edge: move the region; corner: resize it |
| Any | Right-button drag in 3D | – | Opacity ramp: → wider, ↑ to higher values |

## Command line

The app binary is `RadarView` (inside the app bundle: `RadarView.app/Contents/MacOS/RadarView`). Paths and
options can be combined freely; times are UTC.

### Modes

| Command | What it does |
|---|---|
| `RadarView [options] [files…]` | Opens the window with the files (or empty). The window acts only on `--layout`, `--latest`, `--open-event`, `--open-saved` and the window options below; any other option belongs to `--render-png`, and the window names it in a warning and goes on. |
| `RadarView --render-png out.png [options] files…` | Renders one frame offscreen, writes the PNG and exits. No window opens. With `--open-event` no files are needed. |
| `RadarView --snapshot shown.png [options] files…` | Opens the window and writes what it shows to a PNG once the files have loaded (see Window options). The app keeps running unless `--exit-after-snapshot` is given. |
| `RadarView --latest N` | Opens the window and loads the newest N volumes (1–48) of the source and radar used last. |
| `RadarView --open-event SPEC` | Opens the window and loads an event (the same syntax as **File ▸ Open Event…**, chapter 2), for example `fmi,fiuta+finur,2021-06-22T13:30Z,14:30`. |
| `RadarView --open-saved "NAME"` | Opens the window with a saved event (chapter 2): its data the same way as **File ▸ Open Event…**, then its view. The name is matched without regard to case; a name that is not saved stops the run (exit status 2) and the error lists similar names. |
| `RadarView --list-saved` | Prints the saved events, newest first (name, source and radars or local files, span, saved date, missing local files, the note's first 200 characters) and exits. Files in the folder that could not be read are named on the error output. No window opens. |
| `RadarView --fetch SOURCE SITE FROM TO DIRECTORY` | Downloads one radar's volumes between two UTC times (`yyyyMMddHHmm`, inclusive) into a directory under their archive names, one line per file (every file of a multi-file volume). SOURCE may be a custom source (chapter 2). No window. |
| `RadarView --live-demo SOURCE,SITE,SECONDS [OUTDIR] [LAYOUT]` | Live mode without a window for at most 180 s: logs every update and renders a PNG after each. |
| `RadarView --mcp [--headless \| --attach] [--output-dir DIR] [--socket PATH]` | The MCP server for Claude (chapter 10). `RadarView --mcp --help` prints its usage. |
| `RadarView --help` (or `-h`) | Prints the usage of every mode and option and exits. No window opens. |
| `RadarView --version` | Prints the version and exits. |

Every mode reads the custom sources of `~/Library/Application Support/RadarView/sources.json`, or of the file the
environment variable `RADARVIEW_SOURCES_FILE` names; problems in it are printed on the error output by the
command-line modes. `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` and `AWS_SESSION_TOKEN` sign the requests of an S3
source that sets `"environmentCredentials": true` (chapter 2). `RADARVIEW_CACHE_DIR` moves the volume cache and the
custom sources' listing cache (`<dir>/volumes`, `<dir>/listings`) away from `~/Library/Caches/RadarView`.

`--fetch`, `--live-demo` and `--mcp` must be the first argument. An unknown option or a bad value stops the run:
`RadarView: unknown option …` (or what the value must be) and `RadarView --help lists the options.` go to the
error output, the exit status is 2, and no window opens and nothing is rendered.

An option the chosen mode does not act on is named on the error output and the run goes on: for example
`RadarView --zoom 50 a.h5` opens the window with `RadarView: warning: the window ignores --zoom: it applies to
--render-png only`, and `--render-png` with `--keys` says `--render-png ignores --keys: it applies to the window only`.

### Window options

These set up a scripted look at the real window: load, press keys, write a snapshot, quit.

| Option | Value | Effect |
|---|---|---|
| `--keys` | chords | Keys pressed in order once the files have loaded, written as in **Help ▸ Keyboard & Gestures**: `--keys "⇧C ⌥⇧C V 2 →"`. ASCII also works: `opt+shift+c`, `cmd+4`, `shift+left`, `right`, `space`, `esc`. Letters are keys (`C` and `c` are the same key); ⇧ is written when it is pressed. A chord that is not a key binding (also the held keys: the ⌥ loupe, ⌥W window/level) and keys that open a dialog (⌘O, ⌘E, ⇧⌘S save event, ⌥M storm motion, ⌥⇧Z freezing level, ⌥C floor and ceiling, ⌥O observer) are errors (exit 2). |
| `--snapshot` | file.png | Waits until the files have loaded, the keys have been pressed, the analysis is idle and nothing is being fetched (at most 60 s more), then writes what the window shows: the map with every viewport, the side panels, the environment prompt, the timeline and the status bar, at the screen's pixel scale. Separate panels (radars ⌘⌥R, source browser, keyboard help) are other windows and are not in it. One line on the standard output gives the size, the map's place in the image and the times after launch: first frame, loaded, fine place names, keys, settled, written. When no volume loads (a missing or unreadable file), the empty window and its message are written 10 s after the loads stopped, and the line says `(no volume loaded)`. |
| `--snapshot-after` | seconds, 0–120 | Waits this much longer before the snapshot (needs `--snapshot`). |
| `--exit-after-snapshot` | | Quits once the snapshot is written (needs `--snapshot`). |
| `-MCPAllowClaudeControl` | `YES` or `NO` | Allows Claude to control this window (chapter 10) for this run only; the setting in the menu is not changed. |

The window opens at its remembered size (1280 × 900 points the first time; at least 480 × 360, and wide enough for
the status bar's map credit). A size for one run goes in AppKit's argument domain, as `x y width height` of the
window followed by the screen's frame, in points from the bottom left:
`RadarView -"NSWindow Frame Viewer" "100 100 640 480 0 0 1920 1080" a.h5`. The window remembers that size
afterwards. The cursor readout follows the pointer: a snapshot shows it when the pointer happens to be over the map.

### View options

| Option | Value | Effect |
|---|---|---|
| `--size` | `WxH` | Image size in pixels for `--render-png` (default 1600x1200). |
| `--scale` | above 0, at most 4 | Size of text, lines and marks (default 2). It does not change the image size. |
| `--layout` | 1–9 | Layout, as ⌘1…⌘9 (chapter 3). |
| `--focus` | 1–4 | The viewport that `--quantity`, `--sweep`, `--loupe`, `--plan`, `--radar`, `--composite` and `--caliper` apply to (default 1). |
| `--quantity` | name | Quantity of the focused viewport, for example `DBZH`, `VRADDH`, `ZDR`, `ASHR`. |
| `--volume-quantity` | name | Quantity of every section, CAPPI and MAX viewport. |
| `--sweep` | N | The volume's sweep index (file order, from 0) of a PPI sweep carrying the quantity; another index is an error that lists the valid ones (see `sweep_summary` in chapter 10, or the dealiasing panel). |
| `--zoom` | km | Visible extent of the shorter side. |
| `--centre`, `--center` | lat,lon | Map centre (default: the radar). |
| `--range` | 1–3 | Reflectivity colour range, as ⌥1…⌥3. |
| `--colour-range`, `--color-range` | QUANTITY=min,max | Your colour range for that quantity's group, as ⌥W: for example `VRADDH=-30,30` (`velocity` and `reflectivity` stand for VRADH and DBZH). Repeatable. |
| `--cursor` | lat,lon | Pins the 4D cursor there (drawn in every viewport). |
| `--loupe` | | Shows the gate loupe at the cursor in the focused viewport. |
| `--plan` | `ppi`, `cappi`, `max`, `echotop`, `vil`, `3d`, `poh`, `mesh`, `rotation`, `rotation-low`, `rotation-mid`, `hodograph` | Content of the focused viewport. `poh` and `mesh` are the hail maps (chapter 6): they need a freezing level (`--environment`, `--analysis freezing-level=…` or the bright band), MESH also the −20 °C level of `--environment`. With `--cursor` the probe prints the column under it. `rotation` and `rotation-low` are the 0–2 km rotation track and `rotation-mid` the 3–6 km one, over the volumes given (chapter 6). With `--cursor` the probe prints the track's values and times there. `hodograph` is the VAD of the volume, with the model's beside it when `--environment` is given (chapter 3). |
| `--compare-sweeps` | N or a quantity | View ▸ Compare Sweeps: the focused PPI beside a copy of it N elevations higher (negative: lower), or showing that quantity on the same sweep; pan, zoom and time linked, elevation not (chapter 3). Leave out `--focus`. |
| `--probe-panel` | out.png | The probe at `--cursor` as an image: each viewport's value and the differences between them. |
| `--smooth` | | Display smoothing (never for velocity). |
| `--conventional` | | Conventional palettes. |
| `--spokes` | | Azimuth spokes every 30°, as View ▸ Azimuth Spokes. |
| `--coarse-basemap` | | The Natural Earth map alone, without the detailed Nordic layers. |
| `--labels` | `dense`, `normal`, `off` | Place-name density. |
| `--measure` | | Prints the GPU time per frame. |

### Section, CAPPI and MAX options

These apply to every section, CAPPI and MAX viewport of the layout.

| Option | Value | Effect |
|---|---|---|
| `--section` | lat,lon:lat,lon | Section between two points. |
| `--section-azimuth` | deg[,km] | Section from the radar along an azimuth (a pseudo-RHI). |
| `--section-top` | km (0.5–25) | Top of the height axis. |
| `--auto-height` | | Fit the height axis to the highest echo. |
| `--no-beam-lines` | | No beam-centre lines in sections. |
| `--slab` | km[,max\|mean\|min] | Slab half-width and operator. |
| `--cappi` | km (≤ 20) | CAPPI height above sea level. |
| `--max-layer` | bottom-top (km) | MAX layer, for example `0-12`. |
| `--max-operator` | `max`, `mean`, `min` | MAX operator. |
| `--no-panels` | | No MAX side panels. |
| `--mode` | `beam`, `interpolated`, `nearest` | Sampling. |
| `--sweeps` | `all`, `coarse` (low-PRF), `fine` (Doppler) | Sweep set. |

### 3D options

These apply to every 3D viewport (⌘7, ⌘8).

| Option | Value | Effect |
|---|---|---|
| `--3d-camera` | az,el[,km] or `top`, `south`, `east`, `north`, `west`, `oblique` | Camera. |
| `--3d-mode` | `dvr`, `mip`, `iso` | Rendering mode. |
| `--3d-preset` | id | Transfer-function preset (chapter 5), for example `cores`, `shell`, `columns`. |
| `--3d-region` | lat,lon[,half km[,top km]] or `full` | Region (default half-size 30 km, top 15 km). |
| `--3d-clip` | azimuth[,offset km] | Vertical clip plane through the region centre; the kept half faces the azimuth. |
| `--3d-section-clip` | | The section is the clip plane. |
| `--3d-exaggeration` | x | Vertical exaggeration. |
| `--3d-fusion` | `VRADH`, `ZDR`, `height` | Colour isosurfaces by another quantity. |
| `--3d-floor`, `--3d-ceiling` | km | Floor and ceiling heights. |
| `--3d-high` | | The larger brick (1024 × 1024 × 128). |
| `--3d-cones` | | Lowest and highest beam cones. |
| `--3d-no-shadow` | | No ground shadow. |
| `--3d-pick` | x,y (fractions of the view) | Pins the cursor at the 3D hit there and prints the probe. |

### Analysis options

| Option | Value | Effect |
|---|---|---|
| `--raw-velocity` | | Raw velocity instead of dealiased. |
| `--analysis` | comma-separated: `no-chain`, `dim`, `fixed-velocity`, `shear-mask=auto\|on\|off`, `shear-kernel=standard\|fine`, `freezing-level=2.9km\|2900m`, `dealias-first-guess=off\|fallback\|override` | Analysis settings: no chaining to the previous volume; dim low-confidence gates; velocity colours ±max(NI, 32) instead of adaptive; the LLSD confidence mask; the LLSD kernel (chapter 6); your freezing level for POH above sea level; the dealiasing first guess from the model wind (needs `--environment`). Repeatable. |
| `--dealias-panel` | out.png | Writes the dealiasing details panel as an image. |
| `--motion` | `vad`, `bunkers-right`, `bunkers-left`, `model-mean` or from°/m/s, for example `229/19` | Storm motion for SRV (the model motions need `--environment`). |
| `--environment` | [`auto`\|`era5-arco`\|`open-meteo`\|`fmi-meps`] | Fetches the environment of the shown radar before the analysis (auto: the ranked choice); prints the source, its reason, the cost, the diagnostics and the soundings. Soundings included unless `--no-soundings`. |
| `--no-soundings` | | No soundings with `--environment`. |
| `--isotherms` | | Isotherms 0/−10/−20 °C in sections and 3D, with the credit. |
| `--environment-panel` | out.png | Writes the environment panel as an image. |
| `--hail-maps` | DIR | With `--environment` and `--cells`: prints POH (sloping 0 °C surface against one value), its per-point reliability, how often the 45 dBZ top is open (with FMI's extrapolated POH), MESH/POSH and the −20 °C diagnostics, and per cell HHI and THI, and writes them as maps on a 1 km grid (chapter 6): POH and MESH as the hail map views draw them (basemap, rings, place names, the radar's reach, as big as the shorter side of `--size`), the diagnostics on the plain grid. |
| `--hail-probe` | lat,lon[;lat,lon…] | With `--environment` and `--cells`: the largest POH, MESH, POSH and −20 °C diagnostics within 10 km of each point (a hail report). |
| `--cells` | [35\|40\|45] | Cell outlines and tracks at that threshold (default 35). |
| `--no-like-with-like` | | Cell trends over all sweeps, not only the common ones. |
| `--select-cell` | `top` or a track id | Selects a cell. |
| `--follow-cell` | | Follows the selected cell. |
| `--caliper` | lat,lon (search near the point) or lat,lon:lat,lon (between two gates) | Couplet caliper on the focused PPI. Repeatable. |
| `--cell-panel`, `--vad-panel`, `--qvp-panel` | out.png | Writes the side panel as an image. |

`freezing-level=` takes a unit: `2.9km` or `2900m`. A bare number of 100 or more is metres (the older form,
kept for scripts), a smaller one kilometres. The window and Claude use kilometres.

### Several radars

| Option | Value | Effect |
|---|---|---|
| `--radar` | id | The focused viewport shows this radar. |
| `--composite` | `max`, `nearest`, `lowest`, `mean` | The focused viewport shows the composite. |
| `--viewport-radars` | a,b,composite,… | What each viewport shows; `-` keeps it. |
| `--radars` | a,b,… | The radars included in composites. |
| `--weight` | id=w | Weight of a radar in the mean composite. |
| `--diagnostic` | `value`, `source`, `beam`, `coverage`, `difference[:a,b]` | Composite diagnostic (coverage: radars measuring). |
| `--tolerance` | minutes (up to 60) | Composite time tolerance. |
| `--dual-doppler` | | Dual-Doppler lobes. |
| `--time` | `2021-06-22T14:00Z` or `202106221400` | Shows the volumes nearest this time. |
| `--section-radars` | a,b[,km] | Section along the line through two radars, extended `km` beyond each (default 30). |
| `--session-state` | | Prints the radars and composite settings as JSON. |

### Overlays

| Option | Value | Effect |
|---|---|---|
| `--observer` | lat,lon[,name] | Observer mark. |
| `--observer-rays` | b1,b2,…[:km] | Bearing rays from the observer (default 50 km). |
| `--observer-rings` | km,km,… | Distance rings around the observer. |
| `--lightning` | [minutes] | Lightning within ± minutes of the volume time; none or 0: half the volume interval. |
| `--lightning-age` | | Lightning coloured by age. |
| `--stations` | [minutes] | Surface station observations within ± minutes (1–30) of the volume time; none: ±10 min. Prints the stations in each view and how many are left after thinning. |

An example, the command for [Figure 11.8](11-worked-examples.md#the-convergence-line) (the files come from the
cache after the event has been opened once):

```sh
RadarView --render-png convergence.png --size 1600x1100 --zoom 30 --centre 61.36,23.43 \
  --quantity VRADDH --caliper 61.3405,23.4573 --labels normal \
  ~/Library/Caches/RadarView/volumes/fmi/fikan/202608161335_fikan_PVOL.h5 \
  ~/Library/Caches/RadarView/volumes/fmi/fikan/202608161340_fikan_PVOL.h5
```

The commands for every image of this manual are in [img/COMMANDS.md](img/COMMANDS.md).

### Claude (MCP)

The `content` of a viewport in the view document (`get_view_state`, `set_view_state`, and the `view` argument of
`render_image` and `render_animation`) is one of `ppi`, `section`, `cappi`, `max`, `echo_top`, `vil`, `3d`, `poh`,
`mesh`, `rotation_low`, `rotation_mid` and `hodograph`. `poh` and `mesh` are the hail maps, and `get_view_state` names
a hail view by its product. `rotation_low` and `rotation_mid` are the rotation tracks: their sense is in
`settings.rotation_track`, and `get_view_state` adds the track's window, maximum and swaths. `run_command` takes the
key commands by name, among them `hail_map` (**⌥⇧H**), `rotation_track` (**⌥⇧R**), `rotation_sense`,
`show_content` with `poh`, `mesh`, `rotation_low`, `rotation_mid` or `hodograph`, and `compare_sweeps`. The probe panel's difference between two sweeps is also `probe`'s
`difference` argument: B − A at a point, with both gates, or `not_comparable` with the reason (different units, a
missing value, beams that do not overlap or touch, scans more than 5 min apart).

Saved events (chapter 2): `open_event` with `saved: "NAME"` loads a saved event of public data (its radars, source
options and span; `start`, `end` and the radar arguments are then not needed) and applies its view when the
loading is done; events made from local files open in the window only. It loads at most four of the event's radars;
the others, and any its source no longer lists, are named with the reason in the summary and in
`saved_event.radars_left_out`. `set_view_state` with `save_as: "NAME"`
applies the view and then saves the session under that name; a name that is already saved is refused, and nothing
changes, unless `overwrite_saved: true` is given. `session_status` lists the 20 newest saved events (name, data,
span; not the notes). Claude cannot delete or rename a saved event.

`get_view_state` also gives `settings`, in each viewport and at the top level: the rest of the view in raw units
(metres, m/s) — a section's automatic height and slab operator, the VIL cap, the 3D floor, ceiling, clip plane
and opacity window, each viewport's time and exact camera, the protocol, composite options and radars, panels,
calipers, the pinned cursor, and the storm motion with its name. `set_view_state` takes them as given (an unknown
key is a note, not an error; a value it cannot use, out of range or of the wrong type, is left out with a note and the
rest applies), so a `get_view_state` document sets the view back exactly, at any value the view's own controls
reach; saved events keep their view this way. A whole `get_view_state` document can be passed back: what it
only reports (titles, statuses, counts, `colour_ranges_set`, `links.cursor`; `readOnly` in the schema) is ignored,
any other unknown key is refused, `annotations` may be the list it gives (all of them, replacing those there) and
`storm_motion` may be `"vad"`. Its `overlays.lightning.window_minutes` is 0 when the window is half the volume
interval (the minutes in effect are in `window`), and a 3D view of the whole coverage has no `region`. `volume3d.floor_dbz` is the lowest value the 3D view shows: it moves the opacity ramp (the 3D
window/level), not the floor height (`settings.volume3d.floor_m`), and has no effect in MIP. `render_image` and `render_animation` wait for the hail maps and rotation tracks on screen to be computed (at most 2 min).

## File formats

| Format | Read | Notes |
|---|---|---|
| ODIM HDF5 (`PVOL`, `SCAN`) | yes | Any provider. DWD's per-sweep, per-moment files are assembled into volumes. |
| NEXRAD Level II (Archive II, Message 31) | yes | Archive files with or without `.gz` (`KTLX20130520_200356_V06`) and real-time `.bz2` chunks; also without an extension, recognised by their first bytes. In the Open dialog, by drag and drop and on the command line. |
| IRIS RAW (Vaisala/Sigmet) | yes | PPI tasks, recognised by their first bytes. Files `<time>_<site>.<task>.raw` of one hybrid task (tasks `<family>_A`, `<family>_B`, …) opened together become one volume. RHI files are refused ("RHI scan: not supported"). |
| PNG | written | `--render-png`, `--snapshot`, the panel options, and images made by Claude. |
| Animated loops and CSV | written | Only through Claude (`render_animation`, data tools), into the output folder. |

The window itself has no export menu (chapter 9).

## Conventions

| Topic | Convention |
|---|---|
| Time | UTC everywhere: titles, the timeline, the command line, the event dialog and every tool result. A PPI title gives its sweep's own time to the second; section and other volume-view titles give the volume's time. |
| Coordinates | Decimal degrees, latitude first (`61.497,23.725`), north and east positive. |
| Azimuths and bearings | Degrees clockwise from true north. |
| Wind and motion | Direction the wind comes **from**, in degrees, and speed in m/s (`229° 19 m/s`, `--motion 229/19`). |
| Heights | Above mean sea level (MSL) for beam heights, sections, CAPPI, echo tops, cell heights, caliper and probe readouts, and the freezing level. VAD levels and the 4 km storm-motion rule are heights above the radar site, labelled AGL. |
| Beam model | 4/3 effective earth radius, standard refraction. Heights are beam-centre heights; a beam is about 1 km wide at 60 km for a 1° beam. Anomalous propagation is not modelled. |
| Terrain-following sweeps | Heights use each ray's own elevation; range rings show no heights on them. |
| Range rings | Slant range · beam-centre height (MSL) of the shown sweep. No heights on CAPPI, MAX and terrain-following sweeps. |
| Velocity sign | Positive away from the radar (red), negative towards it (blue). |
| Pixel states | Value, undetect (measured, no echo), nodata (not measured or removed), range-folded (NEXRAD). Products treat range-folded gates as having no value. |

Units:

| Quantity | Unit |
|---|---|
| DBZH, TH, THMDBZH | dBZ (THMDBZH: dB) |
| VRADH, VRADDH, SRV, WRADH | m/s |
| ZDR | dB |
| RHOHV, SQI | 0–1 |
| PHIDP | degrees |
| KDP | °/km |
| ASHR, RSHR, caliper shear | m/s/km (10⁻³ s⁻¹) |
| Vrot, ΔV | m/s; Vrot = ΔV / 2 |
| VCONF, POH | % |
| VFOLD | integer folds (multiples of 2·NI) |
| Echo top, heights | km MSL |
| VIL | kg/m² |
| VIL density | g/m³ |

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| The event loads fewer volumes than the range holds | The window and Claude's `open_event` keep at most 36 volumes per radar and thin longer ranges evenly. Open a shorter range for every volume. `open_event` says what it thinned ("Thinned: fikan every 2nd volume (17 of 34) …") and how to get them all. |
| An event is refused | The source does not keep that range (for example SMHI 24 h, DWD 48 h, DMI 180 days; chapter 2). The message says why. |
| SRV shows nothing | No storm motion is set. The VAD mean is the default only when its levels reach 4 km AGL. Set one with **⌥M** or **⇧M** (chapter 6). |
| POH is blank | No freezing level: fetch the environment (**⌥⇧E**) or enter one with **⌥⇧Z**; the bright-band estimate was missing or not confident (below 50 %). Single-polarisation data has no bright-band estimate. |
| The MESH map says "MESH needs the −20 °C level" | The −20 °C height comes only from an environment (**⌥⇧E**): a freezing level you entered or from the bright band has none. POH needs only the 0 °C level. |
| No environment | The panel (**⇧E**) says why: the offer "Fetch environment for …" is waiting for your answer (the bar at the bottom of the map, or **⌥⇧E**); "Environment not fetched (⌥⇧E)" (you said Not Now, or the policy is Only When Asked); "No model environment: …" (no source covers the time: MEPS keeps only the current run, Open-Meteo has no pressure levels before 23 March 2021, ERA5 lags about 6 days); or "Environment fetch failed: offline or unreachable". Your freezing level and storm motion still work offline. |
| The environment's freezing level differs from the bright band or a sounding | Expected within a few hundred metres: the model describes a 31 km grid box (ERA5) and a sounding another place and time. The cross-checks list each difference. Near storms trust neither blindly. |
| Velocity looks noisy or patchy | Read the dealias pill and **⌥⇧D**. Low NI with no coincident high-NI sweep and no previous volume gives FAIR or POOR. Show VCONF (**⇧O**) and dim low-confidence gates (**⌥⇧V**). On FMI 125 m dual-PRF sweeps, use the 500 m sweeps for measurements. |
| A couplet looks too strong | Check the caliper's warnings, the folds and confidences of its extremes, the raw field (**⇧V**), the sweeps above and below, and the next volume. |
| Velocity is not averaged in the mean composite | By design: velocity and similar quantities always use the nearest radar. |
| No lightning | Coverage is about 50–72° N, 5° W–42° E, from July 1998. There is no lightning outside it, for example in the United States. |
| No station plots, or "No station observations here" | The stations are FMI's (Finland, about 59–70° N, 18–33° E). A station is drawn only with an observation within the tolerance (±10 min) of the view's time, and when zoomed out no two plotted stations are closer than 52 points. |
| Range rings show no heights | On CAPPI, MAX and terrain-following sweeps, by design. |
| A section looks blocky | **I** cycles beam, interpolated and nearest sampling. Beam sampling shows what was measured, gaps included. |
| A Claude call returns "Not run: waited 90 s for open_event …" or "queued … behind" | The call needs volumes (or analysis) still loading, or another call is running. Nothing was changed; it says what it waits for and about how long. Claude calls it again later or works with what is loaded. |
| ASHR is weak where `find_couplets` reports a couplet | The shear kernel (title: "LLSD 2.3 × 1.5 km at 45 km") is larger than a couplet of a few gates, and its 3×3 median removes a 1–2 gate peak. Measure such couplets with the caliper or `find_couplets`, or switch to the fine kernel (Analysis ▸ LLSD Kernel: noisier). |
| Claude cannot attach to the window | Turn on **RadarView ▸ Allow Claude to Control This Window**, or run `--mcp --headless`. |
| A custom source says "access denied: this source needs credentials" | The object store refuses anonymous reads. Enter the access key and secret in **Settings ▸ Sources** (they go to the Keychain), or set `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` for a source with `"environmentCredentials": true`. |
| An SFTP source says the host key is not known, or sign-in failed | RadarView runs the system's `sftp` in batch mode and never answers prompts. Run `ssh HOST` once in Terminal to accept the host key and check that it signs in without a password prompt (ssh-agent, `~/.ssh/config`). |
| A custom source is missing from the list | Its entry in `sources.json` has a problem: **Settings ▸ Sources** names the source and the key, and so do the command-line modes on the error output. |
| The cache is large | It is capped at 20 GiB and least recently used files go first. You can delete `~/Library/Caches/RadarView/volumes/` when the app is not running. |

## Glossary

| Term | Meaning |
|---|---|
| AGL | Above ground level. In RadarView, VAD heights above the radar site. |
| ASHR, RSHR | Azimuthal shear and radial divergence from LLSD. |
| Beam sampling | Section or CAPPI drawn from the gates as measured, without interpolation. |
| Bright band | The melting layer's enhanced reflectivity and lowered RHOHV; RadarView estimates the freezing level from it in the QVP. |
| CAPPI | Constant-altitude plan position indicator: the volume sampled at one height. |
| Caliper | The couplet measurement tool (**⇧R**). |
| Cell | A connected region at or above the cell threshold (35, 40 or 45 dBZ) in 3D, tracked through time. |
| CG, IC | Cloud-to-ground and intra-cloud lightning strokes. |
| Couplet | Adjacent maxima of inbound and outbound velocity. Rotational across the beam, convergent or divergent along it. |
| Dealiasing | Unfolding velocities beyond the Nyquist velocity by multiples of 2·NI. |
| Dual-PRF | Two pulse repetition frequencies on alternate rays, extending the Nyquist velocity; prone to isolated unfolding errors. |
| DVR, MIP | Direct volume rendering; maximum (or minimum) intensity projection. |
| ET18, ET45 | Echo top: the highest height with at least 18 or 45 dBZ. An open top (`+`, hollow marker) means no sweep above covers the column. |
| Fill ray | A ray written only to pad a sweep to its declared ray count; it carries no measurement and is dropped. |
| H0 | Freezing level (0 °C), km MSL. |
| LLSD | Linear least-squares derivatives: a noise-resistant estimate of velocity derivatives. |
| Like with like | Cell trends using only the sweeps every volume has, so changes of scan strategy do not appear as trends. |
| MAX | Column maximum of a layer as a plan view, with side projections. |
| MCP | Model Context Protocol: how Claude talks to RadarView. |
| MSL | Above mean sea level. |
| NI | Nyquist velocity (interval): the largest unambiguous radial velocity. |
| ODIM | The OPERA Data Information Model for HDF5 radar files. |
| POH | Probability of hail, from ET45 − H0 (Waldvogel). |
| PPI | Plan position indicator: one sweep on the map. |
| PVOL, SCAN | ODIM objects: a polar volume, or one scan. |
| QVP | Quasi-vertical profile: azimuthal averages of a high sweep, stacked in time. |
| Range folding | Echo from beyond the unambiguous range appearing at a shorter range; NEXRAD flags those gates. |
| Rotation track | The largest azimuthal shear (ASHR) in a height layer at each point over a run of volumes: the path and strength of a rotation. |
| Split cut | NEXRAD's pair of scans at one low elevation: a long-range surveillance scan and a Doppler scan. |
| SAILS, MRLE | NEXRAD low-level rescans within a volume. |
| SRV | Storm-relative velocity: radial velocity minus the storm motion's radial component. |
| Undetect, nodata | Measured with no echo; not measured or removed. |
| VAD | Velocity–azimuth display: the wind profile from a ring of velocities at each height. |
| VCONF, VFOLD | Per-gate dealiasing confidence and fold number. |
| VIL, VILD | Vertically integrated liquid; VIL density (VIL divided by the echo top). |
| Vrot | Rotational velocity, half the velocity difference across a rotational couplet. |

## Data and map credits

Every rendered image carries a credit line for the data and the map. Please keep it when you publish an image.

| Data | Credit and licence |
|---|---|
| FMI radar | Finnish Meteorological Institute open data, CC BY 4.0 |
| FMI lightning | Lightning: FMI open data (CC BY 4.0) |
| FMI station observations | Observations: FMI open data (CC BY 4.0) |
| DMI radar | Contains data from DMI (Danish Meteorological Institute), CC BY 4.0 |
| SMHI radar | Contains data from SMHI (Swedish Meteorological and Hydrological Institute), CC BY 4.0 |
| DWD radar | Source: Deutscher Wetterdienst, CC BY 4.0 |
| MeteoGate | EUMETNET MeteoGate Open Radar Data (OPERA), licence per provider (mostly CC BY 4.0) |
| NEXRAD | NOAA National Weather Service (NEXRAD Level II) |
| ERA5 (environment) | Hersbach et al. 2020, Copernicus Climate Change Service / ECMWF, CC BY 4.0, via Google ARCO-ERA5; images with isotherms carry the hours of the fields used and "Contains modified Copernicus Climate Change Service information" with the year the image was made |
| Open-Meteo (environment) | Weather data by Open-Meteo.com (CC BY 4.0) with the model used (ECMWF IFS or NOAA GFS) |
| FMI MEPS and soundings (environment) | FMI open data (CC BY 4.0); model MEPS 2.5 km (MetCoOp) |
| IGRA soundings (environment) | NOAA NCEI Integrated Global Radiosonde Archive v2 (Durre et al. 2006) |
| Map | © OpenStreetMap contributors (ODbL), Overture Maps Foundation · Natural Earth (public domain) · GeoNames (CC BY 4.0), Nimistö © Maanmittauslaitos (National Land Survey of Finland, CC BY 4.0) |

The map credit names GeoNames and "Nimistö © Maanmittauslaitos" only when the views can show their names:
the Survey's for any place in Finland or Åland in view, GeoNames for the smaller towns elsewhere (ranks 8 and
past) once the views are zoomed in far enough to name them. The line is shorter otherwise.

A local file is credited by what it says it is: an ODIM file by the national weather service of the country its
`what/source` names (for example "Data: Finnish Meteorological Institute, local file"), a NEXRAD file "Data: NOAA National Weather Service
(NEXRAD Level II), local file", anything else "Data: local file". Check the provider's licence before you
publish.

> RadarView supports a specialist's judgement and is not a warning product.
