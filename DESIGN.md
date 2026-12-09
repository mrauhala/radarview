# RadarView — design

A native macOS (Apple Silicon) viewer for weather radar polar volumes, 2D and 3D, built for
specialists: forecasters, radar meteorologists and researchers. The goals, in order:

1. **Latency.** Every interaction at display refresh rate (120 Hz); new data on screen in well under a second after it is published.
2. **Fidelity.** Native gates, no resampling on the CPU, no smoothing by default, honest geometry.
3. **Volume interrogation.** Tools borrowed from medical imaging (linked crosshair MPR, thick slabs, window/level, clip boxes, region growing) applied to radar volumes.

Research behind these decisions: `docs/research/features.md` (feature plan with sources). Sample files from
every provider are in `Fixtures/` (not committed).

## 1. Technology

| Area | Decision |
|---|---|
| Language / UI | Swift 6, AppKit shell, SwiftUI only for inspector/settings panels |
| Graphics | Metal. One `CAMetalLayer` per window holding a grid of viewports, driven by `CAMetalDisplayLink`, rendered on demand |
| Build | SwiftPM only (`swift build`), `Scripts/bundle.sh` assembles and ad-hoc signs `RadarView.app` |
| Shaders | `.metal` sources compiled by SwiftPM into a metallib (needs the Metal Toolchain component), loaded with `makeDefaultLibrary(bundle: .module)`. SwiftPM forces fast-math, so the gate lookup is written to stay exact under it |
| HDF5 | libhdf5 (Homebrew for now, vendored static later) behind one serial queue; raw chunks via `H5Dread_chunk`, inflated in parallel with libdeflate |
| Network | One long-lived `URLSession`, HTTP/1.1 keep-alive pool (S3 does not speak h2), on-disk cache of fetched objects |
| Live feed | MQTT over WebSocket (mqtt-nio) for MeteoGate ORD; polling for FMI S3 and DMI |
| Basemap | Natural Earth, preprocessed to binary polylines, projected in the vertex shader in the same pass; Nordic detail lines from OpenStreetMap (ODbL) and Overture Maps. Place names: Natural Earth, GeoNames (CC BY 4.0) towns in North America and Europe, and in Finland the National Land Survey's map names by map scale (Nimistö © Maanmittauslaitos, CC BY 4.0, a bundled snapshot; the app never calls the API); the finest names are a second file read after the first frame. Exported images and the status bar carry the credit |
| Tests | Swift Testing; reader tests against `Fixtures/`; geometry against closed-form references; offscreen render snapshots |

Measured on the dev machine (M2 Max, 7680×3240 at 120 Hz, 8.3 ms budget): PPI fragment lookup 0.5 ms/frame;
Cartesian brick resample 2 ms; ray-marched 3D with empty-space skipping 3.6 ms at full resolution;
full FMI volume (236 datasets, 73 MB decoded) inflates in 5 ms on 12 cores.

## 2. Architecture

```
RadarView (app)      AppKit windows, menus, input, layouts, inspector
   │
RadarRender          Metal: PPI, sections, CAPPI/MAX, 3D, basemap, overlays, colour LUTs
   │
RadarData            Sources (FMI S3, MeteoGate ORD, DMI, local files), cache, live feeds, volume assembly
   │
RadarCore            Data model, ODIM reader, beam geometry, colour tables, products (pure, no UI/GPU)
   │
CHDF5, CDeflate      system library shims
```

### 2.1 Data model (RadarCore)

- `RadarVolume` → `[Sweep]` → `[Quantity: Moment]` → `PlaneBuffer` (rays × bins).
- **Canonical sample encoding:** every moment is stored as `UInt16` codes, `0 = undetect`, `65535 = nodata`,
  physical value `= code × gain + offset`. Providers use uint8, uint16, int16 and float64 with different sentinel
  values; the reader converts once at load so the GPU path has one format (R16) and one sentinel convention.
  The original encoding is kept as metadata for the gate inspector.
- `PlaneBuffer` is page-aligned so it can be wrapped by `makeBuffer(bytesNoCopy:)`.
- Sweeps keep file order and their own timestamps, Nyquist velocity, PRF, range geometry and per-ray azimuth
  limits. Nothing about the scan strategy is hard-coded: FMI interleaves low-PRF and Doppler sweeps, scans 0.7°
  twice, mixes 500 m and 250 m gates, and changes strategy over time.
- Quantity aliases (`VRAD`→`VRADH`, `WRAD`→`WRADH`, …) are resolved through one table.
- Rendering is in a shared geographic frame (each radar is placed by lat/lon/height), never radar-centred
  screen space, so several radars can share one scene.

### 2.2 Data sources (RadarData)

One `RadarSource` protocol: list sites, list volumes for a site and time range, fetch a volume, optionally
stream announcements.

