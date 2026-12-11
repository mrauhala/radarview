import AppKit
import Foundation
import RadarCore
import RadarRender

/// The column hail products from the command line (`--environment … --cells`, optional `--hail-maps DIR`): POH with
/// the freezing level per grid point against one value, its per-point reliability, and the Witt et al. (1998)
/// indices with the −20 °C diagnostics; counts printed, maps written as PNGs (POH and MESH on the map, as the
/// window's hail maps draw them; the diagnostics on the plain grid).
extension RenderPNGCommand {
    static func printColumnPOH(_ model: ViewerModel, maps: URL? = nil, probes: [LatLon] = [], renderer: Renderer? = nil, size: Int = 1200) {
        guard let current = model.current, model.environment.cases.isEmpty == false else { return }
        let volume = current.volume
        let key = current.key
        let reach = min(250_000, volume.sweeps.map(\.maxRange).max() ?? 250_000)
        let grid = GroundGrid(spacing: 1000, halfExtent: reach)
        let site = LatLon(volume.site)
        guard let used = model.analysis.freezingLevel(key) else {
            print("column POH: none (no freezing level)")
            return
        }
        let field = model.analysis.freezingField(key)
        let minus20 = model.analysis.minus20(key)
        func compute(field: IsothermSurface?, single: Double?, hail: Bool) -> ColumnProducts.Result? {
            var o = ColumnProducts.Options()
            o.freezingLevel = single
            o.freezingLevelField = field
            if hail, let minus20 {
                o.minus20Level = minus20.candidate.height
                o.minus20Field = minus20.field
            }
            return try? ColumnProducts.compute(volume: volume, grid: grid, options: o)
        }
        guard let product = compute(field: field, single: used, hail: true), let poh = product.probabilityOfHail else { return }
        func count(_ values: [Float]?, atLeast t: Float) -> Int { values?.count { $0.isFinite && $0 >= t } ?? 0 }
        let n50 = count(poh, atLeast: 0.5)
        print(String(format: "column POH ≥ 50 %%: %d points = %d km² (1 km grid, ±%.0f km; max %.0f %%); ", n50, n50, reach / 1000,
                     (poh.filter(\.isFinite).max() ?? 0) * 100) + product.freezingLevelUse.text(0))
        // Goal: the freezing level per grid point against the one value at the radar.
        if field != nil, let one = compute(field: nil, single: used, hail: false), let pohOne = one.probabilityOfHail {
            var shift: Float = 0, at = -1
            for p in poh.indices where poh[p].isFinite && pohOne[p].isFinite && abs(poh[p] - pohOne[p]) > shift {
                shift = abs(poh[p] - pohOne[p]); at = p
            }
            let n1 = count(pohOne, atLeast: 0.5)
            var text = String(format: "  with one freezing level %.2f km everywhere: %d points ≥ 50 %% (%+d); largest POH shift %.1f points",
                              used / 1000, n1, n50 - n1, shift * 100)
            if at >= 0, let levels = product.freezingLevels {
                let x = grid.x(column: at % grid.nx), y = grid.y(row: at / grid.nx)
                let ll = site.point(x: x, y: y)
                text += String(format: " at %.3f N %.3f E, %.0f km from the radar (0 °C %.2f km there; POH %.0f → %.0f %%)", ll.latitude,
                               ll.longitude, (x * x + y * y).squareRoot() / 1000, levels[at] / 1000, pohOne[at] * 100, poh[at] * 100)
            }
            print(text)
            var changed = 0
            for p in poh.indices where poh[p].isFinite && pohOne[p].isFinite && (poh[p] >= 0.5) != (pohOne[p] >= 0.5) { changed += 1 }
            print("  points crossing 50 %: \(changed)")
        }
        if let three = compute(field: nil, single: 3000, hail: false)?.probabilityOfHail {
            print(String(format: "column POH ≥ 50 %%: %d points (max %.0f %%) at a fixed 3.00 km", count(three, atLeast: 0.5),
                         (three.filter(\.isFinite).max() ?? 0) * 100))
        }
        // Goal: the per-point reliability of POH, by range.
        if let reliability = product.pohReliability {
            var bands: [(Double, Int, Int)] = [(50, 0, 0), (100, 0, 0), (150, 0, 0), (200, 0, 0), (.infinity, 0, 0)]
            var values: [[Float]] = Array(repeating: [], count: bands.count)
            for p in poh.indices where poh[p].isFinite && poh[p] >= 0.5 {
                let x = grid.x(column: p % grid.nx), y = grid.y(row: p / grid.nx)
                let r = (x * x + y * y).squareRoot() / 1000
                let b = bands.firstIndex { r < $0.0 } ?? bands.count - 1
                bands[b].1 += 1
                if reliability[p] < 0.5 { bands[b].2 += 1 }
                values[b].append(reliability[p])
            }
            let low = bands.reduce(0) { $0 + $1.2 }
            print("POH ≥ 50 % points with reliability < 0.5 (the beams allow more than half the POH scale): \(low) of \(n50); by range "
                  + zip(bands, values).enumerated().map { k, e in
                      let lo = k == 0 ? 0 : Int(bands[k - 1].0)
                      let hi = e.0.0.isInfinite ? "" : "\(Int(e.0.0))"
                      let median = e.1.sorted()[safe: e.1.count / 2].map { String(format: ", median %.2f", $0) } ?? ""
                      return "\(lo)–\(hi) km: \(e.0.2)/\(e.0.1)\(median)"
                  }.joined(separator: "; "))
        }
        // FMI's open-top estimate (Saltikoff et al. 2010): how often the 45 dBZ top is open, and what it changes.
        if let e45 = product.echoTop(threshold: 45), let extrapolated = product.pohExtrapolated {
            var echo = 0, open = 0, openNear = 0, near = 0, open50 = 0, with50 = 0, raised = 0
            var largest: (top: Float, poh: Float, x: Float, r: Double)?
            for p in poh.indices where poh[p].isFinite && !e45.interpolated[p].isNaN {
                let x = grid.x(column: p % grid.nx), y = grid.y(row: p / grid.nx)
                let r = (x * x + y * y).squareRoot() / 1000
                echo += 1
                if r < 50 { near += 1 }
                let isOpen = !extrapolated[p].isNaN
                if isOpen { open += 1; if r < 50 { openNear += 1 } }
                if poh[p] >= 0.5 && isOpen { open50 += 1 }
                if (isOpen ? extrapolated[p] : poh[p]) >= 0.5 { with50 += 1 }
                if isOpen && extrapolated[p] > poh[p] { raised += 1 }
                if isOpen, e45.extrapolated[p] > (largest?.top ?? -.infinity) { largest = (e45.extrapolated[p], poh[p], extrapolated[p], r) }
            }
            var text = String(format: "open 45 dBZ tops (highest beam ≥ 45 dBZ; FMI extrapolates at 5 dBZ/km, Saltikoff et al. 2010): %d of %d "
                              + "points with a 45 dBZ echo (%.1f %%; within 50 km %d of %d), %d of %d POH ≥ 50 %% points; POH raised at %d; "
                              + "POH ≥ 50 %% with the extrapolation %d (measured %d)", open, echo, echo > 0 ? Double(open) / Double(echo) * 100 : 0,
                              openNear, near, open50, n50, raised, with50, n50)
            if let l = largest {
                text += String(format: "; highest extrapolated top %.1f km at %.0f km (POH %.0f → %.0f %%)", l.top / 1000, l.r, l.poh * 100, l.x * 100)
            }
            print(text)
        }
        // Goal: the Witt et al. hail indices and the −20 °C diagnostics.
        if let hail = product.hail {
            let finite = hail.mesh.indices.filter { hail.mesh[$0].isFinite }
            let best = finite.max { hail.mesh[$0] < hail.mesh[$1] }
            var text = "hail indices (Witt et al. 1998, US S-band calibration, per column), " + hail.minus20Use.text(-20)
            if let p = best {
                let x = grid.x(column: p % grid.nx), y = grid.y(row: p / grid.nx)
                let hi = hail.shiHigh[p].isInfinite ? "open" : String(format: "%.0f", SevereHail.mesh(shi: Double(hail.shiHigh[p])))
                text += String(format: ": max MESH %.0f mm (beams allow %.0f–%@ mm) at %.0f km, POSH there %.0f %%; MESH ≥ 20 mm %d points, "
                               + "≥ 40 mm %d; POSH ≥ 50 %% %d", hail.mesh[p], SevereHail.mesh(shi: Double(hail.shiLow[p])), hi,
                               (x * x + y * y).squareRoot() / 1000, hail.posh[p] * 100, count(hail.mesh, atLeast: 20),
                               count(hail.mesh, atLeast: 40), count(hail.posh, atLeast: 0.5))
            }
            print(text)
            let z20 = hail.reflectivityAtMinus20.filter(\.isFinite).max()
            let top50 = hail.top50AboveMinus20.filter(\.isFinite).max()
            var flags: [String: Int] = [:]
            for p in finite where hail.mesh[p] >= 20 {
                for phrase in HailSampling(rawValue: hail.sampling[p]).phrases { flags[phrase, default: 0] += 1 }
            }
            print(String(format: "  max Z at −20 °C %.1f dBZ; highest 50 dBZ top above −20 °C %+.1f km; at MESH ≥ 20 mm: ", z20 ?? .nan,
                         (top50 ?? .nan) / 1000) + (flags.isEmpty ? "no sampling flag" : flags.sorted { $0.value > $1.value }
                    .map { "\($0.value)× \($0.key)" }.joined(separator: "; ")))
        } else {
            print("hail indices: none (" + (minus20 == nil ? "no −20 °C height in the environment" : "no freezing level") + ")")
        }
        if model.analysis.cellsWanted {
            let rows = model.cellRows().prefix(8)
            let cells = model.analysis.cells?.frames.first { $0.key == key }?.cells
            print("cells (POH at the column with the highest POH, 0 °C there; MESH/POSH at the column with the largest SHI):")
            for r in rows {
                guard let c = cells?[safe: r.cellIndex] else { continue }
                var line = "  \(r.trackID): POH " + (c.probabilityOfHail.map { String(format: "%.0f %%", $0 * 100) } ?? "—")
                if let range = c.pohRange, let rel = c.pohReliability {
                    line += String(format: " (beams allow %.0f–%.0f, reliability %.2f)", range.lowerBound * 100, range.upperBound * 100, rel)
                }
                if let h0 = c.freezingLevel { line += String(format: ", 0 °C %.2f km", h0 / 1000) }
                if let hhi = c.hhi {
                    line += String(format: "; HHI %.1f", hhi) + (c.hhiRange.map { String(format: " (%.1f–%.1f)", $0.lowerBound, $0.upperBound) } ?? "")
                }
                if let thi = c.thi, let h0 = c.hhiFreezingLevel {
                    line += String(format: ", THI %.1f (0 °C %.2f km, %+.0f)", thi, h0 / 1000, FMIHailIndex.thiOffset(freezingLevel: h0))
                }
                if let e = c.openTop45 {
                    line += String(format: "; open 45 dBZ top in %d column(s): with FMI's extrapolation the highest top %.1f km (%@) → POH %.0f %%, "
                                   + "HHI %.1f, THI %.1f", e.columns, e.echoTop45 / 1000, e.extrapolated ? "extrapolated" : "measured",
                                   e.poh * 100, e.hhi, e.thi)
                }
                if let h0 = c.freezingLevel, FMIHailIndex.applies(siteID: volume.site.id), let caveat = FMIHailIndex.freezingLevelCaveat(h0) {
                    line += " [" + caveat + "]"
                }
                if let h = c.hail {
                    line += String(format: "; MESH %.0f mm (%.0f–%@), POSH %.0f %%, Z(−20 °C) %@, H50 − H−20 %@", h.mesh, h.meshRange.lowerBound,
                                   h.meshRange.upperBound.isInfinite ? "open" : String(format: "%.0f", h.meshRange.upperBound), h.posh * 100,
                                   h.reflectivityAtMinus20.map { $0.isFinite ? String(format: "%.0f dBZ", $0) : "no echo" } ?? "not measured",
                                   h.top50AboveMinus20.map { String(format: "%+.1f km", $0 / 1000) } ?? "—")
                    let phrases = h.sampling.union(h.minus20Sampling).phrases
                    if !phrases.isEmpty { line += " [" + phrases.joined(separator: "; ") + "]" }
                }
                let r = site.distanceAndAzimuth(to: c.centroid.position).distance / 1000
                print(line + String(format: "; %.0f km from the radar", r))
            }
        }
        for line in model.environmentPanelContent(key: key).notes where line.hasPrefix("0 °C within") { print(line) }
        for probe in probes { printProbe(probe, product: product, grid: grid, site: site) }
        guard let maps else { return }
        do {
            try FileManager.default.createDirectory(at: maps, withIntermediateDirectories: true)
            let stamp = ISOTime.string(volume.nominalTime).filter { $0.isNumber }.prefix(12)
            let stem = (volume.site.id.isEmpty ? volume.site.name : volume.site.id) + "_" + stamp
            let when = ISOTime.string(volume.nominalTime)
            let siteName = volume.site.name
            let levels = product.freezingLevelUse.text(0)
            var written: [String] = []
            func write(_ name: String, _ image: CGImage?) throws {
                guard let image else { return }
                let url = maps.appendingPathComponent(stem + "_" + name + ".png")
                try writePNG(image, to: url)
                written.append(url.path)
            }
            let rel = product.pohReliability
            if let renderer, let layer = ProductGridLayer.probabilityOfHail(product, site: volume.site) {
                try write("poh", mapImage(model, layer: layer, product: .poh, reach: reach, renderer: renderer, size: size))
            } else {
                try write("poh", HailMap.draw(values: poh, grid: grid, title: ["POH (Waldvogel; Holleman 2001), \(siteName) \(when)", levels,
                                                                                   "dimmed where the POH reliability is below 0.5"],
                                              scale: HailMap.percent, dim: rel))
            }
            if let rel {
                try write("poh_reliability", HailMap.draw(values: rel, grid: grid, title: ["POH reliability (1 − the POH spread the beams allow), \(siteName) \(when)",
                                                                                           "below 0.5: the tilt spacing and beam width leave more than half the POH scale open"],
                                                          scale: HailMap.reliability, dim: nil, mask: poh.map { $0.isFinite && $0 > 0 }))
            }
            if let x = product.pohExtrapolated, x.contains(where: { !$0.isNaN }) {
                try write("poh_open_top_extrapolated", HailMap.draw(values: x, grid: grid, title: [
                    "POH where the 45 dBZ top is open, extrapolated at 5 dBZ/km (FMI procedure, Saltikoff et al. 2010), \(siteName) \(when)",
                    levels, "an estimate: FMI notes it can overestimate; near the radar the highest beam is low and it can fall far short; "
                    + "blank where the top was measured"], scale: HailMap.percent, dim: nil))
            }
            if field != nil, let one = compute(field: nil, single: used, hail: false)?.probabilityOfHail {
                let diff = zip(poh, one).map { $0.isFinite && $1.isFinite && ($0 > 0 || $1 > 0) ? $0 - $1 : Float.nan }
                try write("poh_field_minus_single", HailMap.draw(values: diff, grid: grid, title: [
                    "POH with the 0 °C height per grid point − POH with one value (\(String(format: "%.2f km", used / 1000))), \(siteName) \(when)",
                    levels], scale: HailMap.difference, dim: nil))
            }
            if let hail = product.hail {
                let note = hail.minus20Use.text(-20)
                if let renderer, let layer = ProductGridLayer.maximumExpectedHailSize(product, site: volume.site) {
                    try write("mesh", mapImage(model, layer: layer, product: .mesh, reach: reach, renderer: renderer, size: size))
                } else {
                    try write("mesh", HailMap.draw(values: hail.mesh, grid: grid, title: ["MESH (Witt et al. 1998, US S-band calibration), \(siteName) \(when)", levels, note,
                                                                                          "dimmed where the beams allow more than a factor of two"],
                                                   scale: HailMap.mesh, dim: hail.meshReliability.map { $0.isFinite ? ($0 < 0.5 ? 0 : 1) : .nan }))
                }
                try write("posh", HailMap.draw(values: hail.posh, grid: grid, title: ["POSH (Witt et al. 1998, US S-band calibration), \(siteName) \(when)", levels, note],
                                               scale: HailMap.percent, dim: nil))
                try write("dbz_minus20", HailMap.draw(values: hail.reflectivityAtMinus20, grid: grid, title: [
                    "Reflectivity at the −20 °C level (Stumpf et al. 2004), \(siteName) \(when)", note,
                    "dimmed: the level lies between two tilts (interpolated)"], scale: HailMap.reflectivity,
                    dim: hail.sampling.map { HailSampling(rawValue: $0).contains(.minus20InGap) ? 0 : 1 }))
                try write("h50_above_minus20", HailMap.draw(values: hail.top50AboveMinus20, grid: grid, title: [
                    "50 dBZ echo top above the −20 °C level (Stumpf et al. 2004), \(siteName) \(when)", note], scale: HailMap.height, dim: nil))
            }
            for path in written { print("hail map: " + path) }
        } catch {
            printError("--hail-maps: \(error.localizedDescription)")
        }
    }
}

