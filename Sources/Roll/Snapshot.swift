import AppKit
import RollKit
import simd

/// Renders scripted scenes to PNG without opening a window: `Roll --snapshot <scene> <out.png>`.
/// Also makes the app icon: `Roll --icon <out.png>`.
@MainActor enum Snapshot {
    static func wallpaper(_ w: Int, _ h: Int) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let g = CGGradient(colorsSpace: ctx.colorSpace, colors: [CGColor(red: 0.42, green: 0.60, blue: 0.66, alpha: 1), CGColor(red: 0.20, green: 0.33, blue: 0.42, alpha: 1)] as CFArray, locations: nil)!
        ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: h), end: CGPoint(x: w, y: 0), options: [])
        return ctx.makeImage()!
    }

    /// A menu bar with a camera housing, to see how the paper sits against it.
    static func menuBar(_ img: CGImage, _ n: Notch, _ rect: CGRect, _ scale: CGFloat) -> CGImage {
        let ctx = CGContext(data: nil, width: img.width, height: img.height, bitsPerComponent: 8, bytesPerRow: 0, space: img.colorSpace!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
        ctx.scaleBy(x: scale, y: scale); ctx.translateBy(x: -rect.minX, y: -rect.minY)
        let d = CGFloat(n.depth), w = CGFloat(n.width)
        ctx.setFillColor(CGColor(gray: 1, alpha: 0.22)); ctx.fill(CGRect(x: 0, y: 760 - d, width: 900, height: d))
        ctx.addPath(CGPath(roundedRect: CGRect(x: CGFloat(n.midX) - w / 2, y: 760 - d, width: w, height: d + 20), cornerWidth: 9, cornerHeight: 9, transform: nil))
        ctx.setFillColor(CGColor(gray: 0, alpha: 1)); ctx.fillPath()
        return ctx.makeImage()!
    }

    static func write(_ img: CGImage, _ path: String) {
        let rep = NSBitmapImageRep(cgImage: img)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    static let sample = "Call the plumber back\nbefore 4, ask about the\nupstairs valve\n\nmilk, limes, AA batteries\n\n\"small paper, big ideas\""

    static func run(_ scene: String, _ path: String, renderer: Renderer) {
        let stage = Stage()
        stage.frame = CGRect(x: 0, y: 0, width: 900, height: 760); stage.usable = CGRect(x: 0, y: 10, width: 900, height: 740)
        stage.postY = 640
        let opts = Set(scene.split(separator: ",").map(String.init))
        if opts.contains("notch") { stage.postY = 728; stage.notch = Notch(midX: 450, width: 185, depth: 32); stage.usable.size.height = 717; stage.reset() }
        stage.hovering = opts.contains("hover")
        if opts.contains("left") { stage.side = .left }
        if opts.contains("under") { stage.hang = .under }
        if opts.contains("used") { stage.remaining = 14 }
        if opts.contains("empty") { stage.remaining = 0 }
        let pen = Pen.allCases.first { opts.contains($0.rawValue) } ?? .felt
        let ink = Ink(device: renderer.device, queue: renderer.queue, pen: pen)
        ink.limit = { stage.limit }
        func write(_ s: String) {
            ink.text = s; ink.print(caret: true)
            stage.needed = ink.sheets; stage.inkTexture = ink.texture; stage.inkHeight = Float(ink.texture!.height) / Ink.scale
        }
        if !opts.contains("blank") { write(opts.contains("long") ? String(repeating: sample + "\n", count: 4) : sample) }
        stage.harvest = { let t = (ink.text, ink.carbonCopy()); stage.inkTexture = nil; return t }
        func run(_ t: Float) { for _ in 0..<Int(t * 60) { stage.advance(1 / 60) } }
        run(stage.notch != nil && !stage.hovering ? 2.5 : 0.5)
        var torn: Loose?
        stage.emit = { if case .tore(let l) = $0 { torn = l } }
        func t(_ prefix: String) -> Float? { opts.first { $0.hasPrefix(prefix + "=") }.flatMap { Float($0.dropFirst(prefix.count + 1)) } }
        if let d = t("pull") {
            // A hand pulling straight down from the closed roll.
            stage.hovering = true; run(0.6)
            let a = stage.toStage([stage.paperX + 120, -20]); stage.pointerDown(a)
            for i in 0..<18 { stage.pointerMoved(a - [Float(i) * 1.5, d * Float(i) / 17]); run(1 / 60) }
        }
        if opts.contains("open") || t("tear") != nil || t("auto") != nil { stage.open(Int(t("n") ?? 2)); run(3) }
        if let d = t("tear") {
            let a = stage.toStage([stage.paperX + 150, stage.y(at: 24)]); stage.pointerDown(a)
            for i in 1...26 { stage.pointerMoved(a + [stage.inward * d * Float(i) / 26, 0]); run(1 / 60) }
            run(t("hold") ?? 0)
            if opts.contains("drop") { stage.pointerUp(a); run(2.5) }
        }
        if let w = t("auto") { stage.tearOff(); run(w) }
        if let l = torn {
            if let w = t("fold") { stage.dismiss(l, .copy, towards: [860, 750]); run(w) }
            if let w = t("bin") { stage.bin(l, at: [640, 24]); run(w) }
            if let w = t("crumple") { stage.toss(l); run(w) }
        }
        let full = CGRect(x: 0, y: 0, width: 900, height: 760)
        let rect = opts.contains("close") ? CGRect(x: stage.notch != nil ? 270 : stage.isRight ? 540 : 0, y: stage.notch != nil ? 480 : 440, width: 360, height: 280) : full
        let scale: CGFloat = opts.contains("close") ? 4 : 2
        var bg = wallpaper(Int(rect.width * scale), Int(rect.height * scale))
        if let n = stage.notch { bg = menuBar(bg, n, rect, scale) }
        if let img = renderer.image(rect: rect, scale: scale, shadowSide: 1, castShadows: true, background: bg, { stage.picture($0) }) { Snapshot.write(img, path) }
    }

    /// The app icon is the real thing: the same roll, on a tiled wall.
    static func icon(_ path: String, renderer: Renderer) {
        let stage = Stage()
        stage.frame = CGRect(x: 0, y: 0, width: 352, height: 760); stage.usable = stage.frame
        stage.postY = 600; stage.perforation = 5
        stage.open(1); for _ in 0..<240 { stage.advance(1 / 60) }
        let px = 1024, plate = CGRect(x: 100, y: 100, width: 824, height: 824)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let shape = CGPath(roundedRect: plate, cornerWidth: 186, cornerHeight: 186, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 22, color: CGColor(gray: 0, alpha: 0.32))
        ctx.addPath(shape); ctx.setFillColor(CGColor(red: 0.2, green: 0.45, blue: 0.5, alpha: 1)); ctx.fillPath()
        ctx.restoreGState()
        ctx.addPath(shape); ctx.clip()
        // Glazed tiles
        let t = plate.width / 4
        for r in 0..<4 { for c in 0..<4 {
            let q = CGRect(x: plate.minX + CGFloat(c) * t, y: plate.minY + CGFloat(r) * t, width: t, height: t)
            let v = CGFloat((r * 7 + c * 5) % 4) * 0.014 + CGFloat(r) * 0.028
            let g = CGGradient(colorsSpace: cs, colors: [CGColor(red: 0.20 + v, green: 0.52 + v, blue: 0.55 + v, alpha: 1), CGColor(red: 0.13 + v, green: 0.42 + v, blue: 0.47 + v, alpha: 1)] as CFArray, locations: nil)!
            ctx.saveGState()
            ctx.setFillColor(CGColor(red: 0.10, green: 0.31, blue: 0.35, alpha: 1)); ctx.fill(q)
            ctx.addPath(CGPath(roundedRect: q.insetBy(dx: 4, dy: 4), cornerWidth: 12, cornerHeight: 12, transform: nil)); ctx.clip()
            ctx.drawLinearGradient(g, start: CGPoint(x: q.minX, y: q.maxY), end: CGPoint(x: q.maxX, y: q.minY), options: [])
            ctx.setFillColor(CGColor(gray: 1, alpha: 0.16)); ctx.fill(CGRect(x: q.minX, y: q.maxY - 9, width: t, height: 5))
            ctx.restoreGState()
        } }
        let side: CGFloat = 372, view = CGRect(x: 352 - side, y: 600 - 268, width: side, height: side)
        if let img = renderer.image(rect: view, scale: plate.width / side, shadowSide: 1, castShadows: true, { stage.picture($0) }) { ctx.draw(img, in: plate) }
        write(ctx.makeImage()!, path)
    }

    /// Plays random sessions with no window and reports anything that does not come to rest,
    /// goes non-finite, or loses count of its sheets. `Roll --soak <seed>`
    static func soak(_ seed: Int) -> Bool {
        var rng = UInt64(truncatingIfNeeded: seed &* 2_654_435_761) | 1
        func rnd(_ a: Float, _ b: Float) -> Float { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; return a + (b - a) * Float(rng % 10_000) / 10_000 }
        var bad = 0, slowest: Float = 0, steps = 0, torn = 0
        let began = Date()
        for round in 0..<16 {
            let stage = Stage()
            stage.frame = CGRect(x: 0, y: 0, width: 1728, height: 1117); stage.usable = CGRect(x: 0, y: 60, width: 1728, height: 1020)
            stage.postY = rnd(400, 1000); stage.side = round % 2 == 0 ? .right : .left; stage.hang = round / 2 % 2 == 0 ? .over : .under
            stage.remaining = Int(rnd(3, 60))
            let holderY = stage.postY, top = Notch(midX: 864, width: 185, depth: 32)
            func mount(_ atNotch: Bool) { stage.notch = atNotch ? top : nil; stage.postY = atNotch ? 1085 : holderY; stage.reset() }
            mount(round % 3 == 2)
            var count = 0, free = 0, had = stage.remaining
            // Opening a finished roll puts on a new one, which starts the count again.
            stage.emit = { if case .tore(let l) = $0 { if stage.notch == nil { count += l.sheets } else { free += l.sheets } } else if case .rollChanged = $0 { had = PaperSpec.sheetsPerRoll + count } }
            func fail(_ why: String) { bad += 1; print("seed \(seed) round \(round) \(stage.notch != nil ? "notch" : "\(stage.side) \(stage.hang)") left \(stage.remaining): \(why)") }
            func rest(_ what: String) {
                var t: Float = 0
                while stage.awake, t < 6 { stage.advance(1 / 120); t += 1 / 120; steps += 2 }
                slowest = max(slowest, t)
                if stage.awake { fail("still moving after \(what)") }
                if stage.cloth.pos.prefix(stage.cloth.rows * 17).contains(where: { !$0.x.isFinite || !$0.y.isFinite || !$0.z.isFinite }) { fail("non-finite after \(what)") }
                if stage.remaining + count != had { fail("sheets do not add up after \(what)") }
            }
            func hand(_ a: SIMD2<Float>, _ d: SIMD2<Float>, _ time: Float) {
                stage.pointerDown(a); let n = max(2, Int(time * 120))
                for i in 1...n { stage.pointerMoved(a + d * Float(i) / Float(n)); stage.advance(1 / 120); steps += 2 }
                stage.pointerUp(a + d)
            }
            if stage.notch != nil {
                rest("tucking away")
                if stage.length.value > Stage.hidden { fail("paper shows at rest") }
                stage.hovering = true; rest("reach for the notch")
                if stage.paperRect.minY > CGFloat(stage.postY) - 20 { fail("no tab to grab") }
            }
            hand(stage.toStage([stage.paperX + 124, -18]), [rnd(-150, 150), -rnd(120, 700)], rnd(0.1, 0.9)); stage.hovering = false; rest("pull")
            if stage.sheetsOut == 0 { stage.open(2); rest("open") }
            hand(stage.toStage([stage.paperX + rnd(20, 230), stage.y(at: rnd(8, 60))]), [stage.inward * rnd(-60, 60), rnd(-30, 30)], 0.3); rest("half tear")
            if stage.isWritable {
                let a = stage.toStage([stage.paperX + rnd(20, 230), stage.y(at: rnd(8, 60))])
                hand(a, [stage.inward * rnd(200, 600), rnd(-200, 200)], rnd(0.08, 0.8)); rest("tear")
            }
            if let l = stage.loose.last { hand(l.center + [40, 30], [rnd(-900, 900), rnd(-600, 600)], rnd(0.05, 0.6)); rest("throw") }
            stage.open(1); rest("reopen"); stage.tearOff(); stage.advance(0.05); rest("tear off")
            torn += count + free
            for (i, l) in stage.loose.enumerated() { i % 3 == 0 ? stage.toss(l) : i % 3 == 1 ? stage.bin(l, at: [1600, 30]) : stage.dismiss(l, .copy, towards: [800, 1100]) }
            rest("leave"); if !stage.loose.isEmpty { fail("sheet never left") }
            stage.changeRoll(); if round % 2 == 0 { rest("new roll") } else { stage.advance(0.3) }
            // Switching while paper is out, or while a roll is still sliding on.
            if round % 4 < 2 { stage.open(2); rest("open again") }
            mount(stage.notch == nil); rest("switch"); stage.open(1); rest("open after switch")
            if !stage.isWritable { fail("not writable after switch") }
            stage.close(); rest("close after switch"); if !stage.isIdle { fail("not idle after switch") }
        }
        let ms = -began.timeIntervalSinceNow * 1000
        print("seed \(seed): \(bad) problems, \(torn) sheets torn, slowest rest \(String(format: "%.1f", slowest)) s, \(String(format: "%.2f", ms / Double(steps))) ms per 1/240 s step")
        return bad == 0
    }
}
