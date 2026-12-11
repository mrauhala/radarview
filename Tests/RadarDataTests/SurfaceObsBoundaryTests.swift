import Foundation
import RadarCore
import Testing
@testable import RadarData

/// Boundary (wind-shift) passages and the front they make: the Helsinki case of 2023-08-24 (a weak boundary moving
/// south, gusts below 8 m/s), the day before it (wind turns without a temperature or dew-point change), a
/// synthetic calm and variable day, and a synthetic front of known motion.
@Suite struct SurfaceObsBoundaryTests {
    static let helsinki = LatLonArea.circle(centre: LatLon(latitude: 60.18, longitude: 24.9), radiusKm: 30)

    /// The stations of an FMI EDR area fixture, named from the Helsinki locations fixture.
    static func data(_ file: String, day: Int) throws -> SurfaceObsData {
        let names: [String: SurfaceObsParameter] = ["wd_pt10m_avg": .windDirection, "ws_pt10m_avg": .windSpeed, "wg_pt10m_max": .windGust,
                                                    "ta_pt1m_avg": .temperature, "td_pt1m_avg": .dewPoint]
        let raw = try FMICoverageJSON.series(try DataFixtures.data(file), parameters: names)
        let stations = try FMIObsMetadata.parseLocations(try DataFixtures.data("obs/fmi_edr_locations_helsinki.json"))
        let interval = DateInterval(start: utcDate(2023, 8, day, 11), end: utcDate(2023, 8, day, 17, 30))
        let series = FMISurfaceObsSource.finish(raw, area: helsinki, interval: interval, resolution: .tenMinutes, stations: stations)
        return SurfaceObsData(sourceID: "fmi", attribution: "test", area: helsinki, interval: interval, resolution: .tenMinutes,
                              parameters: Array(names.values), series: series, coverage: .covered, notes: [])
    }

    /// The report's table (Helsinki 2023-08-24, read by hand from the same observations): every station is found
    /// within one 10-minute step, with its support, and the front moves roughly south.
    @Test func helsinkiBoundary() throws {
        let data = try Self.data("obs/fmi_edr_area_helsinki_2023-08-24.json", day: 24)
        #expect(data.series.count == 10)
        let analysis = data.boundaries(window: DateInterval(start: utcDate(2023, 8, 24, 12, 30), end: utcDate(2023, 8, 24, 16, 30)))
        func passage(_ station: String) -> BoundaryPassage? {
            analysis.passages.first { $0.station.name == station || $0.station.id == station }
        }
        let table: [(String, Date)] = [
            ("60.2530,25.0455", utcDate(2023, 8, 24, 13, 30)),   // Malmi (not in FMI's station list)
            ("Helsinki Kumpula", utcDate(2023, 8, 24, 14)), ("Espoo Tapiola", utcDate(2023, 8, 24, 14)),
            ("Helsinki Kaisaniemi", utcDate(2023, 8, 24, 14, 20)), ("Helsinki Harmaja", utcDate(2023, 8, 24, 14, 50)),
        ]
        for (station, time) in table {
            let p = try #require(passage(station), "\(station) not found")
            #expect(abs(p.time.timeIntervalSince(time)) <= 600, "\(station) at \(p.time)")
            #expect(p.isVeering && abs(p.turn) >= 40)
            #expect(p.frontResidual != nil, "\(station) is on the front")
        }
        #expect(passage("60.2530,25.0455")?.support.first?.hasPrefix("temperature fell") == true)
        #expect(passage("Helsinki Kaisaniemi")?.support == ["dew point rose 1.3 K"])
        #expect(passage("Espoo Tapiola")?.reliability == .high)
        // Harmaja's turn has no thermal support: listed because it falls on the front, and graded low.
        #expect(passage("Helsinki Harmaja")?.isSupported == false)
        #expect(passage("Helsinki Harmaja")?.reliability == .low)

        let front = try #require(analysis.front)
        #expect((135...225).contains(front.motionToward), "moves toward \(front.motionToward)°")
        #expect((1.5...6).contains(front.speed))
        #expect(front.stations >= 6)
        #expect(try #require(front.residualRMS) <= 600)
        #expect(front.reliability >= .moderate)
        #expect(front.summary.hasPrefix("wind shift 12:30–"))
    }

    /// The day before: the wind turns at several stations, but no turn comes with a temperature or dew-point change,
    /// so nothing is listed and there is no front.
    @Test func dayWithoutBoundary() throws {
        let data = try Self.data("obs/fmi_edr_area_helsinki_2023-08-23.json", day: 23)
        let window = DateInterval(start: utcDate(2023, 8, 23, 12), end: utcDate(2023, 8, 23, 17, 30))
        let shifts = data.series.flatMap { BoundaryDetector.shifts($0, window: window) }
        #expect(!shifts.isEmpty && shifts.allSatisfy { !$0.isSupported })
        let analysis = data.boundaries(window: window)
        #expect(analysis.passages.isEmpty)
        #expect(analysis.front == nil)
    }

    // MARK: Synthetic