extension RenderPNGCommand {
    /// A hail map of the focused viewport's volume as the window draws it (`ViewportContent.hail`: the layer over the
    /// basemap with rings and place names, dimmed below reliability 0.5, the levels in the title strip and the credit),
    /// `size` pixels square over the radar's reach.
    static func mapImage(_ model: ViewerModel, layer: ProductGridLayer, product: HailProduct, reach: Double, renderer: Renderer,
                         size: Int) throws -> CGImage? {
        guard let current = model.current, let inputs = model.hailInputs(key: current.key, volume: current.volume) else { return nil }
        let volume = current.volume
        let site = GeoPoint(latitude: volume.site.latitude, longitude: volume.site.longitude)
        let camera = Camera(centre: site, metresPerPixel: 2 * reach / Double(size) * 1.02)
        var v = Viewport(rect: CGRect(x: 0, y: 0, width: size, height: size), camera: camera, content: .hail(HailParameters(product: product)),
                         title: [Presentation.siteLabel(volume), inputs.quantity.name, Presentation.contentTitle(.hail(HailParameters(product: product)))]
                            .joined(separator: " · "),
                         titleDetail: Presentation.utcStamp(volume.nominalTime) + " · " + ViewerModel.hailSourceNote(inputs, product: product))
        let t = volume.nominalTime, note = ViewerModel.hailSourceNote(inputs, product: product)
        v.titleDetailAlternatives = ([note] + ViewerModel.hailShortNotes(inputs, product: product)).map { Presentation.utcCompactStamp(t) + " · " + $0 }
            + [Presentation.utcStamp(t), Presentation.utcCompactStamp(t)]
        v.productGrids = [layer]
        var scene = Scene(viewports: [v], theme: .dark)
        scene.credit = ExportCredit.make(data: current.attribution, width: Double(size), scale: Double(renderer.uiScale),
                                         overlays: model.hailCredits(key: current.key, volume: volume, product: product),
                                         mapCredit: ExportCredit.mapCredit(of: scene, uiScale: Double(renderer.uiScale)))
        renderer.loadBasemapDetail(for: scene)
        return try renderer.renderImage(scene, width: size, height: size)
    }

