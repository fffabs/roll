import Foundation
import Metal
import RollKit
import simd

enum Side: String, CaseIterable { case right, left }
enum Hang: String, CaseIterable { case over, under }

/// The camera housing at the top of the display, or a stand-in for it on displays without one.
struct Notch: Equatable {
    var midX: Float
    var width: Float
    var depth: Float
}

/// Everything that exists on screen and how it moves. Knows nothing about windows.
///
/// Stage coordinates are points on the display with y up. The roll itself lives in *roll space*:
/// origin on the post at the display edge, full size, later scaled by `zoom`.
@MainActor final class Stage {
    enum Event {
        case feed(speed: Float), notch, ripBegan, rip(Float), snap, crumple, fold, bounce, land
        case opened(Int), closed, tore(Loose), left(Loose), rollChanged
    }
    enum Drag {
        case none
        /// Pulling paper off the roll or pushing it back.
        case feed(start: SIMD2<Float>, length: Float, opening: Bool, u: Float, s: Float?)
        /// Pressed, direction not known yet.
        case undecided(start: SIMD2<Float>, u: Float, s: Float)
        case tear(start: SIMD2<Float>, u: Float, s: Float)
        case move(start: SIMD2<Float>, postY: Float)
        case loose(Loose)
    }

    static let gap: Float = 26, post: Float = 5, shear: Float = 0.32
    static let idleZoom: Float = 0.36, hoverZoom: Float = 0.40
    /// At the notch the paper stays tucked away until the pointer gets there, then a tab slides out.
    static let tabZoom: Float = 0.56, tabPeek: Float = 16, tuck: Float = 10, hidden: Float = 4

    // Set by the window.
    var frame = CGRect(x: 0, y: 0, width: 1440, height: 900)
    /// Part of the display not covered by the menu bar or Dock.
    var usable = CGRect(x: 0, y: 0, width: 1440, height: 870)
    var side = Side.right
    var hang = Hang.over
    /// When set, paper comes out of the notch: no post, no roll, and it never runs out.
    var notch: Notch?
    var calm = false
    var emit: (Event) -> Void = { _ in }
    /// Supplies text and ink for a sheet that is being torn off.
    var harvest: () -> (String, MTLTexture?) = { ("", nil) }

    // Paper
    private(set) var length = Spring(40, frequency: 3.4, damping: 0.68)
    private(set) var zoom = Spring(Stage.idleZoom, frequency: 3.2, damping: 0.82)
    private(set) var sheetsOut = 0
    var remaining = PaperSpec.sheetsPerRoll
    /// Running number of the perforation at the free end. Seeds the shape of the ragged edge.
    var perforation = 1
    var needed = 1
    var inkTexture: MTLTexture?
    var inkHeight: Float = 1
    let cloth = Cloth()
    private(set) var spin: Float = 0
    private var bob = Spring(0, frequency: 5, damping: 0.28)
    private var notches = 0
    private var quiet: Float = 0

    // Interaction
    private(set) var drag = Drag.none
    private(set) var pointer = SIMD2<Float>(0, 0)
    private var pointerV = SIMD2<Float>(0, 0)
    private var lastPointer = SIMD2<Float>(0, 0)
    var hovering = false { didSet { if hovering != oldValue { awake = true } } }
    private(set) var tear: Tear?
    private var tearFinishing = false
    private var tearHold: (SIMD2<Float>, Float)?
    private var ghostHand: Float?
    private(set) var loose: [Loose] = []
    private var changing: Float?
    private var rollShift = SIMD2<Float>(0, 0), rollAlpha: Float = 1
    private var scrolling = false
    /// Seconds the tab stays out after the pointer has left the notch.
    private var linger: Float = 0

    var awake = true
    var postY: Float = 700

    init() { rebuildCloth() }

    // MARK: Geometry

    var isRight: Bool { side == .right }
    var inward: Float { isRight ? -1 : 1 }
    /// Paper lies over the front of the roll. Never true at the notch, which has no roll.
    private var isOver: Bool { notch == nil && hang == .over }
    private var restZoom: Float { notch == nil ? Stage.idleZoom : Stage.tabZoom }
    var anchor: SIMD2<Float> { if let notch { return SIMD2(notch.midX, postY) }; return SIMD2(isRight ? Float(frame.width) : 0, postY) }
    var isEmpty: Bool { notch == nil && remaining <= 0 }
    var radius: Float { PaperSpec.radius(sheets: Float(remaining) - max(0, length.value - lip) / PaperSpec.sheet) }
    /// The tube hangs from the post, so its centre is a little lower.
    /// At the notch this is where the paper disappears, a little way up inside.
    var axisY: Float { (notch == nil ? -(PaperSpec.boreRadius - Stage.post) : Stage.tuck) + bob.value }
    private var k: Float { isRight ? Stage.shear : -Stage.shear }
    private var bodyX: Float { isRight ? -(Stage.gap + PaperSpec.width) : Stage.gap }
    /// Left edge of the hanging paper in roll space.
    var paperX: Float { notch != nil ? -PaperSpec.width / 2 : isOver ? bodyX : bodyX - 2 * k * radius }
    private var paperZ: Float { notch != nil ? 0 : isOver ? radius : -radius }
    /// Paper that always shows below the tear line.
    var lip: Float { isEmpty ? 0 : notch != nil ? 48 + Stage.tuck : hang == .over ? 40 : PaperSpec.radius(sheets: Float(remaining)) + 24 }
    /// Most sheets that fit on this display and are left on the roll.
    var limit: Int {
        let room = postY + axisY - lip - 14 - Float(usable.minY)
        return max(0, min(PaperSpec.maxHanging, notch == nil ? remaining : .max, max(1, Int(room / PaperSpec.sheet))))
    }
    /// Paper coordinate of the first line of writing. While you pull, new paper slides in underneath
    /// the writing; when you roll up, the writing goes with the paper.
    var textTop: Float {
        max(length.value - lip, Float(min(needed, max(1, limit))) * PaperSpec.sheet) - PaperSpec.marginTop
    }
    func y(at s: Float) -> Float { axisY - (length.value - s) }
    func toStage(_ p: SIMD2<Float>) -> SIMD2<Float> { anchor + p * zoom.value }
    func toRoll(_ p: SIMD2<Float>) -> SIMD2<Float> { (p - anchor) / zoom.value }

