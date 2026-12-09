import Foundation
import RadarModel
import Testing
@testable import RadarData

/// A source with fixed sites that lists one volume every 5 minutes in any range (no network).
private struct FakeSource: RadarSource {
    let id: String
    let name: String
    let attribution = "test"
    let siteList: [RadarSite]
    var labels: [String] = [""]

    func sites() async throws -> [RadarSite] { siteList }

    func volumes(site: RadarSite, in interval: DateInterval) async throws -> [VolumeReference] {
        var out: [VolumeReference] = []
        var t = Date(timeIntervalSince1970: (interval.start.timeIntervalSince1970 / 300).rounded(.up) * 300)
        var n = 0
        while t <= interval.end {
            let label = labels[n % labels.count]
            out.append(VolumeReference(sourceID: id, siteID: site.id, nominalTime: t,
                                       url: URL(string: "https://example.test/\(site.id)/\(Int(t.timeIntervalSince1970))\(label).h5")!,
                                       label: label))
            t = t.addingTimeInterval(300)
            n += 1
        }
        return out
    }

    func latestVolumes(site: RadarSite, count: Int) async throws -> [VolumeReference] { [] }
}

private let utajarvi = RadarSite(id: "fiuta", name: "Utajärvi", latitude: 64.775, longitude: 26.319, height: 0)
private let vihti = RadarSite(id: "fivih", name: "Vihti", latitude: 60.556, longitude: 24.496, height: 0)
private let kiruna = RadarSite(id: "sekrn", name: "Kiruna", latitude: 67.7088, longitude: 20.6178, height: 647)
private let fmi = FakeSource(id: "fmi", name: "FMI", siteList: [utajarvi, vihti])
private let smhi = FakeSource(id: "smhi", name: "SMHI", siteList: [kiruna])
private let meteoGate = FakeSource(id: "meteogate", name: "MeteoGate", siteList: [utajarvi, vihti, kiruna])
private let places = [
    BasemapPlace(name: "Oulu", longitude: 25.47, latitude: 65.01, rank: 3),
    BasemapPlace(name: "Helsinki", longitude: 24.94, latitude: 60.17, rank: 0),
    BasemapPlace(name: "Lisbon", longitude: -9.14, latitude: 38.72, rank: 0),
]

@Suite struct EventTimeTests {
    let now = utcDate(2026, 12, 9, 12, 0)

    @Test func formats() {
        #expect(EventTime.parse("2021-06-21T11:30Z", relativeTo: nil, now: now) == utcDate(2021, 6, 21, 11, 30))
        #expect(EventTime.parse("2021-06-21T11:30:15Z", relativeTo: nil, now: now) == utcDate(2021, 6, 21, 11, 30, 15))
        #expect(EventTime.parse("2021-06-21 11:30", relativeTo: nil, now: now) == utcDate(2021, 6, 21, 11, 30))
        #expect(EventTime.parse("2021-06-21T14:30+03:00", relativeTo: nil, now: now) == utcDate(2021, 6, 21, 11, 30))
        #expect(EventTime.parse("202106211130", relativeTo: nil, now: now) == utcDate(2021, 6, 21, 11, 30))
        #expect(EventTime.parse("20210621T1130", relativeTo: nil, now: now) == utcDate(2021, 6, 21, 11, 30))
        #expect(EventTime.parse("now", relativeTo: nil, now: now) == now)
        #expect(EventTime.parse("now-90m", relativeTo: nil, now: now) == utcDate(2026, 12, 9, 10, 30))
        #expect(EventTime.parse("now-2h", relativeTo: nil, now: now) == utcDate(2026, 12, 9, 10, 0))
        #expect(EventTime.parse("2021-06-21", relativeTo: nil, now: now) == utcDate(2021, 6, 21))
        #expect(EventTime.parse("2021-06-21", relativeTo: nil, now: now, isEnd: true) == utcDate(2021, 6, 22))
    }

    @Test func timeOfDayEndFollowsTheStart() {
        let start = utcDate(2021, 6, 21, 11, 30)
        #expect(EventTime.parse("11:50", relativeTo: start, now: now) == utcDate(2021, 6, 21, 11, 50))
        #expect(EventTime.parse("01:10Z", relativeTo: start, now: now) == utcDate(2021, 6, 22, 1, 10), "earlier: next day")
        #expect(EventTime.parse("11:50", relativeTo: nil, now: now) == nil, "a start needs a date")
    }

    @Test func rejectsNonsense() {
        for bad in ["", "yesterday", "2021-13-01T00:00Z", "2021-02-30T00:00Z", "25:00", "20211301", "now-5x"] {
            #expect(EventTime.parse(bad, relativeTo: utcDate(2021, 1, 1), now: now) == nil, "\(bad)")
        }
    }
}

