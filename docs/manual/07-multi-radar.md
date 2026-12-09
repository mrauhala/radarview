# 7. Multi-radar composites

RadarView can hold several radars in one session and draw them side by side or as one composite. The
composite is not a pre-made product: each pixel of a plan view or section, and each voxel of a 3D brick, samples
every radar's own polar volume, exactly as that radar's single view would, and combines the samples there.

> RadarView supports a specialist's judgement and is not a warning product.

## Loading several radars

- Open files of several radars together (File ▸ Open…, drag and drop, or the command line).
- Or open an event with several radars: `fmi,fiuta+finur,2021-06-22T13:30Z,14:30`, or every radar of a source
  within a distance: `fmi,Oulu~250km,2021-06-22T13:30Z,14:30`.

The radars join the session in the order their volumes arrive. A radar whose volumes are all closed leaves it.

## Radars in viewports

**⌘9** sets the multi-radar layout: radar A, radar B, their composite, and a 3D composite.

![Multi-radar layout](img/07-multi-radar.png)

*Figure 7.1. Utajärvi (A) and Nurmes (B) at 14:00 UTC on 22 June 2021, their max composite (C) and a 3D
composite with the Cores preset (D). Each radar sees the line at its own range and beam height. In C the bow is
continuous from Ii in the north to Äänekoski in the south.*

| Keys | Action |
|---|---|
| ⇧N / ⌥N | next / previous radar in the focused viewport (the session's radars, then the composite) |
| ⇧K | composite of all radars in the focused viewport on or off |
| ⇧P | the focused viewport's radar in composites on or off |
| ⇧G | composite method: max → nearest radar → lowest beam → linear-Z mean |
| ⇧I | what the composite shows: value → source radar → lowest beam height → radars measuring → A − B |
| ⇧B | dual-Doppler lobes on or off |
| ⌥⌘R | radars panel: visibility, weights, time offsets |

Range rings are not drawn in a composite: rings around one radar of several would mislead.

## Composite methods

| Method | At each point |
|---|---|
| max | the largest value of the radars that measure there; undetect only when no radar has a value |
| nearest radar | the measuring radar nearest the point (ground distance) |
| lowest beam | the measuring radar whose lowest sweep is lowest above the point (m MSL) |
| linear-Z mean across radars | a weighted mean, w = weight / (1 + (s/L)²) · exp(−(Δh/H)²), with s the distance from the radar and Δh the beam-height difference; reflectivity is averaged in linear Z. Column products (echo top, VIL) and other quantities are averaged as values, and the title then reads "mean across radars" |

Radial velocity, differential phase, hydrometeor class, fold numbers, SQI and SNR are never averaged or
maximised across radars: radial velocity from two radars is not the same quantity. For them, max and mean become
nearest radar. A composite of velocity is therefore a patchwork of each radar's radial component, and the
boundary between radars is a real discontinuity, not a feature.

Weights per radar are set in the radars panel. The default method is max.

## Time

A radar joins a composite when its volume nearest to the composite's time is within the time tolerance (Radars ▸
Time Tolerance: ±3, ±5, ±10 or ±15 min; ±10 min by default). The radars panel lists each radar's volume and its
offset from the focused viewport's time. A storm moving at 20 m/s moves 6 km in 5 minutes: check the offsets
before you compare features across radars.

## Diagnostics: where the composite comes from

**⇧I** (Radars ▸ Composite Shows) replaces the value with what made it.

![Source radar](img/07-diag-source.png)

*Figure 7.2. "Source radar" for the nearest-radar composite: blue where Utajärvi (fiuta) supplies the value,
orange where Nurmes (finur) does. The boundary is the line of equal distance.*

![Lowest beam height](img/07-diag-beam.png)

*Figure 7.3. "Lowest beam height": the beam-centre height above sea level of the lowest sweep that reaches each
point, the lowest over both radars. Near each radar it is below 0.5 km (dark blue); midway it is about 1–1.5
km, and at the edge of the coverage above 4 km. Echo below these heights is invisible to the composite.*

"Radars measuring" counts the radars with a value at each point. "Difference A − B" shows the difference
between two radars where both measure. Chapter 11 uses it to check the calibration of two radars and
attenuation behind a squall line ([Figure 11.2](11-worked-examples.md#a-two-radar-composite)).

## Dual-Doppler lobes

**⇧B** draws the dual-Doppler lobes of each radar pair: the areas where the two beams cross at between 30° and
150°, labelled with the pair (`fiuta–finur`). Inside them, two radial components could in principle be combined
into a horizontal wind. RadarView does not do this retrieval; the lobes only show where it would be possible.

![Dual-Doppler lobes](img/07-dual-doppler.png)

*Figure 7.4. The fiuta–finur lobes over the max composite. The western arc of the southern lobe crosses the bow
echo near Vaala; most of the bow lies outside the lobes, where a dual-Doppler wind would not be possible.*

## Limitations

- The composite combines what each radar measured, at its own beam height. A max composite mixes heights; check
  the lowest-beam diagnostic before you read a composite as "near the ground".
- C-band attenuation behind intense cores lowers one radar's view but not the other's; max hides this, the A − B
  difference shows it.
- Calibration differences of a few dB between radars show as steps at the boundaries of the nearest-radar and
  lowest-beam composites.
- Dealiasing and cells are computed per radar, on each radar's own volume. The caliper works on a velocity PPI
  of one radar.
