import Foundation
import RadarModel

/// The gate loupe: raw values of one quantity in a small window of rays × bins around the gate under the
/// pointer, with their states, read from the same memory the GPU samples. With the layer's low-confidence dimming
/// each value gate also carries its confidence, and the low ones are dimmed as in the PPI.
public struct GateLoupe: Sendable {
    public struct Cell: Sendable, Hashable {
        public var code: UInt16
        public var value: Double?
        public var state: GateState
        /// With dimming: the companion quantity's value at this gate (VCONF, %) and whether it is below the threshold.
        public var confidence: Double? = nil
        public var lowConfidence = false
    }

    public var quantity: Quantity
    public var scale: ColorScale
    /// Ray index per row (nil across an azimuth gap), top to bottom in increasing azimuth.
    public var rays: [Int?]
    /// Centre azimuth of each row's ray (degrees).
    public var rayAzimuths: [Double?]
    /// Bin index per column (nil outside the sweep), left to right in increasing range.
    public var bins: [Int?]
    /// Slant range of each column's bin centre (metres).
    public var binRanges: [Double?]
    /// `cells[row][column]`, nil where there is no gate.
    public var cells: [[Cell?]]
    /// Framebuffer pixel of the pointer: the panel is drawn next to it.
    public var anchor: SIMD2<Double>
    /// The layer's dimming when its companion quantity is on this sweep (cells then carry their confidence).
    public var dim: PPIDim? = nil

    public var centreRow: Int { rays.count / 2 }
    public var centreColumn: Int { bins.count / 2 }

    /// The loupe for `layer` around the gate under `point`; nil when the point is not on a gate of the sweep.
    public static func make(layer: PPILayer, at point: GeoPoint, anchor: SIMD2<Double>, rayCount: Int = 5,
                            binCount: Int = 7, geometry: BeamGeometry = .standard) -> GateLoupe? {
        guard let sweep = layer.sweep, let gpuSweep = layer.volume.sweeps[safe: layer.sweepIndex],
              let moment = sweep.moments[layer.quantity] else { return nil }
        let polar = PolarSampler.polar(of: point, from: layer.volume.volume.site)
        let located = PolarSampler.locate(groundRange: polar.groundRange, azimuth: polar.azimuth, sweep: sweep,
                                          lut: gpuSweep.lut, geometry: geometry)
        guard located.state == .value, let ray = located.ray, let bin = located.bin else { return nil }
        let lut = gpuSweep.lut
        let half = rayCount / 2

        // Walk to the neighbouring rays through the ray table (stops at gaps).
        var rows = [Int?](repeating: nil, count: rayCount)
        rows[half] = ray
        for step in stride(from: half - 1, through: 0, by: -1) {
            if let next = rows[step + 1], lut.rays.indices.contains(next), lut.rays[next].z >= 0 {
                rows[step] = Int(lut.rays[next].z)
            }
        }
        for step in (half + 1)..<rayCount {
            if let previous = rows[step - 1], lut.rays.indices.contains(previous), lut.rays[previous].y >= 0 {
                rows[step] = Int(lut.rays[previous].y)
            }
        }
        let azimuths = rows.map { r in r.flatMap { lut.rays.indices.contains($0) ? Double(lut.rays[$0].x) : nil } }

        let halfBins = binCount / 2
        let columns: [Int?] = (0..<binCount).map { c in
            let b = bin - halfBins + c
            return b >= 0 && b < sweep.binCount ? b : nil
        }
        let ranges = columns.map { b in b.map { sweep.rangeStart + (Double($0) + 0.5) * sweep.rangeStep } }

        let plane = moment.plane
        // The companion of the dimming: the same gates (as the PPI shader's dim plane).
        let companion = layer.dim.flatMap { dim in sweep.moments[dim.quantity].flatMap { c in
            c.plane.rays == plane.rays && c.plane.bins == plane.bins ? dim.belowCode(c.encoding).map { (dim, c, $0) } : nil
        } }
        let cells: [[Cell?]] = rows.map { r in
            columns.map { b in
                guard let r, let b, r < plane.rays, b < plane.bins else { return nil }
                let code = plane[r, b]
                let state = PolarSampler.state(of: code, encoding: moment.encoding)
                var cell = Cell(code: code, value: moment.encoding.value(code), state: state)
                if state == .value, let (_, c, below) = companion {
                    let d = c.plane[r, b]
                    if d != MomentEncoding.undetectCode, d != MomentEncoding.nodataCode {
                        cell.confidence = Double(d) * c.encoding.gain + c.encoding.offset
                        cell.lowConfidence = UInt32(d) < below
                    }
                }
                return cell
            }
        }
        return GateLoupe(quantity: layer.quantity, scale: layer.scale, rays: rows, rayAzimuths: azimuths, bins: columns,
                         binRanges: ranges, cells: cells, anchor: anchor, dim: companion?.0)
    }

    /// Compact value text for a cell: precision by quantity family, proper minus sign.
    public static func format(_ value: Double, quantity: Quantity) -> String {
        let text: String
        switch QuantityFamily(quantity) {
        case .correlation, .signalQuality: text = String(format: "%.3f", value)
        case .hydroClass: text = String(Int(value.rounded()))
        case .differentialReflectivity, .specificPhase: text = String(format: "%.2f", value)
        default: text = String(format: "%.1f", value)
        }
        return text.hasPrefix("-") ? "−" + text.dropFirst() : text
    }
}
