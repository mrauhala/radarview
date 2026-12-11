# Image commands

Every image in this manual was rendered offscreen with `RadarView --render-png`. No image is a screenshot of the
window, and none was edited afterwards. This file lists the exact command for each.

- Run the commands from the repository root with a release build of RadarView
  (`swift build -c release --product RadarView`). Replace `RadarView` with the path to your binary.
- The images were made with builds from 9 and 10 December 2026. The commands marked "build of 10 December" in the
  table were run, or re-run, with the build of 10 December 2026, together with the panel images they write (32
  images); the other 25 images come from 9 December. `03-compare-sweeps` (with `03-compare-probe.png`) and
  `03-hodograph` come from the build of 11 December 2026. A current build gives the current labels.
- `Fixtures/…` paths are the repository's test data. Paths under `~/Library/Caches/RadarView/volumes/` are
  public FMI data that RadarView downloads when the event is opened once (**File ▸ Open Event…**, or
  `RadarView --fetch fmi fikan 202608161245 202608161530 DIR` to download into a directory of your choice).
- `02-open-event-oulu` downloads its data itself (`--open-event`). `08-stations` fetches FMI's station
  observations for the loaded volume's area and time (anonymous, under 1 MB) and keeps them in
  `~/Library/Caches/RadarView/obs/fmi/`.
- `06-isotherms-section` fetches the environment (`--environment`): ERA5 for 28 June 2009 14 and 15 UTC from
  Google's public ARCO-ERA5 store (about 55 MB and 25 s per hour, anonymous) and the Jyvaskyla Airport sounding
  from IGRA v2, both kept in `~/Library/Caches/RadarView/environment/` and read from there afterwards.
  `06-poh-reliability` fetches the same hours; `06-mesh` and `03-hodograph` fetch ERA5 for 20 May 2013 20 and 21
  UTC.
- Five panel images come from options of another command, not from a command of their own:
  `03-compare-probe.png` (from `03-compare-sweeps`), `06-dealias-panel.png` (from `06-vconf`), `06-cell-panel.png`
  (from `06-cells`),
  `06-environment-panel.png` (from `06-isotherms-section`) and `11c-ahti-cell-panel.png` (from `11c-ahti-cells`).
- Two maps come from `--hail-maps DIR`, which writes several maps named after the radar and the volume time:
  `06-poh-reliability.png` is `DIR/fikuo_200906281455_poh.png` and `06-mesh.png` is
  `DIR/ktlx_201305202008_mesh.png`, each copied unchanged. The main view of those commands, `hail-main.png`, and
  the other maps are by-products and are not used.
- `--analysis dim` turns on low-confidence dimming (**⌥⇧V** in the window) for `03-loupe-confidence`,
  `05-3d-dim` and `06-dim-section`.

