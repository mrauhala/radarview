# Model and environmental data: options and decision

Research date 2026-12-09. Every "verified" statement below comes from a request made that day. Requests were
anonymous and used the User-Agent `RadarView/0.1`. Items marked **(not verified)** come from documentation or
memory. Scripts, downloads and the full numeric output are in the session scratchpad
(`modeldata/scripts/`, `modeldata/analysis-output.txt`). They are throwaway and not part of the repository.

## 1. Recommendation

1. **Past cases: ERA5, read directly from Google's public ARCO-ERA5 Zarr store, with a small reader in
   RadarData.** It needs no key and no new library. It is the only keyless source found that covers every case
   in `docs/test-cases.md`: 2002, 2009, 2013, 2021 and 2026. Coverage is 1940 to about 5½ days ago, global,
   0.25°, hourly, 37 pressure levels, plus ERA5's own 0 °C level, CAPE and CIN.
   - The reader fetches only the compressed blocks that hold the requested points (§7.3). That costs about
     35–70 MB and 13–45 s per hour of data.
   - A 300 km box costs the same as a point. Each block holds whole rows of the globe, so sections and 3-D
     isotherm overlays come at no extra cost.
   - Apple's Compression framework decodes the LZ4 blocks. A Swift test decoded a real block exactly.
2. **The last ~6 days, and a second opinion for 2021 onward: Open-Meteo's historical-forecast and forecast
   JSON APIs.** No key is needed, and no file format: one 14 KB request returns a profile on 10–14 pressure
   levels. The licence is CC BY 4.0 and free for non-commercial use.
3. **Live data for Finland: FMI open data EDR (MEPS 2.5 km, 65 model levels, 0.1 s per profile)** through the
   EDR plumbing `SurfaceObsFMI` already has. Later, MeteoCore takes this role (§5.4).
4. **Observed soundings as companions: FMI (EDR and WFS, Jokioinen and Sodankylä back to at least 1980), then
   IGRA v2 for the rest of the world.** Show the nearest sounding next to the model value. Never blend them
   silently.
5. **US cases (phase 2): NOAA NCEI THREDDS point extraction of the RAP 13 km and RUC 20 km analyses.** These
   cover 2005 to about 11 days ago, as 5 KB of CSV per profile, with no GRIB on the client.
6. **No GRIB support now.** Every archive these test cases need has a route where the server or the layout
   does the subsetting. GRIB only gives whole fields: 0.26–7 MB per field and level, so 17–450 MB per profile.
   The archives also mix five packings (5.0, 5.3, 5.40 JPEG 2000, 5.42 CCSDS, GRIB1) and DWD has moved to
   unstructured grids. Revisit only for HRRR or FMI's HIRLAM 2017–2022 archive, and then with a narrow reader,
   never with ecCodes.

## 2. Answers to the three questions

**Where do past cases get model data?** From ERA5 through ARCO-ERA5. The 2009 Kuopio case shows why: its
volumes are single-pol (TH, DBZH, VRADH and WRADH only, checked in the cached file), so the bright-band
estimate cannot run, and FMI keeps no old model runs.

ERA5's 0 °C height matched the nearest soundings to within 5–67 m in undisturbed air (Table 4.1). That is
well inside what POH needs: 100 m of freezing level changes POH by 1.3 percentage points.

Open-Meteo has no pressure levels before 2021 (verified for every ERA5 and CERRA model id it offers), so it
cannot carry the 2009 or 2013 cases. The CDS API, CERRA and CARRA all need a key.

**Should RadarView read GRIB directly?** Not now; maybe never. §7.10 has the evidence. The data the app needs
is reachable as Zarr byte ranges (ERA5), JSON (Open-Meteo), CSV (NCEI NCSS), CoverageJSON (EDR) or OPeNDAP
(THREDDS). Each of these is under 400 lines of Swift with no dependency.

A GRIB reader that covered the archives looked at would need:

- JPEG 2000 (OpenJPEG) for NCEI's RAP and GFS archives;
- CCSDS (libaec) for ECMWF and DWD;
- complex packing for HRRR;
- GRIB1 for RUC;
- ICON's unstructured grid files.

That is either ecCodes (Apache-2.0, a CMake build and a large definitions tree) or several weeks of decoder
work. It would buy only HRRR (2014 onward) and FMI's HIRLAM archive (2017-04 to 2022-11).

**Is EDR enough?** It is enough as the interface for live data and for any server you control. It is not
enough for past cases today, because no public EDR endpoint serves model or reanalysis history without a key:

- FMI's EDR model collections hold only the current runs.
- DMI's EDR holds only the current runs.
- The NWS MDL EDR timed out.
- The Met Office, ECMWF Polytope and DestinE services need accounts.

So the app needs one more reader for the past: the ARCO-ERA5 Zarr reader. If MeteoCore starts archiving model
data behind EDR, EDR also covers the past from that day on, and §5.4 says what it should expose.

## 3. Comparison

Keyless options first. Sizes and times are for one profile at one time unless noted. Links in §9.

