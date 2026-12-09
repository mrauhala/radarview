import Foundation

extension Quantity {
    /// The one table of provider aliases → canonical ODIM quantity names.
    ///
    /// Keys are upper-case. Anything not listed is kept as written (upper-cased), so unknown or
    /// provider-specific quantities (FMI `TH_DBZH`, `PMI`, `CSP`, ...) still load under their own name.
    ///
    /// Convention for corrected vs uncorrected moments (ODIM 2.3+): the plain name is the corrected or
    /// filtered moment (`DBZH`, `ZDR`, `RHOHV`, `PHIDP`, `KDP`), the uncorrected one is `TH`/`TV` for
    /// reflectivity and `U`-prefixed for the others (`UZDR`, `URHOHV`, `UPHIDP`, `UKDP`). Uncorrected moments
    /// stay their own quantities (a specialist compares them with the corrected ones); `family` maps them back.
    static let odimAliases: [String: String] = [
        "VRAD": "VRADH",     // DMI, ODIM 2.0
        "WRAD": "WRADH",     // DMI, ODIM 2.0
        "DBZ": "DBZH",       // non-strict converters
        "SQI": "SQIH",       // ODIM 2.0
        "SNRH": "SNR",       // the model's canonical name is "SNR" (FMI writes "SNR", ODIM 2.4 "SNRH")
        "CCOR": "CCORH",     // ODIM 2.0
        "ATTCORRZDRCORR": "ZDR",   // DWD: attenuation- and offset-corrected ZDR, i.e. what ODIM calls ZDR
        "KDPCORR": "KDP",          // DWD: KDP from the corrected PHIDP
    ]

    /// Resolves an ODIM `what/quantity` string to its canonical quantity.
    /// The original string is kept separately in `Moment.sourceName`.
    public init(odimName: String) {
        let key = odimName.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        self.init(Quantity.odimAliases[key] ?? key)
    }

    public static let tv = Quantity("TV")
    public static let dbzv = Quantity("DBZV")
    /// Uncorrected ZDR, RHOHV, PHIDP, KDP (ODIM 2.3+, written by DWD).
    public static let uzdr = Quantity("UZDR")
    public static let urhohv = Quantity("URHOHV")
    public static let uphidp = Quantity("UPHIDP")
    public static let ukdp = Quantity("UKDP")

    /// Uncorrected → corrected names. `U`-prefixed names not listed here are handled generically.
    static let uncorrectedFamilies: [String: String] = ["TH": "DBZH", "TV": "DBZV"]

    /// The corrected quantity this one is a variant of, for choosing colour scales and pairing moments:
    /// `TH` → `DBZH`, `TV` → `DBZV`, `UZDR` → `ZDR`, `URHOHV` → `RHOHV`, `UPHIDP` → `PHIDP`, `UKDP` → `KDP`,
    /// `UWRADH` → `WRADH`. Every other quantity is its own family.
    public var family: Quantity {
        if let base = Quantity.uncorrectedFamilies[name] { return Quantity(base) }
        if isUPrefixedVariant { return Quantity(String(name.dropFirst())) }
        return self
    }

    /// True for the unfiltered/uncorrected variants (`TH`, `TV`, `U`-prefixed ODIM names).
    public var isUncorrectedVariant: Bool {
        Quantity.uncorrectedFamilies[name] != nil || isUPrefixedVariant
    }

    /// `U` + a known moment name (`UZDR`, `URHOHV`, `UPHIDP`, `UKDP`, `UDBZH`, `UVRADH`, `UWRADH`, `USQIH`).
    private var isUPrefixedVariant: Bool {
        guard name.hasPrefix("U"), name.count > 1 else { return false }
        return Quantity.uPrefixable.contains(String(name.dropFirst()))
    }

    private static let uPrefixable: Set<String> = ["ZDR", "RHOHV", "PHIDP", "KDP", "DBZH", "DBZV", "VRADH", "VRADV",
                                                   "WRADH", "WRADV", "SQIH", "SQIV", "LDR", "SNR", "SNRH"]
}
