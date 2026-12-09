import Foundation
import Testing
@testable import RadarData

private func utc(_ y: Int, _ mo: Int, _ d: Int, _ h: Int = 0, _ mi: Int = 0) -> Date {
    UTC.calendar.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi)) ?? .distantPast
}

@Suite struct KeyParsingTests {
    @Test func compactTimestampIsUTC() {
        #expect(UTC.date(compact: "202612081810") == utc(2026, 12, 8, 18, 10))
        #expect(UTC.date(compact: "202612081810")?.timeIntervalSince1970 == 1_796_753_400)
        #expect(UTC.date(compact: "20261208181") == nil)
        #expect(UTC.date(compact: "2026120818100") == nil)
        #expect(UTC.date(compact: "20261308 810") == nil)
        #expect(UTC.date(compact: "202602301200") == nil)   // 30 February
        #expect(UTC.date(compact: "202612082460") == nil)
    }

    @Test func fmiKey() throws {
        let parsed = try #require(FMISource.parseKey("2026/12/08/fivih/202612081810_fivih_PVOL.h5"))
        #expect(parsed.siteID == "fivih")
        #expect(parsed.nominalTime == utc(2026, 12, 8, 18, 10))

        let reference = try #require(FMISource.reference(forKey: "2026/12/08/fivih/202612081810_fivih_PVOL.h5",
                                                          size: 17_545_233))
        #expect(reference.url.absoluteString ==
                "https://fmi-opendata-radar-volume-hdf5.s3.eu-west-1.amazonaws.com/2026/12/08/fivih/202612081810_fivih_PVOL.h5")
        #expect(reference.id == reference.url.absoluteString)
        #expect(reference.sourceID == "fmi")
        #expect(reference.byteCount == 17_545_233)
        #expect(reference.label == "")
    }

    @Test(arguments: [
        "2026/12/08/fivih/202612081810_fivih_PVOL.h5.tmp",
        "2026/12/08/fivih/202612081810_fivih_SCAN.h5",
        "2026/12/08/fivih/202612081810_fikor_PVOL.h5",      // folder and file disagree on the site
        "2026/12/09/fivih/202612081810_fivih_PVOL.h5",      // folder and file disagree on the day
        "2026/12/08/fivih/",
        "2026/12/08/fivih/README.txt",
        "2026/12/08/202612081810_fivih_PVOL.h5",
        "x/2026/12/08/fivih/202612081810_fivih_PVOL.h5",
        "2026/12/08/FIVIH/202612081810_FIVIH_PVOL.h5",
        "2026/12/08/fivih/2026120818_fivih_PVOL.h5",
    ])
    func fmiKeyRejectsOthers(_ key: String) {
        #expect(FMISource.parseKey(key) == nil)
    }

    @Test func dayCoverage() {
        let interval = DateInterval(start: utc(2026, 12, 7, 23, 30), end: utc(2026, 12, 9, 0, 0))
        #expect(FMISource.utcDays(covering: interval) == [utc(2026, 12, 7), utc(2026, 12, 8), utc(2026, 12, 9)])
        #expect(UTC.dayPath(utc(2026, 1, 2, 23, 59)) == "2026/01/02")
        #expect(UTC.iso8601(utc(2026, 12, 8, 18, 10)) == "2026-12-08T18:10:00Z")
    }

    @Test func queryEncoding() throws {
        let url = try RadarHTTP.url("https://example.test/", query: [("prefix", "2026/12/08/fivih/"),
                                                                      ("continuation-token", "a+b/c=")])
        #expect(url.absoluteString ==
                "https://example.test/?prefix=2026%2F12%2F08%2Ffivih%2F&continuation-token=a%2Bb%2Fc%3D")
    }

    @Test func cachePathComponents() {
        #expect(VolumeStore.pathComponent("fivih") == "fivih")
        #expect(VolumeStore.pathComponent("../etc") == ".._etc")
        #expect(VolumeStore.pathComponent("..") == "unknown")
        #expect(VolumeStore.pathComponent("") == "unknown")
        #expect(VolumeStore.pathComponent("a/b c") == "a_b_c")
    }
}

@Suite struct S3ListingTests {
    static let sample = """
    <?xml version="1.0" encoding="UTF-8"?>
    <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>fmi-opendata-radar-volume-hdf5</Name>\
    <Prefix>2026/12/08/fivih/</Prefix><NextContinuationToken>1WR1yDZa6j/pmca+M1x0=</NextContinuationToken>\
    <KeyCount>3</KeyCount><MaxKeys>3</MaxKeys><IsTruncated>true</IsTruncated>\
    <Contents><Key>2026/12/08/fivih/202612080005_fivih_PVOL.h5</Key><LastModified>2026-12-08T00:10:54.000Z</LastModified>\
    <ETag>&quot;b9032c46ba33a8036a1e86b872d0caf7-3&quot;</ETag><Size>17695950</Size><StorageClass>STANDARD</StorageClass></Contents>\
    <Contents><Key>2026/12/08/fivih/202612080000_fivih_PVOL.h5</Key><LastModified>2026-12-08T00:05:56.000Z</LastModified>\
    <ETag>&quot;de6fa9fdd2921d679fbf916cd9ad8e72-3&quot;</ETag><Size>17545233</Size><StorageClass>STANDARD</StorageClass></Contents>\
    <Contents><Key>2026/12/08/fivih/notes &amp; things.txt</Key><Size>12</Size></Contents>\
    </ListBucketResult>
    """

