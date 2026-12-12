import AppKit
import Observation
import RadarData
import SwiftUI

/// The editable form of one custom source in Settings ▸ Sources: every field as text, so a half-typed value can be
/// shown and checked. `definition()` turns it back into a `CustomSourceDefinition`, keeping only the fields of its kind.
struct SourceDraft: Equatable {
    var id = ""
    var name = ""
    var shortName = ""
    var attribution = ""
    var kind: CustomSourceDefinition.Kind = .s3
    var endpoint = ""
    var bucket = ""
    var addressing: CustomSourceDefinition.Addressing = .path
    var region = ""
    var credential = ""
    var environmentCredentials = false
    var host = ""
    var user = ""
    var port = ""
    var root = ""
    var directory = ""
    var file = ""
    var group: CustomSourceDefinition.Grouping = .none
    var familySeparator = ""
    var siteID = ""
    var earliest = ""
    var latest = ""
    var keepDays = ""
    var cadenceMinutes = ""
    /// One site per line: `CODE[, name[, lat, lon[, height]]]`.
    var sites = ""

    init() {}

    init(_ d: CustomSourceDefinition) {
        id = d.id; name = d.name; shortName = d.shortName ?? ""; attribution = d.attribution ?? ""; kind = d.kind
        endpoint = d.endpoint ?? ""; bucket = d.bucket ?? ""; addressing = d.addressing ?? .path; region = d.region ?? ""
        credential = d.credential ?? ""; environmentCredentials = d.environmentCredentials ?? false
        host = d.host ?? ""; user = d.user ?? ""; port = d.port.map(String.init) ?? ""; root = d.root ?? ""
        directory = d.directory; file = d.file; group = d.group ?? .none; familySeparator = d.familySeparator ?? ""
        siteID = d.siteID ?? ""
        earliest = d.earliest ?? ""; latest = d.latest ?? ""; keepDays = d.keepDays.map(String.init) ?? ""
        cadenceMinutes = d.cadenceMinutes.map(String.init) ?? ""
        sites = (d.sites ?? []).map { s in
            var fields = [s.code]
            if s.name != nil || s.latitude != nil { fields.append(s.name ?? "") }
            if let lat = s.latitude, let lon = s.longitude {
                fields += [Self.number(lat), Self.number(lon)]
                if let h = s.height { fields.append(Self.number(h)) }
            }
            return fields.joined(separator: ", ")
        }.joined(separator: "\n")
    }

    static func number(_ value: Double) -> String {
        value == value.rounded() && abs(value) < 1e9 ? String(Int(value)) : String(value)
    }

    /// The definition, and the problems of fields that are not even numbers or a site list.
    func definition() -> (CustomSourceDefinition, [String]) {
        var problems: [String] = []
        func text(_ value: String) -> String? {
            let trimmed = value.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty ? nil : trimmed
        }
        func integer(_ value: String, _ key: String) -> Int? {
            guard let t = text(value) else { return nil }
            guard let n = Int(t) else { problems.append("\"\(key)\" must be a whole number"); return nil }
            return n
        }
        var d = CustomSourceDefinition(id: id.trimmingCharacters(in: .whitespaces), name: name.trimmingCharacters(in: .whitespaces),
                                       kind: kind, directory: directory.trimmingCharacters(in: .whitespaces),
                                       file: file.trimmingCharacters(in: .whitespaces))
        d.shortName = text(shortName)
        d.attribution = text(attribution)
        switch kind {
        case .s3:
            d.endpoint = text(endpoint)
            d.bucket = text(bucket)
            d.addressing = addressing == .path ? nil : addressing
            d.region = text(region)
            d.credential = text(credential)
            d.environmentCredentials = environmentCredentials ? true : nil
        case .sftp:
            d.host = text(host)
            d.user = text(user)
            d.port = integer(port, "port")
        case .directory:
            d.root = text(root)
        }
        d.group = group == .none ? nil : group
        d.familySeparator = text(familySeparator)
        d.siteID = text(siteID)
        d.earliest = text(earliest)
        d.latest = text(latest)
        d.keepDays = integer(keepDays, "keepDays")
        d.cadenceMinutes = integer(cadenceMinutes, "cadenceMinutes")
        var table: [CustomSourceDefinition.Site] = []
        for (n, line) in sites.split(whereSeparator: \.isNewline).enumerated() {
            let fields = line.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            guard let code = fields.first, !code.isEmpty else { continue }
            var site = CustomSourceDefinition.Site(code: code)
            if fields.count > 1, !fields[1].isEmpty { site.name = fields[1] }
            if fields.count >= 4 {
                guard let lat = Double(fields[2]), let lon = Double(fields[3]) else {
                    problems.append("site line \(n + 1): lat and lon must be numbers")
                    continue
                }
                site.latitude = lat
                site.longitude = lon
                if fields.count >= 5, !fields[4].isEmpty {
                    guard let h = Double(fields[4]) else { problems.append("site line \(n + 1): height must be a number"); continue }
                    site.height = h
                }
            } else if fields.count == 3 {
                problems.append("site line \(n + 1): give both lat and lon")
            }
            table.append(site)
        }
        d.sites = table.isEmpty ? nil : table
        return (d, problems)
    }
}

