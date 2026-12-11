# RadarView user manual

RadarView is a native macOS viewer for weather radar volumes, for Macs with Apple silicon. It opens ODIM HDF5 and
NEXRAD Level II data, loads public archives and live feeds, and shows a volume as plan views, vertical sections,
CAPPI, MAX and 3D, side by side. It dealiases velocity, measures couplets, tracks cells and computes column
products, and it says how reliable each number is.

This manual is for forecasters, radar meteorologists and researchers. It assumes you know radar meteorology. It
explains what RadarView does, how to use it, and how far to trust what it shows.

> RadarView supports a specialist's judgement and is not a warning product.

## Contents

| Chapter | What it covers |
|---|---|
| [1. Quick start](01-quick-start.md) | Requirements, the first volume, moving around, the probe, time |
| [2. Getting data](02-getting-data.md) | Local files, public sources, the cache, events, live mode |
| [3. Views and layouts](03-views-and-layouts.md) | Viewports, the nine layouts, linking, PPI, sections, CAPPI, MAX, the loupe |
| [4. Quantities and colour](04-quantities-and-colour.md) | Measured and derived quantities, quality control, colour scales and ranges |
| [5. 3D](05-3d.md) | The 3D region, rendering modes and presets, camera, clipping, ZDR fusion |
| [6. Analysis tools](06-analysis-tools.md) | Dealiasing, SRV, LLSD shear, the couplet caliper, VAD, QVP and the freezing level, the environment panel and isotherms, cells, echo top, VIL and POH |
| [7. Multi-radar composites](07-multi-radar.md) | Several radars, composite methods, time tolerance, diagnostics, dual-Doppler lobes |
| [8. Overlays](08-overlays.md) | Map, place names, range rings, observer lines of sight, lightning, surface station observations |
| [9. Loops and export](09-loops-and-export.md) | Loops, the timeline, rendering images from the command line |
| [10. Working with Claude](10-working-with-claude.md) | The MCP server: setup, tools, asking good questions |
| [11. Worked examples](11-worked-examples.md) | A bow echo, a hail storm, a mesocyclone, a weak landspout, the Moore tornado |
| [12. Reference](12-reference.md) | Key bindings, command line, file formats, conventions, troubleshooting, glossary, credits |

If you are new to RadarView, read chapter 1, then chapter 3, then the case in chapter 11 closest to your work.

## Conventions in this manual

- **Keys** are written as on the keyboard: **V**, **⇧V** (Shift-V), **⌥⇧D** (Option-Shift-D), **⌘4**.
  Letter keys are pressed without Shift unless ⇧ is shown. Most keys act on the focused viewport.
- **Menus** are written **View ▸ Layout ▸ 2 × 2**.
- **Times** are UTC, as everywhere in RadarView.
- **Heights** are above mean sea level unless marked AGL (chapter 12, Conventions).
- **Figures** are numbered by chapter. Each caption says what to look for and where.
- **Paths**: `Fixtures/…` is the repository's test data; `~/Library/Caches/RadarView/…` is RadarView's download
  cache.
- Where a feature cannot be shown in a rendered image (a dialog, a panel that only exists in the window, live
  mode), the text describes it and says that there is no screenshot.
- Every analysis number in the text comes with the reliability the app reports for it.

## About the images

All 56 images were rendered offscreen with `RadarView --render-png`: 31 from a build of 10 December 2026 (new or
re-rendered that day) and 25 from a build of 9 December 2026. They are not screenshots of the window. The
commands, and which build made each image, are in [img/COMMANDS.md](img/COMMANDS.md).

## Data credits

The radar data in the images are FMI open data (CC BY 4.0) and NOAA NEXRAD Level II; the lightning and station
observations are FMI open data (CC BY 4.0). Map data: © OpenStreetMap contributors, Overture Maps Foundation, Natural Earth,
GeoNames, Nimistö © Maanmittauslaitos (CC BY 4.0). Full credits are in
[chapter 12](12-reference.md#data-and-map-credits).
