# 9. Loops and export

## Loops in the window

Every loaded volume stays resident on the GPU, so stepping and looping never wait for the disk.

| Keys | Action |
|---|---|
| ← / → | previous / next volume |
| ⇧ + scroll | scrub time (any device) |
| Space | play / pause the loop |
| ⇧Space | rock (back and forth) on / off |
| [ / ] | shorter loop (drop the oldest frame) / longer loop |
| - / = (or +) | slower / faster |
| ⇧L | follow the selected cell during the loop |

The same commands are in the **Time** menu. The timeline strip above the status bar shows a tick per volume at its
real time, so gaps in the data are visible as gaps between ticks. Click or drag in it to jump to the nearest
volume.

With **View ▸ Link ▸ Time** on (the default), every viewport steps together. In a multi-radar session each
viewport shows its radar's volume nearest the time, and the radars panel (⌥⌘R) shows the offsets.

While a loop plays, every frame uses the same velocity colour range, so a colour means the same speed throughout
(chapter 4).

The viewer keeps at most 36 volumes per radar. An event over a longer range is thinned evenly; the status line
says how.

## Export: what exists

The window has no export menu. There is no File ▸ Save Image, no movie export and no bookmark of the view state
in the window. Pictures and loops are made in three other ways.

### 1. The offscreen renderer (`--render-png`)

The same binary renders one frame of any layout offscreen and exits, without opening a window:

```sh
RadarView --render-png out.png --size 1600x1100 --layout 4 --zoom 150 --centre 64.80,27.0 \
  --section 64.80,26.75:64.74,28.05 --cappi 2 Fixtures/fmi-convective/202106221400_fiuta_PVOL.h5
```

- `--size WxH` is the output size in pixels; `--scale` (1–4, default 2) is the size of text and lines. Use about
  1.25 for 2 × 2 layouts at 1600 px so titles are not cut.
- Every window feature has an option: the layout, quantity, sweep, zoom and centre, sections, CAPPI and MAX, 3D
  camera and preset, analysis settings, cells, calipers, composites, overlays. Chapter 12 lists them all.
- Analysis panels can be written as their own images: `--cell-panel`, `--vad-panel`, `--qvp-panel`,
  `--dealias-panel`.
- The renderer prints what it did: each volume's sweeps, the analysis timings, the dealiasing details, the
  storm motion, each viewport's title and colour range, probe readouts (`--cursor`), and caliper results.
- `--open-event` loads an event first, exactly as the window would.
- Every image in this manual was made this way. The commands are in [img/COMMANDS.md](img/COMMANDS.md).

Without `--render-png` the window opens instead and acts only on `--layout`, `--latest`, `--open-event` and its own
options; it names the other options in a warning (`RadarView: warning: the window ignores --zoom …`). Always give
`--render-png` in scripts that make images.

### 2. A snapshot of the window

`--snapshot` writes what the real window shows: the map with every viewport, the side panels, the environment
prompt, the timeline and the status bar, at the screen's pixel scale. It is a verification aid: the window's
panels and layout as the user sees them, next to the `--render-png` image of the same files.

```sh
RadarView --layout 1 --keys "⇧C ⌥⇧C" --snapshot cells.png --exit-after-snapshot \
  Fixtures/fmi-supercell-2009/200906281450_fikuo_PVOL.h5 Fixtures/fmi-supercell-2009/200906281455_fikuo_PVOL.h5 \
  Fixtures/fmi-supercell-2009/200906281500_fikuo_PVOL.h5
```

- The snapshot waits until the files have loaded, the `--keys` have been pressed, the analysis is idle and nothing
  is being fetched (at most 60 s more); `--snapshot-after s` waits longer. If nothing loads, the empty window is
  written 10 s after the loads stopped. Without `--exit-after-snapshot` the window stays open.
- `--keys` presses keys as written in **Help ▸ Keyboard & Gestures** (here the cell overlay and the cell table).
  Keys that open a dialog, and held keys such as the ⌥ loupe, are refused.
- A line on the standard output gives the image size, where the map is in it, and the times after launch (first
  frame, loaded, keys, settled, written).
- The window keeps its own state: the remembered layout, panels, environment fetching (cached data appears, a
  larger download waits behind its prompt bar) and window size. The window's size for one run:
  `-"NSWindow Frame Viewer" "x y width height screen-x screen-y screen-width screen-height"` (points).
- Separate panels (radars, source browser, keyboard help) are other windows and are not captured; the cursor
  readout appears only if the pointer is over the map.

### 3. Claude

Through the MCP server (chapter 10), Claude can:

- render the current view as a PNG (`render_image`), with a caption strip: radar, full UTC date and time, the
  colour range of each viewport, the data, lightning and map credits, and a note that RadarView is decision
  support, not a warning product;
- render a loop as a GIF or MP4 (`render_animation`, 0.5–15 frames per second, up to 72 frames) with a
  contact sheet of the frames and their UTC times;
- write the gates of a sweep region to CSV (`sweep_data`), and sample a section into a grid
  (`cross_section_data`).

Files go to the output folder, `~/Pictures/RadarView` by default.

## Credits on exported images

Every rendered image carries the credit line: the map sources (OpenStreetMap contributors, Overture Maps
Foundation, Natural Earth, GeoNames, Nimistö © Maanmittauslaitos) and, for downloaded data, the data source
(for example "Finnish Meteorological Institute open data, CC BY 4.0"). With lightning on, "Lightning: FMI open
data (CC BY 4.0)" is added. A 3D view alone carries it too. Keep the line when you publish an image.

When a view shows VRADDH or SRV, the line of a `--render-png` image starts with whether low-confidence gates are
dimmed: "Low-confidence dealiased gates (VCONF < 50 %) dimmed in A, B", "… not dimmed", or "… not dimmed (no
confidence for its gates)". The command prints the same line.

A local file gets a short credit from what the file says it is, such as "Data: Finnish Meteorological
Institute, local file" or "Data: local file" when it names no known provider (chapter 12). It names no licence:
check the provider's terms and add one yourself. The Fixtures images in this manual are FMI and NOAA data; see
the credits in chapter 12.
