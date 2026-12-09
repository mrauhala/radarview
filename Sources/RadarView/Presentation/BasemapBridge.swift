import Foundation
import RadarData
import RadarRender

/// Converts RadarData's basemap into the renderer's types (RadarRender does not depend on RadarData).
enum BasemapBridge {
    struct Converted: Sendable {
        var polylines: [BasemapPolylines]
        var labels: [BasemapLabel]
        /// The high-detail lines (nil when the file is missing: the coarse map alone).
        var detail: DetailSource?
    }

    /// Loads the bundled basemap and maps the detail file. Synchronous file read; call off the main thread.
    /// `includingFinePlaces` false: only `basemap.bin`'s places, what the first frame needs (the window adds the fine
    /// tier after it with `allLabels`).
    nonisolated static func load(includingFinePlaces: Bool = true) throws -> Converted {
        let data = try Basemap.load()
        let polylines = data.layers.compactMap { layer -> BasemapPolylines? in
            guard let kind = BasemapLineKind(rawValue: layer.kind.rawValue) else { return nil }
            return BasemapPolylines(kind: kind, vertices: layer.vertices, strips: layer.strips,
                                    detailCoveredStrips: layer.detailCoveredStrips,
                                    chunks: layer.chunks.map {
                                        BasemapPolylineChunk(strips: $0.strips, capCentre: $0.capCentre, capRadius: $0.capRadius)
                                    })
        }
        let labels = labels(of: includingFinePlaces ? Basemap.bundledPlaces : data.places)
        let detail = (try? Basemap.loadDetail()).map(DetailSource.init)
        return Converted(polylines: polylines, labels: labels, detail: detail)
    }

    /// Every bundled place name, the fine tier's included, ready for `Renderer.setBasemapLabels`. Call off the main
    /// thread (reads `basemap-places.bin`, a few tens of milliseconds).
    nonisolated static func allLabels() -> PreparedBasemapLabels {
        PreparedBasemapLabels(labels(of: Basemap.bundledPlaces))
    }

    nonisolated private static func labels(of places: [BasemapPlace]) -> [BasemapLabel] {
        places.map {
            BasemapLabel(name: $0.name, longitude: $0.longitude, latitude: $0.latitude, rank: $0.rank, isWater: $0.kind == .water)
        }
    }

    /// `BasemapDetail` as the renderer's tile source.
    struct DetailSource: BasemapDetailSource {
        let detail: BasemapDetail

        var levelWidths: [Double] { detail.levels.map(\.maxViewWidthKm) }

        /// Computed once: the frame path asks every frame.
        let levelKinds: [Set<BasemapLineKind>]

        init(detail: BasemapDetail) {
            self.detail = detail
            levelKinds = detail.levels.map { level in Set(level.kinds.compactMap { BasemapLineKind(rawValue: $0.rawValue) }) }
        }

        /// One line per level (diagnostics).
        var levelSummary: [String] {
            detail.levels.map {
                String(format: "L%d < %.0f km: tolerance %.0f m (lakes %.0f m, borders %.0f m, rivers %.0f m), tiles %.3f° × %.3f° (%d × %d), %d vertices; %@",
                       $0.index, $0.maxViewWidthKm, $0.toleranceMeters, $0.lakeToleranceMeters, $0.borderToleranceMeters,
                       $0.riverToleranceMeters, $0.tileWidth, $0.tileHeight, $0.columns, $0.rows, $0.vertexCount,
                       $0.kinds.map(\.rawValue).sorted().joined(separator: ", "))
            }
        }

        var coverage: GeoBox {
            let c = detail.coverage
            return GeoBox(minLon: c.minLon, minLat: c.minLat, maxLon: c.maxLon, maxLat: c.maxLat)
        }

        func tiles(level: Int, box: GeoBox) -> [BasemapTileKey] {
            detail.tiles(level: level, minLon: box.minLon, minLat: box.minLat, maxLon: box.maxLon, maxLat: box.maxLat)
                .map { BasemapTileKey(level: $0.level, x: $0.x, y: $0.y) }
        }

        func polylines(of tile: BasemapTileKey) -> [BasemapPolylines] {
            detail.layers(for: BasemapTileID(level: tile.level, x: tile.x, y: tile.y)).compactMap { layer in
                guard let kind = BasemapLineKind(rawValue: layer.kind.rawValue) else { return nil }
                return BasemapPolylines(kind: kind, vertices: layer.vertices, strips: layer.strips)
            }
        }
    }
}