    /// The largest column values within 10 km of `probe` (a ground report is a point; the products are 1 km columns
    /// and the report's time and place are approximate).
    static func printProbe(_ probe: LatLon, product: ColumnProducts.Result, grid: GroundGrid, site: LatLon) {
        let (px, py) = site.planeCoordinates(of: probe)
        var points: [Int] = []
        for dy in stride(from: -10_000.0, through: 10_000, by: grid.spacing) {
            for dx in stride(from: -10_000.0, through: 10_000, by: grid.spacing) where dx * dx + dy * dy <= 1e8 {
                if let p = grid.index(x: px + dx, y: py + dy) { points.append(p) }
            }
        }
        func best(_ values: [Float]?) -> (Float, Int)? {
            guard let values else { return nil }
            return points.filter { values[$0].isFinite }.map { (values[$0], $0) }.max { $0.0 < $1.0 }
        }
        var text = String(format: "probe %.3f N %.3f E (%.0f km from the radar), largest within 10 km:", probe.latitude, probe.longitude,
                          (px * px + py * py).squareRoot() / 1000)
        if let (v, p) = best(product.probabilityOfHail) {
            text += String(format: " POH %.0f %%", v * 100)
            if let low = product.pohLow?[p], let high = product.pohHigh?[p] { text += String(format: " (%.0f–%.0f)", low * 100, high * 100) }
        }
        if let h = product.hail {
            if let (v, p) = best(h.mesh) {
                let high = h.shiHigh[p].isInfinite ? "open" : String(format: "%.0f", SevereHail.mesh(shi: Double(h.shiHigh[p])))
                text += String(format: "; MESH %.0f mm (%.0f–%@)", v, SevereHail.mesh(shi: Double(h.shiLow[p])), high)
                let phrases = HailSampling(rawValue: h.sampling[p]).phrases
                if !phrases.isEmpty { text += " [" + phrases.joined(separator: "; ") + "]" }
            }
            if let (v, _) = best(h.posh) { text += String(format: "; POSH %.0f %%", v * 100) }
            if let (v, _) = best(h.reflectivityAtMinus20) { text += String(format: "; Z(−20 °C) %.0f dBZ", v) }
            if let (v, _) = best(h.top50AboveMinus20) { text += String(format: "; H50 − H−20 %+.1f km", v / 1000) }
        }
        print(text)
    }
}

