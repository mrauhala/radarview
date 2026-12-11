# Third-party notices

RadarView's own source code is under the MIT licence (see `LICENSE`). That
licence does not cover the libraries the program links to, the map data built
into it, the test data in `Fixtures/`, or the weather data the program
downloads when it runs. Their terms are listed here.

## Libraries

No third-party source code is kept in this repository. The targets `CHDF5`,
`CDeflate` and `CBZip2` are only module maps for libraries installed on the
system (Homebrew `hdf5` and `libdeflate`; `libbz2` from macOS).

| Library | Used for | Licence |
|---|---|---|
| HDF5, © The HDF Group | reading ODIM HDF5 radar volumes | BSD 3-Clause, <https://github.com/HDFGroup/hdf5/blob/develop/LICENSE> |
| libdeflate, © Eric Biggers | gzip, zlib and deflate decompression | MIT, <https://github.com/ebiggers/libdeflate/blob/master/COPYING> |
| bzip2 / libbzip2, © Julian Seward | NEXRAD Level II decompression | bzip2 licence (BSD-style), <https://sourceware.org/bzip2/> |

An application bundle that carries copies of these libraries must carry their
licence texts with them.

## Map data built into the program

The files `Sources/RadarData/Resources/basemap*.bin` are derived from the
following sources. The program shows the same credits on the map and in its
exports.

- **OpenStreetMap.** Coastline, lakes, rivers, and country and region borders
  of the Nordic and Baltic region: © OpenStreetMap contributors, available
  under the Open Database License (ODbL) 1.0,
  <https://www.openstreetmap.org/copyright>. Coastline from the OpenStreetMap
  land polygons of osmdata.openstreetmap.de; lakes, rivers and borders as
  distributed by the Overture Maps Foundation (release 2026-11-18.0),
  <https://overturemaps.org>. The basemap files are a database derived from
  this data and are offered under the ODbL as well.
- **Natural Earth.** Coastline, lakes, rivers, borders and larger places
  elsewhere in the world: Natural Earth 1:10m, public domain,
  <https://www.naturalearthdata.com>.
- **GeoNames.** Towns and the country and region names of places: GeoNames,
  CC BY 4.0, <https://www.geonames.org>.
- **National Land Survey of Finland.** Place, lake and river names of Finland
  and Åland: Nimistö © Maanmittauslaitos, geographic names service (snapshot
  2026-12-09), CC BY 4.0,
  <https://www.maanmittauslaitos.fi/en/opendata-licence-cc40>.

The radar site lists (`nexrad-sites.json`, `ord-sites.json`) are compiled from
public station metadata of NOAA and of EUMETNET OPERA.

## Test data in `Fixtures/`

Small samples kept for the tests, each under its provider's terms:

- Finnish Meteorological Institute open data (radar listings, lightning,
  observations, buoy and tide-gauge water temperatures and station lists,
  MEPS model samples): CC BY 4.0.
- ERA5 samples: Hersbach et al. (2020), Copernicus Climate Change Service /
  ECMWF, via the ARCO-ERA5 archive; CC BY 4.0. Contains modified Copernicus
  Climate Change Service information. Neither the European Commission nor
  ECMWF is responsible for any use that may be made of the Copernicus
  information or data it contains.
- Deutscher Wetterdienst open data listings: CC BY 4.0.
- EUMETNET MeteoGate Open Radar Data listings: licence per provider, mostly
  CC BY 4.0.

Radar volumes used by some tests are not in the repository; they are fetched
separately from the providers' open archives.

## Data the program downloads when it runs

The program credits each source on screen and in exported images.

- Finnish Meteorological Institute open data (radar, lightning, station
  observations, buoy and tide-gauge water temperatures, MEPS): CC BY 4.0.
- EUMETNET MeteoGate Open Radar Data (OPERA): licence per provider, mostly
  CC BY 4.0.
- DMI (Danish Meteorological Institute): CC BY 4.0.
- SMHI (Swedish Meteorological and Hydrological Institute): CC BY 4.0.
- Deutscher Wetterdienst: CC BY 4.0.
- NOAA National Weather Service NEXRAD Level II: United States Government
  work, public domain.
- ERA5 (Copernicus Climate Change Service / ECMWF; profiles and sea-surface
  temperature): CC BY 4.0, with the notice above.
- Open-Meteo.com weather data: CC BY 4.0, free for non-commercial use.
- IGRA v2 soundings (NOAA NCEI): public domain.