    private func rect(_ x0: Float, _ y0: Float, _ x1: Float, _ y1: Float) -> CGRect {
        let a = toStage([x0, y0]), b = toStage([x1, y1])
        return CGRect(x: CGFloat(min(a.x, b.x)), y: CGFloat(min(a.y, b.y)), width: CGFloat(abs(b.x - a.x)), height: CGFloat(abs(b.y - a.y)))
    }
    var paperRect: CGRect { rect(paperX, y(at: 0), paperX + PaperSpec.width, axisY) }
    var writingRect: CGRect {
        rect(paperX, y(at: PaperSpec.marginBottom - 6), paperX + PaperSpec.width, y(at: textTop))
    }
    var rollRect: CGRect {
        let far = inward * (Stage.gap + PaperSpec.width + 2 * abs(k) * radius)
        return rect(inward * Stage.gap, axisY - radius, far, axisY + radius)
    }
    var metalRect: CGRect { rect(0, -22, inward * Stage.gap, 22) }
    var knobRect: CGRect {
        let far = Stage.gap + PaperSpec.width + 2 * abs(k) * radius
        return rect(inward * (far - 14), -11, inward * (far + 26), 11)
    }

    /// Open far enough and still enough to write on.
    var isWritable: Bool {
        guard sheetsOut > 0, tear == nil, changing == nil else { return false }
        if case .none = drag { return abs(length.value - length.target) < 1.5 && abs(zoom.value - 1) < 0.01 }
        return false
    }
    var isIdle: Bool {
        if case .none = drag { return sheetsOut == 0 && loose.isEmpty && !awake && !hovering }
        return false
    }

    /// The notch itself, up to the edge of the display.
    private var notchRect: CGRect {
        guard let n = notch else { return .zero }
        return CGRect(x: CGFloat(n.midX - n.width / 2), y: CGFloat(postY), width: CGFloat(n.width), height: frame.height - CGFloat(postY) + 2)
    }
    /// Where the tab can be grabbed. While it slides out it already counts as being there.
    private var tabRect: CGRect {
        let out = hovering ? lip + Stage.tabPeek : length.value
        guard out > lip * 0.4 else { return .zero }
        let r = rect(paperX, axisY - out, paperX + PaperSpec.width, axisY).insetBy(dx: -10, dy: -12)
        return CGRect(x: r.minX, y: r.minY, width: r.width, height: frame.height - r.minY + 2)
    }

    enum Hit { case none, paper(u: Float, s: Float), roll, metal, loose(Loose) }
    func hit(_ p: SIMD2<Float>) -> Hit {
        let cg = CGPoint(x: CGFloat(p.x), y: CGFloat(p.y))
        if let l = loose.last(where: { $0.contains(p) }) { return .loose(l) }
        let q = toRoll(p)
        if notch != nil, sheetsOut == 0 {
            return tabRect.contains(cg) || notchRect.contains(cg) ? .roll : .none
        }
        if !isEmpty, paperRect.insetBy(dx: -6, dy: -8).contains(cg), sheetsOut > 0 || hang == .over {
            let s = q.y - y(at: 0)
            if sheetsOut > 0 { return .paper(u: clamp01((q.x - paperX) / PaperSpec.width), s: max(0, s)) }
        }
        if notch != nil { return .none }
        if rollRect.insetBy(dx: -4, dy: -6).contains(cg) { return .roll }
        if sheetsOut == 0, !isEmpty, paperRect.insetBy(dx: -4, dy: -10).contains(cg) { return .roll }
        if metalRect.insetBy(dx: -3, dy: -3).contains(cg) || knobRect.contains(cg) { return .metal }
        return .none
    }

    // MARK: Commands

    func open(_ n: Int = 1) {
        guard !isEmpty else { changeRoll(); return }
        setSheets(max(n, needed))
    }
    func close() { if tear == nil { setSheets(0) } }
    func feedMore() { setSheets(sheetsOut + 1) }

    private func setSheets(_ n: Int) {
        guard changing == nil, tear == nil else { return }
        let was = sheetsOut
        sheetsOut = max(0, min(n, limit))
        length.target = max(4, lip + Float(sheetsOut) * PaperSpec.sheet)
        length.frequency = sheetsOut == 0 ? 2.5 : 3.4
        length.damping = sheetsOut == 0 ? 0.95 : 0.68
        zoom.target = sheetsOut > 0 ? 1 : restZoom
        awake = true
        if sheetsOut > 0 { emit(.opened(sheetsOut)) } else if was > 0 { emit(.closed) }
    }

    /// Writing got longer: let the paper out to match.
    func ensureRoom() { if sheetsOut > 0, sheetsOut < needed, tear == nil { setSheets(needed) } }

    /// Tears by itself, as if a hand had done it.
    func tearOff() {
        guard isWritable else { return }
        beginTear(start: .zero, u: isRight ? 0.72 : 0.28, s: 22)
        ghostHand = 0
    }

    /// A shake of the head: the paper is full.
    func nudge() { bob.velocity -= 90; cloth.impulse { s, _ in SIMD3(240, 0, 90) }; awake = true }

    /// After the roll was mounted differently.
    func reset() {
        drag = .none; tear = nil; ghostHand = nil; tearHold = nil; scrolling = false
        if changing != nil {                                  // no time to watch it slide on
            changing = nil; rollShift = .zero; rollAlpha = 1
            remaining = PaperSpec.sheetsPerRoll; emit(.rollChanged)
        }
        sheetsOut = min(sheetsOut, limit)
        linger = notch == nil ? 0 : 1.2                       // shows you where the paper went
        zoom.target = sheetsOut > 0 ? 1 : restZoom
        length.snap(max(4, lip + Float(sheetsOut) * PaperSpec.sheet)); rebuildCloth(); awake = true
    }

