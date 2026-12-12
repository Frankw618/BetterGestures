import AppKit
import Darwin
import GestureCore
import SwiftUI

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("FAIL " + message + "\n").utf8))
    exit(1)
}

/// This directory is always created by this invocation. No caller-supplied path is a cleanup target.
private struct FixtureDirectory {
    let url: URL
    private let inode: ino_t
    private let device: dev_t

    init() throws {
        var template = FileManager.default.temporaryDirectory.appendingPathComponent("BetterGestures-settings-XXXXXX").path.utf8CString
        let path = template.withUnsafeMutableBufferPointer { buffer in
            mkdtemp(buffer.baseAddress!).map { String(cString: $0) }
        }
        guard let path else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        url = URL(fileURLWithPath: path, isDirectory: true)
        FileHandle.standardError.write(Data(("Isolated directory (retained on failure): " + path + "\n").utf8))
        var info = stat()
        guard lstat(path, &info) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        inode = info.st_ino
        device = info.st_dev
    }

    func removeAfterSuccess() throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_ino == inode, info.st_dev == device,
              info.st_mode & S_IFMT == S_IFDIR,
              try FileManager.default.contentsOfDirectory(atPath: url.path) == ["config.json"] else {
            throw CocoaError(.fileWriteUnknown)
        }
        try FileManager.default.removeItem(at: url.appendingPathComponent("config.json"))
        guard rmdir(url.path) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }
}

@MainActor @Observable
private final class Model {
    private var editor: GestureConfigEditor
    @ObservationIgnored let directory: FixtureDirectory
    var fileURL: URL { editor.fileURL }
    var saved: [Gesture: GestureAction] { editor.resolved?.configuredBindings ?? [:] }
    var inactive: Set<Gesture> { editor.resolved?.inactiveBindings ?? [] }
    var conflict: (Gesture, String)? { editor.bindingConflict }

    init() throws {
        let directory = try FixtureDirectory()
        self.directory = directory
        editor = GestureConfigEditor(fileURL: directory.url.appendingPathComponent("config.json"))
        let config = GestureConfig(gestures: [
            Gesture.twoAnchorTipTapLeft.rawValue: "cmd+l", Gesture.twoAnchorTipTapRight.rawValue: "focus+cmd+t",
            Gesture.threeFingerHold.rawValue: "cmd+h", Gesture.threeAnchorTipTapLeft.rawValue: "cmd+j"
        ])
        try JSONEncoder().encode(config).write(to: fileURL, options: .withoutOverwriting)
        editor.reload()
        try verifyDisk()
        print("Isolated config", fileURL.path)
    }

    /// The fixture checks the editor against an independent disk read without
    /// replacing the state which will receive the next real row interaction.
    private func verifyDisk() throws {
        if let error = editor.errorMessage { fail("isolated editor: \(error)") }
        let saved = try JSONDecoder().decode(GestureConfig.self, from: Data(contentsOf: fileURL))
        guard saved.resolve() == editor.resolved else { fail("editor and disk diverged") }
    }

    func set(_ action: GestureAction?, for gesture: Gesture) {
        editor.setAction(action, for: gesture)
        do { try verifyDisk() } catch { fail("unable to reopen isolated config: \(error)") }
    }
}

