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
| `find_radars` | Radars near a place or point. For each: distance, bearing, lowest beam height over the place, beam width, whether the archive holds the time, and duplicates across providers. Also lists other places with the same name. With a `time`, the nearest radars' archives are listed for volumes within 30 min (4 at a time in parallel, 8 s each, until one has volumes; at most 12; answers kept for the session): `retention.status` is `available` with `volumes_within_30_min`, `no volumes at this time`, or `not checked` (listing failed or timed out, or beyond the nearest radar with volumes), never `available` without an answer; `archive_window` keeps the source's retention verdict. `recommended` is the nearest radar with volumes (Moore, 20 May 2013 20:15Z: KTLX at 18 km, not the TDWR, FAA and research radars at 7–11 km, which hold none); when no listing answered, the nearest not known to be empty, with `recommended_note`. |
| `list_volumes` | The volume scans one radar has in a time range (up to 24 h). Marks volumes with a high-Nyquist low sweep (a PPI ≤ 1° with Nyquist ≥ 20 m/s, e.g. fikan's occasional dual-PRF 0.7°), read from loaded or cached files; others say "unknown (not cached)". |

### Session

| Tool | What it does |
|---|---|
| `open_event` | Loads 1–4 radars for a UTC range of up to 12 h. Takes named sites, or the nearest radars to a place or point. Caps: 36 volumes per radar and 4 GiB in total. Reports what loaded, failures, missing parts, the scan-type cycle, the volumes with a high-Nyquist low sweep, and attribution. The load runs as a background job: `wait` is `all` (default: return when everything is loaded) or `first` (return once the first volume is shown, with a `job_id`; the rest keeps loading). It states the estimated memory of the whole load from the first volume on: `memory_estimate_mb`, the process memory its volumes will hold (planes × 1.13: the analysis results, tables and caches beside them), and `plane_estimate_mb` against the 4096 MB plane cap (`memory_cap_mb`), with `memory_warning` once the planes pass 90 % of the cap: the share of the cap, what one more radar like these needs and how far its load would get, and the `max_volumes_per_radar` that leaves room for it (over the cap: where loading stops). At the cap the load stops before the next volume: the volumes in stay, the later ones are not loaded (`warning` says how many), and nothing is evicted for memory (36 volumes per radar and 144 in all are kept, oldest out). Picking by place, a radar without volumes in the range is skipped for the next nearest, and the summary and `skipped_radars` say which and why. A storm motion set by hand (`set_view_state` `storm_motion`, ⌥M, ⇧M) belongs to the event loaded when it was set: opening an event with no radar in common or a span that does not overlap clears it back to the VAD mean before anything loads, and the summary and `storm_motion_cleared` say so ("storm motion 229°/19 m/s (set by Claude) from the previous event cleared"); the same event keeps it, a saved event with a stored motion restores its own with its view, and a model motion stays. The planes the analysis adds (46–150 % on the cases measured) are taken as 70 % until a volume of the load is analysed, then measured, so `session_status` refines the estimate: within 4 % of the footprint growth once measured, −34 % to +17 % from the first volume alone. |
| `session_status` | What is loaded, the time shown, analysis still running, memory, live mode and the output folder, and the running load (volumes loaded and total, bytes read and downloaded, current volume, ETA). `environment` gives the shown radar's environment: status, policy, source, reason, cost, soundings, whether isotherms are shown and the freezing level in use; when the viewer's case waits for a click at the prompt bar (fetch policy "ask") or was not fetched, `not_loaded` says so and that `environment` without lat/lon fetches and applies it. It does not queue behind a running tool, so it answers within a second during a load. |
| `close_session` | Cancels a running load and unloads everything. |
| `start_live`, `live_status`, `stop_live` | Follows one radar live. |

### View

| Tool | What it does |
|---|---|
| `get_view_state` | The whole view as one JSON document, including per viewport the colour range in effect, `low_confidence_dimmed` for views of VRADDH or SRV, (`colour_range`: min, max, units, and `source` = `set`, `adaptive`, `loop`, `nyquist` or `default`), the links, the annotations, the place-label setting and the lightning overlay (`overlays.lightning`: on, window, age colours, status, strokes in view, credit). |
| `set_view_state` | Applies a partial view document. It can set: protocol or layout, time, and per viewport the content (`ppi`, `section`, `cappi`, `max`, `echo_top`, `vil`, `3d`, `poh`, `mesh`, `rotation_low`, `rotation_mid`, `hodograph`; the two rotation tracks are below), quantity, sweep or elevation, radar or composite, map camera, section line (or `through.cell` / `through.radius_km`: through a cell's core), CAPPI height, MAX layer (`operator` `mean` is the dB mean of the gates with echo, `operator_meaning` in `get_view_state`; a composite `weighted_mean` averages reflectivity in linear Z across radars), and the 3D preset, box, camera and exaggeration. It also sets the cursor, overlays (`labels`: `dense`, `normal`, `off`; `lightning`, below; `isotherms`: the 0/−10/−20 °C lines from the environment), storm motion (also `model`: `bunkers_right`, `bunkers_left`, `mean_wind_0_6km` from the environment), the velocity options (dealiased, chained dealiasing, dimmed low-confidence gates, adaptive colour range, LLSD confidence mask, LLSD kernel `shear_kernel`: `standard` or `fine`), the freezing level for POH, `links` (`elevation`, `camera`, `time`), `colour_range` and `annotations` (below). Requests the view could not honour are listed in `notes` with the reason. |
| `go_to` | Centres the map views on a point with an extent and pins the cursor there. |
| `set_time` | Shows a time, an index, or steps forward or back. |
| `run_command` | One command from the keyboard table, e.g. `toggle_dealiased`, `toggle_dealias_chain`, `cycle_shear_mask`, `cycle_shear_kernel`, `next_3d_preset`, `max_layer 2`, `composite_method max`, `toggle_cells`. Commands that open windows or dialogs, start loads or need a mouse are not offered. Key-binding commands added later are refused (and logged) until they are added to the table. |

### Images

| Tool | What it does |
|---|---|
| `render_image` | Renders the view (optionally changed first by a view document and a `layout`, in the same call) with a caption band. The caption gives the radar, the full UTC date and time, the viewport titles, the colour range of each viewport, whether low-confidence velocity gates are dimmed (also `low_confidence` in the result), the credits (data, lightning when the overlay is on, map) and "not a warning product"; a line too long for the image breaks between its parts. The title strips and colour bars are kept. Returns an inline copy and saves PNG or JPEG in the output folder, with `lightning` (the strokes in view) and `credits`. Sizes are 240–3200 px. It waits for dealiasing of the shown volumes, and for the lightning fetch when the overlay is on, first. |
| `render_animation` | Renders an animated GIF or H.264 MP4 over the loaded times in a range (at most 72 frames). Frames are 16:9 for side-by-side layouts and 4:3 otherwise; `aspect` (16:9, 3:2, 4:3, 1:1) or `frame_size` (`WxH`, 240–1600 px) override. `viewport` renders one viewport of a multi-viewport view alone. Returns a contact sheet of up to 12 frames with their UTC times, sweep and quantity: `columns` (1–6) and `thumbnail_width` (240–900 px, default 560) set its layout. A velocity viewport keeps one colour range in every frame (below): `loop_colour_ranges` gives it with each frame's own adaptive range; a `colour_range` you set is used instead. Lightning, when on, is fetched for every frame and credited in the frames and the sheet. |

### Analysis

| Tool | What it does |
|---|---|
| `probe` | Every quantity at a point on each PPI sweep, with beam heights and caveats. On a terrain-following sweep (DWD's precipitation scan) the heights use the elevation of the ray at the point (`terrain_following`, `declared_elevation_deg`); the bottom and top use the vertical beam width. Where ASHR or RSHR is read, `llsd_kernel_km` gives the ground the shear kernel covers there (across, along the beam) and `llsd_kernel` which kernel: see "ASHR and couplets" below. `difference` gives B − A at the point, the number the probe panel shows with **View ▸ Compare Sweeps** (the same code): A is the sweep (`sweep`, or nearest `elevation`, else the lowest) with the first of `quantities`; B is `difference.sweep` or the sweep nearest `difference.elevation` (else the one at A's elevation) with `difference.quantity` (else A's), each picked as the viewer picks them (on NEXRAD the preferred split cut). `difference.a` and `.b` give each gate's sweep, quantity, value (or its state), elevation, beam centre, bottom and top, and scan time; `b_minus_a` with `units` and the panel's `text` ("B − A  +8.5 m/s · VRADDH 0.9° − 0.5° · beam centres 0.83 and 0.65 km ASL · scanned 20:09:00Z and 20:08:28Z" at Moore, 20 May 2013 20:08Z, 26 km west of KTLX). It is given only when both gates have a value in one unit (not hydrometeor classes or fold numbers), their half-power beams overlap or touch over the point (edges at most 25 m apart), and they were scanned at most 5 min apart (a storm at 15 m/s moves 4.5 km); otherwise `b_minus_a` is null, `not_comparable` says why, and both values stay listed (Kuopio 28 Jun 2009 14:45Z at the core, 59 km out: 0.3° and 1.5° beams 0.27 km apart, not compared; 2.0° − 1.5° is −5.5 dBZ). The sweeps read are then A's and B's. |
| `vertical_profile` | The column above a point. For each elevation: beam centre, bottom and top, and the values. Also echo tops (18/30/45/50 dBZ, beam top: `echo_top_reference`), VIL, and the gaps between beams. `isotherms` gives the freezing level at the point by the precedence rule (below) with the lines saying which value is used and its cross-checks, and the −10/−20 °C heights from the environment (null without one). |
| `cross_section_data` | A vertical section as a grid of numbers. `-` means measured but no echo; `x` means not measured. The line is `start`–`end`, or `through` a point and bearing, or `through` a cell (`cell` or `radius_km`, as in the section viewport) aimed at its maximum (`aim` `max`, the default) or its tallest strong echo (`top`); `through_cell` names the point used. |
| `list_cells` | 3D cells ranked by VIL (ties: max dBZ, the 45 dBZ top, volume; `ranking` says so), with track ids. For each: max dBZ and its height (point targets left out, named in `max_dbz_left_out`; `max_is_point_target: true` when every gate of the cell is one and its largest stands), echo tops (beam top), VIL, VIL density and POH (both from the echo top interpolated between the bracketing tilts, Lakshmanan et al. 2013; `heights` states each reference), dual-pol statistics, area and motion, a `new_updraft` flag (below) and, with `lightning` (default on, needs the network), the strokes near the cell in this volume's 5 minutes and on its track. POH needs a freezing level: `freezing_level_km` (or the viewer's own value), else the environment's (the `environment` tool; with ERA5 every column takes the model's 0 °C height there, and the cell's POH is its column with the highest POH, whose height is reported as `poh_freezing_level_km_msl`), else one estimated from a dual-pol melting layer. `poh_echo_top_45_km_msl` is the interpolated 45 dBZ top behind the cell's POH; a flag says when it lies over 1 km above the beam-top ET45 (a far tilt above that still reads nearly 45 dBZ). `poh_range` is POH at both ends of the heights the 45 dBZ crossing can have between the tilts (lower edge of the beam with 45 dBZ to upper edge of the beam above), and `poh_reliability` = 1 − its spread, from the actual tilt spacing and beam width at that range; below 0.5 a flag says so. With the environment's −20 °C height (`minus20_level_used` names it: the model's, or the sounding's when the freezing level is), `hail` gives the Witt et al. (1998) indices per column as Stumpf et al. (2004): `mesh_mm` and `mesh_range_mm`, `posh` (rounded to 10 %) and `posh_range`, `shi_j_m_s`, the 0 and −20 °C heights at that column, `dbz_at_minus20c` (largest over the cell) and `echo_top_50_above_minus20c_km` with its range; a null upper end is unbounded (hail flux in the highest beam: a lower bound). Flags name where the beams cannot resolve a level: hail flux in the highest beam, −20 °C between two tilts (interpolated), above the highest tilt (cone of silence) or below the lowest (far range), a beam deeper than the 0 to −20 °C layer. `hail_rule` states the definitions and that they are US S-band calibrations, not tuned for C band. `hail` is null without a −20 °C height. `hhi` is FMI's hail index (Tuovinen et al. 2020: POH in per cent, not clipped, ÷ 10, 0–15) from the cell's largest H45 − H0, with `hhi_range`; `thi` and `thi_range` are FMI's tuned index from FMI's interpretation guide for THI (HHI +2 below a 0 °C height of 1.2 km, +1 below 1.7 km, −1 above 3.5 km, MSL, at that column: `hhi_freezing_level_km_msl`; 0–17); `hhi_rule` states both readings. For Finnish radars a flag notes when the cell's 0 °C level is at least 3.5 km or at most 1.5 km, where FMI found POH and HHI over- or underestimating hail, and what THI does there. Where the highest beam still has 45 dBZ or more, `open_top_45_extrapolated` gives FMI's estimate (Saltikoff et al. 2010: the 45 dBZ top extrapolated at 5 dBZ/km above that beam's centre): the footprint columns with an open top, the highest top and its POH, HHI and THI; an estimate beside the measured values, which it never replaces, with a flag when it raises HHI. `freezing_level` and `freezing_level_used` say which was used, with its reliability, typical error and the cross-checks. Only the elevations shared by every volume are used (like with like). |
| `cell_track` | One track over time, with trends: core descent, VIL collapse, echo-top fall, peak values, the new updrafts along the track (`new_updrafts`), and lightning per volume with the lightning-jump cue. Each point's POH gives its `poh_freezing_level_km_msl`, `poh_echo_top_45_km_msl` and `poh_reliability`, `hhi`, `hhi_range`, `thi`, `thi_range`, `hail`, `open_top_45_extrapolated`, `max_dbz_left_out` and `max_is_point_target` as in `list_cells` (with `hail_rule` and `hhi_rule`); `hhi_persistence` gives the longest run of consecutive volumes with HHI at or above 8 and 10 (FMI's survey criterion was 8–10 for 15 min; not a hail forecast), `thi_persistence` the same for THI; `freezing_level` names the source. |
| `column_history` | The column around a point (`radius_km`, default 3) over a time range: per volume and per sweep the maximum (or 90th percentile, `stat`) of a quantity over the gate centres within the radius, the beam-centre height over the point, the gate length, and where in the circle the maximum was. Every sweep is listed, also duplicate elevations with different gate lengths (each with its gate length), so scan-type cycles stay visible. Reports the first echo aloft (below) and can draw a time–height image (`image`). States the ray-azimuth convention used (`azimuth_convention`, with the radar's measured − nominal offset) and marks values whose gate lies within half a beam width of the circle's edge (`edge_sensitive`, `*` in the table and image, with the value inside the shrunk circle). `isotherms` lists per volume the freezing level at the point (precedence rule) and the −10/−20 °C heights from the environment; the image draws them as dashed lines when `overlays.isotherms` is on, with the data credit. With low-confidence dimming on, each VRADDH/SRV sweep sample has `low_confidence` (the maximum's gate, or the gates the 90th percentile is made of, has VCONF < 50 %) and the image dims those cells. `detail` sets the size: `table` (default) gives the summary, the time × elevation `table` (its `edge_sensitive` flags), `first_echo_aloft`, `isotherms` and the edge-sensitive values in short (`edge`: `count`, `first` and `last` time, the range of `value_minus_inner`, `inner_none` with no value inside); `summary` only the summary, `first_echo_aloft` and that short `edge`; `full` adds the per-volume, per-sweep records (`volumes`: positions, heights, gates) and each edge-sensitive value (`edge.values`). On Vihti's 21 volumes of 24 August 2023 13:30–15:10 UTC over Helsinki (radius 2 km) the text is 5.6, 19.9 and 182 thousand characters (`summary`, `table`, `full`); `table` was 42 000 with the edge values. `nearest_echo_dbz` adds `nearest_echo`: per volume the distance and bearing from the point to the nearest gate at or above it on the lowest 500 m sweep (or the sweep nearest `nearest_echo_elevation`), point targets left out, with the gate length and ray width as the precision and `at_point`; and, when the lightning overlay has strokes loaded (nothing is fetched for it), the nearest stroke within the overlay's window (`beyond_loaded_area` where a nearer one could lie outside what was fetched). |
| `sweep_data` | Writes one sweep's gates in a box (`width_km`, `height_km`) or circle around a point to CSV: lat, lon, ground and slant range, azimuth, beam-centre height, ray, bin and the values of the quantities asked for (default DBZH, VRADH, VRADDH, VCONF, VFOLD). Empty cells are no data; `undetect` is measured, no echo. Capped at `max_gates` (default 250 000, at most 500 000): the call fails with the count when the area holds more. The file is written under a temporary name and renamed when complete. On a terrain-following sweep the heights use each ray's elevation (`terrain_following`). Returns the path, row count and per-quantity statistics. |
| `local_wind_profile` | A local VVP wind profile from the dealiased velocity of every sweep within `radius_km` (default 20) of a point: per layer (default 500 m to 8 km) the wind, its standard errors, along-beam and across-beam components, gate count and azimuth span; with `linear`, also divergence and deformation. Layers that fail the checks are listed with the reason. When layers fail because the gates span less than 15° of azimuth, `smallest_radius_km` gives the smallest radius that would span 15° at that range (with the echo as it is: R·sin((15° + beam)/2) for a filled circle, more in proportion to the widest failing layer when the echo fills only part of it), also in the summary: the radius at which layers start to pass. A layer whose gates fill only a band of the circle (low layers far out) may still fail there, and the next call's value says by how much (Vihti, 45 km: 6 km fits no layer, 6.5 km fits 9, 7.5 km 14). No along-beam-only fit is made. |
| `lightning_summary` | Located lightning (FMI) in a circle or box over a time range, in bins (default 5 min, labelled by their start): total, CG and IC counts, peak current, the first stroke, the first active bin, the peak bin and the CG share. Says when the area lies outside the network. |
| `surface_obs` | Weather-station observations (FMI) in a circle or box: per station the 10-minute gust, wind, direction and temperature (or the parameters asked for), the largest gust, the window's precipitation total (`precipitation_total_mm`: the 10-minute mean intensities of the whole 10-minute steps ending in the window × 1/6 h, with `precipitation_missing_steps`; the wettest stations are named in the summary; the 10-minute series only when `precipitation_intensity` is asked for), gust-front passages with the rule used, and `boundaries`: wind-shift passages without a gust threshold (a turn of ≥ 40° from the mean of the 30 min before that holds 20 min, in means of ≥ 1.5 m/s, supported by a temperature drop ≥ 1 K or a dew-point change ≥ 1 K; per passage the time, turn, speeds, temperatures, dew points, support and a reliability with reasons) and `front`, a plane wave fitted to the passage times against the stations' positions, for the largest group within about 100 km that turn the same way and agree within 20 min (from where and how fast it moves, the number of stations, the rms of the time residuals, a reliability with reasons, and the summary "wind shift 12:30–15:20Z, from 347° at 2.8 m/s, 8 stations, moderate"). A shift without thermal support is listed only when it falls on that front; outliers are left out of the fit and named. The data are fetched 40 min beyond each end of the window so that passages at its edges have winds before and after; dew point, wind and temperature are always fetched for this and listed only when asked for. `water_temperature` adds FMI's wave buoys (open water) and tide gauges (harbour water at the shore; hourly means) in the area with their readings (`water_temperature.stations`: kind, FMI name and fmisid, position, distance, times, values); asked alone, the weather stations are not fetched. The tide gauges come from FMI's EDR API (`opendata_mareograph`, an area query round the area asked); the buoys' water temperature is not in EDR (`opendata_buoy` serves only wave period and direction spread), so it comes from the WFS wave query, every buoy in one request per 6 h, and is named from EDR's buoy list; when one of the two fails, `notes` says so and the other is still given. |
| `environment` | The model environment and the nearest soundings (below): `source` (chosen and why, every source ranked), `cost` (model and soundings: bytes, seconds, cached), `profile` (valid time, distance, offset, model ground, grid, up to 16 levels), `diagnostics` (0/−10/−20 °C, wet-bulb zero and LCL in km, shear 0–1/0–3/0–6 km with the layer, 0–6 km mean wind, Bunkers right and left, SRH 0–1/0–3 km, CAPE/CIN surface-based, mixed-layer and most-unstable, lapse rate 700–500 hPa; each with `reliability`, `typical_error` and `reason`), `soundings` (station, distance, offset, the same levels and `minus_model` differences), `freezing_level_used`, `fetched` (bytes, seconds) and `attribution`. With `image` (no lat/lon) it also returns the window's environment panel as a PNG: skew-T, hodograph with the model and VAD winds and the Bunkers and mean-wind motions, the levels and the freezing level in use (`image`, inline and in the output folder); with lat/lon the result says why there is none (`image_note`). A lat/lon fetch is not applied to the viewer (isotherms, POH, storm motions), and the summary says so. `water_temperature` (when fetching): the nearest FMI buoy or tide gauge within 150 km and ±3 h (a tide gauge counted at twice its distance: harbour water), else ERA5's sea-surface temperature at the nearest sea grid point within 60 km (none over lakes), with `source`, `station` and `fmisid` (FMI's name and number), position, `distance_km`, `bearing_deg`, `age_min`, `reliability` (good/fair/poor with reasons: distance, age, a tide gauge or the model analysis at best fair), `t850_c` and `delta_t_water_minus_t850_k` (13 K or more: the water alone can drive convection); outside both, `note` says there is no water temperature source here. |
| `find_couplets` | Velocity couplets on the low sweeps. Each extreme is a local velocity maximum or minimum on a gate in echo, paired with the strongest opposite extreme within the separation limit: max(3 km, 4 beam widths), up to 8 km where the shear ΔV/separation is at least 2.5 m/s per km (mesocyclone scale), or `max_separation_km`. Wider pairs are broad shear (storm scale, not a vortex candidate): counted, and listed with `broad_shear: true` (`broad_shear_pairs`, rated low). Any search circle that covers a couplet returns it with the same numbers, flags and reliability: the search reads 6 km around the circle for continuity and jets (Utö 18 Jul 2017 10:00Z: a 15 km and a 6 km circle 0.6 km apart once differed by the 2.0° anticyclonic pair of 5.9 m/s; now both give the same 19 pairs in their overlap). For each: ΔV and, for rotation only (cyclonic or anticyclonic), Vrot; convergent and divergent pairs are radial shear and get no Vrot. Also separation, shear, height, range, sense, gate-to-gate, the median reflectivity of the pair, each extreme gate's own `dbz`, `rhohv` (or `sqi`), fold number and dealiasing confidence (`outbound_gate`, `inbound_gate`; RHOHV from the same-elevation surveillance cut on NEXRAD), the sweep's dealiasing grade, continuity, and a reliability level with flags. Couplets in clear air are dropped (`min_dbz`, default 20 dBZ; the count dropped is reported); `min_reliability` (`low`, `moderate`, `higher`) and `sense` (`cyclonic`, `anticyclonic`, `rotation`, `convergent`, `divergent`, `radial_shear`) filter. By default results are grouped by time step (below), so weak couplets of one time are not hidden by stronger ones at another; `rank_by` (`reliability`, then Vrot; `vrot`; `shear`, ΔV/separation; `time`) orders them. Continuity counts other volumes (±15 min) and other sweeps of the same volume with a couplet of the same sense within 6 km, separately; the other volumes are every loaded volume of the radar within ±15 min, also outside `start`/`end` (`continuity_volumes_outside_window`, per couplet `other_volumes_loaded_15min`). A couplet seen in no other volume is flagged isolated; when no other volume is loaded within ±15 min it is flagged "continuity not checked" instead, which does not lower its reliability. Moderate or higher needs a supporting one there (at least half its ΔV/2, not suspect), else it is flagged uncorroborated and rated low; an extreme one dual-PRF unfolding step off the median of the gates around it is flagged, and such a couplet supports no other; nor does one on a 125 m dual-PRF sweep. Pairs of one sense that share an extreme gate or lie within 3 km are merged into the strongest, after the `min_dbz` filter, so a radial-shear pair or a weak-echo pair cannot hide a rotation couplet (KTLX 20 May 2013 20:08Z: 35.6 m/s at 2.4° beside a convergent pair sharing its inbound gate). A gate with no echo or below 5 dBZ, or with RHOHV < 0.8 below 35 dBZ (without RHOHV: SQI < 0.5), is noise, and the extremes are picked among the gates that are not; RHOHV comes from the sweep itself or the nearest same-elevation cut. When a noise gate beyond the kept extreme is stronger, the couplet names it: flag "noise gate of +X m/s left out at the … extreme (…)" and `noise_left_out` (`velocity_ms`, `at`, `why`) in that extreme's gate; the pair is then at the echo edge and rated moderate at most, unless both extremes are in echo of at least 35 dBZ (the summary counts such couplets). Where FMI removed a gate's DBZH as non-meteorological, the gate's TH is used (Kankaanpää 16 Aug 2026 13:40Z: the −7.2 m/s gate that once made a 0.3° convergent pair of ΔV 15.4 m/s is TH −7.3 dBZ; the pair in echo there is cyclonic, Vrot 6.0 m/s, moderate). Low RHOHV in strong echo is not noise (hail, or the debris of a tornado: KTLX 20:08 on 20 May 2013 has RHOHV 0.65–0.70 at 60–67 dBZ at both extremes). On a sweep with NI < 20 m/s, `high_nyquist_check` reads the same volume's nearest sweep with NI ≥ 20 m/s within 1° at the two extreme gates (median of its gates over each gate's range extent), the gates moved with the storm motion over the time between the sweeps (FMI scans them 2–4 min apart; the reply's `storm_motion` and its summary name the motion used, with its source, so a motion set by hand is never silent): `sweep`, `elevation_deg`, `dt_s` (start-time difference), `outbound_ms`, `inbound_ms`, `moved_km` and `verdict`: `disagrees` when more than the couplet sweep's NI apart at either extreme (another fold of the extreme then fits the reference better: the error dealiasing makes), flagged and one reliability step lower; `agrees` for smaller differences, which come from the sweeps' heights, times and gate sizes and are only reported; `disagrees; no echo at the … extreme on the reference sweep` when only one extreme can be compared and it disagrees; `not comparable: …` when the gates were moved more than 5 km, or the reference has no echo at an extreme and the other agrees. A reference gate more than the NI (at least 3 m/s) from the median of its 8 neighbours (`outbound_around_ms`, `inbound_around_ms`), or with echo in fewer than 3 of them, is an outlier on its own sweep and is not compared: `not comparable: reference gate is an outlier on its own sweep (…)` when nothing else disagrees, no step lower (Kuopio 28 Jun 2009 14:55Z 0.3°: a lone −35.3 m/s gate on the 125 m sweep beside a divergent ΔV 14.9 and a convergent ΔV 14.3 m/s pair; +5.4 m/s among gates of −13.2 at the outbound extreme of the 8.4 m/s cyclonic pair). Opposite-sense pairs on one sweep within 6 km that share an extreme gate (within 2 gates) are likely one velocity maximum read as rotation both ways (Utö 10:00Z 2.0°: one −9.4 m/s gate of 8.6 dBZ is the inbound extreme of a 6.6 m/s cyclonic and a 5.9 m/s anticyclonic pair): both are flagged and rated moderate at most, unless one is clearly stronger, with a higher Vrot, a supporting couplet, and 1.5 times the other's Vrot or twice the support the other sense has within 6 km (KTLX 20:12Z 0.5°: the tornado's 41.9 m/s with 8 supporting couplets keeps its reliability beside an anticyclonic 31.4 m/s; 2.4° 35.6 m/s at 20:08Z is unaffected). With `min_dbz` below 20, a couplet in echo below 20 dBZ is flagged weak echo and rated moderate at most, not low; a pair that is both likely one jet and in such weak echo is low (the two caps stack once, and a flag names both). `strongest_moderate_or_higher` and the summary's strongest rotation of moderate or higher reliability take an unflagged pair when there is one (ranking by reliability puts it first among equals); a likely jet is picked only when nothing else qualifies, and then says so. `peak_per_time`'s `strongest` and `strongest_rotation` go by Vrot alone; when that is a likely jet, its `note` says so (these entries carry no flags). `preset: "waterspout"` sets what the call leaves out: radius 10 km, the sweeps up to 3° except the 125 m dual-PRF ones, Vrot ≥ 3 m/s, `min_dbz` 5, `max_separation_km` 2.5; the reply gives the settings and advises the fine LLSD kernel for AzShear images. Why: the parent circulation hangs in weak echo under a rain-free base (Utö 10:00Z: the jet's inbound gate is 8.6 dBZ, and `min_dbz` 20 dropped 42 of 157 candidates); 5 dBZ is the noise test's own floor, which still applies with RHOHV (Helsinki 24 Aug 2023: in gates of at least 5 dBZ and RHOHV 0.8 the supported rotation is Vrot 3–6 m/s at 1.4–2.6 km height); a non-supercell parent circulation is small, and 2.5 km is still 2–3 beam widths at FMI's usual ranges, so a resolved vortex fits and storm-scale shear does not; and the 125 m dual-PRF sweeps' unfolding errors are as large as that Vrot (Utö: the 0.4° 125 m sweep also read 44 dBZ of ships and sea clutter before the storm). On the Vihti waterspout case (24 Aug 2023) the 0.7° pair at 14:00Z (Vrot 5.2 m/s) rested on an inbound gate of 5.4 dBZ with RHOHV 0.17: with that gate left out, only a divergent pair of ΔV/2 3.1 m/s (radial shear) remains of ΔV/2 ≥ 3 m/s on the 0.7° sweep there. The 1.5° pair at 13:50Z (Vrot 6.6 m/s on an inbound gate of 6 dBZ, RHOHV 0.13) is now Vrot 4.3 m/s over 0.78 km with its −3.9 m/s inbound extreme in 21 dBZ (a −8.5 m/s noise gate of 6.0 dBZ, RHOHV 0.13, left out), rated low: under-sampled, at the echo edge, and the 2.0° sweep reads −4.6 m/s at the +4.7 m/s outbound extreme (disagrees, NI 7.6; gates moved 0.4 km with the VAD mean wind). Flags cover POOR dealiasing, low-confidence gates, 125 m dual-PRF noise, weak echo, range, beam width, under-sampling and isolated detections. Also marks couplets on a high-Nyquist low sweep. `group_by: "track"` links them into tracks over sweeps and volumes (see "Couplet tracks" below). |
| `vad_profile` | The VAD wind profile; `mean_wind`, the thickness-weighted mean of the levels 0–6 km above the radar with the layer it actually covers (`layer_bottom_km_agl`, `layer_top_km_agl`, `levels`, e.g. "VAD mean 0.2–2.0 km AGL (10 levels)"); bulk shear from the lowest level to 1, 3 and 6 km AGL with its real base (`base_km_agl`), all null with the reason when the lowest level is above 0.5 km AGL; and the storm motion used for SRV. The VAD mean is the default storm motion only when its levels reach 4 km AGL; otherwise SRV has no motion until one is given (`storm_motion_note` says how). `mean_wind_0_6_km` is deprecated: it is present only when the layer really runs from near the ground (≤ 0.5 km) to 4 km or more. With `image` it also returns the window's VAD panel as a PNG (`image`, inline and in the output folder): the hodograph of the volume with heights labelled and the storm motion, beside the time–height winds of the radar's loaded volumes, centred on the one asked for and marked (`time_height`: the window's `start`, `end` and `volumes`; a `note` when volumes not yet analysed leave it off centre). |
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
  A label goes beside its marker (within about 24 points), clear of the other labels and markers and nearer its
  own marker than any other; where no such spot exists, or the marker lies under the colour bar or a legend, the
  label is left out, not drawn far off, and `render_image` and `render_animation` name it in `notes`.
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
  `listed_as` (`best at this time`, `strongest rotation at this time`). On the trombi case the 13:40Z and 13:45Z
  cyclonic couplets (Vrot 6.0 and 6.6 m/s) rank below the 14:20Z shear over the window but are all listed. `top_overall`
  gives the window's `max_results` best (brief), and `per_time` every time step's candidate count. With
  `group_by: "none"` the result is the window's `max_results` best as before, with `peak_per_time`. At most 72
  couplets are listed (fewer per time beyond that, with a note; `per_time_listed` gives the number used).
- **Couplet tracks.** `group_by: "track"` links couplets of one sense (`sense`; default rotation, each sense apart)
  over the sweeps of each volume and over the window's volumes, and lists the `max_results` tracks with a couplet in
  the circle (`rank_by` reliability: then volumes, then max Vrot; `vrot`; `time`: start; `min_reliability` filters
  tracks). The rules, and why:
  - Within a volume, couplets on different sweeps are one feature when their midpoints lie within r₁ + r₂ + 1 km +
    half the height difference, r being half a couplet's separation up to 1.5 km; one per sweep, strongest first. A
    wide pair's midpoint is uncertain by about its half-width, and a vortex tilts: KTLX 20:03Z, the 4.1 km wide 2.4° pair
    lies 1.8 km from the 1.0 km wide 1.8° one.
  - A feature continues a track when it lies within 10 m/s × Δt (at least 1.5 km, at most 6 km; 3 km at 5 min) of
    where the track is expected: moved by the storm motion (when the analysis has one) or by the track's own
    least-squares motion (stationary before it has two volumes), whichever is nearer. Consecutive volumes link first;
    one missing volume is bridged, two end the track. Either motion alone fails: Moore's default storm motion (VAD mean,
    from 220° at 19.6 m/s) is 13 m/s off the tornado's own (towards 72° at 8.6 m/s), 3.4 km per volume, more than the
    gate; a vortex moving 15 m/s goes 4.5 km in 5 min, beyond the gate, so its first link needs a motion (a test).
    When the analysis has no storm motion (a VAD whose levels do not reach 4 km, too shallow to be the default), a
    track's first link that the stationary prediction misses is tried with the volume's VAD mean wind before giving
    up (`links_by_vad_mean_wind`; the summary says how many volumes had no storm motion). Not with a storm motion
    known, and not once the track has its own motion: tried for every link, it carried an anticyclonic track at Utö
    (no storm motion) from 10:05 to 10:15Z at 13 m/s, off its own 4 m/s, and rated it moderate.
  - Same sense only. Couplets capped as likely one jet (an extreme shared with an opposite-sense pair) and broad shear
    never link: they join a feature of their volume or stand alone, so a jet read as rotation both ways, volume after
    volume, makes no track.

  Per track: `start`, `end`, `duration_min`, `volumes`, `volumes_missing`; `path`, per volume: time, the mean position
  of the linking couplets, lowest and highest beam height, sweeps, the largest ΔV/2 with its separation, and
  `max_supported_ms`; `depth` (lowest and highest beam with their elevations, every elevation); `strongest` and
  `max_half_delta_v_supported_ms`; `separation_km` (min and max: the diameter range); `motion` (towards, speed,
  `rms_km` about the fitted line) beside `storm_motion` (the analysis' motion and its source);
  `members_by_reliability` and `members_flagged` (likely jet, echo edge, broad shear); `members` (id `time/sweep`,
  elevation, height, Vrot, separation, reliability, flags, `outside_circle`); and `show`, a `set_view_state` document
  for the strongest supported member: its volume's time, viewport A a PPI of its sweep and velocity quantity centred
  on it 10 km out (and its radar, in a multi-radar session), and its caliper as `settings.calipers` (volume, sweep,
  both gate centres, the quantity; it replaces the calipers set before). Each point snaps back to its gate, so the
  window measures the same pair: Moore, track 1, 20:16:43Z 0.9°: Vrot 48.2 m/s over 0.64 km in the track and in the
  window (a headless check; the fixture test does the same at 20:12Z 1.8°, 46.2 m/s). The caliper alone is drawn only
  where a viewport shows that volume, sweep and a velocity, hence the whole document. A member's own detail:
  `find_couplets` with its time as `start` and `end`, its `sweep`, near its position.

  Track reliability, with `reasons`: low for one volume, one elevation, fewer than 2 volumes with a supported member
  (moderate or higher, not likely a jet, at the echo edge or broad shear), or half the members likely a jet; higher
  with supported members in at least 3 volumes and two thirds of the track's, on 2 or more sweeps in at least 2
  volumes, and a path within 1.5 km RMS of a straight line; moderate otherwise. Flagged members lower a track by not
  counting. The search reads 12 km around the circle in this mode (the farthest link plus the 6 km continuity and
  jets read), so a track whose couplets all lie in two circles is the same in both.

  The cases:
  - KTLX, Moore, 20 May 2013 19:56–20:16Z, 30 km around 35.31 N 97.52 W, Vrot ≥ 15 m/s: the tornado is one cyclonic
    track of 5 volumes, 19:59–20:16Z with none missing, 0.61–1.71 km MSL on 0.5–2.4°, moving towards 72° at 8.6 m/s
    (0.6 km RMS; the damage path runs east-north-east), rated higher. Its largest Vrot per volume is 33.9, 41.2, 41.5,
    46.2 and 61.7 m/s; among supported members 25.6, 41.2, 35.6, 40.0 and 48.2. Of its 25 couplets 9 share an extreme with an anticyclonic pair
    (the tornado's own gradients): they count for nothing, and the supported ones are in all 5 volumes. Of the 29 other
    tracks 3 span two or more volumes, all low.
  - Vihti, 24 Aug 2023 13:45–14:05Z, `preset: "waterspout"` at 60.195 N 24.86 E: one cyclonic track, 13:55–14:05Z
    (3 volumes), 0.53–2.6 km on 0.3°, 1.5°, 2.0° and 3.0°, Vrot 3.0–4.8 m/s (3.0–3.7 among supported members),
    towards 55° at 3.2 m/s (storm motion towards 83° at 4.0 m/s), moderate: supported in 2 of the 3 volumes, 4 of its 7
    couplets at the echo edge. No cyclonic pair remains at 13:45Z, and the 13:50Z 1.5° pair (4.3 m/s) shares its
    outbound extreme with an anticyclonic one, so it does not link.
  - Kankaanpää, 16 Aug 2026 13:25–13:45Z, 25 km around 61.47 N 23.65 E, Vrot ≥ 5 m/s: one cyclonic track, 13:30–13:45Z
    with 13:35Z missing, 0.83–2.3 km on 0.3–1.5°, Vrot 5.0–6.6 m/s, towards 61° at 3.9 m/s, moderate (the 13:30Z pair is
    at the echo edge): the weak shear on the convergence line persists, which says nothing of a vortex below the beam.
  - Utö, 18 Jul 2017 09:55–10:15Z: with the preset at 59.78 N 21.37 E, 7 tracks, none of more than one volume, all low;
    over the report's 15 km circle at 59.83 N 21.38 E (Vrot ≥ 3 m/s, to 3.5°), 23 tracks, 3 of two or more volumes,
    all low. The 10:00Z 2.0° jet pairs (cyclonic 6.6, anticyclonic 5.9 m/s) link nothing: the cyclonic one sits in a
    09:55–10:00Z track with no supported member, the anticyclonic one in a one-volume track; both low.
- **ASHR and couplets.** ASHR is a least-squares plane fit (LLSD) over a kernel of about 2.5 km across and
  0.75 km along the beam, at least 3 rays and 3 gates, after a 3×3 median of the velocity. Beyond about 48 km
  (1° rays) the 3-ray minimum makes it wider; with 500 m gates it is 1.5 km long. The viewport title says
  "LLSD 2.3 × 1.5 km at 45 km" (at the view centre's range) and `probe` gives `llsd_kernel_km`. A couplet
  smaller than that reads as a fraction of its ΔV/separation. At the Vihti waterspout (24 Aug 2023 14:00Z,
  0.7°, 45 km) the caliper's pair in echo is ΔV 7.6 m/s over 1.0 km along the beam (a −3.4 m/s noise gate of 5.4
  dBZ, RHOHV 0.17, left out), and the +7.1 m/s outbound peak is 1–2 gates: within 1.5 km of it ASHR peaks at 0.9
  m/s/km with the standard kernel and 3.9 with the fine one (there the same 3 × 3 gates, without the median). Use
  `find_couplets` and the caliper for features of a few gates; ASHR shows larger rotation. The fine kernel (`velocity.shear_kernel:
  "fine"`, title "LLSD fine …") fits 1.0 × 0.5 km (still at least 3 rays and 3 gates) without the median: on a
  synthetic vortex 1.5 km across at 45 km it reads 63 % of the true peak shear on 1° rays and 500 m gates (standard
  38 %) and 100 % on 0.5° rays and 250 m gates (standard 49 %), at the cost of noisier shear.
- **Rotation tracks.** `content` `rotation_low` or `rotation_mid` shows a viewport's rotation track (chapter 6 of
  the manual): the largest LLSD ASHR at 0–2 or 3–6 km above the antenna, on a 1 km grid, over the radar's loaded
  volumes from the first to the time shown. Only gates in echo of 20 dBZ or more count, and within 10 km of the
  radar nothing is sampled. `settings.rotation_track` gives `layer` (`low`, `mid`) and `sense`: `cyclonic` (the
  default: the largest value) or `anticyclonic` (the most negative). A content name keeps the sense already
  shown. `get_view_state` adds `rotation_track` to that viewport:
  - `window`: `first`, `last`, `volumes`, `in_window`, `pending` (still being computed), `left_out` with reasons,
    and `not_dealiased` (volumes whose shear came from raw velocity).
  - `max`: `value` in m/s/km, its `time`, `lat`, `lon` and `range_km`; `this_volume_max` is the same for the
    shown volume alone.
  - `swaths`: the 8 strongest connected areas of 4 m/s/km or more (the colour scale's weak end), each with its
    `peak`, `peak_time`, `from` and `to` (the times of its earliest and latest points), `length_km` (the distance
    from its earliest to its latest point), `area_km2`, `lat` and `lon`. `swath_count` gives how many there are.

  `probe` gives `rotation_track` at the point, one entry for each rotation-track viewport: `layer`, `window`,
  `state` (`not sampled`, `sampled, no shear value`, `shear`, `outside the grid`, or the view's message while
  there is no track), and, for `shear`,
  `cyclonic` and `anticyclonic` (`value`, `time`) and `sampled_volumes`. `this_volume` gives the shown
  volume's own value. `run_command` takes `rotation_track` (**⌥⇧R**: 0–2 km → 3–6 km → back),
  `rotation_sense`, and `show_content` with `rotation_low` or `rotation_mid`. The colour range is fixed (`group`
  `rotation_track`, 4–16 m/s/km). `render_image` and `render_animation` wait for the tracks on screen, at most 2
  min. A swath is the trace of the volumes' maxima, not a damage path. A single bright point is often a
  dealiasing error, so check the volume it names as an ASHR and VRADDH PPI before reporting it.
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
  beam width (`"none"`: no echo there), and gets a `*` in the table and the time–height image. The per-value
  records come with `detail: "full"` (`edge.values`); by default `edge` gives their count, first and last times
  and the range of value − inner_value. The maximum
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
- **Stations on images.** `overlays.stations` shows FMI surface stations on the map views, as **⌥⇧S** does in
  the window: `{"on": true, "tolerance_minutes": 10}` (each station's latest observation at or before the
  viewport's time within ± minutes, 1–30; a later one only when nothing earlier is in range). A plot is a wind
  barb in m/s (Nordic: half 2.5, full 5, pennant 25), G gust m/s, T and Td °C, with the observation's age in
  grey (`−5 min`) when it is more than two minutes from the view's time; zoomed out, the stations are thinned. `render_image`, `render_animation` and
  `set_view_state` wait for the fetch, the credits then carry "Observations: FMI open data (CC BY 4.0)", and
  `get_view_state` reports the status, the legend and how many stations are left after thinning. `run_command
  toggle_stations` toggles it. `surface_obs` gives the full time series.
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
  It uses the same cache and the generic User-Agent `RadarView/0.2.1`. Nothing personal is sent.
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
- `swift test --filter CoupletTrackTests` covers couplet tracks: a tilted vortex moving over 5 volumes and 3 sweeps, a
  fast one that links only with a motion (the storm motion, or without one the VAD mean wind), a missing volume, two
  vortices whose paths cross, opposite-sense neighbours and a jet, the same tracks for any circle, and the Moore
  tornado on the three KTLX fixture volumes, whose `caliper` measures the same gates and Vrot again.
- `swift test --filter NearestStrokeTests` covers `column_history`'s nearest stroke: the nearest per volume within the
  window (half-open), no stroke, a time outside the loaded span, and a stroke beyond the loaded area's edge.
- `Scripts/mcp-smoke.py` runs two investigations end to end against FMI open data (`--case kuopio|trombi|all`).
  - Kuopio, 28 June 2009: radars, loading, cells and track, couplets, point products, a 2×2 image with
    reflectivity, velocity, 3D and a section, a loop with its contact sheet, then a two-radar composite.
  - Trombi, 16 August 2026 (fikan; docs/test-cases.md): `session_status` within 1 s during a long
    `open_event`, `column_history` at 61.365 N 23.41 E against the case study's table (convention, and the
    13:20Z lowest-beam value flagged edge-sensitive), a 2×2 of four elevations, VRADDH at ±8 m/s, observer
    annotations with the lightning overlay and its credit, `find_couplets` grouped by time (the 13:40Z and 13:45Z
    cyclonic couplets in full; 13:25Z broad shear, listed only with `broad_shear`), with `sense`/`rank_by`, and as tracks (the
    13:30–13:45Z cyclonic couplets one track, not rated higher), `sweep_data`, a 16:9 loop
    with one VRADDH colour range and a 4-column contact sheet, `local_wind_profile`, `list_cells` and `cell_track`
    (the 13:15Z new updraft at that point, and the cue on at most 3 of 5 cells), `lightning_summary` and
    `surface_obs`. It is skipped when the volumes are not cached and FMI cannot be reached.

  It saves the images and the JSON-RPC transcript, in `.build-mcp/mcp-smoke` by default. It needs a build
  first: `swift build -c release --scratch-path .build-mcp --product RadarView`.