    func changeRoll() {
        guard notch == nil, changing == nil, tear == nil else { return }
        setSheets(0); changing = 0; awake = true
    }

    func bringBack(_ text: String, sheets: Int, texture: MTLTexture?, index: Int) {
        let c = Cloth(), n = Float(sheets) * PaperSpec.sheet
        let at = SIMD2(Float(frame.width) / 2, Float(usable.maxY) + n * 0.6)
        c.setLength(n) { s, u in SIMD3(at.x + (u - 0.5) * PaperSpec.width, at.y + s - n / 2, 40) }
        let l = Loose(cloth: c, sheets: sheets, text: text, texture: texture, textDrop: PaperSpec.marginTop, lowIndex: index)
        l.home = SIMD2(Float(frame.width) / 2, Float(usable.midY))
        l.angle.value = 0.25
        add(l)
    }

    private func add(_ l: Loose) {
        l.onBounce = { [weak self] in self?.emit(.bounce) }
        loose.append(l); awake = true
    }

    func dismiss(_ l: Loose, _ exit: Loose.Exit, towards: SIMD2<Float>) {
        l.leave(calm ? .fade(t: 0) : .fold(exit, t: 0, dest: towards)); emit(.fold); awake = true
    }
    /// Crumples and drops into the Trash at `p`.
    func bin(_ l: Loose, at p: SIMD2<Float>) {
        drag = .none; l.bin = p
        l.leave(calm ? .fade(t: 0) : .crumple(t: 0)); emit(.crumple); awake = true
    }
    func toss(_ l: Loose) { l.leave(calm ? .fade(t: 0) : .crumple(t: 0)); emit(.crumple); awake = true }

    // MARK: Pointer

    func pointerDown(_ p: SIMD2<Float>) {
        pointer = p; lastPointer = p; pointerV = .zero; awake = true
        guard changing == nil else { return }
        switch hit(p) {
        case .loose(let l):
            l.home = nil; l.asleep = false; l.pointer = p; l.grip = l.toSheet(p)
            loose.removeAll { $0 === l }; loose.append(l)
            drag = .loose(l)
        case .paper(let u, let s):
            if s < length.value - lip + 6 { drag = .undecided(start: p, u: u, s: s) }
            else { drag = .feed(start: p, length: length.value, opening: false, u: u, s: nil) }
        case .roll:
            if isEmpty { return }
            drag = .feed(start: p, length: length.value, opening: sheetsOut == 0, u: 0.5, s: nil)
        case .metal: drag = .move(start: p, postY: postY)
        case .none: break
        }
    }

    func pointerMoved(_ p: SIMD2<Float>) {
        pointer = p; awake = true
        switch drag {
        case .undecided(let start, let u, let s):
            let d = p - start
            guard simd_length(d) > 7 else { return }
            if abs(d.x) > abs(d.y) * 0.8 { beginTear(start: start, u: u, s: s) }
            else { drag = .feed(start: start, length: length.value, opening: false, u: u, s: s) }
        case .feed(let start, _, false, let u, let s?):
            // Changed your mind halfway: a clear sideways yank still tears.
            if abs(p.x - start.x) > 100, abs(p.y - start.y) < 60 { length.snap(lip + Float(sheetsOut) * PaperSpec.sheet); beginTear(start: start, u: u, s: s) }
        case .move(let start, let y):
            postY = max(Float(usable.minY) + 260, min(Float(usable.maxY) - 70, y + p.y - start.y))
        case .loose(let l): l.pointer = p
        default: break
        }
    }

    /// Returns true when the press was a click rather than a drag.
    @discardableResult func pointerUp(_ p: SIMD2<Float>) -> Bool {
        let d = drag; drag = .none; awake = true
        switch d {
        case .none: 
            if isEmpty, case .roll = hit(p) { changeRoll() }
            return true
        case .undecided: return true
        case .feed(let start, _, let opening, _, _):
            if simd_length(p - start) < 4 {
                if opening { open() } else { feedMore() }
                return true
            }
            settleFeed(velocity: -pointerV.y, opening: opening)
        case .tear:
            guard let t = tear else { return false }
            tearFinishing = t.progress > 0.5
            if !tearFinishing { tearHold = nil }
        case .loose(let l):
            l.grip = nil
            let speed = simd_length(l.velocity)
            if speed > 1800 { l.velocity *= 1800 / speed }
            l.angle.target = (hashed(l.lowIndex) - 0.5) * 0.045
            emit(.land)
        case .move: break
        }
        return false
    }

    private func settleFeed(velocity: Float, opening: Bool) {
        setSheets(PaperSpec.detent(length: length.value - lip, velocity: velocity, needed: needed, limit: limit, opening: opening))
    }

    func scroll(_ dy: Float, ended: Bool) {
        guard changing == nil, tear == nil, !isEmpty else { return }
        if case .none = drag {} else { return }
        awake = true
        if ended {
            if scrolling { scrolling = false; settleFeed(velocity: 0, opening: sheetsOut == 0) }
            return
        }
        scrolling = true
        let hi = lip + Float(limit) * PaperSpec.sheet
        length.snap(max(lip, min(hi, length.value + dy)))
        feedZoom(length.value - lip, wasOpen: sheetsOut > 0)
    }

    private func feedZoom(_ out: Float, wasOpen: Bool) {
        zoom.target = wasOpen ? 1 : mix(restZoom, 1, smooth(0, 90, out))
    }

    private func hashed(_ i: Int) -> Float { let v = sin(Float(i) * 91.7) * 4375.5; return v - v.rounded(.down) }

    // MARK: Cloth placement

