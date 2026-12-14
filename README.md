# RadarView

[![CI](https://github.com/mrauhala/radarview/actions/workflows/ci.yml/badge.svg)](https://github.com/mrauhala/radarview/actions/workflows/ci.yml)
[![Licence: MIT](https://img.shields.io/badge/licence-MIT-blue.svg)](LICENSE)

RadarView is a native macOS viewer for weather radar volumes, written for Macs with Apple silicon. It reads
ODIM HDF5, NEXRAD Level II and IRIS RAW data, loads public archives and live feeds, and shows a volume as plan
views, vertical sections, CAPPI, MAX and 3D, side by side. It dealiases velocity, measures couplets, tracks cells
and computes column products, and it states how reliable each number is.

It is written for forecasters, radar meteorologists and researchers.

> RadarView supports a specialist's judgement. It is not a warning product.

![A PPI, a CAPPI, a vertical section and a clipped 3D view of one hail storm](docs/manual/img/05-3d-quad.png)

*Kuopio radar (FMI), 28 June 2009 14:55 UTC. A: 0.3° PPI with the section line and the 3D region. B: CAPPI at
2 km. C: the section, drawn with the true beam widths. D: the 3D region, clipped by the section plane.*

## Contents

- [Features](#features)
- [Requirements](#requirements)
- [Install](#install)
- [Quick start](#quick-start)
- [Data sources](#data-sources)
- [Command line](#command-line)
- [Working with Claude (MCP)](#working-with-claude-mcp)
- [Build from source](#build-from-source)
- [Repository layout](#repository-layout)
- [Documentation](#documentation)
- [Licence and credits](#licence-and-credits)

## Features

**Views**

- PPI, vertical section (RHI-like, along any line), CAPPI, MAX and 3D, in nine layouts of one to four linked
  viewports.
- A hodograph viewport that puts the radar's VAD wind next to the model wind, with shear, SRH and Bunkers motions.
- Compare Sweeps: two sweeps or moments side by side, with the difference at the cursor.
- Sections drawn either with the true half-power beam of each sweep or interpolated.
- 3D with isosurfaces, maximum-intensity projection and volume rendering, clipping planes and ZDR fusion.
- A gate loupe that shows raw gate values, and a probe that reads every moment at the cursor.
- Multi-radar composites with per-pixel source and beam-height diagnostics, and dual-Doppler lobes.

**Analysis**

- Velocity dealiasing with a per-gate confidence (`VCONF`) and fold count; low-confidence gates can be dimmed.
- Storm-relative velocity, LLSD azimuthal shear, a couplet caliper (Vrot, ΔV, separation, beam height).
- VAD wind profiles and hodographs, quasi-vertical profiles, bright-band freezing level.
- Cell identification and tracking with trends; echo top, VIL, VIL density.
- Hail: POH (Holleman 2001) and MESH/POSH (Witt et al. 1998) as map views, each with a reliability estimate.
- Environment: ERA5 profiles and nearby soundings (0 °C and −20 °C levels, CAPE, shear), isotherms on sections.
- Overlays: built-in vector basemap and place names, range rings with beam heights, lightning, surface station
  observations (wind barbs, gust, temperature and dew point at the volume time), observer lines of sight.

**Data handling**

- ODIM HDF5 (`PVOL`, `SCAN`) from any provider, NEXRAD Level II (Archive II, Message 31) and Vaisala IRIS RAW
  (PPI tasks; the files of one hybrid task open as one volume).
- Per-sweep files (DWD, MeteoGate) are assembled into volumes as they arrive.
- Downloads are cached on disk (20 GiB, least recently used first).
- Saved events: the loaded radars and time span (or local files) and the whole view kept under a name, reopened
  from the File menu, the command line (`--open-saved`) or by Claude; one readable JSON file per event.
- The app makes no network request until you ask for data.

| | |
|---|---|
| ![Couplet caliper on the Moore tornado](docs/manual/img/06-caliper.png) | ![MESH map](docs/manual/img/06-mesh.png) |
| *Couplet caliper on KTLX 0.5° dealiased velocity, Moore tornado, 20 May 2013 20:08 UTC. The readout gives the confidence of each extreme gate.* | *MESH for the same volume. Values whose reliability is below 0.5 are dimmed.* |
| ![Two radars and their composite](docs/manual/img/07-multi-radar.png) | ![Tracked cells](docs/manual/img/06-cells.png) |
| *Utajärvi and Nurmes radars, their max composite and a 3D composite, 22 June 2021 14:00 UTC.* | *Tracked cells at 35 dBZ with outlines and track lines.* |
| ![Hodograph viewport next to a PPI](docs/manual/img/03-hodograph.png) | ![VAD wind profile panel](docs/manual/img/06-vad-panel.png) |
| *Hodograph viewport for KTLX, 20 May 2013 20:08 UTC: the radar's VAD wind and the ERA5 model wind, coloured by height, with bulk shear, SRH and the Bunkers right and left movers.* | *VAD wind profile panel: a hodograph with the storm motion in use, and wind barbs by time and height.* |

## Requirements

- A Mac with Apple silicon (arm64).
- macOS 26 or later.

RadarView renders with Metal and is built for Apple GPUs. There is no Intel, Linux or Windows build.

## Install

1. Download `RadarView-<version>-macos-arm64.zip` from the
   [latest release](https://github.com/mrauhala/radarview/releases/latest).
2. Unzip it and move `RadarView.app` to `/Applications`.
3. The app is signed ad hoc and is not notarised by Apple, so Gatekeeper blocks the first start. Remove the
   quarantine attribute once:

   ```sh
   xattr -dr com.apple.quarantine /Applications/RadarView.app
   ```

The release bundle contains the HDF5 and libdeflate libraries it needs. Homebrew is not required to run it.

To verify the download:

```sh
shasum -a 256 -c RadarView-<version>-macos-arm64.zip.sha256
```

## Quick start

Open a file with **File ▸ Open…** (⌘O), by dragging it onto the window, or from the command line:

```sh
/Applications/RadarView.app/Contents/MacOS/RadarView 202106221400_fiuta_PVOL.h5
```

Without a file, load an event from a public archive with **File ▸ Open Event…** (⌘E). The event line names the
source, the radars, the start time and the end time (UTC):

```
fmi,fiuta+finur,2021-06-22T13:30Z,14:30
```

| To | Mouse | Trackpad | Keys |
|---|---|---|---|
| Pan | drag | two-finger scroll, or drag | |
| Zoom | ⌥, ⌘ or ⌃ + wheel | pinch, or ⌘ + two-finger scroll | ⌘+ / ⌘- |
| Change elevation | wheel | ⌥ + two-finger scroll | ↑ / ↓, or digits 1–9 |
| Change time | ⇧ + wheel | ⇧ + two-finger scroll | ← / → |

Layouts are on ⌘1–⌘9. All times are UTC. Heights are above mean sea level unless marked AGL. The full key list
is in [chapter 12 of the manual](docs/manual/12-reference.md).

## Data sources

| Source | Id | Radars | Retention |
|---|---|---|---|
| FMI (Finland) | `fmi` | Finnish radars | Archive from 2007 |
| DMI (Denmark) | `dmi` | 5 radars | Last 180 days |
| SMHI (Sweden) | `smhi` | 12 radars | Last 24 hours |
| DWD (Germany) | `dwd` | 17 radars | Last 48 hours |
| MeteoGate (EUMETNET OPERA) | `meteogate` | Radars of about 22 countries | Last 2 days; monthly archives from January 2026 |
| NOAA NEXRAD (United States) | `nexrad` | WSR-88D and TDWR | Archive from June 1991 |

All sources are read anonymously; no account or API key is needed. Environment data comes from ERA5 (the
ARCO-ERA5 archive), Open-Meteo and IGRA soundings, and is fetched only with your consent (the default setting asks once per
case). Each provider's licence and required attribution are listed in [NOTICE.md](NOTICE.md), and the app shows
the data credit in every rendered image.

Downloads are stored under `~/Library/Caches/RadarView/`.

## Command line

The binary inside the bundle is `RadarView.app/Contents/MacOS/RadarView`.

| Command | Effect |
|---|---|
| `RadarView [options] [files…]` | Opens the window with the files. |
| `RadarView --open-event SPEC` | Opens the window and loads an event. |
| `RadarView --latest N` | Loads the newest N volumes of the source and radar used last. |
| `RadarView --render-png out.png [options] files…` | Renders one frame offscreen and exits. No window opens. |
| `RadarView --fetch SOURCE SITE FROM TO DIRECTORY` | Downloads volumes between two UTC times. |
| `RadarView --mcp` | Runs the MCP server (see below). |
| `RadarView --help` | Lists every mode and option. |

Example: render the 3D quad layout (PPI, CAPPI, section, 3D) offscreen.

```sh
RadarView --render-png storm.png --size 1600x1100 --layout 7 200906281455_fikuo_PVOL.h5
```

The options are documented in [chapter 12](docs/manual/12-reference.md#command-line). The commands that produced
every figure in the manual are in [docs/manual/img/COMMANDS.md](docs/manual/img/COMMANDS.md).

## Working with Claude (MCP)

RadarView includes a [Model Context Protocol](https://modelcontextprotocol.io) server over stdio. It exposes
31 tools: loading events, setting views, probing gates, finding couplets, listing cells, wind profiles,
environment data, surface observations, and rendering images and loops. Results carry a reliability rating and
the reasons for it.

The server runs in one of two modes:

| Mode | What Claude drives |
|---|---|
| Headless | A private viewer without a window that renders offscreen. |
| App window | The window you are looking at. This is off until you enable **RadarView ▸ Allow Claude to Control This Window**. |

RadarView never edits Claude's configuration. Register the server yourself, for example in Claude Code:

```sh
claude mcp add --transport stdio --scope user radarview -- /Applications/RadarView.app/Contents/MacOS/RadarView --mcp
```

The window mode uses a Unix-domain socket that only your user account can read. Nothing listens on a network
port. Setup, the tool list and guidance on asking questions are in
[chapter 10](docs/manual/10-working-with-claude.md) and
[docs/claude-integration.md](docs/claude-integration.md).

## Build from source

You need Xcode 26 or later with the Metal Toolchain component, and Homebrew's `hdf5`, `libdeflate` and
`pkgconf`:

```sh
brew install hdf5 libdeflate pkgconf
xcodebuild -downloadComponent MetalToolchain

git clone https://github.com/mrauhala/radarview.git
cd radarview
Scripts/bundle.sh release        # build/RadarView.app, linked against Homebrew's libraries
```

| Command | Result |
|---|---|
| `swift build` | Debug build of all targets. |
| `swift test` | The test suite. |
| `Scripts/bundle.sh [debug\|release]` | `build/RadarView.app`, signed ad hoc. |
| `Scripts/package.sh [version]` | A distributable zip with the libraries bundled. |
| `Scripts/manual-pdf.sh` | The manual as a PDF. |
| `Scripts/flyer-pdf.sh` | The flyer as a PDF. |
| `Scripts/mcp-smoke.py --binary PATH` | An end-to-end test of the MCP server. Needs the local radar files. |

Most radar test files are large and are not committed. Tests that need a missing file are skipped. The worked
examples in [chapter 11](docs/manual/11-worked-examples.md) give the event line that fetches each case from its
public archive.

GitHub Actions builds, tests and packages every push to `main`
([ci.yml](.github/workflows/ci.yml)). The render tests need a Metal device, which GitHub's runners do not have,
so they run only locally. Pushing a tag `v*` builds the bundle and publishes a release
([release.yml](.github/workflows/release.yml)).

## Repository layout

| Path | Contents |
|---|---|
| `Sources/RadarModel` | The shared data model and beam geometry. |
| `Sources/RadarCore` | ODIM, NEXRAD and IRIS readers, dealiasing, derived products. No UI, no GPU. |
| `Sources/RadarData` | Data sources, download cache, live feeds, volume assembly, basemap data. |
| `Sources/RadarRender` | The Metal renderer and interaction. |
| `Sources/RadarMCP` | The MCP protocol layer. |
| `Sources/RadarView` | The application: AppKit and SwiftUI, viewer model, analysis panels, MCP tools. |
| `Tools/basemap-tool` | Builds the built-in basemap from open map data. |
| `Tests`, `Fixtures` | Tests and the committed part of the test data. |
| `docs/manual` | The user manual. |
| `docs/flyer` | A one-page flyer: [PDF](docs/flyer/RadarView-flyer.pdf). |
| `DESIGN.md` | Architecture and design decisions. |

The project is a Swift 6 package (strict concurrency) with three system-library targets: HDF5, libdeflate, and
the bzip2 library of macOS.

## Documentation

- [User manual](docs/manual/README.md): twelve chapters, including five worked examples (a bow echo, a hail
  storm, a mesocyclone, a weak landspout and the Moore tornado).
- [Claude integration](docs/claude-integration.md): the MCP tools in detail.
- [DESIGN.md](DESIGN.md): architecture.

## Licence and credits

RadarView is released under the [MIT licence](LICENSE).

Third-party libraries, the built-in map data (OpenStreetMap, Overture Maps, Natural Earth, GeoNames,
Maanmittauslaitos) and the runtime data providers are credited in [NOTICE.md](NOTICE.md). Radar data remains
under the licence of its provider.
