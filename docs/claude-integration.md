# Using RadarView with Claude (MCP)

RadarView has a built-in [Model Context Protocol](https://modelcontextprotocol.io) server. With it, Claude
(Claude Code or Claude Desktop) can find radars, load public radar data for an event, look at storms
(reflectivity, velocity, dual-pol, 3D), measure cells and velocity couplets, render images and loops, and write
an assessment that states its uncertainty.

RadarView is decision support, not a warning product. Claude is told this, and every image says it.

## Two ways to run it

| Mode | Command | What Claude drives |
|---|---|---|
| Headless (default when the app is not listening) | `RadarView --mcp` or `RadarView --mcp --headless` | A private, windowless viewer that renders offscreen. Images go to the output folder. |
| App window | Start RadarView, choose **RadarView ▸ Allow Claude to Control This Window**, then use `RadarView --mcp` (or `--mcp --attach`) | The window you are looking at. Claude's view changes show live. |

`RadarView --mcp` checks whether the app is listening. If it is, it attaches to the window; if not, it runs
headless. `--headless` and `--attach` force one mode. `--attach` fails with a readable message when the app
is not listening.

The window mode is a stdio bridge to a Unix-domain socket in
`~/Library/Application Support/RadarView/mcp.sock`. The socket file has mode 0600 and its folder has mode
0700. Every connection is checked to come from your own user account. Nothing listens on a network port.
This choice was made over a localhost HTTP endpoint for these reasons:

- there is no port for other software or a web page to reach, so DNS rebinding does not apply;
- there is no token to copy;
- Claude Desktop only accepts local stdio servers in its config file.

The menu item is off by default and RadarView remembers the setting.

Options:

- `--output-dir DIR`: where images and loops are written. The default is `~/Pictures/RadarView`. The
  environment variable `RADARVIEW_MCP_OUTPUT_DIR` can set this too. When `--mcp` attaches to the app window,
  the app's own output directory is used and `--output-dir` is ignored, with a warning on stderr; use
  `--headless` to write elsewhere.
- `RADARVIEW_MCP_SOCKET`: a different socket path, for both the app and `--mcp`. This is useful for tests or
  for a second app instance.
- `--help`.

The binary is `build/RadarView.app/Contents/MacOS/RadarView` after `Scripts/bundle.sh release`. A SwiftPM
build also works, e.g. `.build/release/RadarView`. Use an absolute path in the configurations below.

## Claude Code

Register the server once. This is a change to your Claude Code configuration, so run it yourself:

```sh
claude mcp add --transport stdio --scope user radarview -- /Applications/RadarView.app/Contents/MacOS/RadarView --mcp
```

You can use `--scope project` to write `.mcp.json` in a project instead. To set an output folder:

```sh
claude mcp add --transport stdio --scope user radarview -- /path/to/RadarView --mcp --output-dir ~/RadarImages
```

The equivalent JSON, for `claude mcp add-json radarview '<json>'` or a project's `.mcp.json`
(`{"mcpServers": {"radarview": …}}`):

```json
{"type": "stdio", "command": "/Applications/RadarView.app/Contents/MacOS/RadarView", "args": ["--mcp"]}
```

To try it without changing any configuration, run a single non-interactive session with a config file:

```sh
cat > /tmp/radarview-mcp.json <<'EOF'
{"mcpServers": {"radarview": {"type": "stdio", "command": "/path/to/RadarView", "args": ["--mcp", "--headless"]}}}
EOF
claude -p "Use radarview to list the radar sources" --strict-mcp-config --mcp-config /tmp/radarview-mcp.json \
  --allowedTools "mcp__radarview__*"
```

Notes:

- Loading an event can take a minute or more, depending on the network and cache. Tool calls send progress
  notifications while they work. The load runs in the background: `session_status` answers within a second
  while it runs (volumes loaded of total, MB read and downloaded, ETA), and `open_event` with `wait: "first"`
  returns as soon as the first volume is shown.
- Calls that need only volumes already loaded run during a load (`set_view_state`, `probe`, `vad_profile` at a
  loaded time). A call that needs volumes still loading (a time range not loaded yet) waits for those volumes
  only, and lets other calls run meanwhile; after 90 s it returns without running, naming the load it waits
  for, what is loaded now and about how long to wait ("Call again in about N s"; `queued_behind`, `eta_s`).
  The same holds for the analysis (dealiasing) a call needs. A call queued behind another running call returns
  after 60 s the same way, with what that call last reported. `environment` does not wait for the load: it
  fetches for the span the load will cover.
- `environment` progress names the fetch phase and size; while nothing new arrives (a slow server or a request
  being retried) it says so every 10 s with the time spent. Its cost gives a time range (13–45 s per uncached
  ERA5 hour, as measured). In the app, a fetch running while more volumes load is no longer restarted for each
  volume: it finishes, then the grown span is fetched (only the hours not cached).
- Images count against Claude Code's tool-output limit (`MAX_MCP_OUTPUT_TOKENS`, default 25,000).
  `render_image` therefore returns a copy at most 1280 px on its longer side; set `inline_max_px` to change
  this. The full-size file is saved in the output folder.

## Claude Desktop

Edit `~/Library/Application Support/Claude/claude_desktop_config.json` (Settings ▸ Developer ▸ Edit Config)
and restart Claude Desktop:

```json
{
  "mcpServers": {
    "radarview": {
      "command": "/Applications/RadarView.app/Contents/MacOS/RadarView",
      "args": ["--mcp"]
    }
  }
}
```

## Asking Claude

Example request:

> Was there large hail at Leppävirta on the afternoon of 28 June 2009? Use RadarView.

Claude follows the server's instructions:

1. Convert local time to UTC and say so.
2. Find radars and check the archive.
3. Load the event.
4. Check cells (core height, echo tops, VIL, POH and their trends) and couplets.
5. Render images and a loop and look at them.
6. Read the data-quality notes.
7. Write a cautious assessment.

The `investigate_report` prompt covers the same workflow. In Claude Code it appears as
`/mcp__radarview__investigate_report`. Its arguments are `place`, `time`, an optional `phenomenon`, and an
optional `report_text` (news or eyewitness text to compare with). The server has no web access, so paste any
report text yourself.

## Places

`find_radars` and `open_event` take a place name and resolve it with the built-in gazetteer. The gazetteer has
the radars, larger places worldwide (Natural Earth), towns in North America and Europe (GeoNames, CC BY 4.0)
and, in Finland, the National Land Survey's map names down to hamlets and lakes (Nimistö © Maanmittauslaitos,
CC BY 4.0), with their Swedish and Sámi spellings as alternate names (`Esbo`, `Tammerfors`).

