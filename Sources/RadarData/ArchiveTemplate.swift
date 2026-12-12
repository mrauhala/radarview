import Foundation

/// A directory, bucket or file-name template of a custom source (`CustomSourceDefinition`): literal text with
/// placeholders in braces. Templates are expanded to list a UTC day and matched against the names a listing returns.
///
/// | Placeholder | In a listed name it matches | Expanded (directories, buckets) to |
/// |---|---|---|
/// | `{yyyy}` `{MM}` `{dd}` | year (4 digits), month, day (2 digits) | the UTC day being listed |
/// | `{HH}` `{mm}` `{ss}` | hour, minute, second (2 digits) | (file names only) |
/// | `{site}` | the site code as the archive writes it: letters, digits, `-` (1–32) | the code as given |
/// | `{site:upper}` `{site:lower}` | the code in upper / lower case | the code in that case |
/// | `{task}` | the scan task or product: letters, digits, `.` `_` `-` (1–64) | (file names only) |
/// | `{any}` | other text, ignored: letters, digits, `.` `_` `-` `=` `+` `,` `@` (1–128) | (file names only) |
///
/// Literal text may hold letters, digits and `. _ - = + , @` (and `/` between directories): no spaces, quotes,
/// wildcards or `~`, so an expanded path never needs more than plain quoting wherever it is passed on. A field that
/// appears twice must match the same text both times (`{site}` and `{site:upper}` compare case-insensitively).
/// Matching backtracks, so `{site}.{task}.raw` reads `ABC.LOW_A.raw` as site `ABC`, task `LOW_A`.
public struct ArchiveTemplate: Sendable, Hashable, CustomStringConvertible {
    public enum Field: String, Sendable, Hashable, CaseIterable {
        case year = "yyyy", month = "MM", day = "dd", hour = "HH", minute = "mm", second = "ss"
        case site = "site", siteUpper = "site:upper", siteLower = "site:lower"
        case task = "task", any = "any"

        /// Fields that only a UTC day and a site code determine (what directories and buckets may use).
        public var isDayOrSite: Bool { [.year, .month, .day, .site, .siteUpper, .siteLower].contains(self) }
        var isSite: Bool { self == .site || self == .siteUpper || self == .siteLower }
        /// Captures of the site variants share one key.
        var captureKey: Field { isSite ? .site : self }

        var lengths: ClosedRange<Int> {
            switch self {
            case .year: 4...4
            case .month, .day, .hour, .minute, .second: 2...2
            case .site, .siteUpper, .siteLower: 1...32
            case .task: 1...64
            case .any: 1...128
            }
        }

        func allows(_ byte: UInt8) -> Bool {
            let digit = byte >= 0x30 && byte <= 0x39
            let upper = byte >= 0x41 && byte <= 0x5a
            let lower = byte >= 0x61 && byte <= 0x7a
            switch self {
            case .year, .month, .day, .hour, .minute, .second: return digit
            case .site: return digit || upper || lower || byte == 0x2d
            case .siteUpper: return digit || upper || byte == 0x2d
            case .siteLower: return digit || lower || byte == 0x2d
            case .task: return digit || upper || lower || byte == 0x2e || byte == 0x5f || byte == 0x2d
            case .any: return digit || upper || lower || "._-=+,@".utf8.contains(byte)
            }
        }
    }

    public enum Token: Sendable, Hashable {
        case literal(String)
        case field(Field)
    }

    /// Why a template was refused; `message` names the offending part.
    public struct Problem: Error, Sendable, Hashable, CustomStringConvertible {
        public var message: String
        public var description: String { message }
    }

    /// What a matched name said. Times are UTC field values as written; `site` keeps the case of the name.
    public struct Captures: Sendable, Hashable {
        public var year: Int?
        public var month: Int?
        public var day: Int?
        public var hour: Int?
        public var minute: Int?
        public var second: Int?
        public var site: String?
        public var task: String?
    }

