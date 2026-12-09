import CoreGraphics
import Foundation
import Metal

/// High-detail lines from tiles (see `BasemapDetailCache`): coastline and lakes, and per level borders, region
/// borders and rivers, drawn in place of the coarse layers' strips of the same kinds inside the detail coverage when
/// a view is narrower than a level's threshold.
extension Renderer {
    /// Installs the detail tiles (nil removes them). `onTileLoaded` runs on a background thread when a tile becomes
    /// resident: request a frame.
    public func setBasemapDetail(_ source: (any BasemapDetailSource)?, onTileLoaded: @escaping @Sendable () -> Void = {}) {
        basemapDetail = source.map { BasemapDetailCache(source: $0, device: context.device, onLoad: onTileLoaded) }
        detailChoices.removeAll()
    }

    public var hasBasemapDetail: Bool { basemapDetail != nil }

    /// Resident detail tiles and their vertices (statistics).
    public var basemapDetailStatistics: (tiles: Int, vertices: Int, loads: Int) {
        guard let cache = basemapDetail else { return (0, 0, 0) }
        return (cache.residentTileCount, cache.residentVertexCount, cache.loadCount)
    }

    /// Detail tiles requested and still loading in the background (0 when idle).
    public var basemapDetailLoadsPending: Int {
        guard let cache = basemapDetail else { return 0 }
        return cache.isWorking ? max(1, cache.pendingCount) : cache.pendingCount
    }

    /// The detail level each plan viewport draws now (nil: coarse alone), by viewport index.
    public var basemapDetailLevels: [Int: Int] { detailChoices.compactMapValues(\.shown) }

    /// Loads every detail tile `scene` needs now, on this thread (offscreen renders: no frame comes later).
    public func loadBasemapDetail(for scene: Scene) {
        guard let cache = basemapDetail else { return }
        for (index, viewport) in scene.viewports.enumerated() where viewport.overlays.basemap && viewport.content.isPlanView {
            let box = Self.geoBox(of: viewport)
            guard let level = Self.detailLevel(viewport, box: box, source: cache.source, current: nil) else { continue }
            cache.loadNow(cache.source.tiles(level: level, box: box.expanded(by: 0.05)))
            detailChoices[index] = BasemapDetailChoice(target: level, shown: level)
        }
    }

    /// The longitude / latitude box a plan view shows (corners and edge midpoints of its map).
    static func geoBox(of viewport: Viewport) -> GeoBox {
        let r = viewport.mapRect
        var box = GeoBox(minLon: .infinity, minLat: .infinity, maxLon: -.infinity, maxLat: -.infinity)
        for fx in [0.0, 0.5, 1.0] {
            for fy in [0.0, 0.5, 1.0] {
                let p = viewport.camera.geoPoint(atPixel: SIMD2(Double(r.minX) + fx * Double(r.width), Double(r.minY) + fy * Double(r.height)),
                                                 centrePixel: viewport.centrePixel)
                box.minLon = min(box.minLon, p.longitude)
                box.maxLon = max(box.maxLon, p.longitude)
                box.minLat = min(box.minLat, p.latitude)
                box.maxLat = max(box.maxLat, p.latitude)
            }
        }
        return box
    }

    static func detailLevel(_ viewport: Viewport, box: GeoBox, source: any BasemapDetailSource, current: Int?) -> Int? {
        guard source.coverage.intersects(box) else { return nil }
        let widthKm = Double(max(viewport.mapRect.width, viewport.mapRect.height)) * viewport.camera.metresPerPixel / 1000
        return BasemapDetailChoice.level(widthKm: widthKm, widths: source.levelWidths, current: current)
    }

    /// Picks the level of viewport `index` for this frame, queues its missing tiles (and its neighbours'), and returns
    /// the tiles to draw with their level: the new level once all its in-view tiles are resident, the previous one
    /// until then (nil: the coarse basemap alone).
    func detailTiles(_ viewport: Viewport, index: Int) -> (level: Int, tiles: [BasemapDetailCache.Tile])? {
        guard let cache = basemapDetail else { return nil }
        let box = Self.geoBox(of: viewport)
        var choice = detailChoices[index] ?? BasemapDetailChoice()
        choice.target = Self.detailLevel(viewport, box: box, source: cache.source, current: choice.target)
        defer { detailChoices[index] = choice }
        guard let target = choice.target else {
            choice.shown = nil
            return nil
        }
        // A margin: the box of nine samples can fall short of curved view edges.
        let wanted = cache.source.tiles(level: target, box: box.expanded(by: 0.05))
        let ready = cache.resident(wanted)
        cache.request(wanted, inView: true)
        // Prefetch the ring around the view, and the next coarser level for zooming out.
        cache.request(cache.source.tiles(level: target, box: box.expanded(by: 0.5)), inView: false)
        if target > 0 { cache.request(cache.source.tiles(level: target - 1, box: box.expanded(by: 0.05)), inView: false) }
        if ready.complete || choice.shown == target {
            // Panning at a level: tiles entering the view pop in as they arrive (the rest of the map stays).
            choice.shown = target
            return (target, ready.tiles)
        }
        guard let shown = choice.shown else {
            // Coming from the coarse basemap: it stays until every tile in view is in.
            return nil
        }
        // Changing level: the previous one stays until the new one is complete.
        let previous = cache.source.tiles(level: shown, box: box.expanded(by: 0.05))
        let old = cache.resident(previous)
        cache.request(previous, inView: false)
        return (shown, old.tiles)
    }

    /// Detail lines are quieter than the coarse coast (they are many more): thinner and fainter when zoomed out, so
    /// the radar data stays the visual priority. Lakes more so than the coast; rivers and region borders (dense
    /// networks of minor lines) most; country borders stay prominent (few, and they matter for orientation).
    static func detailStyle(_ style: BasemapLineStyle, kind: BasemapLineKind, level: Int) -> BasemapLineStyle {
        var s = style
        let (alpha, width, casing): (Double, Double, Double)
        switch (kind, level) {
        case (.lake, 0): (alpha, width, casing) = (0.45, 0.75, 0)
        case (.lake, 1): (alpha, width, casing) = (0.55, 0.8, 0)
        case (.lake, _): (alpha, width, casing) = (0.75, 1.0, 0.5)
        case (.river, 0): (alpha, width, casing) = (0.5, 0.8, 0)
        case (.river, 1): (alpha, width, casing) = (0.65, 0.9, 0)
        case (.river, _): (alpha, width, casing) = (0.8, 1.0, 0)
        case (.regionBorder, 0): (alpha, width, casing) = (0.6, 0.9, 0)
        case (.regionBorder, 1): (alpha, width, casing) = (0.75, 1.0, 0)
        case (.regionBorder, _): (alpha, width, casing) = (0.9, 1.1, 0)
        case (.border, 0): (alpha, width, casing) = (0.85, 0.9, 0.5)
        case (.border, _): (alpha, width, casing) = (1.0, 1.0, 0.75)
        case (_, 0): (alpha, width, casing) = (0.65, 0.75, 0.4)
        case (_, 1): (alpha, width, casing) = (0.8, 0.85, 0.5)
        default: (alpha, width, casing) = (0.95, 1.0, 0.75)
        }
        s.color = s.color.withAlpha(UInt8((Double(s.color.a) * alpha).rounded()))
        s.casingColor = s.casingColor.withAlpha(UInt8((Double(s.casingColor.a) * alpha).rounded()))
        s.width *= width
        s.casing = min(s.casing, casing)
        return s
    }
}