    @Test func parsesPage() throws {
        let page = try S3ListingParser.parse(Data(Self.sample.utf8))
        #expect(page.isTruncated)
        #expect(page.nextContinuationToken == "1WR1yDZa6j/pmca+M1x0=")
        #expect(page.objects.map(\.key) == [
            "2026/12/08/fivih/202612080005_fivih_PVOL.h5",
            "2026/12/08/fivih/202612080000_fivih_PVOL.h5",
            "2026/12/08/fivih/notes & things.txt",
        ])
        #expect(page.objects.map(\.size) == [17_695_950, 17_545_233, 12])
    }

    @Test func parsesEmptyFinalPage() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Name>b</Name><Prefix>2030/01/01/fivih/</Prefix>\
        <KeyCount>0</KeyCount><MaxKeys>1000</MaxKeys><IsTruncated>false</IsTruncated></ListBucketResult>
        """
        let page = try S3ListingParser.parse(Data(xml.utf8))
        #expect(page.objects.isEmpty)
        #expect(!page.isTruncated)
        #expect(page.nextContinuationToken == nil)
    }

    @Test func rejectsErrorsAndGarbage() {
        let error = """
        <?xml version="1.0" encoding="UTF-8"?><Error><Code>AccessDenied</Code><Message>Access Denied</Message></Error>
        """
        #expect(throws: RadarDataError.self) { try S3ListingParser.parse(Data(error.utf8)) }
        #expect(throws: RadarDataError.self) { try S3ListingParser.parse(Data("<ListBucketResult><Contents>".utf8)) }
        #expect(throws: RadarDataError.self) { try S3ListingParser.parse(Data("{}".utf8)) }
    }
}

@Suite struct DMIParsingTests {
    static let sample = """
    {"type":"FeatureCollection","features":[{"type":"Feature","stac_version":"1.0.0","collection":"volume",\
    "id":"dkbor_202612081810.vol.h5","properties":{"datetime":"2026-12-08T18:10:00Z",\
    "created":"2026-12-08T18:23:07.514Z","scanType":"fullRange","stationId":"06194"},\
    "asset":{"data":{"type":"application/x-hdf5",\
    "href":"https://opendataapi.dmi.dk/v1/radardata/download/dkbor_202612081810.vol.h5"}}}],"numberReturned":1}
    """

    @Test func parsesTrimmedRealExample() throws {
        let page = try DMISource.parseItems(Data(Self.sample.utf8))
        #expect(page.returned == 1)
        let reference = try #require(page.references.first)
        #expect(reference.sourceID == "dmi")
        #expect(reference.siteID == "dkbor")   // derived from stationId 06194
        #expect(reference.nominalTime == utc(2026, 12, 8, 18, 10))
        #expect(reference.label == "fullRange")
        #expect(reference.url.absoluteString ==
                "https://opendataapi.dmi.dk/v1/radardata/download/dkbor_202612081810.vol.h5")
        #expect(reference.id == reference.url.absoluteString)
        #expect(reference.byteCount == nil)
    }

    @Test func skipsUnusableFeaturesButKeepsTheRest() throws {
        let json = """
        {"type":"FeatureCollection","features":[
          {"type":"Feature","properties":{"datetime":"2026-12-08T18:05:00Z","scanType":"doppler","stationId":"06194"},
           "asset":{"data":{"href":"https://opendataapi.dmi.dk/v1/radardata/download/dkbor_202612081805.vol.h5"}}},
          {"type":"Feature","properties":{"datetime":"not a date","stationId":"06194"},
           "asset":{"data":{"href":"https://opendataapi.dmi.dk/v1/radardata/download/x.h5"}}},
          {"type":"Feature","properties":{"datetime":"2026-12-08T18:00:00Z","stationId":"06194"},
           "asset":{"data":{"href":"http://insecure.example/x.h5"}}},
          {"type":"Feature","properties":{"datetime":"2026-12-08T17:55:00Z","stationId":"06194"}},
          {"type":"Feature","geometry":null},
          {"type":"Feature","properties":{"datetime":"2026-12-08T17:50:00.000Z","stationId":"06194"},
           "assets":{"data":{"href":"https://opendataapi.dmi.dk/v1/radardata/download/dkbor_202612081750.vol.h5"}}}
        ],"numberReturned":6}
        """
        let page = try DMISource.parseItems(Data(json.utf8), siteID: "dkbor")
        #expect(page.returned == 6)
        #expect(page.references.map(\.nominalTime) == [utc(2026, 12, 8, 18, 5), utc(2026, 12, 8, 17, 50)])
        #expect(page.references.map(\.label) == ["doppler", ""])
    }

    @Test func rejectsNonCollections() {
        #expect(throws: RadarDataError.self) { try DMISource.parseItems(Data("[]".utf8)) }
        #expect(throws: RadarDataError.self) { try DMISource.parseItems(Data("<html>".utf8)) }
    }

    @Test func stationMapCoversSiteTable() throws {
        for site in DMISource.siteTable {
            #expect(try DMISource.stationID(for: site.id).count == 5)
        }
        #expect(throws: RadarDataError.self) { try DMISource.stationID(for: "fivih") }
    }
}