    /// The values a directory or bucket template is expanded with.
    public struct Values: Sendable, Hashable {
        public var year: Int
        public var month: Int
        public var day: Int
        /// The site code as the archive writes it (nil when the template has no site field).
        public var site: String?

        public init(year: Int, month: Int, day: Int, site: String? = nil) {
            self.year = year; self.month = month; self.day = day; self.site = site
        }

        /// The UTC day containing `date`.
        public init(day date: Date, site: String? = nil) {
            let c = UTC.calendar.dateComponents([.year, .month, .day], from: date)
            self.init(year: c.year ?? 1970, month: c.month ?? 1, day: c.day ?? 1, site: site)
        }
    }

    public let text: String
    public let tokens: [Token]
    /// `tokens` ready for matching: literals as bytes, made once per template (not per name).
    private let program: [Instruction]
    public var description: String { text }

    private enum Instruction: Sendable, Hashable {
        case literal([UInt8])
        /// `slot`: where the capture goes (the site variants share one); `allowed`: a byte table of the field's
        /// characters; `next`: the first byte of a literal that follows (prunes the lengths to try).
        case field(Field, slot: Int, allowed: [Bool], minimum: Int, maximum: Int, next: UInt8?)
    }

    private static let slotFields: [Field] = [.year, .month, .day, .hour, .minute, .second, .site, .task, .any]

    private static func compile(_ tokens: [Token]) -> [Instruction] {
        tokens.enumerated().map { index, token in
            switch token {
            case .literal(let text):
                return .literal(Array(text.utf8))
            case .field(let field):
                var next: UInt8?
                if index + 1 < tokens.count, case .literal(let text) = tokens[index + 1] { next = text.utf8.first }
                return .field(field, slot: slotFields.firstIndex(of: field.captureKey) ?? 0,
                              allowed: (0...255).map { field.allows(UInt8($0)) }, minimum: field.lengths.lowerBound,
                              maximum: field.lengths.upperBound, next: next)
            }
        }
    }

    /// Bytes a literal may hold (and `/` when `allowsSlash`).
    static let literalBytes = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-=+,@".utf8)
    static let maximumLength = 512
    static let maximumFields = 16

    /// Parses `text`. `allowsSlash`: directory templates (several components); file names and buckets have one.
    public init(_ text: String, allowsSlash: Bool) throws(Problem) {
        guard !text.isEmpty else { throw Problem(message: "is empty") }
        guard text.utf8.count <= Self.maximumLength else { throw Problem(message: "is longer than \(Self.maximumLength) bytes") }
        var tokens: [Token] = []
        var literal = ""
        var fields = 0
        var index = text.startIndex
        while index < text.endIndex {
            let c = text[index]
            if c == "{" {
                guard let close = text[index...].firstIndex(of: "}") else {
                    throw Problem(message: "has a \"{\" without a closing \"}\"")
                }
                let name = String(text[text.index(after: index)..<close])
                guard let field = Field(rawValue: name) else {
                    let known = Field.allCases.map { "{\($0.rawValue)}" }.joined(separator: " ")
                    throw Problem(message: "has an unknown placeholder \"{\(name.prefix(20))}\" (known: \(known))")
                }
                if !literal.isEmpty { tokens.append(.literal(literal)); literal = "" }
                if case .field? = tokens.last {
                    // Two variable-length fields side by side cannot be told apart; fixed-width ones can.
                    if case .field(let previous)? = tokens.last, previous.lengths.count > 1, field.lengths.count > 1 {
                        throw Problem(message: "has {\(previous.rawValue)} directly followed by {\(field.rawValue)}: put a separator between them")
                    }
                }
                tokens.append(.field(field))
                fields += 1
                index = text.index(after: close)
                continue
            }
            if c == "}" { throw Problem(message: "has a \"}\" without an opening \"{\"") }
            guard let ascii = c.asciiValue, Self.literalBytes.contains(ascii) || (allowsSlash && c == "/") else {
                let shown = c.isASCII && !c.isWhitespace && c.asciiValue.map({ $0 >= 0x20 && $0 < 0x7f }) == true ? "\"\(c)\"" : "a space or special character"
                throw Problem(message: "contains \(shown): use letters, digits, . _ - = + , @" + (allowsSlash ? " and /" : ""))
            }
            literal.append(c)
            index = text.index(after: index)
        }
        if !literal.isEmpty { tokens.append(.literal(literal)) }
        guard fields <= Self.maximumFields else { throw Problem(message: "has more than \(Self.maximumFields) placeholders") }
        self.text = text
        self.tokens = tokens
        self.program = Self.compile(tokens)
        if allowsSlash {
            for component in Self.components(of: tokens) {
                if component.isEmpty { throw Problem(message: "has an empty directory (\"//\")") }
                if component == [.literal(".")] || component == [.literal("..")] {
                    throw Problem(message: "has a \".\" or \"..\" directory")
                }
                if case .literal(let first)? = component.first, first.hasPrefix("-") {
                    throw Problem(message: "has a directory starting with \"-\"")
                }
            }
        } else if case .literal(let first)? = tokens.first, first.hasPrefix("-") {
            throw Problem(message: "starts with \"-\"")
        }
    }

