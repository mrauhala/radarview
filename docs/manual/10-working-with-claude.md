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
- **Loading takes time.** An event can take a minute or more, depending on the network and the cache.
  `open_event` estimates the memory of the whole load against the 4 GiB cap before it goes far.
  `session_status` answers within a second during a load, and calls that need only loaded volumes run as
  usual. A call that needs volumes still loading waits at most about 90 s, then returns saying what it waits
  for and when to call again; Claude can work with what is loaded meanwhile.
- **Panels as images.** `vad_profile` and `environment` (without a place) take `image: true` and return the
  VAD panel (hodograph and time–height winds) or the environment panel (skew-T and hodograph), as drawn in
  the window.
- **Couplets are checked gate by gate.** `find_couplets` gives each extreme gate's own reflectivity (TH where
  DBZH was removed), RHOHV, fold and confidence; a couplet built on a noise gate is rated low and supports no other,
  and on a low-Nyquist sweep it is compared with the volume's high-Nyquist sweep (`high_nyquist_check`): more than
  the Nyquist velocity apart at an extreme, it is rated a step lower.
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

- the evidence, each item with its reliability: a convergent signature of ΔV 15.4 m/s at 13:40 UTC at 0.87 km,
  dealiasing FAIR, rated low because its inbound extreme is a noise gate; weak cyclonic couplets of Vrot 6.3–7.6 m/s at
  13:30–13:35, rated low because they end at noise gates, and broad ones of 5.4–6.6 m/s at 13:25–13:45, rated
  moderate;
- what the radar cannot see: the lowest beam's centre is 0.8 km above sea level there, a landspout is far smaller than a
  1.2 km wide beam, and a volume comes every 5 minutes;
- a conclusion that matches the evidence: consistent with a convergence line and new updrafts, cannot confirm
  or rule out a vortex.

If an answer gives a single striking number without its reliability, ask for the reliability.

## Watching and taking over

In window mode every view change Claude makes is visible. You can change the view at any time with the keyboard
or mouse; Claude can read the new state with `get_view_state`. To stop Claude, cancel the
request in your Claude client or turn off **Allow Claude to Control This Window**.
