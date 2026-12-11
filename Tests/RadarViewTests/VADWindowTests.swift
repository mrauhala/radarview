import Foundation
import Testing
@testable import RadarView

/// vad_profile(time=10:00Z, image=true) drew the time–height plot for 10:30–11:25 (the latest columns): the window
/// now centres on the volume asked for.
struct VADWindowTests {
    @Test func windowCentresOnTheShownVolume() {
        let t0 = Date(timeIntervalSince1970: 1_500_368_400)   // 2017-07-18 09:00Z
        let times = (0..<30).map { t0.addingTimeInterval(Double($0) * 300) }   // 09:00 … 11:25
        let tenOClock = times[12]
        let window = AnalysisCharts.vadWindow(times, current: tenOClock, columns: 12)
        #expect(window.count == 12 && window.contains(12) && window == Array(6..<18))
        // Near either end: kept inside the series.
        #expect(AnalysisCharts.vadWindow(times, current: times[1], columns: 12) == Array(0..<12))
        #expect(AnalysisCharts.vadWindow(times, current: times[29], columns: 12) == Array(18..<30))
        // Not among them: the latest; fewer volumes than columns: all.
        #expect(AnalysisCharts.vadWindow(times, current: nil, columns: 12) == Array(18..<30))
        #expect(AnalysisCharts.vadWindow(Array(times.prefix(5)), current: times[2], columns: 12) == Array(0..<5))
    }
}
