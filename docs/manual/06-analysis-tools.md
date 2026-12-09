# 6. Analysis tools

> RadarView supports a specialist's judgement and is not a warning product.

The analysis tools measure things a forecaster would otherwise estimate by eye: the true velocity behind
aliased data, the strength of a couplet, the wind profile, the height of a core, a cell's track and trend. Each
tool states how far to trust its result. This chapter explains how to read that statement, and where each tool
fails.

Everything here is computed in the background for every loaded volume ("analysis of 5 volumes in 2233 ms (off
the frame path)" in the log). While a volume is still being analysed, a derived view says so ("… is being
computed (N volumes queued)").

The figures in this chapter come from the fixture cases of chapter 11.

## Dealiasing

**What it computes.** VRADDH, the dealiased radial velocity of every sweep; VCONF, the confidence in each gate's
fold (0–100 %); and VFOLD, the number of 2·NI intervals added at each gate. The method:

1. Dual-PRF outlier correction on dual-PRF sweeps.
2. Region-based unfolding per sweep (after Py-ART's region-based dealiaser): gates in the same velocity band
   form regions, and regions are joined in order of the longest shared boundary.
3. Anchoring of each connected area to a reference wind: a VAD from the volume's high-Nyquist sweeps.
4. Refinement against validated references: a *coincident* high-NI sweep at almost the same elevation (FMI's
   0.4° Doppler sweep for the 0.3° low-PRF sweep), other elevations adjusted for the wind change with height,
   and the previous volume's result.
5. A per-gate confidence: the weighted share of reference votes that agree with the chosen fold.

Fill rays (rays whose every gate holds one value at the Nyquist limit, as in FMI's 2009 125 m dual-PRF sweeps)
are ignored. A sweep that fails input checks is never used as a reference.

If the file carries its own VRADDH, RadarView tests it. A trusted provider field is shown as it is. A rejected one
is replaced, and the title says so: `provider VRADDH rejected · conf 94 % · refined vs 0.4°`.

**How to use it.** Press **V**: dealiased velocity is the default. **⇧V** shows the raw field. **⇧O** shows
VCONF and **⇧F** shows VFOLD. **⌥⇧D** opens the dealiasing details panel. **Analysis ▸ Chain Dealiasing to the
Previous Volume** (on by default) lets the previous volume's result vote on the low-NI sweeps. **⌥⇧V** dims
gates with VCONF below 50 % in VRADDH and SRV.

**Reading its reliability.** The title-strip pill grades each sweep:

| Pill | Means |
|---|---|
| `dealias good 93 %` | no problem found; 93 % is the mean gate confidence |
| `dealias FAIR · …` | usable with care; the reason follows, for example `low NI, no coincident high-NI reference; previous volume used` |
| `dealias POOR · …` | do not quote velocities from this sweep without checking them; for example `low NI, no coincident high-NI reference, no previous volume` |

The grade falls to FAIR when the mean confidence is below 75 %, more than 10 % of gates are unresolved
(confidence below 50 %), the sweep has a low Nyquist velocity (below 25 m/s) without a coincident reference but
with a previous volume, or an input check found a problem. It falls to POOR below 50 % mean confidence, above 25 %
unresolved, or for a low-NI sweep with neither a coincident reference nor a previous volume. A provider field that
RadarView kept is graded good.

![Dealiasing details panel](img/06-dealias-panel.png)

*Figure 6.1. The dealiasing details of Paula's 14:05 UTC volume (⌥⇧D). One line per sweep: Nyquist velocity,
grade, mean confidence, unresolved and unfolded fractions, and the references used. The low-NI (7.6 m/s) sweeps
at 0.3°, 0.5°, 0.7° and 1.5° were refined against a coincident sweep and graded GOOD: the high-NI 0.4° or 2.0°,
or for 0.7° the 0.5° sweep (itself refined against 0.4°). 3.0°, 5.0° and 9.0° have no coincident high-NI sweep
and are FAIR, with the previous volume used. The lower block reports the LLSD confidence mask per sweep. The last
two lines give the freezing level in use (here the bright-band estimate, 3.42 km at 50 % confidence) and the echo
top that POH and VIL density are computed from.*

![VCONF](img/06-vconf.png)

*Figure 6.2. VCONF of the 0.3° sweep at 14:05 UTC. Most of the echo is above 75 % (light blue). The red and
orange patches (below 50 %) north-east of the radar near Pudasjärvi, along the edge of the echo near
Puolanka, and south-west of Oulu are where the dealiased field may be off by 2·NI. The title adds `provider VRADDH rejected · conf 94 % · refined vs 0.4°`.*

![VFOLD](img/06-vfold.png)

*Figure 6.3. VFOLD of the same sweep. Grey is 0 (unchanged); oranges and reds are +1 to +4 folds, blues −1 to
−4. The bands follow the wind field: about 15 m/s per fold at NI 7.6 m/s.*

**Model wind as a first guess.** With an environment loaded (chapter 2), Analysis ▸ Environment ▸ Dealiasing
First Guess (Model Wind) adds the model's wind at the radar, projected on each beam, as a reference: **Where the
VAD Has No Reference** extends the volume's own VAD profile with the model above and below the heights it
covers; **Instead of the VAD References** anchors every sweep to the model. It is off by default. The details
panel names it: `first guess: model wind of ERA5 0.25° at the radar, 15:05Z projected on the beams (where the
VAD has no reference)`.

It helps where the VAD is shallow, typically clear air near the radar under a deep storm. Measured on the last
volume of five cases (grades, mean confidence and unresolved gates of the low-NI sweeps; off → where the VAD has
no reference):

| Case | Effect |
|---|---|
| Kuopio 28 June 2009, 15:05 (VAD 0.2–2.0 km AGL) | 3.0°: 85 → 95 %, 14.3 → 5.3 % unresolved; a band 50–90 km east of the radar at 3.5–5 km height changes sign. The high-NI 4.0° sweep shows it outbound, as with the first guess: without it the band was off by 2·NI. 1.5°: 1.2 → 4.7 % unresolved. Grades unchanged (FAIR). |
| Ahti 21 June 2021, 11:45 | 3.0°: 8.0 → 2.0 % unresolved, 5.0°: 5.0 → 2.2 %; the band west of Lumijoki agrees with the high-NI 2.0° sweep. Grades unchanged. |
| Paula 22 June 2021, 14:05 | folds unchanged; 1.5°: 1.8 → 2.4 % unresolved. |
| Trombi 16 August 2026, 13:30 (NI 7.6 m/s) | folds unchanged except ≤ 0.1 % of gates; 3.0°: 3.6 → 1.8 %, 0.7°: 2.5 → 2.9 % unresolved. |
| Moore 20 May 2013, 20:08 (NI ≥ 26 m/s) | no change. |

Use it when the dealiasing panel shows FAIR upper low-NI sweeps with many unresolved gates and the VAD stops
low; compare with a high-NI sweep where the volume has one. Confidence is partly the model's own vote: a higher
VCONF with the first guess is not proof by itself.

**Failure modes.**

- Low-NI sweeps without a coincident high-NI sweep can be off by a whole 2·NI over a large area. The first
  volume of a run has no previous volume, so its upper low-NI sweeps are often POOR (Paula 14:00: 3.0°, 5.0°
  and 9.0° POOR).
- Isolated echo with no connection to the rest of the field can be anchored wrongly.
- A small intense vortex can be "smoothed away" if it is smaller than the regions the unfolder joins. Check a
  couplet in the raw field (**⇧V**) as well.
- 125 m dual-PRF sweeps (FMI 2009 and similar) are noisy: dual-PRF errors read 25–56 m/s where the low-PRF
  sweep gave 15–22 m/s. Treat strong signatures that appear only on them as suspect.

## Storm-relative velocity and storm motion

**What it computes.** SRV = dealiased velocity minus the radial component of a storm motion vector. It
removes the storm's own translation, so rotation and convergence stand out.

**How to use it.** Press **S**. The storm motion comes from one of three choices (Analysis ▸ Storm Motion):

| Keys | Storm motion |
|---|---|
| ⌥⇧M | VAD mean wind of each volume, over the levels 0–6 km above the radar. It is used only when the VAD levels reach 4 km AGL. A mean of the lowest kilometres is not a storm motion |
| ⇧M | the tracked motion of the cell under the cursor |
| ⌥M | enter a motion: direction from (degrees) and speed (m/s), for example `240/12`; `vad` returns to the VAD mean |
| menu | **Bunkers Right Mover (Model)**, **Bunkers Left Mover (Model)**, **Model Mean Wind 0–6 km**: from the environment (chapter 2), per volume time |

When the VAD does not reach 4 km AGL it is not a storm motion. If an environment is loaded, the model's 0–6 km
mean wind takes its place and the label says so: `model mean wind 0–6 km AGL (ERA5 0.25° at the radar 15:05Z;
higher): from 321° at 6.9 m/s — VAD default not usable: VAD mean 0.2–2.0 km AGL (10 levels) is too shallow
(needs levels to 4 km AGL)`. Without an environment there is no default motion and SRV is not computed: the view tells you
to set one with ⌥M or ⇧M, or to fetch the environment. The VAD mean is labelled with the layer it really covers,
for example `VAD mean 0.2–2.0 km AGL (10 levels)`.

The Bunkers motions (Bunkers et al. 2014 over the effective inflow layer when the model has one, else Bunkers
et al. 2000 over 0–6 km) are labelled with their source, time, layer and reliability, for example
`Bunkers right (ERA5 0.25° at the radar 20:08Z, effective layer; moderate): from 251° at 23.9 m/s` (Moore,
20 May 2013; the Norman 17Z sounding gives 255°/20.9 m/s). They describe the model's
environment at the radar, not the storm: a supercell's real motion can differ by several m/s. A tracked cell's
motion (**⇧M**), when there is one, is measured.

![Storm-relative velocity](img/06-srv.png)

*Figure 6.4. SRV of the Ahti cell, 21 June 2021 11:40 UTC, with the cell's own tracked motion (from 229° at
19 m/s) entered. The VAD of this volume reaches only 3.9 km (3.8 km above the radar), short of the 4 km AGL it
needs, so it does not give a default motion. Look at
Oulu and Oulunsalo: inbound (blue) south of Oulu next to outbound (red) to its north-west.*

**Reading its reliability.** SRV inherits the dealiasing grade (the pill is the same). The motion is shown in
the VAD panel and in the messages ("storm motion from 229° at 19.0 m/s (entered)").

**Failure modes.** A wrong storm motion adds a uniform bias along each radial. It does not create or remove a
couplet's ΔV, which is invariant to the motion, but it changes how a pattern looks. Vrot from the caliper does
not depend on the motion.

## Azimuthal shear and divergence (LLSD)

**What it computes.** ASHR (azimuthal shear, positive for cyclonic rotation) and RSHR (radial divergence,
positive where flow diverges along the beam), by linear least-squares derivatives (Smith and Elmore 2004; as in
MRMS rotation tracks). At each gate a plane is fitted to the velocities in a kernel of fixed physical size
(2.5 km across the beam × 0.75 km along it), so the estimate does not change with range just because the
gates get wider. Units are m/s/km (10⁻³ s⁻¹). For solid-body rotation ASHR equals the angular velocity (half
the vertical vorticity).

**How to use it.** **⇧A** for ASHR, **⇧D** for RSHR. **⌥⇧A** cycles the confidence mask: auto (on below NI
25 m/s) → on → off. With the mask on, gates with dealiasing confidence below 50 % are left out.

**Reading its reliability.** The title says whether the mask was on and how many gates were repaired, for
example `confidence mask off · 2 gates fold-repaired`. A gate more than 1.5·NI from the median of its 5 × 5
neighbours, and close to a whole number of 2·NI from it, is moved by that number before fitting. The
dealiasing details panel lists the mask per sweep ("mask on, 3214 low-confidence gates left out, 411
fold-repaired").

![Azimuthal shear](img/06-ashr.png)

*Figure 6.5. ASHR at 0.5°, KTLX, 20 May 2013 20:08 UTC. The yellow blob west of Moore is above +10 m/s/km, the
top of the colour range: the Moore tornado's parent circulation. Blue (anticyclonic) shear lies just south of
it.*

**Failure modes.** A remaining dealiasing error becomes a line of false shear twice the kernel wide. On raw,
aliased data every fold line is a false shear line; LLSD uses dealiased velocity whenever it is trusted.

## Couplet caliper

**What it computes.** For a velocity couplet on one sweep: the strongest outbound and inbound gates, and

- **Vrot** = (V_out − V_in) / 2, the NWS convention;
- **ΔV** = V_out − V_in;
- **separation**: the ground distance between the two gates; **shear** = ΔV / separation;
- range and beam-centre height (MSL) at the midpoint;
- **sense**: cyclonic or anticyclonic for a couplet across the beam; convergent or divergent for one along
  the beam;
- for each extreme: its velocity, its fold number and its dealiasing confidence.

**How to use it.** Press **⇧R**, then on a velocity PPI either click near a couplet (the caliper searches
within 4 km of the click) or drag from one gate to another. Several calipers can be on the map; **⌥R** removes
them. The caliper is measured on the sweep you see, on the quantity you see (VRADDH, SRV or raw VRADH).

The label reads, line by line:

```
Vrot 40.1 m/s · ΔV 80.2 m/s
separation 0.97 km · shear 82.5 m/s/km
range 26.7 km · beam centre 0.66 km MSL
cyclonic · VRADDH 0.5°
out +23.5 m/s · fold +0 · conf 98 %
in -56.7 m/s · fold -1 · conf 45 %
! an extreme gate has low dealiasing confidence (45 %): it may be off by 2·NI
```

**Reading its reliability.** The warnings (lines starting with `!`) are the reliability statement:

| Warning | Means |
|---|---|
| `an extreme gate has low dealiasing confidence (N %): it may be off by 2·NI` | one extreme may be wrong by a whole fold; check it in the raw field |
| `convergent (extremes along the beam): not rotation, Vrot does not apply` | the extremes lie along one radial. The title then reads `CONVERGENT — not rotation · ΔV …` and gives no Vrot |
| `125 m dual-PRF sweep: noisy (read 25–56 m/s where low-PRF gave 15–22)` | do not trust strong values from this sweep alone |
| `raw velocity (not dealiased): aliasing may corrupt ΔV` | you measured on raw velocity with NI below 25 m/s |
| `within 20 km of the radar: few gates across, beam near the ground clutter` | close-range measurement |

Also compare the separation with the beam width at that range: a couplet narrower than about two beam widths is
under-sampled, and its Vrot is underestimated (Wood and Brown 1997). At 27 km a 1° beam is about 0.5 km wide,
so the KTLX couplet below (0.97 km) is at that limit.

![Couplet caliper on the Moore tornado](img/06-caliper.png)

*Figure 6.6. Caliper on KTLX 0.5° VRADDH, 20:08 UTC: Vrot 40.1 m/s, ΔV 80.2 m/s over 0.97 km, beam centre 0.66
km MSL. The inbound extreme (−56.7 m/s, fold −1) has only 45 % confidence, and the caliper says so. Measured on
raw velocity instead, the same couplet gives Vrot 26.0 m/s (ΔV 52.0 m/s), because the inbound gate is aliased.
The purple area at the lower right is range-folded data.*

**Failure modes.**

- A dealiasing error at one extreme changes Vrot by NI. That is why each extreme carries its own fold and
  confidence.
- Fill rays or dual-PRF errors can produce a convincing but false couplet. Check the raw field and the adjacent
  sweeps.
- A pair of extremes along one radial is convergence or divergence, not rotation. The caliper refuses to give a
  Vrot for it.

## VAD wind profile

**What it computes.** A velocity–azimuth display profile (Browning and Wexler 1968): for each sweep and 1 km
range ring a sine fit to the dealiased velocity, aggregated into 200 m layers. Rings with too few gates or too
large azimuth gaps are rejected. From the profile comes the mean wind over 0–6 km above the radar, labelled with
the layer it actually covers. Claude's `vad_profile` tool (chapter 10) also gives the bulk shear from the lowest
level to 1, 3 and 6 km AGL; the window does not show shear.

**How to use it.** **⇧H** opens the wind profile panel: a hodograph of the current volume (dots at 1, 3, 6 and 9
km AGL; × the storm motion; the speed rings are labelled on the diagonal the trace and the × leave free) and a
time–height plot of wind barbs (knots: pennant 50, barb 10) for all loaded volumes. A short dashed line in a
column marks the top of that volume's scan: the beam of its highest sweep at the VAD's outer range (40 km). A
column that ends there ends because of the scan strategy, not the wind: at Utajärvi the 14:00 volume scans up to
45° and reaches 11.5 km, while the 14:05 and 14:10 volumes stop at 9° and so near 6.5 km.

![VAD wind profile panel](img/06-vad-panel.png)

*Figure 6.7. Paula, 14:00–14:10 UTC: the hodograph at 14:10 (32 levels) and the barbs. The storm motion line at
the bottom says where the motion came from; here it was entered by hand (`from 230° at 21.0 m/s (entered)`).*

**Reading its reliability.** The number of levels and their height range are the first check: a profile with
levels only below 2 km says nothing about deep-layer shear, and its mean is not used as a storm motion. In
`vad_profile`, bulk shear is null when the lowest level is above 0.5 km AGL or when the levels do not reach the
target height.

**Failure modes.** The VAD assumes uniform wind over each ring. It fails in convection, at fronts and near
the radar in complex terrain. It needs scatterers all around the radar (sparse in clear-air winter). Birds and
insects bias it. On volumes with only low-NI sweeps the VAD and the dealiasing are not independent: the
dealiaser anchors on a VAD.

## Quasi-vertical profile (QVP) and the freezing level

**What it computes.** A QVP (Ryzhkov et al. 2016): the azimuthal mean of each moment per range bin of one
high-elevation sweep, plotted against beam-centre height. Reflectivity and ZDR are averaged in linear units,
PHIDP as a circular mean, others as plain means; undetect gates are left out.

From the QVP, RadarView estimates the **freezing level**: the top of the melting-layer signature (an RHOHV dip
with a reflectivity or ZDR peak), with a confidence from 0 to 100 %. Only an estimate with at least 50 %
confidence is used.

**How to use it.** **⇧Q** opens the QVP panel. **⌥⇧Z** (Analysis ▸ Freezing Level for POH…) enters your own
freezing level in km above sea level; it applies to every volume of the session and wins over everything else.
Leave it empty to use the precedence below.

**Which freezing level is used.** Every product that needs one (POH, the ZDR-columns preset of the 3D view,
captions, Claude's tools) takes it in this order:

1. your value (**⌥⇧Z**);
2. the model of the environment (chapter 2) at the volume's time: with ERA5, each cell takes the 0 °C height
   at its own centroid from the model's grid, and titles give the value at the radar; with other models, the
   profile at the radar. If you choose **Analysis ▸ Environment ▸ Freezing Level from the Nearest Sounding**,
   the nearest sounding is used here instead;
3. the radar's bright-band estimate, when its confidence is at least 50 %.

The others are shown as cross-checks with their differences in the environment panel
([Figure 6.9](#environment-panel-and-isotherms)):

```
freezing level 2.98 km MSL — ERA5 0.25° 15:00Z, ±0.1 km typical, higher reliability, worse near storms
cells take the model's 0 °C surface at their centroid (2.49–3.14 km MSL within the radar's reach)
cross-check: 2.90 km MSL — Jyvaskyla Airport 18Z sounding, ±0.1 km typical, higher reliability, 102 km away, 3.0 h later (-0.07 km)
```

![QVP panel](img/06-qvp-panel.png)

*Figure 6.8. QVP of the 9.0° sweep, Paula 14:12 UTC. The melting layer shows near 3 km AGL: a ZDR peak, an
RHOHV dip and a small reflectivity peak. The app's estimate for this period is 3.42 km with 50 % confidence,
just enough to be used.*

**Reading its reliability.** The freezing level in use is stated with its source: "2.8 km (yours)", "3.42 km:
bright band, confidence 50 %", or "none (no RHOHV): POH undefined".

**Failure modes.** A QVP is a ring average. At 9° elevation, 3 km of height lies about 19 km from the radar. It
describes widespread precipitation around the radar, not a convective core, and fails when echo is scattered.
In winter the melting layer may be below the lowest profiled height ("below profile"). Single-polarisation data
(Kuopio 2009) has no bright-band estimate: fetch the environment (**⌥⇧E**) or enter a value. A model freezing
level describes a grid box: next to a storm, the real 0 °C level can be a few hundred metres off ("worse near
storms").

## Environment panel and isotherms

**What it shows.** **⇧E** (Analysis ▸ Environment ▸ Environment Panel) opens the environment of the shown volume
(chapter 2 describes where it comes from):

- the source and why it was chosen; the valid time, the interpolation between model hours, the distance from
  the radar and the model's ground height; the grid size ("values describe a 31 km area, not a storm's
  updraught");
- the freezing level in use with its cross-checks (as in the previous section);
- the 0, −10 and −20 °C heights, the wet-bulb zero (low reliability) and the lifting condensation level (LCL),
  each with its typical error;
- a skewed temperature–height chart (temperature red, dew point green, soundings dashed, the three isotherms
  marked) and a hodograph of the model wind 0–10 km above ground (red 0–3 km, yellow 3–6 km, blue 6–10 km) with
  the radar's VAD levels as circles, the Bunkers motions (R, L), the 0–6 km mean wind (M) and the SRV motion
  in use (S, ringed);
- shear 0–1, 0–3 and 0–6 km with the layer used, the 0–6 km mean wind, the Bunkers motions, storm-relative
  helicity 0–1 and 0–3 km; CAPE and CIN (surface-based, mixed-layer, most-unstable), marked fragile;
- the nearest soundings, each beside the model with its distance, time offset and the differences
  (sounding − model);
- the 0 °C height range over the radar's reach (ERA5), the download size and the credits.

When nothing is fetched yet, the panel states why and has **Fetch** (and **Cancel** while fetching).

![Environment panel](img/06-environment-panel.png)

*Figure 6.9. The environment of the Kuopio volume of 28 June 2009, 15:00 UTC (⇧E). ERA5 is the only source for
that date: MEPS keeps only the current runs (the dates in the reason are those of the day the image was made) and
Open-Meteo has no pressure levels before 2021. At the radar the model puts 0 °C at 2.98 km, −10 °C at 4.58 km and
−20 °C at 6.06 km, marked on the T/Td chart. The Jyvaskyla Airport 18Z sounding, 102 km away and 3 hours later, is
listed beside the model: 0 °C 2.90 km, 0.07 km lower. The VAD reaches only 2.0 km above the radar, so the SRV
motion in use is the model's 0–6 km mean wind, from 321° at 6.9 m/s: in the hodograph the ringed S lies on M.
CAPE is 549 J/kg at most, low reliability.*

**Isotherms.** **⌥I** (Analysis ▸ Environment ▸ Isotherms 0/−10/−20 °C) draws the three isotherms: lines with
labels in vertical sections, translucent levels in the 3D view, and lines in Claude's time–height images
(`column_history`). With ERA5 the section lines slope with the model's grid, sampled every 2 km along the
section ("0 °C 2.85–3.02 km (ERA5 0.25°, sloping)"); where the height varies by less than 50 m along the section
the label gives one value. Without the model's grid they are flat at the profile's height. While they are shown,
images carry the data credit, for ERA5 "Contains modified Copernicus Climate Change Service information" with the
year.

![Isotherms in a section](img/06-isotherms-section.png)

*Figure 6.10. Isotherms (⌥I) in a south–north section through the Kuopio storm at 15:00 UTC, 35–67 km north of
the radar (south at the left). Along these 31 km the model's heights vary by less than 50 m, so the lines look
flat: 0 °C at 2.93 km, −10 °C at 4.56 km and −20 °C at 6.03 km, slightly lower than at the radar (Figure 6.9).
Echo of 50 dBZ and more (crimson to pink) reaches from below the 0 °C line, through the −10 °C line, to above
the −20 °C line at 6.3–7 km, about 9–17 km along the section. The PPI's credit line names ERA5 as the source of
the isotherms.*

**Dealiasing first guess.** Analysis ▸ Environment ▸ Dealiasing First Guess (Model Wind) gives the dealiaser the
model wind profile at the radar, projected on each beam: **Off** (default), **Where the VAD Has No Reference**
(the model wind only fills heights the volume's own VAD does not reach), or **Instead of the VAD References**.
The dealiasing panel names the source of the first guess. See the dealiasing section for when it helps.

**Failure modes.** The model is not the storm: near convection the 0 °C level, the low-level wind and CAPE
differ from a 31 km grid box. A sounding 100 km and three hours away describes another air mass as often as
the same one: read the differences, do not average them.

## Cells, tracks and trends

**What it computes.** Storm cells by 3D region growing in native polar geometry (as SCIT and TITAN do on other
grids): gates at or above a threshold (35, 40 or 45 dBZ), connected within a sweep and between sweeps whose
footprints overlap. For each cell: maximum reflectivity and its height, the 18 and 45 dBZ echo tops (ET18, ET45),
VIL, VIL density (VILD), POH, the largest caliper Vrot inside it, and its motion. Cells are tracked from volume to
volume by footprint overlap after extrapolating their motion, with merges and splits. Motion is a least-squares
fit of the centroid track since the last merge or split.

**How to use it.**

| Keys | Action |
|---|---|
| ⇧C | cell outlines and tracks on or off |
| ⇧Z | threshold 35 → 40 → 45 dBZ |
| ⌥⇧C | cell table and trends panel |
| ⇧W | like-with-like trends (common sweeps only) on or off |
| ⇧L | follow the selected cell during the loop |
| ⇧M | use the cell's motion as the storm motion for SRV |

Click a row in the table to select a cell: the views centre on it and the 3D region frames it.

![Cells](img/06-cells.png)

*Figure 6.11. Cells at 35 dBZ in the Kuopio storm, 28 June 2009 14:55 UTC. Each cell has a white outline and a
track line; the selected cell (yellow) is labelled with its id, maximum Z and VIL: `0 · 64 dBZ · VIL 39`.*

![Cell table and trends](img/06-cell-panel.png)

*Figure 6.12. The cell table and the trends of cell 0 over six volumes (14:30–14:55 UTC). Freezing level 3.0 km
entered by hand. A hollow marker is an open top (no sweep above, so a lower bound): here ET18 from 14:40 on.
The footer names the sweeps used for like-with-like trends.*

The table columns:

| Column | Meaning |
|---|---|
| Cell | the track id |
| Rank | order by VIL, then max Z, the 45 dBZ top and volume for ties (the table header says "by VIL"); a simple ordering, not a severity rating |
| Max Z, Z ht km | the maximum reflectivity and the beam-centre height (MSL) where it is |
| ET45 km | 45 dBZ echo top (MSL); `8.8+` means an open top: at least 8.8 km |
| VIL | kg/m² |
| VILD | VIL density, g/m³, per column: VIL / interpolated 18 dBZ echo top, from the column with the most VIL that has such a top; blank only when no column of the cell has one |
| POH | probability of hail, % (needs a freezing level) |
| Vrot | the largest rotational caliper Vrot whose midpoint lies in the cell in that volume; "—" if none |
| Motion | direction the cell moves *from*, and speed: `338° 10 m/s` |

**Reading its reliability.**

- Echo tops step with the gaps between elevations, are too high at long range (the beam is wide) and too low
  near the radar (cone of silence). An open top is marked `+` in the table and hollow in the trends.
- VIL depends on which sweeps exist. FMI alternates scan strategies, so a time series can show a 15-minute
  sawtooth that is not in the storm. Like-with-like (⇧W, on by default) recomputes every volume from the sweeps
  common to all; the panel footer lists them.
- C-band attenuation behind intense cores lowers everything measured there.
- The thresholds come from the literature and are not tuned for C band.

**Failure modes.** Cells touching through weak bridges merge; raise the threshold. A merge or split restarts
the motion estimate, so a new cell has no motion ("—").

In Figure 6.12 cell 0 has ET45 5.9 km and POH 100 %. Both are right: ET45 is the beam top of the highest gate at
45 dBZ or more (the 5.0° tilt), while POH takes the 45 dBZ top interpolated between tilts (next section). Over the
core the 9.0° tilt, 4 km higher at 55 km range, still measures 44–46.5 dBZ, so 45 dBZ reaches about 8.8 km:
H45 − H0 ≈ 5.8 km with H0 3.0 km, and POH is clipped to 100 %. Claude's `list_cells` gives that top
(`poh_echo_top_45_km_msl`) and flags a gap of over 1 km.

## Echo top, VIL, VIL density and POH

**What they compute.**

- **Echo top** (plan view, **E**): from the highest sweep down, the first gate at or above the threshold
  (default 18 dBZ; scroll to change it in 2 dB steps). The gate needs a neighbour along the ray also above the
  threshold, so a single-gate target (an aircraft, a mast) never sets a top; tops above 20 km are ignored.
  The plotted height is the top edge of that beam, above sea level. Where no higher sweep covers the column,
  the top is *open*: hatched, a lower bound.
- **VIL** (plan view, **L**; Greene and Clark 1972): the vertically integrated liquid from consecutive sweeps,
  with reflectivity capped at 56 dBZ against hail contamination, in kg/m². Undetect counts as no water; nodata
  breaks the column; nothing is extrapolated below the lowest or above the highest beam.
- **VIL density** (Amburn and Wolf 1997): VIL divided by the 18 dBZ echo top, in g/m³. The 3.5 g/m³ large-hail
  guide is from US data.
- **POH** (Waldvogel et al. 1979; Holleman 2001): 0.319 + 0.133 · (H45 − H0), clipped to 0–100 %, with H45 the
  45 dBZ echo top and H0 the freezing level, both in km. The relation is from Swiss and Dutch data; verify it
  locally.

VIL density and POH use the echo top *interpolated* between the two tilts around the threshold crossing
(Lakshmanan et al. 2013), not the beam-top height shown on the echo-top map. Where the tilt above is close, the
interpolated top is lower than the beam top, which adds half a beam width (over 1 km at 100 km, tens of per cent
of POH). Where the tilt above is far and still reads nearly the threshold, it is higher: FMI's 5.0° and 9.0°
tilts are 4 km apart at 55 km, and in the Kuopio storm at 14:55 the interpolated 45 dBZ top is 8.8 km against a
beam-top ET45 of 5.9 km. So the change from the beam top can move POH and VIL density either way. A gate above
that reaches the threshold but has no neighbour along the ray at it (the rule that keeps single-gate targets out
of the echo top) counts with its neighbours' value.

![Echo top](img/06-echotop.png)

*Figure 6.13. 18 dBZ echo top of the Kuopio storm at 14:55 UTC. The tallest part (about 10–12 km, pale) is
hatched: an open top, since no sweep above it covers the column at that range. The title reads `Echo top ≥ 18
dBZ (beam top)`.*

![VIL](img/06-vil.png)

*Figure 6.14. VIL at 14:55 UTC. The maximum (about 35–40 kg/m², orange) is the hail core south-west of
Lapinlahti.*

**Reading their reliability.** POH uses the freezing level of the precedence above, and says which one: the
cell panel's title and the dealiasing panel state it, for example "Freezing level for POH: 2.98 km MSL (ERA5 0.25°
15:00Z, ±0.1 km typical, worse near storms)", and the environment panel adds the cross-checks (Figure 6.9); with
ERA5 each cell uses the model's 0 °C height at its
centroid (Claude's `list_cells` reports it per cell as `poh_freezing_level_km_msl`). An error of 100 m in the
freezing level changes POH by about 1.3 percentage points. POH is undefined when there is no freezing level
("none … POH undefined; fetch an environment (⌥⇧E) or enter one (⌥⇧Z)"): blank rather than a guess. With a
bright-band estimate, the freezing level is as good as its confidence.

POH uses the 0 °C level only. The −10 °C and −20 °C heights (the environment panel, the isotherm overlay,
Claude's `vertical_profile` and `column_history`) are for reading: the hail-growth and charge-separation layers,
how high a ZDR column or a core reaches. No product in RadarView takes them as input yet.

## Couplet search, column history and other tools for Claude

Some analyses have no window yet. They are available to Claude through the MCP server (chapter 10):

- `find_couplets`: search a radius and time range for rotational and convergent couplets on every sweep, each
  with a reliability (higher, moderate, low) and the reasons;
- `column_history`: reflectivity per sweep and time above one point, with a "new updraft" cue (the first echo
  aloft before it reaches the lowest beam) and an edge-sensitivity mark;
- `local_wind_profile`: a wind profile from the velocities near one point;
- `lightning_summary`, `surface_obs` and the lightning per cell in `cell_track`.

The worked examples in chapter 11 use them.

> RadarView supports a specialist's judgement and is not a warning product.
