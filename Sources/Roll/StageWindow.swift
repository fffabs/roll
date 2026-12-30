import AppKit
import QuartzCore
import RollKit
import simd
import SwiftUI
import UniformTypeIdentifiers

/// Floats above other windows and takes typing without pulling you out of the app you are in.
final class StagePanel: NSPanel {
    var onKey: (NSEvent) -> Bool = { _ in false }
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false; backgroundColor = .clear; hasShadow = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false; isMovable = false; animationBehavior = .none
        isReleasedWhenClosed = false; acceptsMouseMovedEvents = true
        title = "Roll"
    }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ r: NSRect, to s: NSScreen?) -> NSRect { r }
    override func performKeyEquivalent(with e: NSEvent) -> Bool { onKey(e) || super.performKeyEquivalent(with: e) }
}

final class ControlsHost: NSHostingView<Controls> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Receives the pointer and hosts the Metal layer.
final class StageView: NSView, CALayerDelegate, NSDraggingSource {
    weak var owner: StageController?
    let metal = CAMetalLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }
    required init?(coder: NSCoder) { fatalError() }
    override func makeBackingLayer() -> CALayer {
        metal.isOpaque = false; metal.pixelFormat = Renderer.format; metal.framebufferOnly = true
        metal.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        metal.allowsNextDrawableTimeout = true
        return metal
    }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect], owner: self))
    }
    override func hitTest(_ p: NSPoint) -> NSView? { owner?.target(at: convert(p, from: superview)) ?? self }
    override func mouseMoved(with e: NSEvent) { owner?.trackMouse() }
    override func mouseExited(with e: NSEvent) { owner?.trackMouse() }
    override func cursorUpdate(with e: NSEvent) { owner?.updateCursor() }
    override func mouseDown(with e: NSEvent) { owner?.down(e) }
    override func mouseDragged(with e: NSEvent) { owner?.dragged(e) }
    override func mouseUp(with e: NSEvent) { owner?.up(e) }
    // A loose sheet travels as a real drag, so the Trash in the Dock knows about it. It carries
    // nothing other apps could accept; let go anywhere else and the sheet simply stays there.
    func draggingSession(_ s: NSDraggingSession, sourceOperationMaskFor c: NSDraggingContext) -> NSDragOperation { c == .outsideApplication ? .delete : [] }
    func ignoreModifierKeys(for s: NSDraggingSession) -> Bool { true }
    func draggingSession(_ s: NSDraggingSession, movedTo p: NSPoint) { owner?.carried(to: p) }
    func draggingSession(_ s: NSDraggingSession, endedAt p: NSPoint, operation o: NSDragOperation) { owner?.dropped(at: p, inTrash: o.contains(.delete)) }
    override func scrollWheel(with e: NSEvent) { owner?.scroll(e) }
    override func rightMouseDown(with e: NSEvent) { owner?.menu(e) }
    override func keyDown(with e: NSEvent) { if owner?.key(e) != true { super.keyDown(with: e) } }
}

/// Connects the stage to a real window, the pointer, the keyboard and the display's clock.
@MainActor final class StageController: NSObject, NSWindowDelegate {
    let stage = Stage()
    let ink: Ink
    let store: Store
    let sound = Sound()
    private let renderer: Renderer
    let panel = StagePanel()
    let view = StageView(frame: .zero)
    let controls = ControlsModel()
    private(set) var host: ControlsHost!
    var pasteboard = NSPasteboard.general
    private var link: CADisplayLink?
    private var last: CFTimeInterval = 0
    private var needsDraw = true
    private var monitors: [Any] = []
    private var blink: Timer?
    private var caretOn = true
    private var fresh: Loose?
    private var saving = false
    private var expanded: Bool?
    private var restingFrames = 0

    /// Where copied sheets fly to, in screen coordinates.
    var menuBarSpot: () -> NSPoint? = { nil }
    var contextMenu: () -> NSMenu? = { nil }
    var onTorn: () -> Void = {}