/// Plain product maps on the ground grid (north up, the radar in the centre, rings every 50 km) for checking the
/// column products from the command line.
enum HailMap {
    /// A colour per value (nil: background) and the values the legend shows.
    struct Scale {
        var colour: (Float) -> RGBA8?
        var legend: [(String, Float)]
    }

    static func ramp(_ stops: [(Float, UInt32)], _ v: Float) -> RGBA8 {
        guard let first = stops.first, let last = stops.last else { return RGBA8(0, 0, 0) }
        if v <= first.0 { return RGBA8(hex: first.1, alpha: 255) }
        if v >= last.0 { return RGBA8(hex: last.1, alpha: 255) }
        for k in 0..<(stops.count - 1) where v >= stops[k].0 && v <= stops[k + 1].0 {
            let f = (v - stops[k].0) / max(1e-6, stops[k + 1].0 - stops[k].0)
            let a = RGBA8(hex: stops[k].1, alpha: 255), b = RGBA8(hex: stops[k + 1].1, alpha: 255)
            func mix(_ x: UInt8, _ y: UInt8) -> UInt8 { UInt8(max(0, min(255, (Float(x) + f * (Float(y) - Float(x))).rounded()))) }
            return RGBA8(mix(a.r, b.r), mix(a.g, b.g), mix(a.b, b.b))
        }
        return RGBA8(hex: last.1, alpha: 255)
    }