    /// The paper at rest. `pin` is the height of its top row, `top` that row's paper coordinate.
    private func place(_ s: Float, _ u: Float, pin: Float, top: Float) -> SIMD3<Float> {
        let low = max(0, 1 - s / 52)
        let curl = 10 * low * low + 1.6 * sin(u * .pi) * min(1, (top - s) / 60)
        return SIMD3(paperX + u * PaperSpec.width, pin - (top - s), paperZ + curl)
    }

    private func rebuildCloth() {
        cloth.releaseAll()
        cloth.bend = 0.45; cloth.gravity = 0; cloth.damping = 3.2
        let l = max(4, length.value), pin = axisY
        cloth.setLength(l) { s, u in self.place(s, u, pin: pin, top: l) }
        for r in 0..<cloth.rows { for c in 0..<Cloth.cols {
            let i = Cloth.index(r, c), p = place(cloth.rowS[r], Cloth.u(c), pin: pin, top: l)
            cloth.pos[i] = p; cloth.prev[i] = p; cloth.goal[i] = p
        } }
    }

    // MARK: Tearing

    private var tearPin: Float { axisY - lip }
    private var hanging: Float { Float(sheetsOut) * PaperSpec.sheet }

    private func beginTear(start: SIMD2<Float>, u: Float, s: Float) {
        guard sheetsOut > 0, tear == nil else { return }
        length.snap(lip + hanging)
        drag = .tear(start: start, u: u, s: min(s, hanging - 10))
        tear = Tear(pullingX: pointer.x - start.x == 0 ? inward : pointer.x - start.x)
        tearFinishing = false; tearHold = nil
        let pin = tearPin, top = hanging
        cloth.setLength(top) { s, u in self.place(s, u, pin: pin, top: top) }
        awake = true
        emit(.ripBegan)
    }

    private func stepTear(_ dt: Float) {
        guard var t = tear else { return }
        let top = hanging, pin = tearPin
        var grab: (u: Float, s: Float)?
        var pull = SIMD2<Float>(0, 0)

        if let g = ghostHand {
            ghostHand = g + dt
            let e = smooth(0, 0.62, g)
            pull = SIMD2(inward * 190 * e, 30 * sin(.pi * e) - 6 * e)
        } else if case .tear(let start, _, _) = drag {
            pull = (pointer - start) / zoom.value
        }
        if case .tear(_, let u, let s) = drag { grab = (u, s) }

        let before = t.tornColumns
        if grab != nil {
            if t.progress == 0, abs(pull.x) > 4 { t = Tear(pullingX: pull.x) }
            t.pull(dx: pull.x, dt: dt)
        } else { t.relax(finishing: tearFinishing, dt: dt) }
        let after = t.tornColumns
        tear = t

        // Whatever still holds acts as the hinge.
        var hinge = SIMD2<Float>(0, 0), count: Float = 0
        var anchors: [(SIMD2<Float>, Float)] = []
        let g = grab.map { SIMD2(paperX + $0.u * PaperSpec.width, pin - (top - $0.s)) }
        for c in 0..<Cloth.cols where !t.isTorn(column: c) {
            let p = SIMD2(paperX + Cloth.u(c) * PaperSpec.width, pin)
            hinge += p; count += 1
            if let g { anchors.append((p, simd_length(p - g))) }
        }
        if count > 0 { hinge /= count }

        var swing: Float = 0
        if let g, count > 0 {
            let target = Tear.reachable(g + pull, anchors: [anchors.first!, anchors.last!])
            var a = atan2(target.y - hinge.y, target.x - hinge.x) - atan2(g.y - hinge.y, g.x - hinge.x)
            if a > .pi { a -= 2 * .pi } else if a < -.pi { a += 2 * .pi }
            swing = a
            tearHold = (target, a)
        }

        for r in 0..<cloth.rows { for c in 0..<Cloth.cols {
            let i = Cloth.index(r, c)
            let rest = place(cloth.rowS[r], Cloth.u(c), pin: pin, top: top)
            let turned = hinge + Loose.rotate(SIMD2(rest.x, rest.y) - hinge, swing * 0.85)
            let free = grab != nil || tearFinishing
            cloth.goal[i] = free ? SIMD3(turned.x, turned.y, rest.z + 10 * t.progress) : rest
            cloth.goalHz[i] = free ? 1.7 : 4
            cloth.held[i] = false
            if r == cloth.rows - 1, !t.isTorn(column: c) {
                cloth.held[i] = true
                cloth.pos[i] += (rest - cloth.pos[i]) * 0.3
            } else if let g, let (target, a) = tearHold {
                let off = SIMD2(rest.x, rest.y) - g
                if simd_length(off) < 21 {
                    let p = target + Loose.rotate(off, a * clamp01(t.progress * 2 + 0.25))
                    cloth.held[i] = true
                    cloth.pos[i] += (SIMD3(p.x, p.y, rest.z + 16) - cloth.pos[i]) * 0.3
                }
            }
        } }
        cloth.damping = 4
        cloth.step(dt)
        if isOver { cloth.rest(against: axisY, radius: radius) }

        if after > before {
            bob.velocity -= 26
            emit(.rip(Float(after) / Float(Cloth.cols)))
            // Each fibre lets go with a little jump.
            for c in 0..<Cloth.cols where t.isTorn(column: c) {
                let i = Cloth.index(cloth.rows - 1, c)
                if !cloth.held[i] { cloth.prev[i].z -= Float(hashed(c + after)) * 0.5 }
            }
        }
        if t.progress >= 1 { detach() }
        else if grab == nil, !tearFinishing, t.progress <= 0 {
            // The fibres held: swing back and carry on hanging.
            quiet += dt
            cloth.iron(30 * smooth(0.2, 0.9, quiet), dt: dt)
            if cloth.deviation() < 0.5 || quiet > 1.4 { tear = nil; rebuildCloth() }
        } else { quiet = 0 }
    }

