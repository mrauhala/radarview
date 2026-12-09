import Foundation
import RadarModel
@testable import RadarRender

/// Builders for synthetic sweeps and volumes.
enum Synthetic {
    static let site = RadarSite(id: "test", name: "Test radar", latitude: 61.9, longitude: 23.8, height: 200)

    /// Uniform azimuths: ray k spans [k·w + offset, (k+1)·w + offset).
    static func uniformAzimuths(rays: Int, offset: Float = 0) -> (start: [Float], stop: [Float]) {
        let w = 360 / Float(rays)
        let start = (0..<rays).map { wrap(Float($0) * w + offset) }
        let stop = (0..<rays).map { wrap(Float($0 + 1) * w + offset) }
        return (start, stop)
    }

    static func wrap(_ a: Float) -> Float {
        var r = a.truncatingRemainder(dividingBy: 360)
        if r < 0 { r += 360 }
        return r
    }

    /// A gate code unique enough to catch transposed or shifted lookups (never a sentinel).
    static func code(ray: Int, bin: Int) -> UInt16 {
        UInt16(1 + (ray * 211 + bin * 7) % 65000)
    }

    static func plane(rays: Int, bins: Int, fill: (Int, Int) -> UInt16) -> PlaneBuffer {
        PlaneBuffer(rays: rays, bins: bins) { buffer in
            for r in 0..<rays {
                for b in 0..<bins { buffer[r * bins + b] = fill(r, b) }
            }
        }
    }

    static func moment(_ quantity: Quantity, plane: PlaneBuffer, gain: Double = 0.01, offset: Double = -20) -> Moment {
        Moment(quantity: quantity, sourceName: quantity.name, encoding: MomentEncoding(gain: gain, offset: offset),
               sourceEncoding: SourceEncoding(dataType: "uint16", gain: gain, offset: offset, nodata: 65535, undetect: 0),
               plane: plane)
    }

    static func sweep(rays: Int = 360, bins: Int = 500, rangeStart: Double = 0, rangeStep: Double = 500,
                      elevation: Double = 0.5, azimuths: (start: [Float], stop: [Float])? = nil,
                      moments: [Quantity: Moment]? = nil, nyquist: Double? = nil) -> Sweep {
        let az = azimuths ?? uniformAzimuths(rays: rays)
        let m = moments ?? [.dbzh: moment(.dbzh, plane: plane(rays: rays, bins: bins, fill: code))]
        return Sweep(sourceIndex: 1, elevation: elevation, rayCount: rays, binCount: bins, rangeStart: rangeStart,
                     rangeStep: rangeStep, azimuthStart: az.start, azimuthStop: az.stop, hasMeasuredAzimuths: true,
                     nyquistVelocity: nyquist, moments: m)
    }

    static func volume(_ sweeps: [Sweep], site: RadarSite = Synthetic.site) -> RadarVolume {
        RadarVolume(site: site, nominalTime: Date(timeIntervalSince1970: 1_800_000_000), sweeps: sweeps,
                    beamWidthH: 1, beamWidthV: 1)
    }
}
