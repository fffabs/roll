import Foundation
import simd

/// A rip travelling along a perforation.
public struct Tear {
    /// +1 rips from the right edge towards the left, -1 the other way.
    public var from: Float
    /// 0 is whole, 1 is torn off.
    public private(set) var progress: Float = 0
    /// Sideways pull before the first fibre gives, and pull needed for the full width.
    public static let slack: Float = 26
    public static let reach: Float = 125
    /// Fastest the rip can travel, full widths per second.
    public static let maxRate: Float = 5.5

    /// Pulling the paper left loads its right edge, so that is where it starts to give.
    public init(pullingX dx: Float) { from = dx <= 0 ? 1 : -1 }

    public func isTorn(column c: Int) -> Bool {
        let u = Cloth.u(c)
        let along = from > 0 ? 1 - u : u
        return along < progress * 1.0001 && progress > 0
    }

    public var tornColumns: Int { (0..<Cloth.cols).filter(isTorn).count }

    /// Paper only rips further while it is being pulled; it never closes under your hand.
    public mutating func pull(dx: Float, dt: Float) {
        let want = clamp01((-dx * from - Tear.slack) / Tear.reach)
        if want > progress { progress = min(want, progress + Tear.maxRate * dt) }
    }

    /// After letting go: past halfway it finishes by itself, otherwise the fibres hold.
    public mutating func relax(finishing: Bool, dt: Float) {
        progress = finishing ? min(1, progress + 3.6 * dt) : max(0, progress - 5 * dt)
    }

    /// Keeps a point within what the paper can reach without stretching.
    /// - Parameter anchors: fixed points with the length of paper between each and the point
    public static func reachable(_ target: SIMD2<Float>, anchors: [(SIMD2<Float>, Float)], give: Float = 1.015) -> SIMD2<Float> {
        var t = target
        for _ in 0..<10 {
            for (a, rest) in anchors {
                let d = t - a, l = simd_length(d), m = rest * give
                if l > m { t = a + d * (m / l) }
            }
        }
        return t
    }
}