    private func detach() {
        let n = sheetsOut, low = perforation, byHand: Bool, start = drag
        if case .tear = drag, ghostHand == nil { byHand = true } else { byHand = false }
        let (text, ink) = harvest()

        // The sheet leaves with the simulation it already has.
        let flying = Cloth()
        let z = zoom.value
        flying.setLength(hanging) { _, _ in .zero }
        for i in 0..<(cloth.rows * Cloth.cols) {
            func up(_ p: SIMD3<Float>) -> SIMD3<Float> { SIMD3(p.x * z + anchor.x, p.y * z + anchor.y, p.z * z) }
            flying.pos[i] = up(cloth.pos[i]); flying.prev[i] = up(cloth.prev[i])
        }
        flying.time = cloth.time
        let l = Loose(cloth: flying, sheets: n, text: text, texture: ink, textDrop: PaperSpec.marginTop, lowIndex: low)
        if byHand, case .tear(_, let u, let s) = start {
            l.grip = l.rest(s, u); l.pointer = pointer
            // Where the fingers are and where the paper could reach may differ; close that gap softly.
            drag = .loose(l)
        } else {
            drag = .none
            l.velocity = SIMD2(inward * 260, -30)
            l.home = SIMD2(toStage([paperX + PaperSpec.width / 2, 0]).x + inward * (PaperSpec.width + 84),
                           toStage([0, tearPin - hanging / 2]).y - 8)
            l.angle.target = (hashed(low) - 0.5) * 0.045
        }
        add(l)

        if notch == nil { remaining = max(0, remaining - n) }
        perforation += n
        tear = nil; ghostHand = nil; tearHold = nil
        needed = 1; sheetsOut = 0
        length.snap(max(4, lip))
        length.frequency = 2.5; length.damping = 0.95
        linger = notch == nil ? 0 : 0.6
        zoom.target = restZoom
        bob.velocity += 95
        rebuildCloth()
        cloth.impulse { s, _ in SIMD3(0, 0, 160 * (1 - s / 40)) }
        emit(.snap); emit(.tore(l))
    }

    // MARK: Time

    static let tick: Float = 1 / 240
    private var debt: Float = 0

    /// Advances the world. Returns true while something is still moving.
    @discardableResult func advance(_ elapsed: Float) -> Bool {
        debt += min(elapsed, 0.05)
        while debt >= Stage.tick { debt -= Stage.tick; step(Stage.tick) }
        return awake
    }

    private func step(_ dt: Float) {
        guard awake else { return }
        let v = (pointer - lastPointer) / dt
        pointerV += (v - pointerV) * (1 - exp(-28 * dt)); lastPointer = pointer

        let before = length.value
        var dragging = false, peeking = false, sway: Float = 0, grab: (u: Float, s: Float)?
        if case .feed(let start, let l0, let opening, let u, let s) = drag {
            dragging = true
            let hi = lip + Float(limit) * PaperSpec.sheet
            var want = l0 + (start.y - pointer.y)
            if want > hi { want = hi + 46 * tanh((want - hi) / 130) }
            want = max(lip * 0.7, want)
            if simd_length(pointer - start) < 4 { want = l0 }
            length.value += (want - length.value) * (1 - exp(-45 * dt)); length.velocity = 0; length.target = length.value
            feedZoom(length.value - lip, wasOpen: !opening)
            sway = 58 * tanh((pointer.x - start.x) / 150) * smooth(10, 80, length.value - lip)
            grab = (u, s ?? max(8, min(length.value - 30, (pointer.y - anchor.y) / zoom.value - y(at: 0))))
            if s == nil, !opening || length.value < lip + 50 { grab = nil }
        } else if !scrolling {
            if notch != nil, sheetsOut == 0, tear == nil {
                linger = hovering ? 0.45 : max(0, linger - dt)
                let to = linger > 0 ? lip + Stage.tabPeek : Stage.hidden
                if to != length.target {
                    length.target = to
                    length.frequency = linger > 0 ? 3.2 : 2.2; length.damping = linger > 0 ? 0.62 : 0.95
                }
                peeking = length.value < lip + Stage.tabPeek * 1.6
            }
            length.step(dt)
        }
        length.value = max(4, length.value)
        if !dragging, sheetsOut == 0, !scrolling, tear == nil { zoom.target = notch != nil ? restZoom : changing != nil ? 0.62 : hovering ? Stage.hoverZoom : restZoom }
        zoom.step(dt); bob.step(dt)

        let dl = length.value - before
        if tear == nil {
            spin += dl / radius
            let sp = dl / dt
            if abs(sp) > 30, !peeking { emit(.feed(speed: sp)) }
            let notch = Int(((length.value - lip) / PaperSpec.sheet).rounded(.down))
            if notch != notches { if dragging || scrolling { emit(.notch) }; notches = notch; bob.velocity -= 34 * (dl > 0 ? 1 : -1) }
        }

        var clothBusy = false
        if tear != nil { stepTear(dt); clothBusy = true }
        else if !isEmpty {
            let l = length.value, pin = axisY
            cloth.translate(SIMD3(0, -dl, 0), carry: 0.92)
            cloth.setLength(l) { s, u in self.place(s, u, pin: pin, top: l) }
            for r in 0..<cloth.rows { for c in 0..<Cloth.cols {
                let i = Cloth.index(r, c), s = cloth.rowS[r], u = Cloth.u(c)
                var p = place(s, u, pin: pin, top: l)
                let down = clamp01((l - s) / max(l, 1))
                p.x += sway * down; p.y += abs(sway) * 0.12 * down * down
                cloth.goal[i] = p
                cloth.goalHz[i] = 1.5 + 3.5 * exp(-(l - s) / 70)
                cloth.held[i] = false
                if r == cloth.rows - 1 { cloth.held[i] = true; cloth.pos[i] = p }
                else if let g = grab, simd_length(SIMD2((u - g.u) * PaperSpec.width, s - g.s)) < 20 {
                    cloth.held[i] = true
                    cloth.pos[i] += (p + SIMD3(0, 0, 8) - cloth.pos[i]) * 0.3
                }
            } }
            quiet = dragging || scrolling || abs(length.velocity) > 40 ? 0 : quiet + dt
            // A stuck fold only comes out if the paper's stiffness gives way for a moment.
            // After that the simulation bows out, so the paper truly comes to rest.
            if quiet < 1.25 { cloth.step(dt, iterations: quiet > 0.7 ? 2 : 9) }
            cloth.iron(26 * smooth(0.35, 1.5, quiet), dt: dt)
            if isOver { cloth.rest(against: pin, radius: radius) }
            clothBusy = quiet < 1.25 && (cloth.peakSpeed > 6 || cloth.deviation() > 0.35) || cloth.deviation() > 0.12
        }

        for l in loose { l.step(dt, bounds: usable) }
        if loose.contains(where: \.finished) {
            for l in loose where l.finished { emit(.left(l)) }
            loose.removeAll(where: \.finished)
        }
        stepChange(dt)

        let still: Bool
        if case .none = drag { still = true } else { still = false }
        if still, !scrolling, !clothBusy, notch == nil || sheetsOut > 0 || hovering || linger <= 0, changing == nil, length.isSettled(), zoom.isSettled(0.0005), bob.isSettled(0.02), loose.allSatisfy(\.asleep) {
            length.snap(length.target); zoom.snap(zoom.target); bob.snap(0)
            if !isEmpty {
                // Land exactly on the resting shape so text and pointer agree to the pixel.
                let l = length.value, pin = axisY
                cloth.setLength(l) { s, u in self.place(s, u, pin: pin, top: l) }
                for r in 0..<cloth.rows { for c in 0..<Cloth.cols { cloth.goal[Cloth.index(r, c)] = place(cloth.rowS[r], Cloth.u(c), pin: pin, top: l) } }
                cloth.settle()
            }
            awake = false
        }
    }