| Option | Time coverage (checked 2026-12-09) | Grid, levels | Profile cost | 300 km box cost | Auth, licence | Verdict |
|---|---|---|---|---|---|---|
| **ERA5 via ARCO Zarr (GCS)** | 1940-01-01 → 2026-12-03 23Z (ERA5T; final ERA5 to 2026-08-31) | 0.25° global, 37 pl, hourly, `zero_degree_level` (AGL), CAPE, CIN | 35–73 MB, 13–46 s (block ranges, 16–64 threads) | about the same (30 vs 28 blocks per variable) | none; CC BY 4.0 (C3S, since 2025-07-02) | **primary for the past** |
| **Open-Meteo historical-forecast** | GFS pl from 2021-03-23; IFS 0.25° pl from 2024-02-03; ICON-EU pl present 2024-03, absent 2023-06; continuous to now | 10–14 pl (+ surface), hourly (stitched first hours of runs, not an analysis) | 14 KB, 2.8–7.6 s (74 variables × 24 h); 0.2 s for a few | no area query; one call per grid point (quota) | none; CC BY 4.0, non-commercial free tier 600/min, 5 000/h, 10 000/day | **gap filler, 2021+ cross-check, live fallback** |
| Open-Meteo archive (ERA5, CERRA, IFS analysis) | 1940 → recent | **surface only**: every pressure-level variable `null` | — | — | as above | surface fields only |
| **FMI EDR model collections** | current runs only (MEPS 2026-12-09T09Z → 12-12T03Z) | MEPS 2.5 km: 9 pl or 65 hybrid levels; ECMWF 9 pl; surface `freezinglevel`, `cape`, `lapserate` | 2–5 KB, 0.08–0.13 s | 6.4 MB, 8.7 s (cube, 9 pl × 5 params) | none; CC BY 4.0 | **live, Finland** |
| FMI WFS model stored queries | latest run only (06Z → NaN, 09Z → values) | as EDR | XML | GRIB/NetCDF download | none | redundant with EDR |
| FMI HIRLAM S3 archive | 2017-04-07 → 2022-11 | 7.5 km regional, pl, GRIB2 5.0 | whole-field messages of 6.9 MB (24.6 s); ~450 MB per profile | same | none; CC BY 4.0 | later at most (needs GRIB) |
| MET Norway MEPS THREDDS | **rolling, 2026-11-23 → 2026-12-09 only** (older paths 404) | 2.5 km Nordic, 13 pl, hourly steps; sfc has 0 °C altitude, CAPE, CIN, LCL, hail diagnostic | 2–4 KB, 0.8–2.6 s (OPeNDAP); metadata 10–40 s | 3.75 MB, 3.8 s | none; NLOD / CC BY 4.0 | optional 2-week window |
| NORA3 (MET Norway) | catalog empty, old paths 404 | (3 km hindcast) | — | — | — | unavailable today |
| **NCEI NCSS: RAP/RUC analyses (US)** | RAP 13 km 2012-05 → 2026-11-28; RUC 20 km from 2005 (GRIB1) | 37 pl, hourly; native 0 °C height, CAPE, CIN, SRH, storm motion | 5 KB CSV, 3.7–6.1 s | NCSS grid subset (not measured) | none; public domain | **US, phase 2** |
| NCEI NCSS: GFS 0.5° analyses | 2004-03 → 2026-11 | 26 pl, 6-hourly, global | 2.6 KB CSV, 5–14 s | (not measured) | none | global fallback |
| HRRR on AWS (GRIB2) | 2014-07-30 → now | 3 km CONUS, 40 pl | ~200 whole fields at 0.5–1.9 MB each (from `.idx`) | same | none | not needed |
| hrrrzarr (Utah, AWS) | sfc 2016-08-23, prs 2018-07-12 → now | 3 km, 150×150 chunks, blosc-lz4 | ~1 chunk per level and variable | small | none | possible later (same Zarr reader) |
| ECMWF open data (AWS `ecmwf-forecasts`) | 2023-01-18 → now | 0.25° (from 2024), 13 pl, 3-hourly steps, GRIB2 5.42 | ~65 fields × 260 KB ≈ 17 MB + CCSDS decoder | same | none; CC BY 4.0 | no (Open-Meteo serves the same IFS) |
| DWD ICON open data | rolling ~24 h; new tree `weather/nwp/v1/m/...` | native unstructured grid (GRIB 3.101), CCSDS 5.42 | whole fields | — | none | no |
| NCAR ERA5 on AWS (NetCDF-4) | 1940 → 2026-09 | as ERA5; chunks (1, 37, 721, 1440), deflate | ~53 MB per variable-hour (deflate is not block-seekable) | same | none | worse than ARCO |
| ERA5 via CDS API | 1940 → −5 d | any subset | queue minutes to hours **(not verified)** | small | free account + key | no (key, queue) |
| ECMWF's own ARCO ERA5 Zarr (time-series chunked) | 1940 → −5 d, 6-hourly, 13 pl | point-friendly chunks | small **(not verified)** | — | **401 without CDS key** | option if a key is accepted |
| CERRA (CDS) | 1984-09 → present with ~3.5-month lag **(not verified)** | 5.5 km Europe, 3-hourly analyses, pl | — | — | CDS key | option with key |
| Planetary Computer `era5-pds` | 1979 → | **surface only** | — | — | SAS token | no |
| **FMI soundings** (EDR `sounding` / WFS) | EDR from ~2015; WFS 1980, 1995, 2002, 2009 all returned data | Jokioinen, Sodankylä (Jyväskylä not served) | 7 KB, 0.6 s (EDR); 40 KB, 0.6 s (WFS, 2 stations) | — | none; CC BY 4.0 | **companion, Finland** |
| IGRA v2 (NCEI) | 1905 → about a week ago; Jyväskylä 1957–2016 | global stations | per-station archive zips 31–82 MB (56–175 s), current-year zips 1.3 MB | — | none | companion, phase 2 |
| University of Wyoming | long | global | 17 KB, 11.5 s, then **HTTP 503 "too busy"** ×4 | — | terms unclear | not for automation |

## 4. Validation: freezing level for the three cases

Freezing level H0 is the lowest height where temperature falls through 0 °C, interpolated linearly in height,
in metres above mean sea level. H−10, H−20 and Hw0 (wet-bulb 0 °C) are computed the same way.

- ERA5 values are bilinear in space and use the levels above the surface pressure, plus the 2 m level.
- "ERA5 deg0l" is ERA5's own `zero_degree_level`, which is given above ground; the orography is added here.
- Sounding SB-CAPE is a simple virtual-temperature parcel computed by the script; the "own CAPE" columns are
  the model's diagnostic.

### 4.1 Comparisons with soundings

ERA5 at the sounding's place and time, against the sounding. Differences are model minus sounding.

| Sounding | H0 snd | ERA5 H0 (Δ) | ERA5 deg0l (Δ) | H−10 snd / ERA5 | H−20 snd / ERA5 | Hw0 snd / ERA5 | Wind 925–300 hPa, RMS vector diff | T diff 925–300 hPa |
|---|---|---|---|---|---|---|---|---|
| Jokioinen 2026-08-16 12Z (FMI EDR) | 2893 | 2853 (−40) | 3032 (+139) | 4504 / 4459 | 5916 / 5933 | 1953 / 2177 | 2.5 m/s | −0.9 … +0.3 K |
| Jokioinen 2009-06-28 12Z (FMI WFS) | 3023 | 3018 (−5) | 3180 (+157) | 4943 / 4941 | 6424 / 6406 | 2658 / 2544 | 2.2 m/s | 0.0 … +0.4 K |
| Jyväskylä 2009-06-28 18Z (IGRA, launched 17:30) | 2897 | 2942 (+45) | 3048 (+151) | 4616 / 4699 | 6079 / 6128 | 2868 / 2674 | 3.3 m/s | −0.9 … +1.7 K |
| Norman OUN 2013-05-20 18Z special (UWyo) | 4128 | 4195 (+67) | 4244 (+116) | 5519 / 5607 | 6971 / 6906 | 3420 / 3074 | 2.0 m/s | −0.5 … +1.5 K |
| Norman OUN 2013-05-21 00Z (IGRA, launched 23:04, after the storms) | 4280 | 4077 (−203) | 4161 (−119) | 5560 / 5647 | 7066 / 7237 | 3343 / 3433 | **9.3 m/s** | −2.7 … +2.6 K |

Other models at the same soundings:

- Jokioinen 12Z (Open-Meteo historical-forecast): IFS 0.25° 2871 (−22), GFS 2945 (+52), ICON-EU 2823 (−70).
- OUN 18Z: RAP 13 km 4143 (+15) from its levels, 4160 from its own 0 °C field; H−10 5535, H−20 6906, Hw0 3046.
- OUN 00Z: RAP 4210 (−70).

### 4.2 At the requested points and times

