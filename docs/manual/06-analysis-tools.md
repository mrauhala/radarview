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
6. A cross-check of large folds: on a low-NI sweep, a gate unfolded by three or more intervals is left out of
   VRADDH when another validated sweep within 0.5° of elevation sees it a fold or more away and none agrees. This
   catches small patches beyond the end of the coincident sweep's echo, which have nothing else to check them.

Fill rays (rays whose every gate holds one value at the Nyquist limit, as in FMI's 2009 125 m dual-PRF sweeps)
are ignored. A sweep that fails input checks is never used as a reference.

If the file carries its own VRADDH, RadarView tests it. A trusted provider field is shown as it is. A rejected one
is replaced, and the title says so: `provider VRADDH rejected · conf 94 % · refined vs 0.4°`.

**How to use it.** Press **V**: dealiased velocity is the default. **⇧V** shows the raw field. **⇧O** shows
VCONF and **⇧F** shows VFOLD. **⌥⇧D** opens the dealiasing details panel. **Analysis ▸ Chain Dealiasing to the
Previous Volume** (on by default) lets the previous volume's result vote on the low-NI sweeps. **⌥⇧V** dims
gates with VCONF below 50 % in VRADDH and SRV, in every view that shows them: the PPI, sections, CAPPI, MAX,
composites, 3D and the gate loupe. The title of each dimmed view says `conf < 50 % dimmed` where it fits.

**How dimming combines.** A pixel made from several gates is no more reliable than the least reliable of them.
An interpolated pixel, a slab or layer mean, a composite mean and a 3D sample between voxels are dimmed if any
gate that contributed is below 50 %. A maximum, a minimum or a nearest pixel shows one gate and is dimmed if
that gate is. Interpolation never turns a low-confidence gate into a clean pixel. (Velocity itself is never
interpolated between sweeps; the rule shows in slabs, MAX layers, composites and 3D.) A view of a volume without
VCONF dims nothing and does not claim to.

**Reading its reliability.** The title-strip pill grades each sweep:

| Pill | Means |
|---|---|
| `dealias good 93 %` | no problem found; 93 % is the mean gate confidence |
| `dealias FAIR · …` | usable with care; the reason follows, for example `low NI, no coincident high-NI reference; previous volume used` |
| `dealias POOR · …` | do not quote velocities from this sweep without checking them; for example `low NI, no coincident high-NI reference, no previous volume` |

The grade falls to FAIR when the mean confidence is below 75 %, more than 10 % of gates are unresolved
(confidence below 50 %), the sweep has a low Nyquist velocity (below 25 m/s) without a coincident reference but
with a previous volume, an input check found a problem, or more than 0.5 % of the gates are left out as folds of
three or more at low confidence (the details panel says how many of them other elevations contradicted). It falls
to POOR below 50 % mean confidence, above 25 % unresolved, or for a low-NI sweep with neither a coincident
reference nor a previous volume. A provider field that RadarView kept is graded good.

![Dealiasing details panel](img/06-dealias-panel.png)

*Figure 6.1. The dealiasing details of Paula's 14:05 UTC volume (⌥⇧D). One line per sweep: Nyquist velocity,
grade, mean confidence, unresolved and unfolded fractions, and the references used. The low-NI (7.6 m/s) sweeps
at 0.3°, 0.5°, 0.7° and 1.5° were refined against a coincident high-NI sweep, 0.4° or 2.0°, and graded GOOD.
0.7° is first anchored to 0.5°, the nearest elevation already dealiased, and then refined against 0.4°; the line
under it says so. Lines such as `278 gates unfolded by ≥ 3 left out: the other elevations within 0.5° disagree`
count the gates the cross-check of large folds (step 6) took out of VRADDH. 3.0°, 5.0° and 9.0° have no
coincident high-NI sweep and are FAIR, with the previous volume used. The lower block reports the LLSD confidence
mask per sweep. The last two lines give the freezing level in use (here the bright-band estimate, 3.42 km at 50 % confidence) and the echo
top that POH and VIL density are computed from.*

![VCONF](img/06-vconf.png)

*Figure 6.2. VCONF of the 0.3° sweep at 14:05 UTC. Most of the echo is above 75 % (light blue). The red and
orange patches (below 50 %) north-east of the radar near Pudasjärvi, along the edge of the echo near
Puolanka, and south-west of Oulu are where the dealiased field may be off by 2·NI. The title adds `provider VRADDH rejected · conf 94 % · refined vs 0.4°`.*

![VFOLD](img/06-vfold.png)

*Figure 6.3. VFOLD of the same sweep. Grey is 0 (unchanged); oranges and reds are +1 to +4 folds, blues −1 to
−4. The bands follow the wind field: about 15 m/s per fold at NI 7.6 m/s.*

With dimming on, the gates that VCONF marks below 50 % fade towards grey wherever the velocity is drawn. Figure
6.4 shows it in a section, where the upper low-NI sweeps of a first volume are least sure; on the command line it
is `--analysis dim`.

![Low-confidence dimming in a velocity section](img/06-dim-section.png)

*Figure 6.4. Low-confidence dimming (⌥⇧V) in Paula's first volume, 14:00 UTC: A, the 0.3° VRADDH; B, a section
110 km along 40° from Utajärvi, nearest sampling. The dark grey and brownish blocks in B are gates below 50 %
confidence, dimmed: at 2.7–5.9 km, 48–62 km along the line (the 3.0° and 5.0° sweeps, both POOR in this volume),
and at 1.2–1.9 km, 72–77 km along. Dimming applies to values beyond the colour range too: part of the yellow
(above +32 m/s) at 1.1–1.7 km near 68 km is olive. The hatched block at 1.3–2.5 km, 83–96 km along, is nodata:
0.7° gates with VCONF 13–24 % that the cross-check of large folds left out of VRADDH (the raw VRADH there is
measured). The titles here are too narrow for `conf < 50 % dimmed`; the credit line says `Low-confidence
dealiased gates (VCONF < 50 %) dimmed in A, B`.*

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

*Figure 6.5. SRV of the Ahti cell, 21 June 2021 11:40 UTC, with the cell's own tracked motion (from 229° at
19 m/s) entered. The VAD of this volume reaches only 3.9 km (3.8 km above the radar), short of the 4 km AGL it
needs, so it does not give a default motion. Look at
Oulu and Oulunsalo: inbound (blue) south of Oulu next to outbound (red) to its north-west.*

**Reading its reliability.** SRV inherits the dealiasing grade (the pill is the same). The motion is shown in
the VAD panel and in the messages ("storm motion from 229° at 19.0 m/s (entered)").

