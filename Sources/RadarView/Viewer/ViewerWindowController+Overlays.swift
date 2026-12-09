import AppKit
import RadarRender

extension ViewerWindowController {
    /// ⌥O: an observer at the cursor (pinned, else under the pointer, else the focused map's centre), with bearing rays
    /// and range rings typed into a small form. The values are kept for the next observer.
    func askObserver() {
        let point = model.annotationPoint ?? model.viewports[safe: model.focused]?.camera?.centre
        guard let point else {
            model.note("Observer: point at the map first", isError: true)
            return
        }
        let last = model.lastObserver
        let alert = NSAlert()
        alert.messageText = "Observer at " + Presentation.coordinate(point)
        alert.informativeText = "Lines of sight (bearings from north, degrees) and range rings around the observer, drawn on "
            + "every map view and in exported images until cleared (⌥⇧O). Leave bearings or rings empty to draw none."
        let fields = last.fields
        let labelField = NSTextField(string: last.label)
        let bearingsField = NSTextField(string: fields.bearings)
        bearingsField.placeholderString = "e.g. 215 229 248"
        let lengthField = NSTextField(string: fields.length)
        let ringsField = NSTextField(string: fields.rings)
        ringsField.placeholderString = "e.g. 10 20 30"
        let rows: [(String, NSTextField)] = [("Name", labelField), ("Bearings °", bearingsField), ("Ray length km", lengthField),
                                             ("Rings km", ringsField)]
        let grid = NSGridView(views: rows.map { [NSTextField(labelWithString: $0.0), $0.1] })
        grid.column(at: 1).width = 200
        grid.rowSpacing = 6
        grid.frame = NSRect(x: 0, y: 0, width: 310, height: 4 * 22 + 3 * 6)
        alert.accessoryView = grid
        alert.window.initialFirstResponder = bearingsField
        alert.addButton(withTitle: "Place")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        switch ObserverSpec.parse(label: labelField.stringValue, bearings: bearingsField.stringValue, length: lengthField.stringValue,
                                  rings: ringsField.stringValue) {
        case .success(let spec): model.placeObserver(spec, at: point)
        case .failure(let error): model.note("Observer: " + error.message, isError: true)
        }
    }

    /// The lightning window: ±minutes around the data time (empty: half the volume interval).
    func askLightningWindow() {
        let alert = NSAlert()
        alert.messageText = "Lightning time window"
        alert.informativeText = "Strokes within ± this many minutes of each view's data time are drawn. Leave empty for half "
            + "the interval between the loaded volumes (±2.5 min for a 5-minute cadence, so each stroke appears in one frame).\n\nNow: "
            + LightningPlanner.window(model.lightningWindowMinutes)
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.stringValue = model.lightning.windowMinutes.map { String(format: "%g", $0) } ?? ""
        field.placeholderString = "minutes, e.g. 5 (empty: auto)"
        alert.accessoryView = field
        alert.addButton(withTitle: "Set")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespaces)
        if text.isEmpty {
            model.setLightningWindow(nil)
        } else if let minutes = Double(text.replacingOccurrences(of: "±", with: "")), minutes > 0, minutes <= 60 {
            model.setLightningWindow(minutes)
        } else {
            model.note("Lightning window: minutes, 0…60", isError: true)
        }
    }
}