    /// Every field the template uses.
    public var fields: Set<Field> {
        Set(tokens.compactMap { if case .field(let f) = $0 { f } else { nil } })
    }

    public func contains(_ field: Field) -> Bool { fields.contains(field) }
    public var containsSite: Bool { fields.contains { $0.isSite } }

    /// True when the template starts with "/" (an absolute remote path).
    public var isAbsolute: Bool {
        if case .literal(let first)? = tokens.first { return first.hasPrefix("/") }
        return false
    }

    // MARK: Components (directory templates)

    /// The tokens of each "/"-separated component; a leading "/" and a trailing "/" add no empty component.
    static func components(of tokens: [Token]) -> [[Token]] {
        var result: [[Token]] = [[]]
        for token in tokens {
            guard case .literal(let text) = token else { result[result.count - 1].append(token); continue }
            let pieces = text.split(separator: "/", omittingEmptySubsequences: false)
            for (i, piece) in pieces.enumerated() {
                if i > 0 { result.append([]) }
                if !piece.isEmpty { result[result.count - 1].append(.literal(String(piece))) }
            }
        }
        // "/a/b/" → ["", "a", "b", ""]: drop the leading and trailing empties.
        if result.count > 1, result.first?.isEmpty == true, case .literal(let t)? = tokens.first, t.hasPrefix("/") { result.removeFirst() }
        if result.count > 1, result.last?.isEmpty == true { result.removeLast() }
        if result == [[]] { return [] }
        return result
    }

    /// One template per "/"-separated component (directory templates).
    public var componentTemplates: [ArchiveTemplate] {
        Self.components(of: tokens).map { ArchiveTemplate(tokens: $0) }
    }

    private init(tokens: [Token]) {
        self.tokens = tokens
        self.program = Self.compile(tokens)
        self.text = tokens.map {
            switch $0 {
            case .literal(let text): text
            case .field(let field): "{\(field.rawValue)}"
            }
        }.joined()
    }

    // MARK: Expanding

    /// The template with every field filled in. Throws for fields a day and a site cannot fill (`{HH}`, `{task}`…)
    /// and for a site field without a site.
    public func expand(_ values: Values) throws(Problem) -> String {
        var out = ""
        for token in tokens {
            switch token {
            case .literal(let text): out += text
            case .field(let field):
                guard let value = Self.value(of: field, values) else {
                    throw Problem(message: "{\(field.rawValue)} cannot be filled in here")
                }
                out += value
            }
        }
        return out
    }

    /// The leading part of the template that `values` fills in, up to the first field it cannot (e.g. the
    /// `20200701` of `{yyyy}{MM}{dd}{HH}{mm}_…` for a day): a listing prefix that narrows an object-store listing.
    public func expandedPrefix(_ values: Values) -> String {
        var out = ""
        for token in tokens {
            switch token {
            case .literal(let text): out += text
            case .field(let field):
                guard let value = Self.value(of: field, values) else { return out }
                out += value
            }
        }
        return out
    }

