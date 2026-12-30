import AppKit
import Carbon.HIToolbox
import RollKit
import ServiceManagement

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var controller: StageController!
    private let store = Store()
    private var item: NSStatusItem!
    private let menu = NSMenu()
    private var hotKey: HotKey?

    func applicationDidFinishLaunching(_ n: Notification) {
        do { controller = StageController(renderer: try Renderer(), store: store) }
        catch {
            let a = NSAlert(); a.messageText = "Roll can’t start"; a.informativeText = error.localizedDescription
            a.runModal(); NSApp.terminate(nil); return
        }
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = AppDelegate.glyph()
        item.button?.setAccessibilityLabel("Roll")
        menu.delegate = self; item.menu = menu
        controller.menuBarSpot = { [weak self] in
            guard let w = self?.item.button?.window, w.isVisible else { return nil }
            return NSPoint(x: w.frame.midX, y: w.frame.midY)
        }
        controller.contextMenu = { [weak self] in
            guard let self else { return nil }
            let m = NSMenu(); self.fill(m); return m
        }
        hotKey = HotKey(key: kVK_ANSI_R, modifiers: controlKey | optionKey) { [weak self] in self?.controller.toggle() }
        if !store.welcomed {
            store.welcomed = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in self?.controller.welcome() }
        }
    }
    func applicationShouldHandleReopen(_ s: NSApplication, hasVisibleWindows: Bool) -> Bool { if !controller.isOpen { controller.toggle() }; return false }

    // MARK: Menu

    func menuNeedsUpdate(_ m: NSMenu) { fill(m) }

    private func add(_ m: NSMenu, _ title: String, on: Bool = false, enabled: Bool = true, key: String = "", mods: NSEvent.ModifierFlags = [], _ action: @escaping () -> Void) {
        let i = ActionItem(title: title, action: action); i.state = on ? .on : .off; i.isEnabled = enabled
        i.keyEquivalent = key; i.keyEquivalentModifierMask = mods
        m.addItem(i)
    }
    private func sub(_ m: NSMenu, _ title: String, enabled: Bool = true, _ build: (NSMenu) -> Void) {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: ""), s = NSMenu(title: title)
        s.autoenablesItems = false; build(s); i.submenu = s; i.isEnabled = enabled; m.addItem(i)
    }

    private func fill(_ m: NSMenu) {
        m.removeAllItems(); m.autoenablesItems = false
        let c = controller!
        add(m, c.isOpen ? "Roll Up" : "Pull Out Paper", key: "r", mods: [.control, .option]) { c.toggle() }
        add(m, "Tear Off", enabled: c.stage.isWritable, key: "\r", mods: .command) { c.tearOff() }
        m.addItem(.separator())
        sub(m, "Torn Sheets") { s in
            if store.torn.isEmpty { add(s, "Nothing torn off yet", enabled: false) {} }
            for t in store.torn.prefix(12) { add(s, t.title) { c.bringBack(t) } }
            if !store.torn.isEmpty { s.addItem(.separator()); add(s, "Clear Torn Sheets") { [weak self] in self?.clear() } }
        }
        m.addItem(.separator())
        sub(m, "Pen") { s in for p in Pen.allCases { add(s, p.title, on: store.pen == p) { c.set(pen: p) } } }
        add(m, "Pull From the Notch", on: store.notch) { [store] in c.set(notch: !store.notch) }
        sub(m, "Paper Hangs", enabled: !store.notch) { s in
            add(s, "Over", on: store.hang == .over) { c.set(hang: .over) }
            add(s, "Under", on: store.hang == .under) { c.set(hang: .under) }
        }
        sub(m, "Side of Display", enabled: !store.notch) { s in
            add(s, "Left", on: store.side == .left) { c.set(side: .left) }
            add(s, "Right", on: store.side == .right) { c.set(side: .right) }
        }
        add(m, "Sounds", on: store.sounds) { [store] in c.set(sounds: !store.sounds) }
        let login = SMAppService.mainApp.status == .enabled
        add(m, "Open at Login", on: login) { [weak self] in self?.setLogin(!login) }
        if !store.notch {                                     // paper from the notch never runs out
            m.addItem(.separator())
            let n = c.stage.remaining
            add(m, "Put On a New Roll", enabled: n < PaperSpec.sheetsPerRoll) { c.changeRoll() }
            add(m, n == 0 ? "This roll is finished" : n == 1 ? "1 sheet left" : "\(n) sheets left", enabled: false) {}
        }
        m.addItem(.separator())
        add(m, "Quit Roll", key: "q", mods: .command) { NSApp.terminate(nil) }
    }

    private func setLogin(_ on: Bool) {
        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
        catch { NSApp.activate(); NSAlert(error: error).runModal() }
    }
    private func clear() {
        let a = NSAlert()
        a.messageText = "Clear all torn sheets?"
        a.informativeText = "This deletes the text of every sheet you have torn off. It can’t be undone."
        a.addButton(withTitle: "Clear").hasDestructiveAction = true; a.addButton(withTitle: "Cancel")
        NSApp.activate()
        if a.runModal() == .alertFirstButtonReturn { store.clearTorn() }
    }

    /// Menu bar glyph: the roll from the side with a sheet hanging down.
    static func glyph() -> NSImage {
        let i = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            NSColor.black.set()
            let body = NSBezierPath()
            body.move(to: NSPoint(x: 5.2, y: 15.2)); body.line(to: NSPoint(x: 13.4, y: 15.2))
            body.curve(to: NSPoint(x: 15.6, y: 10.6), controlPoint1: NSPoint(x: 14.8, y: 15.2), controlPoint2: NSPoint(x: 15.6, y: 13.2))
            body.line(to: NSPoint(x: 15.6, y: 2.8))
            var x = 15.6
            while x > 7.6 { x -= 1.35; body.line(to: NSPoint(x: max(x, 7.5), y: Int(x / 1.35) % 2 == 0 ? 2.1 : 3.3)) }
            body.line(to: NSPoint(x: 7.5, y: 10.6))
            body.lineWidth = 1.3; body.lineJoinStyle = .round; body.stroke()
            let end = NSBezierPath(ovalIn: NSRect(x: 2.7, y: 6.0, width: 4.8, height: 9.2)); end.lineWidth = 1.3; end.stroke()
            NSBezierPath(ovalIn: NSRect(x: 4.2, y: 8.9, width: 1.8, height: 3.4)).fill()
            return true
        }
        i.isTemplate = true; return i
    }
}

private final class ActionItem: NSMenuItem {
    private let run: () -> Void
    init(title: String, action: @escaping () -> Void) {
        run = action
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { run() }
}
