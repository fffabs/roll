import AppKit
import Metal
import RollKit

/// What you write with.
enum Pen: String, CaseIterable {
    case felt, ballpoint, typewriter, plain

    var title: String {
        switch self {
        case .felt: "Felt tip"
        case .ballpoint: "Ballpoint"
        case .typewriter: "Typewriter"
        case .plain: "Plain"
        }
    }
    var color: NSColor {
        switch self {
        case .felt: NSColor(srgbRed: 0.09, green: 0.09, blue: 0.11, alpha: 1)
        case .ballpoint: NSColor(srgbRed: 0.10, green: 0.17, blue: 0.55, alpha: 1)
        case .typewriter: NSColor(srgbRed: 0.15, green: 0.13, blue: 0.13, alpha: 1)
        case .plain: NSColor(srgbRed: 0.10, green: 0.10, blue: 0.12, alpha: 1)
        }
    }
    func font(_ size: CGFloat) -> NSFont {
        let f: NSFont? = switch self {
        case .felt: NSFont(name: "Noteworthy-Bold", size: size)
        case .ballpoint: NSFont(name: "BradleyHandITCTT-Bold", size: size * 1.12)
        case .typewriter: NSFont(name: "AmericanTypewriter", size: size * 0.9)
        case .plain: NSFont.systemFont(ofSize: size * 0.9, weight: .medium)
        }
        return f ?? .systemFont(ofSize: size)
    }
    var leading: CGFloat {
        switch self {
        case .felt: 0.86
        case .ballpoint: 1.0
        case .typewriter: 1.12
        case .plain: 1.12
        }
    }
    func attributes(_ size: CGFloat) -> [NSAttributedString.Key: Any] {
        let p = NSMutableParagraphStyle()
        p.lineHeightMultiple = leading
        p.lineBreakMode = .byWordWrapping
        return [.font: font(size), .foregroundColor: color, .paragraphStyle: p]
    }
}

/// The text view you type in. It never draws: its contents are printed onto the paper instead.
final class PaperTextView: NSTextView {
    var onFocusChange: (() -> Void)?
    override func draw(_ dirtyRect: NSRect) {}
    override func drawInsertionPoint(in rect: NSRect, color: NSColor, turnedOn flag: Bool) {}
    override var isOpaque: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func becomeFirstResponder() -> Bool { let r = super.becomeFirstResponder(); onFocusChange?(); return r }
    override func resignFirstResponder() -> Bool { let r = super.resignFirstResponder(); onFocusChange?(); return r }
}

/// The writing on the paper: text system on one side, a texture of ink on the other.
@MainActor final class Ink: NSObject, NSTextViewDelegate {
    nonisolated static let scale: Float = 3
    /// People write smaller as they run out of paper. So does this pen.
    static let sizes: [CGFloat] = [18, 16.5, 15, 13.5, 12, 11, 10, 9]

    let view: PaperTextView
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private(set) var texture: MTLTexture?
    private(set) var size: CGFloat = Ink.sizes[0]
    var pen: Pen { didSet { restyle() } }
    var limit: () -> Int = { 5 }

    var onChange: () -> Void = {}
    var onSelection: () -> Void = {}
    /// The paper is full.
    var onRefuse: () -> Void = {}
    var onCommand: (Selector) -> Bool = { _ in false }

    static var textWidth: CGFloat { CGFloat(PaperSpec.width - 2 * PaperSpec.marginX) }
    static var maxHeight: CGFloat { CGFloat(PaperSpec.writableHeight(sheets: PaperSpec.maxHanging)) }

    init(device: MTLDevice, queue: MTLCommandQueue, pen: Pen) {
        self.device = device; self.queue = queue; self.pen = pen
        let storage = NSTextStorage(), layout = NSLayoutManager()
        let box = NSTextContainer(size: NSSize(width: Ink.textWidth, height: .greatestFiniteMagnitude))
        box.lineFragmentPadding = 0
        storage.addLayoutManager(layout); layout.addTextContainer(box)
        view = PaperTextView(frame: NSRect(x: 0, y: 0, width: Ink.textWidth, height: 100), textContainer: box)
        super.init()
        view.drawsBackground = false
        view.isRichText = false
        view.allowsUndo = true
        view.textContainerInset = .zero
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.insertionPointColor = .clear
        view.selectedTextAttributes = [:]
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.focusRingType = .none
        view.setAccessibilityLabel("Paper")
        view.delegate = self
        restyle()
    }

