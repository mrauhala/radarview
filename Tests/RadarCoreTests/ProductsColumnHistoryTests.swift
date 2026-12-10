import Foundation
import RadarCore
import Testing

/// Column history over synthetic volumes: radius rule, beam-centre heights, statistics, duplicate elevations and
/// the first-echo-aloft rule.
@Suite("Column history")
struct ColumnHistoryTests {
    /// Reflectivity: `aloft` dBZ above 4 km MSL and `low` dBZ below 2 km, within 5 km of (x, y) = (0, 60 km);
    /// no echo elsewhere.
    static func volume(low: Double?, aloft: Double?, time: Date = Synthetic.time, extraSweep: Bool = false) -> RadarVolume {
        func field(_ e: Double) -> Synthetic.Field {
            { azimuth, range, elevation in
                let p = Synthetic.xy(azimuth, range, elevation)
                guard hypot(p.x, p.y - 60_000) <= 5000 else { return -.infinity }
                let h = Synthetic.height(range, elevation)
                if h >= 4000, let aloft { return aloft }
                if h <= 2000, let low { return low }
                return -.infinity
            }
        }
        var sweeps = [0.5, 1.5, 3, 4, 6].map { e in
            Synthetic.sweep(elevation: e, bins: 400, rangeStep: 500, nyquist: 7.6,
                            moments: [.dbzh: Synthetic.moment(.dbzh, rays: 360, bins: 400, rangeStep: 500, elevation: e,
                                                              encoding: DerivedEncoding.decibel, field: field(e))])
        }
        if extraSweep {
            // A second 0.5° sweep with 250 m gates (as FMI's short-range scans).
            sweeps.append(Synthetic.sweep(elevation: 0.5, bins: 400, rangeStep: 250, nyquist: 32,
                                          moments: [.dbzh: Synthetic.moment(.dbzh, rays: 360, bins: 400, rangeStep: 250, elevation: 0.5,
                                                                            encoding: DerivedEncoding.decibel, field: field(0.5))]))
        }
        return Synthetic.volume(sweeps, time: time)
    }

    static let centre = LatLon(Synthetic.site).point(x: 0, y: 60_000)

    @Test func maximumHeightAndLocation() throws {
        let samples = ColumnHistory.sample(volume: Self.volume(low: 20, aloft: 45), centre: Self.centre, radius: 3000)
        #expect(samples.map(\.elevation) == [0.5, 1.5, 3, 4, 6])
        let low = try #require(samples.first)
        #expect(abs((low.value ?? 0) - 20) < 0.05)
        #expect(low.gateLength == 500)
        // Beam-centre height at 60 km, 0.5°: 4/3-earth, antenna height added.
        let expected = Synthetic.height(BeamGeometry.standard.slantRange(groundDistance: 60_000, elevation: 0.5)!, 0.5)
        #expect(abs(low.centreHeight - expected) < 1)
        #expect(low.gates > 50)
        #expect(low.valueGates == low.gates)
        // The 4° beam (≈ 4.6 km at 60 km) sees the echo aloft; the maximum lies within the radius.
        let four = try #require(samples.first { $0.elevation == 4 })
        #expect(abs((four.value ?? 0) - 45) < 0.05)
        let at = try #require(four.maximumLocation)
        #expect(Self.centre.distanceAndAzimuth(to: at).distance <= 3000 + 300)
        #expect(four.maximumHeight.map { $0 > 4000 } == true)
    }

    @Test func noEchoIsNotAValue() throws {
        let samples = ColumnHistory.sample(volume: Self.volume(low: nil, aloft: nil), centre: Self.centre, radius: 3000)
        for s in samples {
            #expect(s.value == nil)
            #expect(s.noEchoGates == s.gates)
        }
    }

    @Test func radiusRuleCountsGateCentres() {
        // 500 m gates, 1° rays at 60 km (≈ 1.05 km wide): a 3 km circle holds about π·3²/(0.5·1.05) ≈ 54 gates.
        let samples = ColumnHistory.sample(volume: Self.volume(low: 20, aloft: 45), centre: Self.centre, radius: 3000)
        let n = samples[0].gates
        #expect((40...70).contains(n))
        // Far from any echo: gates but no values.
        let away = ColumnHistory.sample(volume: Self.volume(low: 20, aloft: 45), centre: LatLon(Synthetic.site).point(x: 30_000, y: 30_000),
                                        radius: 3000)
        #expect(away[0].gates > 0)
        #expect(away[0].value == nil)
    }

