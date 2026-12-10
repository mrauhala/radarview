# RadarView walkthrough video: shot list and captions

> **The captions will be re-timed after recording.** Every time below, and every timing in
> [`captions.en.srt`](captions.en.srt) and [`captions.fi.srt`](captions.fi.srt), is a placeholder computed from the
> planned shot durations. The two SRT files have the same cues with the same timings; re-time both together.

A silent screen recording with captions: 30 shots, about 6:58 in all, in three scenes:

- **A. Kankaanpää, 16 August 2026** (the "trombi" case, focus 13:15–13:45 UTC): opening an event, the PPI with time,
  credits and place names, moments and dual-pol, the layouts ⌘1–⌘8, dealiased velocity with its grade, the
  low-confidence dimming, the caliper and the gate loupe, the environment, a section with isotherms, 3D with ZDR
  columns, cells with POH/HHI/MESH and a track, the VAD panel, lightning and the observer's sight lines.
- **B. Moore, 20 May 2013** (KTLX): opening NEXRAD files, the hook, the dual-pol debris signature, the couplet with the
  caliper, storm-relative velocity.
- **C. Kuopio, 28 June 2009** (optional, 28 s): the hail index HHI of one storm over time.

61 caption cues. Keys are written as in the manual (⇧ Shift, ⌥ Option, ⌘ Command); menus as
**View ▸ Layout ▸ …**. Menu items and on-screen readouts stay in English in the Finnish captions, because that is what
the screen shows. Shortcuts and menu titles were checked against `KeyBindings.swift`, `MainMenu.swift` and
`docs/manual/`.

## Before recording

1. **Window.** Record a 1920 × 1080 area. Start from the app's defaults: **View ▸ Link** all on; **Analysis ▸
   Dealiased Velocity (VRADDH)**, **Chain Dealiasing to the Previous Volume**, **Adaptive Velocity Colour Range** and
   **Like-with-Like Trends (Common Sweeps)** on; **Analysis ▸ Environment ▸ Fetch Policy** = Ask Once per Case. The
   stills below were rendered with these defaults. Close the cell, VAD and environment panels, press **⌥⇧O** to clear
   old annotations and **Esc** to release a pinned cursor.
2. **Data.** Everything is local or cached:
   - Kankaanpää 12:45–15:30: `~/Library/Caches/RadarView/volumes/fmi/fikan/` (34 files, opened through
     **File ▸ Open Event…** so the FMI open-data credit is shown);
   - the ERA5 hours for 16 Aug 2026 and 28 Jun 2009, the Jokioinen 12 UTC sounding and the FMI lightning of
     16 Aug 2026: `~/Library/Caches/RadarView/environment/` and `…/lightning/`. With the default policy cached data
     loads without asking;
   - KTLX: `Fixtures/nexrad/KTLX20130520_{200356,200811,201229}_V06.gz`;
   - Kuopio: `Fixtures/fmi-supercell-2009/20090628{1420…1530}_fikuo_PVOL.h5`.
3. **Pointer.** Move slowly; let each readout stay still for the whole caption.

## Stills: the offscreen equivalents

Every shot that the offscreen renderer can draw has a `--render-png` command. The renderer opens no window, writes
the PNG and exits. Run the commands from the repository root with:

```sh
alias RadarView=/path/to/RadarView.app/Contents/MacOS/RadarView
K=~/Library/Caches/RadarView/volumes/fmi/fikan
S=/path/outside/the/repository/video-stills
```

"Window only" marks what the renderer does not draw: dialogs (Open Event, Open, the observer form), the probe panel,
the timeline, menus, tooltips and the Keyboard & Gestures window. Stills show the credit `local file` where the
window, opened through **File ▸ Open Event…**, shows `Finnish Meteorological Institute open data, CC BY 4.0`; only
`v00` was rendered through `--open-event` and has the window's credit.

## What the files contain