**A motion belongs to its event.** A motion you enter (**⌥M**) or take from a cell (**⇧M**) belongs to the event
loaded when you set it. Opening another event (File ▸ Open Event…, a saved event, or Claude's `open_event`) clears
it back to the VAD mean, and the status line says so: "storm motion 229°/19 m/s (entered) from the previous event
cleared". Another event means no radar in common with that event, or a span that does not overlap it. The same
event opened again, or with a radar added, keeps the motion. A saved event that stored a motion restores its own
with its view. A model motion (Bunkers, model mean wind) is a rule applied to each event's environment, so it stays.

**Failure modes.** A wrong storm motion adds a uniform bias along each radial. It does not create or remove a
couplet: the motion's radial component differs little between two nearby gates, so ΔV hardly changes, but it
changes how a pattern looks. Vrot from the caliper hardly depends on the motion, though the shifted values can
make the caliper pick other extreme gates: on the Moore couplet of Figure 6.7 it gives Vrot 40.1 m/s over 0.97 km
on VRADDH and 39.9 m/s over 0.84 km on SRV (the VAD mean motion, from 218° at 19.7 m/s).

## Azimuthal shear and divergence (LLSD)

**What it computes.** ASHR (azimuthal shear, positive for cyclonic rotation) and RSHR (radial divergence,
positive where flow diverges along the beam), by linear least-squares derivatives (Smith and Elmore 2004; as in
MRMS rotation tracks). At each gate a plane is fitted to the velocities in a kernel of fixed physical size
(2.5 km across the beam × 0.75 km along it), so the estimate does not change with range just because the
gates get wider. Units are m/s/km (10⁻³ s⁻¹). For solid-body rotation ASHR equals the angular velocity (half
the vertical vorticity).

**How to use it.** **⇧A** for ASHR, **⇧D** for RSHR. **⌥⇧A** cycles the confidence mask: auto (on below NI
25 m/s) → on → off. With the mask on, gates with dealiasing confidence below 50 % are left out.

**Analysis ▸ LLSD Kernel** switches between two kernels (also `--analysis shear-kernel=fine` for `--render-png`,
and `velocity.shear_kernel` in Claude's `set_view_state`):

- **standard** (the default): 2.5 km × 0.75 km, at least 3 rays and 3 gates, after a 3×3 median of the
  velocity.
- **fine**: 1.0 km × 0.5 km, at least 3 rays and 3 gates, without the median. Use it for couplets of 1–2 km.

The title gives the kernel at the view centre's range, for example `LLSD 2.7 × 0.8 km at 45 km` or
`LLSD fine 1.2 × 0.8 km at 45 km`; the probe gives `llsd_kernel_km` and `llsd_kernel`. For a Rankine vortex 1.5
km across (core radius 0.75 km) at 45 km, the peak ASHR as a share of the true Vmax/R is:

| Rays, gates | standard | fine |
|---|---|---|
| 0.5°, 250 m (NEXRAD super-resolution) | 49 % | 100 % |
| 1°, 250 m | 45 % | 72 % |
| 1°, 500 m (FMI's low sweeps) | 38 % | 63 % |

A vortex 3 km across reads within 6 % of the truth with either kernel. On 1° rays beyond about 24 km
the fine kernel is also 3 rays wide, the minimum, so there it differs from the standard one only by the missing
median. The cost is noise: each fit uses fewer gates, and without the median a single bad gate that the mask and
the fold repair let through goes straight into it. In uniform flow with ±2 m/s of noise per gate (0.5° rays, 250 m
gates, 45 km) the spread of ASHR is 1.2 m/s/km with the fine kernel against 0.34 with the standard one. Read a fine-kernel maximum
only where the velocity field around it is clean, and check it with the caliper.

**Reading its reliability.** The title says whether the mask was on and how many gates were repaired, for
example `confidence mask off · 2 gates fold-repaired`. A gate more than 1.5·NI from the median of its 5 × 5
neighbours, and close to a whole number of 2·NI from it, is moved by that number before fitting. The
dealiasing details panel lists the mask per sweep ("mask on, 3214 low-confidence gates left out, 411
fold-repaired").

![Azimuthal shear](img/06-ashr.png)

*Figure 6.6. ASHR at 0.5°, KTLX, 20 May 2013 20:08 UTC. The yellow blob west of Moore is above +10 m/s/km, the
top of the colour range: the Moore tornado's parent circulation. Blue (anticyclonic) shear lies just south of
it.*

**Failure modes.** A remaining dealiasing error becomes a line of false shear twice the kernel wide. On raw,
aliased data every fold line is a false shear line; LLSD uses dealiased velocity whenever it is trusted.

## Rotation tracks

**What it computes.** For every volume, the largest ASHR in a height layer over each point of a 1 km grid; then,
for each point, the largest of those values over a run of volumes, with the time of that volume. A mesocyclone
that moves leaves a swath, so its path and strength over an hour show in one map. This is the MRMS rotation
track (Smith and Elmore 2004; Miller et al. 2013), with MRMS's two layers:

- **0–2 km** (low level) and **3–6 km** (mid level). Heights are measured above the radar antenna, because the
  app has no terrain model. Around a radar on level ground this is height above the ground. Around a radar on a
  hill or a mast, the layer lies higher above the surrounding ground by the height of the antenna above it.
- A sweep counts at a point when its beam centre over that point lies in the layer (4/3-earth beam). Each sweep
  contributes one gate per point: the gate of the ray containing the point's azimuth, at the range over the point.
  ASHR is already a plane fit over about 2.5 × 0.75 km, so sampling it every 1 km misses little.
- **Cyclonic** is the largest value (positive: counter-clockwise rotation). **Anticyclonic** is the most negative
  value. Each sense is a separate track.

**Input.** The track uses the ASHR the analysis made for each volume (see the previous section). That ASHR comes
from dealiased velocity, with the confidence mask (**⌥⇧A**) and the LLSD kernel (Analysis ▸ LLSD Kernel) you
chose. Changing either recomputes the tracks. Raw velocity is never used without saying so. If a volume's shear
came from raw velocity because its dealiasing was not trusted, the caption says "velocity not dealiased in 2 of
13 volumes": every fold line of raw velocity is a line of false shear.

Some volumes scan the same elevation twice, within 0.25°: FMI's long-range scan at NI 7–8 m/s beside its Doppler
scan at NI 48 m/s, or NEXRAD's split cuts. In that case the scan with the higher Nyquist velocity is used within
its reach, and the other scan only beyond it. A maximum over sweeps takes the worst of them. On Kuopio,
2009-06-28, 45 km north of the radar, the 0–2 km track over 14:00–15:30 read 12.2 m/s/km (at 15:05) without this
rule. That value came from an island of gates of the 0.3° scan at NI 7.6 m/s, among gates the confidence mask had
removed. With the rule the point reads 3.0 m/s/km.

**Echo mask.** A gate counts only where its reflectivity (DBZH) is 20 dBZ or more; the caption says "echo ≥ 20
dBZ". At C-band this threshold keeps a hook echo and the weak edges of a supercell, where attenuation behind a heavy
core can lower the reflectivity by 10 dB or more. It also removes most clear-air echo from insects and birds (mostly
below 10–15 dBZ), whose velocities produce speckled shear. A higher threshold, as in S-band practice, removes more
dealiasing errors but also more real rotation at C-band. If a sweep has no reflectivity of its own, the mask reads
the sweep nearest in elevation within 0.25° (the other half of a split cut). If there is none, that sweep is not
masked, and the probe panel says so. The threshold cannot be changed.

**Near the radar.** Within 10 km of the radar nothing is sampled. The azimuthal derivative of the radial velocity
of a uniform wind is not zero: it is the wind across the beam divided by the range, 2 m/s/km at 10 km for a 20 m/s
wind. Over a loop, its maximum would draw a ring of false rotation around the radar.

**The window.** The track shown with a volume covers the radar's loaded volumes, from the first one up to the volume
shown. Stepping forward adds volumes and stepping back removes them, so a loop shows the track growing. To set the
span of the track, load that span (chapter 2). Each viewport keeps its own window, so two views of one radar at
different times show different tracks.

**How to use it.** **⌥⇧R** (**View ▸ Next Rotation Track**) steps the focused plan view through 0–2 km → 3–6 km →
back to what it showed. **View ▸ Rotation Track 0–2 km** and **View ▸ Rotation Track 3–6 km** show one layer
(choosing it again goes back). **View ▸ Anticyclonic Rotation Track** switches the focused track between the two
senses. **View ▸ Viewport Content ▸ Rotation track** also shows the 0–2 km track. The map behaves like the other
plan views: basemap, rings and place names, zoom and pan, the linked cursor, time stepping, loops and exported
images. It shows one radar at a time; in a composite viewport the view says so.

**Reading it.**

- **Colours.** The scale runs from 4 to 16 m/s/km: red from dark (weak) to light (strong) for cyclonic tracks, blue
  for anticyclonic ones. Above 16 m/s/km is yellow; below −16 m/s/km is cyan. A point that was sampled but stayed
  weaker than 4 m/s/km, or had no shear value that passed the mask, gets a faint grey veil. A point that was never
  sampled is left clear. The colour bar says "grey: sampled, weaker · clear: not sampled". The difference between
  grey and clear matters: grey means "no rotation seen", while clear means "not looked at". Clear areas are:
  beyond the low layer's reach, which is about 140 km for 0.3° and 120 km for 0.5°; within 10 km of the radar;
  and, for the 3–6 km layer, near the radar, where every beam is still below 3 km.
- **Labels.** The title reads "fikuo · ASHR · Rotation track 0–2 km". The colour-bar note gives the window and
  the inputs: "max 14:00–15:30Z, 19 volumes · echo ≥ 20 dBZ · dealiased velocity". While volumes are still being
  computed it adds "(3 to come)". The credit line of the window and of exported images repeats the note.
- **The probe.** The probe line gives the accumulated value, its time and the shown volume's own value, for
  example "ASHR 3–6 km 6.3 m/s/km · max at 15:05Z · this volume sampled, no shear value". Where nothing was
  sampled it reads "not sampled (no beam in 0–2 km here, or no velocity)". Where the point was sampled but no
  gate passed the mask, it reads "sampled, no shear value (echo ≥ 20 dBZ · dealiased velocity)". The probe panel
  lists the window, the cyclonic and anticyclonic maxima with their times, how many volumes sampled the point,
  and any volumes left out of the window, with the reason.
- **Computation.** Tracks are computed off the main thread, one volume at a time. The window's volumes come first,
  from the shown volume back, then the radar's later volumes, so stepping forward finds them ready. Each volume's
  layers are kept until its shear analysis changes, up to 384 MB in all; a volume over the full ±250 km reach takes
  about 4.5 MB. A volume that does not fit is left out of the window and named in the probe panel ("Left out:
  14:05Z (over the memory budget)"). In a release build, the 19 Kuopio volumes from 14:00 to 15:30 go from files
  to an image in 7–8 s, dealiasing and shear included.

**Failure modes.**

- **Kernel against range.** The LLSD kernel is at least 3 rays wide. With 1° rays it widens beyond about 48 km,
  so a vortex of a given size reads weaker the farther it is from the radar. Compare tracks at similar ranges.
- **Dealiasing errors.** An error that survives the confidence mask and the fold repair makes a false streak
  along one radial, or a single bright spot. The maximum keeps every such error from every volume of the window,
  so a long window collects them. Before trusting a spot, check the volume it names ("max at 15:05Z") as an ASHR
  and VRADDH PPI.
- **Beam height.** The low layer sees only where the lowest beam centre is below 2 km above the antenna, about
  140 km out for 0.3°. Farther out the track is clear, not zero. Beyond about 95 km even the 0.3° beam centre is
  above 1 km, so rotation below that height is not seen.
- **Dotted tracks.** Volumes 5 min apart sample a mesocyclone moving at 15 m/s every 4.5 km. A small or fast
  vortex leaves a row of dots, not a swath, and a gap between dots is not a break in the rotation.
- **Dual-PRF errors.** On a dual-PRF sweep, a gate unfolded differently from its neighbours differs from them by
  tens of m/s. LLSD reads that as a spot of strong shear with even stronger convergence or divergence. The largest
  value of the Kuopio 0–2 km track over 14:00–15:30 is most likely such a spot: 16.5 m/s/km at 15:05, 48 km north
  of the radar, from the 2.0° sweep at NI 48 m/s. There RSHR is −41 m/s/km, the dealiaser moved the gate's
  velocity from −36.9 to −5.0 m/s, and the 0.3° Doppler sweep below reads 1.8 m/s/km. A one-point maximum with
  RSHR several times its ASHR is suspect.

**On the command line,** `--plan rotation`, `--plan rotation-low` (both 0–2 km) or `--plan rotation-mid` renders a
rotation track in the focused viewport over the volumes given. `--cursor` prints the probe there, with the probe
panel's lines. The render's summary line gives the window, the maximum with its place, range and time, and the
number of swaths of 4 m/s/km or more. For Claude, the view document's `content` takes `rotation_low` and
`rotation_mid`, and `get_view_state` summarises the track (chapter 12).

*Sources.* Smith, T. M. and K. L. Elmore, 2004: The use of radial velocity derivative to diagnose rotation and
divergence. *11th Conf. on Aviation, Range, and Aerospace*, Hyannis, AMS, P5.6. Miller, M. L., V. Lakshmanan and
T. M. Smith, 2013: An automated method for depicting mesocyclone paths and intensities. *Wea. Forecasting*, 28,
570–585.

## Couplet caliper

**What it computes.** For a velocity couplet on one sweep: the strongest outbound and inbound gates in echo, and

- **Vrot** = (V_out − V_in) / 2, the NWS convention;
- **ΔV** = V_out − V_in;
- **separation**: the ground distance between the two gates; **shear** = ΔV / separation;
- range and beam-centre height (MSL) at the midpoint;
- **sense**: cyclonic or anticyclonic for a couplet across the beam; convergent or divergent for one along
  the beam;
- for each extreme: its velocity, its fold number and its dealiasing confidence.

**How to use it.** Press **⇧R**, then on a velocity PPI either click near a couplet (the caliper searches
within 4 km of the click) or drag from one gate to another. Several calipers can be on the map; **⌥R** removes
them. The caliper is measured on the sweep you see, on the quantity you see (VRADDH, SRV or raw VRADH). The
readout sits beside the gate pair, at least 28 points clear of both gates, so it covers neither the pair nor
the couplet around it; lines longer than 250 points wrap, indented.

The readout of Figure 6.7 reads, line by line:

```
Vrot 40.1 m/s · ΔV 80.2 m/s
separation 0.97 km · shear 82.5 m/s/km
range 26.7 km · beam centre 0.66 km MSL
cyclonic · VRADDH 0.5°
out +23.5 m/s · fold +0 · conf 98 %
in -56.7 m/s · fold -1 · conf 45 %
! an extreme gate has low dealiasing confidence
  (45 %): it may be off by 2·NI
```

The first line is amber when the caliper has a warning and white when it has none.

**Reading its reliability.** The warnings (lines starting with `!`) are the reliability statement:

| Warning | Means |
|---|---|
| `an extreme gate has low dealiasing confidence (N %): it may be off by 2·NI` | one extreme may be wrong by a whole fold; check it in the raw field |
| `convergent (extremes along the beam): not rotation, Vrot does not apply` | the extremes lie along one radial. The title then reads `CONVERGENT — not rotation · ΔV …` and gives no Vrot |
| `125 m dual-PRF sweep: noisy (read 25–56 m/s where low-PRF gave 15–22)` | do not trust strong values from this sweep alone |
| `raw velocity (not dealiased): aliasing may corrupt ΔV` | you measured on raw velocity with NI below 25 m/s |
| `within 20 km of the radar: few gates across, beam near the ground clutter` | close-range measurement |
| `noise gate of +X m/s left out (…): the outbound extreme is the strongest gate in echo` | a stronger gate nearby is noise (no echo or below 5 dBZ, or RHOHV below 0.8 under 35 dBZ; TH where DBZH was removed), so it is not taken as the extreme. Its velocity is not wind |

Also compare the separation with the beam width at that range: a couplet narrower than about two beam widths is
under-sampled, and its Vrot is underestimated (Wood and Brown 1997). At 27 km a 1° beam is about 0.5 km wide,
so the KTLX couplet below (0.97 km) is at that limit.

![Couplet caliper on the Moore tornado](img/06-caliper.png)

*Figure 6.7. Caliper on KTLX 0.5° VRADDH, 20:08 UTC: Vrot 40.1 m/s, ΔV 80.2 m/s over 0.97 km, beam centre 0.66
km MSL. The inbound extreme (−56.7 m/s, fold −1) has only 45 % confidence, and the caliper says so: the readout,
to the east of the pair and clear of the couplet, has an amber first line and the warning at the end. Measured on
raw velocity instead, the same couplet gives Vrot 26.0 m/s (ΔV 52.0 m/s), because the inbound gate is aliased.
The purple area at the lower right is range-folded data. Figure 3.6 shows the gates around the inbound extreme in
the loupe.*

**Failure modes.**

- A dealiasing error at one extreme changes Vrot by NI. That is why each extreme carries its own fold and
  confidence.
- Fill rays or dual-PRF errors can produce a convincing but false couplet. Check the raw field and the adjacent
  sweeps.
- A pair of extremes along one radial is convergence or divergence, not rotation. The caliper refuses to give a
  Vrot for it.
- Velocity in no echo or in clutter-like weak echo is noise, and at the edge of a cell it often holds the
  strongest values. The caliper skips such gates when it picks the extremes and names the strongest one it left
  out; low RHOHV in echo of 35 dBZ or more (hail, tornado debris) is not skipped.

## VAD wind profile

**What it computes.** A velocity–azimuth display profile (Browning and Wexler 1968): for each sweep and 1 km
range ring a sine fit to the dealiased velocity, aggregated into 200 m layers. Rings with too few gates or too
large azimuth gaps are rejected. From the profile comes the mean wind over 0–6 km above the radar, labelled with
the layer it actually covers. Claude's `vad_profile` tool (chapter 10) also gives the bulk shear from the lowest
level to 1, 3 and 6 km AGL; in the window the hodograph viewport shows it (chapter 3).

**How to use it.** **⇧H** opens the wind profile panel: a hodograph of the current volume (dots at 1, 3, 6 and 9
km AGL; × the storm motion; the speed rings are labelled on the diagonal the trace and the × leave free) and a
time–height plot of wind barbs (knots: pennant 50, barb 10) for the loaded volumes, as many as fit, centred on the shown
one (framed in yellow, its time in yellow under the plot). A short dashed line in a
column marks the top of that volume's scan: the beam of its highest sweep at the VAD's outer range (40 km). A
column that ends there ends because of the scan strategy, not the wind: at Utajärvi the 14:00 volume scans up to
45° and reaches 11.5 km, while the 14:05 and 14:10 volumes stop at 9° and so near 6.5 km.

![VAD wind profile panel](img/06-vad-panel.png)

*Figure 6.8. Paula, 14:00–14:10 UTC: the hodograph at 14:10 (32 levels) and the barbs. The storm motion line at
the bottom says where the motion came from; here it was entered by hand (`from 230° at 21.0 m/s (entered)`).*

The hodograph can also fill a viewport, with the model's beside it, shear and SRH under both and the Bunkers
movers marked: **View ▸ Viewport Content ▸ Hodograph** (chapter 3, Figure 3.9).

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
2. the model of the environment (chapter 2) at the volume's time: with ERA5, POH takes the 0 °C height at each
   grid column from the model's sloping surface (bilinear between the 0.25° grid points), and titles give the
   value at the radar; with other models, the profile at the radar. If you choose **Analysis ▸ Environment ▸
   Freezing Level from the Nearest Sounding**, the nearest sounding is used here instead, as one value;
3. the radar's bright-band estimate, when its confidence is at least 50 %.

The others are shown as cross-checks with their differences in the environment panel
([Figure 6.10](#environment-panel-and-isotherms)):

```
freezing level 2.98 km MSL — ERA5 0.25° 15:00Z, ±0.1 km typical, higher reliability, worse near storms
POH takes the model's 0 °C surface at each column (2.49–3.14 km MSL within the radar's reach)
−20 °C level for MESH/POSH 6.06 km MSL — ERA5 0.25° 15:00Z, ±0.1 km typical, higher reliability, worse near storms; per column from the model's surface
cross-check: 2.90 km MSL — Jyvaskyla Airport 18Z sounding, ±0.1 km typical, higher reliability, 102 km away, 3.0 h later (-0.07 km)
```

Your value overrides the surface too: with it, every column takes that one value. The −20 °C height (for MESH
and POSH, below) comes from the same source as the freezing level when that is the model or the sounding; under
your value or a bright-band estimate, which have no −20 °C partner, it is the model's. Without an environment
there is no −20 °C height, and MESH and POSH are not computed.

![QVP panel](img/06-qvp-panel.png)

*Figure 6.9. QVP of the 9.0° sweep, Paula 14:12 UTC. The melting layer shows near 3 km AGL: a ZDR peak, an
RHOHV dip and a small reflectivity peak. The app's estimate from this sweep is 3.36 km with 53 % confidence. The
volumes before give 3.42 km with 50 % at 14:05, just enough to be used, and 3.46 km with 44 % at 14:00, too
uncertain (POH undefined).*

**Reading its reliability.** The freezing level in use is stated with its source: "2.8 km (yours)", "3.42 km:
bright band, confidence 50 %", or "none (no RHOHV): POH undefined".

**Failure modes.** A QVP is a ring average. At 9° elevation, 3 km of height lies about 19 km from the radar. It
describes widespread precipitation around the radar, not a convective core, and fails when echo is scattered.
In convection the ring holds heavy rain and hail, whose RHOHV dips like a melting layer's. So the estimate
counts the rays with at least 45 dBZ: above 2 % of the ring near the layer its confidence is lowered, and from
10 % on the layer is not used ("no bright band found: the QVP ring is convective …"); a volume whose rings hold
5–15 % such rays below 6 km is lowered too, and from 15 % on it has no bright-band estimate ("no bright band
found: the volume is convective …"). A Z or ZDR maximum at the lowest profiled level, with the dip's bottom
not observed, is not counted as a peak ("no peak seen"). KTLX at 20:08 on 20 May 2013 (Moore, case (e) in
chapter 11) once gave 1.65 km at 60 % from heavy rain at 0.6–1.7 km in the 5.1° ring (RHOHV 0.86–0.93 in 40–47
dBZ, ZDR falling from 3.3 dB at the lowest level), where ERA5 has 4.28 km; 18 % of the 19.5° ring's rays reach 45
dBZ, and it now reports no bright band. In winter the melting layer may be below the lowest profiled height ("below profile"). Single-polarisation data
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

*Figure 6.10. The environment of the Kuopio volume of 28 June 2009, 15:00 UTC (⇧E). ERA5 is the only source for
that date: MEPS keeps only the current runs (the dates in the reason are those of the day the image was made) and
Open-Meteo has no pressure levels before 2021. At the radar the model puts 0 °C at 2.98 km, −10 °C at 4.58 km and
−20 °C at 6.06 km, marked on the T/Td chart. The Jyvaskyla Airport 18Z sounding, 102 km away and 3 hours later, is
listed beside the model: 0 °C 2.90 km, 0.07 km lower. The VAD reaches only 2.0 km above the radar, so the SRV
motion in use is the model's 0–6 km mean wind, from 321° at 6.9 m/s: in the hodograph the ringed S lies on M.
CAPE is 549 J/kg at most, low reliability. The credits at the foot name ERA5 (Hersbach et al. 2020; Copernicus
Climate Change Service / ECMWF, CC BY 4.0, via Google's ARCO-ERA5) with the Copernicus licence notice, and IGRA
v2 for the sounding.*

**Isotherms.** **⌥I** (Analysis ▸ Environment ▸ Isotherms 0/−10/−20 °C) draws the three isotherms: lines with
labels in vertical sections, translucent levels in the 3D view, and lines in Claude's time–height images
(`column_history`). With ERA5 the section lines slope with the model's grid, sampled every 2 km along the
section ("0 °C 2.85–3.02 km (ERA5 0.25°, sloping)"); where the height varies by less than 50 m along the section
the label gives one value. Without the model's grid they are flat at the profile's height. While they are shown,
images carry the data credit. For ERA5 it gives the hours of the fields used, then the licence notice, for
example "Isotherms: ERA5 2009-06-28 14–15 UTC (CC BY 4.0); Contains modified Copernicus Climate Change Service
information 2026". The notice is the Copernicus licence's wording; its year is the year the image was made (the
licence leaves "[Year]" open; the year of publication is the usual reading), not the year of the data, which is
why the data's own date comes first.

![Isotherms in a section](img/06-isotherms-section.png)

*Figure 6.11. Isotherms (⌥I) in a south–north section through the Kuopio storm at 15:00 UTC, 35–67 km north of
the radar (south at the left). Along these 31 km the model's heights vary by less than 50 m, so the lines look
flat: 0 °C at 2.93 km, −10 °C at 4.56 km and −20 °C at 6.03 km, slightly lower than at the radar (Figure 6.10).
Echo of 50 dBZ and more (crimson to pink) reaches from below the 0 °C line, through the −10 °C line, to above
the −20 °C line at 6.3–7 km, about 9–17 km along the section. The PPI's credit line names the isotherms' source
between the radar data and the map: `Isotherms: ERA5 2009-06-28 14–15 UTC (CC BY 4.0); Contains modified
Copernicus Climate Change Service information 2026`.*

**Dealiasing first guess.** Analysis ▸ Environment ▸ Dealiasing First Guess (Model Wind) gives the dealiaser the
model wind profile at the radar, projected on each beam: **Off** (default), **Where the VAD Has No Reference**
(the model wind only fills heights the volume's own VAD does not reach), or **Instead of the VAD References**.
The dealiasing panel names the source of the first guess. See the dealiasing section for when it helps.

**Finnish context for MUCAPE and shear.** Tuovinen, Rauhala and Schultz (2015, *Wea. Forecasting* 30,
1064–1076) compared 23 significant-hail days in Finland (hail of 5 cm or more, 1972–2011) with 93 thunderstorm
days (Jokioinen 12 UTC soundings, 2007–13). Most-unstable CAPE averaged 1464 J/kg on significant-hail days (75 %
above 922) against 593 J/kg on thunderstorm days (75 % below 826); 0–6 km shear 17.5 m/s (75 % above 12) against
10.2 m/s (75 % below 13.5), with a Finnish summer mean of 11.5 m/s. ERA5 at Kuopio, 28 June 2009 14:55 (MUCAPE
539 J/kg, 0–6 km shear 9.6 m/s, on a day with 8 cm hail) sits among the thunderstorm days. The methods differ:
the paper's hail soundings were the nearest ones, modified at the lowest level with a nearby surface observation,
and its shear took the sounding level nearest below 6 km; the panel shows an unmodified model column (CAPE marked
low reliability) and shear from 10 to 6000 m. Use the numbers to place a value, not as a hail probability.

**Failure modes.** The model is not the storm: near convection the 0 °C level, the low-level wind and CAPE
differ from a 31 km grid box. A sounding 100 km and three hours away describes another air mass as often as
the same one: read the differences, do not average them.

## Cells, tracks and trends

**What it computes.** Storm cells by 3D region growing in native polar geometry (as SCIT and TITAN do on other
grids): gates at or above a threshold (35, 40 or 45 dBZ), connected within a sweep and between sweeps whose
footprints overlap. For each cell: maximum reflectivity and its height, the 18 and 45 dBZ echo tops (ET18, ET45),
VIL, VIL density (VILD), POH with the range the beams allow, MESH (with an environment), the largest caliper Vrot
inside it, and its motion. Cells are tracked from volume to
volume by footprint overlap after extrapolating their motion, with merges and splits. Motion is a least-squares
fit of the centroid track since the last merge or split.

The maximum leaves out point targets (ships, masts, clutter): a gate of a 125 m sweep more than 12 dB above the 500 m
sweeps at the same place (averaging four 125 m gates into one 500 m gate can lower a weather peak by at most 6 dB),
or a spot of one or two gates with ZDR above 6 dB or RHOHV below 0.9. The next largest gate then stands, and Claude's
`list_cells` and `cell_track` name what was left out (`0.4° 125 m point target of 65.5 dBZ left out (19 dB above 0.5°
500 m, 4 min apart)`; hover the max Z value in the table). FMI scans its 125 m sweeps about 4 minutes after the 500 m
ones, so on the leading edge of a fast storm a weather gate can also be passed over; the next gate is then usually
within 1 dB (Ahti, 2021). The Kuopio 2009 and Moore 2013 cell maxima are unchanged. A cell made only of point targets
(every gate one, sea clutter for example) keeps its largest value as its maximum, and Claude's tools mark it
`max_is_point_target`.

**How to use it.**

| Keys | Action |
|---|---|
| ⇧C | cell outlines and tracks on or off |
| ⇧Z | threshold 35 → 40 → 45 dBZ |
| ⌥⇧C | cell table and trends panel |
| ⇧W | like-with-like trends (common sweeps only) on or off |
| ⇧L | follow the selected cell during the loop |
| ⇧M | use the cell's motion as the storm motion for SRV |

Click a row in the table to select a cell: the views centre on it and the 3D region frames it. **Analysis → Section
Through Selected Cell** (no key) lays the section through the cell's maximum reflectivity (point targets left out):
from the observer placed with "Observer at the cursor", else along the radial from the radar, on past the maximum by a
quarter of the distance (at least 10 km). The maximum is the reflectivity core, where the heaviest rain and any hail
are. In a tilted storm the tallest strong echo can lie kilometres away: at Utö on 18 July 2017 at 10:05 UTC the cell's
60.5 dBZ maximum was 7 km from the island at 29°, its tallest strong echo (51 dBZ on 5° at 3.3 km) at 339°, so a line
through the one misses the other. Claude chooses with `section.through.cell` (a track id from `list_cells`) or
`section.through.radius_km` (the cell nearest `lat`/`lon`) in the view document, or the same `through` in
`cross_section_data`, and `aim`: `max` (the default) or `top` (the maximum of the highest sweep within 10 dB of the
cell's maximum: the tallest strong echo). The line starts at `section.start` (in `cross_section_data`, `start`) when
given. The notes give the point used, its value, sweep and height, the bearing and the end points, and say when the
track is not present at the shown time.

![Cells](img/06-cells.png)

*Figure 6.12. Cells at 35 dBZ in the Kuopio storm, 28 June 2009 14:55 UTC. Each cell has a white outline and a
track line; the selected cell (yellow) is labelled with its id, maximum Z and VIL: `0 · 64 dBZ · VIL 39`.*

![Cell table and trends](img/06-cell-panel.png)

*Figure 6.13. The cell table and the trends of cell 0 over six volumes (14:30–14:55 UTC). Freezing level 3.0 km
entered by hand, so POH and HHI are filled in (cell 0: POH 100 %, HHI 10.9) but MESH is blank (—): a freezing
level entered by hand brings no −20 °C height, and MESH needs the environment's. `?` marks a POH or HHI the beams
leave poorly constrained; every cell but cell 0 has at least one. A hollow marker is an open top (no sweep above,
so a lower bound): here ET18 from 14:40 on. The footer names the sweeps used for like-with-like trends.*

The table columns:

| Column | Meaning |
|---|---|
| Cell | the track id |
| Rank | order by VIL, then max Z, the 45 dBZ top and volume for ties (the header says so, "Cells by VIL, then max dBZ, the 45 dBZ echo top, volume", and gives the number of cells); a simple ordering, not a severity rating |
| Max Z, Z ht | the maximum reflectivity and the beam-centre height (km MSL) where it is |
| ET45 | 45 dBZ echo top (km MSL); `8.8+` means an open top: at least 8.8 km |
| VIL | kg/m² |
| VILD | VIL density, g/m³, per column: VIL / interpolated 18 dBZ echo top, from the column with the most VIL that has such a top; blank only when no column of the cell has one |
| POH | probability of hail, % (needs a freezing level): the highest over the cell's columns; `?` = poorly constrained, the beams allow a POH range wider than 50 points (below); where the 45 dBZ top is open, hover the value for FMI's extrapolated estimate |
| HHI | FMI's hail index, 0–15 (below): from the cell's largest H45 − H0; `?` = the beams allow a range wider than 7.5; hover the value for FMI's THI and, with an open 45 dBZ top, the extrapolated estimate |
| MESH | maximum expected hail size, mm (Witt et al. 1998; needs the environment's −20 °C height): the column with the largest SHI; `+` = lower bound (hail flux in the highest beam), `?` = the beams allow more than a factor of two |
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

In Figure 6.13 cell 0 has ET45 5.9 km and POH 100 %. Both are right: ET45 is the beam top of the highest gate at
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

**Where POH comes from.** Waldvogel et al. (1979) marked hail where echoes stronger than 45 dBZ reach more than
1.4 km above the freezing level; POH is 50 % at exactly that height (0.319 + 0.133 · 1.4 = 0.505). FMI has used
POH since 2003. As quoted in Saltikoff et al. (2010): in Belgium (Delobbe et al. 2005) 94 % of the verification
cases had POH of 50 % or more and every event with hail of at least 2 cm had POH of at least 80 %, but the false
alarm rate could not be determined; in the Netherlands (Holleman 2001) the critical success index was 0.48 and
0.56 for two datasets after keeping only cases with a freezing level of 2 km or more (several May cases of
"winter hail" from shallow clouds verified poorly), and the choice of warning threshold moved the balance between
false alarms and misses strongly. Saltikoff et al. (2010) itself is a climatology, not a verification: five
summers (2001–05) of Finnish radar hail (four elevations, a 1 km mosaic, ECMWF 0 °C heights, the 1.4 km criterion)
compared with 77 years of newspaper reports and with lightning, with no Finnish hit or false-alarm rates. A 50 dBZ
threshold tested on 2004 gave fewer hail days without lightning but more lightning days without hail, and 45 dBZ
was kept.

VIL density and POH use the echo top *interpolated* between the two tilts around the threshold crossing
(Lakshmanan et al. 2013), not the beam-top height shown on the echo-top map. Where the tilt above is close, the
interpolated top is lower than the beam top, which adds half a beam width (over 1 km at 100 km, tens of per cent
of POH). Where the tilt above is far and still reads nearly the threshold, it is higher: FMI's 5.0° and 9.0°
tilts are 4 km apart at 55 km, and in the Kuopio storm at 14:55 the interpolated 45 dBZ top is 8.8 km against a
beam-top ET45 of 5.9 km. So the change from the beam top can move POH and VIL density either way. A gate above
that reaches the threshold but has no neighbour along the ray at it (the rule that keeps single-gate targets out
of the echo top) counts with its neighbours' value.

![Echo top](img/06-echotop.png)

*Figure 6.14. 18 dBZ echo top of the Kuopio storm at 14:55 UTC. The tallest part (about 10–12 km, pale) is
hatched: an open top, since no sweep above it covers the column at that range. The title reads `Echo top ≥ 18
dBZ (beam top)`.*

![VIL](img/06-vil.png)

*Figure 6.15. VIL at 14:55 UTC. The maximum (about 35–40 kg/m², orange) is the hail core south-west of
Lapinlahti.*

**Reading their reliability.** POH uses the freezing level of the precedence above, and says which one: the
cell panel's title and the dealiasing panel state it, for example "Freezing level for POH: 2.98 km MSL (ERA5 0.25°
15:00Z, ±0.1 km typical, worse near storms)", and the environment panel adds the cross-checks (Figure 6.10); with
ERA5 every column uses the model's 0 °C height there, and a cell's POH is that of its column with the highest
POH (Claude's `list_cells` reports that column's height per cell as `poh_freezing_level_km_msl`). An error of
100 m in the freezing level changes POH by about 1.3 percentage points. POH is undefined when there is no
freezing level ("none … POH undefined; fetch an environment (⌥⇧E) or enter one (⌥⇧Z)"): blank rather than a
guess. With a bright-band estimate, the freezing level is as good as its confidence.

How much the sloping surface matters, against one value at the radar (1 km grid over the radar's reach, POH ≥ 50 %):

| Case | 0 °C over the reach | Points ≥ 50 % (km²), surface / one value | Points crossing 50 % | Largest POH shift |
|---|---|---|---|---|
| Kuopio 2009-06-28 14:55 | 2.49–3.13 km | 317 / 315 | 16 | 3.0 points, 204 km from the radar |
| Kankaanpää 2026-08-16 13:30 | 2.56–3.32 km | 165 / 168 | 3 | 4.3 points, 173 km |
| KTLX 2013-05-20 20:08 | 3.22–4.49 km | 2249 / 2230 | 25 | 4.3 points, 244 km |

The surface moves POH by a few points, most at far range where the model's 0 °C height differs most from the
radar's; the storms near the radar hardly change.

**POH reliability.** Between two tilts the 45 dBZ crossing can lie anywhere from the lower edge of the highest
half-power beam that has 45 dBZ to the upper edge of the beam above it (above the highest beam: unbounded). POH
is evaluated at both ends of that span, per column: the *POH range*, and its *reliability* = 1 − (high − low), 0
to 1. Below 0.5 the tilt spacing and beam width there leave more than half the POH scale open. This comes from the
actual tilts and beam width at that range, not a fixed range threshold: it is not monotonic in range (where POH
saturates at 100 %, a wide span can still give a sure 100 %). The cell table marks such a POH with `?`; Claude's
`list_cells` gives `poh_range` and `poh_reliability` and flags it. The range assumes the reflectivity decreases
with height above the core; an overhang can put the crossing outside it.

**Open 45 dBZ tops: FMI's extrapolation.** Where the highest beam covering a column still has 45 dBZ or more, the
measured POH is a lower bound and its range is open above. FMI's procedure extrapolates upward from there with the
reflectivity falling 5 dBZ per km, so H45 ≈ the beam centre + (Z − 45) / 5 km, and flags each POH as measured or
extrapolated: about 8 % of FMI's values were extrapolated, most often near Luosto, and the method "can
overestimate" (Saltikoff et al. 2010, section 4a). RadarView computes that estimate from the centre of the highest
beam at 45 dBZ or more and shows it only beside the measured value, labelled: the POH shown, its range and its
reliability stay the measured ones. It appears in the tooltips of the cell table's POH and HHI values, in Claude's
`list_cells` and `cell_track` (`open_top_45_extrapolated`: the footprint columns with an open top, the highest
estimated top and its POH, HHI and THI; a flag when it raises HHI) and, with `--hail-maps`, as a map of the
extrapolated POH where the top is open. In the cone of silence the highest beam is only a few kilometres up, and
the estimate can also stay far below a deep storm's real top.

| Case | Points with a 45 dBZ echo whose top is open | Of the POH ≥ 50 % points | POH ≥ 50 % points with the extrapolation |
|---|---|---|---|
| Kuopio 14:55 | 0 of 516 | 0 of 317 | 317 |
| Kankaanpää 13:30 | 46 of 400 (11.5 %; 5 within 50 km) | 5 of 165 | 171 |
| KTLX 20:08 | 192 of 3381 (5.7 %; all within 50 km) | 96 of 2249 | 2254 |

At KTLX the extrapolated tops reach about 12.5 km within 25 km of the radar. A cell there shows it: the storm 29 km from KTLX has
open 45 dBZ tops in 799 of its columns; HHI 14.2 measured, 14.5 with the estimate. At Kankaanpää the cell 9 km
from the radar has POH 64 % and HHI 6.4 measured, 100 % and 10.7 with the estimate.

| Case | POH ≥ 50 % points with reliability < 0.5, by range |
|---|---|
| Kuopio 14:55 | 212 of 317: 0–50 km 3/7, 50–100 km 0/52, 100–150 km 14/51, 150–200 km 64/76, beyond 200 km 131/131 |
| Kankaanpää 13:30 | 46 of 165: 0–50 km 1/30, 50–100 km 0/74, 100–150 km 33/49, 150–200 km 12/12 |
| KTLX 20:08 | 227 of 2249: 0–50 km 2/173, 50–100 km 0/848, 100–150 km 2/245, 150–200 km 83/637, beyond 200 km 140/346 |

Kuopio's 2009 volumes (six elevations up to 9°, only 0.3–3.0° beyond 160 km) lose the 45 dBZ crossing beyond
about 150 km; the 14-elevation KTLX scan keeps it to about 200 km, and in Oklahoma's deep storms POH is 100 % at
both ends far out.

![POH dimmed where its reliability is below 0.5](img/06-poh-reliability.png)

*Figure 6.16. POH for Kuopio at 14:55 UTC as `--hail-maps` and the hail map view draw it: on the basemap, north
up, the radar in the centre, rings every 50 km out to the radar's reach, POH dimmed where its reliability is below
0.5. The storm 54 km north of the radar (cell 0, south of Iisalmi) is bright: POH 90–100 % in its core, reliability
0.58 at its highest-POH column. Beyond about 150 km almost everything is dimmed to brown, whatever its POH: 64 of
the 76 points of 50 % or more at 150–200 km and all 131 beyond 200 km, where the beams leave the 45 dBZ crossing
open over most of the POH scale. The title gives the 0 °C level at the radar, 2.98 km, and the credit line its
source (ERA5, per column).*

Tuovinen et al. (2020) list why radar hail detection misses, from FMI's verification: attenuation through cells
and hail shafts, beam broadening smoothing small intense cores, a wet radome (up to 12 dB), the lowest beam
overshooting the core at long range, hail with less than 45 dBZ, and distance: problematic very close to the radar
and beyond 150 km (Delobbe et al. 2005). The reliability above is the geometric part of that list, computed from
the actual tilts at each point rather than a fixed 150 km. Saltikoff et al. (2010) add: hail seen aloft can melt
before it reaches the ground, and a 1 cm stone falling from 5 km takes about 10 minutes, in which the storm can
move 10 km; heavy showers attenuate a C-band beam and wet its radome; anomalous propagation leaves sea clutter
that Doppler filtering does not remove; beam broadening and overshooting grow with range (Delobbe and Holleman
2006); and the method needs the higher elevations scanned often.

**FMI's hail index HHI.** FMI replaced POH in 2009 with HHI = POH(Δh)/10, Δh = H45 − H0 (Tuovinen et al. 2020,
Eq. 2), 0 to 15, dimensionless; 10 stands for Δh 5.5 km and 15 for 9 km. The paper's formula is terse: RadarView
reads it with POH in per cent and not clipped at 100 %, (31.9 + 13.3 Δh[km]) / 10, capped at 0 and 15, which
gives 10.5 at 5.5 km and 15 from 8.9 km. Unlike POH it keeps growing above Δh 5.1 km, so it still separates the
strongest storms. A cell's HHI comes from its column with the largest Δh (the same interpolated 45 dBZ top), with
the range the beams allow. FMI asked the public for hail reports when POH reached 80–100 %, later HHI 8–10, for at
least 15 minutes in a cell (from 2012, HHI ≥ 10 when the 0 °C level was near 4 km). Claude's `cell_track` reports
that persistence along the track (`hhi_persistence`: the longest run of volumes at or above 8 and 10; THI's runs
are in `thi_persistence`). It was a
criterion for asking about hail, not a hail forecast; hail can still fall 5–10 min after the last high value and up
to 7 km from it.

In Kuopio's storm the top cell had HHI 8.9–11.6 from 14:30 to 14:55. With the volumes from 14:00 to 15:40 loaded
(ERA5 freezing level) it held HHI 10 or more in six consecutive volumes, 14:40–15:05 (11.3, 11.6, 11.2, 11.0, 10.6,
10.2), and 8 or more from 14:20 to 15:25. A run can be no longer than the volumes loaded: 14:30–14:55 alone ends
both runs at 14:55. At KTLX on 20 May 2013 the large storms reach 13–15 (capped).

**POH and HHI in warm and cold weather (Finland).** FMI's verification found POH overestimating hail when the
melting level was well above its summer mean of about 3 km (in July 2010 every HHI of 10 or less came back as
rain only) and underestimating it when the 0 °C level was at least 1.5 km below that mean, down to hail with POH
10–30 % or none (Tuovinen et al. 2020). For Finnish radars, cells whose freezing level is at least 3.5 km or at
most 1.5 km carry that caveat (Claude's `list_cells` flags, the cell panel's title), with THI's correction at that
height. On the cold side it adds that the Dutch POH verification kept only freezing levels of 2 km or more, as
shallow "winter hail" verified poorly (Holleman 2001, as quoted in Saltikoff et al. 2010); the trigger stays the
2020 paper's 1.5 km. The mean is Finland's: the caveat is not applied to other radars, whose climates differ
(Oklahoma's 0 °C level of 4.3 km on 20 May 2013 is ordinary there).

**FMI's tuned hail index THI.** FMI's correction for that bias. FMI's interpretation guide for THI (internal
document, supplied by the user) defines it as HHI with an offset from the 0 °C height HT0:

| HT0 | THI |
|---|---|
| below 1200 m | HHI + 2 |
| 1200–1700 m | HHI + 1 |
| 1700–3500 m | HHI |
| above 3500 m | HHI − 1 |

It lowers the index in warm air and raises it in cold air, the direction of the bias above. The sentence printed in
Tuovinen et al. (2020, section 2c) has the sign the other way round and an extra ±2 step at 4 km; RadarView follows
the guide. The guide leaves the boundaries open: here 1200 m takes +1, and 1700 m and 3500 m take no offset (only
above 3500 m gets −1). HT0 is the 0 °C height at the cell's HHI column above sea level; the guide does not say sea
level or ground, and for a radar a few hundred metres up that choice can move a column across a boundary. The offset is added
after HHI's cap of 15 and before its floor of 0, so THI runs from 0 to 17 and never differs from HHI by more than
the offset; no 45 dBZ echo gives 0. The cell table keeps the HHI column (the index of the survey criterion above)
and shows THI when you hover a value; Claude's `list_cells` gives `thi`, `thi_range` and
`hhi_freezing_level_km_msl`, `cell_track` gives `thi` per volume and `thi_persistence`, and the command line
prints it per cell. THI is a Finnish index: elsewhere it is only arithmetic.

| Case | 0 °C at the HHI column | HHI | THI |
|---|---|---|---|
| Kuopio 14:30–14:55, top cell | 1.7–3.5 km every volume (2.93 km at 14:55) | 8.9, 9.2, 11.3, 11.6, 11.2, 11.0 | the same |
| Kankaanpää 13:30, storm 37 km away | 2.78 km | 11.0 | 11.0 |
| KTLX 20:08, storm 29 km from the radar | 4.21 km | 14.2 | 13.2 |
| KTLX 20:08, storms 87 and 172 km away | 4.31, 4.32 km | 15.0 | 14.0 |

**Hail size and probability of severe hail: MESH, POSH, SHI.** With an environment, the −20 °C height joins the
0 °C height in the indices of Witt et al. (1998), integrated per grid column as Stumpf et al. (2004) do:

- the hail kinetic energy flux Ė = 5·10⁻⁶ · 10^(0.084 Z) · W(Z) J m⁻² s⁻¹, W rising from 0 at 40 dBZ to 1 at
  50 dBZ;
- the temperature weight W_T, 0 below the 0 °C height, 1 above the −20 °C height, linear between;
- the severe hail index SHI = 0.1 ∫ W_T Ė dH from the 0 °C height to the top, J m⁻¹ s⁻¹, summed over the tilts
  of the column with Witt's layer depths (half the distance to the beams above and below), at least two tilts;
- MESH = 2.54 · SHI^0.5 mm (Witt's "MEHS");
- POSH = 29 ln(SHI / WT) + 50 %, clipped to 0–100 %, with the warning threshold WT = 57.5 H0 − 121 (H0 in km
  above the radar, at least 20).

Two −20 °C diagnostics of Stumpf et al. (2004) go with them: the reflectivity at the −20 °C height, and the
height of the 50 dBZ echo top (interpolated between tilts) above the −20 °C height. A cell gives MESH and POSH
of its column with the largest SHI, the largest reflectivity at −20 °C over its footprint, and the highest 50 dBZ
top above −20 °C.

Each value comes with what the beams allow: SHI at the lower and upper edge of every beam (a beam's
reflectivity can sit anywhere in it), so MESH and POSH have a range; when the highest beam still has hail flux
(over 40 dBZ) the upper end is unbounded and the value is a lower bound. And a flag where the beam geometry
cannot resolve a level:

- *hail flux in the highest beam* (near the radar, the cone of silence): SHI, MESH and POSH are lower bounds;
- *−20 °C level between two tilts*: the reflectivity there is interpolated in dBZ between them;
- *−20 °C level above the highest tilt* (cone of silence) or *below the lowest tilt* (far range): not measured;
- *beam deeper than the 0 to −20 °C layer* (far range): the temperature weighting is not resolved.

**The cases.** The numbers below come from `--render-png … --environment era5-arco --cells 35`: for a storm, its
cell's values; for a report, `--hail-probe lat,lon` (the largest values within 10 km of it; the reports' time and
place are approximate).

| Case | Value | Ground truth |
|---|---|---|
| Kuopio 14:55, storm 54 km north | MESH 29 mm (beams allow 26–32), POSH 91 %, Z at −20 °C 55 dBZ (between tilts), 50 dBZ top 1.0 km above −20 °C | FMI's 33 hail reports (Rauhala 2011): over 1.5 cm in Siilinjärvi and Kuopio, up to 3 cm at the time of the downbursts; 8 cm in Leppävirta, 16:55–17:25 UTC, after these volumes |
| KTLX 20:08, 9 N Bigheart, 206 km | MESH 57 mm (42–65), POSH 100 %; the beam is deeper than the 0 to −20 °C layer | SPC: 108 mm (4.25 in), 20:15 UTC |
| KTLX 20:03 / 20:08 / 20:12, 3 NNW Moore, 21 km | MESH ≥ 37 / ≥ 41 / ≥ 29 mm (open: hail flux in the 19.5° tilt), POSH ≥ 71 / 77 / 57 % | SPC: 64 mm (2.50 in), 20:06 UTC |
| Kankaanpää 13:30, storm 37 km away | MESH 40 mm (38–41), POSH 100 %, Z at −20 °C 60 dBZ | none found (no hail report in the repository or in a web search) |

MESH is fitted so that about 75 % of the reported sizes were smaller (Witt et al. 1998): it is neither the largest
stone nor a calibrated size, and at Bigheart it is half the softball report. Near the radar it is a lower bound.

![MESH at KTLX, 20:08 UTC](img/06-mesh.png)

*Figure 6.17. MESH for KTLX at 20:08 UTC on 20 May 2013 as `--hail-maps` and the hail map view draw it (on the
basemap, north up, the radar in the centre, rings every 50 km). The storms lie in a line from south-west to
north-east. The largest value on the map, 57 mm (the beams allow 42–65 mm), is in the storm about 200 km
north-north-east, near the Bigheart report in the table above; the storms near Lawton and Wichita Falls, 90 and
170 km to the south-south-west, reach 30–60 mm (orange to yellow). The Moore storm, 20–30 km west of the radar by
Oklahoma City, is drawn dimmed: hail flux reaches its highest beam, so the beams allow more than a factor of two
and its MESH is a lower bound. The title carries "US S-band calibration"; the credit line names the 0 °C and
−20 °C levels used (4.28 and 7.08 km, ERA5).*

**Failure modes.** The relations come from US S-band radars and US hail reports; POSH over-forecast outside the
southern Plains in Witt's own tests, and neither is calibrated for C band or for Europe. Witt's algorithm
integrates the maximum reflectivity of each 2D component of a cell, which a tilted core makes larger than this
column integral. C-band attenuation lowers Z behind intense cores, and with it Ė, which grows tenfold per
12 dB. The model's −20 °C height describes a 31 km grid box, like its 0 °C height.

The −10 °C height is shown (the environment panel, the isotherm overlay, Claude's `vertical_profile` and
`column_history`) but no product uses it: no established hail definition with it could be verified. The
hail-growth layer (−10 to −30 °C) needs a −30 °C height the environment does not give.

**Hail maps (POH, MESH).** **View ▸ POH Map** and **View ▸ MESH Map** show the column values as a map in the
focused plan view (again: back); **⌥⇧H** (**View ▸ Next Hail Map**) steps through POH → MESH → back to what the
view showed, and **View ▸ Viewport Content ▸ Hail map (POH, MESH)** shows POH. The map is the 1 km column grid over the radar's reach (at most ±250 km) that the cells and
`--hail-probe` use, with the same freezing level, −20 °C level and reflectivity (DBZH), so a map value under a cell
is that cell's value at that column. It is drawn on the map like the other plan views: basemap, rings and place
names, zoom and pan, the linked cursor, time stepping, loops and exported images. One radar at a time: in a
composite viewport the map says so.

- **Dimming.** Points whose reliability is below 0.5 are dimmed, and the colour bar says so ("reliability < 0.5
  dimmed"). For POH it is the POH reliability above; for MESH it is the lowest over the highest MESH the beams
  allow (below 0.5: they allow more than a factor of two; 0 when hail flux reaches the highest beam and MESH is a
  lower bound). The dimming is always on: **⌥⇧V** dims low-confidence *velocity* gates and does not apply here.
- **Labels.** The title strip names the levels and where they came from: "0 °C 2.98 km (ERA5 0.25° 14:55Z, per
  column)", "0 °C 2.80 km (yours)", "0 °C 2.60 km (bright band 14:55)", or a sounding; MESH adds the −20 °C level
  and "US S-band calibration" ("0/−20 °C 2.98/6.06 km (ERA5 0.25° 14:55Z, per column) · US S-band calibration").
  The level is the one at the radar; "per column" means each column takes the model's surface. A narrow strip keeps
  the levels without their sources, then (MESH) "US S-band calibration" alone, before the time alone. The credit
  line of the window and of exported images always carries it in full ("MESH: …"), with the ERA5 licence notice
  when ERA5 gave the levels.
- **When there is no map.** Without a freezing level POH and MESH say what is missing ("POH needs a freezing
  level: none — …; fetch an environment (⌥⇧E) or enter one (⌥⇧Z)"); while the volume's bright-band estimate is
  still being computed they say that. MESH also needs the −20 °C height, which only an environment gives: a
  freezing level you entered or from the bright band has no −20 °C partner, and the view reads "MESH needs the
  −20 °C level — fetch an environment (⌥⇧E) …; POH (⌥⇧H) needs only the 0 °C level" instead of an empty map.
- **The probe.** The probe line reads "POH 100 % · 58–100 % · reliability 0.58 · H45 8.83 km · H0 2.93 km" or
  "MESH 57 mm · 42–65 mm · reliability 0.63 · POSH 100 %", and the probe panel lists the whole column under the
  cursor: POH with the range the beams allow and its reliability, H45 with its bracket (and FMI's extrapolated top
  where the top is open), H0 and its source, MESH with its range and reliability, POSH and SHI, the −20 °C height
  with the reflectivity there and the 50 dBZ top above it, and the sampling flags. The gate loupe (**⌥**) reads PPI
  gates only; in a hail map the probe panel is its equivalent.
- **Computation.** The maps are computed off the main thread, one volume at a time: the shown volume first, then
  the radar's other volumes outward in time (up to 24), so stepping and loops find them ready. Each is kept for
  its volume and levels (a new environment or freezing level recomputes it), up to 384 MB. A volume takes about
  25 ms for Kuopio 2009 (six elevations) and 35 ms for KTLX (14 elevations) in a release build on an M-series Mac,
  about 4–5 s in a debug build.

The map agrees with the cells and `--hail-probe` at their columns. Kuopio 14:55 with ERA5: the top cell's
highest-POH column reads POH 100 % (58–100, reliability 0.58), H45 8.83 km, H0 2.93 km, and the map's largest
MESH is 29 mm, 55 km from the radar, as in the cell table. KTLX 20:08: the largest MESH is 57 mm (42–65 mm),
202 km from the radar, as `--hail-probe` reports near Bigheart.

**On the command line**, `--plan poh` or `--plan mesh` renders a hail map in the focused viewport (with
`--environment`, `--analysis freezing-level=…` or the bright band; MESH needs `--environment`), and `--cursor`
prints the column there. `--hail-maps DIR` (with `--environment` and `--cells`) writes POH and MESH as the hail map
views draw them (on the map over the radar's reach, dimmed where their reliability is below 0.5, the levels in the
title strip and the credit), and on the plain 1 km grid the POH reliability, the POH change from the sloping
surface, POH with FMI's open-top extrapolation (only where the 45 dBZ top is open), POSH, the reflectivity at
−20 °C (dimmed where that level lies between two tilts) and the 50 dBZ top above −20 °C, for the last volume
given. The files are named after the radar and the volume time, for example `fikuo_200906281455_poh.png` and
`ktlx_201305202008_mesh.png`; the map images are as big as the shorter side of `--size`. The counts behind them
(points of POH ≥ 50 %, their reliability by range, the largest MESH, each cell's values) are printed. For Claude,
the view document's `content` takes `poh` and `mesh`, and `run_command` takes `hail_map` (chapter 12).

*Sources.* Witt, A., M. D. Eilts, G. J. Stumpf, J. T. Johnson, E. D. Mitchell and K. W. Thomas, 1998: An enhanced
hail detection algorithm for the WSR-88D. *Wea. Forecasting*, 13, 286–303 (Eqs. 1–6). Stumpf, G. J., T. M. Smith
and J. Hocker, 2004: New hail diagnostic parameters derived by integrating multiple radars and multiple sensors.
*22nd Conf. on Severe Local Storms*, Hyannis, AMS, P7.8. Tuovinen, J.-P., H. Hohti and D. M. Schultz, 2020:
Enlarging the severe hail database in Finland by using a radar-based hail detection algorithm and email surveys
to limit underreporting and population biases. *Wea. Forecasting*, 35, 711–721 (HHI, Eq. 2; sections 2c and
4b). Saltikoff, E., J.-P. Tuovinen, J. Kotro, T. Kuitunen and H. Hohti, 2010: A climatological comparison of
radar and ground observations of hail in Finland. *J. Appl. Meteor. Climatol.*, 49, 101–114 (sections 2a and 4a;
the Belgian and Dutch figures as quoted there from Delobbe et al. 2005 and Holleman 2001). FMI's interpretation
guide for THI ("Nollarajan mukaan modifioidun rakeiden indeksin (THI) tulkintaohje", internal document, supplied
by the user). Ground truth: SPC preliminary hail reports, 20 May 2013;
Rauhala, J., 2011: Observations of a supercell structure, its visual appearance and relationship with severe
weather. *6th European Conf. on Severe Storms*, Palma de Mallorca.

## Couplet search, column history and other tools for Claude

Some analyses have no window yet. They are available to Claude through the MCP server (chapter 10):

- `find_couplets`: search a radius and time range for rotational and convergent couplets on every sweep, each
  with a reliability (higher, moderate, low) and the reasons;
- `column_history`: reflectivity per sweep and time above one point, with a "new updraft" cue (the first echo
  aloft before it reaches the lowest beam) and an edge-sensitivity mark; `†` marks a value that is a point target,
  and the cue uses the values without them. A 125 m sweep in the same beam as a 500 m one (0.4° beside 0.5°) is not
  the lowest beam: its maximum over four times the gates reads higher. With `nearest_echo_dbz` it also gives, per
  volume, the distance and bearing from the point to the nearest gate at or above that reflectivity (on the lowest
  500 m sweep, or `nearest_echo_elevation`; point targets left out; as precise as the gates: half a gate along the
  beam, half the ray's width across it) and, with the lightning overlay on, to the nearest stroke within its window.
  At Utö on 18 July 2017 the nearest 35 dBZ echo closed from 8.7 km (09:40) to 5.2 km (10:00), from the north;
- `local_wind_profile`: a wind profile from the velocities near one point;
- `lightning_summary`, `surface_obs` and the lightning per cell in `cell_track`. `surface_obs` with
  `water_temperature` lists FMI's wave buoys and tide gauges (hourly means) with their FMI names; `environment`
  gives the nearest water temperature (a buoy or tide gauge within 150 km and 3 hours, else ERA5's sea-surface
  temperature) with its station, distance, age and reliability, and ΔT(water − T850): 13 K or more means the water
  alone can drive convection. At Utö on 18 July 2017, 10 UTC, the reading used was the Northern Baltic Proper wave
  buoy (Pohjois-Itämeri aaltopoiju, 59.25 N 21.00 E), 63 km to the south-southwest: 16.0 °C (the Föglö Degerby
  tide gauge 62 km away read 16.2 °C over the hour, but harbour water counts at twice its distance), 11.4 K above
  the model's 850 hPa temperature. The tide gauges and the station names come from FMI's EDR service; the buoys'
  water temperature is not served there and comes from FMI's WFS.

The worked examples in chapter 11 use them.

> RadarView supports a specialist's judgement and is not a warning product.