    /// Deterministic pseudo-random numbers (SplitMix64).
    struct Random {
        var state: UInt64
        mutating func next() -> Double {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return Double((z ^ (z >> 31)) >> 11) / Double(1 << 53)
        }
        mutating func uniform(_ range: ClosedRange<Double>) -> Double { range.lowerBound + (range.upperBound - range.lowerBound) * next() }
    }

    static let start = utcDate(2024, 7, 10, 10)
    static let steps = 6 * 6 + 1

    static func series(_ id: String, at p: LatLon, _ sample: (Int) -> (direction: Double, speed: Double, temperature: Double, dewPoint: Double)) -> SurfaceObsSeries {
        let rows = (0..<steps).map(sample)
        return SurfaceObsSeries(station: SurfaceObsStation(id: id, name: id, latitude: p.latitude, longitude: p.longitude),
                                times: (0..<steps).map { start.addingTimeInterval(Double($0) * 600) },
                                values: [.windDirection: rows.map(\.direction), .windSpeed: rows.map(\.speed),
                                         .temperature: rows.map(\.temperature), .dewPoint: rows.map(\.dewPoint)])
    }

    /// Nine stations 18 km apart around 60° N 25° E.
    static let grid: [LatLon] = (0..<9).map { (n: Int) -> LatLon in
        let north = Double(n / 3 - 1) * 18_000, east = Double(n % 3 - 1) * 18_000
        return LatLon(latitude: 60.0, longitude: 25.0).destination(azimuth: 0, distance: north).destination(azimuth: 90, distance: east)
    }

    /// Calm (below 1.5 m/s, any direction) and variable (1.5–2.5 m/s, directions wandering ±70°) winds with small
    /// temperature and dew-point noise: no shift, no passage, no front.
    @Test func calmAndVariableDayFindsNothing() {
        var random = Random(state: 42)
        let series = Self.grid.enumerated().map { n, p in
            Self.series("S\(n)", at: p) { i in
                let calm = (n + i / 6) % 2 == 0
                let direction: Double = calm ? random.uniform(0...360) : 200 + random.uniform(-70...70)
                let speed: Double = calm ? random.uniform(0.2...1.4) : random.uniform(1.5...2.5)
                let temperature: Double = 18 + random.uniform(-0.3...0.3), dewPoint: Double = 12 + random.uniform(-0.3...0.3)
                return (direction, speed, temperature, dewPoint)
            }
        }
        let calmOnly = Self.series("calm", at: Self.grid[0]) { _ in (random.uniform(0...360), random.uniform(0.1...1.4), 18, 12) }
        #expect(BoundaryDetector.shifts(calmOnly).isEmpty)
        let analysis = BoundaryDetector.analyse(series + [calmOnly])
        #expect(analysis.passages.isEmpty)
        #expect(analysis.front == nil)
        #expect(analysis.calmStations.contains("calm"))
    }

