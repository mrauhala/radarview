# 8. Overlays

Overlays put the radar data in its geographic and observational context: the map, place names, range rings, an
observer's lines of sight, lightning and surface station observations.

> RadarView supports a specialist's judgement and is not a warning product.

## Map and projection

Plan views use an azimuthal equidistant projection centred on the view. Distances and bearings from the view
centre are true, and there is none of Web Mercator's stretching at high latitudes.

The basemap is drawn on the GPU in the same pass as the data:

- coastlines, lakes, rivers and borders from Natural Earth;
- finer Nordic lines from OpenStreetMap (ODbL) and Overture Maps;
- place names from Natural Earth worldwide, GeoNames (CC BY 4.0) towns in North America and Europe, and, in
  Finland, the National Land Survey's map names by map scale (Nimistö © Maanmittauslaitos, CC BY 4.0, a
  bundled snapshot; the app never calls their service).

**⌥P** cycles the place names: normal → dense (villages appear sooner as you zoom in) → off. Water names are
centred on their feature, in blue; places have a dot. Labels never overlap each other, the colour bar, ring
labels or the map's own marks (cells, calipers, the observer). When the view is crowded, less important names
give way first.

The credit line at the bottom of every view and exported image names the map sources and, for downloaded data,
the data source.

## Range rings

**R** turns the range rings on and off. On a PPI each ring label gives the slant range and the beam-centre height
of the shown sweep above sea level: `60 km · 0.6 km`. The ring spacing adapts to the zoom. On a CAPPI or MAX the
rings give ground range only. On a terrain-following sweep they give range only, because the beam height
varies with azimuth. A composite has no rings.

## Observer: lines of sight and distance rings

An eyewitness report, a photograph or a storm-chaser's position often comes with a bearing ("the funnel was to the
south-west"). The observer overlay draws those bearings on the radar data.

1. Point at the observer's position (or pin the cursor there).
2. Press **⌥O** (View ▸ Observer at the Cursor…).
3. Fill in a name, the bearings in degrees from north (`215 229 248`), the ray length in km, and the rings in km
   (`10 20 30`).

The rays and rings are drawn on every map view, and in exported images, until you clear them with **⌥⇧O**
(View ▸ Clear Map Annotations). From the command line use `--observer lat,lon,name --observer-rays
215,229,248:50 --observer-rings 10,20,30`.

![Observer rays and rings over velocity](img/11d-velocity-observer.png)

*Figure 8.1. An observer at Tahmela, Tampere (61.497 N, 23.725 E), with lines of sight at 215°, 229° and 248°
and rings at 10, 20 and 30 km, over Kankaanpää radar velocity at 13:30 UTC on 16 August 2026. The 229° ray
crosses the area of interest of chapter 11's case (d) at about 20–25 km.*

## Lightning

**⌥L** (View ▸ Lightning ▸ Show Lightning (FMI)) draws lightning strokes around each view's data time:

- **×** a ground stroke, **+** a cloud stroke;
- the time window is ± half the interval between the loaded volumes by default (±2.5 min for a 5-minute
  cadence, so each stroke appears in exactly one frame). **View ▸ Lightning ▸ Time Window…** sets it in minutes
  (up to 60);
- **View ▸ Lightning ▸ Colour by Age** colours strokes from dark red (oldest in the window) to white (newest);
  without it every stroke is white;
- a legend in the lower right counts the strokes: `Lightning ±2.5 min: 11 × ground, 90 + cloud`. Where the colour bar
  reaches the corner the legend sits left of it. On a small map (narrower than 560 points, such as a 2 × 2 layout in
  a window under about 1150 points wide), or when the full legend would not fit on one line, it is shortened to
  `Lightning ±2.5 min: 11 ×, 90 +` and then to `Lightning ±2.5 min`. A legend never covers more than 6 % of its
  map; when even the shortest form would, it is left out, and the status bar still gives it.

![Lightning over reflectivity](img/08-lightning.png)

