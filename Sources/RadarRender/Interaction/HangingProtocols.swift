import Foundation
import RadarModel

/// Task layouts ("hanging protocols", ⌘1…⌘9): a layout and what each viewport shows. Quantities are
/// preference chains: the first one the volume carries is shown; when none is, the viewport says so.
public struct HangingProtocol: Hashable, Sendable {
    public struct Slot: Hashable, Sendable {
        public var content: ViewportContentKind
        public var quantities: [Quantity]
        /// Vertical sections: the line's bearing (degrees) when it is placed through a point (MPR); nil =
        /// the default placement (through the strongest echo).
        public var sectionBearing: Double?
        /// Which radar the viewport shows.
        public var source: SlotSource

        public init(_ content: ViewportContentKind, _ names: [String], sectionBearing: Double? = nil, source: SlotSource = .focused) {
            self.content = content
            quantities = names.map(Quantity.init)
            self.sectionBearing = sectionBearing
            self.source = source
        }
    }

    /// The radar of a slot: the one on screen, the n-th radar of the session, or the composite of all of them.
    public enum SlotSource: Hashable, Sendable {
        case focused
        case radar(Int)
        case composite
    }

    public var name: String
    public var layout: ViewportLayout
    public var slots: [Slot]

    static let reflectivity = ["DBZH", "DBZHC", "TH", "DBZ"]
    static let velocity = ["VRADH", "VRADDH", "VRAD", "VRADV"]

    public static let singlePPI = HangingProtocol(name: "Single PPI", layout: .single, slots: [
        Slot(.ppi, reflectivity),
    ])
    public static let dualPol = HangingProtocol(name: "Dual-pol 2 × 2 (DBZH / VRADH / ZDR / RHOHV)", layout: .twoByTwo, slots: [
        Slot(.ppi, reflectivity),
        Slot(.ppi, velocity),
        Slot(.ppi, ["ZDR", "ZDRC"]),
        Slot(.ppi, ["RHOHV", "RHOHVC"]),
    ])
    public static let qualityControl = HangingProtocol(name: "Quality control 2 × 2 (TH / DBZH / SQI or SNR / WRADH)",
                                                       layout: .twoByTwo, slots: [
        Slot(.ppi, ["TH", "TV"]),
        Slot(.ppi, ["DBZH", "DBZHC", "DBZ"]),
        Slot(.ppi, ["SQIH", "SQI", "SQIV", "SNR", "SNRH", "SNRV"]),
        Slot(.ppi, ["WRADH", "WRAD", "WRADV"]),
    ])
    public static let interrogation = HangingProtocol(name: "Interrogation 1 + 3 (PPI, CAPPI, section, MAX)",
                                                      layout: .onePlusThree, slots: [
        Slot(.ppi, reflectivity),
        Slot(.cappi, reflectivity),
        Slot(.verticalSection, reflectivity),
        Slot(.max, reflectivity),
    ])
    public static let ppiAndSection = HangingProtocol(name: "PPI + vertical section", layout: .oneByTwo, slots: [
        Slot(.ppi, reflectivity),
        Slot(.verticalSection, reflectivity),
    ])

    /// Multiplanar reconstruction (the medical crosshair MPR): a PPI, a CAPPI and two orthogonal sections through
    /// the cursor, which follow it while "Sections follow the cursor" is on.
    public static let mpr = HangingProtocol(name: "MPR 2 × 2 (PPI, CAPPI, W–E and S–N sections through the cursor)",
                                            layout: .twoByTwo, slots: [
        Slot(.ppi, reflectivity),
        Slot(.cappi, reflectivity),
        Slot(.verticalSection, reflectivity, sectionBearing: 90),
        Slot(.verticalSection, reflectivity, sectionBearing: 0),
    ])

    /// FSI quad: PPI | CAPPI | vertical section | 3D, all linked; the 3D region is drawn on the plan views.
    public static let quad3D = HangingProtocol(name: "3D quad 2 × 2 (PPI, CAPPI, section, 3D)", layout: .twoByTwo, slots: [
        Slot(.ppi, reflectivity),
        Slot(.cappi, reflectivity),
        Slot(.verticalSection, reflectivity),
        Slot(.volume3D, reflectivity),
    ])
    /// The 3D view alone.
    public static let single3D = HangingProtocol(name: "3D volume", layout: .single, slots: [
        Slot(.volume3D, reflectivity),
    ])

    /// Multi-radar: two radars side by side, their composite (lowest sweep) and the 3D composite, linked by the
    /// shared cursor.
    public static let multiRadar = HangingProtocol(name: "Multi-radar 2 × 2 (radar A, radar B, composite, 3D composite)",
                                                   layout: .twoByTwo, slots: [
        Slot(.ppi, reflectivity, source: .radar(0)),
        Slot(.ppi, reflectivity, source: .radar(1)),
        Slot(.ppi, reflectivity, source: .composite),
        Slot(.volume3D, reflectivity, source: .composite),
    ])

    /// The presets in ⌘1 … ⌘9 order.
    public static let all: [HangingProtocol] = [singlePPI, dualPol, qualityControl, interrogation, ppiAndSection, mpr, quad3D, single3D,
                                                multiRadar]

    /// The protocol whose sections follow the cursor by default.
    public var sectionsFollowCursor: Bool { self == Self.mpr }

    /// The first quantity of `chain` that `available` carries.
    public static func firstAvailable(_ chain: [Quantity], in available: Set<Quantity>) -> Quantity? {
        chain.first { available.contains($0) }
    }
}
