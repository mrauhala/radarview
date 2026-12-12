# 2. Getting data

RadarView reads polar volumes: all sweeps of one radar scan, with every moment the provider publishes. It
can open local files, download from six public sources and from archives you configure yourself (custom
sources), open an "event" (a place and a UTC time range) in one step, and follow a radar live.

## Local files

| Format | What | How to open |
|---|---|---|
| ODIM HDF5 | `PVOL` and `SCAN` objects from any provider (FMI, DMI, SMHI, DWD, MeteoGate/OPERA and others) | File ▸ Open… (⌘O), File ▸ Open Recent, drag and drop, or paths on the command line |
| NEXRAD Level II | Archive II files (`KTLX20130520_200811_V06` with or without `.gz`, and older `…​.gz` names), real-time `.bz2` chunks, bzip2 records of Message 31 radials | File ▸ Open… (⌘O), drag and drop, or paths on the command line |
| IRIS RAW (Vaisala/Sigmet) | RAW product files of PPI tasks, 1-byte and 2-byte data types, from the 1990s on | File ▸ Open… (⌘O), drag and drop, or paths on the command line |

The Open dialog offers HDF5 files (`.h5`, `.hdf5`, `.hdf`, `.he5`), NEXRAD Level II files: by name
(`KTLX20130520_200356_V06`), by extension (`.ar2v`, `.gz`, `.bz2`), or, for a file without an extension, by its
first bytes, and IRIS RAW files named `.raw` (or `.RAW…`) or without an extension, by their first bytes.

DWD publishes one file per sweep and per moment. Open all files of one scan together and RadarView assembles
them into one volume.

The reader converts every provider's encoding to one form at load time, keeping the four pixel states apart:
a value, *undetect* (measured, no echo), *nodata* (not measured, or removed by the provider), and, for NEXRAD,
*range-folded*. Velocity, Nyquist velocity, PRF and gate geometry are kept per sweep. Nothing about a scan
strategy is assumed: FMI interleaves low-PRF and Doppler sweeps and scans some elevations twice; NEXRAD has
split cuts and mid-volume low-level rescans (SAILS/MRLE).

### IRIS RAW files

IRIS writes one file per task. A volume scanned as a hybrid task is several files with the same time stamp:
files named `<time>_<site>.<task>.raw`, where the tasks of one volume share a name and differ in a final letter
after an underscore (`<family>_A`, `<family>_B`, …). Open them together (select them all, or drop them at once)
and RadarView reads them as one volume, sweeps in scan order. Tasks that differ in range, gate length or PRF
keep their own geometry and Nyquist velocity per sweep, and two scans at the same elevation stay two sweeps.
Files named otherwise open one by one; a single file shows the sweeps it holds.