/// Settings ▸ Sources: the custom sources of `sources.json` (add, edit, duplicate, remove, test), their S3 keys in
/// the Keychain, and the file's problems. List changes are written at once; field edits when saved. Secrets typed
/// here go only to the Keychain and are cleared from the form afterwards.
@MainActor @Observable
final class SourcesSettingsModel {
    var definitions: [CustomSourceDefinition] = []
    /// Problems of the last load (the file as a whole and each source left out).
    var problems: [String] = []
    /// The file cannot be rewritten without losing entries (not JSON, or entries the editor cannot show).
    var readOnlyReason: String?
    var selection: Int?
    var draft = SourceDraft()
    private(set) var savedDraft = SourceDraft()
    var status = ""
    var draftProblems: [String] = []

    var accessKeyID = ""
    var secretAccessKey = ""
    var hasStoredCredential = false

    var testDay = Date().addingTimeInterval(-86_400)
    var testSite = ""
    var testResult = ""
    var isTesting = false
    @ObservationIgnored private var testTask: Task<Void, Never>?

    var fileURL: URL { CustomSourcesFile.url }
    var isDirty: Bool { selection != nil && draft != savedDraft }
    let credentials: any CredentialStore = KeychainCredentialStore()

    // MARK: Loading

    func reload(select id: String? = nil) {
        let keep = id ?? selection.flatMap { definitions.indices.contains($0) ? definitions[$0].id : nil }
        CustomSourcesFile.reload()
        problems = CustomSourceRegistry.shared.problems
        do {
            let configuration = try CustomSourceConfiguration.load(from: fileURL)
            definitions = configuration.definitions
            readOnlyReason = configuration.unreadableEntries > 0
                ? "\(configuration.unreadableEntries) entr\(configuration.unreadableEntries == 1 ? "y" : "ies") of sources.json cannot be shown here: fix the file in a text editor, then Reload."
                : nil
        } catch {
            definitions = []
            readOnlyReason = "sources.json cannot be read: fix it in a text editor, then Reload."
        }
        selection = keep.flatMap { k in definitions.firstIndex { $0.id == k } } ?? (definitions.isEmpty ? nil : 0)
        loadDraft()
    }

    func select(_ index: Int?) {
        guard index != selection else { return }
        if isDirty {
            status = "Save or revert the changes to “\(draft.name)” first."
            return
        }
        selection = index
        loadDraft()
    }

    private func loadDraft() {
        if let selection, definitions.indices.contains(selection) {
            draft = SourceDraft(definitions[selection])
        } else {
            draft = SourceDraft()
        }
        savedDraft = draft
        draftProblems = []
        testResult = ""
        testSite = ""
        accessKeyID = ""
        secretAccessKey = ""
        refreshCredentialState()
    }

    func refreshCredentialState() {
        let name = draft.credential.trimmingCharacters(in: .whitespaces)
        hasStoredCredential = !name.isEmpty && credentials.hasCredential(named: name)
    }

    // MARK: Editing

    func revert() {
        draft = savedDraft
        draftProblems = []
        status = ""
    }

    /// Checks the draft against the rules of the file and the other sources' ids.
    func check() -> CustomSourceDefinition? {
        let (definition, conversion) = draft.definition()
        var found = conversion
        do {
            _ = try definition.resolved()
        } catch let error as CustomSourceConfigError {
            found += error.problems
        } catch {
            found.append(error.localizedDescription)
        }
        if definitions.enumerated().contains(where: { $0.offset != selection && $0.element.id == definition.id }) {
            found.append("\"id\" \"\(definition.id)\" is used by another source")
        }
        draftProblems = found
        return found.isEmpty ? definition : nil
    }

    func save() {
        guard readOnlyReason == nil, let selection, let definition = check() else { return }
        var updated = definitions
        updated[selection] = definition
        write(updated, select: definition.id, message: "Saved “\(definition.name)”")
    }

