# 11. Worked examples

> RadarView supports a specialist's judgement and is not a warning product.

Five cases, each worked through with the tools of the earlier chapters. Every number is given with the
reliability the app reports. Where the evidence is weak, the text says so.

| Case | Radar | What it shows |
|---|---|---|
| [(a) Paula bow echo, 22 June 2021](#a-paula-bow-echo-22-june-2021) | Utajärvi and Nurmes (FMI) | four-view interrogation, velocity in a section, a two-radar composite and its difference map |
| [(b) Kuopio hail storm, 28 June 2009](#b-kuopio-hail-storm-28-june-2009) | Kuopio (FMI), single-pol | a deep core, the storm in 3D, column products, an honest velocity result |
| [(c) Ahti cell near Oulu, 21 June 2021](#c-ahti-cell-near-oulu-21-june-2021) | Utajärvi (FMI) | storm-relative velocity, the caliper, cell tracking, ZDR in 3D |
| [(d) Weak landspout near Tampere, 16 August 2026](#d-weak-landspout-near-tampere-16-august-2026) | Kankaanpää (FMI) | a weak-signal case: ±8 m/s velocity, a convergence line, column history, lightning, an observer's lines of sight |
| [(e) Moore, Oklahoma, 20 May 2013](#e-moore-oklahoma-20-may-2013) | KTLX (NEXRAD) | a hook echo, a tornadic velocity couplet, range folding |

Each case starts with how to get the data: the repository fixtures when you have them, otherwise an event line
for **File ▸ Open Event…** (⌘E). The images were made with the offscreen renderer; the exact commands are in
[img/COMMANDS.md](img/COMMANDS.md).

---

## (a) Paula bow echo, 22 June 2021

Storm Paula crossed northern Finland on 22 June 2021 as a bow echo. Utajärvi radar (fiuta) is west of the line at
14:00 UTC; Nurmes (finur) is to its south-east.

**Data.** Fixtures: `Fixtures/fmi-convective/202106221400_fiuta_PVOL.h5` (also 1405 and 1410) and
`Fixtures/fmi-convective/202106221400_finur_PVOL.h5`. Or open the event `fmi,fiuta+finur,2021-06-22T13:30Z,14:30`.

### Four-view interrogation

1. Open the 14:00 fiuta volume and press **⌘4**. The layout is shown in
   [Figure 3.3](03-views-and-layouts.md#interrogation-and-mpr-layouts).
2. Press **X** and drag a section across the bow from the radar eastwards. Hold **⇧** to snap it to a radial.
3. In the section, press **A** to fit the height axis and **I** to compare beam and interpolated sampling.
4. Scroll in the CAPPI to step its height; watch the CAPPI line move in the section.

What to look for: in the PPI the line of 50–60 dBZ is about 30–50 km east of the radar; in the section the high
reflectivity reaches several kilometres, but only the higher sweeps sample it there, with 1–2 km gaps between
beams at that range. The MAX panel and its side panels show whether the strongest echo aloft lies over the
low-level line or ahead of it.

### Velocity

5. Press **V** with the PPI focused, then click the section and press **V** again: quantity keys act on the
   focused viewport. The section in Figure 11.1 uses *nearest* sampling (**I**), because velocity is never
   interpolated.

![Velocity PPI and section along 80°](img/11a-velocity-section.png)

*Figure 11.1. Paula at 14:00 UTC, dealiased velocity. A: the 0.3° PPI with a section line along 80°. B: the
section, 100 km, nearest sampling. The strongest outbound flow (dark red, 20–30 m/s) is in the lowest 2–3 km,
under weaker flow aloft. The section's pill reads `dealias: some sweeps POOR`.*

Read the pills before the colours. This is the first volume of the run, so there is no previous volume to chain
from. The dealiasing details (⌥⇧D) show:

| Sweeps | NI | Grade | Why |
|---|---|---|---|
| 0.3°, 1.5° | 7.6 m/s | GOOD, confidence 93 and 95 % | refined against a coincident high-NI sweep (0.4° or 2.0°) |
| 0.7° | 7.6 m/s | FAIR, confidence 94 % | refined against 0.4°, but 531 gates (0.6 %) unfolded by three or more intervals at low confidence are left out, as the other elevations within 0.5° disagree |
| 3.0°, 5.0°, 9.0° | 7.6 m/s | POOR, confidence 79–82 % | low NI, no coincident high-NI reference, no previous volume |
| 0.4°, 2.0°, 7.0° and above | 48 m/s | GOOD | high NI: the reference itself |

So the low-level structure in B is trustworthy, but the upper part of the section is partly drawn from POOR
sweeps. The narrow yellow streaks (beyond +32 m/s) at about 1.5–2 km and at 9–10 km come from single rays; do not
read them as features. To see which gates are in doubt, turn on dimming (**⌥⇧V**):
[Figure 6.4](06-analysis-tools.md#dealiasing) shows this volume along 40°. Five minutes later, chained to 14:00,
0.7° is GOOD and the upper sweeps are FAIR ([Figure 6.1](06-analysis-tools.md#dealiasing)).

The VAD at 14:00 reaches well above 4 km AGL, so its mean wind over the levels up to 6 km AGL (from 229° at
22 m/s) is the default storm motion for SRV ([Figure 6.8](06-analysis-tools.md#vad-wind-profile) shows the profile). The QVP shows a melting
layer near 3 km. At 14:00 the app's estimate, 3.46 km, has only 44 % confidence, too little to be used, so POH is
undefined; at 14:05 it is 3.42 km with 50 %, just enough, and at 14:10 3.36 km with 53 %
([Figure 6.9](06-analysis-tools.md#quasi-vertical-profile-qvp-and-the-freezing-level)).

### A two-radar composite

6. Add `Fixtures/fmi-convective/202106221400_finur_PVOL.h5` (drag it in, or open the event with both radars).
7. Press **⌘9**: radar A, radar B, the composite and a 3D composite
   ([Figure 7.1](07-multi-radar.md#radars-in-viewports)).
8. With the composite viewport focused, press **⇧I** until it shows "difference A − B".

![Difference between the two radars](img/11a-composite-difference.png)

*Figure 11.2. Utajärvi − Nurmes reflectivity of the lowest sweeps, 14:00 UTC. Red: Utajärvi reads more; blue:
Nurmes reads more (±20 dB scale).*

How to read it:

- **Along the eastern edge of the echo**, from Vaala south past Haapavesi to Pihtipudas, Nurmes reads 10–20 dB
  more (dark blue). This edge faces Nurmes. Utajärvi's beam reaches its southern part only after running along
  the line through a long path of heavy rain; this is consistent with C-band attenuation of Utajärvi's beam.
- **In the north and west** (Oulu, Raahe, Oulainen, Haapajärvi) Utajärvi mostly reads more (orange-red): it is
  closer, so its beam is lower, while Nurmes is more than 200 km away and its beam has crossed the whole line.
  Blue patches remain inside this area: the difference is not one sign everywhere.
- **The dark red band from east of Vaala towards Hyrynsalmi** is a radial streak in Utajärvi's data alone.
  Check it in Utajärvi's own PPI before treating it as weather.
- **Speckle around Nurmes, Sotkamo and Kuhmo** is weak echo near Nurmes that Utajärvi, 150 km away, cannot see.

A calibration offset would show as a steady difference of one sign over uniform echo at similar beam heights.
This map is dominated by attenuation and beam-height differences instead. The max composite
([Figure 7.4](07-multi-radar.md#dual-doppler-lobes)) hides all of this: it takes whichever radar reads more.
Use the lowest-beam diagnostic ([Figure 7.3](07-multi-radar.md#diagnostics-where-the-composite-comes-from))
to see where the composite is close to the ground.

---

## (b) Kuopio hail storm, 28 June 2009

A long-lived hail storm north of Kuopio. The Kuopio radar (fikuo) was single-polarisation in 2009: the volumes carry
DBZH, TH, VRADH and WRADH only. There is no ZDR, no RHOHV, and therefore no bright-band freezing level estimate.

**Data.** Fixtures: `Fixtures/fmi-supercell-2009/200906281430_fikuo_PVOL.h5` to `…1530…`. Or open the event
`fmi,fikuo,2009-06-28T14:30Z,15:30` (13 volumes).

### A deep core

1. Open 14:30–14:55 and press **⌘5**.
2. Draw a south–north section through the core (**X**, drag).
3. Step through time with **←**/**→** and watch the height of the strongest echo.

![A deep core in a section](img/11b-core-aloft.png)

*Figure 11.3. 14:40 UTC: a south–north section, 27 km long, through the storm (south at the left, 55–65 km
from the radar). Echo of 55 dBZ and more (magenta) appears at 13–19 km along the line in every beam from the
lowest (0.5–1 km) up to the 5.0° beam at 5–6.5 km. The 9.0° beam, at 9–11 km, has only 10–30 dBZ.*

The core is deep, and the cell trend shows where its maximum was: the height of the maximum reflectivity went
4.0, 2.2, 5.9, 3.5, 3.4 and 3.2 km from 14:30 to 14:55, with 64 dBZ at 5.9 km at 14:40. High reflectivity far
above any plausible summer freezing level is the hail signal here. Read the heights with the sampling in mind:
at this range the beam centres are 1.3–4.4 km apart, and nothing between about 6.8 and 9 km is seen. "5.9 km" is
the 5.0° beam's centre; the core may reach higher, into the gap. A change of one elevation step in the trend is
the resolution, not necessarily a trend.

### Shell and cores in 3D

4. Press **⌘7** for the 3D quad, with the 3D region around the storm (**⌥F** with the cursor on the core).
5. Press **U** to step from Cores to Shell + cores, and **⇧J** to clip the 3D view with the section.

The pictures are in chapter 5: Cores ([Figure 5.1](05-3d.md#modes-and-presets)), Shell + cores
(Figure 5.2), the clip plane through the core ([Figure 5.4](05-3d.md#clipping)) and the quad (Figure 5.5).
As in the section, the strongest core reaches about 6 km, and weaker echo continues up into the 9.0° beam.

### Column products

6. Press **E** for the echo top and **L** for VIL ([Figures 6.14 and 6.15](06-analysis-tools.md#echo-top-vil-vil-density-and-poh)).
7. Press **⌥⇧Z** and enter a freezing level. This volume has no dual-pol, so POH is undefined until you do, or
   until you fetch the environment (**⌥⇧E**): ERA5 gives 2.98 km at the radar at 15 UTC
   ([Figure 6.10](06-analysis-tools.md#environment-panel-and-isotherms)). The figures here use 3.0 km entered by
   hand; the model's 2.98 km would change POH by less than 1 percentage point.
8. Press **⇧C** and **⌥⇧C** for the cells and the table ([Figures 6.12 and 6.13](06-analysis-tools.md#cells-tracks-and-trends)).

Cell 0 at 14:55 (threshold 35 dBZ, like-with-like over 0.3°, 1.5°, 3.0°, 5.0° and 9.0°):

| Max Z | Z height | ET45 | ET18 | VIL | VILD | POH | Motion |
|---|---|---|---|---|---|---|---|
| 64 dBZ | 3.2 km | 5.9 km | 10.3 km, open | 39 kg/m² | 4.2 g/m³ | 100 % | from 338° at 10 m/s |

Reliability: ET18 is an open top from 14:40 on (no sweep above covers the column), so 10.3 km is a lower bound.
POH depends directly on the entered freezing level: each 1 km of H0 changes it by 13 percentage points. POH and
VILD use the echo tops interpolated between tilts, not the beam tops in the table: the 9.0° tilt still reads
44–46.5 dBZ over the core at 9.2 km, so the 45 dBZ top for POH is about 8.8 km (POH clipped to 100 %; with the
5.9 km beam top it would be 71 %), and VILD divides by an 18 dBZ top near 9.3 km. VIL over the six volumes was
32, 41, 44, 40, 41 and 39 kg/m².

### Velocity: an honest result

The VAD at 14:55 has 10 levels from 0.5 to 2.3 km. It does not reach 4 km AGL, so there is no default storm
motion. Use the cell's own motion (**⇧M** with the cursor on cell 0: from 338° at 10 m/s) if you want SRV.

9. Press **V**, then **1** for the first sweep in the elevation order; check that the title reads `0.3° · 500 m`.
   Press **⇧R** and click on the core's southern edge.

![Convergent signature at 14:55](img/11b-convergent-caliper.png)

*Figure 11.4. 14:55 UTC, 0.3° (500 m gates), dealiased velocity, dealias good 93 %. The caliper finds a pair along
the beam: `CONVERGENT — not rotation · ΔV 15.2 m/s`, separation 1.37 km, range 53.7 km, beam centre 0.72 km
MSL; outbound +4.5 m/s (fold 0, confidence 60 %), inbound −10.7 m/s (fold −1, confidence 62 %).*

The honest result for this storm's low-level velocity is a **convergent signature of about 7–13 m/s** (half the
velocity difference): ΔV 15.2 m/s here at 14:55, and convergent pairs of ΔV/2 11–13 m/s found by the couplet
search at 14:40, 15:00 and 15:10 (reliability moderate) and at 14:55 (low: the 125 m 0.3° high-Nyquist sweep reads
−11.3 m/s where the inbound extreme was unfolded to −20.8, more than the 7.6 m/s Nyquist velocity apart). At
14:55, within 30 km of the storm (50–59 km from the radar), the search also finds weak rotation-sense pairs of Vrot
6–12 m/s on the 500 m sweeps, cyclonic and anticyclonic. The 8.4 m/s cyclonic pair on 0.3° is rated higher:
another sweep or volume has a pair of the same sense close by, and the high-Nyquist gate at its outbound extreme
(+5.4 m/s among gates of −13.2) is an outlier on its own sweep, so it is not compared. Two are a step lower because
a high-Nyquist sweep reads an extreme more than 7.6 m/s away (anticyclonic 11.7 m/s on 0.3°, cyclonic 10.4 m/s on
1.5°), one is under-sampled, and one (6.1 m/s) shares its inbound extreme with the 10.4 m/s pair: one velocity
maximum read both ways. Two wider cyclonic pairs, 6.6 m/s over 5.9 km and 7.6 m/s over 7.3 km, are broad shear:
their extremes lie further apart than max(3 km, 4 beam widths) for so little shear. They fit the same 7–13 m/s
picture, not a mesocyclone. There is no rotation couplet to report at 14:55.

The search also lists larger values on the dual-PRF sweeps, all rated low and ranked below the 500 m pairs:
Vrot 35.0 m/s at 14:50 on the 125 m 0.3° sweep, 33.4 m/s at 14:50 on the 250 m 2.0° sweep about 100 km
east-north-east of the radar, and 24.8 m/s at 15:05 on the 250 m 2.0° sweep near the storm. The flags say why: an
extreme one dual-PRF unfolding step (24 or 32 m/s on these sweeps) off the gates around it ("the outbound extreme
may be a dual-PRF unfolding error: +36.6 m/s is +29.4 from the median around it (+7.2), one unfolding step
(+31.9)"), no pair of the same sense in another volume (`isolated`), or only much weaker ones (`uncorroborated`).
In the 2.0° velocity at 14:50 the 33.4 m/s pair is a block of four rays of off-scale outbound values beside
off-scale inbound ones in a smooth outbound field: unfolding errors, not a vortex. Treat any of them as a lead to
check on the 500 m sweeps above and below, not as a result.

Why this needs saying: the 2009 volumes also contain 125 m dual-PRF sweeps at 0.3° and 2.0° (NI 35.9 m/s). In
some volumes, 14:55 among them, about 170 of their 360 rays are fill rays: rays written only to pad the sweep,
which decode as +35.9 m/s along the whole ray. Next to real inbound gates they look like a strong couplet; an
earlier tool version read 21.5 m/s of "rotation" at 14:55 from them. RadarView's reader now drops fill rays (the
14:55 sweeps keep 192 and 182 real rays), but the 125 m sweeps remain noisy from dual-PRF unfolding errors, and the
caliper says so: on the 125 m 0.3° sweep it reports a "divergent" pair of ΔV 49.2 m/s with `! 125 m dual-PRF
sweep: noisy (read 25–56 m/s where low-PRF gave 15–22)`. Measure on the 500 m sweeps.

---

## (c) Ahti cell near Oulu, 21 June 2021

A cell with a hook-like appendage moved over Oulu around 11:30–11:50 UTC on 21 June 2021. Utajärvi radar is about 45
km to the south-east.

**Data.** Fixtures: `Fixtures/fmi-ahti-2021/202106211120_fiuta_PVOL.h5` to `…1155…`. Or open the event
`fmi,Oulu,2021-06-21T11:20Z,11:55` ([Figure 2.1](02-getting-data.md#open-an-event) shows 11:30–11:50).

### Dual-pol first look

1. Open 11:35–11:45 and press **⌘2**
   ([Figure 4.4](04-quantities-and-colour.md#colour-scales)). At 11:40 dealiasing is good (93 %).
2. Look at the core south of Oulu in DBZH, the inbound area near Oulunsalo in VRADDH, and the ZDR. The negative
   ZDR beyond the cores (purple) is most likely differential attenuation, so read ZDR behind the cores with care.

### Storm-relative velocity

The VAD at 11:40 has 20 levels from 0.1 to 3.9 km: just short of 4 km AGL, so the app gives no default storm motion.

3. Press **⇧C** to show cells, put the cursor on the Oulu cell (cell 1) and press **⇧M**: its tracked motion,
   from 229° at 19 m/s, becomes the storm motion.
4. Press **S** ([Figure 6.5](06-analysis-tools.md#storm-relative-velocity-and-storm-motion)).

### The caliper

5. Press **V**, the lowest sweep, then **⇧R** and click between the inbound and outbound maxima north and south
   of Oulu.

![Caliper on the Ahti cell](img/11c-ahti-caliper.png)

*Figure 11.5. 11:45 UTC, 0.3° VRADDH, dealias good 92 %. Vrot 13.5 m/s, ΔV 26.9 m/s over 7.04 km, shear 3.8
m/s/km, range 45.7 km, beam centre 0.48 km MSL, cyclonic. Outbound +7.1 m/s (fold 0, confidence 100 %),
inbound −19.9 m/s (fold −1, confidence 48 %), with the warnings `an extreme gate has low dealiasing confidence (48 %):
it may be off by 2·NI` and `noise gate of +12.3 m/s left out (4.7 dBZ): the outbound extreme is the strongest gate
in echo`.*

How to read it:

- 7.0 km between the extremes is the scale of a mesocyclone, not of a tornado. The beam at 45 km is about 0.8 km
  wide, so the couplet is well resolved.
- The +12.3 m/s gate beyond the outbound extreme is 4.7 dBZ with RHOHV 0.45: noise, not wind, so the caliper
  leaves it out and says so. Taken as the extreme it would read Vrot 16.1 m/s over 6.3 km.
- The inbound extreme was unfolded (fold −1), and its confidence, 48 %, is just below the 50 % at which the
  caliper warns. Check it with **⇧V** (raw) and on the next sweep up.
- The couplet search (with the cell's motion set in step 3), which picks each extreme among the gates in echo,
  finds Vrot 15.2 m/s at 11:30 (0.7°), 13.8 m/s at 11:45 (0.3°, 0.49 km; asked within 4 km of the caliper) and
  20.3 m/s at 11:55 (0.7°, 0.76 km), all rated low. At 11:30 the outbound extreme was unfolded to +8.2 m/s among
  gates of −8.7, and the 0.4° high-Nyquist sweep reads −12.5 m/s there: one fold off, so the pair may be a
  dealiasing artefact; its −22.2 m/s inbound gate is also the inbound extreme of an anticyclonic pair, so the two
  are likely one jet. At 11:45 the search takes the +7.6 m/s gate 7.9 km from the inbound one (the caliper's +7.1
  is 7.0 km away), where the 0.4° sweep reads −0.3 m/s; the inbound gate has 48 % confidence, and the +12.6 m/s gate
  beyond the outbound one is noise (7.8 dBZ, RHOHV 0.49), so the pair is at the echo edge. At 11:55 the outbound
  extreme was unfolded twice (+23.4 m/s, 49 % confidence) and the 0.4° sweep reads +9.9/−13.1 m/s at the extremes.
  At 11:35–11:40 it also finds anticyclonic pairs of Vrot 17–19 m/s on the 0.5° and 1.5° sweeps, rated moderate
  because a high-Nyquist sweep reads an extreme more than the Nyquist velocity away (the 2.0° sweep reads the
  +20.5 m/s outbound extreme of the 1.5° pair as +8.2); look at where each lies in the storm before you combine
  them. Rated higher (Vrot at least 10 m/s within 25 km of 65.0 N 25.47 E): cyclonic 19.5 and 15.1 m/s at 11:50
  and 11:35 (0.5°, 125 m gates) and 13.9 m/s at 11:20 (0.3°, the 0.4° sweep agrees), anticyclonic 14.7 m/s at
  11:50 (1.5°), and 12 weaker pairs of 10.1–12.8 m/s. Only one of these 16 has a stronger noise gate left out
  beside an extreme, and both its extremes are in echo of at least 35 dBZ; pairs at the echo edge are rated
  moderate at most. The "couplets" of up to 58 m/s it finds on the 125 m dual-PRF sweeps (0.4° and 2.0°) are all
  rated low and flagged noisy: do not use them.

### Cell tracking

6. Press **⌥⇧C** for the table, and select cell 1.

![Cells at 11:50](img/11c-ahti-cells.png)

*Figure 11.6. 11:50 UTC, cells at 35 dBZ. The selected cell 1 (yellow outline, `1 · 63 dBZ · VIL 36`) now
covers the line from Siuruanjoki in the north to just north of Madekoski in the south: at 11:50 the Oulu cell merged with the
cells north of it. Its track (yellow line with markers) comes from the south-west.*

![Cell 1 table and trends](img/11c-ahti-cell-panel.png)

*Figure 11.7. Cell 1 over seven volumes, 11:20–11:50 UTC. At 11:50: 63 dBZ at 4.3 km, ET45 `8.8+` (an open top),
VIL 36, motion from 229° at 19 m/s. VIL fell from 44 to 36 kg/m² over the half hour. POH, HHI and MESH are blank
(—) in every row: no freezing level was entered, the QVP found no widespread precipitation around the radar to
estimate one from, and MESH would also need the −20 °C height of an environment (**⌥⇧E**).*

Reliability: the merge at 11:50 changes what "cell 1" is, so the changes at 11:50 (VIL down to 36, the
maximum-Z height up from 1.4 to 4.3 km) are partly a change of object. Cell 1 ranks second in the table; the
first, cell 161, has the same VIL. The motion is a fit over the track since its last merge or split.

### ZDR in 3D

7. Press **⌘8**, put the 3D region on the cell (**⌥F**), choose Shell + cores and press **⌥V** until the surfaces
   are coloured by ZDR ([Figure 5.6](05-3d.md#colouring-isosurfaces-by-another-quantity)).
8. Press **D** for ZDR and **U** for the Columns preset; set the floor to the 0 °C level with **⌥C**
   ([Figure 5.7](05-3d.md#colouring-isosurfaces-by-another-quantity)).

With the assumed 3 km floor, 1–2 dB ZDR columns rise to about 7 km in the main cell at 11:40. The floor is an
assumption: the column depth above 0 °C, which is what matters, depends on it directly.

---

## (d) Weak landspout near Tampere, 16 August 2026

A weak vortex (a "trombi") was filmed from Tahmela in Tampere (61.497 N, 23.725 E) around 13:15–13:50 UTC
(16:15–16:50 Finnish summer time). The observer reported it in three directions: 215°, 229° and 248°. The nearest
radar, Kankaanpää (fikan), is about 69 km from the area of interest. This case is about what radar can and cannot
show for a small, weak vortex.

**Data.** Open the event `fmi,fikan,2026-08-16T12:45Z,15:30` (34 volumes; the window keeps them all). The volumes
are then in `~/Library/Caches/RadarView/volumes/fmi/fikan/`.

### Setting up

1. Put the cursor on Tahmela and press **⌥O**. Enter the name, bearings `215 229 248`, ray length 50 km and rings
   `10 20 30` ([Figure 8.1](08-overlays.md#observer-lines-of-sight-and-distance-rings)).
2. Press **⌥P** for dense place names: the villages Tottijärvi and Narva appear on either side of the 229° line,
   about 20–25 km from Tahmela. The area of interest lies between them.
3. Press **V**. The adaptive velocity range bottoms out at ±8 m/s here, which suits a weak signal. (Hold **⌥W**
   and drag to change it.)
4. Press **⌥L** for lightning.

Read the dealiasing pill: `dealias FAIR · low NI, no coincident high-NI reference; previous volume used`. Kankaanpää's
low sweeps have NI 7.6 m/s. A high-NI low sweep (0.7°, 250 m gates, NI 31.9 m/s) exists only at 13:20, 15:20 and
15:25. At 69 km the lowest beam centre is 0.82 km above sea level and the beam is 1.17 km wide.

### The convergence line

5. Step to 13:40. Press **⇧R** and click on the boundary between outbound and inbound flow between Tottijärvi and
   Narva.

![Convergence at 13:40](img/11d-convergence-caliper.png)

*Figure 11.8. 13:40 UTC, 0.3° VRADDH at ±8 m/s. The caliper finds a weak cyclonic pair, `Vrot 6.0 m/s · ΔV 11.9
m/s`: separation 3.80 km, shear 3.1 m/s/km, range 70.2 km, beam centre 0.83 km MSL; outbound +8.3 m/s (fold +1,
confidence 50 %), inbound −3.6 m/s (fold 0, confidence 99 %), and `! noise gate of -7.2 m/s left out (-7.3 dBZ):
the inbound extreme is the strongest gate in echo`. Dealiasing FAIR.*

The outbound extreme sits exactly at the 50 % confidence limit, and it was unfolded once: with NI 7.6 m/s, the
alternative fold would make it about −7 m/s and remove the shear. Check it in the raw field and in the volumes
before and after. The −7.2 m/s gate left out lies where FMI removed the reflectivity (TH −7.3 dBZ, RHOHV 0.35): its
velocity is noise, not wind. Taken as the inbound extreme it would make this a convergent pair of ΔV 15.4 m/s over
6.1 km. (The figure loads only 13:35 and 13:40; with the whole event loaded, as in the steps above, the readout is
the same.)

The couplet search (`find_couplets`, chapter 10) for 13:00–14:30 within 25 km of the area, Vrot at least 5 m/s,
lists in the key period:

| Time UTC | Signature | Sweep, height | Reliability |
|---|---|---|---|
| 13:25 | nothing of Vrot or ΔV/2 ≥ 5 m/s within the separation limit | | |
| 13:30 | cyclonic, Vrot 5.0 m/s (ΔV 10.1) | 0.7°, 1.3 km | moderate: under-sampled, at the echo edge |
| 13:35 | nothing of Vrot or ΔV/2 ≥ 5 m/s | | |
| 13:40 | cyclonic, Vrot 6.0 m/s (ΔV 11.9) | 0.3°, 0.83 km | moderate (the pair of Figure 11.8) |
| 13:40 | convergent, ΔV 10.0 m/s | 0.3°, 0.84 km | moderate: under-sampled (1.5 km) |
| 13:40 | convergent, ΔV 11.4 m/s | 1.5°, 2.3 km | moderate: under-sampled |
| 13:45 | convergent, ΔV 11.8 m/s | 1.5°, 2.3 km | moderate |
| 13:45 | cyclonic, Vrot 6.6 m/s (ΔV 13.3) | 0.7°, 1.3 km | moderate: under-sampled |

All with dealiasing FAIR. Around the line FMI removed the reflectivity of many gates: TH, the unfiltered
reflectivity, is −6 to −8 dBZ there, with RHOHV 0.30–0.39. Their velocity is noise, not wind, so the search picks
each extreme among the gates in echo and names a stronger noise gate it left out (the 13:40 convergent pair: "noise
gate of -6.1 m/s left out at the inbound extreme (-7.4 dBZ)"). Taken as extremes, such gates would give cyclonic
pairs of Vrot 6.3 and 7.6 m/s at 13:30 and 13:35 and the convergent ΔV 15.4 m/s of 13:40; in echo, the strongest
rotation at 13:30 is the Vrot 5.0 m/s pair of the table (a +8.0 m/s noise gate of −6.4 dBZ lies beyond its outbound
extreme) and at 13:35 4.1 m/s (cyclonic, 0.3°; a search from Vrot 3 m/s). The moderate cyclonic pairs, Vrot
5.0–6.6 m/s at 13:30, 13:40 and 13:45 on the 0.3°–1.5° sweeps, support each other; they span 1.2–3.8 km. At 13:25
the cyclonic shear of Vrot 6.0 m/s spans 4.9 km on the 0.7° sweep and 7.5 km on the 0.3° sweep, wider than the
4.8 km a pair of ΔV 12 m/s may span (shear of at least 2.5 m/s per km; 4 beam widths there are 4.7 km): broad
shear, listed only with `broad_shear`.
Later, at 14:20, the strongest entries of the whole search appear 74–86 km from the radar: cyclonic Vrot 11.3 and
10.2 m/s on the 1.5° sweep (5.7 and 5.4 km apart, 2.4–2.5 km height, moderate; the 10.2 m/s pair shares its
inbound extreme with an anticyclonic pair of 6.4 m/s but is at least 1.5 times as strong and corroborated), and convergent ΔV 14.8 and 14.3 m/s on
the 1.5° sweep (moderate, under-sampled) and 14.0 m/s on the 0.3° sweep at 86 km (low: an extreme gate at 49 %
dealiasing confidence).

Weak cyclonic shear of 5–6.6 m/s on a broad convergence line is what one would expect around a landspout's parent
line; it is not a vortex signature. A landspout is far smaller than the 1.2 km beam and lives in the lowest few
hundred metres, below the lowest beam's centre at 0.8 km above sea level.

Tracked over 13:25–13:45 (`group_by: "track"`, Vrot at least 5 m/s), these couplets make one cyclonic track:
13:30, 13:40 and 13:45 (13:35 missing), 0.8–2.3 km on the 0.3°–1.5° sweeps, Vrot 5.0–6.6 m/s, moving towards 61° at
3.9 m/s, rated moderate. The shear on the line persists; it is still not a vortex the radar resolves.

### Column history: the first echo aloft

`column_history` (via Claude) at 61.365 N, 23.41 E, radius 3 km, measured ray azimuths, 13:10–13:40 UTC.
Maximum DBZH in the circle per sweep, selected sweeps (dBZ; `*` edge-sensitive: the maximum lies within half a
beam width of the circle's edge, so it depends on where the beam is taken to point; `–` no echo):

| Sweep | Beam height | 13:10 | 13:15 | 13:20 | 13:25 | 13:30 | 13:35 | 13:40 |
|---|---|---|---|---|---|---|---|---|
| 6.5° | 8.3 km | – | 9 | 18 | 25* | 31 | 33* | 34* |
| 5.0° | 6.5 km | – | 33* | 39 | 40 | 43* | 43 | 46* |
| 4.0° | 5.3 km | 1* | 38* | 48 | 45 | 49 | 44* | 48 |
| 3.0° | 4.1 km | 9 | 22 | 45* | 49 | 51 | 53 | 53 |
| 0.7° | 1.3 km | 12* | 14* | 35* | 47* | 49 | 45 | 42 |
| 0.3° | 0.8 km | 5* | 15* | 30* | 47 | 53* | 45* | 41 |

The tool's reading: **first echo ≥ 30 dBZ aloft at 5.3 km (4.0°, 38 dBZ) at 13:15, none aloft at 13:10; it
reached the lowest beam (0.8 km) at 13:20, 5 minutes later.** That is the signature of a new updraft, a few
kilometres from the convergence signature of 13:40.

Reliability: the 13:20 lowest-beam 30 dBZ is edge-sensitive and has no echo inside the shrunk circle. With the
nominal ray azimuths (each ray taken as [i, i+1]°, as some scripts do) the same value is 17 dBZ and the echo
reaches the lowest beam only at 13:25, 10 minutes after the first echo aloft. Kankaanpää's measured ray centres
are 0.44° counter-clockwise of nominal, about 0.5 km at 70 km. So the 5-minute delay is uncertain by one volume;
the first echo aloft at 13:15 is not.

Claude's `cell_track` for the cell through this point lists the same updraft ("new updraft near 61.3637°N
23.4028°E: first echo ≥ 30 dBZ at 4.1 km at 13:15, reached the lowest beam (0.8 km) 5 min later"), among five new
updrafts in the track's 11 volumes. The cue is a pointer to a column, not a finding: at 13:25 three of the eight
top-ranked cells of the whole volume carry it. Its 3 km columns are fixed in place, so whether one column catches an
updraft depends on where the grid falls: `list_cells` at 13:20–13:30 does not list this one.

### Sections along the line of sight

6. Draw a section from Tahmela along 229° for 30 km (**X**, from the observer's point to the south-west).

![Section at 13:15](img/11d-section-1315.png)

*Figure 11.9. 13:15 UTC: the section from Tahmela (left, 0 km) to 30 km along 229°. At 24–28 km, just beyond
Tottijärvi, there is echo of 20–35 dBZ at 4–7 km and nothing in the lowest beams. Nearer Tahmela, at 5–19 km,
there is only weak echo aloft.*

![Section at 13:25](img/11d-section-1325.png)

*Figure 11.10. 13:25 UTC, the same section. At 21–27 km, 45–55 dBZ now fills the column from the lowest beam
(0.3–1.4 km) to about 6 km, with 30–40 dBZ up to 7 km.*

The beams are nearly flat bands here because the radar is about 70 km away: each covers about 1.2 km of height,
and the gap between 2.9 and 3.5 km is not sampled.

### Lightning

`lightning_summary` within 12 km of 61.365 N 23.41 E, 12:30–15:30 UTC: 529 strokes (63 cloud-to-ground); the
first 5-minute bin with strokes 13:15; the peak 81 strokes (14 CG) in the 13:40 bin
([Figure 8.2](08-overlays.md#lightning) shows 13:40). Strokes began in the volume of the first echo aloft and
peaked at the time of the convergence signature. A 12 km circle also holds neighbouring cells, so this timing
does not show which cell produced them. The cell track through the point (a large cell that merged into another
at 13:50) reports a lightning jump at 13:35.

### What the radar shows, and what it does not

- It shows a convergence line south-west of Tampere on the observer's 229° line of sight, a new updraft growing over
  it from 13:15, weak cyclonic couplets of 5–6.6 m/s at 13:30–13:45 (rated moderate; none of 5 m/s or more at
  13:35, and at 13:25 only broader shear), and lightning from 13:15 with a peak at 13:40.
- It cannot show the vortex itself: at this range the lowest beam's centre is 0.8 km above sea level (its
  bottom edge 0.2 km) and the beam is 1.2 km wide, a volume comes every 5 minutes, and the low sweeps' dealiasing
  is FAIR.
- The radar evidence is consistent with a landspout from a new updraft over a convergence line. It cannot confirm
  or rule out a vortex.

---

## (e) Moore, Oklahoma, 20 May 2013

The Moore tornado touched down near Newcastle at about 19:56 UTC (14:56 local daylight time) and crossed Moore. The
KTLX radar (Twin Lakes) is about 20 km east of Moore.

**Data.** Fixtures: `Fixtures/nexrad/KTLX20130520_200356_V06.gz`, `…200811…`, `…201229…`. Or open the event
`nexrad,ktlx,2013-05-20T19:50Z,20:20`.

The volume has 17 sweeps. The lowest elevations (0.5°, 0.9°, 1.3°) are split cuts: a surveillance cut (NI 8.3 m/s,
up to 460 km) and a Doppler cut (NI 26.1 m/s, 300 km at 0.5°). RadarView shows the surveillance cut for reflectivity and the Doppler cut for velocity at one
elevation step. Dealiasing at 20:08: good, 99 %.

### The hook

1. Open the 20:03 and 20:08 volumes and zoom to Moore.

![The hook echo at 20:08](img/11e-ktlx-hook.png)

*Figure 11.11. KTLX 0.5° reflectivity (`DBZH (REF)`, 250 m gates, 460 km surveillance cut), 20:08 UTC. The hook
wraps around a small rounded maximum at its tip, west-south-west of Moore. KTLX is the black disc at the right
edge.*

A rounded maximum at the tip of a hook can be a debris signature, but reflectivity alone does not prove it.
NEXRAD of this year carries dual-pol moments; look at RHOHV (**C**) and ZDR (**D**) at the same place.

### The couplet

2. Press **V**, then **⇧R**, and click on the hook's tip
   ([Figure 6.7](06-analysis-tools.md#couplet-caliper)).

The caliper on the 0.5° Doppler cut gives **Vrot 40.1 m/s, ΔV 80.2 m/s over 0.97 km**, beam centre 0.66 km MSL, at
26.7 km. Its reliability statement: the inbound extreme (−56.7 m/s) was unfolded once and has only 45 %
confidence (`! an extreme gate has low dealiasing confidence (45 %): it may be off by 2·NI`). The outbound
(+23.5 m/s) has 98 %. The gate loupe with dimming on shows that the inbound gate is not alone: five gates beside it
are also at 45 % ([Figure 3.6](03-views-and-layouts.md#gate-loupe)). At 27 km a 1° beam is about 0.47 km wide, so 0.97 km is about two beam widths: the couplet
is barely resolved and the true peak wind is likely higher.

On raw velocity (**⇧V**) the same caliper gives Vrot 26.0 m/s (ΔV 52.0 m/s): the inbound gate is aliased. This is
why the caliper defaults to dealiased velocity, and why it shows each extreme's fold.

The couplet search gives a consistent series: Vrot 40.0 m/s at 20:03 (reliability higher); at 20:08 41.5 m/s at 0.9°
(moderate, flagged under-sampled), 35.6 m/s at 2.4° (higher) and the caliper's 40.1 m/s at 0.5° (low: the inbound
gate's 45 % dealiasing confidence; over 0.84 km, as another −56.7 m/s gate lies nearer the outbound one); at 20:12
41.9 m/s at 0.5° and 40.0 m/s at 0.9° (both higher). The 41.9 m/s pair shares its inbound extreme with an
anticyclonic pair of 31.4 m/s, but with 8 supporting couplets against 2 for that sense it is not taken for a jet.
The extreme gates of the series are strong echo (51–68 dBZ) with RHOHV 0.53–0.84, the debris signature; the
search's noise test leaves low RHOHV in echo above 35 dBZ alone. Azimuthal shear at the hook exceeds +10 m/s/km
([Figure 6.6](06-analysis-tools.md#azimuthal-shear-and-divergence-llsd)).

As a track (`group_by: "track"`, 19:56–20:16, Vrot at least 15 m/s) the couplets are one cyclonic track of five
volumes, 19:59–20:16 with none missing, 0.6–1.7 km MSL on every sweep from 0.5° to 2.4°, rated higher; it moves
towards 72° at 8.6 m/s, along the east-north-east damage path, while the VAD storm motion points towards 40°.

The VAD has 57 levels. Its mean over the 30 of them from 0.1 to 5.9 km AGL (`VAD mean 0.1–5.9 km AGL (30 levels):
from 218° at 19.7 m/s`) is the default storm motion.

### Range folding

3. Press **⇧V** for raw velocity and zoom out.

![Range folding in raw velocity](img/11e-ktlx-range-folding.png)

*Figure 11.12. KTLX 0.5° raw velocity (`VRADH (VEL)`), 20:08 UTC, NI 26.1 m/s: "aliased beyond ±26.1 m/s". The
purple streaks to the north-north-east and south-south-west are range-folded gates: the Doppler cut's short
unambiguous range lets echo from distant storms overlay these gates, and the radar flags them.*

RadarView keeps range-folded gates as their own pixel state. They have no velocity value: they are not
dealiased, not used by the shear and caliper tools, and are drawn purple, never as data. Where a feature you care
about is covered by purple, look at another elevation or the next volume: where folding falls depends on the cut's
PRF and on where the distant echo is.

S-band data like this has little attenuation, so the C-band caveats of the other cases do not apply. There is no
lightning overlay for US radars.
