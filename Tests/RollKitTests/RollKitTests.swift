import Testing
import simd
import RollKit

@Suite struct PaperSpecTests {
    @Test func rollShrinksToTheTube() {
        #expect(abs(PaperSpec.radius(sheets: Float(PaperSpec.sheetsPerRoll)) - PaperSpec.fullRadius) < 0.01)
        #expect(abs(PaperSpec.radius(sheets: 0) - PaperSpec.coreRadius) < 0.01)
        #expect(PaperSpec.radius(sheets: 30) < PaperSpec.radius(sheets: 31))
    }

    @Test func sheetsNeededGrowsWithText() {
        #expect(PaperSpec.sheetsNeeded(textHeight: 0, limit: 5) == 1)
        #expect(PaperSpec.sheetsNeeded(textHeight: PaperSpec.writableHeight(sheets: 1), limit: 5) == 1)
        #expect(PaperSpec.sheetsNeeded(textHeight: PaperSpec.writableHeight(sheets: 1) + 1, limit: 5) == 2)
        #expect(PaperSpec.sheetsNeeded(textHeight: 9999, limit: 5) == nil)
        #expect(PaperSpec.sheetsNeeded(textHeight: 0, limit: 0) == nil)
    }

    @Test func detentNeverCutsText() {
        for l in stride(from: Float(0), to: 900, by: 13) {
            for v in stride(from: Float(-3000), to: 3000, by: 500) {
                let n = PaperSpec.detent(length: l, velocity: v, needed: 3, limit: 5, opening: false)
                #expect(n == 0 || (3...5).contains(n))
            }
        }
    }

    @Test func detentOpensEasilyAndFlicksShut() {
        #expect(PaperSpec.detent(length: 45, velocity: 0, needed: 1, limit: 5, opening: true) == 1)
        #expect(PaperSpec.detent(length: 10, velocity: 0, needed: 1, limit: 5, opening: true) == 0)
        #expect(PaperSpec.detent(length: 168, velocity: -1500, needed: 1, limit: 5, opening: false) == 0)
        #expect(PaperSpec.detent(length: 168, velocity: 0, needed: 1, limit: 0, opening: false) == 0)
    }
}

@Suite struct SpringTests {
    @Test(arguments: [Float(0.3), 0.8, 1.0]) func settlesAtAnyFrameRate(_ damping: Float) {
        for dt: Float in [1.0 / 240, 1.0 / 60, 0.1] {
            var s = Spring(0, frequency: 3, damping: damping)
            s.target = 100
            for _ in 0..<Int(5 / dt) { s.step(dt) }
            #expect(abs(s.value - 100) < 0.1)
            #expect(abs(s.velocity) < 1)
        }
    }

    @Test func stepSizeDoesNotChangeTheMotion() {
        var a = Spring(0, frequency: 2, damping: 0.4), b = a
        a.target = 10; b.target = 10
        a.step(0.2)
        for _ in 0..<20 { b.step(0.01) }
        #expect(abs(a.value - b.value) < 0.01)
        #expect(abs(a.velocity - b.velocity) < 0.1)
    }
}

@Suite struct TearTests {
    @Test func startsOnTheLoadedSide() {
        #expect(Tear(pullingX: -10).from == 1)
        #expect(Tear(pullingX: 10).from == -1)
    }

    @Test func needsRealPullAndNeverCloses() {
        var t = Tear(pullingX: -1)
        t.pull(dx: -20, dt: 1); #expect(t.progress == 0)
        for _ in 0..<60 { t.pull(dx: -90, dt: 1 / 60) }
        let half = t.progress
        #expect(half > 0.4 && half < 0.6)
        t.pull(dx: 0, dt: 1); #expect(t.progress == half)
        #expect(t.isTorn(column: Cloth.cols - 1) && !t.isTorn(column: 0))
    }

    @Test func finishesOrHeals() {
        var t = Tear(pullingX: -1)
        for _ in 0..<60 { t.pull(dx: -90, dt: 1 / 60) }
        var u = t
        for _ in 0..<60 { t.relax(finishing: true, dt: 1 / 60); u.relax(finishing: false, dt: 1 / 60) }
        #expect(t.progress == 1 && t.tornColumns == Cloth.cols)
        #expect(u.progress == 0 && u.tornColumns == 0)
    }

    @Test func reachRespectsPaperLength() {
        let p = Tear.reachable([-400, -400], anchors: [([0, 0], 100), ([50, 0], 110)])
        #expect(simd_length(p) < 103 && simd_length(p - [50, 0]) < 113)
    }
}

@Suite struct ClothTests {
    func hang(_ length: Float) -> (Float, Float) -> SIMD3<Float> {
        { s, u in SIMD3(u * PaperSpec.width, s - length, 0) }
    }

    @Test func rowsLandOnPerforations() {
        let c = Cloth()
        c.setLength(PaperSpec.sheet * 2 + 40, place: hang(PaperSpec.sheet * 2 + 40))
        #expect(c.rowS[12] == PaperSpec.sheet && c.rowS[24] == PaperSpec.sheet * 2)
        #expect(c.rowS.last == PaperSpec.sheet * 2 + 40)
    }

    @Test func staysFiniteAndDoesNotStretch() {
        let c = Cloth(), l = PaperSpec.sheet * 3 + 40
        c.setLength(l, place: hang(l))
        let p = hang(l)
        for r in 0..<c.rows { for k in 0..<Cloth.cols {
            let i = Cloth.index(r, k)
            c.goal[i] = p(c.rowS[r], Cloth.u(k))
            c.held[i] = r == c.rows - 1
        } }
        c.impulse { s, _ in SIMD3(-1400 * (1 - s / l), 0, 300) }
        for _ in 0..<240 { c.step(1 / 240) }
        for r in 1..<c.rows - 1 { for k in 0..<Cloth.cols {
            let d = simd_length(c.pos[Cloth.index(r, k)] - c.pos[Cloth.index(r - 1, k)])
            #expect(d.isFinite && d < PaperSpec.rowStep * 1.12)
        } }
        for _ in 0..<1400 { c.step(1 / 240) }
        #expect(c.deviation() < 0.6)
    }

    @Test func growsAndShrinks() {
        let c = Cloth()
        for l in stride(from: Float(40), to: 900, by: 37) { c.setLength(l, place: hang(l)); #expect(c.rowS.last == l) }
        for l in stride(from: Float(900), to: 20, by: -41) { c.setLength(l, place: hang(l)); #expect(c.rowS.last == l) }
    }
}