@Suite struct EventRequestTests {
    @Test func parsesTheCommandLineForm() throws {
        let request = try EventRequest.parse("fmi,fiuta,2021-06-21T11:30Z,11:50")
        #expect(request.source == "fmi" && request.place == "fiuta" && request.options.isEmpty)
        #expect(request.start == utcDate(2021, 6, 21, 11, 30) && request.end == utcDate(2021, 6, 21, 11, 50))
        let dwd = try EventRequest.parse("dwd:basic+precip, Isen ,202612081200,202612081230")
        #expect(dwd.source == "dwd" && dwd.options == ["basic", "precip"] && dwd.place == "Isen")
        let any = try EventRequest.parse("any,Oulu,now-1h,now", now: utcDate(2026, 12, 9, 12))
        #expect(any.source == nil && any.end == utcDate(2026, 12, 9, 12))
        // Round trip.
        #expect(try EventRequest.parse(dwd.commandLineForm) == dwd)
    }

    @Test func reportsWhatIsWrong() {
        #expect(throws: EventError.malformed("expected source,site,start,end (got 3 fields)")) {
            try EventRequest.parse("fmi,fiuta,202106211130")
        }
        #expect(throws: EventError.badTime("soon")) { try EventRequest.parse("fmi,fiuta,soon,now") }
        #expect(throws: EventError.malformed("no site or place given")) { try EventRequest.parse("fmi,,now-1h,now") }
    }

    @Test func requestIsCodable() throws {
        let request = EventRequest(source: "fmi", place: "fiuta", start: utcDate(2021, 6, 21, 11, 30),
                                   end: utcDate(2021, 6, 21, 11, 50), options: ["x"])
        let data = try JSONEncoder().encode(request)
        #expect(try JSONDecoder().decode(EventRequest.self, from: data) == request)
    }
}

@Suite struct EventPlannerTests {
    let now = utcDate(2026, 12, 9, 12, 0)

    private func plan(_ text: String, sources: [any RadarSource] = [fmi, smhi, meteoGate]) async throws -> EventPlan {
        try await EventPlanner.plan(try EventRequest.parse(text, now: now), now: now, sources: sources, places: places)
    }

    @Test func resolvesIdNameCoordinatesAndPlaces() async throws {
        let byID = try await plan("fmi,fiuta,2021-06-21T11:30Z,11:50")
        #expect(byID.site.id == "fiuta" && byID.source.id == "fmi" && byID.resolution == "fiuta (Utajärvi)")
        let byName = try await plan("any,utajarvi,2021-06-21T11:30Z,11:50")
        #expect(byName.site.id == "fiuta" && byName.source.id == "fmi", "diacritics folded; FMI preferred over MeteoGate")
        let byPlace = try await plan("any,Oulu,2021-06-21T11:30Z,11:50")
        #expect(byPlace.site.id == "fiuta" && byPlace.resolution.hasSuffix("km from Oulu"))
        let byPoint = try await plan("any,60.3 24.8,2021-06-21T11:30Z,11:50")
        #expect(byPoint.site.id == "fivih")
        let viaMeteoGate = try await plan("meteogate,Helsinki,now-1h,now")
        #expect(viaMeteoGate.source.id == "meteogate" && viaMeteoGate.site.id == "fivih")
    }

    @Test func unknownAndUncoveredPlaces() async throws {
        await #expect(throws: EventError.noRadarNearby("Lisbon", kilometres: 250)) {
            _ = try await plan("any,Lisbon,2021-06-21T11:30Z,11:50")
        }
        do {
            _ = try await plan("fmi,Utaj-nowhere,2021-06-21T11:30Z,11:50")
            Issue.record("expected an error")
        } catch let EventError.unknownPlace(place, suggestions) {
            #expect(place == "Utaj-nowhere" && suggestions.contains("Utajärvi (fiuta)"))
        }
        await #expect(throws: EventError.unknownSource("xyz")) { _ = try await plan("xyz,fiuta,now-1h,now") }
        await #expect(throws: EventError.emptyRange) { _ = try await plan("fmi,fiuta,2021-06-21T11:30Z,2021-06-21T11:00Z") }
    }

    @Test func retentionIsHonest() async throws {
        // SMHI keeps 24 hours: a 2021 range is refused with the reason.
        do {
            _ = try await plan("smhi,sekrn,2021-06-21T11:30Z,11:50")
            Issue.record("expected an error")
        } catch let EventError.outsideRetention(reason) {
            #expect(reason.contains("last 24 hours"))
        }
        // Partly inside: listed, with a note.
        let partly = try await plan("smhi,sekrn,now-30h,now")
        guard case .partly(let note) = partly.retention else { Issue.record("expected partly"); return }
        #expect(note.contains("still available"))
        let listing = try await EventPlanner.references(for: partly)
        #expect(listing.notes.contains(note))
        // FMI before 2007.
        await #expect(throws: EventError.self) { _ = try await plan("fmi,fiuta,2005-06-21T11:30Z,11:50") }
    }

    @Test func listsAndThins() async throws {
        let short = try await EventPlanner.references(for: try await plan("fmi,fiuta,2021-06-21T11:30Z,11:50"))
        #expect(short.references.count == 5 && short.stride == 1 && short.notes.isEmpty)
        #expect(short.references.first?.nominalTime == utcDate(2021, 6, 21, 11, 30))
        // 6 hours = 73 volumes → every 3rd, newest kept.
        let long = try await EventPlanner.references(for: try await plan("fmi,fiuta,2021-06-21T06:00Z,12:00"))
        #expect(long.total == 73 && long.stride == 3 && long.references.count == 25)
        #expect(long.references.last?.nominalTime == utcDate(2021, 6, 21, 12, 0))
        #expect(long.notes.first?.contains("every 3rd") == true)
    }

    @Test func dmiScanTypeOption() async throws {
        let dmi = FakeSource(id: "dmi", name: "DMI", siteList: [RadarSite(id: "dkrom", name: "Rømø", latitude: 55.17, longitude: 8.55, height: 0)],
                             labels: ["fullRange", "doppler"])
        let plan = try await EventPlanner.plan(try EventRequest.parse("dmi:fullrange,dkrom,now-1h,now", now: now), now: now,
                                               sources: [dmi], places: [])
        let listing = try await EventPlanner.references(for: plan)
        #expect(!listing.references.isEmpty && listing.references.allSatisfy { $0.label == "fullRange" })
    }

    @Test func dwdOptionsMakeTheConfiguration() {
        let basicPrecip = EventPlanner.dwdConfiguration(options: ["basic", "precip"])
        #expect(basicPrecip.products == [.precip] && basicPrecip.moments == [.dbzh, .vradh])
        let standard = EventPlanner.dwdConfiguration(options: [])
        #expect(standard.products == [.volume] && standard.moments == DWDSource.Configuration.specialist && standard.filter == .polarimetric)
    }
}