    /// Old tube slides off the post and drops; a full roll slides on.
    private func stepChange(_ dt: Float) {
        guard let t = changing else { return }
        let off = Stage.gap + PaperSpec.width + 90
        if t < 0.35, length.value > lip + 6 { return }           // wind up first
        changing = t + dt
        if t < 0.75 {
            rollShift.x = inward * off * pow(clamp01(t / 0.42), 1.7)
            if t > 0.40 { let f = t - 0.40; rollShift.y = -1900 * f * f }
            rollAlpha = 1 - smooth(0.62, 0.74, t)
        } else {
            if t - dt < 0.75 {
                remaining = PaperSpec.sheetsPerRoll; perforation += 7
                length.snap(lip); rollShift.y = 0; rebuildCloth(); emit(.rollChanged)
            }
            let f = clamp01((t - 0.75) / 0.5), e = 1 - pow(1 - f, 3)
            rollShift.x = inward * off * (1 - e)
            rollAlpha = smooth(0, 0.3, f)
            if f >= 1 {
                changing = nil; rollShift = .zero; rollAlpha = 1
                bob.velocity -= 120; emit(.bounce)
            }
        }
    }

    // MARK: Drawing

    /// Solid of revolution around the post. `profile` lists (distance along post, radius).
    private func lathe(_ m: Mesh, _ profile: [SIMD2<Float>], y0: Float = 0, shift: SIMD2<Float> = .zero, segments: Int = 40,
                       coords: (Int, Float) -> SIMD2<Float> = { i, a in SIMD2(Float(i), a) }) -> (Int, Int) {
        let k = self.k
        return m.grid(rows: profile.count, cols: segments + 1) { r, c in
            let a = Float(c) / Float(segments) * 2 * .pi
            let p = profile[r], q0 = profile[max(0, r - 1)], q1 = profile[min(profile.count - 1, r + 1)]
            var t = q1 - q0
            if simd_length(t) < 1e-5 { t = SIMD2(1, 0) }
            var n = SIMD2(-t.y, t.x)                              // outward in the (axis, radius) plane
            n = simd_normalize(n)
            if n.y < 0 || (abs(n.y) < 1e-4 && n.x * self.inward < 0) { n = -n }
            let pos = SIMD3(p.x + k * p.y * cos(a) + shift.x, y0 + p.y * sin(a) + shift.y, p.y * cos(a))
            let us = coords(r, a)
            return vertex(pos, us.x, SIMD3(n.x, n.y * sin(a), n.y * cos(a)), us.y)
        }
    }

