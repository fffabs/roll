import Foundation
import Metal
import RollKit
import simd

/// A sheet that has been torn off and lives on the desktop until it is copied, saved or tossed.
@MainActor final class Loose {
    enum Exit { case copy, save }
    enum Mode {
        case free
        case fold(Exit, t: Float, dest: SIMD2<Float>)
        case crumple(t: Float)
        case fade(t: Float)
    }

    let id = UUID()
    let cloth: Cloth
    let sheets: Int
    let text: String
    let texture: MTLTexture?
    let textDrop: Float
    /// Perforations at the free end and at the torn top. They decide the shape of both edges.
    let lowIndex: Int

    var mode = Mode.free
    var center: SIMD2<Float>
    var velocity = SIMD2<Float>(0, 0)
    var angle: Spring
    var lift = Spring(1, frequency: 3, damping: 0.75)
    /// Point of the sheet between your fingers, in sheet coordinates.
    var grip: SIMD2<Float>?
    var pointer = SIMD2<Float>(0, 0)
    /// Where the sheet wants to drift when nobody holds it.
    var home: SIMD2<Float>?
    var asleep = false
    /// Set when it was dropped on the Trash: the ball goes in there instead of on the floor.
    var bin: SIMD2<Float>?

    private var age: Float = 0, quiet: Float = 0
    private var start: [SIMD3<Float>] = []
    private var startCenter = SIMD2<Float>(0, 0)
    private var ball = SIMD3<Float>(0, 0, 0), ballV = SIMD3<Float>(0, 0, 0), ballSpin: Float = 0
    private var bounces = 0

    var height: Float { Float(sheets) * PaperSpec.sheet }
    var isLeaving: Bool { if case .free = mode { return false }; return true }
    private(set) var opacity: Float = 1
    private(set) var facet: Float = 0
    private(set) var finished = false

    init(cloth: Cloth, sheets: Int, text: String, texture: MTLTexture?, textDrop: Float, lowIndex: Int) {
        self.cloth = cloth; self.sheets = sheets; self.text = text; self.texture = texture
        self.textDrop = textDrop; self.lowIndex = lowIndex
        // Carry on from however the paper was hanging when it came off.
        let n = cloth.rows * Cloth.cols
        var c = SIMD2<Float>(0, 0)
        for i in 0..<n { c += SIMD2(cloth.pos[i].x, cloth.pos[i].y) }
        c /= Float(n)
        var cross: Float = 0, dot: Float = 0
        for r in 0..<cloth.rows { for k in 0..<Cloth.cols {
            let q = SIMD2((Cloth.u(k) - 0.5) * PaperSpec.width, cloth.rowS[r] - Float(sheets) * PaperSpec.sheet / 2)
            let p = SIMD2(cloth.pos[Cloth.index(r, k)].x, cloth.pos[Cloth.index(r, k)].y) - c
            cross += q.x * p.y - q.y * p.x; dot += simd_dot(q, p)
        } }
        center = c
        angle = Spring(atan2(cross, dot), frequency: 1.25, damping: 0.42)
        angle.target = 0
        cloth.gravity = 0
        cloth.bend = 0.6
        cloth.releaseAll()
    }

    func rest(_ s: Float, _ u: Float) -> SIMD2<Float> { SIMD2((u - 0.5) * PaperSpec.width, s - height / 2) }

    /// Paper that came off a roll never lies quite flat.
    private func restZ(_ s: Float, _ u: Float) -> Float {
        let low = max(0, 1 - s / 46), high = max(0, 1 - (height - s) / 40)
        let corner = pow(abs(u - 0.5) * 2, 3)
        let left = u < 0.5 ? Float(1) : 0.35
        return 9 * low * low + 7 * high * high * (0.25 + corner * left) + 2.2 * sin(u * .pi)
    }

    static func rotate(_ v: SIMD2<Float>, _ a: Float) -> SIMD2<Float> {
        let c = cos(a), s = sin(a); return SIMD2(v.x * c - v.y * s, v.x * s + v.y * c)
    }
    func toSheet(_ p: SIMD2<Float>) -> SIMD2<Float> { Loose.rotate(p - center, -angle.value) }
    func contains(_ p: SIMD2<Float>, slop: Float = 4) -> Bool {
        let q = toSheet(p)
        return !isLeaving && abs(q.x) < PaperSpec.width / 2 + slop && abs(q.y) < height / 2 + slop
    }
    /// Screen-aligned bounds.
    var bounds: CGRect {
        let c = abs(cos(angle.value)), s = abs(sin(angle.value))
        let w = PaperSpec.width * c + height * s, h = PaperSpec.width * s + height * c
        return CGRect(x: CGFloat(center.x - w / 2), y: CGFloat(center.y - h / 2), width: CGFloat(w), height: CGFloat(h))
    }

