# 10. Working with Claude

> RadarView supports a specialist's judgement and is not a warning product.

RadarView has a built-in Model Context Protocol (MCP) server. With it, Claude (in Claude Code or Claude
Desktop) can find radars, load public data for an event, look at storms in every view, measure cells and
couplets, render images and loops, and write an assessment that states its uncertainty. You can watch it work
in your own window and take over at any point.

Claude uses the same commands as the keyboard. It cannot do anything in the viewer that you could not; it does
some things faster, and it has a few analysis tools that have no window yet (column history, couplet search,
local wind profile, lightning summary, station observations).

This chapter describes the connection and how to ask good questions. The full tool reference is
`docs/claude-integration.md` in the repository.

## Two ways to run it

| Mode | What Claude drives |
|---|---|
| Headless | a private, windowless viewer that renders offscreen; images go to the output folder |
| App window | the window you are looking at; Claude's view changes show live |

`RadarView --mcp` checks whether the app is listening. If it is, it attaches to the window; if not, it runs
headless. `--mcp --headless` and `--mcp --attach` force one mode; `--attach` fails with a readable message when
the app is not listening.

To let Claude control the window, choose **RadarView ▸ Allow Claude to Control This Window**. It is off by
default and the app remembers the setting. When Claude connects, the app shows "Claude connected: it can change
this window's view". Turning the item off closes Claude's sessions and stops their work.

The window mode talks over a Unix-domain socket, `~/Library/Application Support/RadarView/mcp.sock`. The socket
is readable only by your user account, every connection is checked to come from your account, and nothing
listens on a network port.

## Connecting Claude (your choice)

RadarView never edits Claude's configuration. If you want Claude to use RadarView, you add the server yourself.

**Claude Code.** You can register the server for your user with:

```sh
claude mcp add --transport stdio --scope user radarview -- /path/to/RadarView.app/Contents/MacOS/RadarView --mcp
```

Use `--scope project` instead to write it into a project's `.mcp.json`. Use an absolute path to your build.

**Claude Desktop.** Edit `claude_desktop_config.json` (Settings ▸ Developer ▸ Edit Config), add:

```json
{
  "mcpServers": {
    "radarview": {
      "command": "/path/to/RadarView.app/Contents/MacOS/RadarView",
      "args": ["--mcp"]
    }
  }
}
```

and restart Claude Desktop.

Options:

- `--output-dir DIR`: where images, loops and CSV files are written in headless mode. The default is
  `~/Pictures/RadarView`; the environment variable `RADARVIEW_MCP_OUTPUT_DIR` sets it too. When attached to the
  window, files go to the app's own output folder and `--output-dir` is ignored (with a warning in the log).
- `--socket PATH`: the socket to attach to.
- `RADARVIEW_MCP_SOCKET`: a different socket path, for both the app and `--mcp`, for example for a second app
  instance.

## The tools

| Group | Tools |
|---|---|
| Discovery | `list_sources`, `find_radars` (radars near a place, with the lowest beam height there), `list_volumes` |
| Session | `open_event` (1–4 radars, up to 12 h), `session_status`, `close_session`, `start_live`, `live_status`, `stop_live` |
| View | `get_view_state`, `set_view_state`, `go_to`, `set_time`, `run_command` |
| Images | `render_image`, `render_animation` |
| Analysis | `probe`, `vertical_profile`, `cross_section_data`, `list_cells`, `cell_track`, `find_couplets`, `vad_profile`, `sweep_summary`, `data_quality_notes`, `column_history`, `sweep_data`, `local_wind_profile`, `lightning_summary`, `surface_obs` |

Things to know:

- **All times are UTC.** Claude is told to convert local times and to say so.
- **`open_event` keeps at most 36 volumes per radar**, like the window, and thins a longer range evenly. It says
  so: "Thinned: fikan every 2nd volume (17 of 34); for every volume split the range into calls of at most 36
  volumes per radar." A smaller `max_volumes_per_radar` thins more.
- **Every image carries a caption band**: the radar, the full UTC date and time, the colour range of each
  viewport, whether low-confidence velocity gates are dimmed (when a viewport shows VRADDH or SRV), the data,
  lightning and map credits, and "not a warning product".
- **Measurements come from tools**, not from reading colours off an image. Thresholds are reported as values,
  not verdicts.
- **Boundaries in station data.** `surface_obs` finds wind-shift passages without a gust threshold (a held turn
  of 40° or more with a temperature or dew-point change) and fits the front they make: "wind shift
  12:30–15:20Z, from 347° at 2.8 m/s, 8 stations, moderate".
- **Loading takes time.** An event can take a minute or more, depending on the network and the cache.
  `open_event` estimates the memory of the whole load against the 4 GiB cap before it goes far, and above
  90 % of it says what a second radar would need and which `max_volumes_per_radar` leaves room for one. At the
  cap it stops loading; nothing loaded is dropped.
  `session_status` answers within a second during a load, and calls that need only loaded volumes run as
  usual. A call that needs volumes still loading waits at most about 90 s, then returns saying what it waits
  for and when to call again; Claude can work with what is loaded meanwhile.
- **Panels as images.** `vad_profile` and `environment` (without a place) take `image: true` and return the
  VAD panel (hodograph and time–height winds) or the environment panel (skew-T and hodograph), as drawn in
  the window.