    func add() {
        guard readOnlyReason == nil, !isDirty else { return }
        var d = CustomSourceDefinition(id: uniqueID("archive"), name: "New archive", kind: .s3, directory: "{yyyy}/{MM}/{dd}/{site}/",
                                       file: "{yyyy}{MM}{dd}{HH}{mm}_{site}.h5")
        d.endpoint = "https://objects.example.org"
        d.bucket = "radar-{yyyy}"
        write(definitions + [d], select: d.id, message: "Added “\(d.name)”: fill in its location and save")
    }

    func duplicate() {
        guard readOnlyReason == nil, !isDirty, let selection, definitions.indices.contains(selection) else { return }
        var copy = definitions[selection]
        copy.id = uniqueID(copy.id)
        copy.name += " (copy)"
        var updated = definitions
        updated.insert(copy, at: selection + 1)
        write(updated, select: copy.id, message: "Duplicated as “\(copy.name)”")
    }

    func remove() {
        guard readOnlyReason == nil, let selection, definitions.indices.contains(selection) else { return }
        let removed = definitions[selection]
        var updated = definitions
        updated.remove(at: selection)
        savedDraft = draft   // the draft goes with the source
        write(updated, select: updated.indices.contains(selection) ? updated[selection].id : updated.last?.id,
              message: "Removed “\(removed.name)”")
    }

    func uniqueID(_ base: String) -> String {
        let stem = String(base.prefix(26))
        var candidate = stem
        var n = 2
        let taken = Set(definitions.map(\.id)).union(RadarSources.builtIn.map(\.id))
        while taken.contains(candidate) {
            candidate = "\(stem)-\(n)"
            n += 1
        }
        return candidate
    }

    private func write(_ updated: [CustomSourceDefinition], select id: String?, message: String) {
        do {
            try CustomSourceConfiguration.write(updated, to: fileURL)
            savedDraft = draft
            selection = nil
            reload(select: id)
            status = message
        } catch {
            status = "Cannot write \(fileURL.lastPathComponent): \(error.localizedDescription)"
        }
    }

    // MARK: Credentials