    // MARK: Leaving

    func leave(_ m: Mode) {
        guard !isLeaving else { return }
        grip = nil; asleep = false; mode = m
        start = Array(cloth.pos.prefix(cloth.rows * Cloth.cols))
        startCenter = center
        ball = SIMD3(center.x, center.y, 60)
        ballV = SIMD3(velocity.x * 0.5, 240 + velocity.y * 0.4, 0)
    }

    // MARK: Motion

    func step(_ dt: Float, bounds stage: CGRect) {
        guard !asleep else { return }
        age += dt
        switch mode {
        case .free: free(dt, stage)
        case .fold(let e, let t, let dest):
            mode = .fold(e, t: t + dt, dest: dest); fold(t + dt, dest)
        case .crumple(let t):
            mode = .crumple(t: t + dt); crumple(t + dt, dt, stage)
        case .fade(let t):
            mode = .fade(t: t + dt); opacity = 1 - smooth(0, 0.25, t + dt); finished = t > 0.25
        }
    }

    private func free(_ dt: Float, _ stage: CGRect) {
        lift.target = grip == nil ? 0 : 1
        lift.step(dt)
        if let grip {
            let r = Loose.rotate(-grip, angle.value)
            let want = pointer + r
            let old = center
            center += (want - center) * (1 - exp(-38 * dt))
            velocity += ((center - old) / dt - velocity) * (1 - exp(-22 * dt))
            // The body of the sheet trails behind the hand.
            let f = -velocity * 5
            let torque = (r.x * f.y - r.y * f.x) / (simd_length_squared(r) + 10_000)
            angle.velocity += max(-60, min(60, torque)) * dt
        } else {
            var pull = SIMD2<Float>(0, 0)
            if let home { pull = (home - center) * 60 }
            else {
                let w = PaperSpec.width * 0.36, h = min(height * 0.36, Float(stage.height) * 0.4)
                let lo = SIMD2(Float(stage.minX) + w, Float(stage.minY) + h), hi = SIMD2(Float(stage.maxX) - w, Float(stage.maxY) - h)
                pull = (simd_clamp(center, lo, hi) - center) * 70
            }
            velocity += pull * dt
            velocity *= exp(-(home == nil ? 6 : 11) * dt)
            center += velocity * dt
        }
        angle.step(dt)

        let firm = smooth(0, 0.7, age)
        for r in 0..<cloth.rows { for k in 0..<Cloth.cols {
            let i = Cloth.index(r, k), u = Cloth.u(k), s = cloth.rowS[r]
            let q = rest(s, u), p = center + Loose.rotate(q, angle.value)
            cloth.goal[i] = SIMD3(p.x, p.y, restZ(s, u) + 34 * lift.value)
            cloth.held[i] = false
            if let grip {
                let d = simd_length(q - grip)
                cloth.goalHz[i] = mix(1.6, 2.4 + 7 * exp(-d / 90), firm)
                if d < 20 {
                    cloth.held[i] = true
                    let g = SIMD3(p.x, p.y, 44 * lift.value)
                    cloth.pos[i] += (g - cloth.pos[i]) * 0.4
                }
            } else {
                cloth.goalHz[i] = mix(1.6, 4.2, firm)
            }
        } }
        cloth.damping = grip == nil ? 7 : 4.5
        quiet = grip == nil && simd_length(velocity) < 60 ? quiet + dt : 0
        if quiet < 1.2 { cloth.step(dt, iterations: quiet > 0.6 ? 2 : 9) }
        cloth.iron(24 * smooth(0.3, 1.3, quiet), dt: dt)

        if grip == nil, age > 0.4, (cloth.peakSpeed < 6 || quiet >= 1.2), simd_length(velocity) < 2, lift.isSettled(), angle.isSettled(0.0006), cloth.deviation() < 0.25 {
            velocity = .zero; angle.snap(angle.target); lift.snap(0)
            cloth.settle(); asleep = true
        }
    }

