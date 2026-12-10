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

**Environment (model profiles and soundings).** A second protocol, `EnvironmentSource`, gives a profile at a
point and time; `SoundingSource` gives observed soundings. All anonymous HTTPS, User-Agent `RadarView/0.1`,
cached under `~/Library/Caches/RadarView/environment/`.

| Source | Covers | Access | Cost |
|---|---|---|---|
| FMI MEPS (`fmi-meps`) | Nordic MEPS domain, the current run only (about −3 h to +54 h) | OGC EDR position queries, 2 per hour | small; preferred live |
| Open-Meteo (`open-meteo`) | pressure levels from 2021-03-23 (GFS; ECMWF IFS from 2024-02-03), to +7 days | JSON per UTC day | ~250 KB per day; preferred for the last ~6 days |
| ERA5 via Google ARCO-ERA5 (`era5-arco`) | 1940 to ~6 days ago (ERA5T for recent months), 0.25° | Zarr v2 chunks (blosc), 14 variables per hour over a box of ≤ 250 km around the radar | ~35–70 MB and ~25 s per hour, cached; at most 48 hours per case |
| FMI soundings (`fmi-sounding`) | Finnish stations | WFS stored query | small |
| IGRA v2 (`igra`) | worldwide stations | NCEI per-station zip (30–80 MB), months cached | large once per station; the cost (HEAD request) is stated first |