@Suite struct SourceCatalogTests {
    let now = utcDate(2026, 12, 9, 12, 0)

    @Test func retentionChecks() throws {
        let smhi = try #require(SourceCatalog.retention("smhi"))
        #expect(smhi.check(DateInterval(start: now.addingTimeInterval(-3600), end: now), now: now, sourceName: "SMHI") == .available)
        if case .unavailable(let reason) = smhi.check(DateInterval(start: utcDate(2026, 12, 1), end: utcDate(2026, 12, 2)),
                                                      now: now, sourceName: "SMHI") {
            #expect(reason == "SMHI keeps only the last 24 hours; the range ended 7 days ago")
        } else { Issue.record("expected unavailable") }
        let fmi = try #require(SourceCatalog.retention("fmi"))
        #expect(fmi.check(DateInterval(start: utcDate(2009, 6, 28), end: utcDate(2009, 6, 29)), now: now, sourceName: "FMI") == .available)
        let meteoGate = try #require(SourceCatalog.retention("meteogate"))
        #expect(meteoGate.check(DateInterval(start: utcDate(2026, 3, 1), end: utcDate(2026, 3, 2)), now: now, sourceName: "MeteoGate")
                == .available, "monthly archives from 2026-01")
        #expect(meteoGate.check(DateInterval(start: utcDate(2025, 3, 1), end: utcDate(2025, 3, 2)), now: now, sourceName: "MeteoGate")
                == .unavailable("MeteoGate single-site archives start January 2026; the range is older"))
        #expect(smhi.check(DateInterval(start: now.addingTimeInterval(7200), end: now.addingTimeInterval(9000)), now: now,
                           sourceName: "SMHI").message?.contains("future") == true)
        for id in ["fmi", "dmi", "smhi", "dwd", "meteogate", "nexrad"] { #expect(SourceCatalog.retention(id) != nil) }
    }

    @Test func attributionPerSourceAndProvider() {
        #expect(SourceAttribution.text(sourceID: "dwd", siteID: "deisn")?.hasPrefix("Source: Deutscher Wetterdienst") == true)
        #expect(SourceAttribution.text(sourceID: "meteogate", siteID: "nohur")?.contains("Norwegian Meteorological Institute") == true)
        #expect(SourceAttribution.text(sourceID: "meteogate", siteID: "frabb")?.contains("Météo-France") == true)
        #expect(SourceAttribution.text(sourceID: "local", siteID: "fivih") == nil)
        let combined = SourceAttribution.combined([("meteogate", "fivih"), ("fmi", "fivih"), ("meteogate", "fivih")])
        #expect(combined?.components(separatedBy: " · ").count == 2)
    }

    @Test func siteSearchFoldsCaseAndDiacritics() {
        #expect(SiteSearch.matches("utaj", utajarvi))
        #expect(SiteSearch.matches("ÄRVI", utajarvi))
        #expect(SiteSearch.matches("fiuta", utajarvi))
        #expect(SiteSearch.matches("finland", utajarvi), "country name")
        #expect(!SiteSearch.matches("kiruna", utajarvi))
        #expect(SiteSearch.matches("", utajarvi))
        let d = SiteSearch.distance(latitude: 60.17, longitude: 24.94, toLatitude: 65.01, longitude: 25.47)
        #expect(abs(d - 540_000) < 10_000)
    }
}