| Case | ERA5 H0 | ERA5 deg0l | Other models | Nearest sounding |
|---|---|---|---|---|
| 61.365 N 23.41 E, 2026-08-16 13Z (Tottijärvi–Narva) | **2803** (12Z 2818); H−10 4398, H−20 5875, Hw0 2284; ERA5 CAPE 412 J/kg | 2968 | IFS 0.25° 2892 · GFS 2853 (its own freezing level 2880) · ICON-EU 2818 (2820) · DMI HARMONIE freezing level 2900 (Open-Meteo); CAPE 590–710 J/kg | Jokioinen 12Z, 61 km S, 1 h earlier: 2893; SB-CAPE 1196 J/kg |
| 63.0 N 27.8 E, 2009-06-28 15Z (Kuopio supercell) | **2923** (12Z 2929, 18Z 2867); H−10 4557, H−20 6030, Hw0 2773; ERA5 CAPE 90 J/kg (12Z 239) | 3012 | GFS 0.5° analysis 12Z 2895, 18Z 2868 (≈ 2882 at 15Z) | Jyväskylä 18Z, 125 km W: 2897 · Jokioinen 12Z, 330 km SW: 3023 · bright band: impossible (single-pol volume) |
| 35.33 N 97.5 W, 2013-05-20 20Z (Moore) | **4268** (18Z 4163); H−10 5737, H−20 7036, Hw0 3423; ERA5 CAPE 3112 J/kg; 0–6 km shear 26.7 m/s; Bunkers RM 250°/23 m/s | 4262 | RAP 13 km 4225 (its own 0 °C 4260), CAPE 5140 J/kg, shear 29.4 m/s, RM 248°/18 | OUN 18Z, 17 km S: 4128, SB-CAPE 4830, shear 26.5, RM 252°/19, SRH 0–1 km 137, 0–3 km 168 m²/s² (ERA5 there: 142, 171; RAP: 48, 118) |

### 4.3 Findings

- **H0 and H−10.** ERA5 from pressure levels agreed with the soundings within 5–67 m (4 cases) in
  undisturbed air. H−10 and H−20 agreed within 90 m.
  - Agreement fails near convection. OUN 00Z was launched into the storms' wake: ERA5 is 203 m low and its winds
    are 9 m/s off. Such a profile describes neither the model's environment nor the storm's.
  - The high-resolution models were no better for H0: RAP +15 m, IFS −22 m, GFS +52 m, ICON-EU −70 m.
- **ERA5's own `zero_degree_level` runs high.** With orography added it was 115–160 m above the soundings in
  4 of 5 cases. It averaged +114 m (−5 to +217) above the value interpolated from ERA5's own pressure levels over 13
  profiles. The cause was not established. **Compute H0 from the pressure levels**, and use `deg0l` only as a
  quick first value: it is one 170–250 KB block per hour instead of 35 MB.
- **Wet-bulb zero is the fragile quantity.** Models were 220–460 m off at Jokioinen 2026 and 350–375 m off at
  OUN 18Z, because dry layers aloft are smoothed. Show its reliability as low.
- **CAPE is underestimated by ERA5's own diagnostic.** It gave 2858 J/kg against 4830 J/kg from the OUN
  sounding, and 353 against 1196 at Jokioinen; a parcel on ERA5's levels gives more (3803 and 701). This
  agrees with the known ERA5 low bias for high CAPE (Taszarek et al. 2021, J. Climate **(not verified here)**).
- **Shear and storm motion are good; SRH is fair.** 0–6 km shear was within 2–3 m/s and Bunkers motion within
  3°/1 m/s at OUN 18Z (ERA5 and RAP). SRH 0–1 km was 142 from ERA5 and 48 from RAP against 137 from the
  sounding.
- **Time and space interpolation matter little for H0.** ERA5 H0 changed by 15 m/h (2026), 2–20 m/h (2009)
  and 50 m/h (2013), and by 35–80 m between the case point and stations 60–125 km away. Linear interpolation
  between hourly fields is enough; 6-hourly (GFS analysis) is marginal for CAPE and low-level wind.

### 4.4 Vertical resolution

The test: thin each sounding to ERA5's levels, and to 10 levels (1000/925/850/700/600/500/400/300/250/200),
then recompute. Changes are against the full sounding.

| Quantity | ERA5 levels | 10 levels |
|---|---|---|
| H0 | ≤ 40 m | ≤ 62 m |
| H−10 | ≤ 57 m | ≤ 89 m |
| H−20 | ≤ 87 m | ≤ 223 m |
| Hw0 | ≤ 129 m | ≤ 346 m |
| MUCAPE at OUN 12Z, 4279 J/kg | 3338 | 2223 |
| SRH 0–1 km at OUN 12Z, 292 m²/s² | 271 | 171 |

So 13–14 levels (FMI/ECMWF EDR, Open-Meteo, MEPS THREDDS) are fine for the freezing-level family. CAPE,
SRH and wet-bulb zero need ERA5-like (25 hPa) spacing or model levels: FMI's hybrid collection has 65.

## 5. Architecture

### 5.1 Model (RadarCore, pure)

```swift
/// One environmental profile: a model column, a sounding or a user entry.
public struct EnvironmentProfile: Sendable, Codable {
    public struct Level: Sendable, Codable {        // bottom-up
        public var pressure: Double?               // hPa (nil for height-level providers)
        public var height: Double                  // m MSL (geopotential height)
        public var temperature: Double             // °C
        public var dewPoint: Double?               // °C (from q or RH at load)
        public var wind: WindVector?               // earth-relative (rotate grid-relative RAP/HRRR winds)
    }
    public var levels: [Level]
    public var surface: Level?                     // 2 m / 10 m, at `groundHeight`
    public var groundHeight: Double                // model orography or station height
    public var provenance: EnvironmentProvenance   // provider, model, grid spacing, run and valid time,
                                                   // grid point and distance, time interpolation, level count
    public var providerDiagnostics: [String: Double] // e.g. "deg0l", "cape" as the provider computed them
}

/// Derived values, each with its own reliability (the app's rule).
public struct EnvironmentDiagnostics: Sendable, Codable {
    public struct Value: Sendable, Codable {
        public var value: Double
        public var typicalError: Double            // e.g. ±150 m reanalysis H0, ±350 m Hw0
        public var reliability: Reliability        // higher, moderate, low
        public var method: String                  // "pressure levels (27)", "sounding", "bright band", "user"
        public var caveats: [String]               // "updraughts lift the 0 °C level locally", …
    }
    public var freezingLevel, isotherm10, isotherm20, wetBulbZero: Value?
    public var allZeroCrossings: [Double]          // inversions and warm noses
    public var meanWind06, shear01, shear03, shear06, bunkersRight, bunkersLeft: …
    public var srh01, srh03, sbCAPE, mlCAPE, muCAPE, cin, lcl, lfc, lapse700500, precipitableWater: Value?
}
```

The diagnostics are written once and tested against the soundings collected for this study: 7 soundings, plus
ERA5, RAP and GFS profiles, as JSON fixtures. They feed four existing hooks:

- `FreezingLevel.level(user:estimate:)`, through `FreezingLevel.Estimate(kind:height:confidence:reason:)`,
  which was written for this;
- `VelocityDealiaser.Options.environmentalWind: WindProfile`;
- the storm motion default for storm-relative velocity;
- the MCP `list_cells` freezing level.

### 5.2 Providers and resolver (RadarData)

