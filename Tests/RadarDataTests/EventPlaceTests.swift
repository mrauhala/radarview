import Foundation
import RadarModel
import Testing
@testable import RadarData

// MARK: MCP (M7): place names on the worldwide gazetteer, judged by radar coverage (`EventPlanner.matchPlace`).
// Offline: the bundled basemap places and the sources' bundled site tables (MeteoGate's snapshot, not the network).

private let gazetteer = EventPlanner.basemapPlaces

private func radars(_ source: String) -> [(sourceID: String, site: RadarSite)] {
    let sites: [RadarSite] = switch source {
    case "fmi": FMISource.siteTable
    case "dwd": DWDSource.siteTable
    case "smhi": SMHISource.siteTable
    case "dmi": DMISource.siteTable
    case "meteogate": ORDSiteDirectory.bundled().map(\.site)
    case "nexrad": NEXRADSource.siteTable.map(\.radarSite)
    default: []
    }
    return sites.map { (sourceID: source, site: $0) }
}

/// Every source, in preference order (what "any" means).
private let anySource = SourceCatalog.preferenceOrder.flatMap { radars($0) }

private func match(_ query: String, _ source: String = "any") -> PlaceMatch {
    EventPlanner.matchPlace(query, places: gazetteer, radars: source == "any" ? anySource : radars(source), sourceChosen: source != "any")
}

private func describe(_ m: PlaceMatch) -> String {
    switch m {
    case let .place(hit, others): "place \(hit.summary) | also " + others.map(\.title).joined(separator: "; ")
    case .ambiguous(let c): "ambiguous " + c.map(\.summary).joined(separator: "; ")
    case .uncovered(let c): "uncovered " + c.map(\.summary).joined(separator: "; ")
    case .none: "none"
    }
}

@Suite struct EventPlaceTests {
    @Test func gazetteerIsLoaded() {
        #expect(gazetteer.count > 20_000, "the bundled basemap's places")
    }

    @Test func qualifiedUSPlaces() {
        guard case let .place(moore, _) = match("Moore, OK") else { Issue.record(Comment(rawValue: describe(match("Moore, OK")))); return }
        #expect(moore.place.region == "Oklahoma" && moore.covered && moore.sourceID == "nexrad", "\(moore.summary)")
        #expect(moore.distance < 30_000, "KTLX and the Norman test beds are within 30 km: \(moore.summary)")
        guard case let .place(joplin, _) = match("Joplin Missouri") else {
            Issue.record(Comment(rawValue: describe(match("Joplin Missouri")))); return
        }
        #expect(joplin.place.region == "Missouri" && joplin.covered && joplin.sourceID == "nexrad", "\(joplin.summary)")
        guard case let .place(oklahoma, _) = match("Moore, Oklahoma", "nexrad") else { Issue.record("Moore, Oklahoma"); return }
        #expect(oklahoma.place.region == "Oklahoma")
    }

