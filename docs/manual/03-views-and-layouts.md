# 3. Views and layouts

A RadarView window holds up to four *viewports*. Each viewport shows one view of the data: a PPI, a vertical
section, a CAPPI, a MAX, an echo top or VIL map, or 3D. The viewports share one 4D cursor (latitude, longitude,
height, time), so a point you pick in one view is marked in all the others.

## Viewports and focus

- The viewport under the pointer has the focus. **Tab** and **⇧Tab** move the focus without the mouse.
- Keys act on the focused viewport: a quantity key changes its quantity, **↑**/**↓** its elevation.
- In multi-view layouts each title starts with a letter, A to D, so captions and the probe can refer to them.
- **View ▸ Viewport Content** sets what the focused viewport shows: PPI, Vertical section, CAPPI, MAX, Echo
  top, VIL or 3D.
- **View ▸ Layout** sets the grid shape: Single, 1 × 2 (side by side), 2 × 1 (stacked), 2 × 2, 1 + 3.

## Layouts

The nine task layouts set the grid, the content and the quantity of every viewport in one step:

| Keys | Layout |
|---|---|
| ⌘1 | Single PPI |
| ⌘2 | Dual-pol 2 × 2 (DBZH / VRADH / ZDR / RHOHV) |
| ⌘3 | Quality control 2 × 2 (TH / DBZH / SQI or SNR / WRADH) |
| ⌘4 | Interrogation 1 + 3 (PPI, CAPPI, section, MAX) |
| ⌘5 | PPI + vertical section |
| ⌘6 | MPR 2 × 2 (PPI, CAPPI, W–E and S–N sections through the cursor) |
| ⌘7 | 3D quad 2 × 2 (PPI, CAPPI, section, 3D) |
| ⌘8 | 3D volume |
| ⌘9 | Multi-radar 2 × 2 (radar A, radar B, composite, 3D composite) |

In the dual-pol layout the velocity viewport shows dealiased velocity (VRADDH) by default, like the **V** key;
**⇧V** switches it to raw VRADH.

## Linking

**View ▸ Link** has three switches, all on by default:

- **Camera (pan and zoom):** plan views share the geographic centre and scale.
- **Elevation:** **↑**/**↓** moves every PPI to the nearest elevation that carries its own quantity.
- **Time:** a time step moves every viewport.

Each view draws *localizer* lines for the others: the section line on the PPI and CAPPI, the CAPPI height and
the PPI's beam in the section.

## PPI

The PPI draws native gates. There is no resampling on the CPU and no smoothing unless you ask for it. The
fragment shader maps each pixel to a ground distance and azimuth, then to slant range with the 4/3-earth
beam model, and looks up the gate.

