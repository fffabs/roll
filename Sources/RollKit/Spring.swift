import Foundation

/// A damped spring that stays stable at any frame rate (closed-form step).
public struct Spring {
    public var value: Float
    public var velocity: Float = 0
    public var target: Float
    public var frequency: Float
    public var damping: Float

    public init(_ value: Float, frequency: Float = 3, damping: Float = 0.8) {
        self.value = value; self.target = value
        self.frequency = frequency; self.damping = damping
    }

    public mutating func step(_ dt: Float) {
        let w = 2 * Float.pi * frequency
        let x = value - target
        if damping < 0.999 {
            let wd = w * (1 - damping * damping).squareRoot()
            let e = exp(-damping * w * dt), c = cos(wd * dt), s = sin(wd * dt)
            let b = (velocity + damping * w * x) / wd
            value = target + e * (x * c + b * s)
            velocity = e * (velocity * c - (x * wd + damping * w * b) * s)
        } else {
            let e = exp(-w * dt), b = velocity + w * x
            value = target + (x + b * dt) * e
            velocity = (b - w * (x + b * dt)) * e
        }
    }

    public mutating func snap(_ v: Float) { value = v; target = v; velocity = 0 }
    public func isSettled(_ eps: Float = 0.05) -> Bool {
        abs(value - target) < eps && abs(velocity) < eps * 20
    }
}

@inlinable public func mix(_ a: Float, _ b: Float, _ t: Float) -> Float { a + (b - a) * t }
@inlinable public func clamp01(_ x: Float) -> Float { max(0, min(1, x)) }
@inlinable public func smooth(_ a: Float, _ b: Float, _ x: Float) -> Float {
    let t = clamp01((x - a) / (b - a)); return t * t * (3 - 2 * t)
}