- **Qualifiers.** A name can be qualified by region, region code, country or country code: `Moore, Oklahoma`,
  `Moore, OK`, `Moore OK`, `Joplin Missouri`, `Perth, UK`.
- **Shared names.** A shared name is judged by radar coverage: a place within 250 km of a radar is preferred.
  - `Valencia` is Spain's when a Spanish radar can show it, even though Venezuela's is larger.
  - When several places remain plausible, the tool returns the candidates instead of guessing. Each candidate
    has a name, region, country, lat/lon, nearest radar and distance. Examples: `Toledo` (Ohio and
    Castilla-La Mancha both have radars), `Perth` (the large ones have no radar in reach), and `Valencia` for a
    time no Spanish radar holds. Claude should ask which place is meant, then call again with a qualified name
    or coordinates.
  - The result names the other places with that name, so a wrong guess is visible. For example, `York` with
    every source is York, Pennsylvania, because York in England has no radar in reach.
- **Explicit source.** Naming a `source` narrows the choice to places near that source's radars. For example,
  `Toledo` with `meteogate` is Toledo in Spain. With FMI, `York` returns the candidates with their distances to
  the nearest FMI radar, England's first: candidates are listed by size discounted by distance from the radars
  asked about (ten times the population makes up for 1000 km).
- **Small places.** Outside Finland, places under 500 people (Europe) or 1,000 (North America) may be missing.
  Claude is then asked for coordinates.

The same matching is used by the app's Open Event field (`--open-event`, `Oulu~250km`).

## Tools

All times are UTC ISO-8601 (`2009-06-28T14:55Z`). Inputs can also be written with an offset (`+03:00`) or
relatively (`now-2h`). Positions are `lat`/`lon` in degrees and heights are km above mean sea level. Each tool
returns a short text summary and the same data as structured JSON. Errors are sentences that say what to do.
Analysis results carry reliability flags and beam-height and resolution context.

### Discovery