- Moments: total and corrected reflectivity, velocity (and IRIS's unfolded velocity, `VRADDH`), width, ZDR,
  KDP, ΦDP, ρHV, SQI, SNR, LDR, the vertical channel and the hydrometeor class, each in its 1-byte or 2-byte
  form (the 2-byte one when a file has both). Other data types are listed in the sweep's attributes and left out.
- The Nyquist velocity comes from the wavelength and PRF, multiplied for dual-PRF tasks (2:3, 3:4, 4:5).
- Times not recorded as UTC are converted with the radar's recorded time zone.
- RHI files are refused with "RHI scan: not supported".
- A file cut short keeps its complete sweeps; the volume's attributes say how many bytes and sweeps are missing.

## Public sources

| Source | Id | Radars | What is kept | Cadence and delay |
|---|---|---|---|---|
| FMI (Finland) | `fmi` | Finnish radars | Archive from 2007 (not every radar from the start) | a volume every 5 min, listed about 6 min after its time |
| DMI (Denmark) | `dmi` | 5 radars | Last 180 days (rolling) | a volume every 5 min (240 km and 120 km scans alternate), 8–13 min after its time |
| SMHI (Sweden) | `smhi` | 12 radars | Last 24 hours only (rolling) | a volume every 5 min, listed 5–15 min after its time |
| DWD (Germany) | `dwd` | 17 radars | Last 48 hours only (rolling) | one file per sweep and moment, 15–80 s after the sweep |
| MeteoGate (EUMETNET OPERA) | `meteogate` | radars of about 22 countries | Last ~2 days (rolling), older single-site data in monthly archives from January 2026 | sweeps 1–2 min after they are scanned (FR up to 30 min) |
| NOAA NEXRAD (United States) | `nexrad` | WSR-88D (and TDWR) | Archive from June 1991 (most radars from the mid-1990s, TDWR later; gaps) | a volume every 4–10 min, listed when it ends; live sweeps from real-time chunks |

The retention and delay texts above are the ones the app shows. When a requested range is older than a source
keeps, the app says so before it asks the server. For example, SMHI keeps only the last 24 hours, so an SMHI
event from last week is refused with the reason.

Downloads go to `~/Library/Caches/RadarView/volumes/<source>/<site>/<file name>`, for example
`~/Library/Caches/RadarView/volumes/fmi/fikan/202608161330_fikan_PVOL.h5`. The cache holds at most 20 GiB and
drops the least recently used files first. A download is written to a hidden part file and renamed only when
complete, so a half-downloaded file is never read. Lightning data has its own cache under
`~/Library/Caches/RadarView/lightning/`.

## Custom sources

Your own archives can be sources too: an S3-compatible object store, an SFTP server, or a folder on this Mac or a
mounted volume. A custom source appears wherever the public ones do: in the source browser, in **File ▸ Open
Event…** and `--open-event` by its id, in saved events, in `--fetch`, and in Claude's tools (`list_sources` marks it
`"custom": true`). Its files are read by content, so they may be ODIM HDF5, NEXRAD Level II or any other format
RadarView opens.

Manage them in **RadarView ▸ Settings…** (⌘,) ▸ Sources: add, edit, duplicate and remove sources, and **Test** one:
it lists one UTC day (with the settings as typed, saved or not) and reports the radars it found, the files and
volumes of one radar, their time span and the listing time, or the error. **Reload** reads the file again.

### The configuration file

The sources live in `~/Library/Application Support/RadarView/sources.json` (the environment variable
`RADARVIEW_SOURCES_FILE` names another file, for the command line or tests). The app reloads it a few seconds after it
changes. Every value is checked: an unknown key, a wrong type or a bad value is reported with the source and the key
(`sources[1] ("archive"): "port" must be 1–65535`), and that source is left out while the others load.

```json
{
  "version": 1,
  "sources": [
    {
      "id": "archive",
      "name": "Our radar archive",
      "attribution": "Example Weather Service",
      "kind": "s3",
      "endpoint": "https://objects.example.org",
      "bucket": "radar-{yyyy}",
      "credential": "archive-key",
      "directory": "{yyyy}/{MM}/{dd}/{site}/",
      "file": "{yyyy}{MM}{dd}{HH}{mm}_{site}.h5",
      "earliest": "2015-01-01",
      "cadenceMinutes": 5,
      "sites": [{ "code": "abc", "name": "Example", "lat": 60.1, "lon": 24.9, "height": 50 }]
    },
    {
      "id": "raw",
      "name": "IRIS raw files",
      "kind": "sftp",
      "host": "archive.example.org",
      "directory": "/data/radar/{yyyy}/{MM}/{dd}/{site:upper}/",
      "file": "{yyyy}{MM}{dd}{HH}{mm}_{site:upper}.{task}.raw",
      "group": "family"
    }
  ]
}
```

