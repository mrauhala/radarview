# 1. Quick start

This chapter gets you from nothing to a reflectivity and a velocity picture in a few minutes. Later chapters
cover each part in depth.

## What you need

- A Mac with Apple silicon and macOS 26 or later. RadarView renders with Metal and is built for Apple GPUs.
- A build of RadarView. You can use the app bundle (`build/RadarView.app`, made by `Scripts/bundle.sh release`)
  or a plain SwiftPM build (`swift build -c release --product RadarView`, binary at `.build/release/RadarView`).
  Building needs Homebrew's `hdf5` and `libdeflate` and Xcode's Metal Toolchain component.
- Data. You can open local files, or let RadarView download public data (chapter 2). The examples in this manual
  use files from the repository's `Fixtures/` folder where possible. That folder is not committed, so if you do
  not have it, the same volumes can be fetched with **File ▸ Open Event…** (⌘E). Each worked example in
  chapter 11 gives the event line to type.

## Start the app and open a volume

Start RadarView. With nothing loaded, the window shows "No radar volume loaded" and three buttons: **Load
Latest**, **Open File…** and **Browse Sources…**, with the hint "or drop ODIM HDF5 (.h5) or NEXRAD Level II files
here". The app
does not touch the network until you press a button. (No screenshot: the empty window cannot be rendered
offscreen.)

To open a file:

- choose **File ▸ Open…** (⌘O), or
- drag one or more files onto the window, or
- give the paths on the command line: `RadarView Fixtures/fmi-convective/202106221400_fiuta_PVOL.h5`.

Several files of one radar become a time series. Files of several radars become a multi-radar session
(chapter 7).

![The first PPI: Utajärvi radar, 22 June 2021 14:00 UTC](img/01-first-ppi.png)

*Figure 1.1. The FMI Utajärvi radar (fiuta) at 14:00 UTC on 22 June 2021, lowest sweep (0.3°). This is the bow
echo of storm Paula: the bowed line of 50–60 dBZ runs north–south about 50 km east of the radar.*

What the picture tells you:

- **Title strip (top left):** radar, quantity, elevation, gate length and maximum range: `fiuta · DBZH · 0.3° ·
  500 m · 250 km`.
- **Top right:** the time of this sweep in UTC (`2021-06-22 14:00:01Z`). Every time in RadarView is UTC.
- **Range rings:** each label gives the slant range and the beam-centre height of the shown sweep above mean
  sea level, for example `100 km · 1.2 km`. They show at a glance how high the beam is over the storm.
- **Colour bar (right):** the colour scale and its range. The darkest end is lifted so that weak echo never
  reads as a hole.
- **Credit line (bottom):** the map credits, and the data credit when the data came from a public source.

Dark grey is *undetect* (the radar measured and found no echo). Diagonal hatching marks *nodata* (no
measurement, or the provider removed it). The two are never drawn the same.

## Move around

| To | Mouse | Trackpad | Keys |
|---|---|---|---|
| Pan | drag | two-finger scroll, or drag | |
| Zoom | ⌥, ⌘ or ⌃ + wheel | pinch, or ⌘ + two-finger scroll | ⌘+ / ⌘- |
| Change elevation | wheel | ⌥ + two-finger scroll | ↑ / ↓, or digits 1–9 |
| Change time | ⇧ + wheel | ⇧ + two-finger scroll | ← / → |
| Reset the view | | | 0 |

The wheel always moves through the "third dimension" of a view: elevation in a PPI, height in a CAPPI, the
offset of a section. The full table is in chapter 12, and **Help ▸ Keyboard & Gestures** (⌘?) shows the
same table inside the app.

## Switch quantities

Each quantity is on a letter key: **Z** reflectivity (DBZH), **T** total reflectivity (TH), **V** radial
velocity, **W** spectrum width, **D** ZDR, **C** RHOHV, **K** KDP, **P** PHIDP, **H** hydrometeor class,
**N** SNR, **Q** signal quality. A key does nothing visible if the volume does not carry that quantity; the
status line says so.

Press **V**.

![Dealiased radial velocity of the same sweep](img/01-first-velocity.png)

*Figure 1.2. The same sweep as velocity. Red is away from the radar, blue is towards it. The strong outbound
band east of the radar is the bow echo's rear-inflow and outflow. Small yellow patches near Pudasjärvi are
values beyond the colour range (here above +32 m/s). With velocity shown, the credit line starts by saying whether
gates of low dealiasing confidence are dimmed: here `Low-confidence dealiased gates (VCONF < 50 %) not dimmed`
(**⌥⇧V** dims them; chapter 6).*

By default **V** shows *dealiased* velocity (VRADDH), computed by RadarView when the file has none it trusts.
Two pills in the title strip tell you this:

- `dealias good 93 %`: the dealiasing grade of this sweep and the mean confidence of its gates;
- `derived`: the quantity was computed by RadarView, not measured.

Press **⇧V** to see the raw measured velocity (VRADH). Its pill reads `raw (⇧V: dealiased)` and its colour
range is ±NI (the Nyquist velocity, 7.6 m/s on this sweep). Chapter 6 explains dealiasing and its grades.

The colour range of dealiased velocity adapts to the data (here ±32 m/s, "adaptive"): it is set from the 99th
percentile of the absolute velocity of the echo, between ±8 and ±100 m/s. Yellow and cyan end markers on the
colour bar flag values beyond the range.

> RadarView supports a specialist's judgement and is not a warning product.

## Read a value

Move the pointer over the view. The probe panel follows the pointer: the value of every quantity at the gate
under it, and its geometry (azimuth, ray, slant and ground range, bin, beam-centre height and the half-power
beam's bottom and top, all above mean sea level). Click to pin the cursor; **Esc** releases it. Hold **⌥** to
open a gate loupe: a table of the gate values around the pointer (chapter 3). (No screenshot of the probe panel:
it is a window panel that the offscreen renderer does not draw.)

## Step through time

With several volumes loaded:

- **←** and **→** step one volume.
- **Space** plays the loop and pauses it.
- **⇧Space** turns rock (back and forth) on or off.
- **[** and **]** shorten and lengthen the loop. **-** and **=** make it slower and faster.

The timeline strip above the status bar has one tick per loaded volume at its real time. Click or drag in it
to jump.

## Where next

- To get data from the public archives and live feeds, see [chapter 2](02-getting-data.md).
- To use several linked views, sections and CAPPIs, see [chapter 3](03-views-and-layouts.md).
- To measure rotation, track cells or read the wind profile, see [chapter 6](06-analysis-tools.md).