    static func value(of field: Field, _ values: Values) -> String? {
        switch field {
        case .year: String(format: "%04d", values.year)
        case .month: String(format: "%02d", values.month)
        case .day: String(format: "%02d", values.day)
        case .site: values.site
        case .siteUpper: values.site?.uppercased()
        case .siteLower: values.site?.lowercased()
        case .hour, .minute, .second, .task, .any: nil
        }
    }

    // MARK: Matching

    /// The fields of `name` when the whole name matches the template, else nil.
    public func match(_ name: String) -> Captures? {
        var name = name
        return name.withUTF8 { bytes -> Captures? in
            guard bytes.count <= 1024 else { return nil }
            // Captures as byte ranges (start, length) per slot, on the stack; strings are made once, for a name that
            // matched.
            return withUnsafeTemporaryAllocation(of: Int.self, capacity: Self.slotFields.count * 2) { ranges -> Captures? in
                ranges.initialize(repeating: -1)
                guard step(0, 0, bytes, ranges) else { return nil }
                // Slots: year, month, day, hour, minute, second (digits only), site, task, any (not kept).
                func number(_ slot: Int) -> Int? {
                    guard ranges[2 * slot] >= 0 else { return nil }
                    var value = 0
                    for i in ranges[2 * slot]..<(ranges[2 * slot] + ranges[2 * slot + 1]) { value = value * 10 + Int(bytes[i] &- 0x30) }
                    return value
                }
                func text(_ slot: Int) -> String? {
                    guard ranges[2 * slot] >= 0 else { return nil }
                    let start = ranges[2 * slot]
                    return String(decoding: UnsafeBufferPointer(rebasing: bytes[start..<(start + ranges[2 * slot + 1])]), as: UTF8.self)
                }
                return Captures(year: number(0), month: number(1), day: number(2), hour: number(3), minute: number(4),
                                second: number(5), site: text(6), task: text(7))
            }
        }
    }

    private func step(_ t: Int, _ p: Int, _ bytes: UnsafeBufferPointer<UInt8>, _ ranges: UnsafeMutableBufferPointer<Int>) -> Bool {
        guard t < program.count else { return p == bytes.count }
        switch program[t] {
        case .literal(let literal):
            guard p + literal.count <= bytes.count else { return false }
            for i in 0..<literal.count where bytes[p + i] != literal[i] { return false }
            return step(t + 1, p + literal.count, bytes, ranges)
        case let .field(field, slot, allowed, minimum, maximum, next):
            var run = 0
            while run < maximum, p + run < bytes.count, allowed[Int(bytes[p + run])] { run += 1 }
            guard run >= minimum else { return false }
            let previousStart = ranges[2 * slot], previousLength = ranges[2 * slot + 1]
            for length in stride(from: run, through: minimum, by: -1) {
                if let next, p + length < bytes.count, bytes[p + length] != next { continue }
                if previousStart >= 0 {
                    // A field seen before must say the same (sites in any case).
                    guard previousLength == length else { continue }
                    var same = true
                    for i in 0..<length {
                        let a = bytes[previousStart + i], b = bytes[p + i]
                        if a == b { continue }
                        if field.isSite, a | 0x20 == b | 0x20, (a | 0x20) >= 0x61, (a | 0x20) <= 0x7a { continue }
                        same = false
                        break
                    }
                    guard same else { continue }
                    if step(t + 1, p + length, bytes, ranges) { return true }
                } else {
                    ranges[2 * slot] = p
                    ranges[2 * slot + 1] = length
                    if step(t + 1, p + length, bytes, ranges) { return true }
                    ranges[2 * slot] = -1
                    ranges[2 * slot + 1] = -1
                }
            }
            return false
        }
    }
}
