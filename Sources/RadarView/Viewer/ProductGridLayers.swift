import Foundation
import RadarCore
import RadarModel
import RadarRender

/// Column products (`ColumnProducts.Result`) as product grids over a plan view, with their per-point reliability.
/// The hail maps (`ViewportContent.hail`, `HailMapStore`) put them in `Viewport.productGrids`.
extension ProductGridLayer {
    /// POH in % (points without hail, NaN or 0, draw nothing), dimmed (or hatched) where `pohReliability` is below
    /// 0.5: the tilt spacing and beam width leave more than half the POH scale open there. nil without POH.
    nonisolated static func probabilityOfHail(_ result: ColumnProducts.Result, site: RadarSite,
                                              style: LowReliabilityStyle = .dim(strength: 0.7)) -> ProductGridLayer? {
        guard let poh = result.probabilityOfHail else { return nil }
        let g = result.grid
        let values = poh.map { $0.isFinite && $0 > 0 ? $0 * 100 : Float.nan }
        guard let grid = ProductGrid(site: GeoPoint(latitude: site.latitude, longitude: site.longitude), spacing: g.spacing,
                                     nx: g.nx, ny: g.ny, originX: g.originX, originY: g.originY, values: values,
                                     reliability: result.pohReliability) else { return nil }
        return ProductGridLayer(grid: grid, scale: VolumeColorScales.probabilityOfHail, lowReliability: style)
    }

    /// MESH in mm (Witt et al. 1998; points below 1 mm, or NaN, draw nothing), dimmed (or hatched) where its
    /// reliability `HailIndices.meshReliability` (the lowest over the highest MESH the beams allow; 0 when the highest
    /// beam still has hail flux, so MESH is a lower bound) is below 0.5: the beams allow more than a factor of two,
    /// as `--hail-maps` draws it. nil without the hail indices (no −20 °C height).
    nonisolated static func maximumExpectedHailSize(_ result: ColumnProducts.Result, site: RadarSite,
                                                    style: LowReliabilityStyle = .dim(strength: 0.7)) -> ProductGridLayer? {
        guard let hail = result.hail else { return nil }
        let g = result.grid
        let values = hail.mesh.map { $0.isFinite && $0 >= 1 ? $0 : Float.nan }
        guard let grid = ProductGrid(site: GeoPoint(latitude: site.latitude, longitude: site.longitude), spacing: g.spacing,
                                     nx: g.nx, ny: g.ny, originX: g.originX, originY: g.originY, values: values,
                                     reliability: hail.meshReliability) else { return nil }
        return ProductGridLayer(grid: grid, scale: VolumeColorScales.mesh, lowReliability: style)
    }
}