*Figure 8.2. Kankaanpää 0.3° at 13:40 UTC on 16 August 2026, with FMI lightning within ±2.5 min, coloured by age.
Most strokes are in the line from Suodenniemi to Lempäälä; the legend counts 11 ground and 90 cloud strokes.
The credit line starts with "Lightning: FMI open data (CC BY 4.0)".*

The data are FMI's open lightning observations (the NORDLIS network of FMI's sensors and Nordic and Baltic
partners):

- strokes come back for about 50–72° N, 5° W–42° E; detection is best over Finland and its surroundings;
- the archive goes back to at least July 1998, with ground strokes only until about 2005;
- downloads are cached under `~/Library/Caches/RadarView/lightning/fmi/`;
- outside the coverage nothing is drawn, and the view says "No lightning coverage". There is no lightning for
  US radars.

Location accuracy is a few hundred metres to several kilometres per stroke, so do not read single strokes
against single gates.

## Station observations

**⌥⇧S** (View ▸ Station Observations (FMI)) plots FMI's surface weather stations at each view's data time, in the
usual station-model layout:

- a small circle at the station, and a **wind barb** pointing into the wind (the direction it blows from), in
  m/s by the Nordic convention, so that the barb and the gust share a unit: a half barb 2.5 m/s, a full barb
  5 m/s, a filled pennant 25 m/s, rounded to the nearest 2.5 m/s; a bare staff is 0.5–1.2 m/s, and a second
  circle means calm (below 0.5 m/s). The barbs are on the low-pressure side of the staff;
- **temperature** (red, upper left) and **dew point** (green, lower left) in whole °C;
- **G** and the **gust** in m/s (yellow, upper right): the highest gust of the 10 minutes before the observation;
- the **precipitation intensity** in mm/h (blue, lower right), only where it is raining (0.05 mm/h or more; few
  stations measure it);
- when the barb would cross a number, the number moves to a free place beside the station, so read the colours
  rather than the positions.