```swift
public protocol EnvironmentProvider: Sendable {
    var id: String { get }                         // "era5-arco", "open-meteo", "fmi-edr", "fmi-sounding", "ncei-rap"
    var attribution: String { get }
    /// Offline, from static rules: region, era, latency (e.g. ERA5T ends now − 5½ d; re-read from the store's .zattrs).
    func coverage(at: LatLon, time: Date) -> EnvironmentCoverage   // .covered(rank), .notCovered(reason)
    func profile(at: LatLon, time: Date) async throws -> EnvironmentProfile
    /// Optional: the profiles on the provider's grid in a box, for sections and 3-D isotherm surfaces.
    func grid(in box: LatLonBox, time: Date) async throws -> EnvironmentGrid?
}
public protocol SoundingProvider: Sendable {       // separate: observations are never blended into model data
    func soundings(near: LatLon, radiusKm: Double, around: Date, window: TimeInterval) async throws -> [EnvironmentProfile]
}
```

The `EnvironmentSource` resolver does three things:

1. Picks the first provider in a ranked list that covers the point and time.
2. Interpolates linearly in time between the two bracketing analyses. It fetches both and records the interval
   in the provenance.
3. Attaches the nearest sounding (≤ 150 km, ≤ 3 h) as a companion, with the difference shown.

Ranking:

| Situation | Finland / Nordics | Elsewhere in Europe | US |
|---|---|---|---|
| Live (now − 6 h … forecast) | FMI EDR MEPS hybrid/pressure (later MeteoCore) → Open-Meteo forecast | Open-Meteo forecast (ICON-EU / IFS / best match); DMI EDR for the DINI domain | Open-Meteo (HRRR / GFS) |
| Recent (≈ 5½ d … 6 h ago, ERA5T not yet out) | Open-Meteo historical-forecast (IFS 0.25°, ICON-EU, GFS) → MEPS THREDDS (≤ 17 d, optional) | Open-Meteo historical-forecast | Open-Meteo historical-forecast (HRRR from 2018) |
| Past (1940 … 5½ d ago) | **ERA5 ARCO** | **ERA5 ARCO** | NCEI RAP/RUC (2005+) → ERA5 ARCO |
| Companion sounding | FMI EDR (2015+) / WFS (1980+) | IGRA v2 | IGRA v2 (UWyo specials only by hand) |
| No model reachable | radar bright band (QVP, dual-pol only), VAD, user value | same | same |

### 5.3 Caching, offline use, attribution

- **Cache extracted values, not raw data.** One ARCO fetch of a level yields whole 512 KB blocks: about 91
  latitude rows of the globe for that level. Decode them and keep only a region around the event, as float32
  tiles of 1° × 1° per hour and variable, e.g. `~/Library/Caches/RadarView/env/era5/2009/06/28/15/<tile>.bin`.
  A 1° tile × 27 levels × 5 variables is 13.5 KB.
  - Final ERA5 never changes, so it is cached forever. ERA5T is refetched after 3 months.
  - Open-Meteo and EDR results go in `TileChunkCache` with the obs cache's TTL rules.
- **Offline.** Coverage is decided offline, and cached profiles answer offline. Otherwise the result says "no
  environmental data (offline)" and falls back to the bright band or a user value, with that stated. MCP
  results always carry `source` and `reliability`.
- **Attribution strings**, carried in the result, the panel, image captions and MCP `credits`:
  - ERA5: "ERA5 (Hersbach et al. 2020), Copernicus Climate Change Service / ECMWF, CC BY 4.0, via Google
    ARCO-ERA5; contains modified Copernicus Climate Change Service information 2026"
  - Open-Meteo: "Weather data by Open-Meteo.com (CC BY 4.0); model: NOAA GFS / ECMWF IFS / DWD ICON"
  - FMI: "FMI open data (CC BY 4.0)"
  - MET Norway: "MET Norway (CC BY 4.0)"
  - NCEI: "NOAA NCEI / NCEP RAP"
  - IGRA: "NOAA NCEI IGRA v2"
- **Requests.** The same `RadarHTTP.session` (User-Agent `RadarView/0.2.0`, keep-alive). ARCO block fetches
  use about 16–32 in parallel. Treat GCS as public infrastructure: cache, and never prefetch whole days.

### 5.4 What MeteoCore could expose to make the live path trivial

MeteoCore today lists radar volumes, observations, warnings, municipality boundaries and the nowcast, and no
NWP collection (`list_collections`, public metadata only). Adding NWP as EDR would make it the live provider,
and **if it archives what it serves, it becomes the high-resolution case archive** that FMI and MET Norway no
longer keep.

- **Collections**:
  - `nwp-meps-pressure`: 1000–100 hPa every 25 hPa, or the 13 MEPS levels;
  - `nwp-meps-height`: 0–12 km every 250 m, MSL, as `z`;
  - optionally `nwp-meps-hybrid` (65 levels) and `nwp-derived` (2-D).
  - `instances` per run, and a stable `analysis` view: each run's first 1–2 h stitched, the same trick as
    Open-Meteo.
- **Queries**:
  - `position?coords=POINT(lon lat)&z=all&datetime=…` for a profile;
  - `cube?bbox=…&z=…` for 3-D isotherms;
  - `corridor?coords=LINESTRING(…)&corridor-width=…` for vertical sections;
  - `area` for 2-D derived maps.
  - CoverageJSON always, with a `CoverageCollection` even for one point (FMI returns `Coverage` for 2-D and
    `CoverageCollection` for 3-D; handle both, but don't repeat it). Use HTTP 204 for "no data".
- **Parameter names** (CF standard names, with units in `parameters`):
  - `air_temperature` (K or °C, stated), `dew_point_temperature` or `specific_humidity`,
    `geopotential_height` (m), `eastward_wind` and `northward_wind` (**earth-relative**, m/s),
    `air_pressure` on height levels;
  - 2-D: `freezing_level_altitude` (m MSL; say MSL), `wet_bulb_freezing_level_altitude`,
    `isotherm_altitude_m10c`, `isotherm_altitude_m20c`, `cape_most_unstable`, `cape_mixed_layer`, `cin`,
    `lcl_altitude`, `bulk_shear_0_6km_u/v`, `storm_relative_helicity_0_1km/0_3km`, `bunkers_right_u/v`.
- **Provenance in every response**: model, run time, lead time, grid spacing, grid point used.
- **Sanity checks before serving.** FMI's EDR returned `geopheight` = 39 176 m at 600 hPa (about 10× the real
  3 918 m) and `null` dew points at 600 and 400 hPa, at 15Z and 18Z on 2026-12-09. A hydrostatic consistency
  check on z(p) catches this.
- **Archive budget** (estimate): a Finland window of 240 × 320 points at 2.5 km × 37 levels × 5 variables ×
  float16 ≈ 28 MB per hour raw, about 10 MB compressed, so about 90 GB a year hourly. Alternatively keep 3-D
  fields only for days with lightning, and the 2-D derived fields always (a few GB a year).

## 6. Plan, effort and risks

