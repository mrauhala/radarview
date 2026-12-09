import Foundation

/// Display names for radars whose files carry no `PLC` in `what/source`.
///
/// DWD writes only `WMO:10873,NOD:deisn`, and the same holds for its sweeps redistributed through
/// MeteoGate ORD. Keyed by ODIM node id (lower case) and by WMO number.
public enum SiteNames {
    /// DWD's 17 radars: node id, WMO number, name (DWD open-data site list).
    static let dwd: [(node: String, wmo: String, name: String)] = [
        ("deasb", "10103", "Borkum"), ("deboo", "10132", "Boostedt"), ("dedrs", "10488", "Dresden"),
        ("deeis", "10780", "Eisberg"), ("deess", "10410", "Essen"), ("defbg", "10908", "Feldberg"),
        ("defld", "10440", "Flechtdorf"), ("dehnr", "10339", "Hannover"), ("deisn", "10873", "Isen"),
        ("demem", "10950", "Memmingen"), ("deneu", "10557", "Neuhaus"), ("denhb", "10605", "Neuheilenbach"),
        ("deoft", "10629", "Offenthal"), ("depro", "10392", "Prötzel"), ("deros", "10169", "Rostock"),
        ("detur", "10832", "Türkheim"), ("deumd", "10356", "Ummendorf"),
    ]

    /// Other radars that MeteoGate's site list and their own files leave unnamed (OPERA radar database
    /// names, checked against the listed coordinates).
    static let others: [String: String] = [
        "chalb": "Albis", "chdol": "La Dôle", "chlem": "Monte Lema", "chppm": "Pointe de la Plaine Morte",
        "chwei": "Weissfluhgipfel",
        "czbrd": "Brdy", "czska": "Skalky",
        "noand": "Andøya", "nober": "Berlevåg", "nobml": "Bømlo", "nohas": "Hasvik", "nohfj": "Hafjell",
        "nohgb": "Hægebostad", "nohur": "Hurum", "norsa": "Rissa", "norst": "Røst", "nosmn": "Sømna",
        "nosta": "Stad",
        "robar": "Bârnova", "robob": "Bobohalma", "robuc": "Bucharest", "rocra": "Craiova",
        "romed": "Medgidia", "roora": "Oradea", "rotim": "Timișoara",
        "skjav": "Malý Javorník", "skkoj": "Kojšovská hoľa", "skkub": "Kubínska hoľa", "sklaz": "Španí laz",
    ]

    static let byNode: [String: String] = Dictionary(uniqueKeysWithValues: dwd.map { ($0.node, $0.name) })
        .merging(others) { first, _ in first }
    static let byWMO: [String: String] = Dictionary(uniqueKeysWithValues: dwd.map { ($0.wmo, $0.name) })

    /// A known name for the radar, or nil.
    public static func name(node: String, wmo: String? = nil) -> String? {
        if let name = byNode[node.lowercased()] { return name }
        if let wmo, let name = byWMO[wmo] { return name }
        return nil
    }
}