`EnvironmentSources.choose` ranks the sources by coverage and gives the reason; `EnvironmentPlanner` and
`SoundingPlan` estimate the bytes and seconds before anything is downloaded. In the app, `EnvironmentStore` keeps
one case per radar (its loaded span): the plan, the hourly profiles interpolated to each volume time with their
diagnostics (`EnvironmentDiagnostics`, every value with a reliability and typical error), ERA5's 0/−10/−20 °C
surfaces (`IsothermSurface`), the nearest soundings (beside the model, never blended) and the fetch state.
The fetch policy is "ask once per case" (radar and UTC day) by default: cached data and cheap sources are fetched
at once, a costly fetch is offered with its cost in a non-modal bar; "always" and "only when asked" are the
alternatives. Planning and fetching run in detached tasks and are cancellable; offscreen renders and tests run
them synchronously with injected planners and fetchers.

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
- **Low-confidence dimming** (⌥⇧V, `PPIDim`): a VRADDH or SRV gate whose VCONF on the same sweep is below 50 % is
  drawn mixed 70 % towards the background, in every view: PPI, sections (beam, nearest, interpolated, slabs),
  CAPPI and pseudo-CAPPI, MAX and its panels, composites, 3D (DVR, MIP, cut faces, isosurfaces coloured by
  velocity), the gate loupe (its second line is VCONF) and Claude's time–height images (`column_history`: a
  maximum by its gate, a 90th percentile by the gates it is interpolated from). A pixel made from several gates is no more reliable
  than the least reliable gate that contributed: interpolation between sweeps or gates, a slab, layer or
  composite mean, and the 3D trilinear filter dim the pixel if any gate with weight > 0 is low (the minimum
  confidence); a maximum, minimum, nearest or lowest-sweep pixel shows one gate and takes that gate's state.
  Interpolation never launders a low gate into a clean pixel. Velocity itself is never interpolated
  (`VolumeSamplingRules`), so for velocity the rule matters in slabs, layers, panels, composites and 3D.
  `GateConfidence` and `VolumeSamplerReference` are the CPU statement of the rule; the GPU paths are tested
  against them. A view without VCONF for its gates dims nothing and says nothing; the legend note ("conf < 50 %
  dimmed") appears only where dimming happens. Exports say it either way: `--render-png` in the credit line
  and its output, `render_image` / `render_animation` in the caption and `low_confidence`, `get_view_state` per
  viewport (`low_confidence_dimmed`).
- **Product grids** (`ProductGridLayer`): a 2D product on a ground grid around a radar (`ColumnProducts`' grid,
  the radar's azimuthal-equidistant plane) drawn over a plan view, nearest grid point per pixel, with an
  optional per-point reliability 0…1: points below 0.5 are dimmed (or hatched) and the colour bar carries the
  note ("reliability < 0.5 dimmed"). NaN draws nothing; a NaN reliability makes no claim.

### 2.4 Interaction

- **One shared 4D cursor** (lat, lon, height, time). Every view reads it and can move it; each view draws
  localizer lines for the others' planes.
- **Scroll moves through the third dimension** in every view (elevation, CAPPI height, section offset, clip
  plane); with ⇧ it scrubs time.
- **Products on letter keys**, elevations on digits and ↑/↓, time on ←/→, the nine layouts on ⌘1–⌘9. No modal dialogs.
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
| Thick-slab MIP / MinIP / mean | sections that still catch the core when the line is slightly off; layer maxima; column-minimum RHOHV (the single-radar mean is the dB mean of the gates with echo; a composite mean averages reflectivity in linear Z across radars) |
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

Definitions that captions and tool results state with the value:

- **Echo top** shown (product, probe, cells): the top edge of the half-power beam of the highest gate at or above
  the threshold, labelled "beam top". **POH and VIL density** use the echo top interpolated between the bracketing
  tilts (Lakshmanan et al. 2013, Wea. Forecasting 28, 481–488), the beam centre where no tilt is above: half a beam
  width of overestimate (over 1 km at 100 km) is tens of per cent of POH.
- **VAD mean wind:** the thickness-weighted mean of the VAD levels 0–6 km above the radar, labelled with the layer
  it covers ("VAD mean 0.2–2.0 km AGL (10 levels)"). It is the default storm motion for SRV only when its levels
  reach 4 km AGL; otherwise, with an environment loaded, the model's 0–6 km mean wind is used and labelled as
  such ("— VAD default not usable: …"), and without one SRV waits for a motion (entered, a tracked cell's,
  or a model Bunkers motion). Bulk shear starts from the
  lowest VAD level, stated, and is not given when that level is above 0.5 km AGL.
- **Freezing level:** one precedence for every use (POH, the ZDR-columns preset, captions, MCP): the user's value,
  then the environment's model at the volume time (with ERA5 the 0 °C surface at each grid column, `IsothermUse`
  says which; the nearest sounding instead when the user picks it), then the radar's bright-band estimate (confidence ≥ 50 %). Every use
  states the value, its source, reliability and typical error ("freezing level 2.92 km MSL — ERA5 0.25° 15:00Z,
  ±0.1 km typical, higher reliability, worse near storms"), with the other values as cross-checks and their
  differences. Kilometres in the UI and MCP; the CLI takes a unit. The −20 °C height (model, or the sounding's
  when H0 is) feeds the Witt et al. (1998) SHI/MESH/POSH per column (Stumpf et al. 2004) and the Z at −20 °C and
  H50 − H−20 diagnostics (`HailIndices.swift`); the −10 °C height is shown, not used (no verified definition).
  FMI's HHI (Tuovinen et al. 2020) sits beside POH from the same unclipped Δh, with its 15-min persistence along a
  track; FMI's warm/cold POH bias is a flag for Finnish radars only; THI follows FMI's interpretation guide (HHI
  +2/+1/0/−1 by the 0 °C height; the 2020 paper's printed sign is the other way round). Open 45 dBZ tops get FMI's
  5 dBZ/km extrapolation (Saltikoff et al. 2010) as a labelled estimate beside the measured lower bound, never in
  its place or its reliability.
- **Beam-geometry reliability of column products:** POH carries the range the tilts allow (45 dBZ crossing from
  the lower edge of the highest beam with 45 dBZ to the upper edge of the beam above) and
  `ColumnProducts.Result.pohReliability` = 1 − that POH spread per grid point (< 0.5: dim); MESH carries the SHI
  at the beam edges and `HailIndices.sampling` flags (open top, −20 °C in a gap / above / below the beams, layer
  unresolved). From the actual tilts and beam width, never a fixed range threshold.
- **Dealiasing first guess:** optional (off by default): the model wind profile at the radar, projected on each
  beam, either only where the volume's own VAD reference does not reach ("fallback") or instead of it
  ("override"); the source is named in the dealiasing details.
- **Dealiasing references named:** "refined vs coincident 0.4° (NI 48.0)" is the high-NI sweep the regions were
  refined against; a low-NI sweep's components are first anchored to the nearest elevation already dealiased,
  whatever its NI, and the details say so on a line of their own when that is another sweep (Paula 14:05 0.7°:
  anchored to 0.5°, refined against 0.4°; anchoring to 0.4° instead changed 3 sweeps of the 38 fixture volumes, by
  at most 0.05 points of confidence and 0.4 % of fold-sized jumps).
- **Large folds cross-checked:** after every sweep is done, a low-NI gate unfolded by ≥ 3 intervals that no
  validated sweep within 0.5° confirms (none within NI of it) and at least one contradicts gets a confidence just
  below the large-fold limit (25 %), so VRADDH leaves it out and the details count it ("N gates unfolded by ≥ 3
  left out: the other elevations within 0.5° disagree"). Where the coincident sweep's echo ends there was no
  other check: Paula 14:05 0.3° kept 47 such gates 60–68 km east at 50–98 % confidence, inherited from the region
  they merged into, where 0.5° and 0.7° read one fold less. Gates no other sweep sees are not judged
  (`crossCheckLargeFolds`).
- **Echo motion is not used by the dealiaser.** Advecting the previous volume by the echo motion from reflectivity
  cross-correlation (and turning each value to the new beam with the VAD) predicts the coincident high-NI sweep
  slightly better than the previous volume in place (gates within NI: Paula 94.7 → 95.4 %, Ahti 95.0 → 95.7 %),
  but the dealiased low sweeps do not improve: with the coincident refinement held out, agreement with the high-NI
  sweep falls (Paula 92.59 → 92.54 %, Ahti 93.02 → 92.57 %), and as a first guess where no VAD exists it is worse
  still (Paula 91.4 → 84.0 %). `VelocityDealiaser.Options.echoMotion` stays for callers with a better motion.
- **Terrain-following sweeps** (DWD's precipitation scan): every height uses the elevation of the ray in
  question; heights that would need one elevation per sweep (range-ring heights, the section's reference line)
  are not drawn, and the title strip says that the elevation varies by azimuth. Views across sweeps leave such
  sweeps out and say so.

### Not built

Planned above, not in the app (checked in the code, December 2026):

- **Bookmarks** storing the whole view state (key images).
- **B-scan** (azimuth × range) and the **lightbox** of all tilts.
- **Swipe compare** (fusion has contours over another quantity, not a swipe).
- **Sun-position marker**: RadarCore computes the solar position and finds sun-contaminated rays
  (`QualityControl`); nothing draws them.
- **ROI statistics and the Z–ZDR histogram** in the window: the 2D histogram exists in RadarCore, unused; MCP
  `sweep_data` gives statistics of a box or circle.
- **Polyline sections** (curved planar reformation along a squall line or track): sections are straight lines.
- **CAPPI relative to 0 °C**: CAPPIs are at a height above mean sea level.
- **PNG/MP4 export from the window**: images come from `--render-png` and loops from MCP `render_image` /
  `render_animation`; the window has no export command.
- **Watched folder**: local files are opened by hand (Open, drop, command line); live data comes from the
  sources.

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