    func picture(_ m: Mesh) -> Picture {
        var roll: [Draw] = []
        let xf = SIMD4(anchor.x, anchor.y, zoom.value, Float(0))
        func part(_ mat: Material, alpha: Float = 1) -> Part {
            var p = Part(xform: xf); p.look = SIMD4(mat.rawValue, alpha, 0, 1)
            p.roll = SIMD4(0, 0, PaperSpec.coreRadius, radius)
            return p
        }
        func put(_ r: (Int, Int), _ p: Part, _ tex: MTLTexture? = nil, shadow: Bool = true) {
            roll.append(Draw(start: r.0, count: r.1, part: p, texture: tex, shadow: shadow))
        }
        let R = radius, a = axisY, i = inward, k = self.k
        let inner = (isRight ? bodyX : bodyX + PaperSpec.width) - k * R           // end you can see
        let outer = (isRight ? bodyX + PaperSpec.width : bodyX) - k * R
        let sh = rollShift

        if let notch { roll = notchPicture(m, notch); return Picture(groups: [roll, loosePicture(m)]) }

        // Post, wall plate and knob.
        let tip = inner + i * 15
        put(lathe(m, [[0, 24], [i * 3, 24], [i * 4.6, 23], [i * 5.4, 20.5], [i * 5.8, 12], [i * 7, 8], [i * 10, 5.6], [i * 12, 5]], segments: 56), part(.nickel))
        put(lathe(m, [[i * 11, 5], [(tip - i * 2), 5]], segments: 28), part(.nickel))
        var knob: [SIMD2<Float>] = [[tip - i * 4, 5], [tip - i * 3, 6.4]]
        for j in 0...10 { let t = Float(j) / 10 * .pi * 0.62 + .pi * 0.38 - 0.02 
            knob.append([tip + i * (4 - 8.6 * cos(t)), max(0.01, 8.6 * sin(t))]) }
        put(lathe(m, knob, segments: 36), part(.nickel))

        // Tube
        let core = PaperSpec.coreRadius, bore = PaperSpec.boreRadius
        put(lathe(m, [[inner + i * 0.6, core], [inner + i * 0.6, bore]], y0: a, shift: sh) { r, an in SIMD2(r == 0 ? core : bore, an + self.spin) }, part(.card, alpha: rollAlpha))
        put(lathe(m, [[inner + i * 0.6, bore], [inner - i * 46, bore]], y0: a, shift: sh) { r, an in SIMD2(r == 0 ? 0 : 46, an) }, part(.bore, alpha: rollAlpha), shadow: false)
        if isEmpty { put(lathe(m, [[inner + i * 0.6, core], [outer, core]], y0: a, shift: sh) { r, an in SIMD2(Float(r) * 30, an) }, part(.card, alpha: rollAlpha)) }

        var paper = part(.paper, alpha: rollAlpha)
        paper.text = SIMD4(textTop, inkHeight, hang == .over && inkTexture != nil ? 1 : 0, Float(perforation))
        if !isEmpty, R > core + 0.2 {
            // Wound end and outer layer.
            put(lathe(m, [[inner, R - 1.0], [inner, core]], y0: a, shift: sh, segments: 72) { r, an in SIMD2(r == 0 ? R : core, an - self.spin * i) }, part(.wound, alpha: rollAlpha))
            let L = length.value, over = hang == .over, x0 = bodyX, W = PaperSpec.width
            for (lo, hi) in [(-Float.pi * 0.62, Float(0)), (Float(0), Float.pi * 0.62)] {
                // Narrow columns at both ends carry the slightly soft shoulder of the roll.
                let us: [Float] = [0, 0.004, 0.012, 0.3, 0.5, 0.7, 0.988, 0.996, 1]
                let drop: [Float] = [1.1, 0.45, 0, 0, 0, 0, 0, 0.45, 1.1]
                let wrap: Float = lo < 0 ? 2 * .pi : 0, x1 = x0 - k * R + sh.x, y1 = a + sh.y
                let g = m.grid(rows: 25, cols: 9) { (r: Int, c: Int) -> Vertex in
                    let f: Float = lo + (hi - lo) * Float(r) / 24
                    let cf: Float = cos(f), sf: Float = sin(f), rr: Float = R - drop[c]
                    // Paper coordinate this bit of the roll will have once it is pulled off.
                    let s: Float = over ? L + R * (f + wrap) : L + R * (Float.pi - f)
                    let x: Float = x1 + us[c] * W + k * rr * cf
                    return vertex(SIMD3(x, y1 + rr * sf, rr * cf), us[c], SIMD3(0, sf, cf), s)
                }
                var body = paper
                body.look.z = -1                                  // clean edges, no side fuzz
                if !over { body.text.z = 0 }
                put(g, body)
            }

            // Hanging paper
            var hangPart = paper
            hangPart.xform.x += sh.x * zoom.value; hangPart.xform.y += sh.y * zoom.value
            hangPart.cut = SIMD4(0, Float(perforation), 1e6, 0)
            if over { hangPart.xform.w = 1.5 }
            if inkTexture != nil { hangPart.text.z = 1 }
            if !over { hangPart.roll.x = 0.42; hangPart.roll.y = a - R }
            if tear != nil {
                let edge = Float(perforation + sheetsOut), top = hanging
                hangPart.cut.z = top; hangPart.cut.w = edge
                // What stays behind on the roll.
                let stub = m.grid(rows: 6, cols: Cloth.cols) { r, c in
                    let s = top - 6 + (L - top + 6) * Float(r) / 5, u = Cloth.u(c)
                    let lift = 5 * pow(clamp01(1 - (s - top) / 34), 2)
                    let p = self.place(L, u, pin: a, top: L)
                    return vertex(SIMD3(p.x, a - (L - s), p.z + lift - 0.6), u, simd_normalize(SIMD3(0, lift * 0.05, 1)), s)
                }
                var sp = hangPart; sp.cut = SIMD4(top, edge, 1e6, 0); sp.text.z = 0
                put(stub, sp, inkTexture)
            }
            put(clothMesh(m, cloth, extendTop: tear != nil), hangPart, inkTexture)
            for j in roll.indices where roll[j].part.look.x == 0 { roll[j].texture = inkTexture }
        }

        return Picture(groups: [roll, loosePicture(m)])
    }

    /// Paper sliding out from behind the notch. The black stretches to let a full sheet through,
    /// and at rest it hides exactly behind the real thing.
    private func notchPicture(_ m: Mesh, _ notch: Notch) -> [Draw] {
        var out: [Draw] = []
        var hang = Part(xform: SIMD4(anchor.x, anchor.y, zoom.value, 0))
        hang.text = SIMD4(textTop, inkHeight, inkTexture != nil ? 1 : 0, Float(perforation))
        hang.cut = SIMD4(0, Float(perforation), 1e6, 0)
        let L = length.value, a = axisY
        // The slot shades the paper leaving it. A tab still inside casts no shadow outside.
        hang.roll = SIMD4(0.5, slotDrop / zoom.value, smooth(Stage.tuck, Stage.tuck + 34, L) - 1, 1)
        if tear != nil {
            let edge = Float(perforation + sheetsOut), top = hanging
            hang.cut.z = top; hang.cut.w = edge
            let stub = m.grid(rows: 6, cols: Cloth.cols) { r, c in
                let s = top - 6 + (L - top + 6) * Float(r) / 5, u = Cloth.u(c)
                let lift = 5 * pow(clamp01(1 - (s - top) / 34), 2)
                let p = self.place(L, u, pin: a, top: L)
                return vertex(SIMD3(p.x, a - (L - s), p.z + lift - 0.6), u, simd_normalize(SIMD3(0, lift * 0.05, 1)), s)
            }
            var sp = hang; sp.cut = SIMD4(top, edge, 1e6, 0); sp.text.z = 0
            out.append(Draw(start: stub.0, count: stub.1, part: sp, texture: inkTexture))
        }
        if L > Stage.hidden + 1 {
            let g = clothMesh(m, cloth, extendTop: tear != nil)
            out.append(Draw(start: g.0, count: g.1, part: hang, texture: inkTexture))
        }

        let s = slotMesh(m, notch)
        var black = Part(xform: SIMD4(anchor.x, anchor.y, 1, 230))
        black.look = SIMD4(Material.slot.rawValue, 1, 0, 1)
        out.append(Draw(start: s.0, count: s.1, part: black, shadow: false))
        return out
    }