    /// Measured ray azimuths (as ODIM startazA/stopazA give them) against the nominal ray i = [i, i+1]°: FMI's rays
    /// are centred near whole degrees, half a degree from the nominal centres. One 40 dBZ gate in ray 10 (measured
    /// 9.5–10.5°), a 300 m circle at 10.75°: outside with the measured azimuths, inside with the nominal ones.
    @Test func nominalAzimuthsReproduceScriptsThatIgnoreStartazA() throws {
        let rays = 360, bins = 400, step = 500.0
        let moment = Synthetic.moment(.dbzh, rays: rays, bins: bins, rangeStep: step, elevation: 0.5, encoding: DerivedEncoding.decibel) {
            azimuth, range, _ in (azimuth > 10 && azimuth < 11 && abs(range - 60_250) < 1) ? 40 : -.infinity
        }
        let sweep = Sweep(sourceIndex: 1, elevation: 0.5, rayCount: rays, binCount: bins, rangeStart: 0, rangeStep: step,
                          azimuthStart: (0..<rays).map { Float($0) - 0.5 }, azimuthStop: (0..<rays).map { Float($0) + 0.5 },
                          hasMeasuredAzimuths: true, moments: [.dbzh: moment])
        let volume = Synthetic.volume([sweep], time: Synthetic.time)
        let ground = BeamGeometry.standard.groundDistance(range: 60_250, elevation: 0.5)
        let point = LatLon(Synthetic.site).point(x: ground * sin(10.75 * .pi / 180), y: ground * cos(10.75 * .pi / 180))
        let measured = ColumnHistory.sample(volume: volume, centre: point, radius: 300)
        #expect(measured[0].value == nil)
        var options = ColumnHistory.Options()
        options.nominalAzimuths = true
        let nominal = ColumnHistory.sample(volume: volume, centre: point, radius: 300, options: options)
        #expect(nominal[0].value.map { abs($0 - 40) < 0.05 } == true)
    }

    @Test func percentile() {
        #expect(ColumnHistory.percentile([1, 2, 3, 4, 5, 6, 7, 8, 9, 10], 0.9) == 9.1)
        #expect(ColumnHistory.percentile([], 0.9) == nil)
        #expect(ColumnHistory.percentile([4], 0.9) == 4)
    }

    @Test func duplicateElevationsAreReportedWithTheirGateLength() {
        let samples = ColumnHistory.sample(volume: Self.volume(low: 20, aloft: 45, extraSweep: true), centre: Self.centre, radius: 3000)
        let half = samples.filter { $0.elevation == 0.5 }
        #expect(half.count == 2)
        #expect(Set(half.map(\.gateLength)) == [250, 500])
        #expect(half[0].sameElevationAs == nil)
        #expect(half[1].sameElevationAs == half[0].sweepIndex)
        // The 250 m sweep has about twice the gates in the same circle.
        #expect(half.first { $0.gateLength == 250 }!.gates > half.first { $0.gateLength == 500 }!.gates * 3 / 2)
    }

