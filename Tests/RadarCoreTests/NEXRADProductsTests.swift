import Foundation
import RadarCore
import Testing

/// The products on NEXRAD data: the Moore, Oklahoma tornado (EF5, 2013-05-20 19:56–20:35 UTC) seen by KTLX,
/// 20–30 km west-southwest of the radar.
@Suite("NEXRAD products (Moore 2013)", .serialized, .enabled(if: Fixtures.hasNEXRAD, Fixtures.missing))
struct NEXRADProductsTests {
    static let volumes = ["KTLX20130520_200356_V06.gz", "KTLX20130520_200811_V06.gz", "KTLX20130520_201229_V06.gz"]
    /// Moore.
    static let moore = LatLon(latitude: 35.33, longitude: -97.49)

    /// The strongest compact (≤ 2 km) cyclonic couplet within 12 km of Moore: `find` on a 2-km grid of
    /// centres with a 2-km search radius.
    static func strongestCyclonicCouplet(_ volume: RadarVolume, sweepIndex: Int) -> CoupletCaliper.Measurement? {
        var options = CoupletCaliper.Options()
        options.searchRadius = 2000
        var best: CoupletCaliper.Measurement?
        for dy in stride(from: -12_000.0, through: 12_000, by: 2000) {
            for dx in stride(from: -12_000.0, through: 12_000, by: 2000) {
                let centre = LatLon(latitude: moore.latitude + dy / 111_000,
                                    longitude: moore.longitude + dx / (111_000 * cos(moore.latitude * .pi / 180)))
                guard let m = CoupletCaliper.find(volume: volume, sweepIndex: sweepIndex, centre: centre, options: options),
                      m.sense == .cyclonic, m.separation <= 2000 else { continue }
                if m.rotationalVelocity > (best?.rotationalVelocity ?? 0) { best = m }
            }
        }
        return best
    }

    /// Range-folded gates are no data for the dealiaser (it reads the third sentinel itself): dealiasing the raw
    /// volume equals dealiasing a masked copy, and VRADDH keeps every range-folded gate range folded.
    @Test func rangeFoldingIsNoDataForDealiasing() throws {
        let raw = try NEXRADReader.read(url: Fixtures.nexrad(Self.volumes[1]))
        let masked = raw.rangeFoldedAsNodata()
        let lowest = try #require(raw.sweeps.firstIndex { $0.moments[.vradh] != nil })
        let rawFolded = raw.sweeps[lowest].moments[.vradh]?.rangeFoldedCount ?? 0
        #expect(rawFolded > 10_000)
        #expect(masked.sweeps[lowest].moments[.vradh]?.rangeFoldedCount == 0)
        #expect(masked.sweeps[lowest].moments[.vradh]?.encoding.rangeFoldedCode == nil)
        let rawResult = VelocityDealiaser.dealias(volume: raw)
        let maskedResult = VelocityDealiaser.dealias(volume: masked)
        let rawSweep = try #require(rawResult.sweeps[lowest])
        let rawStats = rawSweep.statistics
        let maskedStats = try #require(maskedResult.sweeps[lowest]?.statistics)
        print("[NEXRAD products] 20:08 lowest sweep: unfolded \(rawStats.unfoldedGates) raw vs \(maskedStats.unfoldedGates) masked; "
              + "input \(rawStats.inputQuality.summary) vs \(maskedStats.inputQuality.summary)")
        #expect(rawStats.unfoldedGates == maskedStats.unfoldedGates)
        #expect(rawStats.foldHistogram == maskedStats.foldHistogram)
        #expect(rawStats.inputQuality.usableAsReference)
        #expect(rawSweep.velocity.rangeFoldedCount == rawFolded)
        #expect(rawSweep.velocity.encoding.rangeFoldedCode == MomentEncoding.nexradRangeFoldedCode)
    }

    @Test func tornadoCoupletAndCell() throws {
        var longitudes: [Double] = []
        for name in Self.volumes {
            // No masking first: the products read range folding as no data themselves.
            let volume = try NEXRADReader.read(url: Fixtures.nexrad(name))
            let dealiased = VelocityDealiaser.dealias(volume: volume).applied(to: volume)
            // The lowest velocity sweep: the split cut's Doppler half at 0.5°, Nyquist 26 m/s.
            let lowest = try #require(dealiased.sweeps.firstIndex { $0.moments[.vradh] != nil })
            #expect(abs(dealiased.sweeps[lowest].elevation - 0.483) < 0.01)
            #expect(abs((dealiased.sweeps[lowest].nyquistVelocity ?? 0) - 26.12) < 0.01)
            let couplet = try #require(Self.strongestCyclonicCouplet(dealiased, sweepIndex: lowest))
            let lat = (couplet.outbound.position.latitude + couplet.inbound.position.latitude) / 2
            let lon = (couplet.outbound.position.longitude + couplet.inbound.position.longitude) / 2
            print(String(format: "[NEXRAD products] %@: Vrot %.1f m/s, ΔV %.1f, %.0f m apart at %.3f %.3f, %.1f km from the radar",
                         name, couplet.rotationalVelocity, couplet.deltaV, couplet.separation, lat, lon, couplet.groundRange / 1000))
            #expect(couplet.velocityQuantity == .dealiasedVelocity)
            #expect(couplet.rotationalVelocity > 35 && couplet.rotationalVelocity < 50)
            #expect((35.29...35.34).contains(lat) && (-97.62 ... -97.53).contains(lon))
            longitudes.append(lon)

            let cells = try CellSegmentation(volume: volume).segment()
            let vortex = LatLon(latitude: lat, longitude: lon)
            let near = cells.filter { greatCircleDistance($0.maxLocation.position, vortex) < 15_000 }
            let strongest = try #require(near.max { $0.maxReflectivity < $1.maxReflectivity })
            print(String(format: "[NEXRAD products] %@: %d cells ≥ 35 dBZ; the tornadic one %.1f dBZ, VIL %.1f, 45-dBZ top %.1f km",
                         name, cells.count, strongest.maxReflectivity, strongest.vil, (strongest.echoTops[45] ?? 0) / 1000))
            #expect(strongest.maxReflectivity >= 60)
        }
        // The vortex moves east towards Moore.
        #expect(longitudes == longitudes.sorted())
    }
}

/// Great-circle distance (m).
private func greatCircleDistance(_ a: LatLon, _ b: LatLon) -> Double {
    let r = 6_371_000.0
    let p1 = a.latitude * .pi / 180, p2 = b.latitude * .pi / 180
    let dp = (b.latitude - a.latitude) * .pi / 180, dl = (b.longitude - a.longitude) * .pi / 180
    let h = sin(dp / 2) * sin(dp / 2) + cos(p1) * cos(p2) * sin(dl / 2) * sin(dl / 2)
    return 2 * r * asin(min(1, sqrt(h)))
}
