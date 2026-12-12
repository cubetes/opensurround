import SwiftUI
import Testing
@testable import Surround

@MainActor
struct UISnapshotsTests {
    @Test func renderReturnsARealImageAtTwoTimesTheSize() throws {
        let rep = try #require(UISnapshots.render(Text("Hello").frame(width: 200, height: 100), size: CGSize(width: 200, height: 100), appearance: .aqua))
        #expect(rep.pixelsWide == 400 && rep.pixelsHigh >= 200)   // the frame view adds the title bar above the 100 pt of content
        let data = try #require(rep.bitmapData)
        let n = rep.bytesPerRow * rep.pixelsHigh
        #expect((1..<n).contains { data[$0] != data[0] })   // not one flat colour
    }

    @Test func sampleModelHasTheDesignsRoom() {
        let m = AppModel(sample: UISnapshots.sample())
        #expect(m.playing.count == 4 && m.totalDelayMs == 309 && m.settings.scene == .film && m.stuttering == ["onyx": 6])
    }
}
