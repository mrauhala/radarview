# 4. Quantities and colour

## Measured quantities

Each letter key shows the first quantity of its list that the volume carries. The names are ODIM names;
NEXRAD moments are mapped onto them, and the title strip gives the NEXRAD name in brackets (`DBZH (REF)`,
`VRADH (VEL)`).

| Key | Shows (first available) | Notes |
|---|---|---|
| Z | DBZH, DBZHC, DBZ | reflectivity after the provider's clutter filter |
| T | TH | total reflectivity, before clutter filtering |
| V | VRADDH (derived), VRADH, VRAD, VRADV | dealiased by default; **⇧V** switches to raw VRADH |
| W | WRADH, WRAD, WRADV | spectrum width |
| D | ZDR, ZDRC | differential reflectivity |
| C | RHOHV, RHOHVC | co-polar correlation coefficient |
| K | KDP | specific differential phase |
| P | PHIDP, UPHIDP | differential phase |
| H | HCLASS, CLASS | the provider's hydrometeor classification, as published |
| N | SNR, SNRH, SNRV | signal-to-noise ratio |
| Q | SQIH, SQI, SQIV | signal quality index |

**Data ▸ Elevation** lists the sweeps that carry the current quantity. Moments without a key (for example
FMI's DBZX or TX) cannot be chosen in the window; offscreen renders can show any moment with `--quantity`, and
Claude can ask for any moment by name.

## Derived quantities

RadarView computes these in the background for every loaded volume. They carry a blue `derived` pill in the
title strip.

| Key | Name | What it is |
|---|---|---|
| V | VRADDH | dealiased radial velocity (chapter 6). If the file has its own VRADDH and it passes RadarView's checks, the provider's field is shown as it is; otherwise it is replaced, and the title says so (`provider VRADDH rejected`) |
| ⇧O | VCONF | the dealiaser's confidence in each gate's fold, 0–100 % |
| ⇧F | VFOLD | fold numbers: how many times 2·NI dealiasing added or removed at each gate |
| S | SRV | storm-relative velocity: VRADDH minus the storm motion's radial component |
| ⇧A | ASHR | azimuthal shear, LLSD, m/s/km |
| ⇧D | RSHR | radial divergence, LLSD, m/s/km |
| ⇧T | THMDBZH | TH − DBZH: the reflectivity the clutter filter removed |

> RadarView supports a specialist's judgement and is not a warning product.

## Quality control at a glance

![Quality-control layout](img/04-quality-control.png)

*Figure 4.1. Layout ⌘3 around Utajärvi, 22 June 2021 14:00 UTC. A: TH, with the ground clutter ring around the
radar (the speckled red within about 20 km). B: DBZH, where the clutter filter has removed most of it: the
dark gates near the radar are undetect. C: SQIH, 0 to 1. D: WRADH; the removed clutter gates are dark here
too.*

Read B against A before you trust a weak echo near the radar. **⇧T** shows the difference (TH − DBZH)
directly.

## Raw and dealiased velocity

![DBZH, dealiased and raw velocity, RHOHV](img/04-raw-vs-dealiased.png)

*Figure 4.2. Layout ⌘2 with viewport C switched to raw velocity. C (VRADH) folds over and over: the Nyquist
velocity of this 0.3° sweep is only 7.6 m/s, so the colours wrap every 15.2 m/s. B (VRADDH) is the
dealiased field, with its pills `dealias good 93 %` and `derived`. The yellow patches in B north-east of the
radar are values above +32 m/s, the top of B's colour range.*

## Colour scales

The default scales are safe for colour-vision deficiency and perceptually ordered:

- reflectivity: ChaseSpectral, with the darkest 20 % cropped so weak echo stays visible on the dark background;
- velocity: cmocean balance, red away from the radar, blue towards it;
- shear, divergence and composite differences: Crameri vik (diverging);
- dual-pol and quality quantities: their own scales; RHOHV has a stretched scale near 1.

Every scale keeps its lowest colour clearly lighter than the background, the undetect grey and the nodata
hatch. Values beyond the range are drawn in end colours: yellow above, cyan below for velocity; the colour bar
shows these as end markers.

**View ▸ Conventional Palettes** switches to the familiar stepped NWS-style palettes. They are not safe for
colour-vision deficiency.

![Conventional palettes](img/04-conventional.png)

*Figure 4.3. The dual-pol layout with conventional palettes: Ahti cell near Oulu, 21 June 2021 11:40 UTC. The
reflectivity is in 5 dB bands, velocity in green (towards) and red (away). ZDR and RHOHV keep their scales.*

![Default palettes](img/04-dualpol.png)

*Figure 4.4. The same view with the default palettes. Compare the core south of Oulu in A and the inbound
area near Oulunsalo in B. In C, the purple north-west of the cores is negative ZDR (about −2 dB) on the far
side of the cores from the radar, where differential attenuation at C band is expected: read ZDR there with
care.*

## Colour ranges

| Action | How |
|---|---|
| Reflectivity range presets | ⌥1 Standard −15…75 dBZ; ⌥2 Snow / winter −10…40 dBZ; ⌥3 Clear air −25…20 dBZ |
| Window/level any quantity | hold **⌥W** and drag (→ wider span, ↑ higher centre), or drag with the right mouse button |
| Reset the range | double-tap **⌥W**, or View ▸ Range ▸ Reset Colour Range |

Velocity ranges:

- **Raw velocity** (VRADH) uses ±NI of the sweep, so every colour is a measured value. The pill reads
  `raw (⇧V: dealiased)`; NEXRAD titles add "aliased beyond ±26.1 m/s".
- **Dealiased and storm-relative velocity** use an adaptive range by default: the 99th percentile of the
  absolute velocity of the echo on that sweep, rounded, between ±8 and ±100 m/s. The title shows it, for
  example `colours ±32 m/s (adaptive)`. **Analysis ▸ Adaptive Velocity Colour Range** turns this off; the range
  is then ±max(NI, 32) m/s.
- **While a loop plays**, all frames share one velocity range (a robust maximum of their adaptive ranges), so
  a colour means the same speed in every frame. A range you set yourself always wins.

On the command line, `--colour-range QUANTITY=min,max` sets a range as ⌥W does (chapter 12); without it,
offscreen renders use the defaults.
