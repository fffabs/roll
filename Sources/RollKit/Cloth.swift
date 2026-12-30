import Foundation
import simd

/// A strip of paper as a grid of particles held together by distance constraints.
///
/// Rows run along the paper from the free end (`s = 0`) up to the roll. Each particle is also
/// drawn to a `goal`: the shape the paper would have at rest. That keeps text exactly where
/// the text system thinks it is once things calm down, and lets motion be as loose as it likes.
public final class Cloth {
    public static let cols = 17
    public static let maxRows = PaperSpec.maxHanging * PaperSpec.rowsPerSheet + 14
    public typealias P = SIMD3<Float>

    /// Paper coordinate of each row, measured from the free end.
    public private(set) var rowS: [Float] = []
    public var rows: Int { rowS.count }

    public var pos: [P]
    public var prev: [P]
    public var goal: [P]
    /// Pull towards the goal, as a frequency in Hz.
    public var goalHz: [Float]
    /// Particles that are held in place (roll, perforation, or fingers).
    public var held: [Bool]

    public var gravity: Float = 0
    public var air: Float = 1
    public var damping: Float = 3.2
    /// 0...1, how much paper resists being bent.
    public var bend: Float = 0.45
    public var time: Float = 0
    /// Largest particle speed after the last step, points per second.
    public private(set) var peakSpeed: Float = 0

    public init() {
        let n = Cloth.cols * Cloth.maxRows
        pos = .init(repeating: .zero, count: n)
        prev = pos; goal = pos
        goalHz = .init(repeating: 2, count: n)
        held = .init(repeating: false, count: n)
    }

    @inline(__always) public static func index(_ r: Int, _ c: Int) -> Int { r * cols + c }
    @inline(__always) public static func u(_ c: Int) -> Float { Float(c) / Float(cols - 1) }

    /// Sets how much paper exists. The last row always sits exactly at `length`.
    /// `place` gives the resting position for rows that have to be created.
    public func setLength(_ length: Float, place: (_ s: Float, _ u: Float) -> P) {
        let step = PaperSpec.rowStep
        let body = min(Cloth.maxRows - 1, max(1, Int(((length - 1.5) / step).rounded(.down)) + 1))
        let oldBody = max(0, rows - 1)
        for r in oldBody..<max(oldBody, body) {
            for c in 0..<Cloth.cols {
                let i = Cloth.index(r, c), p = place(Float(r) * step, Cloth.u(c))
                pos[i] = p; prev[i] = p; held[i] = false
            }
        }
        for c in 0..<Cloth.cols {
            let i = Cloth.index(body, c), p = place(length, Cloth.u(c))
            if body != oldBody { pos[i] = p; prev[i] = p }
        }
        rowS.removeAll(keepingCapacity: true)
        for r in 0..<body { rowS.append(Float(r) * step) }
        rowS.append(length)
    }

    /// Carries the whole strip along without giving it any speed of its own.
    public func translate(_ d: P, carry: Float = 1) {
        for i in 0..<(rows * Cloth.cols) where !held[i] { pos[i] += d * carry; prev[i] += d * carry }
    }

    public func impulse(_ body: (_ s: Float, _ u: Float) -> P, dt: Float = 1 / 240) {
        for r in 0..<rows { for c in 0..<Cloth.cols {
            let i = Cloth.index(r, c)
            if !held[i] { prev[i] -= body(rowS[r], Cloth.u(c)) * dt }
        } }
    }