    var text: String {
        get { view.string }
        set { view.string = newValue; view.undoManager?.removeAllActions(); restyle() }
    }

    // MARK: Fitting

    private func height(_ s: String, _ size: CGFloat) -> CGFloat {
        let storage = NSTextStorage(string: s, attributes: pen.attributes(size)), layout = NSLayoutManager()
        let box = NSTextContainer(size: NSSize(width: Ink.textWidth, height: .greatestFiniteMagnitude))
        box.lineFragmentPadding = 0
        storage.addLayoutManager(layout); layout.addTextContainer(box)
        layout.ensureLayout(for: box)
        return max(layout.usedRect(for: box).maxY, layout.extraLineFragmentRect.maxY)
    }

    /// Largest handwriting that still fits, and how many sheets it takes.
    private func fit(_ s: String) -> (size: CGFloat, sheets: Int)? {
        let n = max(1, limit())
        for z in Ink.sizes {
            if let k = PaperSpec.sheetsNeeded(textHeight: Float(height(s, z)), limit: n) { return (z, k) }
        }
        return nil
    }

    private(set) var sheets = 1

    func restyle() {
        let f = fit(view.string) ?? (Ink.sizes.last!, max(1, limit()))
        size = f.size; sheets = f.sheets
        let a = pen.attributes(size)
        view.typingAttributes = a
        if let st = view.textStorage, st.length > 0, !view.hasMarkedText() { st.setAttributes(a, range: NSRange(location: 0, length: st.length)) }
        print(caret: false)
    }

    // MARK: Delegate

    func textView(_ v: NSTextView, shouldChangeTextIn r: NSRange, replacementString s: String?) -> Bool {
        guard let s, !s.isEmpty else { return true }
        let next = (v.string as NSString).replacingCharacters(in: r, with: s)
        if next.utf16.count < 260 || fit(next) != nil { return true }
        onRefuse(); return false
    }
    func textDidChange(_ n: Notification) {
        let f = fit(view.string) ?? (Ink.sizes.last!, max(1, limit()))
        sheets = f.sheets
        if f.size != size { restyle() } else { view.typingAttributes = pen.attributes(size) }
        onChange()
    }
    func textViewDidChangeSelection(_ n: Notification) { onSelection() }
    func textView(_ v: NSTextView, doCommandBy sel: Selector) -> Bool { onCommand(sel) }

    // MARK: Printing

    /// Draws text, selection and caret into the texture that the paper is shaded with.
    func print(caret: Bool) {
        if texture == nil { texture = makeTexture() }
        if let t = texture { draw(into: t, caret: caret, selection: caret || view.selectedRange().length > 0) }
    }

    /// A clean copy for a sheet that is leaving the roll.
    func carbonCopy() -> MTLTexture? {
        guard !view.string.isEmpty, let t = makeTexture() else { return nil }
        draw(into: t, caret: false, selection: false); return t
    }

    /// Ink for text that is no longer in the editor.
    static func texture(for text: String, pen: Pen, sheets: Int, device: MTLDevice, queue: MTLCommandQueue) -> MTLTexture? {
        let ink = Ink(device: device, queue: queue, pen: pen)
        ink.limit = { max(sheets, 1) }
        ink.text = text
        return ink.carbonCopy()
    }

