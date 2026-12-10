# 8. Overlays

Overlays put the radar data in its geographic and observational context: the map, place names, range rings, an
observer's lines of sight, and lightning.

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
- a legend in the lower right counts the strokes: `Lightning ±2.5 min: 11 × ground, 90 + cloud`.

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

## Other marks on the map

- The **4D cursor**: a small square where it is pinned.
- **Localizer lines**: section lines and 3D regions from other viewports.
- **Cell outlines and tracks** (⇧C) and **calipers** (⇧R): chapter 6.
- **Spokes** every 30° from the radar, on plan views: **View ▸ Azimuth Spokes** (no keyboard shortcut), or
  `--spokes` on the command line.