    @Test func finnishPlaces() {
        guard case let .place(oulu, _) = match("Oulu", "fmi") else { Issue.record(Comment(rawValue: describe(match("Oulu", "fmi")))); return }
        #expect(oulu.place.countryCode == "FI" && oulu.site?.id == "fiuta", "\(oulu.summary)")
        guard case let .place(ouluAny, _) = match("Oulu") else { Issue.record(Comment(rawValue: describe(match("Oulu")))); return }
        #expect(ouluAny.place.countryCode == "FI" && ouluAny.sourceID == "fmi", "FMI preferred over MeteoGate: \(ouluAny.summary)")
        // Leppävirta (about 10 000 people) is too small for Natural Earth: the National Land Survey's names have it.
        guard case let .place(leppavirta, _) = match("Leppävirta") else {
            Issue.record(Comment(rawValue: describe(match("Leppävirta")))); return
        }
        #expect(leppavirta.place.countryCode == "FI" && leppavirta.site?.id == "fikuo", "\(leppavirta.summary)")
        // Villages, Swedish names and the fine tier (a hamlet of the 1:100 000 map).
        for (query, name) in [("Tottijärvi", "Tottijärvi"), ("Esbo", "Espoo"), ("Tammerfors", "Tampere"), ("Killo", "Killo")] {
            guard case let .place(hit, _) = match(query, "fmi") else { Issue.record(Comment(rawValue: "\(query): \(describe(match(query, "fmi")))")); continue }
            #expect(hit.place.name == name && hit.place.countryCode == "FI" && hit.covered, "\(query): \(hit.summary)")
        }
        // Narva: the Estonian town and the village in Vesilahti both lie within reach of FMI's radars; the region
        // names the village.
        guard case let .place(village, _) = match("Narva, Pirkanmaa", "fmi") else {
            Issue.record(Comment(rawValue: describe(match("Narva, Pirkanmaa", "fmi")))); return
        }
        #expect(village.place.countryCode == "FI" && village.covered, "\(village.summary)")
        switch match("Narva", "fmi") {
        case let .place(hit, others): #expect(([hit] + others).contains { $0.place.countryCode == "FI" } && ([hit] + others).contains { $0.place.countryCode == "EE" })
        case let .ambiguous(c): #expect(c.contains { $0.place.countryCode == "FI" } && c.contains { $0.place.countryCode == "EE" })
        case let other: Issue.record(Comment(rawValue: describe(other)))
        }
    }

    @Test func namesakesNearTheSourceComeFirst() {
        // With FMI, neither York is in reach; England's, nearer, is listed before Pennsylvania's.
        guard case .uncovered(let fmi) = match("York", "fmi") else { Issue.record(Comment(rawValue: describe(match("York", "fmi")))); return }
        #expect(fmi.first?.place.countryCode == "GB", "\(fmi.map(\.summary))")
        // With NEXRAD, Pennsylvania's is in reach and wins; England's follows among the namesakes.
        guard case let .place(pa, others) = match("York", "nexrad") else { Issue.record(Comment(rawValue: describe(match("York", "nexrad")))); return }
        #expect(pa.place.region == "Pennsylvania" && others.contains { $0.place.countryCode == "GB" })
        // Standing: ten times the population makes up for 1000 km.
        func candidate(_ population: Int, _ km: Double) -> PlaceCandidate {
            PlaceCandidate(place: BasemapPlace(name: "X", longitude: 0, latitude: 0, rank: 8, population: population),
                           sourceID: nil, site: nil, distance: km * 1000)
        }
        #expect(EventPlanner.standing(candidate(100_000, 500)) > EventPlanner.standing(candidate(500_000, 5_000)))
        #expect(EventPlanner.standing(candidate(1_000_000, 900)) > EventPlanner.standing(candidate(100_000, 0)))
    }

    @Test func yorkDependsOnTheSource() {
        // FMI's radars are nowhere near either York: the candidates explain why.
        guard case .uncovered(let fmi) = match("York", "fmi") else { Issue.record(Comment(rawValue: describe(match("York", "fmi")))); return }
        #expect(fmi.contains { $0.place.countryCode == "GB" } && fmi.contains { $0.place.countryCode == "US" })
        #expect(fmi.allSatisfy { !$0.covered && $0.site?.id.hasPrefix("fi") == true })
        // Every source: England's York has no radar in reach (no UK source), Pennsylvania's has: not settled
        // silently on the smaller one while the larger is out of reach.
        switch match("York") {
        case .ambiguous(let c):
            #expect(c.contains { $0.place.countryCode == "GB" && !$0.covered })
            #expect(c.contains { $0.place.region == "Pennsylvania" && $0.covered })
        case .place(let hit, let others):
            #expect(hit.place.region == "Pennsylvania" && others.contains { $0.place.countryCode == "GB" }, "\(hit.summary)")
        case let other: Issue.record(Comment(rawValue: describe(other)))
        }
        // Named precisely, each resolves.
        guard case let .place(pa, _) = match("York, PA") else { Issue.record("York, PA"); return }
        #expect(pa.place.region == "Pennsylvania" && pa.covered)
        guard case .uncovered(let england) = match("York, United Kingdom") else {
            Issue.record(Comment(rawValue: describe(match("York, United Kingdom")))); return
        }
        #expect(england.count == 1 && england[0].place.countryCode == "GB")
    }