@MainActor private final class Marker: NSView {
    static var rows: [Gesture: Marker] = [:]
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct RowMarker: NSViewRepresentable {
    let gesture: Gesture
    func makeNSView(context: Context) -> Marker {
        let view = Marker()
        Marker.rows[gesture] = view
        return view
    }
    func updateNSView(_ nsView: Marker, context: Context) {}
}

private struct Rows: View {
    let model: Model
    let gestures: [Gesture] = [.twoAnchorTipTapLeft, .twoAnchorTipTapRight, .threeFingerHold,
                               .threeAnchorTipTapLeft, .threeAnchorTipTapRight]
    var body: some View {
        VStack(alignment: .trailing, spacing: 14) {
            ForEach(gestures) { gesture in
                HStack {
                    Text(gesture.title)
                    Spacer()
                    GestureActionEditor(gesture: gesture, action: model.saved[gesture],
                        isInactive: model.inactive.contains(gesture),
                        conflict: model.conflict.flatMap { $0.0 == gesture ? $0.1 : nil }) {
                        model.set($0, for: gesture)
                    }
                    .background(RowMarker(gesture: gesture))
                }
            }
        }.padding()
    }
}

@MainActor
private final class Trial: NSObject {
    let model: Model
    let recorder = ShortcutRecorder()
    let window: NSWindow
    let left = Gesture.twoAnchorTipTapLeft
    let right = Gesture.twoAnchorTipTapRight
    let hold = Gesture.threeFingerHold
    let paused = Gesture.threeAnchorTipTapLeft
    let empty = Gesture.threeAnchorTipTapRight
    var steps: [() -> Void] = []
    var menuExpectation: ((NSMenu) -> Void)?

    override init() {
        do { model = try Model() } catch { fail(String(describing: error)) }
        window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 690, height: 320),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        window.title = "BetterGestures isolated gesture settings"
        window.contentView = NSHostingView(rootView: Rows(model: model).environment(recorder))
        NotificationCenter.default.addObserver(self, selector: #selector(tracking(_:)),
                                               name: NSMenu.didBeginTrackingNotification, object: nil)
    }

    func later(_ seconds: Double = 0.16, _ body: @escaping @MainActor () -> Void) {
        let timer = Timer(timeInterval: seconds, repeats: false) { _ in MainActor.assumeIsolated { body() } }
        for mode in [RunLoop.Mode.default, .eventTracking, .modalPanel] { RunLoop.main.add(timer, forMode: mode) }
    }

    func press(_ name: String, _ gesture: Gesture) {
        let id = name + "-" + gesture.rawValue
        guard BGPressControl(window, id) else { fail("unable to press \(id)") }
    }

    func record(_ gesture: Gesture, code: UInt16, flags: NSEvent.ModifierFlags = []) {
        press("record", gesture)
        guard recorder.gesture == gesture else { fail("recorder did not arm for \(gesture)") }
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                     timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                     context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!
        NSApp.postEvent(event, atStart: false)
    }

    func expect(_ gesture: Gesture, _ text: String?) {
        do {
            let config = try JSONDecoder().decode(GestureConfig.self, from: Data(contentsOf: model.fileURL))
            guard config.gestures[gesture.rawValue] == text else {
                fail("wanted \(gesture) = \(text ?? "nil"), got \(String(describing: config.gestures[gesture.rawValue]))")
            }
        } catch { fail("could not re-read config: \(error)") }
    }

    /// Read the actual notice in this specific row, including SwiftUI's combined or child text.
    /// Compare with the localized row titles independently of the product message formatter.
    func expectConflictingTipTaps(_ directions: [Gesture]) {
        let text = BGControlText(window, "binding-notice-" + hold.rawValue).joined(separator: " ")
        guard model.conflict?.0 == hold, text.contains(ConfigStore.BindingConflict.removeTipTapsFirst.localizedDescription)
        else { fail("missing conflict instruction on Hold row: \(text)") }
        var last = text.startIndex
        for gesture in [paused, empty] {
            let found = text.range(of: gesture.title)
            if directions.contains(gesture) {
                guard let found, found.lowerBound >= last else { fail("missing or out-of-order \(gesture.title): \(text)") }
                last = found.upperBound
            } else if found != nil { fail("unexpected unbound direction \(gesture.title): \(text)") }
        }
    }

