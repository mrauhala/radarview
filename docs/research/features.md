# Feature plan for a native macOS viewer of C-band dual-pol radar polar volumes (ODIM HDF5)

This is research only; no code was written. Claims that come from a source are cited (list at the end). Statements marked **(assessment)** are my design judgement. All thresholds are starting points that the user can adjust. Most of them were derived for S-band radars in the US and need local tuning for C-band and for Finland.

---

## 0. Ten design positions that drive everything below

1. **One shared 4D cursor (lat, lon, height, time).** Every view reads it and every view can move it. This is the medical MPR crosshair, and it is the main thing that would set this app apart. FSI tried linked 2D/3D panels in AWIPS, but it was disabled at most offices for performance reasons and then removed. Its replacement, a 3-panel combination, was still marked beta/unstable. The idea was sound; the implementation was not. **(assessment)**
2. **Show native gates and never smooth by default.** FSI's design requirement was native spherical data with no resampling. Resampling scalar radial velocity breaks its vector meaning. Forum users consistently want velocity left unsmoothed. Display interpolation should be a visible toggle that only applies to continuous fields. Velocity and categorical fields are never interpolated.
3. **Be honest about geometry.**
   - Show beam height and beam width everywhere.
   - Vertical sections show the gaps between sweeps by default, with a toggle to interpolated. NSSL researchers preferred the gapped view, and it teaches users the sampling limits.
   - Every sweep keeps its own timestamp.
4. **"Scroll moves through the third dimension" in every view**, as in CT slice scrolling:
   - in a PPI it changes elevation
   - in a CAPPI it changes height
   - in a vertical section it slides the plane sideways
   - in 3D it moves the clip plane
   - with a modifier it scrubs time.
5. **Thick-slab sections and layer maxima** solve the common problem of a cross-section line that misses the core.
6. **One-click cell segmentation with statistics and trend curves.** This is the radar version of medical region growing plus time-intensity curves.
7. **3D comes in v1, is always linked to the 2D views, and is never the main surface for decisions.**
   - FSI's own design paper warned against being "seduced by pretty pictures". It also noted that isosurfaces smooth the native data and that forecasters kept falling back to 2D.
   - Users call RadarOmega's volumetric 3D "almost unusable" because of lag.
8. **Data quality is first-class.**
   - "No data" (never radiated), "undetect" (radiated, nothing seen) and "filtered by your QC" look different on screen.
   - Corrected and uncorrected versions of a quantity (TH vs DBZH, ZDR vs ZDRC, VRAD vs VRADC) are always labelled.
   - Hold-to-peek shows the unfiltered data.
9. **Colour maps safe for colour-vision deficiency are the default.** The conventional palettes are one click away and can be locked for operations.
10. **Tuned for Nordic conditions:**
    - shallow snow and beam overshooting
    - low melting layer
    - low winter sun causing sun spikes
    - ducting over the Baltic
    - wind farms
    - Wi-Fi (RLAN) interference at 5.6 GHz
    - dual-PRF artefacts.

---

## Part A — What needs to be seen

Some views are used in every phenomenon below:
- **XS**: a vertical cross-section along any line.
- **Pseudo-RHI**: a vertical section along a radial from the radar.
- **QVP**: a quasi-vertical profile, i.e. the azimuthal average of a high-elevation sweep plotted as time against height (Ryzhkov et al. 2016).
- **H0**: the environmental 0 °C height, taken from NWP or a sounding. It should be overlaid on every vertical view, together with the −10 °C and −20 °C lines.

### A1. Convective storms

| Phenomenon | Quantities | Best view | Signatures and typical thresholds | C-band / Nordic caveats |
|---|---|---|---|---|
| **Convective cores and updrafts** | DBZH, TH, ZDR, KDP, VRADH aloft | CAPPI stack (2/4/6/8 km) or a lightbox of all tilts; XS from the inflow gradient through the core to the top; MAX with side panels; 3D shells at 45/55 dBZ | 45–50 dBZ cores reaching above H0 (vigorous cells reach the −20 °C level); echo overhang on the inflow side; storm-top divergence (paired radial velocities near the echo top), whose strength scales with updraft strength and hail size (Witt & Nelson 1991) | Attenuation hides cores lying behind other cores. Compare TH, DBZH and PHIDP. At range, the gaps between elevations make vertical structure coarse. |
| **Echo tops / overshooting tops** | DBZH | Echo-top map, XS, time–height per cell | Echo top at 18 or 20 dBZ (US practice is 18 dBZ); 45/50 dBZ tops for hail; overshooting means the echo top exceeds the NWP tropopause | Echo tops step up and down with the elevation gaps, read too high at long range because of beam width, and read too low near the radar (cone of silence). Show an echo-top uncertainty band (highest sweep with echo vs the next sweep up). The Nordic summer tropopause is about 10–11 km, so absolute top thresholds must be set locally. |
| **Hail** | DBZH, ZDR, RHOHV, KDP, HCLASS, H0 | Pseudo-RHI through the core along the radial (needed to see three-body scatter, which runs along the radial); minimum-RHOHV column; 3D "hail alpha table" | Z ≥ 55 dBZ; ZDR about 0 (±0.5 dB) in dry hail aloft; RHOHV 0.85–0.95; KDP small for that Z; HDR > 0. Waldvogel: the 45 dBZ echo reaching ≥ 1.4 km above H0 makes hail likely, with probability of hail (POH) rising with height (all hail cells met this, but only about 50% of cells meeting it had hail). VIL density ≥ 3.5 g/m³ (Amburn & Wolf, US). GR2Analyst's hail alpha table makes ≥ 60 dBZ opaque with a semi-transparent 50 dBZ halo. | **At C-band, large raindrops and melting hail resonate.** That gives *high* ZDR and very low RHOHV near the ground instead of ZDR ≈ 0, so S-band rules do not carry over. Differential attenuation "hot spots" make ZDR unreliable. Three-body scatter spikes are more common at C-band but do not on their own indicate large hail there. |
| **Three-body scatter spike (hail spike)** | DBZH, ZDR, RHOHV, VRADH | PPI plus pseudo-RHI along the radial | Weak, radially elongated echo 10–30 km beyond the core; very high ZDR (> 5 dB) and RHOHV < 0.5 (Kumjian et al.); spurious inbound velocities | Same C-band caveat as for hail. |
| **ZDR columns** | ZDR (calibrated), H0 | CAPPI at H0+1 km and H0+2 km; XS with isotherms; **3D isosurface of ZDR = 1 dB clipped below H0** (one of the best uses of 3D); column-depth map | Region of ZDR ≥ 1 dB above H0. Snyder et al. 2015 measure the depth of the 1 dB isosurface. Columns can extend more than 3 km above H0; their height correlates with updraft strength, and they often precede hail and severe weather. | Needs ZDR calibrated to about ±0.2 dB. Differential attenuation behind cores wipes columns out. At 100 km the beam is about 1.75 km wide, which dilutes columns that are only 2–5 km wide. |
| **KDP columns, KDP foot** | KDP, H0 | Same as ZDR columns | KDP enhanced above H0, often offset from the ZDR column (because of shear). The "KDP foot" is its low-level continuation. | KDP at C-band is about 1.8× the S-band value for the same rain, so scale thresholds up (≈ 1.5–2 °/km instead of about 1 °/km). **(assessment)** |
| **BWER / WER** | DBZH | XS from the low-level reflectivity gradient to the storm top (Lemon technique); mid-level CAPPI (2–6 km) showing a "doughnut"; 3D view with a clip plane through the updraft | A weak-echo vault capped by ≥ 45–50 dBZ echo aloft, on the inflow side | Can be faked by anvil spreading or fast storm motion. Lost to overshooting at long range and to the cone of silence close in. |
| **Hook echo, ZDR arc, TDS** | DBZH, ZDR, RHOHV, SRV | 4-panel lowest tilt, zoomed in, unsmoothed | Hook-shaped appendage on the rear flank; ZDR arc along the forward-flank edge (drop size sorting); tornado debris signature (TDS) of RHOHV ≲ 0.8–0.9 with low ZDR and moderate-to-high Z, co-located with a velocity couplet | Finnish tornadoes are mostly weak, so a TDS will be rare and small. |
| **Mesocyclone, velocity couplet, TVS** | VRADH (dealiased), SRV, azimuthal shear | 4-panel SRV; lightbox of all tilts; XS across the couplet; **Vrot caliper**; rotation tracks | Vrot = (Vout − Vin)/2; diameter ≲ 10 km; ≥ 2 tilts deep; persists ≥ 2 scans. A TVS is gate-to-gate shear between adjacent azimuths at low tilts. Tornado likelihood rises with low-level Vrot and the significant tornado parameter (STP) (Smith et al. 2015). Gate spacing grows with range, so shear must be normalised for range. | **A dual-PRF outlier can look exactly like a gate-to-gate couplet.** Always show whether dual-PRF correction is on, and offer one-key access to the raw data. US Vrot thresholds should not be used as hard alarms in Finland. Show the numbers together with range and beam height. |