| Source | Discovery | Live | Notes |
|---|---|---|---|
| FMI S3 `fmi-opendata-radar-volume-hdf5` (eu-west-1) | anonymous ListObjectsV2, key `YYYY/MM/DD/<site>/YYYYMMDDHHMM_<site>_PVOL.h5` | poll every 30 s near expected arrival (nominal + ~5¾ min) | full volume, 17 quantities, 16–25 MB, archive back to 2007 |
| MeteoGate ORD | S3 `s3.r1.cloud.eumetsat.int/openradar-24h`, EDR API | MQTT `wss://radar-mqtt.meteogate.eu:443/ordmqtt` (`everyone`/`everyone`), topic `ORD/<authority>/<platform>/<QTY>` | 22 countries; sweeps arrive 1–2 min after scan; for FMI only TH/DBZH/VRADH; one FMI 0.7° sweep is lost to a key collision; de-duplicate messages on href |
| DMI | STAC `opendataapi.dmi.dk/v1/radardata/collections/volume/items`, no key | poll every 5 min | 5 radars, 0.8 MB volumes, uint8, non-standard `azangels` |
| SMHI | JSON day listings `opendata-download-radar.smhi.se/api/version/1.0/area/<radar>/product/qcvol/YYYY/MM/DD.json`, no key | poll every 5 min (listings are cached ~10 min server-side) | 12 radars, 13–15 MB quality-controlled volumes, int16, 24 h archive only; downloads occasionally truncate at 10 MiB and need a retry |
| DWD (M4) | HTML index `opendata.dwd.de/weather/radar/sites/sweep_vol_z/<site>/hdf5/filter_polarimetric/` (~1 MB, 48 h); other quantities' URLs derived from the same sweep index + timestamp | re-list or predict sweep end times | 17 radars; one file per sweep per quantity (110 files per full volume); dual-pol and a terrain-following precipitation scan that MeteoGate lacks; needs multi-file volume assembly, quantity aliases (`KDPCorr`, `AttCorrZDRCorr`, `U*`) and per-ray elevation for the precipitation scan |
| Local | file open, drag and drop, watched folder | FSEvents | any ODIM PVOL/SCAN |

**Virtual volume.** Live sources deliver single sweeps. The assembler keeps, per radar, the newest sweep at each
(elevation, scan type) and exposes that as the current volume, with per-sweep age.

**Latency plan for FMI full volumes.** A 16–25 MB object took 6–19 s to download on the dev link, and the HDF5
metadata is interleaved through the file, so byte-range fetching of single quantities needs a chunk index that
the bucket does not publish. Plan: (1) ORD sweeps for the fastest first image (DBZH/VRADH), (2) FMI full volume
in the background for dual-pol, streamed to disk and parsed when complete, (3) later, an optional sidecar chunk
index if one can be published next to the data.

### 2.3 Rendering (RadarRender)

- **PPI:** one quad per radar; the fragment shader maps pixel → ground distance and azimuth → slant range
  (4/3 earth model) → bin, and azimuth → ray through a per-sweep azimuth LUT; fetches the R16 code; applies
  gain/offset and a 1D colour LUT. Nearest by default. Optional smoothing interpolates physical values with
  sentinel masking; never for velocity or categorical fields.
- **Pixel states** are distinct: nodata, undetect, filtered by QC, below/above range.
- **Projection:** azimuthal equidistant centred on the view (no Web Mercator; it is off by 2× at 60°N).
- **One native sampling function** `sample(range, azimuth, elevation)` shared by every view that cuts the volume:
  vertical sections, pseudo-RHI, CAPPI, MAX and point readouts sample native polar data directly; sections draw
  true beam bands with gaps by default.
- **3D:** each time step is resampled on the GPU into a transient Cartesian brick with a macro-cell max grid;
  DVR, MIP and isosurfaces ray-march the brick with empty-space skipping; half-resolution + MetalFX while
  interacting, jittered accumulation when still.
- **Time:** a ring of time steps kept resident as textures; scrubbing never touches the disk.

### 2.4 Interaction

- **One shared 4D cursor** (lat, lon, height, time). Every view reads it and can move it; each view draws
  localizer lines for the others' planes.
- **Scroll moves through the third dimension** in every view (elevation, CAPPI height, section offset, clip
  plane); with ⇧ it scrubs time.
- **Products on letter keys**, elevations on digits and ↑/↓, time on ←/→, layouts on ⌘1–⌘5. No modal dialogs.
- **Probe** shows every quantity at the gate, with azimuth, range, beam centre/bottom/top height and ray time.

## 3. Feature plan

### Views
PPI · CAPPI (absolute or relative to 0 °C) · MAX with side panels (generalised thick-slab maximum) ·
vertical section (free, radial-snapped, polyline) · 3D volume · B-scan (azimuth × range, for QC) ·
time–height (QVP, profile at cursor, cell-following) · lightbox of all tilts.