| Key | Meaning |
|---|---|
| `id` | 2–32 characters `a-z 0-9 - _`, starting with a letter; not the id of a public source. Used in events and on the command line. |
| `name`, `shortName`, `attribution` | Shown in the browser, titles and credits. |
| `kind` | `s3`, `sftp` or `directory`. |
| `endpoint`, `bucket`, `addressing`, `region` | S3: the endpoint URL (https; http only for `localhost`), the bucket (may contain `{yyyy}`), `path` (default) or `virtual` addressing, the signing region (default `us-east-1`). |
| `credential`, `environmentCredentials` | S3: the name of a key stored in the Keychain (none: anonymous); `true` to use `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` (and `AWS_SESSION_TOKEN`) when they are set. |
| `host`, `user`, `port` | SFTP: a host name or an alias of `~/.ssh/config`; user and port are optional (the ssh configuration applies). |
| `root` | Directory: the folder that `directory` is relative to. |
| `directory` | Where one day's files are (relative to the bucket, the SFTP login directory or `root`, or absolute for SFTP). One listing per day, or per day and radar when it contains the site. |
| `file` | The file name, with the time and (unless `directory` has it) the site, and any literal text around them: `{yyyy}{MM}{dd}{HH}{mm}_vol_STATION={site}_SCAN={task}.h5` reads `201607011200_vol_STATION=abc_SCAN=LOW-A.h5`. |
| `group` | `none` (default: one file is one volume), `time` (the files of one radar and time) or `family` (the same time and task family: `LOW_A` … `LOW_M` are one volume, `SCAN_A`, `SCAN_B`, `SCAN_C` another). The member letter follows `_` or `-` (`LOW-A`), unless `familySeparator` names one of `.` `_` `-`. A volume of several files (sweeps or tasks) is read as one: its sweeps are merged in scan order. |
| `siteID` | Optional: the id a radar gets (in its volumes, the site list, events and the cache), made from its code with `{site}`, `{site:lower}` or `{site:upper}` and up to 16 lower-case letters, digits or `-`; the result is in lower case. `"xy{site:lower}"` gives the radar the archive calls `ABC` the id `xyabc`, so a radar that one archive names by a code and another by a network id is one radar in RadarView; an IRIS RAW volume of the source takes this id too (its own IRIS name is kept). Paths and file names still use the code. Default: the code in lower case. Events and the Test button accept the id or the code. |
| `sites` | Optional table of `code`, `name`, `lat`, `lon`, `height`. Without it, RadarView lists the last few days to find the radars and adds every radar a listing has shown (remembered between sessions); their positions come from the files when they are opened. |
| `earliest`, `latest`, `keepDays`, `cadenceMinutes` | The archive's span (`YYYY-MM-DD`) or a rolling depth in days, and the volume interval: used for the retention text and to refuse ranges outside them. |

Placeholders in `bucket`, `directory` and `file` (times are UTC):

| Placeholder | Meaning |
|---|---|
| `{yyyy}` `{MM}` `{dd}` `{HH}` `{mm}` `{ss}` | Year, month, day, hour, minute, second, zero-padded |
| `{site}` `{site:upper}` `{site:lower}` | The site code as written in the table (or as found), in upper case, in lower case |
| `{task}` | A scan task name (letters, digits, `_` and `-`), used by `group: family` |
| `{any}` | Any text that is not used (a product or a version number) |

Two variable-width placeholders (`{site}`, `{task}`, `{any}`) may not follow each other directly; a literal between
them tells where one ends.

### Credentials