### A2. Wind phenomena

| Phenomenon | Quantities | Best view | Signatures | Caveats |
|---|---|---|---|---|
| **Rear-inflow jet, bow echo, QLCS mesovortices** | SRV/VRADH, DBZH | XS normal to the line through the bow apex; SRV moving with the line; mid-level tilts | Band of enhanced velocity at 2–5 km behind the line, descending towards the apex; rear-inflow notch in reflectivity; bookend vortices. The Three Ingredients Method uses: 0–3 km line-normal shear > 30 kt, cold pool roughly balanced with shear, and a rear-inflow jet or surge. SRV is the best way to see surges. | Only the component along the beam is seen, so the jet is clearest when the radar looks along it. |
| **MARC (downburst precursor)** | VRADH | Mid-level tilts, XS | Mid-altitude radial convergence at about 4–7 km, in or just ahead of the leading cores. Lead time is about 10–30 min (NWS) or 5–15 min (NSSL). | Badly underestimated when the convergence is perpendicular to the beam. |
| **Downbursts / microbursts** | DBZH, KDP, ZDR, VRADH, WRADH | Cell-following time–height of maximum Z; pseudo-RHI through the core; lowest-tilt velocity | Descending reflectivity core (can drop within about 7 min); VIL falls; KDP/ZDR cores aloft; divergence near the ground | Needs rapid updates. Use FMI's 5-minute low-level sweeps. |
| **Gust fronts, outflow boundaries, sea and lake breezes, convergence lines** | DBZH at low thresholds, RHOHV, VRADH, WRADH, divergence | Lowest tilt within about 80 km, using a **high-sensitivity window** (−10 to 20 dBZ); divergence product | Fine line of 0–25 dBZ (insects or Bragg scatter); a wind shift or convergence in velocity; low RHOHV where the scatterers are biological | In the Nordic winter there are no insects, so boundaries are often invisible. Sea-breeze fronts along the Gulf of Bothnia and Gulf of Finland are common in summer. |
| **VAD/VVP wind profiles, wind shear** | VRADH (+ ODIM vertical-profile quantities `ff`, `dd`) | Time–height wind barbs; hodograph; zero-isodop contour overlay on the velocity PPI | An S-shaped zero isodop means veering wind; a "bullseye" means a low-level jet | Needs scatterers. In clear-air winter conditions the profiles are sparse. |

### A3. Stratiform and winter precipitation

| Phenomenon | Quantities | Best view | Signatures | Nordic notes |
|---|---|---|---|---|
| **Melting layer / bright band** | DBZH, ZDR, RHOHV | **QVP time–height**; ring on a high-elevation PPI; XS | Z enhanced by about 5–10 dB, ZDR peak about 1–2.5 dB, RHOHV dip to about 0.85–0.97, lying a few hundred metres below H0 | The melting layer is often below 1 km and can reach the ground. It then sits in the lowest sweeps at close range, which inflates QPE and confuses the hydrometeor classes. FMI's vertical-profile correction adjusts its ground reference value when the bright band reaches the ground. |
| **Snow bands and generating cells** | DBZH, ZDR, KDP, RHOHV | QVP; polyline XS across the band; lowest PPI with a beam-height and overshoot overlay | Generating cells near cloud top with fall streaks. ZDR and KDP enhanced in the dendritic growth zone (about −10 to −20 °C); ZDR and KDP there are anti-correlated and depend on cloud-top temperature (Griffin et al. 2018). Below that, aggregation: Z rises and ZDR falls downwards. | Sea-effect bands over the Gulf of Finland and Gulf of Bothnia (Mazon et al. 2015; Olsson et al. 2017). FMI says winter snowfall is seen only to about **120 km** (summer rain to about 250 km). Snow is typically only 2–5 km deep. |
| **Freezing rain / ice pellets** | DBZH, ZDR, KDP, RHOHV, NWP temperature | QVP and RHI with NWP temperature contours | Melting layer aloft (warm nose). For ice pellets, a refreezing signature below the melting layer: ZDR and KDP up, RHOHV down, Z decreasing (Kumjian et al. 2013). When the refreezing layer descends to the ground, a transition from ice pellets to freezing rain follows (Tobin & Kumjian 2017). | Freezing rain itself looks like rain on radar. Only a sub-zero surface temperature identifies it, so observations or NWP overlays are mandatory. |
| **Stratiform vs convective** | DBZH | CAPPI at 2–3 km; XS; classification overlay | Convective: ≥ about 35–40 dBZ peaks above the background (Steiner et al. 1995), deep, no bright band. Stratiform: bright band present, horizontally uniform. | |

### A4. Non-meteorological echoes and artefacts (essential for quality-control work)

