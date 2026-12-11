import Foundation
import RadarMCP
import Testing
@testable import RadarView

/// cross_section_data's grid: a cell printed "x" is not counted as measured (the beam-mode flag's percentage), and a
/// NaN or +inf sample (state "value" without a usable number) is printed "x". Before, those were counted.
@Suite struct SectionValuesTests {
    @Test func unusableValuesAreNotMeasured() {
        let grid: [[Double?]] = [[12.34, nil, -.infinity], [.nan, .infinity, 40]]
        let (values, measured, best) = MCPToolbox.sectionValues(grid)
        #expect(values == [.array([.rounded(12.34, 1), "x", "-"]), .array(["x", "x", .rounded(40, 1)])])
        #expect(measured == 3, "12.3, no echo and 40")
        #expect(best?.v == 40 && best?.r == 1 && best?.c == 2)
        #expect(MCPToolbox.sectionValues([[nil, -.infinity]]).best == nil)
    }
}
