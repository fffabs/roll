import Foundation

/// Every physical dimension of the paper and its roll, in points at full size.
public enum PaperSpec {
    /// Width of the paper.
    public static let width: Float = 248
    /// Distance between two perforations.
    public static let sheet: Float = 168
    /// Cloth rows per sheet. A perforation always lands exactly on a row.
    public static let rowsPerSheet = 12
    public static let rowStep: Float = sheet / Float(rowsPerSheet)

    /// Cardboard tube, outside and inside.
    public static let coreRadius: Float = 21
    public static let boreRadius: Float = 18
    /// Radius of a brand-new roll.
    public static let fullRadius: Float = 56
    /// Sheets on a brand-new roll.
    public static let sheetsPerRoll = 60

    /// Most sheets that can hang at once, whatever the display height.
    public static let maxHanging = 6

    public static let marginX: Float = 22
    public static let marginTop: Float = 16
    /// Bottom margin doubles as the place to grab the paper.
    public static let marginBottom: Float = 30

    /// Radius of the roll with `sheets` left. Wound area equals paper length times thickness.
    public static func radius(sheets: Float) -> Float {
        let full = fullRadius * fullRadius - coreRadius * coreRadius
        let left = max(0, min(1, sheets / Float(sheetsPerRoll)))
        return (coreRadius * coreRadius + full * left).squareRoot()
    }

    /// Height available for writing on `n` sheets.
    public static func writableHeight(sheets n: Int) -> Float {
        Float(n) * sheet - marginTop - marginBottom
    }

    /// Fewest sheets that hold text of the given height, or nil if `limit` is not enough.
    public static func sheetsNeeded(textHeight: Float, limit: Int) -> Int? {
        guard limit >= 1 else { return nil }
        return (1...limit).first { writableHeight(sheets: $0) >= textHeight }
    }

    /// Where the paper comes to rest when let go.
    /// - Parameters:
    ///   - length: paper hanging below the tear line, in points
    ///   - velocity: feed speed when released, points per second, positive is outwards
    ///   - needed: sheets the current text occupies
    ///   - limit: most sheets allowed right now
    /// - Returns: whole sheets left hanging. Zero means rolled up. Never cuts through the text.
    public static func detent(length: Float, velocity: Float, needed: Int, limit: Int, opening: Bool) -> Int {
        guard limit >= 1 else { return 0 }
        let need = max(1, min(needed, limit))
        let landing = length + velocity * 0.12
        let threshold = opening ? 0.22 : Float(need) * 0.55
        if landing / sheet < threshold { return 0 }
        let n = Int((landing / sheet).rounded())
        return max(need, min(limit, n))
    }
}
