import Testing
@testable import GemsEffect

struct LayerTests {
    /// A box (min x, min y, max x, max y) in pixels.
    private func box(_ x: Float, _ y: Float, _ w: Float = 10, _ h: Float = 10) -> SIMD4<Float> {
        SIMD4(x, y, x + w, y + h)
    }

    /// Layers when each crystal reads only where it draws.
    private func layers(_ boxes: [SIMD4<Float>]) -> [Int] { Gems.layers(drawn: boxes, reads: boxes) }

    @Test func apartShareTheFirstLayer() {
        #expect(layers([box(0, 0), box(20, 0), box(0, 20)]) == [0, 0, 0])
        // Boxes that only touch do not overlap.
        #expect(layers([box(0, 0), box(10, 0)]) == [0, 0])
    }

    @Test func aCrystalGoesAboveEveryEarlierOneItCovers() {
        // The third covers the first two, which are apart; the fourth covers only the third.
        #expect(layers([box(0, 0), box(20, 0), box(5, 5, 20), box(22, 12)]) == [0, 0, 1, 2])
        // A later crystal apart from the stack stays in the first layer.
        #expect(layers([box(0, 0), box(5, 5), box(100, 100)]) == [0, 1, 0])
    }

    @Test func readingFurtherThanItDrawsCounts() {
        // Apart as drawn, but the second bends and blurs what lies 5 pixels beyond itself.
        let drawn = [box(0, 0), box(12, 0)]
        #expect(Gems.layers(drawn: drawn, reads: drawn) == [0, 0])
        #expect(Gems.layers(drawn: drawn, reads: [drawn[0], box(7, -5, 20, 20)]) == [0, 1])
    }

    @Test func aCrystalBehindThatReadsHereKeepsItOffTheLayersBelow() {
        // A and B overlap; B reads where C draws, so C may not go below B (Codex, second review).
        let drawn = [box(0, 0), box(5, 0), box(30, 0)]
        let reads = [drawn[0], box(5, 0, 30), drawn[2]]
        #expect(Gems.layers(drawn: drawn, reads: reads) == [0, 1, 1])
    }

    @Test func deepStacksShareTheLastLayer() {
        let stack = (0..<12).map { box(Float($0), 0) }
        let result = layers(stack)
        #expect(result.max() == Gems.maxLayers - 1)
        #expect(result.prefix(Gems.maxLayers) == ArraySlice(0..<Gems.maxLayers))
    }
}