| Phase | Content | Effort |
|---|---|---|
| 1a | RadarCore `EnvironmentProfile`, diagnostics (H0, H−10, H−20, Hw0, all crossings, SB/ML/MU CAPE and CIN, LCL, shear, Bunkers, SRH, mean wind) with reliability; tests against this study's soundings and model profiles | 1.5–2 d |
| 1b | ERA5 ARCO provider: `.zmetadata`, time index (hours since 1900-01-01; `valid_time_stop_era5t` read from `.zattrs`), blosc header and block-range reader, LZ4 via `COMPRESSION_LZ4_RAW`, byte unshuffle, bilinear interpolation, tile cache; the quick `deg0l` path first, full profile second | 2–3 d |
| 1c | Open-Meteo provider (forecast and historical-forecast, model choice by date) | 0.5–1 d |
| 1d | Resolver, panel line ("0 °C 2.80 km MSL · ERA5 13Z · ±150 m · sounding Jokioinen 12Z 2.89 km"), POH precedence (user > model or sounding > bright band, with the bright band as a cross-check), dealiasing first guess, SRV storm motion default, MCP `environment_profile` tool and `source`/`reliability` fields in `list_cells` | 2–3 d |
| 2 | FMI EDR live (hybrid levels) and FMI soundings (EDR and WFS) reusing the obs EDR code; NCEI NCSS RAP/RUC for the US; isotherm lines in sections and 3-D from `grid(in:)` | 4–6 d |
| 3 (optional) | MeteoCore NWP collections and archive; IGRA v2; MEPS THREDDS for the 17-day window; CDS-key providers (CERRA 5.5 km, ECMWF's time-series ARCO) behind a user key in Keychain | as needed |
| never, unless a need appears | GRIB: if HRRR or FMI HIRLAM become necessary, a GRIB2 reader for templates 3.0, 3.30 and 5.0 (+5.3), 4–6 d. JPEG 2000 and CCSDS add 2–3 d and two C dependencies. Vendoring ecCodes is not recommended | — |

Phase 1 is about 6–9 days, and it covers every case in `docs/test-cases.md` end to end.

Risks:

- **ARCO-ERA5 has no service-level agreement.** It is a Google public dataset, already at "v3", and could be
  re-laid out. Mitigations:
  - drive the reader from `.zmetadata` (shapes, chunks, compressor), not from constants;
  - cache everything fetched;
  - keep Open-Meteo, plus GFS analysis through NCEI, as the documented degraded path.
- **ARCO costs about 35–70 MB per point-hour.** A 4-hour case is about 150–250 MB and 1–3 minutes on this link
  (4 MB/s with 64 threads). Mitigations:
  - fetch the event-centre hour first and the rest in the background;
  - use the 170 KB `deg0l`/CAPE blocks for a first number;
  - fetch levels 100–1000 hPa only (27 of 37);
  - fetch only the variables the view needs.
- **Open-Meteo.** The free tier is non-commercial with 10 000 calls a day. Many variables cost more per call.
  A commercial RadarView needs a plan, or a self-hosted Open-Meteo **(open source, AGPL-3.0, not verified)**.
- **Archives shrink without notice.** On 2026-12-09:
  - MET Norway's MEPS archive held 17 days;
  - NORA3's catalog was empty;
  - DWD had replaced its open-data tree.
  Do not build on them; MeteoCore archiving is the robust answer for high-resolution Nordic data.
- **Representativeness.** Reanalysis H0 is an environmental value. Updraughts lift the 0 °C level locally, and
  melting and evaporation lower it below stratiform rain. Profiles launched into storms (OUN 00Z) are
  contaminated. Show these caveats, and show the bright band alongside when both exist.
- **Grid-relative winds.** RAP and HRRR (Lambert grids) must be rotated to earth-relative before use. At Moore
  the rotation is only ~1°; near the domain edges it reaches tens of degrees.

## 7. Evidence per option

### 7.1 FMI open data: what it has for past dates (the claim checked)

The claim holds for model fields. FMI open data has no model analyses or old runs; soundings and one retired
model are the exceptions.

- **WFS model stored queries** (`fmi::forecast::meps|harmonie::pressure|hybrid|surface::point|grid`,
  `ecmwf::forecast::pressure::grid`): only the latest run.
  - `fmi::forecast::meps::pressure::point::simple` at 61.365, 23.41 returned values for 2026-12-09T09Z and
    12Z.
  - It returned `NaN` for 06Z the same day, for 2026-12-08, 12-05, 12-01, 11-20 and 2026-08-16.
  - The grid query for 2026-08-16 returned `numberMatched="0"`.
- **EDR model collections** (`https://opendata.fmi.fi/edr/collections`):
  - `harmonie_scandinavia_pressure`, `_hybrid` and `_surface`: 2026-12-09T09Z → 12-12T03Z. `instances` listed
    only the 06Z and 09Z runs.
  - `ecmwf` and `ecmwf_painepinta`: from 2026-12-09T00–03Z.
  - `pal_skandinavia` (edited forecast, surface): from 2026-12-04.
  - Pressure levels: MEPS 1000–250 hPa (9 levels), ECMWF 1000–50 hPa (9). Hybrid: 65 levels with `geomheight`.
    Surface: `freezinglevel`, `cape`, `lapserate`, `tropopause_altitude` and more.
- **S3 model archive** (`fmi-opendata-rcrhirlam-pressure-grib` and `-surface-grib`, eu-west-1):
  - HIRLAM ("hirlam74") forecasts 2017-04-07 → 2022-11, one GRIB2 file per variable per run, 3.1–4.2 GB.
  - Messages are whole-domain (5294 × 947 regular lat-lon), simple packing, 6.9 MB each; fetching one took
    24.6 s. No index files are published.
  - It covers the 2021 cases. Simple packing would allow a byte-exact range read of one grid point (bit offset
    = index × bits per value) after walking the message headers. That is noted, not built.
  - Buckets named like `fmi-opendata-harmonie-…` or `…-meps-…` do not exist (404).
- **Soundings.**
  - EDR collection `sounding` serves Jokioinen (101104) and Sodankylä. Data was returned for 2015-06-01,
    2016, 2019, 2021-06-22 and 2026-08-16 (91 levels at Jokioinen 12Z), and HTTP 204 for 2009, 2013 and
    2014. Its advertised extent starts 2021-11-04, but it serves older data.
  - WFS `fmi::observations::weather::sounding::multipointcoverage` returned both stations for 1980-06-01,
    1995-06-01, 2002-07-05 and 2009-06-28 12Z (108 levels at Jokioinen).
  - Jyväskylä is not served; it closed in 2016 (it is in IGRA).
- **MeteoCore** (the user's server). Its URL is not in the repo. Public metadata (`list_collections`) shows
  radar volumes (FI, DK, EE, NL, HR), observations, SYNOP, warnings and the nowcast, and no NWP. So it cannot
  help past cases until it archives (§5.4).

### 7.2 Open-Meteo

- **Archive API.** `archive-api.open-meteo.com/v1/archive` with `models=era5`, `era5_seamless`, `ecmwf_ifs`,
  `ecmwf_ifs_analysis_long_window`, `era5_ensemble` or `cerra` returned `null`, with unit `undefined`, for
  `temperature_850hPa`, `geopotential_height_850hPa` and `freezing_level_height`, on 2026-08-16, 2021-06-22
  and 2017-06-15. Only `ecmwf_ifs` gave `cape`. **ERA5 pressure levels are not in Open-Meteo.**
- **Historical-forecast API.** `historical-forecast-api.open-meteo.com/v1/forecast` returned profiles for
  2026-08-16 13Z from `ecmwf_ifs025`, `gfs_seamless` and `icon_eu`, and `freezing_level_height` from GFS
  (2880 m), ICON-EU (2820 m) and DMI HARMONIE (2900 m). Coverage by date:
  - 2021-06-22, 2021-03-25 and 2022: GFS only (850 hPa T, freezing level, CAPE).
  - 2023-06-15: ICON-EU freezing level, but no 850 hPa T.
  - From 2024-03: IFS 0.25° and ICON-EU pressure levels.
  - The documentation lists GFS pressure variables from 2021-03-23, IFS 0.25° from 2024-02-03, HRRR from
    2018-01-01 and ICON from 2022-11-24.
  - Pressure levels offered: 1000, 975, 950, 925, 900, 850, 800, 700, 600, 500, 400, 300, 250, 200, 150, 100,
    70, 50, 30 hPa. Variables: T, RH, dew point, cloud, wind, geopotential height.
  - `metno_nordic` has no pressure levels; `icon_d2` gave "No data is available for this location" at 61 N.
- **Latency**: 0.2–0.9 s for a few variables, 2.8–7.6 s for 74 variables × 24 h (14 KB).
- **Terms**: CC BY 4.0; free tier non-commercial only, 600 calls/min, 5 000/h, 10 000/day, 300 000/month;
  paid plans for commercial use.

### 7.3 ERA5 routes

- **ARCO-ERA5** at `https://storage.googleapis.com/gcp-public-data-arco-era5/ar/full_37-1h-0p25deg-chunk-1.zarr-v3`:
  - `.zmetadata` is 133 KB with 277 arrays, including `zero_degree_level` (long name "0 degrees C isothermal
    level (atm)", m), CAPE, CIN, K index, total totals, and T, z, q, u, v, w on 37 levels.
  - `.zattrs`: `valid_time_start` 1940-01-01, `valid_time_stop` 2026-08-31, `valid_time_stop_era5t`
    2026-12-03, `last_updated` 2026-12-09 08:35. The time axis is hours since 1900-01-01 (shape 1 323 648),
    checked by decoding the time chunk.
  - Chunks are (1, 37, 721, 1440) float32, blosc lz4 clevel 5, byte shuffle. They are 70–85 MB compressed,
    with 512 KB blocks (294 per chunk); one level is 7.9 blocks.
  - Chunk last-modified times show the latency: 2026-08-16T13Z was written 2026-08-22; 2026-12-03T23Z was
    written 2026-12-09.
  - **Block-range reading.** Read the blosc header (16 bytes plus 4 bytes per block), then range-GET only the
    blocks that contain the needed (level, row, column) items. Measured costs:
    - one point, 37 levels × 5 variables + 11 single-level fields: 213–218 requests, 53–73 MB, 35–46 s
      (Python, 16 threads);
    - 27 levels × 5 variables with 64 threads: 140 blocks, 50 MB, 12.7 s (4 MB/s);
    - nearby points afterwards: 1–11 requests;
    - block counts per variable (100–1000 hPa): point 28 blocks (6.7 MB), 300 km box 30 (7.2 MB), 1000 km
      box 37 (8.8 MB).
  - Apple's `compression_decode_buffer(…, COMPRESSION_LZ4_RAW)` decoded a real block's four LZ4 streams; after
    byte unshuffle the values equal libblosc's (214.33023, 214.34195, 216.68668, 238.87878). No dependency is
    needed.
  - Other stores in the bucket: `model-level-1h-0p25deg.zarr-v1` (137 levels, chunks (1, 18, 721, 1440)),
    `co/` (native reduced Gaussian), and older 6-hourly copies. None is more point-friendly.
- **NSF NCAR ERA5 on AWS** (`nsf-ncar-era5`, us-west-2): NetCDF-4 per variable per day,
  `e5.oper.an.pl/200906/…128_130_t.ll025sc.2009062800_2009062823.nc` = 1.27 GB. `h5dump -pH` on the first
  4 MB shows `T` chunked (1, 37, 721, 1440), shuffle + deflate level 1. That is about 53 MB per variable-hour
  that cannot be partially decoded. Coverage runs to 2026-09.
- **CDS API.** A free account, an API key and per-dataset licence acceptance are required. It is queue-based
  and unsuitable for interactive use **(queue times not verified)**.
  - ECMWF's own ARCO Zarr stores (`arco.datastores.ecmwf.int/…/reanalysis_era5_pressure_levels/pl/geoChunked.zarr`,
    6-hourly, 13 levels, chunked for time series) answered **401** without a key.
  - Earth Data Hub (DestinE) needs a personal access token.
- **Planetary Computer** `era5-pds`: surface variables only.
- **Licence**: since 2025-07-02 Copernicus products are CC BY 4.0. Credit ECMWF/C3S; when values are derived,
  add "contains modified Copernicus Climate Change Service information".

### 7.4 Regional reanalyses and high-resolution archives

- **CERRA** (5.5 km Europe; pressure, height and model levels; 3-hourly analyses): CDS only, key needed. The
  CDS page says "1984 to present"; C3S says production resumed in May 2024, about 3.5 months behind real time
  **(not verified live)**. It is the best upgrade for Europe if a key becomes acceptable.
- **CARRA** (2.5 km Arctic): CDS only; its domains do not cover southern and central Finland **(not
  verified)**.
- **MEPS archive on THREDDS** (`thredds.met.no/thredds/catalog/meps25epsarchive/`): only 2026-11-23 →
  2026-12-09 on the check date. `…/2021/06/22/meps_det_2_5km_20210622T12Z.nc` gave 404. MET Norway's status
  page announced a cleaning regime from 2024-12-10 and "short archives" during storage work in 2025.
  - What remains works well over OPeNDAP:
    - point profile, 13 levels × 5 variables: 4.1 KB `.ascii` in 0.85 s, 2.1 KB `.dods` in 2.6 s;
    - 120 × 120 × 13 × 5 box: 3.75 MB in 3.8 s;
    - but `.dds` metadata took 10–40 s.
  - Surface files carry `altitude_of_0_degree_isotherm`, CAPE, CIN, LCL, LFC, LNB, `hail_diagnostic` and
    `lightning_index`.
- **NORA3**: `projects/nora3.xml` holds an empty dataset; old OPeNDAP paths are 404.
- **US**:
  - **RAP and RUC at NCEI THREDDS**: `model-rap130anl` 2012-05 → 2026-11-28 (about 11 days behind);
    `model-rap130anl-old` lists months 2005-01 → 2020-05 (contents before 2012 not checked);
    `model-ruc252anl` 20 km from 2005 (GRIB1, a 2005-01-05 file checked). The 2013-05-20 20Z analysis is
    a 12.7 MB GRIB2.
    - NCSS point CSV (`/thredds/ncss/grid/model-rap130anl-old/201305/20130520/rap_130_20130520_2000_000.grb2?var=Temperature_isobaric,…&latitude=35.33&longitude=-97.5&accept=csv`):
      37 levels in 5 KB, 3.7–6.1 s. 2-D fields in 1 KB, 0.75–1.5 s: `Geopotential_height_zeroDegC_isotherm`
      4260 gpm, CAPE 5140 J/kg, SRH, storm motion.
  - **GFS 0.5° analyses** (`model-gfs-g4-anl-files-old` from 2004-03, `model-gfs-g4-anl-files` 2010-08 →
    2026-11): 26 levels, 6-hourly, global. NCSS point 2.6 KB in 5–14 s; covers Finland 2009 (H0 2895 m at 12Z).
  - **HRRR** (`noaa-hrrr-bdp-pds`): first day 2014-07-30. `wrfprsf00` is 394 MB with 708 messages and 40
    pressure levels; `HGT:0C isotherm` is 1.94 MB, `TMP:500 mb` 566 KB, by `.idx` byte range in about 1 s.
  - **hrrrzarr** (Utah): 150 × 150 chunks, blosc-lz4, so the same Zarr reader would apply.
  - **NARR** (32 km, 1979+): the NCEI THREDDS path returned 404 and it was not pursued **(not verified)**.
  - **NOMADS** (live, GRIB filter): not checked.
- **ECMWF open data**: `data.ecmwf.int/forecasts/YYYYMMDD/HHz/ifs/0p25/oper/` holds a few days; AWS
  `ecmwf-forecasts` (eu-central-1) has every day from 2023-01-18 (2026-08-16 12Z present). The JSON `.index`
  gives byte offsets. A step-0 file has 194 fields on 13 pressure levels: t, q, r, u, v, w, gh, vo, d, plus
  `mucape`, and no `deg0l`. One field is about 260 KB (`t` 850 hPa: 259 084 B in 0.34 s).
- **DWD ICON** open data has moved to `opendata.dwd.de/weather/nwp/v1/m/<model>/p/<PARAM>/r/<run>/s/<step>.grib2`
  (the old `weather/nwp/icon-eu/grib/…` paths return 404).
  - Runs from the last ~24 h are present.
  - `HZEROCL` for ICON-EU (919 KB) and ICON-D2 (775 KB) uses grid template **3.101 (unstructured)** and
    packing **5.42 (CCSDS)**, so it needs DWD's grid coordinate files.
  - DWD is developing an EDR API (EMS 2026 abstract) **(not verified as a public endpoint)**.

### 7.5 Observed soundings

- **Near the Finnish radars** (IGRA station list):
  - Jokioinen 02963 (60.81 N 23.50 E, 1957–2026): about 60 km from Tottijärvi; the nearest station to the
    Kankaanpää, Vihti and Korpo radars.
  - Jyväskylä 02935 (62.40 N 25.67 E, 1957–2016): Petäjävesi radar; Kuopio in 2009.
  - Sodankylä 02836 (1920–2026): Luosto and Utajärvi.
  - Luleå 02185 and Sundsvall 02365 (Sweden), St Petersburg 26063/26075 and Petrozavodsk 22820 (Russia).
  - Oulu has none; the 2021 Utajärvi cases use Sodankylä (~250 km) or Luleå.
- **IGRA v2.** Per-station archive zips are 31 MB (Jyväskylä), 49 MB (Jokioinen) and 82 MB (OUN); downloads
  took 56–175 s. The current-year file is 1.3 MB (Jokioinen, updated 2026-12-04). Notes:
  - Jyväskylä on 2009-06-28 has only the 18Z (17:30 launch) sounding.
  - OUN 2013-05-20 has 12Z and 00Z, but not the 18Z special.
  - Significant levels have no height; the script integrated them hypsometrically.
- **University of Wyoming.** The first request returned the OUN 18Z special (116 levels, 11.5 s). The next four
  got `503 Too Busy`. Not suitable for automation.
- **Aircraft (AMDAR) and E-PROFILE**: not checked. AMDAR is generally not open data, and MADIS needs
  registration **(not verified)**. FMI EDR has a `mast` collection (tower data, the last 24 h advertised).

### 7.6 The EDR landscape

| Endpoint | What | History |
|---|---|---|
| FMI `opendata.fmi.fi/edr` | MEPS (pressure, hybrid, surface), ECMWF, observations, `sounding` | models: current runs only; observations and soundings: archive |
| DMI `opendataapi.dmi.dk/v1/forecastedr` | HARMONIE DINI/IG `_sf`, `_pl`, EPS, wave, storm surge (no key) | current runs (from 2026-12-08T15Z) |
| NWS MDL `data-api.mdl.nws.noaa.gov/EDR-API` | GFS runs (per OGC deployments list) | timed out after 30 s |
| UK Met Office, ECMWF Polytope, DestinE, KNMI | various | keys or accounts |
| MeteoGate | radar and observations EDR (used by the app) | no model collections seen |

The EDR client should handle:

- `Coverage` vs `CoverageCollection`;
- `null` values;
- `z` given as pressure or as model-level number;
- HTTP 204;
- an unknown `parameter-name` failing the whole request (known from `SurfaceObsFMI`);
- implausible values (the FMI 600 hPa height).

### 7.7 Formats

**GRIB templates actually found:**

| Archive | Edition | Grid | Packing |
|---|---|---|---|
| HRRR (AWS) | 2 | 3.30 Lambert | 5.3 complex + spatial differencing |
| RAP 13 km 2013 (NCEI) | 2 | 3.30 | **5.40 JPEG 2000** |
| GFS 0.5° analysis 2009 (NCEI) | 2 | 3.0 | **5.40 JPEG 2000** |
| RUC 20 km 2005 (NCEI) | **1** | Lambert | simple |
| ECMWF open data | 2 | 3.0 | **5.42 CCSDS** |
| DWD ICON-EU / ICON-D2 (new tree) | 2 | **3.101 unstructured** | **5.42 CCSDS** |
| FMI HIRLAM archive | 2 | 3.0 | 5.0 simple |
| ERA5 from CDS, MEPS GRIB from FMI WFS | — | — | not checked (key; download flow) |

What each GRIB route would take:

- **ecCodes**: Apache-2.0, C with a CMake build, a definitions tree and its own JPEG 2000 and CCSDS
  dependencies. It would have to be a Homebrew system library like HDF5, or a large vendored build.
- **A minimal own decoder**: sections 0–7, templates 3.0, 3.1, 3.30 and 5.0, 5.3. Roughly 800–1200 lines of
  Swift. JPEG 2000 needs OpenJPEG (BSD-2); ImageIO's JPEG 2000 support was not tested on GRIB's 16-bit
  codestreams. CCSDS needs libaec (BSD-2). GRIB1 would be a second decoder.
- **`.idx` byte ranges** reduce downloads to whole messages, never to points. The exception is simple packing
  (5.0), where a point's bits can be range-read.

**NetCDF-4 through the existing libhdf5.**

- What works: a NetCDF-4 file is HDF5. Variables are datasets; `scale_factor`, `add_offset`, `_FillValue`
  and `units` are ordinary attributes; dimensions are dimension-scale datasets linked via `DIMENSION_LIST`;
  deflate and shuffle are built in.
- What breaks:
  - NetCDF-3 classic files (not HDF5);
  - compression plugins (zstd, blosc) without the plugin libraries;
  - remote access: the Homebrew HDF5 2.1.1 build has the read-only S3 driver off ("(Read-Only) S3 VFD: OFF"),
    so files must be downloaded whole;
  - CF grid mappings and coordinates must be interpreted by hand.
- Useful only for subset files a server produced (NCSS NetCDF, CDS downloads), not for the recommended path.

**Zarr v2.** A minimal reader needs:

- JSON metadata;
- C-order chunk indexing;
- blosc framing (header, block offsets; LZ4 via `COMPRESSION_LZ4_RAW`, zlib via `COMPRESSION_ZLIB`);
- byte unshuffle.

zstd-compressed stores would need libzstd; Apple's framework has no zstd. ARCO-ERA5 and hrrrzarr both use
blosc-lz4.

**OPeNDAP DAP2.** `.ascii` and `.dods` (DDS text, then XDR big-endian arrays) with index-range constraints.
About 150 lines and no dependency. It suits THREDDS archives (MEPS, NCEI). NCEI's NCSS point CSV is even
simpler.

### 7.8 Derivations and accuracy

- **Freezing level and isotherms.** Interpolate linearly in height between levels and report every crossing
  (inversions, warm noses). Exclude pressure levels below the model surface: ERA5 extrapolates them.
- **POH sensitivity.** 0.133 per km, so ±100 m is ±1.3 percentage points. Reanalysis H0 is adequate for POH
  and MESH-type hail sizes; echo-top quantisation dominates.
- **Wet-bulb zero.** Psychrometric bisection on T, Td and p. Model error is 200–460 m here: low reliability.
- **Wind.**
  - The 0–6 km mean wind, shear, Bunkers (7.5 m/s deviation, 0–0.5 km and 5.5–6 km layers) and SRH come from
    linear interpolation of u and v to 100 m steps above ground.
  - ERA5 against soundings: RMS vector difference 2.0–3.3 m/s at 925–300 hPa in undisturbed air, 9.3 m/s in
    the storm wake.
  - That is adequate as a weak regional anchor for dealiasing (the dealiaser already gives the environmental
    wind 0.2 vote weight), not as a gate-level first guess at fikan's Nyquist of 7.6 m/s.
- **CAPE.** Reanalysis CAPE is biased low in high-CAPE cases: show it as "moderate/low reliability, likely an
  underestimate". Compute parcel CAPE on the profile, and report the provider's own value beside it.
- **Time.** Interpolate linearly between the bracketing analyses (ERA5 hourly) and state the interval.
- **Reliability seeds** from this study: H0 ±150 m (reanalysis), ±100 m (high-resolution model at short lead,
  or a sounding within 150 km and 3 h), H−20 ±150 m, Hw0 ±400 m, CAPE ±50 % (low-biased), shear ±3 m/s,
  SRH ±50 %. "Near convection" (a radar cell within 30 km at the time) downgrades one step.

### 7.9 Fallbacks without model data

- **Radar bright band** (`FreezingLevel.estimate`, QVP RHOHV dip). It needs dual-pol and widespread stratiform
  precipitation. It fails for:
  - 2009-era FMI volumes, which are single-pol (fikuo 2009-06-28 has TH, DBZH, VRADH and WRADH only);
  - convection without a stratiform region;
  - snow to the ground (it then reports `belowProfile`).
  It is also biased low next to melting-cooled rain. It stays a cross-check.
- **VAD** (`VADProfiler`, `local_wind_profile`). It needs echo or clear-air scatterers on high-Nyquist sweeps.
  It is blind above the echo tops and in dry air, and inside convection it measures the storm's own
  circulation.
- **User values.** The freezing level exists (`--analysis freezing-level=`, ⌥⇧Z, MCP `freezing_level_km`).
  A user wind profile exists only as `Options.environmentalWind`, with no UI. User values stay highest
  precedence.

## 8. Not verified, and open questions

- Not verified:
  - CDS queue times;
  - CERRA's current end date;
  - CARRA's domains;
  - NARR availability;
  - NOMADS;
  - AMDAR and E-PROFILE;
  - Open-Meteo's self-hosting licence;
  - the GRIB edition of ERA5 from the CDS;
  - ImageIO's JPEG 2000 on GRIB codestreams;
  - the NWS MDL EDR (it timed out).
- Why ERA5's `zero_degree_level` runs about 115 m above its pressure-level interpolation is unexplained.
  Simply avoid it for final values.
- ARCO latency was measured on one day (ERA5T 5.4 days behind) and the dataset is "v3"; re-read `.zattrs` at
  run time.
- Only five sounding comparisons. They are enough to rule out gross errors, not to set error bars. Phase 1a
  should add more Jokioinen and Sodankylä days (FMI WFS back to 1980) as tests.

## 9. Sources

- ARCO-ERA5: `https://storage.googleapis.com/gcp-public-data-arco-era5/ar/full_37-1h-0p25deg-chunk-1.zarr-v3/.zmetadata`
- NCAR ERA5: `https://nsf-ncar-era5.s3.us-west-2.amazonaws.com/` (listing)
- [ECMWF ARCO ERA5 pressure levels PUG](https://confluence.ecmwf.int/spaces/CKB/pages/639215289/ERA5+Analysis+Ready+Cloud+Optimised+ARCO+data+on+pressure+levels+from+1940+to+present+Product+User+Guide+PUG)
- [CC BY licence for Copernicus products from 2025-07-02](https://forum.ecmwf.int/t/cc-by-licence-to-replace-licence-to-use-copernicus-products-on-02-july-2025/13464)
- [ECMWF attribution guidance](https://confluence.ecmwf.int/spaces/DAC/pages/576396026/How+can+I+attribute+and+cite+ECMWF+data)
- [CERRA pressure levels (CDS)](https://cds.climate.copernicus.eu/datasets/reanalysis-cerra-pressure-levels)
- [C3S CERRA page](https://climate.copernicus.eu/copernicus-regional-reanalysis-europe-cerra)
- [Open-Meteo historical forecast API docs](https://open-meteo.com/en/docs/historical-forecast-api)
- [Open-Meteo terms](https://open-meteo.com/en/terms)
- FMI: `https://opendata.fmi.fi/wfs?…request=describeStoredQueries`, `https://opendata.fmi.fi/edr/collections`,
  `https://fmi-opendata-rcrhirlam-pressure-grib.s3.eu-west-1.amazonaws.com/`
- MET Norway: `https://thredds.met.no/thredds/catalog/meps25epsarchive/catalog.xml`,
  [archive cleaning notice](https://status.met.no/incidents/r6tmn4dvf5t4),
  [New MEPS Archive 2023](https://github.com/metno/NWPdocs/wiki/New-MEPS-Archive-2023)
- [DMI Forecast EDR API](https://www.dmi.dk/friedata/dokumentation/forecast-data-edr-api)
- [OGC EDR deployments list](https://github.com/opengeospatial/ogcapi-environmental-data-retrieval/blob/master/deployments.md)
- [DWD EDR development (EMS 2026 abstract)](https://meetingorganizer.copernicus.org/EMS2026/EMS2026-637.html)
- NCEI THREDDS: `https://www.ncei.noaa.gov/thredds/catalog/model-rap130anl-old/catalog.html` (and `model-rap130anl`,
  `model-ruc252anl`, `model-gfs-g4-anl-files-old`); IGRA v2:
  `https://www.ncei.noaa.gov/data/integrated-global-radiosonde-archive/`
- HRRR: `https://noaa-hrrr-bdp-pds.s3.amazonaws.com/`; hrrrzarr: `https://hrrrzarr.s3.amazonaws.com/`
- ECMWF open data: `https://data.ecmwf.int/forecasts/`, `https://ecmwf-forecasts.s3.eu-central-1.amazonaws.com/`
- DWD: `https://opendata.dwd.de/weather/nwp/v1/m/`
- University of Wyoming: `https://weather.uwyo.edu/wsgi/sounding`
