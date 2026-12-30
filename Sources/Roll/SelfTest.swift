import AppKit
import RollKit
import simd

/// Drives the real window with real events: `Roll --selftest <folder>`.
/// Uses throwaway storage and a private clipboard. Takes about 20 seconds.
@MainActor final class SelfTest {
    private let c: StageController
    private let out: URL
    private var failures = 0
    private let board = NSPasteboard(name: .init("io.github.fffabs.roll.selftest"))
    private let suite = "io.github.fffabs.roll.selftest"

    private let notch: Bool
    private var binned = "", binnedName = ""

    init(out: String, notch: Bool) {
        self.notch = notch
        self.out = URL(fileURLWithPath: out, isDirectory: true)
        try? FileManager.default.createDirectory(at: self.out, withIntermediateDirectories: true)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("roll-selftest-\(ProcessInfo.processInfo.processIdentifier)")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        UserDefaults.standard.removePersistentDomain(forName: suite)
        let store = Store(defaults: UserDefaults(suiteName: suite)!, folder: tmp)
        store.side = .left; store.sounds = false; store.notch = notch
        c = StageController(renderer: try! Renderer(), store: store)
        c.pasteboard = board
        store.recycle = { [weak self] in self?.binned = (try? String(contentsOf: $0, encoding: .utf8)) ?? ""; self?.binnedName = $0.lastPathComponent }
        c.scriptedMouse = [900, 500]
    }

    private func check(_ ok: Bool, _ what: String) { print(ok ? "ok   \(what)" : "FAIL \(what)"); if !ok { failures += 1 } }
    /// Until everything has come to rest and controls have appeared.
    private func rest() async {
        await wait(0.1); var n = 0
        while c.stage.awake, n < 300 { await wait(0.02); n += 1 }
        await wait(0.35)
    }
    private func wait(_ s: Double) async { try? await Task.sleep(for: .seconds(s)) }