Checked in the files themselves (h5dump and the renderer's sweep listing); the dual-pol shots use only what is here.

### Kankaanpää (fikan), 16 August 2026, 12:45–15:30 UTC, 34 volumes

| Sweeps | Gate | Range | Nyquist velocity | In which volumes |
|---|---|---|---|---|
| 0.3°, 0.7°, 1.5°, 3.0° | 500 m | 250 km | 7.6 m/s | all |
| 5.0°, 8.0° | 500 m | 184, 115 km | 7.6 m/s | all |
| 4.0°, 6.5° | 250 m | 149, 141 km | 39.8 m/s | all |
| 11°, 16°, 25° | 250 m | 84, 58, 38 km | 55.8 m/s | all |
| 0.7° (second, dual-PRF) | 250 m | 187 km | 31.9 m/s | 13:20, 15:20, 15:25 only |
| 2.0° | 250 m | 149 km | 39.8 m/s | 13:20, 15:20, 15:25 only |

So a volume has 11 sweeps, 13 at 13:20, 15:20 and 15:25.

- **Moments on every sweep of every volume:** DBZH, TH, DBZV, TV, VRADH, WRADH, ZDR, RHOHV, KDP, PHIDP, HCLASS, SNR,
  SQIH, CSP, LOG, PMI. TH_DBZH only on 0.3°, 0.7°, 1.5° and 3.0°. Quality fields QIND, CLASS, WIND_TURBINE.
- **Not in the files:** VRADDH. RadarView derives VRADDH, VCONF, VFOLD, SRV, ASHR, RSHR and THMDBZH when it loads a
  volume.
- **For the video:** every volume of the focus period 13:15–13:45 has full dual-pol (ZDR, RHOHV, KDP, PHIDP,
  HCLASS) on every sweep, so the dual-pol shots can use any of them; they use 13:30 (3D: 13:20 and 13:25). Velocity on
  the low sweeps has a Nyquist velocity of 7.6 m/s throughout. In the focus period only 13:20 has a high-NI low sweep
  (0.7°, 31.9 m/s).
- **Dealiasing (as rendered):** 13:30, 0.3°: FAIR, confidence 91–92 %, 1.3–1.8 % unresolved (the figures move a little
  with the number of earlier volumes chained); the pill reads `dealias FAIR · low NI, no coincident high-NI reference;
  previous volume used`. The first volume of a run, with nothing to chain from, is POOR (63 %). Adaptive colour range
  ±8 m/s.
- **DBZH 0.3°** has a hatched nodata disc out to about 60–70 km around the radar and short nodata dashes, also
  inside echo: the provider's filtering. TH has neither (shot 7).

### KTLX, 20 May 2013 (`Fixtures/nexrad`, 20:03:56, 20:08:11, 20:12:29 UTC)

17 sweeps per volume, 250 m gates.

| Sweeps | Cut | Moments | Nyquist velocity |
|---|---|---|---|
| 0.5°, 0.9°, 1.3° | surveillance (460 km) | DBZH, ZDR, RHOHV, PHIDP | 8.3 m/s |
| 0.5°, 0.9°, 1.3° | Doppler (300 km) | DBZH, VRADH, WRADH | 26.1 m/s |
| 1.8° to 19.5° (11 sweeps) | one cut | DBZH, VRADH, WRADH, ZDR, RHOHV, PHIDP | 26.1–33.0 m/s |

No KDP and no hydrometeor class. Dealiasing GOOD, 99 %. VAD mean wind (the default storm motion): from 218° at
19.7 m/s, 30 levels.

### Kuopio (fikuo), 28 June 2009

Single polarisation: DBZH, TH, VRADH, WRADH on 8 sweeps (0.3°, 1.5°, 3.0°, 5.0°, 9.0° at 500 m and NI 7.6 m/s;
2.0°, 4.0°, 6.0° at 250 m and NI 47.9 m/s). The like-with-like trends use 0.3°, 1.5°, 3.0°, 5.0° and 9.0°.

## The Kuopio hail-index check

The claim to check was "HHI ≥ 10 for 15 min". Each volume from 14:00 to 16:00 was rendered with
`--cells 35 --select-cell top --environment era5-arco` (ERA5 0 °C 2.92–2.93 km). HHI of the main storm, which
moved from 63.65 N 27.12 E at 14:00 to 63.16 N 27.63 E at 16:00 (from about 340° at 10 m/s):

| UTC | HHI | | UTC | HHI | | UTC | HHI |
|---|---|---|---|---|---|---|---|
| 14:00 | 7.3 | | 14:45 | **11.6** | | 15:30 | 7.5 |
| 14:05 | 7.8 | | 14:50 | **11.2** | | 15:35 | 6.8 |
| 14:10 | 8.5 | | 14:55 | **11.0** | | 15:40 | 6.4 |
| 14:15 | 7.4 | | 15:00 | **10.6** | | 15:45 | 6.1 |
| 14:20 | 8.4 | | 15:05 | **10.2** | | 15:50 | 5.3 |
| 14:25 | 8.1 | | 15:10 | 9.6 | | 15:55 | 5.3 |
| 14:30 | 8.9 | | 15:15 | 9.5 | | 16:00 | 4.7 |
| 14:35 | 9.2 | | 15:20 | 9.5 | | | |
| 14:40 | **11.3** | | 15:25 | 8.9 | | | |

- **HHI ≥ 10 in six consecutive volumes, 14:40–15:05**: 25 minutes from the first to the last, 30 minutes if each
  volume stands for 5 minutes. **HHI ≥ 8 from 14:20 to 15:25**, about 65 minutes. The claim holds, with margin.
- THI equals HHI throughout (the 0 °C height is in the 1700–3500 m band). MESH peaks at 49 mm at 14:40.
- Chapter 6 of the manual says "at least 10 for 15 min (14:40–14:55)": true, but it looked only at 14:30–14:55; the run
  continues to 15:05.
- Until about 14:20 the top-ranked cell is another storm (63.34 N 28.57 E, HHI 10.0 at 14:00), and the storm above
  has another id before 14:30; in the table, select the storm north of the radar by clicking its row.
- The captions say what FMI's criterion was (asking the public for hail reports after 15 minutes of HHI 8–10), not
  that hail fell.

## Shots

### A. A weak trombi near Tampere: Kankaanpää (fikan), 16 August 2026

#### Shot 1. Title

*0:00–0:08 · about 8 s*

- **Do:** Start from the empty window (**File ▸ Unload All Volumes** if anything is loaded). Leave the pointer still.
- **Visible:** The empty RadarView window with its three buttons: **Load Latest**, **Open File…**, **Browse Sources…**.
- **Captions:**
  - EN: RadarView: a native macOS viewer for weather radar volumes.
    FI: RadarView: macOS-ohjelma säätutkan tilavuuskeilausten tarkasteluun.
  - EN: Case: a weak trombi near Tampere, 16 August 2026, seen by the Kankaanpää radar.
    FI: Tapaus: heikko trombi Tampereen lähellä 16.8.2026 Kankaanpään tutkan näkemänä.
- **Still:** window only.

#### Shot 2. Open an event

*0:08–0:22 · about 14 s*

- **Do:** **File ▸ Open Event…** (⌘E). Type `fmi,fikan,2026-08-16T12:45Z,15:30` in the field and press **Open**. Wait until the status line has finished loading (the volumes are cached, so it takes seconds).
- **Visible:** The **Open Event** dialog (field placeholder `source,site or place,start,end`), then the load progress in the status line and 34 ticks on the timeline, 12:45–15:30. The view shows the last volume, 15:30.
- **Captions:**
  - EN: File ▸ Open Event… (⌘E): source, radar or place, start and end in UTC.
    FI: File ▸ Open Event… (⌘E): lähde, tutka tai paikka sekä alku ja loppu UTC-aikana.
  - EN: fmi,fikan,2026-08-16T12:45Z,15:30 loads 34 volumes of FMI open data.
    FI: fmi,fikan,2026-08-16T12:45Z,15:30 lataa 34 keilausta Ilmatieteen laitoksen avoimesta datasta.
- **Still:**
  - `v00-open-event-1330.png`
    ```sh
    RadarView --render-png "$S/v00-open-event-1330.png" --size 1920x1080 --scale 1.5 --zoom 90 --centre 61.42,23.45 --labels dense --time 2026-08-16T13:30Z --open-event fmi,fikan,2026-08-16T12:45Z,15:30
    ```
- **Note:** The dialog itself is window only; `--open-event` uses the same planner and renders the result.

#### Shot 3. The PPI: time, credits, place names

*0:22–0:36 · about 14 s*

- **Do:** Click 13:30 on the timeline. Pinch (or ⌘+ / ⌘-) to zoom to the storms between Tampere and Kankaanpää, about 100 km across. Press **⌥P** once (normal → dense place names). Rest the pointer near the title strip, then near the credit line.
- **Visible:** Title strip `fikan · DBZH · 0.3° · 500 m · 250 km`, time `2026-08-16 13:30:01Z`, the dBZ colour bar, the credit line `Finnish Meteorological Institute open data, CC BY 4.0 · Map © OpenStreetMap contributors, Overture Maps Foundation · Natural Earth · Nimistö © Maanmittauslaitos (CC BY 4.0)`, and dense names: Tottijärvi, Narva, Suoniemi, Mouhijärvi, Tampere.
- **Captions:**
  - EN: The lowest sweep, 0.3°: radar, quantity, elevation and UTC time in the title strip.
    FI: Alin keilaus, 0,3°: tutka, suure, korotuskulma ja UTC-aika otsikkorivillä.
  - EN: ⌥P: denser place names. The credit line names the data and map sources.
    FI: ⌥P: tiheämmät paikannimet. Lähdetietorivi kertoo aineiston ja kartan lähteet.
- **Still:**
  - `v00-open-event-1330.png`: written by the command of shot 2.

#### Shot 4. Time steps and the loop

*0:36–0:50 · about 14 s*

- **Do:** Press **←** three times to 13:15, then **→** six times to 13:45 (about one step a second). Press **Space** to play the loop, **Space** again to stop at 13:30.
- **Visible:** The line of cells south-west of Tampere. Between 13:15 and 13:30 new cores grow around Palho, Säijä and Narva, south of Tottijärvi; the core at Myllykylä is already strong at 13:15.
- **Captions:**
  - EN: ← → step one volume (5 min); Space plays the loop.
    FI: ← → siirtää yhden keilauksen (5 min); välilyönti toistaa animaation.
  - EN: 13:15–13:45 UTC: new cells grow south of Tottijärvi, south-west of Tampere.
    FI: Klo 13.15–13.45 UTC: Tottijärven eteläpuolelle kasvaa uusia soluja Tampereen lounaispuolella.
- **Still:**
  - `v25-ppi-dbzh-area-1315.png`
    ```sh
    RadarView --render-png "$S/v25-ppi-dbzh-area-1315.png" --size 1920x1080 --scale 1.5 --zoom 90 --centre 61.42,23.45 --labels dense $K/20260816{1310,1315}_fikan_PVOL.h5
    ```
  - `v00-open-event-1330.png`: written by the command of shot 2.

#### Shot 5. Moments, one key each

*0:50–1:06 · about 16 s*

- **Do:** At 13:30 press **T**, **Z**, **D**, **C**, **K**, **H**, about two seconds each, then **Z**. Press **↑** twice and **↓** twice to show other elevations.
- **Visible:** The title strip and colour bar change: TH, DBZH, ZDR, RHOHV, KDP, HCLASS. TH has no hatching where DBZH has it. KDP at 0.3° is noisy and streaky along the rays: do not linger on it.
- **Captions:**
  - EN: One key per moment: T TH, Z DBZH, D ZDR, C RHOHV, K KDP, H HCLASS.
    FI: Yksi näppäin suuretta kohti: T TH, Z DBZH, D ZDR, C RHOHV, K KDP, H HCLASS.
  - EN: Every sweep has full dual-pol; ↑ ↓ change the elevation.
    FI: Jokaisessa keilauksessa on täysi kaksoispolarisaatio; ↑ ↓ vaihtaa korotuskulmaa.
- **Still:**
  - `v06-th-1330.png`
    ```sh
    RadarView --render-png "$S/v06-th-1330.png" --size 1920x1080 --scale 1.5 --zoom 90 --centre 61.42,23.45 --labels normal --quantity TH $K/20260816{1325,1330}_fikan_PVOL.h5
    ```
  - `v05-kdp-1330.png`
    ```sh
    RadarView --render-png "$S/v05-kdp-1330.png" --size 1920x1080 --scale 1.5 --zoom 90 --centre 61.42,23.45 --labels normal --quantity KDP $K/20260816{1325,1330}_fikan_PVOL.h5
    ```

#### Shot 6. ⌘2 Dual-pol layout

*1:06–1:20 · about 14 s*

- **Do:** Press **⌘2**. Drag the map a little in A to show that the four views move together.
- **Visible:** A DBZH, B velocity (VRADDH, `derived` badge), C ZDR, D RHOHV. Purple (negative) ZDR along the line south-east of the Mouhijärvi cores, that is behind them as seen from the radar; RHOHV above 0.98 in the rain.
- **Captions:**
  - EN: ⌘2 Dual-pol 2 × 2: reflectivity, velocity, ZDR and RHOHV, linked.
    FI: ⌘2 Dual-pol 2 × 2: heijastuvuus, säteisnopeus, ZDR ja RHOHV yhdessä liikkuvina.
  - EN: Negative ZDR behind the strongest cores: differential attenuation at C band.
    FI: Negatiivinen ZDR voimakkaimpien ytimien takana: C-kaistan differentiaalinen vaimeneminen.
- **Still:**
  - `v03-dualpol-1330.png`
    ```sh
    RadarView --render-png "$S/v03-dualpol-1330.png" --size 1920x1080 --scale 1.25 --layout 2 --zoom 60 --centre 61.42,23.45 --labels normal $K/20260816{1325,1330}_fikan_PVOL.h5
    ```

#### Shot 7. ⌘3 Quality control layout

*1:20–1:30 · about 10 s*

- **Do:** Press **⌘3**. Point at the hatched disc around the radar in B.
- **Visible:** A TH, B DBZH, C SQIH, D WRADH. DBZH has a hatched nodata disc out to about 60–70 km from the radar and short nodata dashes inside the echo; TH has neither.
- **Captions:**
  - EN: ⌘3 Quality control: TH before and DBZH after FMI's filtering; hatching is nodata.
    FI: ⌘3 Quality control: TH ennen suodatusta, DBZH sen jälkeen; viivoitus = ei dataa.
- **Still:**
  - `v04-qc-1330.png`
    ```sh
    RadarView --render-png "$S/v04-qc-1330.png" --size 1920x1080 --scale 1.25 --layout 3 --zoom 60 --centre 61.42,23.45 --labels normal $K/20260816{1325,1330}_fikan_PVOL.h5
    ```

#### Shot 8. The observer at Tahmela

*1:30–1:46 · about 16 s*

- **Do:** Press **⌘1**. Zoom to Tampere and click on the `Tahmela` label to pin the cursor; check that the probe panel reads about `61.4970° N  23.7250° E`. Press **⌥O**. In the form type Name `Tahmela`, Bearings ° `215 229 248`, Ray length km `50`, Rings km `10 20 30`, and press **Place**. Press **Esc** to release the cursor and zoom out until Narva is in view.
- **Visible:** The observer form (`Observer at 61.497° N …`), then the white square at Tahmela, three rays labelled 215°, 229° and 248°, and rings labelled 10, 20 and 30 km. Tottijärvi and Narva lie on either side of the 229° ray, 20–25 km out.
- **Captions:**
  - EN: A click pins the cursor on Tahmela, where the trombi was filmed (61.497 N, 23.725 E).
    FI: Napsautus kiinnittää kursorin Tahmelaan, josta trombi kuvattiin (61,497 N, 23,725 E).
  - EN: ⌥O adds the observer: sight lines 215°, 229° and 248°, rings at 10, 20 and 30 km.
    FI: ⌥O lisää havaitsijan: näkösuunnat 215°, 229° ja 248° sekä etäisyysrenkaat 10, 20 ja 30 km.
- **Still:**
  - `v27-observer-dbzh-1330.png`
    ```sh
    RadarView --render-png "$S/v27-observer-dbzh-1330.png" --size 1920x1080 --scale 1.5 --zoom 70 --centre 61.42,23.55 --observer 61.497,23.725,Tahmela --observer-rays 215,229,248:50 --observer-rings 10,20,30 --labels dense $K/20260816{1325,1330}_fikan_PVOL.h5
    ```
- **Note:** The form is window only; the still uses `--observer`, `--observer-rays` and `--observer-rings`.

#### Shot 9. Dealiased velocity

*1:46–2:04 · about 18 s*

- **Do:** Press **V**. Point at the dealiasing pill.
- **Visible:** Title strip `… VRADDH · 0.3° …` with the `derived` badge, the colour bar ±8 m/s, and the pill `dealias FAIR · low NI, no coincident high-NI reference; previous volume used`. Outbound (red) and inbound (blue) areas along the line, within ±8 m/s.
- **Captions:**
  - EN: V: dealiased velocity (VRADDH), computed by RadarView; the files hold only raw VRADH.
    FI: V: laskostumiskorjattu säteisnopeus (VRADDH), jonka RadarView laskee; tiedostoissa on vain raaka VRADH.
  - EN: The low sweeps have a Nyquist velocity of 7.6 m/s; the colour scale adapts to ±8 m/s.
    FI: Alimpien keilausten Nyquistin nopeus on 7,6 m/s; väriasteikko mukautuu ±8 m/s:iin.
  - EN: The pill grades it FAIR: low NI, no high-NI reference, previous volume used.
    FI: Merkki arvioi korjauksen: FAIR – matala NI, ei korkean NI:n vertailua, edellinen keilaus käytetty.
- **Still:**
  - `v07-vraddh-observer-1330.png`
    ```sh
    RadarView --render-png "$S/v07-vraddh-observer-1330.png" --size 1920x1080 --scale 1.5 --zoom 70 --centre 61.42,23.55 --quantity VRADDH --observer 61.497,23.725,Tahmela --observer-rays 215,229,248:50 --observer-rings 10,20,30 --labels normal $K/20260816{1320,1325,1330}_fikan_PVOL.h5
    ```

#### Shot 10. Raw velocity

*2:04–2:12 · about 8 s*

- **Do:** Press **⇧V**, wait three seconds, press **⇧V** again.
- **Visible:** Title `VRADH`, the pill `raw (⇧V: dealiased)`, colours wrapping at ±7.6 m/s; then back to VRADDH.
- **Captions:**
  - EN: ⇧V: raw VRADH, aliased beyond ±7.6 m/s. ⇧V again: back to dealiased.
    FI: ⇧V: raaka VRADH, laskostunut yli ±7,6 m/s:n. Uudelleen ⇧V: takaisin korjattuun.
- **Still:**
  - `v08-vradh-raw-1330.png`
    ```sh
    RadarView --render-png "$S/v08-vradh-raw-1330.png" --size 1920x1080 --scale 1.5 --zoom 70 --centre 61.42,23.55 --quantity VRADH --observer 61.497,23.725,Tahmela --observer-rays 215,229,248:50 --observer-rings 10,20,30 --labels normal --raw-velocity $K/20260816{1320,1325,1330}_fikan_PVOL.h5
    ```

#### Shot 11. Low-confidence dimming and the dealiasing panel

*2:12–2:26 · about 14 s*

- **Do:** Press **⌥⇧V** (dimming on; leave it on). Press **⌥⇧D**, point at the 0.3° row, then close the panel.
- **Visible:** Gates with VCONF below 50 % fade, mostly at the edges of the echo. The **Dealiasing Details** panel lists every sweep with its NI, grade (FAIR on the 7.6 m/s sweeps), confidence and unresolved share.
- **Captions:**
  - EN: ⌥⇧V dims gates whose dealiasing confidence (VCONF) is below 50 %.
    FI: ⌥⇧V himmentää mittausportit, joiden korjauksen luotettavuus (VCONF) on alle 50 %.
  - EN: ⌥⇧D: dealiasing details per sweep: Nyquist velocity, grade, confidence.
    FI: ⌥⇧D: korjauksen tiedot keilauksittain: Nyquistin nopeus, arvosana, luotettavuus.
- **Still:**
  - `v09-vraddh-dim-1330.png` (the same command also writes `v09b-dealias-panel-1330.png`)
    ```sh
    RadarView --render-png "$S/v09-vraddh-dim-1330.png" --size 1920x1080 --scale 1.5 --zoom 70 --centre 61.42,23.55 --quantity VRADDH --observer 61.497,23.725,Tahmela --observer-rays 215,229,248:50 --observer-rings 10,20,30 --labels normal --analysis dim --dealias-panel "$S/v09b-dealias-panel-1330.png" $K/20260816{1320,1325,1330}_fikan_PVOL.h5
    ```
  - `v09b-dealias-panel-1330.png`: written by the command above.

#### Shot 12. The caliper on the convergence line

*2:26–2:44 · about 18 s*

- **Do:** Press **→** twice (13:40). Zoom to Tottijärvi–Narva. Press **⇧R** and click on the boundary between red and blue between Tottijärvi and Narva (near 61.34 N, 23.46 E).
- **Visible:** The caliper line between the two extremes and its readout: `CONVERGENT — not rotation · ΔV 15.4 m/s`, separation 6.13 km, shear 2.5 m/s/km, range 72.7 km, beam centre 0.87 km MSL, out +8.3 m/s fold +1 conf 50 %, in −7.2 m/s fold 0 conf 76 %.
- **Captions:**
  - EN: 13:40. ⇧R, then click between inbound and outbound: the caliper finds the extremes within 4 km.
    FI: Klo 13.40. ⇧R ja napsautus lähestyvän ja loittonevan väliin: ääriarvot haetaan 4 km:n säteeltä.
  - EN: CONVERGENT, not rotation: ΔV 15.4 m/s over 6.1 km, beam centre 0.87 km above sea level.
    FI: CONVERGENT eli ei pyörimistä: ΔV 15,4 m/s 6,1 km:n matkalla, keilan keskikohta 0,87 km merenpinnasta.
  - EN: The outbound +8.3 m/s was unfolded once and has 50 % confidence.
    FI: Loittoneva +8,3 m/s on korjattu kerran, ja sen luotettavuus on 50 %.
- **Still:**
  - `v10-caliper-1340.png`
    ```sh
    RadarView --render-png "$S/v10-caliper-1340.png" --size 1920x1080 --scale 1.5 --zoom 30 --centre 61.36,23.43 --quantity VRADDH --caliper 61.3405,23.4573 --labels normal $K/20260816{1330,1335,1340}_fikan_PVOL.h5
    ```

#### Shot 13. The gate loupe with confidence

*2:44–2:58 · about 14 s*

- **Do:** With dimming still on, hold **⌥** with the pointer on the outbound end of the caliper (about 61.363 N, 23.410 E). Hold for the whole shot.
- **Visible:** The loupe table: rays as rows, 500 m bins as columns, each gate's velocity with `c NN` beneath; the gate `8.3` / `c 50` next to the centre; dimmed gates below 50 %. The loupe covers part of the caliper readout.
- **Captions:**
  - EN: Hold ⌥: the gate loupe lists the gates; with dimming on, the second line is confidence (c 50).
    FI: ⌥ pohjassa: suurennuslasi näyttää mittausportit; himmennettäessä toinen rivi on luotettavuus (c 50).
  - EN: A single unfolded gate at the 50 % limit carries the convergence: check raw and nearby volumes.
    FI: Konvergenssi nojaa yhteen korjattuun porttiin (50 %): tarkista raaka nopeus ja viereiset keilaukset.
- **Still:**
  - `v11b-loupe-dim-outbound-1340.png`
    ```sh
    RadarView --render-png "$S/v11b-loupe-dim-outbound-1340.png" --size 1920x1080 --scale 1.5 --zoom 30 --centre 61.36,23.43 --quantity VRADDH --caliper 61.3405,23.4573 --labels normal --analysis dim --cursor 61.363,23.410 --loupe $K/20260816{1330,1335,1340}_fikan_PVOL.h5
    ```

#### Shot 14. The Environment panel

*2:58–3:12 · about 14 s*

- **Do:** Press **←** three times (13:25). Press **⇧E**. (The ERA5 hours are cached, so the environment is already there. If a bar at the bottom offers "Fetch environment for …", press **Fetch** or **⌥⇧E**.) Close the panel after the second caption.
- **Visible:** ERA5 0.25° at the radar for 13:25 and the Jokioinen Ilmala 12Z sounding (123 km). 0 °C 2.78 km, −10 °C 4.37 km, −20 °C 5.74 km; shear 0–6 km 4.5 m/s; mean wind 0–6 km 209°/2.4; CAPE 1240 J/kg. The sounding beside it: 0 °C 2.90 km, shear 0–6 km 9.4 m/s.
- **Captions:**
  - EN: ⇧E: the environment. ERA5 at the radar for the volume time, beside the Jokioinen 12 UTC sounding.
    FI: ⇧E: ympäristö. ERA5-profiili tutkalla keilauksen hetkellä ja Jokioisten klo 12 UTC luotaus.
  - EN: 0 °C at 2.78 km, −20 °C at 5.74 km; 0–6 km shear 4.5 m/s (sounding 9.4); CAPE 1240 J/kg.
    FI: Nollaraja 2,78 km, −20 °C 5,74 km; tuuliväänne 0–6 km 4,5 m/s (luotaus 9,4); CAPE 1240 J/kg.
- **Still:**
  - `v14-environment-panel-1325.png` (the same command also writes `v13-section-isotherms-1325.png`)
    ```sh
    RadarView --render-png "$S/v13-section-isotherms-1325.png" --size 1920x1080 --scale 1.25 --layout 5 --zoom 60 --centre 61.42,23.53 --section 61.497,23.725:61.320,23.300 --section-top 10 --observer 61.497,23.725,Tahmela --observer-rays 229:30 --labels normal --environment era5-arco --isotherms --environment-panel "$S/v14-environment-panel-1325.png" $K/20260816{1320,1325}_fikan_PVOL.h5
    ```

#### Shot 15. A section along the sight line, with isotherms

*3:12–3:30 · about 18 s*

- **Do:** Press **⌘5**. Press **X** and drag in the PPI from Tahmela along the 229° ray for 30 km (to about 61.320 N, 23.300 E). Press **⌥I**.
- **Visible:** The section `Section 30 km · beam`: at 21–27 km, 45–55 dBZ from the lowest beam to about 5.5 km; empty gaps between the beams; the isotherms 0, −10 and −20 °C, sloping slightly (labels about 2.81, 4.40 and 5.83 km).
- **Captions:**
  - EN: ⌘5 and X: drag a section from Tahmela along the 229° sight line, 30 km.
    FI: ⌘5 ja X: vedä poikkileikkaus Tahmelasta 229°:n näkösuuntaa pitkin, 30 km.
  - EN: ⌥I adds the 0, −10 and −20 °C isotherms from ERA5.
    FI: ⌥I lisää ERA5:n 0, −10 ja −20 °C:n isotermit.
  - EN: 13:25: 45–55 dBZ from the lowest beam to about 5.5 km, 21–27 km out. Gaps between beams stay empty.
    FI: Klo 13.25: 45–55 dBZ alimmasta keilasta noin 5,5 km:iin 21–27 km:n päässä; keilojen välit tyhjinä.
- **Still:**
  - `v13-section-isotherms-1325.png`: written by the command of shot 14.

#### Shot 16. More layouts: ⌘4, ⌘6, ⌘7

*3:30–3:44 · about 14 s*

- **Do:** Press **⌘4** (four seconds), **⌘6** and move the pointer over the cores near Tottijärvi (four seconds), then **⌘7**.
- **Visible:** ⌘4: PPI with the section line, CAPPI 2 km, the section, MAX 0–12 km with side walls. ⌘6: PPI and CAPPI with crosshair lines, W–E and S–N sections that follow the pointer. ⌘7: PPI, CAPPI, section and 3D.
- **Captions:**
  - EN: ⌘4 Interrogation: PPI, CAPPI at 2 km, the section and the column maximum.
    FI: ⌘4 Interrogation: PPI, CAPPI 2 km:ssä, poikkileikkaus ja pylvään maksimi.
  - EN: ⌘6 MPR: W–E and S–N sections follow the cursor.
    FI: ⌘6 MPR: länsi–itä- ja etelä–pohjoisleikkaus seuraavat kursoria.
  - EN: ⌘7 adds 3D; ⌘9 needs two radars.
    FI: ⌘7 lisää 3D-näkymän; ⌘9 vaatii kaksi tutkaa.
- **Still:**
  - `v21-interrogation-1325.png`
    ```sh
    RadarView --render-png "$S/v21-interrogation-1325.png" --size 1920x1080 --scale 1.25 --layout 4 --zoom 60 --centre 61.42,23.50 --section 61.497,23.725:61.320,23.300 --section-top 10 --cappi 2 --labels normal $K/20260816{1320,1325}_fikan_PVOL.h5
    ```
  - `v22-mpr-1325.png`
    ```sh
    RadarView --render-png "$S/v22-mpr-1325.png" --size 1920x1080 --scale 1.25 --layout 6 --zoom 60 --centre 61.40,23.45 --cursor 61.365,23.41 --cappi 2 --section-top 10 --labels normal $K/20260816{1320,1325}_fikan_PVOL.h5
    ```
  - `v15-3d-quad-shell-1325.png`
    ```sh
    RadarView --render-png "$S/v15-3d-quad-shell-1325.png" --size 1920x1080 --scale 1.25 --layout 7 --zoom 60 --centre 61.40,23.45 --section 61.497,23.725:61.320,23.300 --section-top 10 --3d-region 61.37,23.42,20,12 --3d-preset shell --3d-section-clip --cappi 2 --environment era5-arco --isotherms $K/20260816{1320,1325}_fikan_PVOL.h5
    ```

#### Shot 17. 3D: Shell + cores

*3:44–3:58 · about 14 s*

- **Do:** In ⌘7, point at the cores near Tottijärvi in A and press **⌥F**. Press **⌘8**. Press **U** until the title strip reads `Shell + cores`. Drag slowly to orbit to a view from the south-south-west.
- **Visible:** `fikan · DBZH · 3D · Isosurfaces · Shell + cores · ×1.5 · 0–15 km`: the 30, 45 and 55 dBZ shells of the line in a 60 × 60 km box, with the coastlines and range rings on the floor.
- **Captions:**
  - EN: ⌘8 3D. ⌥F frames a 60 × 60 km box around the cursor; U steps to Shell + cores.
    FI: ⌘8 3D. ⌥F rajaa 60 × 60 km:n laatikon kursorin ympäriltä; U vaihtaa esiasetukseen Shell + cores.
  - EN: Drag to orbit: the 30, 45 and 55 dBZ shells of the line.
    FI: Vedä kääntääksesi: linjan 30, 45 ja 55 dBZ:n kuoret.
- **Still:**
  - `v26-3d-shell-1325.png`
    ```sh
    RadarView --render-png "$S/v26-3d-shell-1325.png" --size 1920x1080 --scale 1.5 --layout 8 --3d-region 61.37,23.42 --3d-preset shell --3d-camera 200,20 --environment era5-arco $K/20260816{1320,1325}_fikan_PVOL.h5
    ```

#### Shot 18. 3D: surfaces coloured by ZDR

*3:58–4:08 · about 10 s*

- **Do:** Press **⌥V** twice (level → velocity → ZDR).
- **Visible:** Title `… Shell + cores · by ZDR …`: tan and olive (1–4 dB) low in the cores, lavender and white (near 0 dB) higher up. A magenta rim at the very base comes from noisy lowest-sweep ZDR: do not point at it.
- **Captions:**
  - EN: ⌥V colours the reflectivity surfaces by ZDR: 1–4 dB low in the cores, near 0 dB aloft in ice.
    FI: ⌥V värittää pinnat ZDR:n mukaan: ytimien alaosassa 1–4 dB, ylempänä jäässä lähes 0 dB.
- **Still:**
  - `v24-3d-shell-by-zdr-1325.png`
    ```sh
    RadarView --render-png "$S/v24-3d-shell-by-zdr-1325.png" --size 1920x1080 --scale 1.5 --layout 8 --3d-region 61.37,23.42,20,12 --3d-preset shell --3d-fusion ZDR --3d-camera 200,20 --environment era5-arco $K/20260816{1320,1325}_fikan_PVOL.h5
    ```

#### Shot 19. 3D: ZDR columns

*4:08–4:22 · about 14 s*

- **Do:** Press **D** (ZDR), then **U** until the title strip reads `Columns`. Press **←** once (13:20). Orbit a little.
- **Visible:** `fikan · ZDR · 3D · Isosurfaces · Columns · ×1.5 · … · 2.78 km–`: the floor is the ERA5 0 °C level. Small olive 1 dB surfaces above it in the main cores, up to about 4–5 km; no 2 dB column of note.
- **Captions:**
  - EN: D and U: the Columns preset, 1 and 2 dB ZDR surfaces above the 0 °C level (2.78 km, ERA5).
    FI: D ja U: Columns-esiasetus, ZDR:n 1 ja 2 dB:n pinnat nollarajan yläpuolella (2,78 km, ERA5).
  - EN: Weak columns today, to about 4–5 km. At 70 km the 2.9–3.5 km layer is not sampled.
    FI: Pylväät ovat heikkoja, noin 4–5 km:iin. 70 km:n päässä 2,9–3,5 km:n kerros jää mittaamatta.
- **Still:**
  - `v23-3d-zdr-columns-1320.png`
    ```sh
    RadarView --render-png "$S/v23-3d-zdr-columns-1320.png" --size 1920x1080 --scale 1.5 --layout 8 --quantity ZDR --3d-region 61.37,23.42,20,12 --3d-preset columns --3d-camera 200,20 --environment era5-arco $K/20260816{1315,1320}_fikan_PVOL.h5
    ```
- **Note:** **⌥C** sets the floor by hand when there is no environment.

#### Shot 20. Cells and the cell table

*4:22–4:40 · about 18 s*

- **Do:** Press **⌘1**, **Z**, then **→** twice (13:30). Zoom out to show Kankaanpää–Tampere. Press **⇧C**, then **⌥⇧C**. Click the first row of the table. Hover the HHI value of that row for the tooltip.
- **Visible:** White cell outlines with track lines; the selected cell yellow, labelled with its id and `65 dBZ · VIL 45`, between Suodenniemi and Mouhijärvi. The table row: 65 dBZ, ET45 8.1, VIL 45, POH 100 %, HHI 11.0, MESH 40, motion 175° 5 m/s. The tooltip gives THI 11.0 and the 0 °C height.
- **Captions:**
  - EN: ⇧C: cells at 35 dBZ with outlines and tracks. ⌥⇧C: the cell table and trends.
    FI: ⇧C: 35 dBZ:n solut ääriviivoineen ja reitteineen. ⌥⇧C: solutaulukko ja kehityskäyrät.
  - EN: 13:30, the top-ranked cell near Suodenniemi: 65 dBZ, POH 100 %, HHI 11.0, MESH 40 mm.
    FI: Klo 13.30, taulukon ensimmäinen solu Suodenniemen lähellä: 65 dBZ, POH 100 %, HHI 11,0, MESH 40 mm.
  - EN: POH, HHI and MESH use the ERA5 0 °C and −20 °C heights. Hover HHI for FMI's THI.
    FI: POH, HHI ja MESH käyttävät ERA5:n 0 °C:n ja −20 °C:n korkeuksia. HHI:n päällä näkyy FMI:n THI.
- **Still:**
  - `v17-cells-1330.png` (the same command also writes `v18-cell-panel-1330.png`)
    ```sh
    RadarView --render-png "$S/v17-cells-1330.png" --size 1920x1080 --scale 1.5 --zoom 90 --centre 61.50,23.20 --cells 35 --select-cell top --environment era5-arco --labels normal --cell-panel "$S/v18-cell-panel-1330.png" $K/20260816{1310,1315,1320,1325,1330}_fikan_PVOL.h5
    ```
- **Note:** The THI tooltip is window only.

#### Shot 21. Following a cell

*4:40–4:50 · about 10 s*

- **Do:** Press **⇧L**. Press **←** four times (13:10), then **→** four times back to 13:30, one step a second. (**Space** plays the whole loop instead.)
- **Visible:** The view follows the selected cell; its track grows; the trend plots (max Z, heights, VIL) fill; the footer names the sweeps used like with like.
- **Captions:**
  - EN: ⇧L follows the selected cell. Trends use only the sweeps common to all volumes.
    FI: ⇧L seuraa valittua solua. Kehityskäyrissä vain kaikille keilauksille yhteiset korotuskulmat.
- **Still:**
  - `v18-cell-panel-1330.png`: written by the command of shot 20.

#### Shot 22. The VAD wind profile

*4:50–5:02 · about 12 s*

- **Do:** Close the cell table. Press **⇧H**. Step **→** to 13:45.
- **Visible:** **VAD wind profile · 13:45:00Z**: a small hodograph near the origin, time–height barbs of the loaded volumes up to about 8 km, and `storm motion VAD mean 0.1–5.9 km AGL (21 levels): from 186° at 1.2 m/s`.
- **Captions:**
  - EN: ⇧H: the VAD wind profile, a hodograph and time–height barbs from the velocity sweeps.
    FI: ⇧H: VAD-tuuliprofiili, hodografi ja aika–korkeus-tuuliviirit nopeuskeilauksista.
  - EN: Light winds: mean wind from 186° at 1.2 m/s, so storm-relative velocity adds little here.
    FI: Heikko tuuli: keskituuli 186°:sta 1,2 m/s, joten myrskyyn suhteutettu nopeus ei juuri eroa.
- **Still:**
  - `v19-vad-panel-1345.png` (the same command also writes `v19-vad-main-1345.png`)
    ```sh
    RadarView --render-png "$S/v19-vad-main-1345.png" --size 1920x1080 --scale 1.5 --zoom 90 --centre 61.42,23.45 --vad-panel "$S/v19-vad-panel-1345.png" $K/20260816{1310,1315,1320,1325,1330,1335,1340,1345}_fikan_PVOL.h5
    ```

#### Shot 23. Lightning and the observer's sight lines

*5:02–5:16 · about 14 s*

- **Do:** Close the VAD panel. Press **←** once (13:40). Press **⌥L**. Choose **View ▸ Lightning ▸ Colour by Age**.
- **Visible:** Lightning within ±2.5 min of 13:40, ground strokes as ×, cloud strokes as +, coloured by age; the legend `Lightning ±2.5 min: 11 × ground, 91 + cloud`; strokes around the line, many near the observer's rays.
- **Captions:**
  - EN: ⌥L: FMI lightning within ±2.5 min of the volume. Age colours: View ▸ Lightning ▸ Colour by Age.
    FI: ⌥L: salamahavainnot ±2,5 min keilauksen ajasta. Värit iän mukaan: View ▸ Lightning ▸ Colour by Age.
  - EN: 13:40, the lightning peak near the line: 11 ground and 91 cloud strokes in view.
    FI: Klo 13.40, salamoinnin huippu linjan lähellä: näkymässä 11 maasalamaa ja 91 pilvisalamaa.
- **Still:**
  - `v20-lightning-observer-1340.png`
    ```sh
    RadarView --render-png "$S/v20-lightning-observer-1340.png" --size 1920x1080 --scale 1.5 --zoom 90 --centre 61.40,23.45 --lightning --lightning-age --labels normal --observer 61.497,23.725,Tahmela --observer-rays 215,229,248:50 --observer-rings 10,20,30 $K/20260816{1335,1340}_fikan_PVOL.h5
    ```

### B. Moore, Oklahoma: KTLX, 20 May 2013

#### Shot 24. Open NEXRAD files; the hook

*5:16–5:30 · about 14 s*

- **Do:** **File ▸ Unload All Volumes**, **⌥⇧O** (clear the observer). **File ▸ Open…** (⌘O), go to `Fixtures/nexrad`, ⌘-click `KTLX20130520_200356_V06.gz`, `KTLX20130520_200811_V06.gz` and `KTLX20130520_201229_V06.gz`, press **Open** (or drag the three files onto the window). Click 20:08 on the timeline and zoom to Moore.
- **Visible:** `KTLX · DBZH · 0.5° …`, 20:08:11Z; the hook echo wrapping round a small rounded maximum at its tip, west-south-west of Moore; dense place names.
- **Captions:**
  - EN: NEXRAD Level II opens the same way: File ▸ Open… (⌘O), or drag the files in.
    FI: NEXRAD Level II -tiedostot avautuvat samoin: File ▸ Open… (⌘O) tai vetämällä.
  - EN: KTLX, 20 May 2013, 20:08 UTC: the hook echo west-south-west of Moore.
    FI: KTLX 20.5.2013 klo 20.08 UTC: koukkukaiku Mooren länsilounaispuolella.
- **Still:**
  - `m01-ktlx-hook-2008.png`
    ```sh
    RadarView --render-png "$S/m01-ktlx-hook-2008.png" --size 1920x1080 --scale 1.5 --zoom 45 --centre 35.32,-97.56 --labels dense Fixtures/nexrad/KTLX20130520_{200356,200811}_V06.gz
    ```
- **Note:** The Open dialog is window only.

#### Shot 25. The debris signature

*5:30–5:44 · about 14 s*

- **Do:** Press **⌘2**. Click the hook's tip to pin the cursor (about 35.316 N, 97.576 W) and point at the probe panel. Press **→** (20:12), then **←** back to 20:08.
- **Visible:** At the tip: DBZH about 69 dBZ, ZDR about 0.7 dB, RHOHV about 0.5 (D shows a low-RHOHV disc inside high reflectivity). At 20:12 the disc is about 2 km further east (35.318 N, 97.552 W: 67 dBZ, RHOHV 0.70).
- **Captions:**
  - EN: ⌘2 at 20:08: in the hook's tip 69 dBZ, ZDR 0.7 dB, RHOHV 0.5: a tornadic debris signature.
    FI: ⌘2 klo 20.08: koukun kärjessä 69 dBZ, ZDR 0,7 dB, RHOHV 0,5: tornadon roskasignaali.
  - EN: 20:12: the low-RHOHV disc has moved east, toward Moore.
    FI: Klo 20.12: matalan RHOHV:n alue on siirtynyt itään kohti Moorea.
- **Still:**
  - `m02-ktlx-dualpol-2008.png`
    ```sh
    RadarView --render-png "$S/m02-ktlx-dualpol-2008.png" --size 1920x1080 --scale 1.25 --layout 2 --zoom 20 --centre 35.322,-97.565 --cursor 35.316,-97.576 --labels normal Fixtures/nexrad/KTLX20130520_{200356,200811}_V06.gz
    ```
  - `m08-ktlx-dualpol-2012.png`
    ```sh
    RadarView --render-png "$S/m08-ktlx-dualpol-2012.png" --size 1920x1080 --scale 1.25 --layout 2 --zoom 20 --centre 35.33,-97.53 --cursor 35.318,-97.552 --labels normal Fixtures/nexrad/KTLX20130520_{200811,201229}_V06.gz
    ```
- **Note:** These files have no KDP: show only DBZH, velocity, ZDR, RHOHV (and PHIDP).

#### Shot 26. RHOHV in the loupe

*5:44–5:54 · about 10 s*

- **Do:** Press **⌘1**, **C**. Hold **⌥** over the hook's tip.
- **Visible:** The loupe over the RHOHV gates: values from about 0.2 to 0.85 over about 2 km around the tip.
- **Captions:**
  - EN: C and ⌥: RHOHV gate by gate, about 0.2–0.85 in the debris.
    FI: C ja ⌥: RHOHV portti portilta, roskien kohdalla noin 0,2–0,85.
- **Still:**
  - `m03-ktlx-rhohv-loupe-2008.png`
    ```sh
    RadarView --render-png "$S/m03-ktlx-rhohv-loupe-2008.png" --size 1920x1080 --scale 1.5 --zoom 20 --centre 35.322,-97.565 --quantity RHOHV --cursor 35.316,-97.576 --loupe --labels normal Fixtures/nexrad/KTLX20130520_{200356,200811}_V06.gz
    ```

#### Shot 27. The couplet with the caliper

*5:54–6:12 · about 18 s*

- **Do:** Press **Esc**, **V**. Press **⇧R** and click the hook's tip. After the second caption press **⇧V**; after the third, **⇧V** again.
- **Visible:** Readout: `Vrot 40.1 m/s · ΔV 80.2 m/s`, separation 0.97 km, range 26.7 km, beam centre 0.66 km MSL, cyclonic; out +23.5 fold 0 conf 98 %; in −56.7 fold −1 conf 45 % with `! an extreme gate has low dealiasing confidence (45 %): it may be off by 2·NI`. On raw VRADH: Vrot 26.0 m/s, ΔV 52.0 m/s.
- **Captions:**
  - EN: V and ⇧R at 20:08: a cyclonic couplet, Vrot 40.1 m/s across 0.97 km, beam centre 0.66 km.
    FI: V ja ⇧R klo 20.08: syklonaalinen nopeuspari, Vrot 40,1 m/s 0,97 km:n matkalla, keila 0,66 km:ssä.
  - EN: The inbound −56.7 m/s was unfolded once; at 45 % confidence the caliper warns.
    FI: Lähestyvä −56,7 m/s on korjattu kerran; luotettavuus on 45 %, ja työkalu varoittaa.
  - EN: ⇧V, raw velocity: the inbound gate is aliased and Vrot drops to 26.0 m/s.
    FI: ⇧V, raaka nopeus: lähestyvä portti on laskostunut, ja Vrot putoaa 26,0 m/s:iin.
- **Still:**
  - `m04-ktlx-caliper-2008.png`
    ```sh
    RadarView --render-png "$S/m04-ktlx-caliper-2008.png" --size 1920x1080 --scale 1.5 --quantity VRADDH --zoom 28 --centre 35.335,-97.56 --caliper 35.316,-97.58 --labels normal Fixtures/nexrad/KTLX20130520_{200356,200811}_V06.gz
    ```
  - `m05-ktlx-caliper-raw-2008.png`
    ```sh
    RadarView --render-png "$S/m05-ktlx-caliper-raw-2008.png" --size 1920x1080 --scale 1.5 --quantity VRADH --raw-velocity --zoom 28 --centre 35.335,-97.56 --caliper 35.316,-97.58 --labels normal Fixtures/nexrad/KTLX20130520_{200356,200811}_V06.gz
    ```

#### Shot 28. Storm-relative velocity

*6:12–6:20 · about 8 s*

- **Do:** Press **S**. Point at the storm-motion pill.
- **Visible:** `SRV` in the title strip; the pill `motion VAD mean 0.1–5.9 km AGL (30 levels): from 218° at 19.7 m/s`; the caliper now reads SRV: `Vrot 39.9 m/s · ΔV 79.9 m/s`, separation 0.84 km, the same 45 % warning; colours ±32 m/s.
- **Captions:**
  - EN: S: storm-relative velocity, here with the VAD mean wind (from 218° at 19.7 m/s).
    FI: S: myrskyyn suhteutettu säteisnopeus, tässä VAD-keskituulella (218°:sta 19,7 m/s).
- **Still:**
  - `m06-ktlx-srv-2008.png`
    ```sh
    RadarView --render-png "$S/m06-ktlx-srv-2008.png" --size 1920x1080 --scale 1.5 --quantity SRV --zoom 28 --centre 35.335,-97.56 --caliper 35.316,-97.58 --labels normal Fixtures/nexrad/KTLX20130520_{200356,200811}_V06.gz
    ```

### C. Hail index in Kuopio, 28 June 2009 (optional, 28 s)

#### Shot 29. HHI over time

*6:20–6:48 · about 28 s*

- **Do:** **File ▸ Unload All Volumes**. **File ▸ Open…** (⌘O), `Fixtures/fmi-supercell-2009`, select `200906281420_fikuo_PVOL.h5` to `200906281530_fikuo_PVOL.h5` (⇧-click, 15 files), **Open**. (ERA5 for the day is cached and loads without asking.) Click 14:35 on the timeline. Press **⇧C** and **⌥⇧C**, click the first row (the storm 50–60 km north of the radar), **⇧L**. Then press **→** every 2–3 s to 15:10, keeping the HHI column in view.
- **Visible:** The HHI of the selected cell: 9.2 (14:35), 11.3 (14:40), 11.6 (14:45), 11.2 (14:50), 11.0 (14:55), 10.6 (15:00), 10.2 (15:05), 9.6 (15:10). MESH 49 mm at 14:40, 33 mm at 15:05.
- **Captions:**
  - EN: Kuopio, 28 June 2009. The top cell's HHI: 9.2 at 14:35, 11.3 at 14:40, 11.6 at 14:45.
    FI: Kuopio 28.6.2009. Taulukon ensimmäisen solun HHI: 9,2 klo 14.35, 11,3 klo 14.40, 11,6 klo 14.45.
  - EN: HHI is 10 or more in six volumes, 14:40–15:05 (25–30 min), and 8 or more from 14:20 to 15:25.
    FI: HHI ≥ 10 kuudessa keilauksessa klo 14.40–15.05 (25–30 min), HHI ≥ 8 klo 14.20–15.25.
  - EN: FMI asked for hail reports after 15 minutes of HHI 8–10: met here with margin.
    FI: Ilmatieteen laitos pyysi raehavaintoja, kun HHI oli 8–10 vartin ajan: ehto täyttyy tässä selvästi.
- **Still:**
  - `k01-kuopio-cells-1505.png` (the same command also writes `k02-kuopio-cell-panel-1505.png`)
    ```sh
    RadarView --render-png "$S/k01-kuopio-cells-1505.png" --size 1920x1080 --scale 1.5 --zoom 120 --centre 63.3,27.4 --cells 35 --select-cell top --environment era5-arco --labels normal --cell-panel "$S/k02-kuopio-cell-panel-1505.png" Fixtures/fmi-supercell-2009/20090628{1430,1435,1440,1445,1450,1455,1500,1505}_fikuo_PVOL.h5
    ```
  - `k02-kuopio-cell-panel-1505.png`: written by the command above.
- **Note:** The panel still shows the table and the trends of 14:30–15:05.

#### Shot 30. Closing

*6:48–6:58 · about 10 s*

- **Do:** Press **⌘?** (Help ▸ Keyboard & Gestures). Hold for the second caption.
- **Visible:** The Keyboard & Gestures window.
- **Captions:**
  - EN: ⌘? lists every key and gesture. The manual is in docs/manual.
    FI: ⌘? näyttää kaikki näppäimet ja eleet. Käyttöohje on hakemistossa docs/manual.
  - EN: RadarView supports a specialist's judgement and is not a warning product.
    FI: RadarView tukee asiantuntijan harkintaa; se ei ole varoitustuote.
- **Still:** window only.

## Menu-only and pointer-only actions in the video

- **View ▸ Lightning ▸ Colour by Age** (shot 23) has no shortcut; nor do **View ▸ Lightning ▸ Time Window…**,
  **Analysis ▸ Chain Dealiasing to the Previous Volume** and **Analysis ▸ Adaptive Velocity Colour Range** (left at their
  defaults).
- **THI** has no column, menu or key: it is in the tooltip of the HHI value in the cell table (shot 20).
- The cursor cannot be placed by typing coordinates: click on the map (shot 8 uses the `Tahmela` label). Section end
  points (shot 15), the 3D camera (shots 17–19) and the caliper (shots 12, 27) are set with the pointer only; the
  stills use `--section`, `--3d-camera` and `--caliper` instead.

## Finnish terms to check

| English | Finnish used | Note |
|---|---|---|
| dealiased velocity | laskostumiskorjattu säteisnopeus | alternatives: laskostumaton, laskostumisesta korjattu |
| aliased; unfolded once | laskostunut; korjattu kerran | |
| Nyquist velocity | Nyquistin nopeus | or Nyquist-nopeus |
| confidence (VCONF) | luotettavuus | or varmuus |
| gate | mittausportti, portti | or bini, mittaussolu |
| gate loupe | suurennuslasi | the UI says "loupe" |
| caliper | mittatyökalu | the menu says Couplet Caliper |
| couplet | nopeuspari | or pyörrepari |
| convergence | konvergenssi | |
| storm-relative velocity | myrskyyn suhteutettu säteisnopeus | |
| debris signature | tornadon roskasignaali | or roskapilvi; TDS |
| hook echo | koukkukaiku | |
| differential attenuation | differentiaalinen vaimeneminen | |
| freezing level, 0 °C level | nollaraja | |
| wind shear 0–6 km | tuuliväänne 0–6 km | |
| section | poikkileikkaus | or pystyleikkaus |
| isotherms | isotermit | |
| sounding | luotaus | |
| ZDR column | ZDR-pylväs | |
| shell + cores (3D preset) | kuoret ja ytimet | the preset name stays in English |
| sight line | näkösuunta | |
| range ring | etäisyysrengas | |
| cell table, trends | solutaulukko, kehityskäyrät | |
| top-ranked cell | taulukon ensimmäinen solu | the table ranks by VIL, not by severity |
| ground and cloud strokes | maasalama, pilvisalama | |
| volume | tilavuuskeilaus, keilaus | |
| loop | animaatio | |
| hatching (nodata) | viivoitus | |
| credit line | lähdetietorivi | |
| hail reports | raehavainnot | |
| warning product | varoitustuote | |
| trombi | trombi | the case name; a weak landspout-type vortex |