- **↑**/**↓** or the digits **1**–**9** choose the elevation. Birdbath scans (near-vertical sweeps for ZDR
  calibration) are not drawn as PPIs and are skipped.
- For NEXRAD, one elevation step shows the preferred cut: for velocity and width the cut with the highest
  Nyquist velocity, otherwise the surveillance cut, and of mid-volume rescans the newest.
- **⌥S** turns on display smoothing. It interpolates physical values and never applies to velocity or to
  categorical fields. Leave it off when you read gate values.
- **R** turns the range rings on and off. Ring labels give slant range and the beam-centre height (MSL) of the
  shown sweep.

## Vertical sections

Press **X**, then drag a line in a plan view. Hold **⇧** while dragging to snap the line onto a radial through
the radar (a pseudo-RHI).

![PPI and vertical section, beam sampling](img/03-ppi-section.png)

*Figure 3.1. Layout ⌘5 for Paula at 14:00 UTC: the section runs 110 km east from Utajärvi along 85°. In the
default* beam *sampling each sweep is drawn as its true half-power beam, so the gaps between the beams are
visible. Above about 3 km only the higher sweeps reach the storm. The thin lines are the beam centres
(**B** toggles them); the blue line labelled `A 0.3°` is the PPI's own sweep.*

**I** cycles the sampling mode of sections, CAPPIs and MAX panels:

| Mode | What it draws |
|---|---|
| beam | the value of the nearest sweep only inside that sweep's half-power beam; gaps between beams stay empty. This is the honest default |
| interpolated | linear in elevation angle between the two sweeps around the point, on physical values. Never for velocity, phase or categorical quantities, which fall back to nearest. No extrapolation beyond the outermost beam edges |
| nearest | the nearest sweep in elevation, limited to the lowest beam's bottom and the highest beam's top |

![The same section, interpolated](img/03-section-interpolated.png)

*Figure 3.2. The same section, interpolated. The picture is easier to read, but the core between 2 and 6 km
is partly made of interpolation between beams 1–2° apart. Compare it with Figure 3.1 before trusting a
detail.*

Other section controls:

- **Scroll** in a section slides the line sideways. **⌥-scroll** makes it a thick slab, ±0.5 to ±25 km either
  side of the line. **View ▸ Section ▸ Slab max / mean / min** chooses how the slab combines the gates
  across its width. "Mean" is the dB mean of the echo gates for reflectivity and other dB quantities (not a
  linear-Z mean), with undetect left out.
- **,** and **.** lower and raise the top of the height axis. **A** fits it to the highest echo.
- **M** makes the sections follow the cursor (used in the MPR layout).
- Section heights are above mean sea level.

## CAPPI

A CAPPI samples the volume at one height above mean sea level. Scroll to change the height: 100 m steps below
2 km, 250 m steps above.

Where no beam reaches the chosen height (near the radar above the highest sweep, far away below the lowest),
the CAPPI is empty. **F** turns on *pseudo-CAPPI fill*: those areas are filled from the lowest or highest sweep
and drawn hatched, so you always know which pixels are not at the CAPPI height.

## MAX

MAX shows the column maximum of a layer as a plan view, with two side panels: the maximum projected
onto a south–north and a west–east wall. The layer (0–12, 0–3, 3–8 or 8–20 km) and the operator (max, mean,
min) are in **View ▸ MAX**. **Side Panels** turns the side panels on and off. As with the slab, "mean" is
the dB mean of echo gates. "Min" of RHOHV is useful for finding a melting layer or non-meteorological echo.

**G** chooses the *sweep set* of the volume views: all sweeps, the low-PRF set, or the Doppler set. FMI
interleaves long-range low-PRF sweeps and shorter-range Doppler sweeps at different elevations; mixing them in
one view can show steps that are scan-strategy artefacts.

## Interrogation and MPR layouts

![Interrogation layout](img/03-interrogation.png)

*Figure 3.3. Layout ⌘4 for Paula at 14:00 UTC. A: the 0.3° PPI with the section line C (green). B: CAPPI at 2 km,
interpolated. C: the section along the line, beam sampling, with the CAPPI height (`B 2.0 km`) and the PPI's
beam (`A 0.3°`) marked. D: MAX 0–12 km with the S–N and W–E side panels. Read the depth of the bow's core in C, and check in D whether
the strongest echo in the column lies where the low PPI shows it.*

![MPR layout](img/03-mpr.png)

*Figure 3.4. Layout ⌘6 (MPR) with the cursor pinned east of Utajärvi. C and D are the W–E and S–N sections
through the cursor; the crosshair lines on A and B show where they cut. Move the cursor and both sections
follow (**M**).*

## Gate loupe

Hold **⌥** over a PPI to open the gate loupe: a table of the sweep's own gates around the pointer (not resampled),
rays as rows and bins as columns, with each gate's physical value and its stored code. Use it to check a single
gate before you quote it. In VRADDH or SRV with low-confidence dimming on (**⌥⇧V**), the second line of each gate
is its VCONF (`c 78`) instead of the code, and gates below 50 % are dimmed as on the map.

![Gate loupe](img/03-loupe.png)

*Figure 3.5. The loupe over the bow echo, 47 km from the radar. The centre gate (86.0°, 46.75 km) reads 34.8
dBZ, code 36247. The rows are 1° apart, the columns 500 m.*

![Gate loupe with dealiasing confidence](img/03-loupe-confidence.png)

*Figure 3.6. The loupe on dealiased velocity with dimming on: KTLX 0.5°, 20:08 UTC, at the inbound extreme of the
Moore couplet ([Figure 6.7](06-analysis-tools.md#couplet-caliper)). The header reads `VRADDH gate values · rows:
rays, columns: bins · 2nd line: VCONF %, < 50 dimmed`. The centre gate (265.2°, 26.88 km, framed) reads
−56.7 m/s at `c 45`; it and five neighbours at 45 % are dimmed, while the gates around them have 70–100 %. The
map under the cursor is dimmed the same way. The rows are about 0.5° apart (super-resolution), the columns
250 m.*

## Probe, status bar and timeline

There are no screenshots of these: they are window panels that the offscreen renderer does not draw.

- **Probe panel.** It reads the 4D cursor. With several viewports it first gives one line per viewport (its
  quantity and value at the cursor), then every quantity at the gate of one PPI, and the gate's geometry:
  azimuth and ray, ground and slant range, bin, and the beam-centre height with the half-power bottom and top,
  in km above sea level. "Outside the sweep's coverage" and "No ray at this azimuth (gap)" say why there is no
  value. A pinned cursor reads "Pinned cursor · Esc releases".
- **Status bar.** Messages and load progress on the left; the data credit and the map credit on the right.
- **Timeline.** One tick per loaded volume at its real time, the loop range and the current position. Click or
  drag to scrub; scrolling over it scrubs too.
- **Debug HUD** (⇧⌘D) shows GPU time, frames and load timings.

## Hatching and empty areas: a summary

| Where | Hatching means |
|---|---|
| PPI | nodata: the gate was not measured, or the provider removed it |
| CAPPI with fill (**F**) | the value comes from the lowest or highest sweep, not from the CAPPI height |
| Echo top | an open top: no higher sweep covers the column, so the echo may reach higher and the top is a lower bound |
| Section, beam mode | inside a beam, nodata gates as in a PPI; the dark space between the drawn beams is not covered by any beam |

Dark grey without hatching is undetect: measured, no echo.