### From medical imaging
| Technique | Radar use |
|---|---|
| Linked-crosshair MPR | PPI/CAPPI + two orthogonal vertical sections + 3D through the cursor |
| Thick-slab MIP / MinIP / mean | sections that still catch the core when the line is slightly off; layer maxima; column-minimum RHOHV |
| Window/level drag | re-range any quantity instantly; presets (convective, snow, clear air); lockable |
| Transfer-function presets | 3D opacity tables: cores 45/55/65 dBZ, hail, ZDR column above 0 °C, melting layer |
| Clip box / clip plane | cut a storm in half to expose a weak-echo region; clip below 0 °C for ZDR columns |
| Region growing + volume stats | click a cell → 3D segment → volume, max Z and height, tops, VIL, trend curves |
| Fusion | reflectivity contours over velocity; isosurface coloured by velocity or ZDR; swipe compare |
| Hanging protocols | task layouts: convective warning, winter precipitation, data quality, research |
| Curved planar reformation | polyline section along a squall line or a cell track (space–time section) |
| Subtraction | TH − DBZH (what the clutter filter removed), change between scans |
| Key images | bookmarks storing the whole view state; PNG/MP4 export |

### Analysis
Storm-relative velocity · velocity dealiasing with dual-PRF outlier handling (raw always one key away) ·
couplet caliper (Vrot, ΔV, diameter) · azimuthal shear and divergence · echo top, VIL, VIL density ·
cell segmentation and tracking · QC threshold filters with hold-to-peek · sun-position marker ·
ROI statistics and Z–ZDR histogram.

## 4. Milestones (each ends in a build to test)

| # | Build | Contents |
|---|---|---|
| **M1** | **Fast 2D** | ODIM reader (all providers in `Fixtures/`), open local files, FMI S3 browser with cache, native-gate PPI at 120 Hz, quantity and elevation keys, colour tables, five pixel states, probe, range rings, basemap |
| M2 | Linked views + time | viewport grid, 4D cursor, layouts, time ring and looping, vertical section, CAPPI, MAX, window/level, gate loupe |
| M3 | 3D | brick resample, DVR / MIP / isosurfaces, transfer-function presets, clip box and plane, linked to the cursor |
| M4 | Live | MeteoGate MQTT, virtual volume, DMI and FMI polling, data-age badges, auto-live |
| M5 | Analysis | SRV, dealiasing, caliper, thick slabs, polyline sections, QVP, cell segmentation and trends, QC tools, bookmarks/export |
| M6 | Multi-radar | several radars in one scene; investigation of merged 3D composites (per-voxel weighting by range, beam width and age; advection correction between scan times) |
| M7 | Claude-driven analysis | the app exposes an MCP server so Claude can drive it (see §4.1) |
| M8 | US radars | NEXRAD Level II (see §4.2) |

### 4.2 US radars (M8)

NEXRAD (WSR-88D, ~160 S-band radars) Level II data is public on AWS: a full archive (1991 onward) and a
real-time bucket that delivers each volume in small chunks while it is being scanned, with SNS
notifications. Bucket names and topics to be verified when this starts (the data moved from NOAA's to
Unidata's buckets in 2025).

- **New reader, same model.** The format is not HDF5: it is the Archive II format (bzip2-compressed records
  of "Message 31" radials). It needs its own reader that fills the same `RadarVolume`; nothing above
  RadarCore changes. What it stresses is already in the model: 720 rays at 0.5°, up to 1832 bins of 250 m,
  split cuts (the same elevation scanned twice, surveillance and Doppler), mid-volume low-level rescans
  (SAILS/MRLE), per-sweep Nyquist, range folding as its own pixel state.
- **Fastest live path of all sources:** chunks arrive seconds after each sweep, which is what the virtual
  volume in M4 is built for.
- **Why it is worth it beyond coverage:** US tornado and hail cases are the reference set for the rotation,
  hail and 3D tools in M3/M5, and S-band data is free of the C-band attenuation caveats.
- Thresholds and colour ranges differ for S-band (KDP scale, attenuation); presets follow the wavelength.

### 4.1 Driving the app from Claude (M7)

Use case: given a tornado/trombi report (place, time, text), Claude pulls up the right volumes, interrogates
them, produces images and loops, and compares the radar evidence with the report.

- **Interface:** a local MCP server built into the app (and a headless mode of the same binary), so Claude
  Code / Claude Desktop connect to it directly. Tools return structured data and rendered images.
- **Tools:** find radars covering a point (with range and lowest-beam height there) · list and load volumes
  by site and time range from any source · set the view state (layout, quantity, elevation, camera, section
  line, CAPPI height, colour range, time) · render a PNG of any view or layout · render an animation over a
  time range · probe a point or gate (all quantities, beam geometry) · statistics in a region or along a
  section · cell and couplet measurements once M5 exists · save a bookmark.
- **Live and headless are the same path:** every tool acts through the command layer the keyboard uses, so
  with the window open the user watches Claude drive, and can take over at any point.
- **Constraint on earlier milestones:** all view state is a serialisable value, every action is a named
  command with parameters (no behaviour reachable only through mouse handlers), and any view can be rendered
  offscreen at any size. M1's `--render-png` path and M2's binding table are the start of this.
- **Honesty rules for the assistant:** measurements come from tools, not from reading colours off an image;
  every image carries site, quantity, elevation, time and beam height; thresholds are reported as values,
  not verdicts.

## 5. Non-goals

No automatic warnings; algorithm marks are optional and show their evidence. 3D never replaces the 2D decision
views. No US severe-weather thresholds as hard alarms.