    func storeCredential() {
        let name = draft.credential.trimmingCharacters(in: .whitespaces)
        let credential = S3Credential(accessKeyID: accessKeyID.trimmingCharacters(in: .whitespacesAndNewlines),
                                      secretAccessKey: secretAccessKey.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !name.isEmpty else { status = "Give the credential a name first."; return }
        guard credential.isWellFormed else { status = "The access key and secret must be printable text without spaces."; return }
        do {
            try credentials.setCredential(credential, named: name)
            status = "Stored the key of “\(name)” in the Keychain"
        } catch {
            status = RadarErrorText.describe(error)
        }
        accessKeyID = ""
        secretAccessKey = ""
        refreshCredentialState()
        CustomSourcesFile.reload()   // sources read their key anew
    }

    func removeCredential() {
        let name = draft.credential.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        do {
            try credentials.removeCredential(named: name)
            status = "Removed the key of “\(name)” from the Keychain"
        } catch {
            status = RadarErrorText.describe(error)
        }
        refreshCredentialState()
        CustomSourcesFile.reload()
    }

    // MARK: Test

    /// Lists one UTC day with the draft as it stands (saved or not) and reports what it found or the error.
    func test() {
        guard !isTesting else { return }
        let (definition, conversion) = draft.definition()
        let resolved: ResolvedCustomSource
        do {
            guard conversion.isEmpty else { throw CustomSourceConfigError(problems: conversion, sourceLabel: "") }
            resolved = try definition.resolved()
        } catch {
            testResult = RadarErrorText.describe(error)
            return
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        let picked = Calendar.current.dateComponents([.year, .month, .day], from: testDay)
        guard let day = calendar.date(from: picked) else { return }
        let site = testSite.trimmingCharacters(in: .whitespaces)
        let source = CustomRadarSource(resolved, credentials: credentials)
        isTesting = true
        testResult = "Listing…"
        testTask = Task { [weak self] in
            let text: String
            do {
                text = try await source.test(day: day, siteID: site.isEmpty ? nil : site).summary
            } catch {
                text = RadarErrorText.describe(error)
            }
            await source.closeConnections()
            guard let self else { return }
            self.testResult = text
            self.isTesting = false
        }
    }

    func cancelTest() {
        testTask?.cancel()
    }
}

struct SourcesSettingsView: View {
    @Bindable var model: SourcesSettingsModel
    @State private var confirmRemove = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                sidebar.frame(width: 220)
                if model.selection != nil {
                    editor
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("No custom sources").font(.headline)
                        Text("Add an S3-compatible object store, an SFTP server or a local folder holding radar volumes "
                             + "(ODIM HDF5 or IRIS RAW). Sources are kept in sources.json; keys go to the Keychain.")
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            if let reason = model.readOnlyReason {
                Label(reason, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            ForEach(model.problems, id: \.self) { problem in
                Text(problem).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            }
            HStack {
                Text(model.status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Spacer()
                Text(model.fileURL.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled)
                Button("Show in Finder") {
                    let url = model.fileURL
                    if FileManager.default.fileExists(atPath: url.path) {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    } else {
                        NSWorkspace.shared.open(url.deletingLastPathComponent())
                    }
                }
                Button("Reload") { model.reload() }.help("Read sources.json again")
            }
        }
        .padding(12)
        .confirmationDialog("Remove “\(model.draft.name)”?", isPresented: $confirmRemove) {
            Button("Remove", role: .destructive) { model.remove() }
        } message: {
            Text("The source is removed from sources.json. Its Keychain key and cached files stay.")
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 6) {
            List(selection: Binding(get: { model.selection }, set: { model.select($0) })) {
                ForEach(model.definitions.indices, id: \.self) { i in
                    let d = model.definitions[i]
                    let valid = (try? d.resolved()) != nil
                    VStack(alignment: .leading, spacing: 2) {
                        Text(d.name).fontWeight(.semibold)
                        Text("\(d.id) · \(d.kind.rawValue)" + (valid ? "" : " · not loaded")).font(.caption)
                            .foregroundStyle(valid ? Color.secondary : Color.orange)
                    }
                    .tag(i)
                }
            }
            HStack(spacing: 4) {
                Button { model.add() } label: { Image(systemName: "plus") }.help("Add a source")
                Button { model.duplicate() } label: { Image(systemName: "plus.square.on.square") }.help("Duplicate")
                    .disabled(model.selection == nil)
                Button { confirmRemove = true } label: { Image(systemName: "minus") }.help("Remove")
                    .disabled(model.selection == nil)
            }
            .disabled(model.readOnlyReason != nil)
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 8) {
            Form {
                Section("Source") {
                    TextField("Id", text: $model.draft.id, prompt: Text("archive"))
                    TextField("Name", text: $model.draft.name)
                    TextField("Short name", text: $model.draft.shortName, prompt: Text("optional, ≤ 16 characters"))
                    TextField("Attribution", text: $model.draft.attribution, prompt: Text("licence or credit line"))
                    Picker("Kind", selection: $model.draft.kind) {
                        Text("S3-compatible object store").tag(CustomSourceDefinition.Kind.s3)
                        Text("SFTP server (system ssh)").tag(CustomSourceDefinition.Kind.sftp)
                        Text("Local folder").tag(CustomSourceDefinition.Kind.directory)
                    }
                }
                Section("Location") { location }
                Section("Files") {
                    TextField("Directory", text: $model.draft.directory, prompt: Text("{yyyy}/{MM}/{dd}/{site}/"))
                    TextField("File name", text: $model.draft.file, prompt: Text("{yyyy}{MM}{dd}{HH}{mm}_{site}.h5"))
                    Picker("Volumes", selection: $model.draft.group) {
                        Text("One file each").tag(CustomSourceDefinition.Grouping.none)
                        Text("Files with the same time").tag(CustomSourceDefinition.Grouping.time)
                        Text("Same time and task family").tag(CustomSourceDefinition.Grouping.family)
                    }
                    if model.draft.group == .family {
                        TextField("Family separator", text: $model.draft.familySeparator, prompt: Text("_ or -"))
                    }
                    Text("Placeholders: {yyyy} {MM} {dd} {HH} {mm} {ss} (UTC), {site} {site:upper} {site:lower}, {task}, {any}.")
                        .font(.caption).foregroundStyle(.secondary)
                    TextField("Radar id", text: $model.draft.siteID, prompt: Text("{site:lower} (optional)"))
                    Text("The id volumes of a radar get, from its code: \"xy{site:lower}\" makes ABC xyabc, to match another source.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Archive") {
                    TextField("First day", text: $model.draft.earliest, prompt: Text("YYYY-MM-DD (optional)"))
                    TextField("Last day", text: $model.draft.latest, prompt: Text("YYYY-MM-DD (optional)"))
                    TextField("Rolling: days kept", text: $model.draft.keepDays, prompt: Text("optional"))
                    TextField("Minutes between volumes", text: $model.draft.cadenceMinutes, prompt: Text("optional"))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Sites (optional; one per line: CODE, name, lat, lon, height)").font(.caption)
                        TextEditor(text: $model.draft.sites).font(.body.monospaced()).frame(minHeight: 60)
                        Text("Without sites, RadarView lists recent days to find them; positions then come from the files.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("Test") {
                    HStack {
                        DatePicker("Day (UTC)", selection: $model.testDay, displayedComponents: [.date])
                        TextField("Site", text: $model.testSite, prompt: Text("first found")).frame(width: 120)
                        if model.isTesting {
                            ProgressView().controlSize(.small)
                            Button("Cancel") { model.cancelTest() }
                        } else {
                            Button("Test") { model.test() }.help("List one day with the settings above (saved or not)")
                        }
                    }
                    if !model.testResult.isEmpty {
                        Text(model.testResult).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
            }
            .formStyle(.grouped)
            ForEach(model.draftProblems, id: \.self) { problem in
                Text(problem).font(.caption).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Revert") { model.revert() }.disabled(!model.isDirty)
                Button("Save") { model.save() }.keyboardShortcut("s").disabled(!model.isDirty || model.readOnlyReason != nil)
            }
        }
    }

    @ViewBuilder private var location: some View {
        switch model.draft.kind {
        case .s3:
            TextField("Endpoint", text: $model.draft.endpoint, prompt: Text("https://objects.example.org"))
            TextField("Bucket", text: $model.draft.bucket, prompt: Text("radar-{yyyy}"))
            Picker("Addressing", selection: $model.draft.addressing) {
                Text("Path (endpoint/bucket/key)").tag(CustomSourceDefinition.Addressing.path)
                Text("Virtual host (bucket.endpoint/key)").tag(CustomSourceDefinition.Addressing.virtual)
            }
            TextField("Region", text: $model.draft.region, prompt: Text("us-east-1"))
            TextField("Credential name", text: $model.draft.credential, prompt: Text("empty: anonymous"))
                .onChange(of: model.draft.credential) { model.refreshCredentialState() }
            Toggle("Use AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY when set", isOn: $model.draft.environmentCredentials)
            if !model.draft.credential.trimmingCharacters(in: .whitespaces).isEmpty {
                LabeledContent("Keychain") {
                    Text(model.hasStoredCredential ? "a key is stored" : "no key stored")
                        .foregroundStyle(model.hasStoredCredential ? Color.secondary : Color.orange)
                }
                SecureField("Access key id", text: $model.accessKeyID)
                SecureField("Secret access key", text: $model.secretAccessKey)
                HStack {
                    Spacer()
                    Button("Remove Key") { model.removeCredential() }.disabled(!model.hasStoredCredential)
                    Button("Store in Keychain") { model.storeCredential() }
                        .disabled(model.accessKeyID.isEmpty || model.secretAccessKey.isEmpty)
                }
            }
        case .sftp:
            TextField("Host", text: $model.draft.host, prompt: Text("archive.example.org or a ~/.ssh/config alias"))
            TextField("User", text: $model.draft.user, prompt: Text("optional (ssh config)"))
            TextField("Port", text: $model.draft.port, prompt: Text("22"))
            Text("Uses the system's ssh in batch mode: your ~/.ssh/config, ssh-agent and known_hosts. "
                 + "Connect once with ssh in Terminal so the host key is known; RadarView never asks for a password.")
                .font(.caption).foregroundStyle(.secondary)
        case .directory:
            HStack {
                TextField("Folder", text: $model.draft.root, prompt: Text("/Volumes/Archive/radar"))
                Button("Choose…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    if panel.runModal() == .OK, let url = panel.url { model.draft.root = url.path }
                }
            }
        }
    }
}

/// The settings window (one for the app): RadarView ▸ Settings… (⌘,).
final class SourcesSettingsWindowController: NSWindowController {
    private static var shared: SourcesSettingsWindowController?
    let model = SourcesSettingsModel()

    static func show() {
        let controller = shared ?? SourcesSettingsWindowController()
        shared = controller
        controller.model.reload()
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    private init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 640),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: true)
        window.title = "Settings — Sources"
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: SourcesSettingsView(model: model))
        window.setFrameAutosaveName("SourcesSettings")
        window.center()
        super.init(window: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

/// Target of RadarView ▸ Settings… (the menu is built before any window exists).
final class SettingsMenuTarget: NSObject {
    static let shared = SettingsMenuTarget()
    @objc func showSettings(_ sender: Any?) { SourcesSettingsWindowController.show() }
}