| Artefact | How it looks | Best view |
|---|---|---|
| **Ground clutter / anomalous propagation** | High Z, zero velocity, narrow width, low and noisy RHOHV, high texture. Anomalous propagation appears suddenly. | TH − DBZH (clutter removed, CCOR); texture; loop |
| **Sea clutter / ducting** | Patchy low-elevation echo over the sea; RHOHV < 0.8; noisy ZDR. Ducting in the northern Baltic peaks in spring and summer and can last for days. | Lowest tilt plus RHOHV; loop |
| **Insects and birds** | Insects: Z 0–20 dBZ, ZDR very high (> 3–8 dB), RHOHV < 0.8, velocity matches the wind. Birds: velocity departs from the wind; take-off rings at dusk during migration. | ZDR/RHOHV pair; VAD residual |
| **Wind turbines** | Fixed point targets with high spectrum width (the blades spread the Doppler spectrum), non-zero velocity, and shadowing behind them. DWD papers say no filter yet removes them reliably in operational data. | WRADH; a long-term accumulation map; a known-turbine overlay |
| **RLAN interference** | Narrow radial spokes at fixed azimuths, often intermittent, with Z rising with range (noise scaled by r²), low SQI and RHOHV, random ZDR. More than 90% of C-band radars see interference every year (Météo-France). | **B-scan (azimuth × range)**, where spokes become vertical lines; SQI |
| **Sun spikes** | A single radial at the sun's azimuth and elevation, Z rising with range. **At Finnish latitudes the noon sun at the winter solstice is only about 6° high in Helsinki and at or below the horizon in Lapland, so sun spikes hit the low tilts throughout the winter day.** They are also useful for checking antenna pointing and monitoring ZDR (Huuskonen & Holleman). | Computed sun-position marker overlay |
| **Beam blockage** | Persistent azimuthal wedges of low Z. PHIDP and KDP are unaffected, so KDP-based QPE is robust there. | Long-term accumulation; DEM-based partial-beam-blockage overlay (wradlib provides this); comparison with a neighbouring radar |
| **C-band attenuation** | Weak or missing echo and negative ZDR radially behind intense cores, with a PHIDP ramp. Can reach 10 dB or more through squall lines. Correct with PHIDP (rule of thumb α ≈ 0.08 dB/°, β ≈ 0.02 dB/°) or ZPHI (wradlib). | PHIDP PPI; TH vs DBZH vs corrected; neighbouring radar |
| **Velocity aliasing** | Abrupt jumps between +NI and −NI. | Colour map with high contrast at ±NI (cmocean balance) |
| **Dual-PRF errors** | Isolated gates off by discrete multiples of the Nyquist velocity, clustered near shear (Holleman & Beekhuis 2003; Joe & May 2003; Alford et al. 2022). They mimic couplets. | Raw vs corrected toggle; outlier markers |
| **Range folding** | Second-trip echoes placed at r − r_max: narrow, radially stretched, low SQI and RHOHV, noisy velocity. FMI's dual-pol mode uses time-domain processing, which rules out random-phase second-trip filtering. | Ring at r_max computed from `how/lowprf`, `how/highprf`, `how/prt` |

### A5. Nordic specifics to build in

**Beam height at the 0.3° lowest elevation** (4/3 effective Earth radius, 1° beam):

| Range | Beam centre | Beam width |
|---|---|---|
| 50 km | 0.4 km | 0.9 km |
| 100 km | 1.1 km | 1.75 km |
| 150 km | 2.1 km | 2.6 km |
| 200 km | 3.4 km | 3.5 km |
| 250 km | 5.0 km | 4.4 km (half-power from about 2.8 to 7.2 km) |

Snow 2–5 km deep is therefore overshot beyond about 120–150 km, and FMI's overshooting-probability work supports this. The app needs:
- a probability-of-overshoot / beam-height shading overlay on every PPI and composite
- melting-layer height display on every view
- sun spikes, ducting, wind farms and RLAN treated as everyday cases, not edge cases
- multi-radar views: the radars overlap heavily, and Swedish, Estonian and Norwegian data are available through OPERA/BALTRAD.

Note: published descriptions of FMI's scan strategy differ. The 2016 AMT paper describes 12 elevations from 0.3° to 45° every 15 min, with the lowest 6 repeated every 5 min; a 2015 FMI presentation says 14 elevations. **Never hard-code the scan strategy; read it from the files.**

---

## Part B — Traditional products and tools, and how existing software presents them

### B1. Product and tool catalogue (with implementation notes)