    private func makeTexture() -> MTLTexture? {
        let w = Int(PaperSpec.width * Ink.scale), h = Int(Float(Ink.maxHeight) * Ink.scale)
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: true)
        d.mipmapLevelCount = 4
        return device.makeTexture(descriptor: d)
    }

    private lazy var canvas: CGContext = {
        let w = Int(PaperSpec.width * Ink.scale), h = Int(Float(Ink.maxHeight) * Ink.scale)
        return CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                         bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)!
    }()

    private func draw(into t: MTLTexture, caret: Bool, selection: Bool) {
        guard let layout = view.layoutManager, let box = view.textContainer else { return }
        let ctx = canvas
        ctx.clear(CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(ctx.height))
        ctx.scaleBy(x: CGFloat(Ink.scale), y: -CGFloat(Ink.scale))
        ctx.translateBy(x: CGFloat(PaperSpec.marginX), y: 0)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        layout.ensureLayout(for: box)
        let sel = view.selectedRange()
        if selection, sel.length > 0 {
            // Highlighter rather than a flat system selection.
            NSColor(srgbRed: 1.0, green: 0.86, blue: 0.20, alpha: 0.62).setFill()
            let g = layout.glyphRange(forCharacterRange: sel, actualCharacterRange: nil)
            layout.enumerateEnclosingRects(forGlyphRange: g, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: box) { r, _ in
                NSBezierPath(roundedRect: r.insetBy(dx: -1.5, dy: 1), xRadius: 2.5, yRadius: 2.5).fill()
            }
        }
        let g = layout.glyphRange(for: box)
        layout.drawBackground(forGlyphRange: g, at: .zero)
        layout.drawGlyphs(forGlyphRange: g, at: .zero)
        if caret, sel.length == 0 {
            pen.color.withAlphaComponent(0.85).setFill()
            NSBezierPath(roundedRect: caretRect(), xRadius: 0.9, yRadius: 0.9).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        ctx.restoreGState()
        if let data = ctx.data {
            t.replace(region: MTLRegionMake2D(0, 0, ctx.width, ctx.height), mipmapLevel: 0, withBytes: data, bytesPerRow: ctx.bytesPerRow)
            if let c = queue.makeCommandBuffer(), let b = c.makeBlitCommandEncoder() { b.generateMipmaps(for: t); b.endEncoding(); c.commit() }
        }
    }

    private func caretRect() -> NSRect {
        guard let layout = view.layoutManager, let box = view.textContainer else { return .zero }
        let at = view.selectedRange().location, len = (view.string as NSString).length
        let line = layout.defaultLineHeight(for: pen.font(size)) * pen.leading
        var r: NSRect
        if len == 0 || (at >= len && layout.extraLineFragmentTextContainer != nil && layout.extraLineFragmentRect.height > 0) {
            r = layout.extraLineFragmentRect
            if r.height == 0 { r = NSRect(x: 0, y: 0, width: 0, height: line) }
            r.origin.x = 0
        } else {
            // Ask the layout for the insertion points of this line, so kerning and ligatures agree.
            let ch = min(at, len - 1), g = layout.glyphIndexForCharacter(at: ch)
            r = layout.lineFragmentUsedRect(forGlyphAt: g, effectiveRange: nil)
            var xs = [CGFloat](repeating: 0, count: 512), ids = [Int](repeating: 0, count: 512)
            let n = layout.getLineFragmentInsertionPoints(forCharacterAt: ch, alternatePositions: false, inDisplayOrder: false, positions: nil, characterIndexes: nil)
            if n <= 512 { _ = layout.getLineFragmentInsertionPoints(forCharacterAt: ch, alternatePositions: false, inDisplayOrder: false, positions: &xs, characterIndexes: &ids) }
            if n <= 512, let i = ids.prefix(n).firstIndex(of: at) { r.origin.x += xs[i] } else { r.origin.x = r.maxX }
        }
        let h = size * 1.25
        return NSRect(x: min(r.minX, Ink.textWidth) - 0.5, y: r.midY - h / 2, width: 1.7, height: h)
    }

    /// Lowest point of the writing, measured from its top.
    var writtenHeight: CGFloat {
        guard let layout = view.layoutManager, let box = view.textContainer, !view.string.isEmpty else { return 0 }
        layout.ensureLayout(for: box)
        return max(layout.usedRect(for: box).maxY, layout.extraLineFragmentRect.maxY)
    }
}