    /// A straight front moving toward 160° at 5 m/s through nine stations 18 km apart, sampled as 10-minute means:
    /// every passage is found and the fit recovers the motion.
    @Test func syntheticFrontIsRecovered() throws {
        let toward = 160.0, speed = 5.0
        let centre = LatLon(latitude: 60.0, longitude: 25.0), passesCentre = Self.start.addingTimeInterval(3 * 3600)
        var random = Random(state: 7)
        var expected: [String: Date] = [:]
        let series = Self.grid.enumerated().map { n, p in
            let (d, az) = centre.distanceAndAzimuth(to: p)
            let passes = passesCentre.addingTimeInterval(d * cos((az - toward) * .pi / 180) / speed)
            let id = "S\(n)"
            // The first 10-minute mean after the passage is the first in the new direction.
            expected[id] = Self.start.addingTimeInterval((passes.timeIntervalSince(Self.start) / 600).rounded(.up) * 600)
            return Self.series(id, at: p) { i in
                let after = Self.start.addingTimeInterval(Double(i) * 600) >= passes
                let direction: Double = (after ? 320 : 220) + random.uniform(-10...10)
                let temperature: Double = after ? 16 : 18 + random.uniform(-0.2...0.2)
                return (direction, after ? 4.0 : 5.0, temperature, after ? 11.0 : 13.0)
            }
        }
        let analysis = BoundaryDetector.analyse(series)
        #expect(analysis.passages.count == 9)
        for p in analysis.passages { #expect(p.time == expected[p.station.id], "\(p.station.id)") }
        let front = try #require(analysis.front)
        #expect(abs(GustFrontDetector.turn(from: toward, to: front.motionToward)) <= 10, "toward \(front.motionToward)°")
        #expect(abs(front.speed - speed) <= 1, "speed \(front.speed)")
        #expect(abs(front.motionFrom - 340) <= 10)
        #expect(front.stations == 9 && front.reliability == .high)
        // The line at the centre's passage time runs through the centre, across the motion.
        let line = try #require(front.line(at: front.time))
        #expect(line.centre.distanceAndAzimuth(to: front.centre).distance < 1)
        #expect(front.line(at: front.last.addingTimeInterval(3 * 3600)) == nil)
    }

    /// Three more stations nearby with supported wind shifts at unrelated times: the front is still the nine
    /// stations', and the three are named as not on it; a fourth far away is not named.
    @Test func unrelatedPassagesAreLeftOut() throws {
        let toward = 160.0, speed = 5.0
        let centre = LatLon(latitude: 60.0, longitude: 25.0), passesCentre = Self.start.addingTimeInterval(3 * 3600)
        func station(_ id: String, at p: LatLon, passes: Date) -> SurfaceObsSeries {
            Self.series(id, at: p) { (i: Int) in
                let after = Self.start.addingTimeInterval(Double(i) * 600) >= passes
                return (after ? 320.0 : 220.0, after ? 4.0 : 5.0, after ? 16.0 : 18.0, after ? 11.0 : 13.0)
            }
        }
        var series = Self.grid.enumerated().map { n, p in
            let (d, az) = centre.distanceAndAzimuth(to: p)
            return station("S\(n)", at: p, passes: passesCentre.addingTimeInterval(d * cos((az - toward) * .pi / 180) / speed))
        }
        series.append(station("east", at: centre.destination(azimuth: 90, distance: 45_000), passes: Self.start.addingTimeInterval(3600)))
        // Beyond the front's neighbourhood (25 km past its farthest station): listed, not named as left out.
        series.append(station("far", at: centre.destination(azimuth: 120, distance: 150_000), passes: Self.start.addingTimeInterval(2 * 3600)))
        series.append(station("north", at: centre.destination(azimuth: 0, distance: 50_000), passes: Self.start.addingTimeInterval(5 * 3600)))
        series.append(station("west", at: centre.destination(azimuth: 270, distance: 40_000), passes: Self.start.addingTimeInterval(5.6 * 3600)))
        let analysis = BoundaryDetector.analyse(series)
        let front = try #require(analysis.front)
        #expect(front.stations == 9)
        #expect(Set(front.excluded) == ["east", "north", "west"])
        #expect(abs(GustFrontDetector.turn(from: toward, to: front.motionToward)) <= 10)
        let east = try #require(analysis.passages.first { $0.station.id == "east" })
        #expect(east.frontResidual == nil && east.reasons.contains("not on the fitted front"))
        #expect(analysis.passages.contains { $0.station.id == "far" })
    }

    /// Stations at the corners of squares (and on octagons): the spread is the same in every direction, so the
    /// eigenvalue discriminant is 0 and rounding made it a tiny negative (NaN): the fit was refused. A front moving
    /// north at 5 m/s is fitted for every one of them.
    @Test func evenlySpreadStationsAreFitted() throws {
        for lat in [60.0, 70.0] {
            for d in stride(from: 5_000.0, through: 50_000.0, by: 2_500.0) {
                for (count, rotation) in [(4, 45.0), (4, 0.0), (4, 10.0), (8, 0.0)] {
                    let centre = LatLon(latitude: lat, longitude: 25)
                    let passages = (0..<count).map { i -> BoundaryPassage in
                        let p = centre.destination(azimuth: rotation + Double(i) * 360 / Double(count), distance: d)
                        let station = SurfaceObsStation(id: "\(i)", name: nil, latitude: p.latitude, longitude: p.longitude)
                        let north = centre.distanceAndAzimuth(to: p)
                        let t = Self.start.addingTimeInterval(3 * 3600 + north.0 * cos(north.1 * .pi / 180) / 5)
                        return BoundaryPassage(station: station, time: t, directionBefore: 220, directionAfter: 320, turn: 100, speedBefore: 5,
                                               speedAfter: 4, heldMinutes: 60, support: ["temperature fell 2.0 K"], reliability: .high, reasons: [])
                    }
                    let fit = try #require(BoundaryFrontFit.fit(passages), "lat \(lat), \(d) m, \(count) stations, \(rotation)°")
                    #expect(abs(1 / (fit.sx * fit.sx + fit.sy * fit.sy).squareRoot() - 5) < 0.1)
                }
            }
        }
    }

    /// The rule's edges on one station: a 35° turn, a turn that returns within 20 min, and a turn in calm air are not
    /// shifts; a 50° turn that holds is.
    @Test func shiftNeedsTurnHoldAndWind() {
        let p = LatLon(latitude: 60.2, longitude: 24.9)
        func shifts(_ direction: @escaping (Int) -> Double, speed: Double = 4) -> [BoundaryPassage] {
            BoundaryDetector.shifts(Self.series("X", at: p) { (i: Int) in
                let temperature: Double = i >= 18 ? 16 : 18
                return (direction(i), speed, temperature, 12.0)
            })
        }
        #expect(shifts { $0 >= 18 ? 255 : 220 }.isEmpty)                         // 35°
        #expect(shifts { $0 == 18 || $0 == 19 ? 290 : 220 }.isEmpty)             // back after 10 min
        #expect(shifts({ $0 >= 18 ? 320 : 220 }, speed: 1.2).isEmpty)           // calm
        let found = shifts { $0 >= 18 ? 270 : 220 }
        #expect(found.count == 1)
        #expect(found.first?.time == Self.start.addingTimeInterval(18 * 600))
        #expect(found.first?.support == ["temperature fell 2.0 K"])
        #expect(found.first.map { abs($0.turn - 50) < 0.5 } == true)
    }
}