| Product / tool | Implementation and interaction notes |
|---|---|
| **PPI** | Draw native gates as annular sectors on the GPU. Map projection plus a beam-height-at-cursor readout. Elevation via ↑/↓ or scroll. Lightbox of all tilts on demand. |
| **RHI / pseudo-RHI** | Vertical section snapped to a radial (hold ⇧ while drawing). Draw each sweep as its real beam band (curved, with its true width). Gaps shown by default; `I` toggles interpolation. |
| **CAPPI / pseudo-CAPPI** | Height slider plus scroll. Areas filled from the lowest or highest sweep ("pseudo") are hatched. Heights can be set relative to H0 (e.g. "0 °C + 2 km"). |
| **MAX (column maximum with N–S and E–W side panels; IRIS-style)** | Generalise it: the layer limits and the side-projection axes are user-chosen, e.g. along and across storm motion. This is a thick-slab maximum projection. |
| **Echo top (several thresholds), VIL, VIL density, POH / MESH / probability of severe hail** | Computed per volume, shown as maps and as cell attributes. Echo-top uncertainty band from the elevation gaps. ODIM already defines `POH`, `POSH`, `MESH`, `VIL`, `HGHT`. |
| **Arbitrary vertical cross-section** | Drag endpoints, drag the whole line, ⌥-drag to rotate around its centre, scroll to slide it sideways. Updates at 60 fps or better while dragging, and keeps updating during animation (an FSI design requirement). Snap modes: radial, along storm motion, normal to storm motion. Polyline/curved sections in v1 (IRIS Focus already supports curved sections for fronts and rain bands). |
| **Time–height** | (a) QVP; (b) a profile above the cursor through time; (c) a cell-following maximum per height (shows descending cores and updraft pulses). |
| **VAD / VVP** | Time–height wind barbs plus a hodograph; read ODIM vertical-profile files where present. |
| **Storm-relative velocity** | Storm motion from: dragging an arrow; two clicks on a feature at two times (as GR2Analyst's "storm motion from marker"); or the cell tracker. FSI also required a manual override of storm motion. |
| **Velocity dealiasing** | v1. Region-based or 4D dealiasing plus a dual-PRF outlier correction step. Raw is always one key away. Write the result as `VRADDH` (the ODIM name). |
| **Azimuthal shear / divergence; rotation tracks** | Linear least-squares derivatives (LLSD; Smith & Elmore 2004), with a 3×3 median prefilter and a reflectivity mask (MRMS raised the mask to 40 dBZ to suppress dealiasing errors). Rotation tracks = maximum over a time window. ODIM has `ASHR` and `RSHR`. |
| **Hydrometeor classification** | Display HCLASS, which FMI codes 0–6: no signal, non-met, rain, wet snow, dry snow, graupel, hail. Vaisala's native 1-byte HCLASS can pack up to 3 classifiers, so decode bit fields per source. Categorical data is never interpolated. Hover shows the class name. |
| **QPE** | R(Z), R(KDP) and R(A) with C-band coefficients; snowfall from Z–S; accumulations. v1/later. |
| **Cell identification and tracking** | 3D threshold-based region growing (Part C) plus a simple overlap-based tracker. Cell table with trend sparklines. |
| **Linked multi-panel (4-panel dual-pol)** | Linked time, cursor, zoom and elevation, with lock icons per link. Up to 4 synchronised panels is also the IRIS Focus norm. |
| **Animation / looping** | Steps by real time (scan times are irregular), not by frame index. Rock (back-and-forth) mode, dwell on the last frame, per-sweep "virtual volume" updates, and an age-of-data badge. |
| **Probes / readouts** | Hovering shows **every quantity** at that gate, plus azimuth, range, beam centre/bottom/top height, ray time, lat/lon. Click pins a probe. HawkEye's "click point data" panel showing all fields is a good model. |
| **Range rings, beam-height and distance/bearing tools, storm-track projection** | Rings labelled with beam height. Measurement tool shows distance, bearing and the height difference. Track projection gives time-of-arrival ticks at towns. |

### B2. Existing software: what to borrow and what to avoid

| Software | Notable features | Praise | Complaints / limits | Borrow |
|---|---|---|---|---|
| **GR2Analyst 3** | NEXRAD Level II; user-defined products; GPU direct volume renderer (Z, V, SRV, width, KDP) with alpha tables; SRV isosurfaces; dealiasing toggle; drag-and-rotate cross-section in a separate window; rotation detection; storm motion from marker | Analytical power; native data; hail alpha tables | Windows only. The vendor positions the 3D renderer as qualitative: you must return to 2D products to quantify threats. Cross-section opens in a separate window instead of a linked panel. | Alpha-table presets; user-defined products; storm motion from marker |
| **GRLevel3** | Level III products | Light and cheap | Limited to Level III resolution and tilts | — |
| **RadarScope** | Fast and crisp native rendering; SRV; super-resolution data; dual-pol; Tier 2 adds a 30-day archive and hail/shear contours; uses the CVD-friendly HomeyerRainbow colour map | Speed, fidelity, users report no smoothing | Subscription tiers; 2D only (no cross-section or 3D documented) | Speed and minimalism |
| **RadarOmega** | Mobile and desktop; 3D MRMS and volumetric radar in the top tier; custom colour tables | Users like the 3D views | 3D "laggy… almost unusable"; paywall layering | Evidence that 3D must be fast or not shipped |
| **Supercell Wx** | Free, MIT licence, Qt; Level 2 and 3; grid of panes (e.g. 2×2); placefiles; runs on macOS 14+ on Apple silicon | Open and free | No 3D, cross-section or dealiasing documented | Placefile support for interoperability |
| **AWIPS D2D, FSI, 3-panel combo** | All-tilts stepping, SAILS low-level rescans, virtual volumes. FSI: PPI + CAPPI + dynamic vertical section + "3D Flier" with a linked sampling cursor, storm-following mode, gaps/interpolated toggle. | The concept | FSI disabled for performance and removed; the 3-panel replacement was beta, could not update SRM cross-sections, and was "not stable" for operational use | **The panel concept, done fast:** virtual volume, gaps toggle, storm-following frame |
| **Vaisala IRIS / IRIS Focus** | Full product set incl. MAX with side panels; up to 4 time- and location-synchronised panels; curved cross-sections; tracking tool | Mature, complete | Vendor-bound workflow **(assessment)** | Curved sections; MAX |
| **Leonardo/Gematronik Rainbow (5 → 7)** | Network management, product generation, display; MAX-type products are common in European suites | | Product-generation oriented rather than interactive **(assessment; Rainbow 5 details not verified)** | |
| **NCAR CIDD / Solo / HawkEye / HawkEdit (LROSE)** | Polar-native research display; B-scan, PPI and RHI; all-field click readout; Solo-style interactive editing merged into HawkEdit | Research-grade, native polar | Linux-centric, dated user interface, steep learning curve **(assessment)** | B-scan; editing as a separate, explicit layer |
| **Py-ART, wradlib, xradar** | Reference algorithms: region-based dealiasing, phase processing, ZPHI and constrained attenuation correction, Gabella clutter filter, DEM beam blockage; CVD-safe colour maps (cmweather) | Transparent and scriptable | Not interactive, too slow for operations | Algorithms to port or validate against; colour maps |
| **Unidata IDV / McIDAS-V; Met.3D** | 3D, RHI, CAPPI, isosurfaces; Met.3D reads ODIM polar volumes | Research 3D | Heavy, Java-based (IDV) **(assessment)** | — |
| **NinJo** | Radar layer for Cartesian and polar data with single-radar and single-cell drill-down; cell-algorithm layer (SCIT, MeteoSwiss TRT); vertical cross-sections; time-synchronised layers. Used operationally by 6 weather services. | Integrates everything | General-purpose workstation, not a radar deep-dive tool | Drill-down from composite to single radar to single cell |

**Recurring user themes:**
- **Latency.** Wait for complete volumes vs update sweep by sweep. Answer: virtual volume with per-sweep age.
- **Smoothing.** Hides gate-level structure and smears velocity couplets; Windy users ask to turn it off. Answer: off by default, visible toggle.
- **Clutter.** Users want both raw and filtered data. Answer: QC quasimode (hold a key to see unfiltered data).
- **CVD-unfriendly NWS palettes.**
- **3D lag.**
- **Platform lock-in** (Windows-only GRLevelX).
- **Paywalled tiers.**

---

## Part C — Ideas from medical imaging software, translated to radar

Value ratings: **H** = high, **M** = medium, **G** = gimmick.

| Medical feature (source products) | Radar analogue | Value |
|---|---|---|
| **MPR with linked crosshair** (3D Slicer: Shift-move moves the crosshair in all views; ITK-SNAP: 3 linked orthogonal views, linked cursor even across sessions) | The **4D cursor**: a PPI or CAPPI plus two orthogonal vertical sections (along the radial and across it, or along and across storm motion) through the cursor point. Each view shows "localizer lines" marking the others' planes (section line on the PPI, CAPPI height and PPI cone trace on the section). The cursor is geographic, so it works across radars. | **H — the core of the app** |
| **Oblique MPR / rotating crosshair** | Rotate the section around the cursor by dragging a handle; snap to radial or storm motion. Non-vertical tilted planes (for tilted updrafts) are less useful. | Vertical: **H**. Tilted: **M** |
| **Curved planar reformation** (vessel centreline) | Polyline or spline section along a squall line, sea-effect band, front, cell track, flight route or highway. **A track-following section through time** gives a space–time (Hovmöller-like) diagram. | **H** |
| **Thick-slab MIP / MinIP / average** (Horos/OsiriX: mean, MIP, volume rendering; Weasis MIP thickness) | (a) Vertical section with a ±1–5 km slab maximum, so a slightly misplaced line still catches the core. (b) Layer-maximum CAPPI (generalised MAX). (c) **Column MinIP of RHOHV** (non-met, debris, hail, melting layer). (d) Slab average to calm noisy KDP. | **H** |
| **Window/level** (drag adjusts range and centre) | Hold `W` and drag: horizontal = width (dBZ span), vertical = centre. Presets: convective −15…75, snow −10…40, clear air −25…20. Double-tap `W` resets. **Operations mode locks the standard tables**, because forecasters rely on fixed colours. **(assessment)** | **H** for research and winter; ops must be lockable |
| **Transfer-function editor + presets** (Slicer volume-rendering presets) | 3D opacity tables: "cores 45/55/65 dBZ", "hail ≥ 60 opaque + 50 halo" (GR2Analyst), "updraft: ZDR ≥ 1 dB above H0", "melting layer", "snow band". The editor stays hidden by default. | **M** |
| **Tissue-type presets** | Hydrometeor presets: show only hail + graupel classes in 3D or as a 2D mask. | **M–H** |
| **Clip / crop box** | Storm-centred region of interest; clip plane that cuts the storm in half (shows a BWER); clip below H0 (ZDR columns). **3D is useless without this.** | **H** (for 3D) |
| **Scalpel / sculpt** | Manual masking of clutter or artefacts (Solo-style), kept as a separate, exportable mask layer that never overwrites data. | Research **M**; ops **G** |
| **Cine loop** | Loop stepped by real time; rock mode; dwell; speed set by scroll on the timeline. | **H** |
| **4D scrubbing** | Timeline with ticks for each sweep; Shift+scroll scrubs; QVP or time–height strip used as a navigator (click to jump to a time). | **H** |
| **Hanging protocols** (rule-based layouts by modality, prior comparison) | Task layouts (see E3), selectable by ⌘1–⌘5; optional auto-suggestion by season or event. | **H** |
| **Synchronised scrolling across series** | Linked elevation, time and zoom across panels and across **radars** (two neighbouring radars stepping through the same geographic point). | **H** |
| **PET/CT fusion** (blend percentage) | 2D: Z contours over velocity (classic); ZDR or KDP over Z with opacity; swipe/curtain or checkerboard comparison. 3D: Z isosurface coloured by SRV (rotation) or ZDR. NWP isotherms and lightning on sections. | 2D **H**; 3D coloured isosurfaces **M** |
| **ROI statistics / histograms** | Lasso or box statistics; **Z–ZDR 2D histogram** (ZDR bias check in light rain or dry snow); time series of ROI statistics. | QC/research **H**; ops **M** |
| **Measurements** | Distance and bearing with height; **couplet caliper**: two clicks snap to the velocity extremes and give Vrot, ΔV, diameter, range, beam height and a gate-to-gate flag. | **H** |
| **Region growing / segmentation, volume measurement** (OsiriX growing region; Slicer seeds; ITK-SNAP active contours) | Click a cell → 3D region grows at 40 dBZ (scroll while held to change the threshold) → volume, maximum Z and its height, 45/50 dBZ tops, VIL/VIL density, POH/MESH, ZDR-column volume and depth, centroid, motion. Tracked automatically through time. | **H** |
| **Time-intensity curves** (perfusion imaging) | Cell trend graphs: maximum Z, VIL, echo top, ZDR-column depth, Vrot through time. A falling VIL with a descending core signals a downburst. | **H** |
| **Subtraction imaging** (angiography) | ΔZ between scans (growth/decay); TH − DBZH (what clutter filtering removed); ZDR minus expected ZDR(Z). | QC **H**; ops **M** |
| **Endoscopic fly-through** | Flying into a BWER. | **G** (education only) |
| **Cinematic rendering** (Siemens says it is for communication and education, not diagnostic reading) | Media and outreach stills and videos. Basic shading and ambient occlusion do help 3D shape perception. | **G** for analysis; **M** for outreach |
| **Isosurface extraction** | 45/55 dBZ, ZDR = 1 dB above H0, RHOHV = 0.85. FSI cautions that isosurfaces smooth native data. | **M** |
| **Key images / bookmarks** | `B` saves the full state (layout, time, cursor, sections, note) to an event log; export to PNG/MP4 with metadata. Supports post-event review and verification. | **H** |
| **Prior vs current comparison** | Same storm 15/30 min earlier in a storm-relative frame; this radar vs its neighbour; uncorrected vs corrected. | **H** |
| **Pixel inspector / loupe** | Hold ⌥ to show a small grid of raw gate values with their codes (raw, undetect, nodata). | Research/QC **H** |
| **Computer-aided detection (CAD) marks** | Algorithm icons (meso, TVS, hail, sun spike, RLAN), always togglable and always showing their evidence. The medical lesson: CAD output biases readers. | **M** |
| **Motion correction / registration** | Advection-correct the sweeps within a volume, since upper tilts are measured minutes later; build a storm-relative (moving-frame) volume. | Research **M–H** (later) |

---

## Part D — Colour maps

General principles: perceptual uniformity, CVD safety, highest values in warm hues, and a clear hue change wherever the sign of the quantity matters. Crameri et al. (2020) and Sherman et al. (2024, BAMS) argue for this. About 8% of genetic males have some colour-vision deficiency.

| Quantity | Default range | Default map (CVD-safe) | Conventional alternative | Notes |
|---|---|---|---|---|
| DBZH / TH / DBZV / DBZHC | −15…75 dBZ (ops); winter −10…40; clear air −25…20 | **ChaseSpectral** (Sherman et al. recommend it for accessibility) or **HomeyerRainbow** | NWS / FMI-style stepped palette | Optional 5 dB banding or contours. Sherman's focus group found the NWS map hard to read for CVD users, because red and green have similar lightness. |
| VRADH / VRADDH / SRV | ±NI of that sweep for raw data; ±40 m/s once dealiased; SRV ±30 | **cmocean balance** (recommended for radial velocity) | NWS green-in / red-out (not CVD-safe); Crameri **vik** (used by Michelson et al. 2020) | Required: a **hue change at 0** and **strong contrast at ±Nyquist**, so aliasing jumps out. Optional zero-isodop contour. ODIM sign convention: towards the radar is negative. |
| WRADH | 0…10 m/s | Sequential (e.g. cmocean amp / Crameri lajolla) | | Turbines and shear stand out. |
| ZDR / ZDRC | −2…+6 dB (clamp above, e.g. insects) | **Crameri oleron-style break at 0 dB** (Michelson used oleron): blue family below 0, earth/warm tones above, neutral at 0 ± 0.2 | NWS ZDR | Sherman et al. note the need for a map that highlights values near zero for calibration work; the break at 0 does this. |
| RHOHV | 0.2…1.0, **non-linear** | Plot −log10(1 − ρ) (0.9 → 1, 0.99 → 2, 0.999 → 3) on a perceptual sequential map, or Michelson's **plasmidis** (warm end compressed) | NWS CC map (judged "one of the better options" even for CVD users) | Most of the information is in 0.85–1.0. **(the log transform is my assessment)** |
| KDP | −1…+6 °/km (convective preset up to +10) | Sequential, negatives in grey/blue | | Optional mask where Z < 30–35 dBZ or RHOHV < 0.9 (noise). |
| PHIDP | System offset…offset + 180° (or ±180° if wrapped) | **Cyclic** (romaO / cmocean phase) when wrapping; otherwise sequential | | |
| SNR / SQI | −5…50 dB / 0…1 | Greyscale-like sequential, with a threshold line | | Used for QC. |
| HCLASS / CLASS | Categorical | ≤ 8 distinct hues *and* lightness levels, checked under CVD simulation. No signal = transparent; non-met = grey-brown; rain = blue; wet snow = teal; dry snow = pale lavender; graupel = orange; hail = magenta/red. Avoid red/green pairs. | | Legend always visible; hover shows the name. Read the ODIM legend object if present. |
| ET / VIL / VILD / MESH / azimuthal shear / rain rate | 0–15 km / 0–60 kg/m² / 0–5 g/m³ / 0–80 mm / ±10×10⁻³ s⁻¹ (diverging) / 0.1–100 mm/h (log) | Perceptual sequential; diverging for shear | | |

**The five pixel states.** ODIM defines `nodata` as never radiated and `undetect` as radiated but below the detection threshold. Michelson et al. used white and grey for these two. My scheme:

| State | Dark theme | Light theme |
|---|---|---|
| **nodata** (outside coverage, blocked, not scanned) | Background colour with subtle diagonal hatching | Same, inverted |
| **undetect** | Flat neutral slightly lighter than the background | Flat neutral slightly darker than the background |
| **Masked by an active user QC filter** | Desaturated or stippled, plus a "QC on" badge in the panel title | Same |
| **Below / above the colour range** | Distinct "extend" colours | Same |
| **Range-folded / beyond unambiguous range (if flagged)** | Purple hatch | Same |

**Palette features:**
- CVD simulation preview (deuteranopia, protanopia, tritanopia).
- Import GR `.pal` palettes and cmweather/Matplotlib maps for familiarity.
- One-key toggle between the conventional and the CVD-safe set.
- "Lock palettes" in operations mode.
- Panel titles always state the exact quantity variant, e.g. `DBZHC · 0.3° · fivim · 12:05:07Z (age 1m12s)`. FMI files mix `DBZH`/`DBZHC`/`TH`, `VRAD`/`VRADC`, `ZDR`/`ZDRC`, `HCLASS`, `SQI`, which are not all standard ODIM names, so **ship a quantity alias table**.

---

## Part E — Prioritised features, interaction design and layouts

### E1. MVP (must have)

1. **ODIM reader done right:**
   - polar volumes and scans; `gain`/`offset`, `undetect`/`nodata`
   - sweep-specific `nbins`, `rscale`, `startazA`/`stopazA`
   - `how/NI`, `how/lowprf`, `how/highprf`, per-sweep start and end times
   - FMI name aliases
   - live input from a watched folder, plus the FMI S3 bucket `fmi-opendata-radar-volume-hdf5` and its new-object SNS topic
   - virtual-volume assembly from the latest sweeps.

   *Why:* everything depends on it, and latency is the top complaint.
2. **Native-gate PPI in Metal** with a basemap (coasts, lakes, borders, roads, municipalities), range rings labelled with beam height, and a display-interpolation toggle (`S`, continuous fields only).
3. **Linked panels** (1 / 1×2 / 2×2 / 1+3) with lock toggles for time, space, zoom and elevation; the **4D cursor** with localizer lines.
4. **Full-quantity probe** in the inspector (all moments, beam centre/bottom/top, ray time), pinnable probes, and the ⌥ gate loupe.
5. **Vertical cross-section:** drag, rotate, slide, snap to radial; gaps/interpolated toggle (`I`); H0, −10 °C and −20 °C lines (from NWP or entered by hand).
6. **CAPPI** (absolute or relative to H0), **MAX with side panels**, **echo top / VIL / VIL density**.
7. **Animation:** time-based loop, rock, dwell, data-age badge.
8. **Velocity basics:** Nyquist-aware colour scale, SRV with a storm-motion arrow or two-click tracking, a dual-PRF outlier flag/filter toggle, the couplet caliper.
9. **Colour system** as in Part D, including the five pixel states; window/level with reset and lock.
10. **QC essentials:** SQI/SNR/RHOHV threshold filters with a visible badge; hold `Q` to see unfiltered data; TH vs DBZH comparison; sun-position marker.
11. **Bookmarks and export** (PNG, MP4) with metadata.

### E2. v1 (should have)

- **3D panel, linked to 2D:**
  - FSI-style surfaces in 3D: the PPI cone, the CAPPI and the section planes
  - direct volume rendering and isosurfaces with presets (cores, hail, ZDR column above H0, melting layer)
  - clip box and clip plane, trackpad orbit, orientation cube
  - ray-march in native polar coordinates to avoid the conical artefacts that Cartesian resampling causes (Purdue work) **(assessment)**
  - progressive refinement to keep at least 30 fps.
- **Dealiasing** (region-based or 4D, plus dual-PRF correction), written out as `VRADDH`.
- **Thick-slab** sections, layer maxima, RHOHV column minimum.
- **Polyline/curved sections**, storm-motion-aligned sections, track-following space–time section.
- **Time–height:** QVP, profile at the cursor, cell-following; VAD/VVP wind profile and hodograph.
- **LLSD azimuthal shear and divergence**, rotation tracks.
- **Cell segmentation and tracking**, cell table with trend sparklines (time-intensity curves).
- **PHIDP-based attenuation correction**, KDP computed from PHIDP when it is missing, ZDR bias tool (Z–ZDR histogram).
- **Multi-radar:** neighbouring radars, composite CAPPI, cross-radar linked cursor, multi-radar sections.
- **Overlays:** lightning, NWP isotherms and tropopause, surface observations, warnings, GeoJSON and placefiles, known wind turbines, DEM beam blockage.
- **Fusion:** contour overlays, opacity blending, swipe comparison; coloured isosurfaces in 3D.
- **ROI statistics and histograms**; difference views (ΔZ, TH − DBZH).
- **Customisable hanging protocols**; workspace save and restore; B-scan view.
- **QPE:** R(Z), R(KDP), R(A), Z–S, accumulations.

### E3. Later (could have)

- User-defined product expressions (GR2Analyst-style; high value for research).
- Advection correction and storm-relative (moving-frame) volumes.
- Solo-style editing with mask export.
- Dual- and multi-Doppler wind retrieval.
- Machine-learning detectors (hail, debris signature, RLAN, sun spikes), shown as CAD marks with evidence.
- Other formats (NEXRAD Level II, CfRadial, IRIS RAW, Rainbow, GAMIC).
- Python plugin bridge.
- Shared bookmarks and event logs.
- Outreach "cinematic" mode.
- Fly-through.

### E4. Interaction grammar (speed during severe weather)

- **Products are letter keys:**
  - `Z` = DBZH, `T` = TH, `V` = VRADH, `S` = SRV, `W` = WRADH
  - `D` = ZDR, `C` = RHOHV ("CC", for familiarity), `K` = KDP, `P` = PHIDP
  - `H` = HCLASS, `N` = SNR, `Q` = SQI.

  Because `S`, `Q` and `W` are product keys, the display-interpolation toggle, hold-to-peek-unfiltered and window/level are bound to **⌥S, ⌥Q (hold) and ⌥W (hold and drag)**. Earlier sections refer to them by the bare letter for brevity; any binding is fine as long as these collisions are resolved.
- **Elevation:** `1`–`9` jump to an elevation index; ↑/↓ step through elevations.
- **Time:** ←/→ step one volume; ⌥←/→ step one sweep; Space plays or pauses; ⇧Space toggles rock; `L` jumps to live; `[` / `]` change the loop length.
- **Views:** ⌃1 PPI, ⌃2 CAPPI, ⌃3 MAX, ⌃4 3D, ⌃5 B-scan. **Layouts:** ⌘1–⌘5 hanging protocols.
- **Tools:**
  - `X` section; `R` Vrot caliper; `M` measure; `F` storm motion / follow storm
  - `G` grow cell (scroll while held to change the threshold); `B` bookmark
  - hold ⌥W and drag = window/level; double-tap ⌥W = reset
  - hold ⌥Q = unfiltered peek; hold `` ` `` = blink-compare with the previous volume; hold ⌥ = gate loupe and beam-geometry overlay.
- **Scrolling (decided by input device):** macOS reports whether scroll deltas are precise (trackpad / Magic Mouse) or discrete (wheel).
  - Trackpad two-finger scroll pans and pinch zooms.
  - A mouse wheel moves through the third dimension (elevation, height, section offset).
  - ⌥ swaps the two behaviours; ⇧+scroll scrubs time; the rotate gesture orbits in 3D.
  - ↑/↓ always change elevation, whatever the device.
- No modal dialogs. Every tool is cancelled with Esc. Everything is reachable from the keyboard.

### E5. Default window layout

```
┌───────────────────────────────────────────────────────────────┬───────────────┐
│ Toolbar: radar ▾ │ vol 12:05Z · age 1m12s │ product keys │ tools │ QC badge     │
├───────────────────────────────┬───────────────────────────────┤ INSPECTOR     │
│ A  DBZH  lowest tilt          │ B  SRV (or VRADH)             │ Probe: all    │
│                               │                               │ moments, beam │
├───────────────────────────────┼───────────────────────────────┤ ctr/bot/top,  │
│ C  ZDR                        │ D  RHOHV                      │ ray time      │
│                               │                               │ ───────────── │
├───────────────────────────────┴───────────────────────────────┤ Cells table + │
│ Section strip (appears on X): Z │ ZDR+isotherms │ V/SRV        │ trend sparks  │
├───────────────────────────────────────────────────────────────┴───────────────┤
│ Timeline: volumes ▮▮▮▮▮ with per-sweep ticks · loop range · LIVE ●            │
└────────────────────────────────────────────────────────────────────────────────┘
```

Panels can be torn off onto a second display. The inspector collapses (⌘I).

### E6. Hanging protocols

1. **Convective warning (⌘1).**
   - 2×2 at the lowest tilt (Z / SRV / ZDR / RHOHV), all linked.
   - Section strip with Z and ZDR (H0 and −20 °C lines).
   - Cell table ranked by MESH/POH, VIL density, Vrot and ZDR-column depth.
   - Overlays: lightning (last 5/15 min), warnings, towns.
   - 60-minute loop; auto-live; rotation tracks optional.
   - **Variant ⌘⇧1 "Storm interrogation"** (FSI-style): PPI | CAPPI at H0+2 km | vertical section | 3D with clip box, centred on the selected cell, in a storm-following frame.
2. **Winter precipitation (⌘2).**
   - (A) Multi-radar lowest-tilt Z on the winter palette with beam-height and overshoot shading.
   - (B) HCLASS or ZDR.
   - (C) 12-hour QVP stack (Z, ZDR, RHOHV, KDP) with NWP 0 / −10 / −20 °C lines and melting-layer bounds.
   - (D) Polyline section across the band, plus a time–height plot at the cursor.
   - Overlays: surface temperature and precipitation type, road weather; 3-hour loop.
3. **Data quality inspection (⌘3).**
   - Lightbox of the same sweep: TH, DBZH, TH − DBZH, SQI, SNR, RHOHV, ZDR, PHIDP, VRADH, WRADH.
   - B-scan toggle.
   - Overlays: sun position, turbines, DEM blockage, RLAN suspects.
   - Z–ZDR histogram; metadata inspector (PRF, NI, pulse width, timing).
   - Unfiltered peek; neighbouring-radar comparison.
4. **Research deep-dive (⌘4).**
   - MPR quad through the cursor: PPI/CAPPI, section along, section across, 3D volume rendering with clipping.
   - Thick-slab controls; ROI statistics and histograms; cell segmentation; QVP.
   - Export to PNG, MP4, CSV and NetCDF.

### E7. Performance budgets **(assessment)**

| Measure | Target |
|---|---|
| New file arrives → first image | < 200 ms (decode the visible quantity first; others lazily) |
| Pan, zoom, cursor | At display refresh rate (120 Hz on ProMotion) |
| Section drag | ≤ 16 ms per update, including during animation |
| 3D rendering | ≥ 30 fps while interacting, refined when idle |
| Loop preloading | 12–24 volumes. One FMI volume (≈12 sweeps × 360 rays × ≤ 1000 bins × ~15 quantities) is about 130 MB at 16 bits, so keep the raw 8/16-bit codes and decode on the GPU through lookup tables. |

### E8. Non-goals and risks

- Do not auto-issue warnings.
- Keep algorithm marks optional and backed by visible evidence.
- Do not let 3D or "cinematic" effects become the product.
- Do not hard-code the scan strategy.
- Do not trust ZDR without a calibration check.
- Do not apply US thresholds as Finnish alarms.

---

## Sources
- GR2Analyst volume renderer: https://www.grlevelx.com/gr2analyst_2/volume_renderer.htm ; GR2Analyst 3: https://www.grlevelx.com/gr2analyst_3 ; older GR2Analyst guide: https://webarchive.library.unt.edu/web/20090508083030/http:/www.srh.noaa.gov/meg/science/GR2Analyst.pdf
- FSI design paper (Stumpf et al. 2005): https://www.weather.gov/media/mdl/StumpfFSI2005.pdf ; FSI status: https://vlab.noaa.gov/web/oclo/awipsfundamentals?page=fsi ; 3-panel replacement: https://vlab.noaa.gov/web/oclo/3-panel-radar-cross-sections , https://vlab.noaa.gov/web/oclo/awips-builds
- RadarScope: https://apps.apple.com/us/app/radarscope/id288419283 ; RadarOmega: https://apps.apple.com/us/app/radaromega/id1439881811 ; Supercell Wx: https://supercell-wx.readthedocs.io/en/stable/getting-started/faq.html
- Smoothing debate: https://stormtrack.org/threads/radarscope-vs-gr-levelx-resolution-etc.27268 , https://community.windy.com/topic/12941/be-able-to-turn-radar-smoothing-off
- IRIS Focus: https://www.vaisala.com/sites/default/files/documents/IRIS%20Focus-featurebook-B211503EN.pdf ; IRIS MAX: https://ftp.sigmet.vaisala.com/files/html_docs/IRIS-Product-and-Display-User-Guide-Webhelp/max__maximum_data_with_side_panels.html ; HydroClass: https://ftp.sigmet.vaisala.com/files/html_docs/IRIS-Programming-Guide-Webhelp/1-byte_hydroclass_format_(db_hclass).html
- HawkEye/HawkEdit: https://ams.confex.com/ams/40RADAR/webprogram/Paper425695.html ; NinJo: https://ecmwf.net/sites/default/files/elibrary/2005/15779-meteorological-workstation-ninjo-and-its-production-tools.pdf ; Met.3D radar: https://met3d.readthedocs.io/en/latest/03_user_manual/data_handling/radar_data.html
- ODIM_H5 v2.4: https://www.eumetnet.eu/wp-content/uploads/2021/07/ODIM_H5_v2.4.pdf ; FMI data on S3: https://en.ilmatieteenlaitos.fi/radar-data-on-aws-s3 , https://registry.opendata.aws/fmi-radar
- FMI network and scans: https://en.ilmatieteenlaitos.fi/fmi-radar-network , https://amt.copernicus.org/articles/9/3183/2016/amt-9-3183-2016.pdf , https://ams.confex.com/ams/37RADAR/webprogram/Handout/Paper275317/Liman.pdf ; vertical-profile correction and overshooting: https://ams.confex.com/ams/pdfpapers/64306.pdf , https://nordrad.fmi.fi/methods/profile.html
- ZDR columns: https://pure.psu.edu/en/publications/a-zsubdrsub-column-detection-algorithm-to-examine-convective-stor/ ; supercell polarimetric signatures: https://pure.psu.edu/en/publications/polarimetric-signatures-in-supercell-thunderstorms/ ; three-body scatter: https://www.nssl.noaa.gov/publications/wsr88d_reports/FINAL_TBSS.doc ; C-band hail: https://www.essl.org/ECSS/2011/programme/presentations/168.pdf , https://amt.copernicus.org/articles/17/6707/2024/amt-17-6707-2024.pdf ; Waldvogel/KNMI: https://cdn.knmi.nl/knmi/pdf/bibliotheek/knmipubWR/WR2001-01.pdf ; VIL density: https://www.weather.gov/lmk/vil_density
- BWER: https://www.faculty.luther.edu/bernatzr/Courses/Sci123/comet/radar/severe_signatures/print_bwer.htm ; MARC: https://www.weather.gov/lsx/marc_signature , https://nssl.noaa.gov/education/svrwx101/wind/detection/ ; Three Ingredients Method: https://www.weather.gov/media/crp/Mesovortex.pdf ; Vrot and tornado damage (Smith et al. 2015): https://origin-east-www-spc.woc.noaa.gov/publications/smith/vrot-env.pdf ; azimuthal shear / rotation tracks: https://vlab.noaa.gov/web/wdtd/-/azimuthal-shear
- QVP and snow: https://repository.library.noaa.gov/view/noaa/32226 , https://www.osti.gov/biblio/1415671-img146792-fig ; refreezing signature: https://pure.psu.edu/en/publications/a-dual-polarization-radar-signature-of-hydrometeor-refreezing-in-/ ; Baltic sea-effect snow: https://www.doi.org/10.3402/TELLUSA.V67.25102 , https://asr.copernicus.org/articles/14/231/2017/
- Dual-PRF correction: https://cdn.knmi.nl/system/data_center_publications/files/000/066/201/original/jaot20_holleman.pdf ; RLAN: https://www.itu.int/Global-ITU-WMO/wp-content/uploads/sites/48/2026/09/Meteorological-radars-in-5-GHz.pdf , https://www.eumetnet.eu/wp-content/uploads/2017/01/OPERA_2008_12_Recommendation_RLAN.pdf ; wind turbines: https://amt.copernicus.org/articles/19/1711/2026/ ; sun monitoring: https://amt.copernicus.org/articles/13/1051/2020/ ; Baltic ducting: https://amt.copernicus.org/articles/19/2763/2026/ ; wradlib ZPHI and clutter: https://docs.wradlib.org/en/stable/notebooks/attenuation/zphi.html
- Colour: Sherman et al. 2024 BAMS: https://repository.library.noaa.gov/view/noaa/69256 ; cmweather: https://github.com/openradar/cmweather ; Py-ART colour maps: https://pyart.readthedocs.io/en/stable/examples/plotting/plot_choose_a_colormap.html ; Crameri et al. 2020: https://www.nature.com/articles/s41467-020-19160-7
- Medical: 3D Slicer UI: https://slicer.readthedocs.io/en/5.8/user_guide/user_interface.html ; Slicer volume rendering: https://slicer.readthedocs.io/en/5.8/user_guide/modules/volumerendering.html ; ITK-SNAP: https://www.wikipedia.org/wiki/ITK-SNAP ; OsiriX specifications: https://en.wikibooks.org/wiki/Online_OsiriX_Documentation/OsiriX_Specifications ; Weasis MPR: https://weasis.org/en/tutorials/mpr/ ; curved planar reformation: https://www.cg.tuwien.ac.at/research/vis/adapt/Vis2002/AKanitsar_CPR.pdf ; cinematic rendering: https://pmc.ncbi.nlm.nih.gov/articles/PMC5110476 , https://www.siemens-healthineers.com/en-za/digital-health-solutions/cinematic-rendering ; hanging protocols: https://siim.org/otpedia/hanging-protocol/
- Radar 3D rendering research: https://www.cs.purdue.edu/homes/bbenes/papers/Kristof13BigData.pdf

Temporary PDF text extracts used for reading are in /Users/mrauhala/claude-tmp/claude-501/s/159838313267/scratchpad/ (pdf1/sherman.txt, pdf2/odim.txt, pdf3/fsi.txt); no project files were created.