import Foundation
import RadarData
import Testing

/// `IRISFileName`: parsing `<YYYYMMDDHHMM>_<SITE>.<TASK>.raw` and grouping files into volumes. Made-up sites.
@Suite("IRIS file names")
struct IRISFileNameTests {
    @Test func parsesTheParts() throws {
        let name = try #require(IRISFileName("202505201215_ABC.SCAN_C.raw"))
        #expect(name.time == Date(timeIntervalSince1970: 1_747_743_300))
        #expect(name.site == "ABC" && name.task == "SCAN_C")
        #expect(name.family == "SCAN" && name.member == "C")

        let single = try #require(IRISFileName("200410201005_XYZ.WIDEX.RAW"))
        #expect(single.family == "WIDEX" && single.member == nil)
        let rhi = try #require(IRISFileName("202505201210_ABC.WIDE.raw"))
        #expect(rhi.family == "WIDE" && rhi.member == nil)

        for bad in ["202505201215_ABC.SCAN_C.h5", "20250520121_ABC.SCAN_C.raw", "202505201215ABC.SCAN_C.raw",
                    "202505201215_ABC.raw", "202505201260_ABC.SCAN_C.raw", "202505201215_A/B.SCAN_C.raw", ".raw"] {
            #expect(IRISFileName(bad) == nil, "\(bad)")
        }
    }

    @Test func groupsVolumesByTimeSiteAndFamily() {
        let names = [
            "202505201215_ABC.SCAN_B.raw", "202505201215_ABC.SCAN_A.raw", "202505201215_DEF.SCAN_A.raw",
            "202505201210_ABC.WIDE.raw", "202505201215_ABC.LOW_A.raw", "202505201230_ABC.SCAN_A.raw",
            "notes.txt", "202505201215_ABC.SCAN_M.raw", "199903150000_XYZ.LONG_C.raw", "199903150000_XYZ.LONG_A.raw",
        ]
        let groups = IRISFileName.groupVolumes(names) { $0 }
        #expect(groups == [
            ["202505201215_ABC.SCAN_A.raw", "202505201215_ABC.SCAN_B.raw", "202505201215_ABC.SCAN_M.raw"],
            ["202505201215_DEF.SCAN_A.raw"],
            ["202505201210_ABC.WIDE.raw"],
            ["202505201215_ABC.LOW_A.raw"],
            ["202505201230_ABC.SCAN_A.raw"],
            ["notes.txt"],
            ["199903150000_XYZ.LONG_A.raw", "199903150000_XYZ.LONG_C.raw"],
        ])
    }

    @Test func localVolumeReferences() throws {
        let urls = ["202505201215_ABC.SCAN_B.raw", "202505201215_ABC.SCAN_A.raw", "volume.h5"]
            .map { URL(fileURLWithPath: "/data/" + $0) }
        let references = VolumeReference.localVolumes(urls)
        #expect(references.count == 2)
        let volume = references[0]
        #expect(volume.isMultiPart)
        #expect(volume.allParts.map(\.url.lastPathComponent) == ["202505201215_ABC.SCAN_A.raw", "202505201215_ABC.SCAN_B.raw"])
        #expect(volume.nominalTime == Date(timeIntervalSince1970: 1_747_743_300))
        #expect(volume.siteID == "abc")
        #expect(!references[1].isMultiPart && references[1].url.lastPathComponent == "volume.h5")
    }
}