Each station shows its observation as it stood at the view's time: the latest one at or before that time within
±10 min (the tolerance), preferring of those the one with the most values. So at 13:45:01 a station shows its
13:40 or 13:45 values, never 13:50. Only when a station has nothing earlier within the tolerance is a later
observation used. When the observation is more than two minutes from the view's time, its age is written in grey
under or above the station: `−5 min` (observed 5 minutes before the view's time), or `+5 min` for a later one.
Stations without an observation within the tolerance are left out. When the view is
zoomed out the stations are thinned so that no two plots are closer than 52 points: stations reporting wind are
kept before the others, so the same ones stay as you pan and, mostly, as you step through time. The legend in the lower right
gives the tolerance, how many stations are in the view and the units of what is drawn:
`Stations ±10 min: 26 in view (thinned)` and `barb m/s (full 5) · G gust m/s · T Td °C`, with `precip mm/h` and
`grey: obs − volume time` added only when a plot shows them (and a unit left out when no plot shows it). It sits
above the lightning legend and, like it, keeps clear of the colour bar. On small maps it is shortened like the
lightning legend: first to `Stations ±10 min: 26 (thinned)` over `barb G m/s · T Td °C`, then without the units
line, then without the count (`Stations ±10 min`).

Point at a station (within about 14 points) to read it in the cursor readout: its name and FMI station number, the
observation time and how far it is from the view's time, the wind in m/s (and kt) with its direction, the gust,
temperature, dew point, sea-level pressure and precipitation.

![Station observations over reflectivity](img/08-stations.png)

*Figure 8.3. Kankaanpää 0.3° at 13:40 UTC on 16 August 2026, with FMI station observations at 13:40. West and
south-west of the line of showers the winds are southerly to south-westerly with gusts of 5–9 m/s, at 17–22 °C;
at Tampere-Pirkkala airport, under the line, the wind is nearly calm (0.7 m/s, the bare staff) with a 2 m/s gust.
The credit line includes "Observations: FMI open data (CC BY 4.0)".*

The data are FMI's open observations: 10-minute values from its automatic weather stations, some of which report
every minute.

- the network covers Finland; elsewhere nothing is drawn and the view says "No station observations here";
- nothing is downloaded until you turn the overlay on; then one request covers the loaded volumes' area, from an
  hour before the first loaded volume to half an hour after the last (for the wind-shift fronts below), and
  downloads are cached under `~/Library/Caches/RadarView/obs/fmi/`. FMI is asked in whole 6-hour blocks (00, 06,
  12 and 18 UTC), so the extra hour usually costs no download;
- the credit line names the observations while the overlay is on.

From the command line, `--stations [minutes]` draws them in `--render-png` images (chapter 12). Claude turns them
on with `overlays.stations` in the view document (`{"on": true, "tolerance_minutes": 10}`) or the `toggle_stations`
command, and sees the same plots and credit as you do.

### Wind-shift fronts

With the station overlay on, RadarView also looks for a boundary crossing the stations: a wind shift with or
without strong gusts, such as a sea-breeze front, an outflow boundary or a weak cold front. When the passages make
one front, it is drawn as a violet line where it is at the view's time, with an arrow for its motion and a label
on a dark band beside the arrow: `wind shift 12:18–15:20Z, from 351° at 2.5 m/s, 7 stations, high`. Place names
and station plots give way to the label, and it keeps clear of the legends.

- A station has a **passage** when its 10-minute mean wind turns by 40° or more from the mean of the 30 minutes
  before and keeps the new direction for at least 20 minutes, and the temperature falls by 1 K or more or the dew
  point changes by 1 K or more. Every mean on both sides must be 1.5 m/s or more, so calm and light variable winds
  make no passages.
- The **front** is a straight line moving at constant speed, fitted to the passage times and the stations'
  positions. It is fitted to the largest group of stations within about 100 km that turn the same way and agree
  within 20 minutes; a shift nearby without a temperature or dew-point change joins when it falls on the front.
- The label gives the first and last passage, the direction the front comes from, its speed, the number of
  stations and the reliability. It is high for five or more stations within ±6 min of the fit and moderate within
  ±12 min. It is low for three stations, a poorer fit, mixed veering and backing, or a speed outside 1–30 m/s.
- Fronts of low reliability are not drawn, because over a radar's area a few scattered passages line up by chance.
  Claude's `surface_obs` lists them with the reasons.
- The line is as long as the group of stations it was fitted to, plus 10 km at each end. It is shown from 30 min
  before the first passage to 30 min after the last.
- The front is fitted once per download, over the whole span fetched. A passage needs observations from 30 min
  before it to 20 min after it; the download reaches an hour before the first loaded volume and half an hour after
  the last, so the passages within about half an hour of even a single loaded volume are found. A front needs three
  or more of them that agree, though, and a slow one passes few stations in that time: with only the 14:00 volume of
  Figure 8.4 loaded, Malmi (13:30), Kumpula and Tapiola (14:00) pass but make no front. Load a longer span (here
  about 12:30–15:30) to see it.

![A wind-shift front over Helsinki](img/08-wind-shift.png)

*Figure 8.4. Vihti 0.3° at 14:00 UTC on 24 August 2023, with FMI station observations and the wind-shift front
fitted to seven stations' passages between 12:18 and 15:20. The front lies across Espoo and Helsinki along the
southern edge of the rain and moves south at 2.5 m/s. Ahead of it, on the coast and at sea, the wind is
south-westerly; the stations just behind it report north-westerly winds.*

## Other marks on the map

- The **4D cursor**: a small square where it is pinned.
- **Localizer lines**: section lines and 3D regions from other viewports.
- **Cell outlines and tracks** (⇧C) and **calipers** (⇧R): chapter 6.
- **Spokes** every 30° from the radar, on plan views: **View ▸ Azimuth Spokes** (no keyboard shortcut), or
  `--spokes` on the command line.