    /// Advances by one fixed step. Held particles must already be in `pos`.
    public func step(_ dt: Float, iterations: Int = 9) {
        time += dt
        let cols = Cloth.cols, rows = self.rows, n = rows * cols
        guard rows > 1 else { return }
        let dt2 = dt * dt, drag = exp(-damping * dt), t = time
        let g = P(0, -gravity, 0) * dt2
        let flutter = air
        let dx = PaperSpec.width / Float(cols - 1)
        let bendK = bend * 0.5
        var peak: Float = 0

        pos.withUnsafeMutableBufferPointer { p in
        prev.withUnsafeMutableBufferPointer { q in
        goal.withUnsafeBufferPointer { goal in
        goalHz.withUnsafeBufferPointer { hz in
        held.withUnsafeBufferPointer { held in
        rowS.withUnsafeBufferPointer { rs in
            for i in 0..<n {
                if held[i] { q[i] = p[i]; continue }
                var v = (p[i] - q[i]) * drag
                // Moving air pushes paper out of its own plane.
                let speed = simd_length(SIMD2(v.x, v.y)) / dt
                let a = Float(i % cols) * 0.41 + Float(i / cols) * 0.23
                let puff = sin(a + t * 9.1) + 0.6 * sin(a * 1.9 - t * 13.7)
                v.z += puff * min(speed, 900) * 1.5 * flutter * dt2
                let w = 2 * Float.pi * hz[i]
                q[i] = p[i]
                p[i] += v + g + (goal[i] - p[i]) * min(0.9, w * w * dt2)
            }

            @inline(__always) func link(_ a: Int, _ b: Int, _ rest: Float, _ k: Float) {
                let ha = held[a], hb = held[b]
                if ha && hb { return }
                let d = p[b] - p[a]
                let l = simd_length(d)
                if l < 1e-4 { return }
                let f = d * ((l - rest) / l * k)
                if ha { p[b] -= f } else if hb { p[a] += f } else { p[a] += f * 0.5; p[b] -= f * 0.5 }
            }

            for it in 0..<iterations {
                // Alternate direction so neither end of the strip is favoured.
                for k in 0..<rows {
                    let r = it & 1 == 0 ? rows - 1 - k : k
                    let base = r * cols
                    for c in 0..<(cols - 1) { link(base + c, base + c + 1, dx, 1) }
                    if r + 1 < rows {
                        let ds = rs[r + 1] - rs[r]
                        let diag = (dx * dx + ds * ds).squareRoot()
                        for c in 0..<cols { link(base + c, base + c + cols, ds, 1) }
                        for c in 0..<(cols - 1) {
                            link(base + c, base + c + 1 + cols, diag, 0.8)
                            link(base + c + 1, base + c + cols, diag, 0.8)
                        }
                    }
                    if it % 3 == 0 {
                        for c in stride(from: 0, to: cols - 2, by: 1) { link(base + c, base + c + 2, dx * 2, bendK) }
                        if r + 2 < rows {
                            let ds = rs[r + 2] - rs[r]
                            for c in 0..<cols { link(base + c, base + c + cols * 2, ds, bendK) }
                        }
                        if r + 4 < rows {
                            let ds = rs[r + 4] - rs[r]
                            for c in stride(from: 0, to: cols, by: 2) { link(base + c, base + c + cols * 4, ds, bendK * 0.6) }
                        }
                    }
                }
            }
            let cap = 5200 * dt
            for i in 0..<n where !held[i] {
                var v = p[i] - q[i]
                let l = simd_length(v)
                if l > cap { v *= cap / l; q[i] = p[i] - v }
                peak = max(peak, min(l, cap))
            }
        }}}}}}
        peakSpeed = peak / dt
    }

    /// Largest distance from rest, ignoring held particles.
    public func deviation() -> Float {
        var m: Float = 0
        for i in 0..<(rows * Cloth.cols) where !held[i] { m = max(m, simd_length(pos[i] - goal[i])) }
        return m
    }

    /// Irons out whatever is left. Paper can buckle into a fold that its own stiffness then keeps;
    /// this eases it flat without a visible jump. `rate` is per second.
    public func iron(_ rate: Float, dt: Float) {
        let k = 1 - exp(-rate * dt)
        for i in 0..<(rows * Cloth.cols) where !held[i] {
            let d = (goal[i] - pos[i]) * k
            pos[i] += d; prev[i] += d
        }
    }

    /// Keeps the paper in front of the roll it hangs from.
    public func rest(against axisY: Float, radius: Float) {
        for i in 0..<(rows * Cloth.cols) where !held[i] {
            let h = pos[i].y - axisY
            if h < -radius || h > radius { continue }
            let z = h > 0 ? radius : (radius * radius - h * h).squareRoot()
            if pos[i].z < z { pos[i].z = z; prev[i].z = max(prev[i].z, z - 0.05) }
        }
    }

    public func settle() {
        for i in 0..<(rows * Cloth.cols) { pos[i] = goal[i]; prev[i] = goal[i] }
    }

    public func releaseAll() { for i in held.indices { held[i] = false } }
}