    init(renderer: Renderer, store: Store) {
        self.renderer = renderer; self.store = store
        ink = Ink(device: renderer.device, queue: renderer.queue, pen: store.pen)
        super.init()
        view.owner = self
        view.metal.device = renderer.device
        view.metal.maximumDrawableCount = 3
        panel.contentView = view
        panel.delegate = self
        view.addSubview(ink.view)

        controls.tear = { [weak self] in self?.tearOff() }
        controls.copy = { [weak self] in self?.copyText() }
        controls.save = { [weak self] in self?.save() }
        controls.toss = { [weak self] in self?.toss() }
        host = ControlsHost(rootView: Controls(model: controls))
        host.sizingOptions = [.intrinsicContentSize]
        host.isHidden = true
        view.addSubview(host)

        stage.side = store.side; stage.hang = store.hang
        stage.remaining = store.remaining; stage.perforation = store.perforation
        stage.emit = { [weak self] in self?.handle($0) }
        stage.harvest = { [weak self] in self?.harvest() ?? ("", nil) }
        sound.enabled = store.sounds

        ink.limit = { [weak self] in self?.stage.limit ?? 5 }
        ink.onChange = { [weak self] in self?.textChanged() }
        ink.onSelection = { [weak self] in self?.showCaret() }
        ink.onRefuse = { [weak self] in self?.refuse() }
        ink.onCommand = { [weak self] sel in
            if sel == #selector(NSResponder.cancelOperation(_:)) { self?.stage.close(); return true }
            return false
        }
        ink.view.onFocusChange = { [weak self] in DispatchQueue.main.async { self?.showCaret() } }
        panel.onKey = { [weak self] in self?.keyEquivalent($0) ?? false }

        relayout()
        ink.text = store.draft
        syncInk()

        let link = view.displayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link

        let moves: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
        if let m = NSEvent.addGlobalMonitorForEvents(matching: moves, handler: { [weak self] _ in self?.trackMouse() }) { monitors.append(m) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in self?.clickedElsewhere() }) { monitors.append(m) }
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(accessibilityChanged), name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        accessibilityChanged()
        panel.orderFrontRegardless()
        wake()
        DispatchQueue.main.async { [weak self] in self?.sound.warmUp() }
    }

    // MARK: Layout

    /// The display with the menu bar. In notch mode, the one that has a notch if there is one.
    private var screen: NSScreen {
        let all = NSScreen.screens
        return (store.notch ? all.first { $0.safeAreaInsets.top > 0 } : nil) ?? all.first ?? NSScreen.main!
    }

    private func notch(on s: NSScreen) -> Notch {
        let w = s.frame.width
        if s.safeAreaInsets.top > 0, let l = s.auxiliaryTopLeftArea?.width, let r = s.auxiliaryTopRightArea?.width, w - l - r > 40 {
            return Notch(midX: Float(l + w - r) / 2, width: Float(w - l - r), depth: Float(s.safeAreaInsets.top))
        }
        // No notch here: hang a small black one from the menu bar.
        return Notch(midX: Float(w / 2), width: 172, depth: Float(max(14, s.frame.maxY - s.visibleFrame.maxY)))
    }

    private func relayout() {
        let s = screen, f = s.frame, v = s.visibleFrame
        stage.frame = CGRect(origin: .zero, size: f.size)
        stage.usable = CGRect(x: v.minX - f.minX, y: v.minY - f.minY, width: v.width, height: v.height)
        let lo = Float(stage.usable.minY) + 260, hi = Float(stage.usable.maxY) - 70
        stage.notch = store.notch ? notch(on: s) : nil
        if let n = stage.notch { stage.postY = Float(f.height) - n.depth }
        else { stage.postY = max(lo, min(hi, Float(stage.usable.minY + stage.usable.height * store.height))) }
        // The slot has to cover the menu bar while it is wide.
        setLevel()
        stage.needed = ink.sheets
        expanded = nil
        fitWindow()
        wake()
    }
    @objc private func screensChanged() { ink.restyle(); relayout() }
    @objc private func accessibilityChanged() { stage.calm = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// The window covers the display only while something is going on. At rest it is a small patch
    /// around the roll. Its outer top corner (or top middle, at the notch) never moves, so the picture stays put while it resizes.
    private func fitWindow() {
        let want = !stage.isIdle || controls.shown
        guard want != expanded else { return }
        expanded = want
        let f = screen.frame
        var r = CGRect(origin: .zero, size: f.size)
        if !want {
            let w: CGFloat = 200, bottom = max(0, CGFloat(stage.postY) - 110)
            r = CGRect(x: stage.isRight ? f.width - w : 0, y: bottom, width: w, height: f.height - bottom)
            if let n = stage.notch { r.origin.x = CGFloat(n.midX) - 130; r.size.width = 260 }
        }
        view.metal.contentsGravity = stage.notch != nil ? .top : stage.isRight ? .topRight : .topLeft
        let scale = screen.backingScaleFactor
        CATransaction.begin(); CATransaction.setDisableActions(true)
        panel.setFrame(r.offsetBy(dx: f.minX, dy: f.minY), display: false)
        view.metal.contentsScale = scale
        view.metal.drawableSize = CGSize(width: r.width * scale, height: r.height * scale)
        view.metal.presentsWithTransaction = true
        draw(synchronous: true)
        view.metal.presentsWithTransaction = false
        CATransaction.commit()
        placeSubviews()
    }

    /// Above the menu bar at the notch, but below the Dock while a sheet is carried to the Trash.
    private func setLevel() {
        let want: NSWindow.Level = store.notch && !carrying ? .statusBar : .floating
        if panel.level != want { panel.level = want }
    }

    /// Window origin in stage coordinates.
    var origin: CGPoint { CGPoint(x: panel.frame.minX - screen.frame.minX, y: panel.frame.minY - screen.frame.minY) }
    private func toView(_ r: CGRect) -> CGRect { r.offsetBy(dx: -origin.x, dy: -origin.y) }
    private func point(_ e: NSEvent) -> SIMD2<Float> {
        let p = view.convert(e.locationInWindow, from: nil)
        return SIMD2(Float(p.x + origin.x), Float(p.y + origin.y))
    }
    /// Set by the self-test so that your own pointer cannot join in.
    var scriptedMouse: SIMD2<Float>?
    private var mouse: SIMD2<Float> {
        if let scriptedMouse { return scriptedMouse }
        let p = NSEvent.mouseLocation, f = screen.frame
        return SIMD2(Float(p.x - f.minX), Float(p.y - f.minY))
    }

    private func placeSubviews() {
        let w = stage.writingRect
        let r = toView(CGRect(x: w.minX + CGFloat(PaperSpec.marginX), y: w.minY, width: Ink.textWidth, height: max(20, w.height)))
        if ink.view.frame != r { ink.view.frame = r }

        // Never leave the strip lying around without a place to be.
        let size = host.fittingSize
        guard size.width > 30, let a = controlAnchor() else { host.isHidden = true; return }
        if controls.shown { host.isHidden = false }
        var o = CGPoint(x: a.midX - size.width / 2, y: a.minY - size.height - 2)
        let u = stage.usable
        if o.y < u.minY {
            // No room underneath: sit beside the bottom edge instead.
            o.y = max(u.minY, a.minY + 8)
            o.x = stage.isRight ? a.minX - size.width - 6 : a.maxX + 6
            if o.x < u.minX { o.x = a.maxX + 6 }
            if o.x + size.width > u.maxX { o.x = a.minX - size.width - 6 }
        }
        o.x = max(u.minX, min(u.maxX - size.width, o.x))
        let hr = toView(CGRect(origin: o, size: size))
        if host.frame != hr { host.frame = hr }
    }

    private func controlAnchor() -> CGRect? {
        switch controls.mode {
        case .none: nil
        case .hanging: stage.paperRect
        case .loose: subject?.bounds
        }
    }

    // MARK: Clock

    func wake() { needsDraw = true; stage.awake = true; resume() }
    private func redraw() { needsDraw = true; resume() }
    private func resume() { if link?.isPaused == true { last = 0; link?.isPaused = false } }

    @objc private func tick(_ l: CADisplayLink) {
        let now = l.timestamp, dt = last == 0 ? 1 / 120 : now - last
        last = now
        let busy = stage.awake
        if busy { stage.advance(Float(dt)); trackMouse() }
        updateControls()
        placeSubviews()
        fitWindow()
        sound.frame()
        if busy || needsDraw { needsDraw = false; draw() }
        restingFrames = stage.awake || needsDraw ? 0 : restingFrames + 1
        if restingFrames > 8 { l.isPaused = true; sound.rest() }
    }

    private func draw(synchronous: Bool = false) {
        guard view.metal.drawableSize.width > 1, let d = view.metal.nextDrawable() else { return }
        let rect = CGRect(origin: origin, size: panel.frame.size)
        var buffer: MTLCommandBuffer?
        renderer.render(rect: rect, to: d.texture, shadowSide: 1, present: { cmd in
            if synchronous { buffer = cmd } else { cmd.present(d) }
        }) { self.stage.picture($0) }
        if synchronous { buffer?.waitUntilScheduled(); d.present() }
    }

    // MARK: Controls

    /// The loose sheet the controls belong to: the one under the pointer, else the newest.
    private var subject: Loose? {
        if let h = hovered, !h.isLeaving { return h }
        if let f = fresh, !f.isLeaving { return f }
        return nil
    }
    private var hovered: Loose?

    private func updateControls() {
        var mode = ControlsModel.Mode.none
        var held = false
        if case .none = stage.drag {} else { held = true }
        if let s = subject, !held, !saving { mode = .loose(blank: s.text.isEmpty) }
        else if stage.isWritable, stage.hovering || !ink.view.string.isEmpty || overControls { mode = .hanging }
        if mode == .none { if controls.shown { controls.shown = false } }
        else {
            if controls.mode != mode { controls.mode = mode; host.layoutSubtreeIfNeeded() }
            let slow = subject.map { simd_length($0.velocity) < 80 } ?? true
            if controls.shown != slow { controls.shown = slow }
        }
    }
    private var overControls: Bool {
        guard controls.shown else { return false }
        let m = mouse
        return host.frame.insetBy(dx: 6, dy: 6).contains(CGPoint(x: CGFloat(m.x) - origin.x, y: CGFloat(m.y) - origin.y))
    }

    // MARK: Pointer

    /// Lets clicks fall through to other apps everywhere except on the paper.
    func trackMouse() {
        let m = mouse
        var over = false, onRoll = false, loose: Loose?
        switch stage.hit(m) {
        case .none: break
        case .loose(let l): over = true; loose = l
        default: over = true; onRoll = true
        }
        let onStrip = overControls
        if !onStrip, loose !== hovered { hovered = loose; redraw() }
        var held = false
        if case .none = stage.drag {} else { held = true }
        let pass = !(over || onStrip || held) || carrying || scriptedMouse != nil
        if panel.ignoresMouseEvents != pass { panel.ignoresMouseEvents = pass }
        if stage.hovering != onRoll { stage.hovering = onRoll; resume() }
        if over || held { updateCursor() }
    }

    func updateCursor() {
        switch stage.drag {
        case .none, .undecided: break
        case .move: NSCursor.resizeUpDown.set(); return
        default: NSCursor.closedHand.set(); return
        }
        let m = mouse, p = CGPoint(x: CGFloat(m.x) - origin.x, y: CGFloat(m.y) - origin.y)
        if target(at: p) === ink.view { NSCursor.iBeam.set() }
        else if overControls { NSCursor.arrow.set() }
        else if case .metal = stage.hit(m) { NSCursor.resizeUpDown.set() }
        else { NSCursor.openHand.set() }
    }

    /// Writing selects; blank paper, margins and the bottom edge are for your hand.
    func target(at p: NSPoint) -> NSView? {
        if controls.shown, host.frame.insetBy(dx: 8, dy: 8).contains(p) { return host.hitTest(p) ?? host }
        let s = SIMD2(Float(p.x + origin.x), Float(p.y + origin.y))
        guard stage.isWritable, case .paper = stage.hit(s), !ink.view.string.isEmpty,
              let layout = ink.view.layoutManager, let box = ink.view.textContainer else { return nil }
        let q = ink.view.convert(p, from: view)
        guard q.y >= 0, q.y <= ink.writtenHeight, q.x >= -4 else { return nil }
        let g = layout.glyphIndex(for: q, in: box)
        guard g < layout.numberOfGlyphs else { return nil }
        return q.x <= layout.lineFragmentUsedRect(forGlyphAt: g, effectiveRange: nil).maxX + 12 ? ink.view : nil
    }

    func down(_ e: NSEvent) {
        if e.modifierFlags.contains(.control) { menu(e); return }
        panel.makeKey()
        let p = point(e)
        if case .loose(let l) = stage.hit(p) { fresh = l; panel.makeFirstResponder(view) } else { fresh = nil }
        stage.pointerDown(p); updateCursor(); resume()
    }
    func dragged(_ e: NSEvent) {
        stage.pointerMoved(point(e)); resume()
        if case .loose = stage.drag, !carrying, scriptedMouse == nil { carry(e) }
    }

    /// True while macOS is running the drag of a loose sheet.
    private(set) var carrying = false
    private static let sheetType = NSPasteboard.PasteboardType("io.github.fffabs.roll.sheet")
    private func carry(_ e: NSEvent) {
        carrying = true
        panel.ignoresMouseEvents = true; setLevel()           // the Dock has to be reachable
        let i = NSPasteboardItem(); i.setString("sheet", forType: StageController.sheetType)
        let d = NSDraggingItem(pasteboardWriter: i)
        // The paper itself is the picture; the system needs one, so it gets an empty one.
        let p = view.convert(e.locationInWindow, from: nil)
        d.setDraggingFrame(NSRect(x: p.x, y: p.y, width: 1, height: 1), contents: NSImage(size: NSSize(width: 1, height: 1)))
        let s = view.beginDraggingSession(with: [d], event: e, source: view)
        s.animatesToStartingPositionsOnCancelOrFail = false
    }
    func carried(to p: NSPoint) { stage.pointerMoved(spot(p)); resume() }
    func dropped(at p: NSPoint, inTrash: Bool) {
        carrying = false; setLevel()
        let q = spot(p)
        if inTrash, case .loose(let l) = stage.drag {
            store.trash(l.text); stage.bin(l, at: q); forget(l)
        } else { stage.pointerUp(q) }
        trackMouse(); resume()
    }
    func up(_ e: NSEvent) {
        let p = point(e), wasMove: Bool
        if case .move = stage.drag { wasMove = true } else { wasMove = false }
        let clicked = stage.pointerUp(p)
        if clicked, case .paper = stage.hit(p) {
            focus()
            let q = ink.view.convert(view.convert(e.locationInWindow, from: nil), from: view)
            let i = ink.view.characterIndexForInsertion(at: q)
            ink.view.setSelectedRange(NSRange(location: min(i, (ink.view.string as NSString).length), length: 0))
        }
        if wasMove { store.height = Double((CGFloat(stage.postY) - stage.usable.minY) / stage.usable.height) ; ink.restyle(); syncInk() }
        updateCursor(); resume()
    }
    func scroll(_ e: NSEvent) {
        let lift = e.phase == .ended && e.momentumPhase == [] || e.momentumPhase == .ended || e.phase == .cancelled
        if e.hasPreciseScrollingDeltas {
            stage.scroll(Float(e.scrollingDeltaY), ended: false)
            if lift { settleScroll() }
        } else {
            stage.scroll(Float(e.scrollingDeltaY) * 14, ended: false); settleScroll(after: 0.18)
        }
        resume()
    }
    private var scrollTimer: Timer?
    private func settleScroll(after s: TimeInterval = 0.05) {
        // Momentum may follow the fingers; wait a beat before the paper finds its place.
        scrollTimer?.invalidate()
        scrollTimer = Timer.scheduledTimer(withTimeInterval: s, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.stage.scroll(0, ended: true); self?.resume() }
        }
    }
    func menu(_ e: NSEvent) { if let m = contextMenu() { NSMenu.popUpContextMenu(m, with: e, for: view) } }
    private func clickedElsewhere() { if scriptedMouse == nil, fresh != nil { fresh = nil; redraw() } }

    // MARK: Keyboard

    private func keyEquivalent(_ e: NSEvent) -> Bool {
        guard e.type == .keyDown else { return false }
        let f = e.modifierFlags.intersection([.command, .shift, .option, .control])
        guard f.contains(.command) else { return false }
        let writing = panel.firstResponder === ink.view
        switch (e.charactersIgnoringModifiers?.lowercased(), f) {
        case ("\r", [.command]): tearOff(); return true
        case ("s", [.command]):
            if subject != nil { save() } else if stage.isWritable { tearOff() }
            return true
        case ("c", [.command]) where !writing && subject != nil: copyText(); return true
        case ("w", [.command]): stage.close(); resume(); return true
        case ("c", [.command]) where writing: ink.view.copy(nil); return true
        case ("x", [.command]) where writing: ink.view.cut(nil); return true
        case ("v", [.command]) where writing: ink.view.pasteAsPlainText(nil); return true
        case ("a", [.command]) where writing: ink.view.selectAll(nil); return true
        case ("z", [.command]) where writing: ink.view.undoManager?.undo(); return true
        case ("z", [.command, .shift]) where writing: ink.view.undoManager?.redo(); return true
        default: return false
        }
    }
    func key(_ e: NSEvent) -> Bool {
        switch e.keyCode {
        case 51, 117: if subject != nil { toss(); return true }
        case 53: if subject != nil { fresh = nil; hovered = nil; redraw() } else { stage.close(); resume() }; return true
        default: break
        }
        return false
    }

    func windowDidBecomeKey(_ n: Notification) { showCaret() }
    func windowDidResignKey(_ n: Notification) {
        showCaret()
        // Blank paper tidies itself away. Anything you wrote stays where you can see it.
        if ink.view.string.isEmpty, !saving, case .none = stage.drag { stage.close(); resume() }
    }

    // MARK: Writing

    private func focus() { panel.makeKey(); panel.makeFirstResponder(ink.view); showCaret() }
    private var isWriting: Bool { panel.isKeyWindow && panel.firstResponder === ink.view && stage.sheetsOut > 0 }

    private func showCaret() {
        blink?.invalidate(); blink = nil; caretOn = true
        if isWriting {
            let t = Timer(timeInterval: 0.55, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { guard let self else { return }; self.caretOn.toggle(); self.syncInk() }
            }
            RunLoop.main.add(t, forMode: .common); blink = t
        }
        syncInk()
    }
    private func syncInk() {
        ink.print(caret: isWriting && caretOn)
        stage.inkTexture = ink.texture
        stage.inkHeight = Float(ink.texture?.height ?? 1) / Ink.scale
        if stage.needed != ink.sheets { stage.needed = ink.sheets }
        redraw()
    }
    private func textChanged() {
        store.draft = ink.text
        stage.needed = ink.sheets; stage.ensureRoom()
        showCaret(); resume()
    }
    private func refuse() { NSSound.beep(); sound.thud(0.6); stage.nudge(); resume() }

    private func harvest() -> (String, MTLTexture?) {
        let text = ink.text, copy = ink.carbonCopy()
        store.add(TornSheet(text: text, sheets: stage.sheetsOut, pen: store.pen.rawValue, index: stage.perforation))
        ink.text = ""; store.draft = ""
        ink.print(caret: false); stage.inkTexture = ink.texture
        return (text, copy)
    }

    // MARK: Events

    private func handle(_ e: Stage.Event) {
        let haptic = NSHapticFeedbackManager.defaultPerformer
        switch e {
        case .feed(let v): sound.paper(speed: v)
        case .notch: sound.tick(); haptic.perform(.alignment, performanceTime: .now)
        case .ripBegan: break
        case .rip: sound.rip(); haptic.perform(.generic, performanceTime: .now)
        case .snap: sound.snap(); haptic.perform(.levelChange, performanceTime: .now)
        case .crumple: sound.crumple()
        case .fold: sound.fold()
        case .bounce: sound.thud()
        case .land: sound.tick()
        case .opened: fresh = nil; focus()
        case .closed: if panel.firstResponder === ink.view { panel.makeFirstResponder(view) }; showCaret()
        case .tore(let l):
            store.remaining = stage.remaining; store.perforation = stage.perforation
            fresh = l; panel.makeFirstResponder(view); onTorn()
        case .left(let l): if fresh === l { fresh = nil }; if hovered === l { hovered = nil }
        case .rollChanged: store.remaining = stage.remaining; store.perforation = stage.perforation
        }
    }

    // MARK: Commands

    var isOpen: Bool { stage.sheetsOut > 0 }
    func toggle() { if isOpen { stage.close() } else { stage.open(); focus() }; wake() }
    func tearOff() { stage.tearOff(); resume() }
    func changeRoll() { stage.changeRoll(); wake() }

    private func spot(_ p: NSPoint) -> SIMD2<Float> { SIMD2(Float(p.x - screen.frame.minX), Float(p.y - screen.frame.minY)) }

    private func copyText() {
        guard let l = subject, !l.text.isEmpty else { return }
        pasteboard.clearContents()
        pasteboard.setString(l.text, forType: .string)
        let to = menuBarSpot().map(spot) ?? SIMD2(Float(stage.frame.midX), Float(stage.frame.maxY))
        stage.dismiss(l, .copy, towards: to); forget(l)
    }
    private func toss() { guard let l = subject else { return }; stage.toss(l); forget(l) }
    private func forget(_ l: Loose) { if fresh === l { fresh = nil }; if hovered === l { hovered = nil }; wake() }

    private func save() {
        guard let l = subject, !saving else { return }
        saving = true; redraw()
        let box = NSSavePanel()
        box.allowedContentTypes = [.plainText, .png]
        box.showsContentTypes = true
        box.isExtensionHidden = false
        box.level = .modalPanel
        box.message = "Save this sheet as text, or as a picture of the paper."
        box.nameFieldStringValue = TornSheet(text: l.text, sheets: 1, pen: "", index: 0).fileName
        NSApp.activate()
        box.begin { [weak self] r in
            guard let self else { return }
            self.saving = false
            guard r == .OK, let url = box.url else { self.redraw(); return }
            do {
                if url.pathExtension.lowercased() == "png" {
                    guard let data = self.portrait(l) else { throw CocoaError(.fileWriteUnknown) }
                    try data.write(to: url, options: .atomic)
                } else { try l.text.write(to: url, atomically: true, encoding: .utf8) }
                self.stage.dismiss(l, .save, towards: SIMD2(Float(self.stage.usable.midX), Float(self.stage.usable.minY)))
                self.forget(l)
            } catch { NSAlert(error: error).runModal(); self.redraw() }
        }
    }
    func portrait(_ l: Loose) -> Data? {
        let r = CGRect(x: 0, y: 0, width: CGFloat(PaperSpec.width) + 20, height: CGFloat(l.height) + 20)
        guard let img = renderer.image(rect: r, scale: 3, shadowSide: 1, castShadows: false, { l.portrait($0) }) else { return nil }
        return NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])
    }

    func bringBack(_ t: TornSheet) {
        let tex = Ink.texture(for: t.text, pen: Pen(rawValue: t.pen) ?? .felt, sheets: t.sheets, device: renderer.device, queue: renderer.queue)
        stage.bringBack(t.text, sheets: t.sheets, texture: tex, index: t.index)
        fresh = stage.loose.last; panel.makeKey(); panel.makeFirstResponder(view)
        sound.fold(); wake()
    }

    func set(pen: Pen) { store.pen = pen; ink.pen = pen; stage.needed = ink.sheets; stage.ensureRoom(); syncInk() }
    func set(side: Side) { store.side = side; stage.side = side; stage.reset(); expanded = nil; fitWindow(); wake() }
    func set(hang: Hang) { store.hang = hang; stage.hang = hang; stage.reset(); wake() }
    func set(notch: Bool) { store.notch = notch; relayout(); stage.reset(); ink.restyle(); syncInk(); wake() }
    func set(sounds: Bool) { store.sounds = sounds; sound.enabled = sounds }

    /// First launch: the instructions are already written on the paper.
    func welcome() {
        ink.text = "Pull me down for more paper.\nWrite anything.\n\nThen pull me sideways\nto tear this off."
        store.draft = ink.text; syncInk()
        stage.open(); focus(); wake()
    }
}