| Tool | What it does |
|---|---|
| `list_sources` | The data providers: archive retention, earliest data, publication delay, radar count and attribution. |
| `find_radars` | Radars near a place or point. For each: distance, bearing, lowest beam height over the place, beam width, whether the archive holds the time, and duplicates across providers. Also lists other places with the same name. |
| `list_volumes` | The volume scans one radar has in a time range (up to 24 h). Marks volumes with a high-Nyquist low sweep (a PPI ≤ 1° with Nyquist ≥ 20 m/s, e.g. fikan's occasional dual-PRF 0.7°), read from loaded or cached files; others say "unknown (not cached)". |

### Session

| Tool | What it does |
|---|---|
| `open_event` | Loads 1–4 radars for a UTC range of up to 12 h. Takes named sites, or the nearest radars to a place or point. Caps: 36 volumes per radar and 4 GiB in total. Reports what loaded, failures, missing parts, the scan-type cycle, the volumes with a high-Nyquist low sweep, and attribution. The load runs as a background job: `wait` is `all` (default: return when everything is loaded) or `first` (return once the first volume is shown, with a `job_id`; the rest keeps loading). It states the estimated plane memory of the whole load against the 4096 MB cap from the first volume on (`memory_estimate_mb`: the volumes in so far, with the planes the analysis adds, about 40 %; `memory_cap_mb`; and `memory_warning` with where loading would stop when over). |
| `session_status` | What is loaded, the time shown, analysis still running, memory, live mode and the output folder, and the running load (volumes loaded and total, bytes read and downloaded, current volume, ETA). `environment` gives the shown radar's environment: status, policy, source, reason, cost, soundings, whether isotherms are shown and the freezing level in use; when the viewer's case waits for a click at the prompt bar (fetch policy "ask") or was not fetched, `not_loaded` says so and that `environment` without lat/lon fetches and applies it. It does not queue behind a running tool, so it answers within a second during a load. |
| `close_session` | Cancels a running load and unloads everything. |
| `start_live`, `live_status`, `stop_live` | Follows one radar live. |

### View

| Tool | What it does |
|---|---|
| `get_view_state` | The whole view as one JSON document, including per viewport the colour range in effect, `low_confidence_dimmed` for views of VRADDH or SRV, (`colour_range`: min, max, units, and `source` = `set`, `adaptive`, `loop`, `nyquist` or `default`), the links, the annotations, the place-label setting and the lightning overlay (`overlays.lightning`: on, window, age colours, status, strokes in view, credit). |
| `set_view_state` | Applies a partial view document. It can set: protocol or layout, time, and per viewport the content (`ppi`, `section`, `cappi`, `max`, `echo_top`, `vil`, `3d`), quantity, sweep or elevation, radar or composite, map camera, section line, CAPPI height, MAX layer (`operator` `mean` is the dB mean of the gates with echo, `operator_meaning` in `get_view_state`; a composite `weighted_mean` averages reflectivity in linear Z across radars), and the 3D preset, box, camera and exaggeration. It also sets the cursor, overlays (`labels`: `dense`, `normal`, `off`; `lightning`, below; `isotherms`: the 0/−10/−20 °C lines from the environment), storm motion (also `model`: `bunkers_right`, `bunkers_left`, `mean_wind_0_6km` from the environment), the velocity options (dealiased, chained dealiasing, dimmed low-confidence gates, adaptive colour range, LLSD confidence mask), the freezing level for POH, `links` (`elevation`, `camera`, `time`), `colour_range` and `annotations` (below). Requests the view could not honour are listed in `notes` with the reason. |
| `go_to` | Centres the map views on a point with an extent and pins the cursor there. |
| `set_time` | Shows a time, an index, or steps forward or back. |
| `run_command` | One command from the keyboard table, e.g. `toggle_dealiased`, `toggle_dealias_chain`, `cycle_shear_mask`, `next_3d_preset`, `max_layer 2`, `composite_method max`, `toggle_cells`. Commands that open windows or dialogs, start loads or need a mouse are not offered. Key-binding commands added later are refused (and logged) until they are added to the table. |

### Images

| Tool | What it does |
|---|---|
| `render_image` | Renders the view (optionally changed first by a view document and a `layout`, in the same call) with a caption band. The caption gives the radar, the full UTC date and time, the viewport titles, the colour range of each viewport, whether low-confidence velocity gates are dimmed (also `low_confidence` in the result), the credits (data, lightning when the overlay is on, map) and "not a warning product"; a line too long for the image breaks between its parts. The title strips and colour bars are kept. Returns an inline copy and saves PNG or JPEG in the output folder, with `lightning` (the strokes in view) and `credits`. Sizes are 240–3200 px. It waits for dealiasing of the shown volumes, and for the lightning fetch when the overlay is on, first. |
| `render_animation` | Renders an animated GIF or H.264 MP4 over the loaded times in a range (at most 72 frames). Frames are 16:9 for side-by-side layouts and 4:3 otherwise; `aspect` (16:9, 3:2, 4:3, 1:1) or `frame_size` (`WxH`, 240–1600 px) override. `viewport` renders one viewport of a multi-viewport view alone. Returns a contact sheet of up to 12 frames with their UTC times, sweep and quantity: `columns` (1–6) and `thumbnail_width` (240–900 px, default 560) set its layout. A velocity viewport keeps one colour range in every frame (below): `loop_colour_ranges` gives it with each frame's own adaptive range; a `colour_range` you set is used instead. Lightning, when on, is fetched for every frame and credited in the frames and the sheet. |

### Analysis

| Tool | What it does |
|---|---|
| `probe` | Every quantity at a point on each PPI sweep, with beam heights and caveats. On a terrain-following sweep (DWD's precipitation scan) the heights use the elevation of the ray at the point (`terrain_following`, `declared_elevation_deg`); the bottom and top use the vertical beam width. Where ASHR or RSHR is read, `llsd_kernel_km` gives the ground the shear kernel covers there (across, along the beam): see "ASHR and couplets" below. |
| `vertical_profile` | The column above a point. For each elevation: beam centre, bottom and top, and the values. Also echo tops (18/30/45/50 dBZ, beam top: `echo_top_reference`), VIL, and the gaps between beams. `isotherms` gives the freezing level at the point by the precedence rule (below) with the lines saying which value is used and its cross-checks, and the −10/−20 °C heights from the environment (null without one). |
| `cross_section_data` | A vertical section as a grid of numbers. `-` means measured but no echo; `x` means not measured. |
| `list_cells` | 3D cells ranked by VIL (ties: max dBZ, the 45 dBZ top, volume; `ranking` says so), with track ids. For each: max dBZ and its height, echo tops (beam top), VIL, VIL density and POH (both from the echo top interpolated between the bracketing tilts, Lakshmanan et al. 2013; `heights` states each reference), dual-pol statistics, area and motion, a `new_updraft` flag (below) and, with `lightning` (default on, needs the network), the strokes near the cell in this volume's 5 minutes and on its track. POH needs a freezing level: `freezing_level_km` (or the viewer's own value), else the environment's (the `environment` tool; with ERA5 every column takes the model's 0 °C height there, and the cell's POH is its column with the highest POH, whose height is reported as `poh_freezing_level_km_msl`), else one estimated from a dual-pol melting layer. `poh_echo_top_45_km_msl` is the interpolated 45 dBZ top behind the cell's POH; a flag says when it lies over 1 km above the beam-top ET45 (a far tilt above that still reads nearly 45 dBZ). `poh_range` is POH at both ends of the heights the 45 dBZ crossing can have between the tilts (lower edge of the beam with 45 dBZ to upper edge of the beam above), and `poh_reliability` = 1 − its spread, from the actual tilt spacing and beam width at that range; below 0.5 a flag says so. With the environment's −20 °C height (`minus20_level_used` names it: the model's, or the sounding's when the freezing level is), `hail` gives the Witt et al. (1998) indices per column as Stumpf et al. (2004): `mesh_mm` and `mesh_range_mm`, `posh` (rounded to 10 %) and `posh_range`, `shi_j_m_s`, the 0 and −20 °C heights at that column, `dbz_at_minus20c` (largest over the cell) and `echo_top_50_above_minus20c_km` with its range; a null upper end is unbounded (hail flux in the highest beam: a lower bound). Flags name where the beams cannot resolve a level: hail flux in the highest beam, −20 °C between two tilts (interpolated), above the highest tilt (cone of silence) or below the lowest (far range), a beam deeper than the 0 to −20 °C layer. `hail_rule` states the definitions and that they are US S-band calibrations, not tuned for C band. `hail` is null without a −20 °C height. `hhi` is FMI's hail index (Tuovinen et al. 2020: POH in per cent, not clipped, ÷ 10, 0–15) from the cell's largest H45 − H0, with `hhi_range`; `thi` and `thi_range` are FMI's tuned index from FMI's interpretation guide for THI (HHI +2 below a 0 °C height of 1.2 km, +1 below 1.7 km, −1 above 3.5 km, MSL, at that column: `hhi_freezing_level_km_msl`; 0–17); `hhi_rule` states both readings. For Finnish radars a flag notes when the cell's 0 °C level is at least 3.5 km or at most 1.5 km, where FMI found POH and HHI over- or underestimating hail, and what THI does there. Where the highest beam still has 45 dBZ or more, `open_top_45_extrapolated` gives FMI's estimate (Saltikoff et al. 2010: the 45 dBZ top extrapolated at 5 dBZ/km above that beam's centre): the footprint columns with an open top, the highest top and its POH, HHI and THI; an estimate beside the measured values, which it never replaces, with a flag when it raises HHI. `freezing_level` and `freezing_level_used` say which was used, with its reliability, typical error and the cross-checks. Only the elevations shared by every volume are used (like with like). |
| `cell_track` | One track over time, with trends: core descent, VIL collapse, echo-top fall, peak values, the new updrafts along the track (`new_updrafts`), and lightning per volume with the lightning-jump cue. Each point's POH gives its `poh_freezing_level_km_msl`, `poh_echo_top_45_km_msl` and `poh_reliability`, `hhi`, `hhi_range`, `thi`, `thi_range`, `hail` and `open_top_45_extrapolated` as in `list_cells` (with `hail_rule` and `hhi_rule`); `hhi_persistence` gives the longest run of consecutive volumes with HHI at or above 8 and 10 (FMI's survey criterion was 8–10 for 15 min; not a hail forecast), `thi_persistence` the same for THI; `freezing_level` names the source. |
| `column_history` | The column around a point (`radius_km`, default 3) over a time range: per volume and per sweep the maximum (or 90th percentile, `stat`) of a quantity over the gate centres within the radius, the beam-centre height over the point, the gate length, and where in the circle the maximum was. Every sweep is listed, also duplicate elevations with different gate lengths (each with its gate length), so scan-type cycles stay visible. Reports the first echo aloft (below) and can draw a time–height image (`image`). States the ray-azimuth convention used (`azimuth_convention`, with the radar's measured − nominal offset) and marks values whose gate lies within half a beam width of the circle's edge (`edge_sensitive`, `*` in the table and image, with the value inside the shrunk circle). `isotherms` lists per volume the freezing level at the point (precedence rule) and the −10/−20 °C heights from the environment; the image draws them as dashed lines when `overlays.isotherms` is on, with the data credit. With low-confidence dimming on, each VRADDH/SRV sweep sample has `low_confidence` (the maximum's gate, or the gates the 90th percentile is made of, has VCONF < 50 %) and the image dims those cells. `detail` sets the size: `table` (default) gives the summary, the time × elevation `table`, `first_echo_aloft`, `isotherms` and the edge-sensitive values (`edge.values`); `summary` only the summary, `first_echo_aloft` and the count of edge-sensitive values; `full` adds the per-volume, per-sweep records (`volumes`: positions, heights, gates). On the Vihti case (4 volumes, 13 sweeps) the response is 6, 28 and 75 kB. |
| `sweep_data` | Writes one sweep's gates in a box (`width_km`, `height_km`) or circle around a point to CSV: lat, lon, ground and slant range, azimuth, beam-centre height, ray, bin and the values of the quantities asked for (default DBZH, VRADH, VRADDH, VCONF, VFOLD). Empty cells are no data; `undetect` is measured, no echo. Capped at `max_gates` (default 250 000, at most 500 000): the call fails with the count when the area holds more. The file is written under a temporary name and renamed when complete. On a terrain-following sweep the heights use each ray's elevation (`terrain_following`). Returns the path, row count and per-quantity statistics. |
| `local_wind_profile` | A local VVP wind profile from the dealiased velocity of every sweep within `radius_km` (default 20) of a point: per layer (default 500 m to 8 km) the wind, its standard errors, along-beam and across-beam components, gate count and azimuth span; with `linear`, also divergence and deformation. Layers that fail the checks are listed with the reason. When layers fail because the gates span less than 15° of azimuth, `smallest_radius_km` gives the smallest radius that would span 15° at that range (with the echo as it is: R·sin((15° + beam)/2) for a filled circle, more in proportion to the widest failing layer when the echo fills only part of it), also in the summary: the radius at which layers start to pass. A layer whose gates fill only a band of the circle (low layers far out) may still fail there, and the next call's value says by how much (Vihti, 45 km: 6 km fits no layer, 6.5 km fits 9, 7.5 km 14). No along-beam-only fit is made. |
| `lightning_summary` | Located lightning (FMI) in a circle or box over a time range, in bins (default 5 min, labelled by their start): total, CG and IC counts, peak current, the first stroke, the first active bin, the peak bin and the CG share. Says when the area lies outside the network. |
| `surface_obs` | Weather-station observations (FMI) in a circle or box: per station the 10-minute gust, wind, direction and temperature (or the parameters asked for), the largest gust, the window's precipitation total (`precipitation_total_mm`: the 10-minute mean intensities of the whole 10-minute steps ending in the window × 1/6 h, with `precipitation_missing_steps`; the wettest stations are named in the summary; the 10-minute series only when `precipitation_intensity` is asked for), and gust-front passages with the rule used. |
| `environment` | The model environment and the nearest soundings (below): `source` (chosen and why, every source ranked), `cost` (model and soundings: bytes, seconds, cached), `profile` (valid time, distance, offset, model ground, grid, up to 16 levels), `diagnostics` (0/−10/−20 °C, wet-bulb zero and LCL in km, shear 0–1/0–3/0–6 km with the layer, 0–6 km mean wind, Bunkers right and left, SRH 0–1/0–3 km, CAPE/CIN surface-based, mixed-layer and most-unstable, lapse rate 700–500 hPa; each with `reliability`, `typical_error` and `reason`), `soundings` (station, distance, offset, the same levels and `minus_model` differences), `freezing_level_used`, `fetched` (bytes, seconds) and `attribution`. With `image` (no lat/lon) it also returns the window's environment panel as a PNG: skew-T, hodograph with the model and VAD winds and the Bunkers and mean-wind motions, the levels and the freezing level in use (`image`, inline and in the output folder); with lat/lon the result says why there is none (`image_note`). A lat/lon fetch is not applied to the viewer (isotherms, POH, storm motions), and the summary says so. |
| `find_couplets` | Velocity couplets on the low sweeps. For each: ΔV and, for rotation only (cyclonic or anticyclonic), Vrot; convergent and divergent pairs are radial shear and get no Vrot. Also separation, shear, height, range, sense, gate-to-gate, the median reflectivity of the pair, each extreme gate's own `dbz`, `rhohv` (or `sqi`), fold number and dealiasing confidence (`outbound_gate`, `inbound_gate`; RHOHV from the same-elevation surveillance cut on NEXRAD), the sweep's dealiasing grade, continuity, and a reliability level with flags. Couplets in clear air are dropped (`min_dbz`, default 20 dBZ; the count dropped is reported); `min_reliability` (`low`, `moderate`, `higher`) and `sense` (`cyclonic`, `anticyclonic`, `rotation`, `convergent`, `divergent`, `radial_shear`) filter. By default results are grouped by time step (below), so weak couplets of one time are not hidden by stronger ones at another; `rank_by` (`reliability`, then Vrot; `vrot`; `time`) orders them. Continuity counts other volumes (±15 min) and other sweeps of the same volume with a couplet of the same sense within 6 km, separately; the other volumes are every loaded volume of the radar within ±15 min, also outside `start`/`end` (`continuity_volumes_outside_window`, per couplet `other_volumes_loaded_15min`). A couplet seen in no other volume is flagged isolated; when no other volume is loaded within ±15 min it is flagged "continuity not checked" instead, which does not lower its reliability. Moderate or higher needs a supporting one there (at least half its ΔV/2, not suspect), else it is flagged uncorroborated and rated low; an extreme one dual-PRF unfolding step off the median of the gates around it is flagged, and such a couplet supports no other; nor does one on a 125 m dual-PRF sweep. Pairs of one sense that share an extreme gate or lie within 3 km are merged into the strongest, after the `min_dbz` filter, so a radial-shear pair or a weak-echo pair cannot hide a rotation couplet (KTLX 20 May 2013 20:08Z: 35.6 m/s at 2.4° beside a convergent pair sharing its inbound gate). An extreme gate with no echo or below 5 dBZ, or with RHOHV < 0.8 below 35 dBZ (without RHOHV: SQI < 0.5), is noise: the couplet is flagged "noise at the … extreme", rated low and supports no other. Where FMI removed a gate's DBZH as non-meteorological, the gate's TH is used (Kankaanpää 16 Aug 2026 13:30–13:40Z: the inbound extremes of the 0.3° pairs are TH −6 to −8 dBZ with RHOHV 0.30–0.39). It is kept, not dropped: the other extreme may be real, and `min_dbz` stays the filter that drops. Low RHOHV in strong echo is not noise (hail, or the debris of a tornado: KTLX 20:08 on 20 May 2013 has RHOHV 0.65–0.70 at 60–67 dBZ at both extremes). On a sweep with NI < 20 m/s, `high_nyquist_check` reads the same volume's nearest sweep with NI ≥ 20 m/s within 1° at the two extreme gates (median of its gates over each gate's range extent), the gates moved with the storm motion over the time between the sweeps (FMI scans them 2–4 min apart): `sweep`, `elevation_deg`, `dt_s` (start-time difference), `outbound_ms`, `inbound_ms`, `moved_km` and `verdict`: `disagrees` when more than the couplet sweep's NI apart at either extreme (another fold of the extreme then fits the reference better: the error dealiasing makes), flagged and one reliability step lower; `agrees` for smaller differences, which come from the sweeps' heights, times and gate sizes and are only reported; `not comparable: …` when the reference has no echo at an extreme or the gates were moved more than 5 km. On the Vihti waterspout case (24 Aug 2023) the 0.7° couplet at 14:00Z once rated higher (Vrot 4.2 m/s) is now found with a stronger inbound gate on the same +7.1 m/s outbound one (Vrot 5.2) and rated low: that inbound extreme is 5.4 dBZ with RHOHV 0.17 (the 0.4° sweep, 217 s later and 0.9 km on, reads +4.2 m/s at the outbound extreme and no echo at the inbound one: not comparable); the 1.5° couplet at 13:50Z has a noise inbound extreme (6 dBZ, RHOHV 0.13) and the 2.0° sweep reads −4.6/−6.3 m/s where it reads +4.7/−8.5 (disagrees: 9.3 m/s apart, NI 7.6). Flags cover POOR dealiasing, low-confidence gates, 125 m dual-PRF noise, weak echo, range, beam width, under-sampling and isolated detections. Also marks couplets on a high-Nyquist low sweep. |
| `vad_profile` | The VAD wind profile; `mean_wind`, the thickness-weighted mean of the levels 0–6 km above the radar with the layer it actually covers (`layer_bottom_km_agl`, `layer_top_km_agl`, `levels`, e.g. "VAD mean 0.2–2.0 km AGL (10 levels)"); bulk shear from the lowest level to 1, 3 and 6 km AGL with its real base (`base_km_agl`), all null with the reason when the lowest level is above 0.5 km AGL; and the storm motion used for SRV. The VAD mean is the default storm motion only when its levels reach 4 km AGL; otherwise SRV has no motion until one is given (`storm_motion_note` says how). `mean_wind_0_6_km` is deprecated: it is present only when the layer really runs from near the ground (≤ 0.5 km) to 4 km or more. With `image` it also returns the window's VAD panel as a PNG (`image`, inline and in the output folder): the hodograph of the volume with heights labelled and the storm motion, beside the time–height winds of the radar's loaded volumes. |
| `sweep_summary` | Every sweep: elevation, gate length, Nyquist velocity, PRFs, quantities, and how the velocity was dealiased. The dealiasing record has a grade (good, fair or poor) with reasons, refinement against a high-Nyquist sweep, the previous-volume check, mean confidence, unresolved gates and input quality. Also gives the LLSD shear settings, the dealiasing chain and the freezing level. |
| `data_quality_notes` | Caveats for a write-up: incomplete volumes, moments that could not be decoded (a damaged dataset costs that moment, not the file), terrain-following sweeps, fair or poor dealiasing grades (with reasons), skipped or provisional dealiasing, dual-PRF noise, scan strategy, time resolution, beam heights at a point, and what radar cannot show. |

## Colour ranges, links and annotations

- **Colour ranges.** `colour_range` in a view document sets the range of a quantity or of a colour group for
  every viewport that shows it: `{"quantity": "VRADDH", "min": -8, "max": 8}`, or `{"group": "velocity", …}`
  (groups: reflectivity, velocity, spectrum_width, zdr, rhohv, kdp, phidp, shear). `{"quantity": "VRADDH",
  "clear": true}` returns to the default; a list sets several. The range in effect, and where it comes from,
  is in `get_view_state`, in every render result and in the image caption. A weak boundary (3–8 m/s) needs a
  range near ±8 m/s; the adaptive default follows the strongest echo.
- **One velocity range per loop.** The adaptive velocity range is computed per frame (the 99th percentile of
  |V| over echo, rounded up to a tidy step), so a loop would change colours from frame to frame. A loop keeps
  one: the robust maximum of its frames' ranges (the 90th percentile by nearest rank: the largest for up to 9
  frames, leaving out the top one or two of 10–20, so one frame stretched by unresolved gates does not set it).
  `render_animation` uses it for every velocity viewport unless a `colour_range` is set, and says so in its
  notes and `loop_colour_ranges`; while the loop renders, `colour_range.source` is `loop`. The window does the
  same while a loop plays (the loop's frames, Play), with "(adaptive, whole loop)" in the title, and goes back
  to per-frame ranges when it stops.
- **Links.** `links` turns the elevation, camera and time links on or off. Setting different explicit sweeps or
  elevations in several viewports in one call turns the elevation link off (and says so in `notes`), so a 2×2
  can show four elevations. A sweep the view could not honour is reported with the reason.
- **Annotations.** `annotations` adds markers drawn on every map view: `point` (a marker with a label),
  `rays` (bearings in degrees from a point, `length_km`), `rings` (`radii_km` around a point, not the radar)
  and `text`. Each has an `id` (a new one with the same id replaces it), a `label` and a `colour` (white,
  yellow, orange, red, magenta, cyan, green, black). `remove` takes ids; `clear` removes all. At most 60.
  Example: the observer at Tahmela with sight lines toward 215°, 229° and 248° and rings at 10, 20 and 30 km:

  ```json
  {"annotations": {"add": [
    {"type": "point", "id": "obs", "lat": 61.497, "lon": 23.725, "label": "Tahmela"},
    {"type": "rays", "id": "sight", "lat": 61.497, "lon": 23.725, "bearings_deg": [215, 229, 248], "length_km": 50},
    {"type": "rings", "id": "rings", "lat": 61.497, "lon": 23.725, "radii_km": [10, 20, 30]}]}}
  ```

- **Couplets by time step.** `find_couplets` lists, by default (`group_by: "time"`), each time step's best
  `per_time` couplet(s) (default 1, at most 10) in the order of `rank_by`, plus that time's strongest rotation
  (largest Vrot, any reliability) when it is not among them, in time order, each with every field and a
  `listed_as` (`best at this time`, `strongest rotation at this time`). On the trombi case the 13:25–13:35Z
  cyclonic couplets (6–7.6 m/s) rank below the 14:xx shear over the window but are all listed. `top_overall`
  gives the window's `max_results` best (brief), and `per_time` every time step's candidate count. With
  `group_by: "none"` the result is the window's `max_results` best as before, with `peak_per_time`. At most 72
  couplets are listed (fewer per time beyond that, with a note).
- **ASHR and couplets.** ASHR is a least-squares plane fit (LLSD) over a kernel of about 2.5 km across and
  0.75 km along the beam, at least 3 rays and 3 gates, after a 3×3 median of the velocity. Beyond about 48 km
  (1° rays) the 3-ray minimum makes it wider; with 500 m gates it is 1.5 km long. The viewport title says
  "LLSD 2.3 × 1.5 km at 45 km" (at the view centre's range) and `probe` gives `llsd_kernel_km`. A couplet
  smaller than that reads as a fraction of its ΔV/separation. The Vihti waterspout couplet (24 Aug 2023
  14:00Z, 0.7°, 45 km; ΔV 8.4 m/s over 1.56 km, 5.4 m/s/km) has a 2-gate outbound peak: the median removes it
  (ASHR 0.6 m/s/km; without the median 3.0), and no gate there is below the VCONF mask. Use `find_couplets` and
  the caliper for features of a few gates; ASHR shows larger rotation.
- **Place labels.** `overlays.labels` is `dense`, `normal` or `off`. The built-in gazetteer names towns and
  villages in North America and Europe (GeoNames), and in Finland the National Land Survey's map names by map
  scale (villages such as Tottijärvi and Narva in Vesilahti from about a 60 km view, hamlets and lakes closer
  in). Add anything else as `point` or `text` annotations.

## Columns, new updrafts and exports

- **Column rule.** `column_history` counts the gates whose centres lie within `radius_km` of the point,
  measured in the radar's azimuthal-equidistant plane, with the beam-centre height from the 4/3-earth model and
  the radar height. Restricted rays and bins are left out. Ray azimuths are the measured ones (ODIM
  `startazA`/`stopazA`). Scripts that take ray i as [i, i+1]° (the case study's `column.py`) place fikan's rays
  0.44° clockwise of that, about 0.5 km at 70 km, which moves weak, patchy echo across the circle's edge.
  With `azimuths: "nominal"` RadarView uses that convention, and on the trombi case it reproduces the
  report's table to within 0.5 dB. With the measured azimuths the values of 30 dBZ and more agree, and the
  13:20Z lowest beam reaches 30 dBZ at the circle's edge, where the report has 17 dBZ.
- **Convention and edge sensitivity.** The result states the convention used (`azimuth_convention.used`,
  `measured` by default) and the radar's mean measured − nominal ray-centre offset (fikan: −0.44°). A value
  whose gate (the maximum's) lies within half a beam width of the circle's edge (across the beam at the
  point's range: 0.6 km for a 1° beam at 70 km) depends on where each beam is taken to point. It is marked
  `edge_sensitive` with `edge_margin_km` and `inner_value`, the same statistic over the circle shrunk by half a
  beam width (`"none"`: no echo there), and gets a `*` in the table and the time–height image. The maximum
  over a circle often lies near its edge, so many values are flagged; the summary names those that drop by
  3 dB or more (or vanish) inside. The 13:20Z lowest-beam 30 dBZ on the trombi case is such a value (none
  inside).
- **First echo aloft / new updraft.** A new updraft shows as echo aloft before rain reaches the lowest beam.
  The rule: the first volume with echo at or above the threshold (`first_echo_dbz`, default 30 dBZ; in
  `list_cells` and `cell_track`, the cell threshold minus 5, at least 15) on a sweep whose beam centre is at
  least 2 km above the lowest beam's, while the lowest beam is below it and at least 15 dB weaker, after a
  volume without it; then the first later volume whose lowest beam reaches the threshold. The 15 dB contrast
  separates a new updraft from the advancing, tilted edge of a core that is already there. `list_cells` and `cell_track` apply it in 3 km
  columns on a 3 km grid over each cell (its equivalent radius plus 3 km, at least 4 km), in the volumes from
  30 minutes before to 15 minutes after, so growth inside a cell that already exists is found too. Two more
  conditions keep it to new updrafts: no neighbouring column 3 km away has 6 dB more on its sweep then (so the
  weak overhang of a core beside it does not count), and it grows (the column's maximum does
  not fall in the next volume and is at least 5 dB above the first echo's within two volumes; the newest volume
  therefore never has a finding). First echoes within 10 minutes and 8 km of each other are one updraft, unless
  the earlier one's echo had reached the lowest beam by then.
  `list_cells` reports the newest (`new_updraft`) and at most three (`new_updrafts`), and `cell_track` at most six
  along the track (its trend line gives the total), e.g. "new updraft near 61.3650°N 23.4100°E: first echo ≥ 30 dBZ at 5.3 km at
  2026-08-16T13:15Z, reached the lowest beam (0.8 km) 10 min later (2026-08-16T13:25Z)". Columns are fixed in
  place: a cell moving faster than about 6 km per 5 minutes leaves the column between volumes.
- **CSV, not NetCDF.** `sweep_data` writes CSV only. NetCDF would need a new dependency (netCDF-C, or HDF5
  with the netCDF conventions written by hand); CSV opens in every tool, streams, and needs nothing. The file
  starts with `#` lines: radar, volume time, sweep, elevation, gate length, Nyquist velocity, the area,
  attribution and "decision support, not a warning product". Files go to the output folder as
  `<site>-<yyyyMMdd-HHmm>Z-<elevation>deg-sweepdata.csv` (e.g. `fikan-20260816-1330Z-0.3deg-sweepdata.csv`)
  unless `filename` is given.
- **Cached volumes.** RadarView keeps downloaded files at
  `~/Library/Caches/RadarView/volumes/<source>/<site>/<file>`, each under the provider's own file name (characters
  other than `A–Z a–z 0–9 . _ -` become `_`), as the provider published it:

  | Source | Example under `volumes/` | Contents |
  |---|---|---|
  | `fmi` | `fmi/fikan/202608161330_fikan_PVOL.h5` | ODIM HDF5 volume |
  | `dmi` | `dmi/dkrom/dkrom_202612090635.vol.h5` | ODIM HDF5 volume |
  | `smhi` | `smhi/sekrn/radar_kiruna_qcvol_202612090635.h5` | ODIM HDF5 volume |
  | `dwd` | `dwd/deisn/ras07-vol5minng01_sweeph5onem_attcorrzdrcorr_00-2026120907005700-isn-10873-hd5` | one sweep per file (`_00` … `_09`, `pcpng` for the precipitation scan) |
  | `meteogate` | `meteogate/fivih/fivih_20261209T0015_0.3_DBZH_TH_VRADH.h5.86929f0d75d10c20` | one sweep or volume per file; the suffix is a hash of the object's revision, so a re-published file is a new name |
  | `nexrad` | `nexrad/ktlx/KTLX20130520_200356_V06.gz`, `nexrad/kewx/KEWX20261209_062709_V06`; real-time chunks `20261209-062709-001-S` | NEXRAD Level II (Archive II; chunks are bzip2 records) |

  A file whose name is unusable is stored under a 16-digit hash of its address. Local files are read where they
  are and not copied.

## Lightning and station observations

Lightning (strokes and cloud pulses) and station observations come from FMI open data (CC BY 4.0, credited in
every result and image). They cover Finland and its surroundings. Requests carry the generic User-Agent and
nothing personal. A result outside the networks says so: no coverage is not "no lightning".

- **Lightning on images.** `overlays.lightning` in a view document shows the strokes on the map views:
  `{"on": true, "window_minutes": 2.5, "age_colours": true}` (window ± minutes around each viewport's time,
  0 = half the volume interval; age colours shade strokes by age instead of ground/cloud). `render_image`,
  `render_animation` and `set_view_state` wait for the fetch; the caption, the contact sheet and the result's
  `credits` then carry "Lightning: FMI open data (CC BY 4.0)" beside the radar data credit, and
  `get_view_state` reports the stroke count in view. The legend's "(partial coverage)" is about the map shown,
  by the same test `lightning_summary` makes for its area (the area fetched around a radar can reach beyond
  the network when the view does not).
- **Lightning bins** are half-open `[start, start + bin)` and labelled by their start. Counts are located
  strokes and pulses, not flashes; CG are the records with cloud indicator 0.
- **Per cell**, strokes count within the cell's radius plus 5 km (at least 8 km) in the 5 minutes from the
  volume time. The lightning-jump cue follows Schultz et al. (2009) on stroke rates: a rate change above twice
  the standard deviation of the previous five changes, at 10 strokes per minute or more.
- **Gust fronts.** Per station: the largest gust at least 8 m/s that rose at least 5 m/s over the median of the
  60 to 20 minutes before, with a temperature drop of at least 2 K or a wind turn of at least 45°. The time is
  the end of the 10 minutes holding the gust.

## Safety and privacy

- **Data access.** The server only downloads public radar data from the providers RadarView already supports.
  It uses the same cache and the generic User-Agent `RadarView/0.1`. Nothing personal is sent.
- **Files.** The server writes only into the output folder.
  - File names from Claude are limited to `[A-Za-z0-9._-]` with an allowed extension. Paths, `..`, hidden
    names, symlinks and directories are refused, and files are written atomically.
  - No tool reads arbitrary files or runs commands.
- **Bounded work.**
  - Sessions are capped at 4 GiB of planes and 36 volumes per radar.
  - Ranges are limited: 12 h for loading, 72 animation frames and 3200 px images.
  - Long operations report progress and can be cancelled. Tool calls run one at a time, except the status
    tools (`session_status`), which answer while another call runs, and except that a call waiting for a load,
    the analysis or a download lets others run meanwhile. No call waits more than about 90 s for another; it
    returns saying what it waited for. Loading continues in the background.
  - When the client disconnects, the calls still running are cancelled (`render_animation`, `find_couplets`,
    `list_cells`, `cross_section_data` and `open_event` stop within a frame, a volume or a fraction of a second).
  - `sweep_data` writes at most 500 000 gates per file.
  - Heavy work runs off the main thread, so the window keeps drawing.
- **Prompt injection.** Text from data files and providers (site names, notes, live log lines) reaches Claude
  only inside tool results, as data. It never goes into the server instructions.
- **App window.**
  - Control is off until you turn it on in the RadarView menu.
  - Only your user account can connect to the socket, and the app shows a note when Claude connects or
    disconnects.
  - Turning the menu item off closes the open sessions, cancels the calls they are running and stops a
    background `open_event` load.
- **Configuration.** RadarView never edits Claude's configuration. You add the server yourself (above).

## Environment: model profiles and soundings

`environment` fetches the environment the viewer uses (chapter 2 of the manual):

- **Without `lat`/`lon`** it is the loaded radar's case (the shown radar, or `radar`) over its loaded times,
  `time` picking the volume the result describes. The result is applied to the viewer as ⌥⇧E would: POH's
  freezing level (user > model, or the nearest sounding if the user chose it > bright band), the model storm
  motions, the isotherms and the environment panel. `applied_to_viewer` says so. A `time` outside the loaded span
  (more than an hour) is a separate query at the radar's place.
- **With `lat`/`lon`** (and `time`) it is a point query, not applied to the viewer.
- A headless session (`--mcp --headless`) fetches no environment until `environment` is called; attached to the
  app, the app's fetch policy applies (by default the offer bar in the window).
- `source` forces a model (`era5-arco`, `open-meteo`, `fmi-meps`); `auto` takes the ranked choice and `source.reason`
  says why. `soundings: false` leaves the soundings out.
- **Costs first.** `fetch: false` returns the plan only: the source and `cost` (an uncached ERA5 hour is about
  55 MB and 25 s; a station's IGRA archive 30–80 MB, downloaded once). Cached data costs nothing. The call reports
  progress while it downloads and can be cancelled.
- Every value has a reliability and a typical error. Model values describe a grid box (31 km for ERA5), not a
  storm's inflow; CAPE/CIN are fragile; wet-bulb zero is low reliability. Soundings are beside the model, never
  blended: read `minus_model`.
- Offline, the call fails with a sentence; a freezing level given with `set_view_state`
  (`analysis.freezing_level_km`) or `freezing_level_km` still works.

Heights are km MSL throughout. Images with isotherms carry the source's credit (ERA5: "Contains modified
Copernicus Climate Change Service information" and the year).

The tool list (`tools/list`) is budgeted at 64,000 bytes in `Scripts/mcp-smoke.py`, raised from 60,000 with this
tool: the limit that matters is Claude Code's tool search, which defers MCP tools once all their definitions
exceed about 10 % of the context window (20k tokens of a 200k window, shared with other servers); 64 KB of JSON
is about 16k tokens. The smoke test also checks each description against Claude Code's 4,096-character cut and
each full tool name against 64 characters.

## Protocol details

- The server is self-contained (no SDK dependency). It speaks newline-delimited JSON-RPC 2.0 over stdio.
- It supports MCP 2026-07-28 (stateless: `server/discover` plus per-request `_meta` protocol version) and the
  `initialize`-based revisions 2025-11-25, 2025-06-18, 2025-03-26 and 2024-11-05.
- `structuredContent` and `resource_link` blocks are sent to clients that negotiated 2025-06-18 or later.
- stdout carries only protocol messages: descriptor 1 is redirected to stderr, so stray output cannot corrupt
  the stream. Diagnostics go to stderr.

## Testing

- `swift test --filter RadarMCPTests` runs the offline protocol tests: framing, versions, schema validation,
  output-folder rules, sessions, cancellation and the Unix socket.
- `swift test --filter EventPlaceTests` runs the offline place-name tests against the bundled gazetteer and site
  tables. It covers Moore, OK, Joplin Missouri, York with FMI and with every source, Oulu, Leppävirta, Valencia
  with and without a Spanish radar, Toledo, Perth and Paris.
- `swift test --filter MCPFollowUpTests` covers couplet grouping and ranking, column edge sensitivity and the
  azimuth offset, one velocity range per loop (`render_animation` and window playback), lightning in the view
  document and the caption credits, and caption wrapping.
- `Scripts/mcp-smoke.py` runs two investigations end to end against FMI open data (`--case kuopio|trombi|all`).
  - Kuopio, 28 June 2009: radars, loading, cells and track, couplets, point products, a 2×2 image with
    reflectivity, velocity, 3D and a section, a loop with its contact sheet, then a two-radar composite.
  - Trombi, 16 August 2026 (fikan; docs/test-cases.md): `session_status` within 1 s during a long
    `open_event`, `column_history` at 61.365 N 23.41 E against the case study's table (convention, and the
    13:20Z lowest-beam value flagged edge-sensitive), a 2×2 of four elevations, VRADDH at ±8 m/s, observer
    annotations with the lightning overlay and its credit, `find_couplets` grouped by time (the 13:25–13:35Z
    cyclonic couplets in full, 13:40 and 13:45 listed) and with `sense`/`rank_by`, `sweep_data`, a 16:9 loop
    with one VRADDH colour range and a 4-column contact sheet, `local_wind_profile`, `list_cells` and `cell_track`
    (the 13:15Z new updraft at that point, and the cue on at most 3 of 5 cells), `lightning_summary` and
    `surface_obs`. It is skipped when the volumes are not cached and FMI cannot be reached.

  It saves the images and the JSON-RPC transcript, in `.build-mcp/mcp-smoke` by default. It needs a build
  first: `swift build -c release --scratch-path .build-mcp --product RadarView`.