| Image | Notes |
|---|---|
| [01-first-ppi](#01-first-ppi) |  |
| [01-first-velocity](#01-first-velocity) | build of 10 December |
| [02-open-event-oulu](#02-open-event-oulu) |  |
| [03-compare-sweeps](#03-compare-sweeps) | build of 11 December; also writes `03-compare-probe.png` (`--probe-panel`) |
| [03-hodograph](#03-hodograph) | build of 11 December; fetches the environment (`--environment`) |
| [03-interrogation](#03-interrogation) |  |
| [03-loupe](#03-loupe) |  |
| [03-loupe-confidence](#03-loupe-confidence) | build of 10 December; `--analysis dim` |
| [03-mpr](#03-mpr) |  |
| [03-ppi-section](#03-ppi-section) |  |
| [03-section-interpolated](#03-section-interpolated) |  |
| [04-conventional](#04-conventional) | build of 10 December |
| [04-dualpol](#04-dualpol) | build of 10 December |
| [04-quality-control](#04-quality-control) |  |
| [04-raw-vs-dealiased](#04-raw-vs-dealiased) | build of 10 December |
| [05-3d-clip](#05-3d-clip) | build of 10 December |
| [05-3d-cores](#05-3d-cores) | build of 10 December |
| [05-3d-dim](#05-3d-dim) | build of 10 December; `--analysis dim` |
| [05-3d-mip](#05-3d-mip) | build of 10 December |
| [05-3d-quad](#05-3d-quad) |  |
| [05-3d-shell](#05-3d-shell) | build of 10 December |
| [05-3d-zdr-columns](#05-3d-zdr-columns) | build of 10 December |
| [05-3d-zdr-fusion](#05-3d-zdr-fusion) | build of 10 December |
| [06-ashr](#06-ashr) |  |
| [06-caliper](#06-caliper) | build of 10 December |
| [06-cells](#06-cells) | build of 10 December; also writes `06-cell-panel.png` (`--cell-panel`) |
| [06-dim-section](#06-dim-section) | build of 10 December; `--analysis dim` |
| [06-echotop](#06-echotop) |  |
| [06-isotherms-section](#06-isotherms-section) | build of 10 December; also writes `06-environment-panel.png` (`--environment-panel`); fetches the environment (`--environment`) |
| [06-mesh](#06-mesh) | build of 10 December; a map from `--hail-maps`, copied; fetches the environment (`--environment`) |
| [06-poh-reliability](#06-poh-reliability) | build of 10 December; a map from `--hail-maps`, copied; fetches the environment (`--environment`) |
| [06-qvp-panel](#06-qvp-panel) | the main view, `main-view.png`, is a by-product and is not used |
| [06-srv](#06-srv) | build of 10 December |
| [06-vad-panel](#06-vad-panel) | the main view, `main-view.png`, is a by-product and is not used |
| [06-vconf](#06-vconf) | build of 10 December; also writes `06-dealias-panel.png` (`--dealias-panel`) |
| [06-vfold](#06-vfold) | build of 10 December |
| [06-vil](#06-vil) |  |
| [07-diag-beam](#07-diag-beam) |  |
| [07-diag-source](#07-diag-source) |  |
| [07-dual-doppler](#07-dual-doppler) |  |
| [07-multi-radar](#07-multi-radar) |  |
| [08-lightning](#08-lightning) |  |
| [08-stations](#08-stations) | build of 11 December; fetches FMI station observations |
| [11a-composite-difference](#11a-composite-difference) |  |
| [11a-velocity-section](#11a-velocity-section) | build of 10 December |
| [11b-convergent-caliper](#11b-convergent-caliper) | build of 10 December |
| [11b-core-aloft](#11b-core-aloft) |  |
| [11c-ahti-caliper](#11c-ahti-caliper) | build of 10 December |
| [11c-ahti-cells](#11c-ahti-cells) | build of 10 December; also writes `11c-ahti-cell-panel.png` (`--cell-panel`) |
| [11d-convergence-caliper](#11d-convergence-caliper) | build of 10 December |
| [11d-section-1315](#11d-section-1315) |  |
| [11d-section-1325](#11d-section-1325) |  |
| [11d-velocity-observer](#11d-velocity-observer) | build of 10 December |
| [11e-ktlx-hook](#11e-ktlx-hook) |  |
| [11e-ktlx-range-folding](#11e-ktlx-range-folding) |  |

## 01-first-ppi

```sh
RadarView --render-png docs/manual/img/01-first-ppi.png --size 1600x1100 \
  Fixtures/fmi-convective/202106221400_fiuta_PVOL.h5
```

## 01-first-velocity

```sh
RadarView --render-png docs/manual/img/01-first-velocity.png --size 1600x1100 --quantity VRADDH --zoom 260 \
  --centre 64.75,26.9 Fixtures/fmi-convective/202106221400_fiuta_PVOL.h5
```

## 02-open-event-oulu

```sh
RadarView --render-png docs/manual/img/02-open-event-oulu.png --size 1600x1100 --open-event \
  fmi,Oulu,2021-06-21T11:30Z,11:50
```

## 03-compare-sweeps

Also writes `03-compare-probe.png` (`--probe-panel`).

```sh
RadarView --render-png docs/manual/img/03-compare-sweeps.png --size 1600x800 --quantity VRADDH --compare-sweeps 1 \
  --zoom 25 --centre 35.32,-97.55 --cursor 35.3183,-97.5645 --probe-panel docs/manual/img/03-compare-probe.png \
  Fixtures/nexrad/KTLX20130520_200356_V06.gz Fixtures/nexrad/KTLX20130520_200811_V06.gz
```

## 03-hodograph

`--environment` reads ERA5 for 20 May 2013 20 and 21 UTC (fetched once, as for `06-mesh`).

```sh
RadarView --render-png docs/manual/img/03-hodograph.png --size 1600x900 --layout 5 --focus 2 --plan hodograph \
  --zoom 120 --environment Fixtures/nexrad/KTLX20130520_200356_V06.gz Fixtures/nexrad/KTLX20130520_200811_V06.gz
```

## 03-interrogation

```sh
RadarView --render-png docs/manual/img/03-interrogation.png --size 1440x990 --scale 1.125 --layout 4 --zoom \
  150 --centre 64.80,27.0 --section 64.80,26.75:64.74,28.05 --section-top 12 --cappi 2 \
  Fixtures/fmi-convective/202106221400_fiuta_PVOL.h5
```

## 03-loupe

```sh
RadarView --render-png docs/manual/img/03-loupe.png --size 1400x1000 --zoom 30 --centre 64.80,27.30 --cursor \
  64.80,27.30 --loupe Fixtures/fmi-convective/202106221400_fiuta_PVOL.h5
```

## 03-loupe-confidence

```sh
RadarView --render-png docs/manual/img/03-loupe-confidence.png --size 1400x1000 --quantity VRADDH --zoom 12 \
  --centre 35.3126,-97.5726 --cursor 35.3126,-97.5726 --loupe --analysis dim \
  Fixtures/nexrad/KTLX20130520_200356_V06.gz Fixtures/nexrad/KTLX20130520_200811_V06.gz
```

## 03-mpr

```sh
RadarView --render-png docs/manual/img/03-mpr.png --size 1600x1100 --scale 1.25 --layout 6 --zoom 120 --centre \
  64.80,27.1 --cursor 64.80,27.30 --cappi 2 Fixtures/fmi-convective/202106221400_fiuta_PVOL.h5
```

## 03-ppi-section

```sh
RadarView --render-png docs/manual/img/03-ppi-section.png --size 1600x1000 --scale 1.25 --layout 5 --zoom 150 \
  --centre 64.80,27.0 --section-azimuth 85,110 --section-top 12 \
  Fixtures/fmi-convective/202106221400_fiuta_PVOL.h5
```

## 03-section-interpolated

```sh
RadarView --render-png docs/manual/img/03-section-interpolated.png --size 1600x1000 --scale 1.25 --layout 5 \
  --zoom 150 --centre 64.80,27.0 --section-azimuth 85,110 --section-top 12 --mode interpolated \
  Fixtures/fmi-convective/202106221400_fiuta_PVOL.h5
```

## 04-conventional

```sh
RadarView --render-png docs/manual/img/04-conventional.png --size 1600x1100 --scale 1.25 --layout 2 \
  --conventional --zoom 45 --centre 64.95,25.42 Fixtures/fmi-ahti-2021/202106211135_fiuta_PVOL.h5 \
  Fixtures/fmi-ahti-2021/202106211140_fiuta_PVOL.h5
```

## 04-dualpol

```sh
RadarView --render-png docs/manual/img/04-dualpol.png --size 1600x1100 --scale 1.25 --layout 2 --zoom 45 \
  --centre 64.95,25.42 Fixtures/fmi-ahti-2021/202106211135_fiuta_PVOL.h5 \
  Fixtures/fmi-ahti-2021/202106211140_fiuta_PVOL.h5
```

## 04-quality-control

```sh
RadarView --render-png docs/manual/img/04-quality-control.png --size 1400x960 --scale 1.1 --layout 3 --zoom 60 \
  Fixtures/fmi-convective/202106221400_fiuta_PVOL.h5
```

## 04-raw-vs-dealiased

```sh
RadarView --render-png docs/manual/img/04-raw-vs-dealiased.png --size 1400x960 --scale 1.1 --layout 2 --focus \
  3 --quantity VRADH --zoom 90 --centre 64.80,27.15 Fixtures/fmi-convective/202106221400_fiuta_PVOL.h5
```

## 05-3d-clip

```sh
RadarView --render-png docs/manual/img/05-3d-clip.png --size 1600x1100 --layout 8 --3d-region \
  63.34,27.33,18,14 --3d-preset cores --3d-camera 200,22,85 --3d-clip 0,0 \
  Fixtures/fmi-supercell-2009/200906281455_fikuo_PVOL.h5
```

## 05-3d-cores

```sh
RadarView --render-png docs/manual/img/05-3d-cores.png --size 1600x1100 --layout 8 --3d-region \
  63.34,27.33,18,14 --3d-preset cores --3d-camera 200,22,85 \
  Fixtures/fmi-supercell-2009/200906281455_fikuo_PVOL.h5
```

## 05-3d-dim

```sh
RadarView --render-png docs/manual/img/05-3d-dim.png --size 1600x1100 --layout 8 --quantity VRADDH --3d-region \
  65.10,26.98,20,10 --3d-clip 130,0 --3d-camera 310,15,110 --analysis dim \
  Fixtures/fmi-convective/202106221400_fiuta_PVOL.h5
```

## 05-3d-mip

```sh
RadarView --render-png docs/manual/img/05-3d-mip.png --size 1600x1100 --layout 8 --3d-region 63.34,27.33,18,14 \
  --3d-mode mip --3d-camera 200,40,110 Fixtures/fmi-supercell-2009/200906281455_fikuo_PVOL.h5
```

## 05-3d-quad

```sh
RadarView --render-png docs/manual/img/05-3d-quad.png --size 1600x1100 --scale 1.25 --layout 7 --zoom 60 \
  --centre 63.34,27.33 --section 63.20,27.33:63.50,27.33 --auto-height --3d-region 63.34,27.33,18,14 \
  --3d-preset shell --3d-camera 120,25,100 --3d-section-clip \
  Fixtures/fmi-supercell-2009/200906281455_fikuo_PVOL.h5
```

## 05-3d-shell

```sh
RadarView --render-png docs/manual/img/05-3d-shell.png --size 1600x1100 --layout 8 --3d-region \
  63.34,27.33,18,14 --3d-preset shell --3d-camera 200,22,85 \
  Fixtures/fmi-supercell-2009/200906281455_fikuo_PVOL.h5
```

## 05-3d-zdr-columns

```sh
RadarView --render-png docs/manual/img/05-3d-zdr-columns.png --size 1600x1100 --layout 8 --quantity ZDR \
  --3d-region 65.02,25.42,20,12 --3d-preset columns --3d-camera south \
  Fixtures/fmi-ahti-2021/202106211135_fiuta_PVOL.h5 Fixtures/fmi-ahti-2021/202106211140_fiuta_PVOL.h5
```

## 05-3d-zdr-fusion

```sh
RadarView --render-png docs/manual/img/05-3d-zdr-fusion.png --size 1600x1100 --layout 8 --3d-region \
  65.02,25.42,20,12 --3d-preset shell --3d-fusion ZDR --3d-camera 200,25,95 \
  Fixtures/fmi-ahti-2021/202106211135_fiuta_PVOL.h5 Fixtures/fmi-ahti-2021/202106211140_fiuta_PVOL.h5
```

## 06-ashr

```sh
RadarView --render-png docs/manual/img/06-ashr.png --size 1600x1100 --quantity ASHR --zoom 28 --centre \
  35.32,-97.57 Fixtures/nexrad/KTLX20130520_200356_V06.gz Fixtures/nexrad/KTLX20130520_200811_V06.gz
```

## 06-caliper

```sh
RadarView --render-png docs/manual/img/06-caliper.png --size 1600x1100 --quantity VRADDH --zoom 28 --centre \
  35.335,-97.56 --caliper 35.316,-97.58 --labels normal Fixtures/nexrad/KTLX20130520_200356_V06.gz \
  Fixtures/nexrad/KTLX20130520_200811_V06.gz
```

## 06-cells

Also writes `06-cell-panel.png` (`--cell-panel`).

```sh
RadarView --render-png docs/manual/img/06-cells.png --size 1600x1100 --zoom 120 --centre 63.3,27.4 --cells 35 \
  --select-cell top --analysis freezing-level=3000 --cell-panel docs/manual/img/06-cell-panel.png \
  Fixtures/fmi-supercell-2009/200906281430_fikuo_PVOL.h5 \
  Fixtures/fmi-supercell-2009/200906281435_fikuo_PVOL.h5 \
  Fixtures/fmi-supercell-2009/200906281440_fikuo_PVOL.h5 \
  Fixtures/fmi-supercell-2009/200906281445_fikuo_PVOL.h5 \
  Fixtures/fmi-supercell-2009/200906281450_fikuo_PVOL.h5 \
  Fixtures/fmi-supercell-2009/200906281455_fikuo_PVOL.h5
```

## 06-dim-section

```sh
RadarView --render-png docs/manual/img/06-dim-section.png --size 1600x1000 --scale 1.25 --layout 5 --quantity \
  VRADDH --volume-quantity VRADDH --mode nearest --zoom 200 --centre 65.05,27.1 --section-azimuth 40,110 \
  --section-top 10 --analysis dim Fixtures/fmi-convective/202106221400_fiuta_PVOL.h5
```

## 06-echotop

```sh
RadarView --render-png docs/manual/img/06-echotop.png --size 1600x1100 --plan echotop --zoom 90 --centre \
  63.3,27.4 Fixtures/fmi-supercell-2009/200906281450_fikuo_PVOL.h5 \
  Fixtures/fmi-supercell-2009/200906281455_fikuo_PVOL.h5
```

## 06-isotherms-section

Also writes `06-environment-panel.png` (`--environment-panel`). `--environment` fetches ERA5 and the nearest
soundings unless they are cached.

```sh
RadarView --render-png docs/manual/img/06-isotherms-section.png --size 1600x1000 --scale 1.25 --layout 5 \
  --zoom 50 --centre 63.32,27.36 --section 63.18,27.36:63.46,27.36 --section-top 12 --environment --isotherms \
  --environment-panel docs/manual/img/06-environment-panel.png \
  Fixtures/fmi-supercell-2009/200906281455_fikuo_PVOL.h5 Fixtures/fmi-supercell-2009/200906281500_fikuo_PVOL.h5
```

## 06-mesh

`--hail-maps` writes the maps of the last volume into `hail-maps/`; the MESH map is copied unchanged.
`hail-main.png` and the other maps are by-products and are not used. `--environment` fetches ERA5 unless it is
cached. The MESH map is drawn as the hail map view draws it (on the basemap, 1100 px square for this `--size`).

```sh
RadarView --render-png hail-main.png --size 1600x1100 --environment --cells 35 --hail-maps hail-maps \
  Fixtures/nexrad/KTLX20130520_200356_V06.gz Fixtures/nexrad/KTLX20130520_200811_V06.gz
cp hail-maps/ktlx_201305202008_mesh.png docs/manual/img/06-mesh.png
```

## 06-poh-reliability

`--hail-maps` writes the maps of the last volume (14:55) into `hail-maps/`; the POH map, dimmed where its
reliability is below 0.5, is copied unchanged. `hail-main.png` and the other maps are by-products and are not
used. `--environment` fetches ERA5 and the nearest soundings unless they are cached. The POH map is drawn as the hail map view draws it.

```sh
RadarView --render-png hail-main.png --size 1600x1100 --environment --cells 35 --hail-maps hail-maps \
  Fixtures/fmi-supercell-2009/200906281430_fikuo_PVOL.h5 \
  Fixtures/fmi-supercell-2009/200906281435_fikuo_PVOL.h5 \
  Fixtures/fmi-supercell-2009/200906281440_fikuo_PVOL.h5 \
  Fixtures/fmi-supercell-2009/200906281445_fikuo_PVOL.h5 \
  Fixtures/fmi-supercell-2009/200906281450_fikuo_PVOL.h5 \
  Fixtures/fmi-supercell-2009/200906281455_fikuo_PVOL.h5
cp hail-maps/fikuo_200906281455_poh.png docs/manual/img/06-poh-reliability.png
```

## 06-qvp-panel

The main view, `main-view.png`, is a by-product and is not used.

```sh
RadarView --render-png main-view.png --size 1400x900 --qvp-panel docs/manual/img/06-qvp-panel.png \
  Fixtures/fmi-convective/202106221400_fiuta_PVOL.h5 Fixtures/fmi-convective/202106221405_fiuta_PVOL.h5 \
  Fixtures/fmi-convective/202106221410_fiuta_PVOL.h5
```

## 06-srv

```sh
RadarView --render-png docs/manual/img/06-srv.png --size 1600x1100 --quantity SRV --motion 229/19 --zoom 60 \
  --centre 64.98,25.45 Fixtures/fmi-ahti-2021/202106211135_fiuta_PVOL.h5 \
  Fixtures/fmi-ahti-2021/202106211140_fiuta_PVOL.h5
```

## 06-vad-panel

The main view, `main-view.png`, is a by-product and is not used.

```sh
RadarView --render-png main-view.png --size 1400x900 --motion 230/21 --vad-panel \
  docs/manual/img/06-vad-panel.png Fixtures/fmi-convective/202106221400_fiuta_PVOL.h5 \
  Fixtures/fmi-convective/202106221405_fiuta_PVOL.h5 Fixtures/fmi-convective/202106221410_fiuta_PVOL.h5
```

## 06-vconf

Also writes `06-dealias-panel.png` (`--dealias-panel`).

```sh
RadarView --render-png docs/manual/img/06-vconf.png --size 1600x1100 --quantity VCONF --zoom 200 --centre \
  64.78,27.0 --dealias-panel docs/manual/img/06-dealias-panel.png \
  Fixtures/fmi-convective/202106221400_fiuta_PVOL.h5 Fixtures/fmi-convective/202106221405_fiuta_PVOL.h5
```

## 06-vfold

```sh
RadarView --render-png docs/manual/img/06-vfold.png --size 1600x1100 --quantity VFOLD --zoom 200 --centre \
  64.78,27.0 Fixtures/fmi-convective/202106221400_fiuta_PVOL.h5 \
  Fixtures/fmi-convective/202106221405_fiuta_PVOL.h5
```

## 06-vil

```sh
RadarView --render-png docs/manual/img/06-vil.png --size 1600x1100 --plan vil --zoom 90 --centre 63.3,27.4 \
  Fixtures/fmi-supercell-2009/200906281450_fikuo_PVOL.h5 \
  Fixtures/fmi-supercell-2009/200906281455_fikuo_PVOL.h5
```

## 07-diag-beam

```sh
RadarView --render-png docs/manual/img/07-diag-beam.png --size 1440x990 --scale 1.8 --composite lowest \
  --diagnostic beam --zoom 380 --centre 64.2,28.0 Fixtures/fmi-convective/202106221400_fiuta_PVOL.h5 \
  Fixtures/fmi-convective/202106221400_finur_PVOL.h5
```

## 07-diag-source

```sh
RadarView --render-png docs/manual/img/07-diag-source.png --size 1600x1100 --composite nearest --diagnostic \
  source --zoom 380 --centre 64.2,28.0 Fixtures/fmi-convective/202106221400_fiuta_PVOL.h5 \
  Fixtures/fmi-convective/202106221400_finur_PVOL.h5
```

## 07-dual-doppler

```sh
RadarView --render-png docs/manual/img/07-dual-doppler.png --size 1440x990 --scale 1.8 --composite max \
  --dual-doppler --zoom 380 --centre 64.2,28.0 Fixtures/fmi-convective/202106221400_fiuta_PVOL.h5 \
  Fixtures/fmi-convective/202106221400_finur_PVOL.h5
```

## 07-multi-radar

```sh
RadarView --render-png docs/manual/img/07-multi-radar.png --size 1440x990 --scale 1.125 --layout 9 --zoom 380 \
  --centre 64.2,28.0 Fixtures/fmi-convective/202106221400_fiuta_PVOL.h5 \
  Fixtures/fmi-convective/202106221400_finur_PVOL.h5
```

## 08-lightning

```sh
RadarView --render-png docs/manual/img/08-lightning.png --size 1600x1100 --zoom 90 --centre 61.40,23.45 \
  --lightning --lightning-age --labels normal \
  ~/Library/Caches/RadarView/volumes/fmi/fikan/202608161335_fikan_PVOL.h5 \
  ~/Library/Caches/RadarView/volumes/fmi/fikan/202608161340_fikan_PVOL.h5
```

## 08-stations

```sh
RadarView --render-png docs/manual/img/08-stations.png --size 1600x1100 --zoom 200 --centre 61.45,23.7 \
  --stations --labels normal ~/Library/Caches/RadarView/volumes/fmi/fikan/202608161340_fikan_PVOL.h5
```

## 11a-composite-difference

```sh
RadarView --render-png docs/manual/img/11a-composite-difference.png --size 1600x1100 --composite max \
  --diagnostic difference --zoom 260 --centre 64.3,27.6 Fixtures/fmi-convective/202106221400_fiuta_PVOL.h5 \
  Fixtures/fmi-convective/202106221400_finur_PVOL.h5
```

## 11a-velocity-section

```sh
RadarView --render-png docs/manual/img/11a-velocity-section.png --size 1600x1000 --scale 1.25 --layout 5 \
  --quantity VRADDH --volume-quantity VRADDH --mode nearest --zoom 150 --centre 64.80,27.0 --section-azimuth \
  80,100 --section-top 10 Fixtures/fmi-convective/202106221400_fiuta_PVOL.h5
```

## 11b-convergent-caliper

```sh
RadarView --render-png docs/manual/img/11b-convergent-caliper.png --size 1600x1100 --quantity VRADDH --sweep 0 \
  --zoom 30 --centre 63.34,27.30 --caliper 63.32,27.36 --labels normal \
  Fixtures/fmi-supercell-2009/200906281450_fikuo_PVOL.h5 \
  Fixtures/fmi-supercell-2009/200906281455_fikuo_PVOL.h5
```

## 11b-core-aloft

```sh
RadarView --render-png docs/manual/img/11b-core-aloft.png --size 1600x1000 --scale 1.25 --layout 5 --zoom 60 \
  --centre 63.36,27.25 --section 63.26,27.21:63.50,27.21 --section-top 12 \
  Fixtures/fmi-supercell-2009/200906281435_fikuo_PVOL.h5 \
  Fixtures/fmi-supercell-2009/200906281440_fikuo_PVOL.h5
```

## 11c-ahti-caliper

```sh
RadarView --render-png docs/manual/img/11c-ahti-caliper.png --size 1600x1100 --quantity VRADDH --zoom 35 \
  --centre 64.995,25.42 --caliper 65.0137,25.5511 --labels normal \
  Fixtures/fmi-ahti-2021/202106211140_fiuta_PVOL.h5 Fixtures/fmi-ahti-2021/202106211145_fiuta_PVOL.h5
```

## 11c-ahti-cells

Also writes `11c-ahti-cell-panel.png` (`--cell-panel`).

```sh
RadarView --render-png docs/manual/img/11c-ahti-cells.png --size 1600x1100 --zoom 80 --centre 65.05,25.45 \
  --cells 35 --select-cell 1 --cell-panel docs/manual/img/11c-ahti-cell-panel.png --labels normal \
  Fixtures/fmi-ahti-2021/202106211120_fiuta_PVOL.h5 Fixtures/fmi-ahti-2021/202106211125_fiuta_PVOL.h5 \
  Fixtures/fmi-ahti-2021/202106211130_fiuta_PVOL.h5 Fixtures/fmi-ahti-2021/202106211135_fiuta_PVOL.h5 \
  Fixtures/fmi-ahti-2021/202106211140_fiuta_PVOL.h5 Fixtures/fmi-ahti-2021/202106211145_fiuta_PVOL.h5 \
  Fixtures/fmi-ahti-2021/202106211150_fiuta_PVOL.h5
```

## 11d-convergence-caliper

```sh
RadarView --render-png docs/manual/img/11d-convergence-caliper.png --size 1600x1100 --zoom 30 --centre \
  61.36,23.43 --quantity VRADDH --caliper 61.3405,23.4573 --labels normal \
  ~/Library/Caches/RadarView/volumes/fmi/fikan/202608161335_fikan_PVOL.h5 \
  ~/Library/Caches/RadarView/volumes/fmi/fikan/202608161340_fikan_PVOL.h5
```

## 11d-section-1315

```sh
RadarView --render-png docs/manual/img/11d-section-1315.png --size 1600x1000 --scale 1.25 --layout 5 --zoom 60 \
  --centre 61.42,23.53 --section 61.497,23.725:61.320,23.300 --section-top 10 --observer 61.497,23.725,Tahmela \
  --observer-rays 229:30 --labels normal \
  ~/Library/Caches/RadarView/volumes/fmi/fikan/202608161310_fikan_PVOL.h5 \
  ~/Library/Caches/RadarView/volumes/fmi/fikan/202608161315_fikan_PVOL.h5
```

## 11d-section-1325

```sh
RadarView --render-png docs/manual/img/11d-section-1325.png --size 1600x1000 --scale 1.25 --layout 5 --zoom 60 \
  --centre 61.42,23.53 --section 61.497,23.725:61.320,23.300 --section-top 10 --observer 61.497,23.725,Tahmela \
  --observer-rays 229:30 --labels normal \
  ~/Library/Caches/RadarView/volumes/fmi/fikan/202608161320_fikan_PVOL.h5 \
  ~/Library/Caches/RadarView/volumes/fmi/fikan/202608161325_fikan_PVOL.h5
```

## 11d-velocity-observer

```sh
RadarView --render-png docs/manual/img/11d-velocity-observer.png --size 1600x1100 --zoom 70 --centre \
  61.42,23.55 --quantity VRADDH --observer 61.497,23.725,Tahmela --observer-rays 215,229,248:50 \
  --observer-rings 10,20,30 --labels normal \
  ~/Library/Caches/RadarView/volumes/fmi/fikan/202608161325_fikan_PVOL.h5 \
  ~/Library/Caches/RadarView/volumes/fmi/fikan/202608161330_fikan_PVOL.h5
```

## 11e-ktlx-hook

```sh
RadarView --render-png docs/manual/img/11e-ktlx-hook.png --size 1600x1100 --zoom 45 --centre 35.32,-97.56 \
  --labels dense Fixtures/nexrad/KTLX20130520_200356_V06.gz Fixtures/nexrad/KTLX20130520_200811_V06.gz
```

## 11e-ktlx-range-folding

```sh
RadarView --render-png docs/manual/img/11e-ktlx-range-folding.png --size 1600x1100 --quantity VRADH \
  --raw-velocity --zoom 160 --centre 35.25,-97.35 Fixtures/nexrad/KTLX20130520_200356_V06.gz \
  Fixtures/nexrad/KTLX20130520_200811_V06.gz
```