    private func mouse(_ t: NSEvent.EventType, _ p: SIMD2<Float>) {
        c.scriptedMouse = p
        let w = NSPoint(x: CGFloat(p.x) - c.origin.x, y: CGFloat(p.y) - c.origin.y)
        if let e = NSEvent.mouseEvent(with: t, location: w, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: c.panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) { c.panel.sendEvent(e) }
    }
    private func drag(_ a: SIMD2<Float>, _ d: SIMD2<Float>, _ time: Double) async {
        mouse(.leftMouseDown, a)
        if case .none = c.stage.drag { print("note press at \(a) hit nothing: ignoring=\(c.panel.ignoresMouseEvents) window=\(c.panel.frame) hit=\(c.stage.hit(a))") }
        let n = max(4, Int(time * 60))
        for i in 1...n { mouse(.leftMouseDragged, a + d * Float(i) / Float(n)); await wait(1 / 60) }
        mouse(.leftMouseUp, a + d)
    }
    private func key(_ s: String, _ code: UInt16 = 0, _ m: NSEvent.ModifierFlags = []) {
        guard let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: m, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: c.panel.windowNumber, context: nil, characters: s, charactersIgnoringModifiers: s, isARepeat: false, keyCode: code) else { return }
        if m.contains(.command) { _ = c.panel.performKeyEquivalent(with: e) } else { c.panel.sendEvent(e) }
    }
    /// A picture of this window only.
    private func shot(_ name: String) {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-o", "-l\(c.panel.windowNumber)", out.appendingPathComponent(name + ".png").path]
        try? p.run(); p.waitUntilExit()
    }

    func run() async {
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: c.panel, queue: .main) { _ in
            let who = NSWorkspace.shared.frontmostApplication?.localizedName ?? "nobody"
            print("note the test window lost the keyboard (in front: \(who)); results after this may not count")
        }
        await rest()
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let idle = c.panel.frame.size
        check(idle.width < 300 && !c.stage.awake, "rests in a small window (\(Int(idle.width))×\(Int(idle.height)))")
        shot("1-idle")
        if notch {
            let mid = c.stage.toStage([0, -10])
            check(c.stage.length.value <= Stage.hidden, "no paper shows until you reach for it")
            check({ if case .none = c.stage.hit(mid) { return true }; return false }(), "the place below the notch is not in the way")
            c.scriptedMouse = [c.stage.notch!.midX, c.stage.postY + 12]; c.trackMouse(); await rest(); shot("1-reached")
            check(c.stage.paperRect.minY < CGFloat(c.stage.postY) - 25, "reaching the notch brings out a tab")
            check(c.stage.paperRect.width < CGFloat(c.stage.notch!.width), "the tab fits under the notch")
            check({ if case .roll = c.stage.hit(mid) { return true }; return false }(), "the tab can be grabbed")
            check({ if case .none = c.stage.hit(mid + [110, 0]) { return true }; return false }(), "the menu bar beside it is left alone")
        }

        let s = c.stage
        await drag(s.toStage([s.paperX + 120, -16]), [40, -190], 0.5)
        await rest()
        check(s.sheetsOut == 1, "a pull leaves whole sheets hanging (\(s.sheetsOut))")
        check(c.panel.isKeyWindow && c.panel.firstResponder === c.ink.view, "ready to type")
        check(NSWorkspace.shared.frontmostApplication?.processIdentifier == front, "typing does not take over from the app in front")
        for ch in "Call the plumber" { key(String(ch)) }
        check(c.ink.text == "Call the plumber", "typing lands on the paper (\(c.ink.text))")
        c.ink.view.insertText("\nbefore 4, ask about the upstairs valve\n\nmilk, limes, AA batteries\n\nsmall paper, big ideas", replacementRange: NSRange(location: NSNotFound, length: 0))
        await rest()
        check(s.sheetsOut >= 2, "paper feeds itself as text grows (\(s.sheetsOut) sheets)")
        check(c.controls.shown && c.controls.mode == .hanging, "Tear off is offered")
        check(c.host.frame.width > 60 && c.view.bounds.contains(c.host.frame), "controls are on screen (\(c.host.frame))")
        shot("2-written")

        // Text is where the pointer thinks it is.
        let tv = c.ink.view, mid = tv.convert(NSPoint(x: 30, y: 10), to: c.view)
        check(c.target(at: mid) === tv, "pointer over writing selects text")
        check(c.target(at: tv.convert(NSPoint(x: 60, y: tv.bounds.height - 6), to: c.view)) == nil, "blank paper is for grabbing")
        key("a", 0, .command); check(tv.selectedRange().length == (c.ink.text as NSString).length, "⌘A selects")
        await wait(0.2); shot("3-selected")
        let long = String(repeating: "All work and no play. ", count: 900)
        let before = c.ink.text
        tv.setSelectedRange(NSRange(location: 0, length: 0)); tv.insertText(long, replacementRange: NSRange(location: 0, length: 0))
        check(c.ink.text == before, "text that cannot fit is refused and nothing is lost")
        await rest()

        let out0 = s.sheetsOut, left = s.remaining
        await drag(s.toStage([s.paperX + 150, s.y(at: 20)]), [260, 10], 0.7)
        check(s.loose.count == 1 && s.remaining == (notch ? left : left - out0), "a sideways pull tears it off")
        check(c.ink.text.isEmpty, "the roll is blank again")
        await rest()
        check(c.controls.shown && c.controls.mode == .loose(blank: false), "Copy, Save and Toss are offered")
        shot("4-torn")
        if let l = s.loose.first {
            check(c.portrait(l).map { $0.count > 20_000 } ?? false, "saves as a picture")
            if let d = c.portrait(l) { try? d.write(to: out.appendingPathComponent("sheet.png")) }
        }
        key("c", 8, .command)
        check(board.string(forType: .string) == before, "⌘C copies exactly what was written")
        await rest(); check(s.loose.isEmpty, "a copied sheet leaves")

        check(c.store.torn.first?.text == before, "torn sheets are kept")
        if let t = c.store.torn.first { c.bringBack(t); await rest(); check(s.loose.count == 1 && !s.awake, "a kept sheet can come back") }
        key("\u{7f}", 51); await wait(0.35); shot("5-crumpled"); await rest()
        check(s.loose.isEmpty, "⌫ tosses it")

        // Dropped on the Trash. macOS runs the real drag, so this starts where the drop is reported.
        c.toggle(); await rest(); c.ink.view.insertText("for: the bin/now", replacementRange: NSRange(location: 0, length: 0)); await rest()
        key("\r", 36, .command); await rest()
        if let l = s.loose.first {
            let had = c.store.torn.count, f = c.panel.frame
            mouse(.leftMouseDown, l.center - [0, 60]); mouse(.leftMouseDragged, [900, 200])
            c.dropped(at: NSPoint(x: f.minX + 900, y: f.minY + 200), inTrash: false); await rest()
            check(s.loose.count == 1 && binned.isEmpty, "let go elsewhere and it stays")
            mouse(.leftMouseDown, l.center - [0, 60]); mouse(.leftMouseDragged, [1500, 30])
            c.dropped(at: NSPoint(x: f.minX + 1500, y: f.minY + 30), inTrash: true); await wait(0.4); shot("5-binned"); await rest()
            check(s.loose.isEmpty && binned == "for: the bin/now" && binnedName == "for the bin now.txt" , "dropping it on the Trash deletes it (\(binnedName))")
            check(c.store.torn.count == had - 1, "and it is gone from Torn Sheets")
        } else { check(false, "there is a sheet to bin") }

        c.toggle(); await rest(); key("x"); await wait(0.3)
        key("\r", 36, .command); await rest()
        check(s.loose.count == 1, "⌘↩ tears off")
        key("\u{7f}", 51); await rest()
        c.changeRoll(); await rest()
        check(notch || s.remaining == PaperSpec.sheetsPerRoll, "a new roll goes on")
        // The switch, with paper out, there and back.
        c.toggle(); await rest()
        let ready = c.panel.isKeyWindow
        c.set(notch: !notch); await rest()
        // Blank paper rolls itself up whenever the keyboard goes elsewhere, so only judge that if it did not.
        print("note blank paper: keyboard before \(ready), after \(c.panel.isKeyWindow), \(s.sheetsOut) out")
        if s.sheetsOut == 0 { s.open(); c.panel.makeKey(); await rest() }
        c.ink.view.insertText("still here", replacementRange: NSRange(location: 0, length: 0)); await rest()
        c.set(notch: notch); await rest(); c.set(notch: !notch); await rest()
        check((s.notch != nil) == !notch && s.sheetsOut >= 1 && c.ink.text.contains("still here"), "switching keeps written paper out"); shot("6-switched")
        c.ink.view.selectAll(nil); c.ink.view.insertText("", replacementRange: c.ink.view.selectedRange())
        c.set(notch: notch); await rest(); s.close(); c.wake()
        c.scriptedMouse = [900, 500]; c.trackMouse(); await rest(); await rest()
        if notch { check(s.length.value <= Stage.hidden, "the paper hides again") }
        check(c.panel.frame.width < 300 && !s.awake, "goes back to resting")
        UserDefaults.standard.removePersistentDomain(forName: suite)
        print(failures == 0 ? "all good" : "\(failures) failed"); exit(failures == 0 ? 0 : 1)
    }
}