    /// Bottom up, side over, then off it goes.
    private func fold(_ t: Float, _ dest: SIMD2<Float>) {
        func ease(_ a: Float, _ b: Float) -> Float { smooth(a, b, t) }
        let f1 = ease(0.0, 0.30), f2 = ease(0.22, 0.50), fly = pow(clamp01((t - 0.46) / 0.42), 1.9)
        let flat = ease(0, 0.16)
        let scale = mix(1, 0.10, fly)
        // Leaves in an arc.
        let packet = startCenter + Loose.rotate(SIMD2(PaperSpec.width / 4 * f2, height / 4 * f1), angle.value) * fly
        let mid = (packet + dest) / 2 + SIMD2(0, 90)
        let a = packet + (mid - packet) * fly, b = mid + (dest - mid) * fly
        let c = a + (b - a) * fly
        let tilt = angle.value * (1 - fly) + fly * 0.5 * (dest.x > startCenter.x ? -1 : 1)
        for r in 0..<cloth.rows { for k in 0..<Cloth.cols {
            let i = Cloth.index(r, k), u = Cloth.u(k), s = cloth.rowS[r]
            var q = SIMD3<Float>(rest(s, u), restZ(s, u) * (1 - f1))
            if q.y < 0 {
                let ang = f1 * .pi, l = -q.y
                q.y = -l * cos(ang); q.z += l * sin(ang) + 1.4 * f1
            }
            if q.x < 0 {
                let ang = f2 * .pi, l = -q.x, z = q.z
                q.x = -l * cos(ang); q.z = z * cos(ang) + l * sin(ang) + 4.5 * f2
            }
            let xy = Loose.rotate(SIMD2(q.x, q.y) - SIMD2(PaperSpec.width / 4 * f2, height / 4 * f1) * fly, tilt) * scale + c
            let p = SIMD3(xy.x, xy.y, q.z * scale + 40 * f1)
            cloth.pos[i] = start[i] + (p - start[i]) * flat
        } }
        opacity = 1 - smooth(0.80, 0.90, t)
        finished = t > 0.9
    }

    private func crumple(_ t: Float, _ dt: Float, _ stage: CGRect) {
        let e = pow(smooth(0, 0.42, t), 0.8)
        var radius = 17 + 7 * Float(sheets).squareRoot(), gone: Float = 0
        if let bin {
            gone = smooth(0.34, 0.62, t); radius *= mix(1, 0.3, gone)
            let c = startCenter + (bin - startCenter) * smooth(0, 0.62, t)
            ball = SIMD3(c.x, c.y + 46 * sin(.pi * gone), 60); ballSpin += 7 * dt
        } else if t > 0.40 {
            ballV.y -= 3100 * dt
            ball += ballV * dt
            ballSpin += (ballV.x * -0.012 + 5) * dt
            let floor = Float(stage.minY) + radius * 0.8
            if ball.y < floor, ballV.y < 0, bounces < 2 {
                bounces += 1; ball.y = floor
                ballV.y *= bounces == 1 ? -0.34 : -0.2
                ballV.x = ballV.x * 0.6 + (bounces == 1 ? -70 : -20)
                onBounce?()
            }
        }
        func h(_ a: Float, _ b: Float) -> Float { let v = sin(a * 127.1 + b * 311.7) * 43758.55; return v - v.rounded(.down) }
        func tri(_ x: Float) -> Float { abs((x * 0.5 - (x * 0.5).rounded(.down)) * 2 - 1) * 2 - 1 }
        for r in 0..<cloth.rows { for k in 0..<Cloth.cols {
            let i = Cloth.index(r, k), u = Cloth.u(k), v = cloth.rowS[r] / PaperSpec.sheet
            var d = SIMD3<Float>(tri(u * 2.1 + v * 0.5 + 0.2), tri(v * 2.3 + u * 0.6 + 0.5), tri(u * 1.2 - v * 1.5 + 0.8))
            d += (SIMD3(h(Float(r), Float(k)), h(Float(k), Float(r) + 9), h(Float(r) + 4, Float(k) * 3)) - 0.5) * 0.42
            d = simd_normalize(d + 1e-3) * radius * (0.84 + 0.20 * h(Float(r) * 1.7, Float(k) * 2.3))
            let c = cos(ballSpin), s = sin(ballSpin)
            let b = SIMD3(d.x * c - d.y * s, d.x * s + d.y * c, d.z)
            // Creases appear before the sheet closes up.
            let crease = (h(Float(r / 2) + 3, Float(k / 2)) - 0.5) * 70 * sin(.pi * min(1, e * 1.15))
            let local = 1 - e / (0.78 + 0.22 * h(Float(k), Float(r)))   // all in by the time it drops
            let from = start[i] + SIMD3(0, 0, crease)
            cloth.pos[i] = (ball + b) * (1 - max(0, local)) + from * max(0, local)
        } }
        facet = smooth(0.02, 0.2, t) * 0.92
        opacity = bin == nil ? 1 - smooth(1.55, 1.95, t) : 1 - smooth(0.58, 0.68, t)
        finished = t > (bin == nil ? 1.95 : 0.7)
    }
    var onBounce: (() -> Void)?
}