    @Test func valenciaPrefersTheCoveredSpain() {
        // MeteoGate has AEMET's Cullera radar: Spain's Valencia, though Venezuela's is larger.
        guard case let .place(spain, others) = match("Valencia") else { Issue.record(Comment(rawValue: describe(match("Valencia")))); return }
        #expect(spain.place.countryCode == "ES" && spain.covered && spain.site?.id == "escll", "\(spain.summary)")
        #expect(others.contains { $0.place.countryCode == "VE" })
        // No Spanish radar (a time MeteoGate does not hold): the candidates, not a silent pick of the much smaller
        // Valencia in California.
        let withoutMeteoGate = anySource.filter { $0.sourceID != "meteogate" }
        guard case .ambiguous(let c) = EventPlanner.matchPlace("Valencia", places: gazetteer, radars: withoutMeteoGate) else {
            Issue.record("expected candidates"); return
        }
        #expect(c.contains { $0.place.countryCode == "ES" && !$0.covered } && c.contains { $0.place.countryCode == "VE" }
                && c.contains { $0.place.region == "California" && $0.covered }, "\(c.map(\.summary))")
        // NEXRAD chosen: the source settles it (places near its radars).
        guard case let .place(us, _) = match("Valencia", "nexrad") else { Issue.record(Comment(rawValue: describe(match("Valencia", "nexrad")))); return }
        #expect(us.place.countryCode == "US" && us.covered)
        guard case .uncovered(let fmi) = match("Valencia", "fmi") else { Issue.record(Comment(rawValue: describe(match("Valencia", "fmi")))); return }
        #expect(fmi.contains { $0.place.countryCode == "ES" })
    }

    @Test func sharedNamesAskOrSettleBySource() {
        // Toledo: Ohio and Castilla-La Mancha both have radars and comparable rank: ask.
        guard case .ambiguous(let toledo) = match("Toledo") else { Issue.record(Comment(rawValue: describe(match("Toledo")))); return }
        #expect(toledo.prefix(2).contains { $0.place.countryCode == "ES" } && toledo.prefix(2).contains { $0.place.region == "Ohio" })
        // A European source settles it.
        guard case let .place(spain, _) = match("Toledo", "meteogate") else {
            Issue.record(Comment(rawValue: describe(match("Toledo", "meteogate")))); return
        }
        #expect(spain.place.countryCode == "ES", "\(spain.summary)")
        // Perth: the large ones (Australia, Scotland) have no radar; small namesakes in Ontario and New York do.
        guard case .ambiguous(let perth) = match("Perth") else { Issue.record(Comment(rawValue: describe(match("Perth")))); return }
        #expect(perth.first?.place.countryCode == "AU" && perth.contains { $0.place.countryCode == "GB" })
        // A dominant place wins and carries its namesakes.
        guard case let .place(paris, others) = match("Paris") else { Issue.record(Comment(rawValue: describe(match("Paris")))); return }
        #expect(paris.place.countryCode == "FR" && others.contains { $0.place.region == "Texas" })
        // Nothing by that name.
        guard case .none = match("Xyzzyville") else { Issue.record("Xyzzyville"); return }
    }

    @Test func plannerReportsCandidates() async throws {
        let now = Date(timeIntervalSince1970: 1_765_281_600)  // 2025-12-09
        let request = try EventRequest.parse("nexrad,York,now-1h,now", now: now)
        do {
            let plan = try await EventPlanner.plan(request, now: now, sources: [NEXRADSource()])
            // NEXRAD only: York, Pennsylvania is the York a NEXRAD radar sees.
            #expect(plan.resolution.contains("Pennsylvania"), "\(plan.resolution)")
            #expect(plan.point != nil)
        } catch let EventError.ambiguousPlace(place, candidates) {
            #expect(place == "York" && candidates.contains { $0.contains("Pennsylvania") })
        }
    }
}