    func clickWindow(_ point: NSPoint) {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                           context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            NSApp.postEvent(event, atStart: false)
        }
    }

    enum MenuChoice { case pointerOption, commandClick }

    func menu(_ gesture: Gesture, focus: Bool?, select: MenuChoice?) {
        menuExpectation = { menu in
            let items = menu.items.filter { !$0.isSeparatorItem && !$0.title.isEmpty }
            let click = items.filter { $0.title == String(localized: "⌘ + Tıklama") }
            let pointer = items.filter { $0.title == String(localized: "Önce imlecin altındaki pencereye odaklan") }
            guard click.count == 1, click[0].isEnabled, pointer.count == (focus == nil ? 0 : 1),
                  items.count == 1 + pointer.count, items.allSatisfy({ $0.submenu == nil }) else {
                fail("unexpected native menu: \(items.map(\.title))")
            }
            if let focus {
                guard (pointer[0].state == .on) == focus, pointer[0].isEnabled else { fail("wrong pointer option state") }
            }
            if let select {
                let selected = select == .commandClick ? click[0] : pointer[0]
                menu.performActionForItem(at: menu.index(of: selected))
            }
            menu.cancelTrackingWithoutAnimation()
        }
        guard let view = Marker.rows[gesture], view.window === window else { fail("missing row") }
        // Open SwiftUI's native menu with a mouse press inside this NSWindow only.
        let point = view.convert(NSPoint(x: view.bounds.maxX - 9, y: view.bounds.maxY - 13), to: nil)
        clickWindow(point)
    }

    @objc func tracking(_ notification: Notification) {
        guard let menu = notification.object as? NSMenu, let expected = menuExpectation else { return }
        menuExpectation = nil
        later(0.06) { expected(menu) }
    }

    func run() {
        steps = [
            { self.menu(self.left, focus: false, select: .pointerOption) },
            { self.expect(self.left, "focus+cmd+l"); self.menu(self.right, focus: true, select: nil) },
            { self.record(self.left, code: 53) },
            { self.expect(self.left, "focus+escape"); self.press("record", self.left) },
            { self.press("cancel-recording", self.left) },
            { self.expect(self.left, "focus+escape"); self.press("record", self.left) },
            { self.clickWindow(NSPoint(x: 8, y: 8)) },
            {
                guard self.recorder.gesture == nil else { fail("clicking outside the recorder kept recording") }
                self.expect(self.left, "focus+escape"); self.record(self.left, code: 40, flags: .command)
            },
            { self.expect(self.left, "focus+cmd+k"); self.menu(self.left, focus: true, select: .pointerOption) },
            { self.expect(self.left, "cmd+k"); self.press("clear", self.left) },
            { self.expect(self.left, nil); self.menu(self.left, focus: nil, select: .commandClick) },
            { self.expect(self.left, "cmd+click"); self.menu(self.left, focus: nil, select: nil) },
            { self.record(self.left, code: 15, flags: .command) },
            { self.expect(self.left, "cmd+r"); self.press("record", self.left); self.press("record", self.right) },
            { self.record(self.empty, code: 11, flags: .command) },
            {
                self.expect(self.empty, nil); self.expect(self.right, "focus+cmd+t")
                guard self.model.conflict?.0 == self.empty, self.model.inactive == [self.paused],
                      BGHasControl(self.window, "binding-notice-" + self.empty.rawValue),
                      BGHasControl(self.window, "binding-notice-" + self.paused.rawValue) else {
                    fail("missing conflict or paused notice")
                }
                self.menu(self.empty, focus: nil, select: .commandClick)
            },
            {
                self.expect(self.empty, nil)
                guard self.model.conflict?.0 == self.empty else { fail("preset did not reject conflicting TipTap") }
                self.press("clear", self.paused)
            },
            { self.expect(self.paused, nil); self.press("clear", self.hold) },
            { self.expect(self.hold, nil); self.record(self.empty, code: 11, flags: .command) },
            { self.expect(self.empty, "cmd+b"); self.record(self.paused, code: 38, flags: .command) },
            { self.expect(self.paused, "cmd+j"); self.record(self.hold, code: 4, flags: .command) },
            {
                self.expect(self.hold, nil); self.expect(self.paused, "cmd+j"); self.expect(self.empty, "cmd+b")
                self.expectConflictingTipTaps([self.paused, self.empty])
                self.menu(self.hold, focus: nil, select: .commandClick)
            },
            {
                self.expect(self.hold, nil)
                self.expectConflictingTipTaps([self.paused, self.empty])
                self.press("clear", self.paused)
            },
            { self.expect(self.paused, nil); self.record(self.hold, code: 4, flags: .command) },
            { self.expectConflictingTipTaps([self.empty]); self.press("clear", self.empty) },
            { self.expect(self.empty, nil); self.record(self.paused, code: 38, flags: .command) },
            { self.expect(self.paused, "cmd+j"); self.menu(self.hold, focus: nil, select: .commandClick) },
            {
                self.expectConflictingTipTaps([self.paused])
                self.expect(self.right, "focus+cmd+t")
            }
        ]
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        // SwiftUI can defer publishing its accessibility children until the
        // application's first AX read. Request only this fixture's own windows.
        DispatchQueue.global().async {
            var windows: CFTypeRef?
            let app = AXUIElementCreateApplication(getpid())
            _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
        }
        let deadline = DispatchTime.now() + .seconds(5)
        later(0) { self.next(until: deadline) }
    }

    // SwiftUI can publish its accessibility children after the window becomes key,
    // and rebuild them after a menu change. Only retry the read, never a step.
    private func pendingRow() -> String? {
        guard NSApp.isActive, window.isVisible, window.isKeyWindow, NSApp.keyWindow === window else {
            return "fixture window to become key in the foreground"
        }
        for gesture in [left, right, hold, paused, empty] {
            let id = "record-" + gesture.rawValue
            guard let marker = Marker.rows[gesture], marker.window === window,
                  !marker.bounds.isEmpty else { return "layout of " + id }
            guard BGHasControl(window, id) else { return id }
        }
        return nil
    }

    func next(until deadline: DispatchTime = .now() + .seconds(5)) {
        guard menuExpectation == nil else { fail("native menu failed to open") }
        guard !steps.isEmpty else {
            do { try model.directory.removeAfterSuccess() } catch { fail("isolated-directory cleanup failed: \(error)") }
            print("PASS row menus, focus option in both directions, bare Escape, Cancel, click-away, re-record, clear, other-row isolation, recorded and preset conflicts, left/right/both conflict instructions, imported paused mappings and owned-directory cleanup")
            exit(0)
        }
        let waiting = pendingRow()
        guard DispatchTime.now() < deadline else { fail("timed out waiting for \(waiting ?? "settings rows")") }
        if waiting != nil {
            later(0.05) { self.next(until: deadline) }
            return
        }
        steps.removeFirst()()
        later { self.next() }
    }
}