S3 keys are never in `sources.json`: it names a credential, and Settings ▸ Sources stores its access key and secret in
your login Keychain (a generic password of RadarView, service `net.radarview.s3`). Requests are signed with AWS
Signature Version 4 and go only to the configured endpoint; a redirect of a signed request is not followed, so the
signature never reaches another host. A source without a key reads anonymously; when the store refuses, the message
says so ("access denied: this source needs credentials: enter the access key and secret of "archive-key" in Settings
▸ Sources"). Keys are not written to logs, error messages, saved events or Claude's results.

SFTP uses the system's OpenSSH (`/usr/bin/sftp`) in batch mode with your `~/.ssh/config`, ssh-agent and
`known_hosts`. RadarView never asks for or stores a password or key and never turns off host-key checking: connect
once with `ssh` in Terminal so the host is known and your key is loaded. One connection is kept open for a minute
(an OpenSSH control master in a private temporary folder) so that listings and downloads do not log in each time;
sources on the same server (several trees of one archive) share it. It is closed when the app or command ends. When ssh fails, its own message is shown with a hint (for example
"Host key verification failed … connect once with ssh in Terminal").

### Limits

- Listings are per UTC day: a range lists each day once (at most 62 days at a time). A folder that holds every
  radar's files (`directory` without the site) is listed once per day for all of them, never per radar. Listings
  of days before yesterday are kept for the session and, for S3 and SFTP sources, on disk under
  `~/Library/Caches/RadarView/listings/`; today's and yesterday's are reused for a minute.
- A day, a folder or a radar that is not in the archive lists as empty, not as an error: patchy archives are normal.
  Entries that do not match the templates (other files, sub-folders) are ignored.
- Downloads are cached like the public sources' under `~/Library/Caches/RadarView/volumes/<id>/<site>/`. Files
  of a directory source are read in place and not copied.
- Live mode is not available for custom sources (**Go Live** says so); load the latest volumes instead.
- When no source is named (an event by place, or by a radar id of any source), only custom sources with a `sites`
  table are searched, after the public ones. Name the source (`raw,ABC,2020-07-01T00:00Z,01:00`) to use one without
  a table; a radar it does not list in recent days is then taken by its code as written.
- A listed name is used only when it matches the `file` template; `.`, `..` and names with `/` are ignored, and a
  downloaded file is read like any other untrusted file.

## The source browser

**File ▸ Radar Sources…** (⌘B) opens the source browser. (No screenshot: it is a window that the offscreen
renderer does not draw.) It has:

- a **Source** picker;
- a radar search field ("Search radars, countries") and a map of the source's radars;
- a **Time** choice: **Latest** (the newest 12 volumes) or **UTC range**. A range is checked against what the
  source keeps;
- for DWD, a **Moments** picker and a **Product** picker: "Volume scan (10 sweeps)" or "Precipitation scan
  (terrain-following)";
- the list of volumes, newest first, with their cache and load state (a green check mark means loaded). A
  range listing shows at most 600 rows;
- **Load All N** or **Load N Selected**; a context menu on a selection also loads it;
- an **Event** field ("source,site or place,start,end (UTC)") with **Use Selection** to fill it from the
  selected rows;
- **Go Live** to start live mode on the chosen radar.

**File ▸ Load Latest** (⌘L) and **File ▸ Load Last Hour** (⇧⌘L) load from the source and radar you used last.
**File ▸ Cancel Loading** (⌘.) stops every load in flight; partial downloads are discarded.

## Open an event

An event is a place or radar and a UTC time range. **File ▸ Open Event…** (⌘E) asks for one line:

```
source,site or place,start,end
```

- **source**: one of the ids above, or `any` (the nearest radar of any source, national services first). A source
  can carry options: `dwd:basic+precip`, `dmi:fullrange`.
- **site or place**: a radar id (`fiuta`, `ktlx`), a place name (`Oulu`, `Moore, OK`), several radars joined
  with `+` (`fiuta+finur`), or every radar of the source within a distance (`Oulu~250km`).
- **start, end**: `2021-06-21T11:30Z`, `202106211130`, a time alone for the same day (`11:50`), or a relative
  time (`now-2h`).

Examples:

| Event line | Loads |
|---|---|
| `fmi,Oulu,2021-06-21T11:30Z,11:50` | the radar nearest Oulu (Utajärvi, 48 km away), 5 volumes |
| `fmi,fiuta+finur,2021-06-22T13:30Z,14:30` | Utajärvi and Nurmes together, for a composite |
| `fmi,fikan,2026-08-16T13:00Z,14:30` | Kankaanpää, 19 volumes |
| `nexrad,ktlx,2013-05-20T19:30Z,20:30` | Twin Lakes, Oklahoma |
| `any,Tampere,now-1h,now` | the last hour from the nearest radar of any source |

Place names come from a built-in gazetteer: the radars, larger places worldwide (Natural Earth), towns in North
America and Europe (GeoNames) and, in Finland, the National Land Survey's map names down to hamlets and lakes
(with Swedish and Sámi spellings). A place more than 250 km from every radar of the source is "not covered".
A shared name (York, Perth, Toledo) is resolved by radar coverage; add a region or country (`Moore, OK`) when it
matters.

The viewer keeps at most 36 volumes per radar. A longer range is thinned evenly, keeping the newest volume, and
the status line says so ("37 volumes in the range; loading every 2nd (19)").

![An event opened from a place name](img/02-open-event-oulu.png)

*Figure 2.1. `fmi,Oulu,2021-06-21T11:30Z,11:50`: the app picked Utajärvi (48 km from Oulu) and loaded five
volumes. The view shows the last one, 11:50 UTC. Note the data credit added to the credit line ("Finnish
Meteorological Institute open data, CC BY 4.0"). Rendered with `--open-event`, the same planner the dialog uses.*

## Saved events

**File ▸ Save Event As…** (⇧⌘S) keeps what is loaded under a name, so the same case opens again later in the
same view. It saves:

- **the data:** each radar with its source (and source options such as `dmi:fullrange`) and the time span of the
  loaded volumes, from the first to the last;
- **local files:** their full paths, for volumes opened from disk. Such an event is marked "local files" in
  the lists;
- **the view:** everything set in the view. The layout or protocol and the links; each viewport's content with
  all its settings (the section line, heights, automatic height and slab; CAPPI, MAX, echo top, VIL and hail map
  settings; the 3D region, camera, floor, ceiling, clip plane and opacity window), its radar or the composite,
  quantity, sweep, map camera and time; the cursor, colour ranges, annotations and overlays (lightning with its
  window, station observations, place names, palettes); velocity and analysis settings (dealiasing, the LLSD
  kernel, cells, calipers, panels); composite options; the freezing level; and the storm motion with its name.
  This is the view document Claude reads and sets (chapter 10).

The dialog suggests a name such as `Kuopio 2009-06-28 14:30–15:00` (the first radar, `+ Nurmes` or `+ 2
radars` for more, and the span in UTC), and takes an optional note. A name that is already saved asks before it
replaces that event. Names are at most 120 characters, without control characters; case does not matter, so
`kuopio case` and `Kuopio Case` are one event.

**File ▸ Saved Events** lists the saved events, newest first (the 12 newest; **Manage Saved Events…** shows all).
The **Open Event** dialog (⌘E) has them too, in the menu below the event line. Opening one stops live mode,
clears what is loaded and loads the event the same way as **Open Event**: the same check of what the source
still keeps, at most 36 volumes per radar, the same messages. When the data is in, the saved view is applied
(if it shows a derived quantity such as dealiased velocity, after that analysis, waiting at most 2 minutes). A
part of the view that no longer fits (a sweep the radar no longer scans, a radar that did not load) is left out
and the status line says so.

If files of a local event are gone, the event opens with the rest and the status line names the missing ones:
"2 of 13 files are gone: 202106221400_fiuta_PVOL.h5, …". If none is left, nothing changes.

Not kept in the view: whether the loop is playing (its length is kept), a held loupe or a drag in progress, the
last entries of the observer dialog (the lines it drew are annotations and are kept), the window size (a map
keeps its visible extent, not its scale), and the environment choices in Settings (sources, soundings).
Lightning, station observations and the model environment are fetched again; with isotherms on, the status line
says when the environment has to be loaded first. Calipers on volumes that did not load are kept but not drawn.

### Manage Saved Events

**File ▸ Saved Events ▸ Manage Saved Events…** opens a window with every saved event: its name, data (source and
radars, or the number of local files), span and saved date, and for local events the paths, with the missing
ones marked. With an event selected:

- **Open**, **Duplicate** (as "Name copy"), **Export…** (writes the event's file anywhere, to use on another Mac);
- **Rename…**: a name that is already saved asks before it replaces that event;
- **Delete…** asks first. The cached downloads and the local files stay;
- **Note**: free text; **Save Note** keeps it.

**Import…** (also in the **Saved Events** menu) adds an exported event file. If an event of that name exists, you
choose **Keep Both** (the import gets a new name), **Replace…** (asks once more) or **Cancel**. Importing loads
nothing and fetches nothing; only opening the event does.

### Where they are kept

Each saved event is one JSON file in `~/Library/Application Support/RadarView/Events/`, named after the event
(characters that cannot be in a file name are replaced). **Show Folder in Finder** in the manager opens the
folder. A saved event holds only the name and note you typed, the source and radar ids, times, the view and, for
local files, their paths. RadarView never sends it anywhere.

```json
{
  "data" : {
    "end" : "2009-06-28T15:30:00Z",
    "kind" : "public data",
    "radars" : [
      {
        "sites" : [
          "fikuo"
        ],
        "source" : "fmi"
      }
    ],
    "start" : "2009-06-28T14:30:00Z"
  },
  "format" : "radarview-saved-event",
  "name" : "Kuopio 2009-06-28 14:30–15:30",
  "note" : "Large hail reported at Leppävirta.",
  "saved" : "2026-12-10T09:41:00Z",
  "version" : 1,
  "view" : {
    "protocol" : 2,
    "time" : "2009-06-28T14:45:00Z",
    "viewports" : [
      {
        "camera" : {
          "lat" : 63.35,
          "lon" : 27.3,
          "range_km" : 35
        },
        "content" : "ppi",
        "elevation" : 0.3,
        "index" : 0,
        "quantity" : "DBZH",
        "sweep" : 0
      }
    ]
  },
  "writer" : "RadarView 0.2.1"
}
```

*The view is shortened here; a saved view lists every viewport and the other settings.*

The files are checked when they are read, as anything from outside would be. A file that is not a saved event,
is larger than 1 MB, or has a field out of range is skipped, and **Manage Saved Events…** lists it with the reason
(so does `--list-saved`). A file from a newer RadarView (a higher `version`) is refused with "Saved by a newer
RadarView … Update RadarView to open it." Fields this version does not know are kept when the event is rewritten. Times are UTC, and a span is
at most 31 days.

From the command line, `RadarView --list-saved` prints the saved events and `RadarView --open-saved "NAME"` opens
the window with one (chapter 12). Claude can open a saved event of public data, list them and save one, but not
replace one unless asked, and not delete one (chapter 10).

## Live mode

**Time ▸ Live Mode** (⌥⌘L) follows the radar on screen as sweeps arrive. (No screenshot: live mode needs the
network and a running window.)

- **FMI radars:** MeteoGate sweeps (TH, DBZH and VRADH, 1–2 min after each sweep), then FMI's full volume with
  dual-pol about 6 min after its nominal time. The full volume replaces the sweeps in the timeline.
- **DWD:** the volume scan sweep by sweep and, if you ask for it, the terrain-following precipitation scan.
- **SMHI and DMI:** polling at the providers' fair-use cadence.
- **Other MeteoGate radars:** MQTT announcements.
- **NEXRAD:** the real-time chunk bucket; sweeps appear as they complete, then the volume.

The current volume is a *virtual volume*: the newest sweep at each elevation, each with its own age. Sweeps
that arrived without dual-pol moments are marked "dual-pol pending" until the full volume adds them.

The **live panel** (⌥⌘P) lists the feeds, each sweep slot with "Sweep hh:mm:ss, received hh:mm:ss", and its
age. Settings in the panel: how many completed volumes to keep in the timeline ("Keep N volumes"), when a sweep
counts as stale ("Stale after N min"), and for DWD the precipitation scan.

If you step back in time, live mode pauses ("Paused: you stepped back (⇧→ returns)"). **⇧→** (Time ▸ Return to
Live) follows the newest sweeps again. A badge in the title strip gives the data age, for example `age 19 h 4
min` when you look at old data.

## Terrain-following precipitation scans

DWD's precipitation scan is one sweep whose elevation follows the terrain: 0.8° nominal, varying with azimuth.
RadarView draws it with each ray's own elevation. Beam heights in the probe, sections and 3D use the
elevation of each ray, and the probe adds the elevation at the pointer ("· 0.74° here (terrain-following)").
Because no single height belongs to a range ring on such a sweep, its rings show range only. The title strip
says `terrain-following`.

## Environment: model profiles and soundings

For each radar and the times you have loaded, RadarView can fetch the **environment**: a model profile at the
radar, interpolated to every volume time, and the nearest radiosonde soundings beside it. It feeds the
freezing level for POH (chapter 6), the model storm motions for SRV, an optional first guess for dealiasing,
the isotherm overlays and the environment panel (**⇧E**; chapter 6 shows both, in
[Figures 6.10 and 6.11](06-analysis-tools.md#environment-panel-and-isotherms)).

**Which model.** The source is chosen by what covers the place and time, and the reason is shown:

| Source | Covers | Resolution | Typical download |
|---|---|---|---|
| FMI MEPS | the Nordic MEPS domain, the current forecast run only (from a few hours ago to about two days ahead) | 2.5 km | small (two requests per hour) |
| Open-Meteo | pressure levels from 23 March 2021 (GFS, ECMWF IFS from February 2024), recent days and forecasts | 0.25° | about 0.3 MB per day |
| ERA5 (Google ARCO-ERA5) | worldwide, 1940 to about 6 days ago (ERA5T, preliminary, for the last months) | 0.25° (about 31 km) | about 55 MB and 25 s per hour, once |

MEPS is preferred for live Nordic data, Open-Meteo for the last days, ERA5 for case studies. The panel lists
every source with why it was or was not used, for example "ERA5: only source for 2009-06-28 15Z (FMI keeps only
the current MEPS runs …; Open-Meteo has no pressure levels before 2021-03-23)". ERA5 also gives the 0, −10 and
−20 °C heights over the radar's area, so isotherms slope in sections and each cell takes the freezing level at
its own position.

**Soundings.** The nearest soundings within 300 km and ±6 hours (at most three) come from FMI open data in
Finland and from IGRA v2 (NOAA NCEI) elsewhere. They are shown beside the model with the differences and are
never blended into it. IGRA is fetched per station: the first fetch downloads the station's archive (30–80 MB,
for example 82 MB for Norman, Oklahoma); after that the months used are kept in the cache. Only the nearest
station whose archive is not cached is fetched, and only when no nearer station is cheap (an FMI sounding or a
cached one); the others are listed as "left out: its IGRA archive is not cached".

**When it is fetched.** Analysis ▸ Environment ▸ Fetch Policy:

- **Ask Once per Case** (default). Cached data and cheap sources (MEPS, Open-Meteo, FMI soundings) are fetched
  at once. A costly fetch (uncached ERA5 hours, an IGRA archive) is offered in a bar at the bottom of the map
  with its cost, for example "Fetch environment for Kuopio: ERA5, about 55 MB, ~13–45 s (1 hour of ERA5 0.25°
  not cached) + soundings: 31 MB IGRA archive of Jyvaskyla Airport". **Fetch** (or **⌥⇧E**) fetches it; **Not
  Now** dismisses it. A case is one radar and one UTC day: you are asked once. When the model is cheap and only
  the sounding is costly, the model is fetched and the sounding is offered.
- **Always**: everything is fetched without asking.
- **Only When Asked**: nothing is fetched until you press **⌥⇧E** (Analysis ▸ Environment ▸ Fetch Environment).
  The menu item shows the cost.

Fetches run in the background and never block the window; the panel shows the progress and has a **Cancel**
button. Analysis ▸ Environment ▸ Sources switches each provider on or off, **Nearest Soundings** switches the
soundings off, and **Freezing Level from the Nearest Sounding** makes the sounding the freezing level instead
of the model. These settings, the policy and the sounding search are kept between sessions. Downloaded data is
kept in `~/Library/Caches/RadarView/environment/`.

**Offline.** A failed fetch says so ("Environment fetch failed: offline or unreachable …; a value you enter still
works"). A freezing level you enter (**⌥⇧Z**) and a storm motion you enter (**⌥M**) work without the
network.

**Reading its reliability.** Every value carries a reliability (higher, moderate, low) and a typical error. A
model column describes a grid box (31 km for ERA5), not a storm's inflow: the freezing level next to a storm can
differ from the model by a few hundred metres. CAPE and CIN are marked fragile; the wet-bulb zero is low
reliability. On the command line, `--environment` fetches the environment before the analysis (chapter 12).
