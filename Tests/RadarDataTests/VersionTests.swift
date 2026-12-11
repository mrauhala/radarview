import Foundation
import RadarData
import Testing

struct VersionTests {
    /// One constant: three numeric parts, and the User-Agent is "RadarView/<version>" with nothing else in it.
    @Test func versionAndUserAgent() {
        let parts = RadarViewVersion.current.split(separator: ".")
        #expect(parts.count == 3 && parts.allSatisfy { Int($0) != nil })
        #expect(RadarHTTP.userAgent == "RadarView/" + RadarViewVersion.current)
        #expect(RadarHTTP.makeConfiguration().httpAdditionalHeaders?["User-Agent"] as? String == RadarHTTP.userAgent)
    }
}