    static let sequential: [(Float, UInt32)] = [(0, 0x1d3557), (0.25, 0x2a9d8f), (0.5, 0xe9c46a), (0.75, 0xf4a261), (1, 0xe63946)]

    /// 0…1 in 10 % bands (0: background).
    static let percent = Scale(colour: { v in
        guard v.isFinite, v > 0 else { return nil }
        return ramp(sequential, min(1, (v * 10).rounded(.down) / 10 + 0.05))
    }, legend: [("1–10 %", 0.05), ("30 %", 0.35), ("50 %", 0.55), ("70 %", 0.75), ("90–100 %", 0.95)])
    static let reliability = Scale(colour: { v in
        guard v.isFinite else { return nil }
        return v < 0.5 ? ramp([(0, 0x7a1f2b), (0.5, 0xd8572a)], v) : ramp([(0.5, 0x8ab17d), (1, 0x2a9d8f)], v)
    }, legend: [("0", 0), ("0.25", 0.25), ("0.49", 0.49), ("0.5", 0.5), ("0.75", 0.75), ("1", 1)])
    static let difference = Scale(colour: { v in
        guard v.isFinite, abs(v) >= 0.005 else { return nil }
        return ramp([(-0.1, 0x2166ac), (0, 0xf7f7f7), (0.1, 0xb2182b)], v)
    }, legend: [("−10 points", -0.1), ("−5", -0.05), ("+5", 0.05), ("+10 points", 0.1)])
    static let mesh = Scale(colour: { v in
        guard v.isFinite, v >= 1 else { return nil }
        return ramp(sequential, min(1, v / 60))
    }, legend: [("1 mm", 1), ("15", 15), ("30", 30), ("45", 45), ("60+ mm", 60)])
    static let reflectivity = Scale(colour: { v in
        guard v.isFinite, v >= 10 else { return nil }
        return ramp(sequential, min(1, (v - 10) / 55))
    }, legend: [("10 dBZ", 10), ("30", 30), ("45", 45), ("55", 55), ("65 dBZ", 65)])
    static let height = Scale(colour: { v in
        guard v.isFinite else { return nil }
        return ramp([(-4000, 0x2166ac), (0, 0xf7f7f7), (4000, 0xb2182b)], v)
    }, legend: [("−4 km", -4000), ("−2", -2000), ("0", 0), ("+2", 2000), ("+4 km", 4000)])