- **Couplets are checked gate by gate.** `find_couplets` gives each extreme gate's own reflectivity (TH where
  DBZH was removed), RHOHV, fold and confidence. The extremes are picked among gates in echo: a stronger noise
  gate beside one (no echo, or low RHOHV in weak echo) is left out and named in the flags, and the pair, at the
  echo edge, is rated moderate at most. On a low-Nyquist sweep it is compared with the volume's high-Nyquist
  sweep (`high_nyquist_check`): more than the Nyquist velocity apart at an extreme, it is rated a step lower,
  unless the reference gate is an outlier on its own sweep.
- **A couplet is compact.** `find_couplets` pairs extremes at most max(3 km, 4 beam widths) apart, up to 8 km
  for mesocyclone shear (ΔV/separation ≥ 2.5 m/s per km), or `max_separation_km`; wider pairs are broad shear,
  listed with `broad_shear`. Any search circle that covers a couplet returns the same numbers. Two pairs of
  opposite sense on one extreme gate are flagged as one jet, not rotation, and rated moderate at most, unless one
  is clearly stronger: 1.5 times the Vrot, or twice the support of the other sense, and corroborated. The strongest
  couplet of moderate or higher reliability is never such a pair while an unflagged one qualifies.
- **Waterspouts and landspouts.** `find_couplets` with `preset: "waterspout"` searches 10 km around the point on
  the sweeps up to 3° except the 125 m dual-PRF ones (their unfolding errors are as large as the Vrot sought) for
  Vrot of 3 m/s or more in echo down to 5 dBZ (the noise test still applies), pairs at most 2.5 km apart; weak
  echo then caps a couplet at moderate rather than low, but a likely jet in weak echo is low (the two caps stack).
  For AzShear images, set the fine LLSD kernel.
- **Couplets as tracks.** `find_couplets` with `group_by: "track"` links couplets of one sense over the sweeps of a
  volume (midpoints within about their half-widths plus 1 km, more with height for tilt) and over volumes (within 10
  m/s × the time step, 3 km at 5 min, of where the storm motion or the track's own motion puts it, or, for a first
  link without a storm motion, the VAD mean wind; one missing volume is bridged). Pairs flagged as one jet never
  link. Each track gives its path, depth, Vrot per volume, size, fitted motion beside the storm motion, its members'
  reliabilities and a reliability of its own with reasons, and a view that shows its strongest couplet with the
  caliper in the window. On Moore (20 May 2013) the tornado is one track of 5 volumes, 0.6–1.7 km deep, moving
  towards 72° at 8.6 m/s, rated higher; at Utö (18 July 2017) the jet pairs make no track above low.
- **Two sweeps at one point.** `probe` with `difference` reads a second sweep or quantity at the same point and
  gives B − A with both gates' elevations, beam heights and scan times, as the probe panel does with
  **View ▸ Compare Sweeps** (chapter 3). It withholds the number, saying why and keeping both values, when the
  units differ, a gate has no value, the half-power beams do not overlap or touch, or the scans are more than
  5 min apart.
- **Images count against the client's tool-output limit.** `render_image` returns a copy at most 1280 px on its
  longer side by default (`inline_max_px`, up to 2000); the full-size file is in the output folder.
- **No web access.** The server only downloads radar, lightning and station data from the supported providers.
  Paste any news or eyewitness text into the conversation yourself.

## Asking Claude

A good request gives the place, the time with its time zone, and what you want to know:

> Was there large hail at Leppävirta on the afternoon of 28 June 2009? Use RadarView.

Claude then follows the server's instructions: convert the time to UTC; find the radars and check the archive;
load the event; check cells (core height, echo tops, VIL, POH and their trends) and couplets; render images and
a loop and look at them; read the data-quality notes; and write a cautious assessment.

The `investigate_report` prompt packages the same workflow. In Claude Code it appears as
`/mcp__radarview__investigate_report`, with the arguments `place`, `time`, an optional `phenomenon` and an
optional `report_text` (news or eyewitness text to compare with).

Things that help:

- Name the radar if you know which one should see the event best, or ask Claude to compare the candidates
  `find_radars` returns.
- Give an observer's position and bearings. Claude can draw them as annotations (chapter 8).
- Ask for the reliability of every number, and for what the radar cannot show (the lowest beam height at the
  place, the time between volumes).
- Ask Claude to check a striking result against the raw field, the adjacent sweeps and the next volume before
  it uses it.

## What a good answer looks like

From case (d) in chapter 11, a weak landspout near Tampere, an assessment should read like this:

- the evidence, each item with its reliability: convergent pairs of ΔV 10.0–11.8 m/s at 13:40–13:45 UTC at
  0.84–2.3 km, dealiasing FAIR, rated moderate; weak cyclonic couplets of Vrot 5.0–6.6 m/s at 13:30–13:45, rated
  moderate, none of 5 m/s or more at 13:35, and at 13:25 only broad shear (Vrot 6.0 m/s over 4.9 km);
- what the radar cannot see: the lowest beam's centre is 0.8 km above sea level there, a landspout is far smaller than a
  1.2 km wide beam, and a volume comes every 5 minutes;
- a conclusion that matches the evidence: consistent with a convergence line and new updrafts, cannot confirm
  or rule out a vortex.

If an answer gives a single striking number without its reliability, ask for the reliability.

## Watching and taking over

In window mode every view change Claude makes is visible. You can change the view at any time with the keyboard
or mouse; Claude can read the new state with `get_view_state`. To stop Claude, cancel the
request in your Claude client or turn off **Allow Claude to Control This Window**.
