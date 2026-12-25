import CoreGraphics
import Foundation
import Testing
@testable import Ohana

/// The shared timings (`Motion`) and the photo that stands in for another size of itself.
struct MotionTests {
    @Test func reduceMotionStopsWhatMovesAndKeepsFades() {
        #expect(Motion.change(reduced: false) != nil)
        #expect(Motion.change(reduced: true) == nil)
        #expect(Motion.banner(reduced: true) == Motion.fade)
        #expect(Motion.banner(reduced: false) != Motion.fade)
    }

    @Test func anotherSizeOfAPhotoStandsIn() throws {
        func image(_ side: Int) throws -> CGImage {
            let context = try #require(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                                 bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            return try #require(context.makeImage())
        }
        let server = try #require(URL(string: "https://\(UUID().uuidString).example"))
        let path = "recipes/r1_1.webp", full = RemoteImageStore.fullSize
        #expect(RemoteImageStore.standIn(server, path, for: full) == nil)
        RemoteImageStore.remember(.init(cgImage: try image(2)), RemoteImageStore.key(server, path, 200))
        RemoteImageStore.remember(.init(cgImage: try image(8)), RemoteImageStore.key(server, path, 800))
        // The largest there is, never the size asked for itself nor another photo.
        #expect(RemoteImageStore.standIn(server, path, for: full)?.width == 8)
        #expect(RemoteImageStore.standIn(server, path, for: 800)?.width == 2)
        #expect(RemoteImageStore.standIn(server, "recipes/r1_2.webp", for: full) == nil)
    }
}