    /// The map: `values` per grid point coloured by `scale` (nil: background), `dim` < 0.5 drawn at a third of the
    /// colour, `mask` false points left out; a title of up to four lines.
    static func draw(values: [Float], grid: GroundGrid, title: [String], scale: Scale, dim: [Float]?, mask: [Bool]? = nil) -> CGImage? {
        let k = 2, margin = 16, header = 18 * title.count + 12
        let width = grid.nx * k + 2 * margin, height = grid.ny * k + margin + header
        let background = RGBA8(hex: 0x14161a, alpha: 255)
        var pixels = [UInt8](repeating: 0, count: grid.nx * grid.ny * 4)
        for p in 0..<grid.count {
            let row = grid.ny - 1 - p / grid.nx, column = p % grid.nx
            var c = background
            if mask?[p] ?? true, let colour = scale.colour(values[p]) {
                c = colour
                if let d = dim?[p], d.isFinite, d < 0.5 {
                    c = RGBA8(UInt8((Int(c.r) + 2 * Int(background.r)) / 3), UInt8((Int(c.g) + 2 * Int(background.g)) / 3),
                              UInt8((Int(c.b) + 2 * Int(background.b)) / 3))
                }
            }
            let o = (row * grid.nx + column) * 4
            pixels[o] = c.r; pixels[o + 1] = c.g; pixels[o + 2] = c.b; pixels[o + 3] = 255
        }
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let map = CGImage(width: grid.nx, height: grid.ny, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: grid.nx * 4,
                                space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setFillColor(CGColor(red: 0.08, green: 0.09, blue: 0.1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.interpolationQuality = .none
        let frame = CGRect(x: margin, y: margin, width: grid.nx * k, height: grid.ny * k)
        ctx.draw(map, in: frame)
        // Range rings every 50 km and the radar.
        func point(_ x: Double, _ y: Double) -> CGPoint {
            CGPoint(x: Double(margin) + (x - grid.originX) / grid.spacing * Double(k) + Double(k) / 2,
                    y: Double(margin) + (y - grid.originY) / grid.spacing * Double(k) + Double(k) / 2)
        }
        ctx.setStrokeColor(CGColor(gray: 0.6, alpha: 0.5))
        ctx.setLineWidth(1)
        let centre = point(0, 0)
        for r in stride(from: 50_000.0, through: 250_000, by: 50_000) {
            let radius = r / grid.spacing * Double(k)
            ctx.strokeEllipse(in: CGRect(x: centre.x - radius, y: centre.y - radius, width: 2 * radius, height: 2 * radius))
        }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: centre.x - 2, y: centre.y - 2, width: 4, height: 4))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.white]
        for (i, line) in title.enumerated() {
            NSAttributedString(string: line, attributes: attributes)
                .draw(at: NSPoint(x: margin, y: height - 18 * (i + 1) - 2))
        }
        let small: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor.lightGray]
        NSAttributedString(string: "rings every 50 km", attributes: small).draw(at: NSPoint(x: margin + 4, y: margin + 4))
        // Legend, bottom right.
        var x = Double(width - margin - 4)
        for (label, value) in scale.legend.reversed() {
            let text = NSAttributedString(string: label, attributes: small)
            x -= text.size().width + 4
            text.draw(at: NSPoint(x: x, y: Double(margin) + 4))
            x -= 14
            if let c = scale.colour(value) {
                ctx.setFillColor(CGColor(red: CGFloat(c.r) / 255, green: CGFloat(c.g) / 255, blue: CGFloat(c.b) / 255, alpha: 1))
                ctx.fill(CGRect(x: x, y: Double(margin) + 4, width: 12, height: 12))
            }
            x -= 8
        }
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage()
    }
}