@main struct Entry {
    @MainActor static func main() {
        if CommandLine.arguments.dropFirst().elementsEqual(["--check-fixture"]) {
            do {
                let model = try Model(), folder = model.directory.url
                let unexpected = folder.appendingPathComponent("self-check-sentinel")
                try Data().write(to: unexpected, options: .withoutOverwriting)
                do { try model.directory.removeAfterSuccess(); fail("cleaned an unexpected file") }
                catch { guard FileManager.default.fileExists(atPath: model.fileURL.path),
                              FileManager.default.fileExists(atPath: unexpected.path) else { fail("lost failure evidence") } }
                try FileManager.default.removeItem(at: unexpected)
                try model.directory.removeAfterSuccess()
                guard !FileManager.default.fileExists(atPath: folder.path) else { fail("successful fixture directory survived") }
                print("PASS owned-directory cleanup and retention of unexpected files")
            } catch { fail("fixture self-check: \(error)") }
            return
        }
        guard CommandLine.arguments.count == 1 else { fail("usage: GestureSettingsAcceptance [--check-fixture]") }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.finishLaunching()
        let trial = Trial()
        DispatchQueue.global().asyncAfter(deadline: .now() + 30) { fail("isolated window timed out") }
        trial.run()
        withExtendedLifetime(trial) { app.run() }
    }
}
