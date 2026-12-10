import Foundation
import RadarCore
import RadarModel
import RadarRender

/// Column products (`ColumnProducts.Result`) as product grids over a plan view, with their per-point reliability.
/// Nothing in the window draws one yet: a POH view or overlay would put the layer in `Viewport.productGrids`.
extension ProductGridLayer {
    /// POH in % (points without hail, NaN or 0, draw nothing), dimmed (or hatched) where `pohReliability` is below
    /// 0.5: the tilt spacing and beam width leave more than half the POH scale open there. nil without POH.
    static func probabilityOfHail(_ result: ColumnProducts.Result, site: RadarSite,
                                  style: LowReliabilityStyle = .dim(strength: 0.7)) -> ProductGridLayer? {
        guard let poh = result.probabilityOfHail else { return nil }
        let g = result.grid
        let values = poh.map { $0.isFinite && $0 > 0 ? $0 * 100 : Float.nan }
        guard let grid = ProductGrid(site: GeoPoint(latitude: site.latitude, longitude: site.longitude), spacing: g.spacing,
                                     nx: g.nx, ny: g.ny, originX: g.originX, originY: g.originY, values: values,
                                     reliability: result.pohReliability) else { return nil }
        return ProductGridLayer(grid: grid, scale: VolumeColorScales.probabilityOfHail, lowReliability: style)
    }
}
