import Foundation
import RadarModel

/// The shared 4D cursor: a geographic point, a height above sea level and a time. Every viewport reads it
/// (and draws it); the viewport under the pointer moves it (`Viewport.cursor(atPixel:uiScale:)`).
public struct Cursor4D: Hashable, Sendable {
    public var point: GeoPoint
    /// Metres above mean sea level; nil where the source view has no height (MAX, or no data).
    public var height: Double?
    /// Data time at the cursor (the sweep's start time in a PPI); nil without data.
    public var time: Date?

    public init(point: GeoPoint, height: Double? = nil, time: Date? = nil) {
        self.point = point
        self.height = height
        self.time = time
    }
}

/// The cursor as a scene draws it.
public struct SceneCursor: Hashable, Sendable {
    public var cursor: Cursor4D
    /// A pinned cursor is drawn in every viewport, including its source.
    public var pinned: Bool
    /// Viewport the pointer is in: it shows the pointer itself, so a hover cursor is not drawn there.
    public var sourceViewport: Int?

    public init(cursor: Cursor4D, pinned: Bool, sourceViewport: Int?) {
        self.cursor = cursor
        self.pinned = pinned
        self.sourceViewport = sourceViewport
    }
}

/// The trace of one view's plane, drawn by the other views ("localizer lines", as in medical MPR).
public enum LocalizerTrace: Hashable, Sendable {
    /// A ground track, drawn on plan views (PPI, CAPPI, MAX): a vertical section's line, with handles at
    /// both ends (drag them to move the endpoints).
    case groundTrack([GeoPoint])
    /// An edge of a thick section's slab, drawn thinner on plan views.
    case slabEdge([GeoPoint])
    /// A constant height (metres ASL), drawn on vertical views: a CAPPI level, a MAX layer bound.
    case height(Double)
    /// A sweep's beam-centre cone, drawn on vertical views as the beam height along the section.
    case sweepCone(site: RadarSite, elevation: Double)
    /// The 3D view's region of interest, drawn on plan views as its outline (closed) with corner handles.
    case regionOutline([GeoPoint])
}

/// A localizer trace with its style. `sourceViewport` identifies the view the plane belongs to.
public struct Localizer: Hashable, Sendable {
    public var trace: LocalizerTrace
    public var color: RGBA8
    public var label: String
    public var sourceViewport: Int

    public init(trace: LocalizerTrace, color: RGBA8, label: String, sourceViewport: Int) {
        self.trace = trace
        self.color = color
        self.label = label
        self.sourceViewport = sourceViewport
    }

    /// Whether a viewport showing `kind` draws this trace.
    public func isDrawn(in kind: ViewportContentKind) -> Bool {
        switch trace {
        case .groundTrack: kind.isPlanView || kind == .volume3D
        case .slabEdge, .regionOutline: kind.isPlanView
        case .height: kind == .verticalSection || kind == .volume3D
        case .sweepCone: kind == .verticalSection
        }
    }
}

extension ViewportContent {
    /// Traces of this view's plane for the other views. `site`/`elevation` describe a PPI's sweep.
    public func localizerTraces(site: RadarSite?, elevation: Double?) -> [LocalizerTrace] {
        switch self {
        case .ppi:
            guard let site, let elevation else { return [] }
            return [.sweepCone(site: site, elevation: elevation)]
        case .verticalSection(let p):
            guard let section = p.section else { return [] }
            let spacing = Swift.max(1_000, section.length / 128)
            var traces: [LocalizerTrace] = [.groundTrack(section.groundTrace(spacing: spacing))]
            if p.slabHalfWidth > 0 {
                let edges = section.slabEdges(halfWidth: p.slabHalfWidth, spacing: spacing)
                traces += [.slabEdge(edges.left), .slabEdge(edges.right)]
            }
            return traces
        case .cappi(let p):
            return [.height(p.height)]
        case .max(let p):
            return [.height(p.bottom), .height(p.top)]
        case .echoTop, .vil, .volume3D, .hail, .rotationTrack, .hodograph:
            return []
        }
    }
}

/// A short label for viewport `index`: A, B, C, …
public func viewportLetter(_ index: Int) -> String {
    let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
    return index >= 0 && index < letters.count ? String(letters[index]) : String(index + 1)
}