    /// 0 at rest, 1 when the slot is as wide as it gets.
    private var slotOpen: Float { smooth(Stage.tabZoom, 1, zoom.value) }
    /// How far the slot reaches below the real notch, as a negative height.
    private var slotDrop: Float { -5 * slotOpen }
    /// Width of the black, in points on the display.
    var slotWidth: Float { max((notch?.width ?? 0) - 1, PaperSpec.width * zoom.value + 26 * slotOpen) }

    private func slotMesh(_ m: Mesh, _ notch: Notch) -> (Int, Int) {
        let half = slotWidth / 2, low = slotDrop, high = notch.depth + 2
        let r = 9 + 3 * slotOpen, flare = 7 * slotOpen
        // Heights, dense around the rounded corners.
        var ys: [Float] = (0...10).map { low + r * (1 - cos(Float($0) / 10 * .pi / 2)) }
        ys += (0...8).map { notch.depth - 8 + 8 * Float($0) / 8 } + [high]
        return m.grid(rows: ys.count, cols: 2) { i, c in
            let y = ys[i], up = max(0, r - (y - low)), out = max(0, flare - (notch.depth - y))
            var h = half - r + max(0, r * r - up * up).squareRoot()
            if flare > 0.01 { let o = min(flare, out); h += flare - max(0, flare * flare - o * o).squareRoot() }
            return vertex(SIMD3(c == 0 ? -h : h, y, 0), Float(c), SIMD3(0, 0, 1), 0)
        }
    }

    private func loosePicture(_ m: Mesh) -> [Draw] {
        var sheets: [Draw] = []
        for (n, l) in loose.enumerated() {
            let p = l.part(xform: SIMD4(0, 0, 1, 260 + Float(n) * 160))
            let g = clothMesh(m, l.cloth, extendTop: true)
            sheets.append(Draw(start: g.0, count: g.1, part: p, texture: l.texture))
        }
        return sheets
    }
}

func vertex(_ p: SIMD3<Float>, _ u: Float, _ n: SIMD3<Float>, _ s: Float) -> Vertex {
    Vertex(posU: SIMD4(p, u), nrmS: SIMD4(n, s))
}

/// Paper from a simulated strip, with spare rows past each cut end for the ragged edge.
func clothMesh(_ m: Mesh, _ cl: Cloth, extendTop: Bool) -> (Int, Int) {
    let rows = cl.rows, cols = Cloth.cols, ext: Float = 6
    let total = rows + 1 + (extendTop ? 1 : 0)
    return cl.pos.withUnsafeBufferPointer { pos in
        m.grid(rows: total, cols: cols) { r0, c in
            // One extra row past each cut end leaves room for the ragged edge.
            let r = min(rows - 1, max(0, r0 - 1))
            let up = pos[Cloth.index(min(rows - 1, r + 1), c)], dn = pos[Cloth.index(max(0, r - 1), c)]
            let rt = pos[Cloth.index(r, min(cols - 1, c + 1))], lf = pos[Cloth.index(r, max(0, c - 1))]
            var n = simd_cross(rt - lf, up - dn)
            let l = simd_length(n); n = l > 1e-6 ? n / l : SIMD3(0, 0, 1)
            var p = pos[Cloth.index(r, c)], s = cl.rowS[r]
            if r0 == 0 {
                let d = pos[c] - pos[Cloth.index(1, c)], l = max(simd_length(d), 0.01)
                p += d / l * ext; s -= ext
            } else if r0 > rows {
                let d = pos[Cloth.index(rows - 1, c)] - pos[Cloth.index(rows - 2, c)], l = max(simd_length(d), 0.01)
                p += d / l * ext; s += ext
            }
            return vertex(p, Cloth.u(c), n, s)
        }
    }
}

extension Loose {
    /// How to draw this sheet: both ragged edges and the ink on it.
    func part(xform: SIMD4<Float>) -> Part {
        var p = Part(xform: xform)
        p.look = SIMD4(0, opacity, facet, 1)
        p.cut = SIMD4(0, Float(lowIndex), height, Float(lowIndex + sheets))
        p.text = SIMD4(height - textDrop, texture.map { Float($0.height) / Ink.scale } ?? 1, texture == nil ? 0 : 1, Float(lowIndex))
        return p
    }

    /// The sheet lying flat with nothing around it, for saving as a picture.
    func portrait(_ m: Mesh, margin: Float = 10) -> Picture {
        let c = Cloth(), h = height
        c.setLength(h) { s, u in
            SIMD3(u * PaperSpec.width + margin, s + margin, 3 * sin(u * .pi) + 6 * pow(max(0, 1 - s / 40), 2))
        }
        let g = clothMesh(m, c, extendTop: true)
        var p = part(xform: SIMD4(0, 0, 1, 0)); p.look = SIMD4(0, 1, 0, 1)
        return Picture(groups: [[Draw(start: g.0, count: g.1, part: p, texture: texture)]])
    }
}