    /// Echo aloft at 13:15, at the lowest beam at 13:25: a new updraft, 10 minutes.
    @Test func firstEchoAloft() throws {
        let t0 = Synthetic.time
        let series: [(low: Double?, aloft: Double?)] = [(17, 5), (19, 38), (17, 48), (47, 45), (53, 49)]
        let columns = series.enumerated().map { k, v in
            ColumnHistory.Column(time: t0.addingTimeInterval(Double(k) * 300),
                                 sweeps: ColumnHistory.sample(volume: Self.volume(low: v.low, aloft: v.aloft), centre: Self.centre, radius: 3000))
        }
        let first = try #require(ColumnHistory.firstEchoAloft(columns, threshold: 30))
        #expect(first.time == t0.addingTimeInterval(300))
        #expect(first.previousTime == t0)
        #expect(first.height > 4000)
        #expect(first.lowestBeamTime == t0.addingTimeInterval(900))
        #expect(first.delay == 600)

        // Echo already aloft in the first volume: no claim of a first echo.
        #expect(ColumnHistory.firstEchoAloft(Array(columns.dropFirst()), threshold: 30) == nil)
        // Low-level echo first: not echo aloft first.
        let lowFirst = [(40.0, 5.0), (45.0, 40.0)].enumerated().map { k, v in
            ColumnHistory.Column(time: t0.addingTimeInterval(Double(k) * 300),
                                 sweeps: ColumnHistory.sample(volume: Self.volume(low: v.0, aloft: v.1), centre: Self.centre, radius: 3000))
        }
        #expect(ColumnHistory.firstEchoAloft(lowFirst, threshold: 30) == nil)
        #expect(first.lowestBeamValueAtFirst.map { abs($0 - 19) < 0.05 } == true)
        // A tilted core's advancing edge: 34 dBZ aloft over 27 dBZ below is less than the 15 dB contrast.
        let edge = [(10.0, 5.0), (27.0, 34.0), (40.0, 45.0)].enumerated().map { k, v in
            ColumnHistory.Column(time: t0.addingTimeInterval(Double(k) * 300),
                                 sweeps: ColumnHistory.sample(volume: Self.volume(low: v.0, aloft: v.1), centre: Self.centre, radius: 3000))
        }
        #expect(ColumnHistory.firstEchoAloft(edge, threshold: 30) == nil)
        #expect(ColumnHistory.firstEchoAloft(edge, threshold: 30, minimumContrast: 0) != nil)
    }

    /// With a confidence companion (VCONF under VRADDH, as the views dim): the maximum rests on its own gate, the
    /// 90th percentile on the gates it is interpolated from. Velocity 10 m/s everywhere in the column except one
    /// 20 m/s gate; that gate's confidence decides the maximum.
    @Test(arguments: [30.0, 90.0])
    func samplesSayWhetherTheyRestOnALowConfidenceGate(peakConfidence: Double) throws {
        let vconf = Quantity("VCONF")
        let peak = Synthetic.xy(10.5, 60_250, 0.5)
        func near(_ azimuth: Double, _ range: Double, _ e: Double) -> Bool {
            let p = Synthetic.xy(azimuth, range, e)
            return hypot(p.x - peak.x, p.y - peak.y) < 100
        }
        let sweep = Synthetic.sweep(elevation: 0.5, bins: 400, rangeStep: 500, nyquist: 32, moments: [
            .dealiasedVelocity: Synthetic.moment(.dealiasedVelocity, rays: 360, bins: 400, rangeStep: 500, elevation: 0.5) { a, r, e in
                near(a, r, e) ? 20 : 10
            },
            vconf: Synthetic.moment(vconf, rays: 360, bins: 400, rangeStep: 500, elevation: 0.5, encoding: MomentEncoding(gain: 1, offset: 0)) { a, r, e in
                near(a, r, e) ? peakConfidence : 95
            },
        ])
        let volume = Synthetic.volume([sweep])
        let centre = LatLon(Synthetic.site).point(x: peak.x, y: peak.y)
        var options = ColumnHistory.Options()
        options.quantity = .dealiasedVelocity
        #expect(ColumnHistory.sample(volume: volume, centre: centre, radius: 2000, options: options)[0].lowConfidence == nil,
                "not asked: no statement")
        options.confidence = (vconf, 50)
        let max = try #require(ColumnHistory.sample(volume: volume, centre: centre, radius: 2000, options: options).first)
        #expect(abs((max.value ?? 0) - 20) < 0.05)
        #expect(max.lowConfidence == (peakConfidence < 50))
        // The 90th percentile is 10 m/s from clean gates: not low, whatever the peak's confidence.
        options.statistic = .p90
        let p90 = try #require(ColumnHistory.sample(volume: volume, centre: centre, radius: 2000, options: options).first)
        #expect(abs((p90.value ?? 0) - 10) < 0.05)
        #expect(p90.lowConfidence == false)
        // A companion the sweep lacks: no statement.
        options.confidence = (Quantity("NOPE"), 50)
        #expect(ColumnHistory.sample(volume: volume, centre: centre, radius: 2000, options: options)[0].lowConfidence == nil)
    }
}
