import Foundation
import RadarData
import Testing
@testable import RadarView

/// `VolumeLoader.sourceSiteID`: the id a source gave a volume reaches the reader's volume (IRIS files carry none of
/// their own); files opened directly keep the id their file gives. Made-up ids.
@Suite("Source site id")
struct SourceSiteIDTests {
    @Test func sourcesGiveTheirIDLocalFilesDoNot() {
        let local = VolumeReference.local([URL(fileURLWithPath: "/data/a.raw"), URL(fileURLWithPath: "/data/b.raw")],
                                          siteID: "abc", nominalTime: Date(timeIntervalSince1970: 0))
        #expect(VolumeLoader.sourceSiteID(local) == "")
        let listed = VolumeReference(sourceID: "my-archive", siteID: "xxabc", nominalTime: Date(timeIntervalSince1970: 0),
                                     url: URL(fileURLWithPath: "/archive/a.raw"))
        #expect(VolumeLoader.sourceSiteID(listed) == "xxabc")
    }
}
