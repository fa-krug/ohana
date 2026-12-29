import ImageIO
import SwiftUI
#if canImport(UIKit)
import UIKit
typealias PlatformImage = UIImage
#else
import AppKit
typealias PlatformImage = NSImage
#endif

/// An image from the Ohana server (recipe photos, member photos under /api/images/…), fetched
/// with the device's token: `AsyncImage` can't send one. Decoded off the main thread at most
/// `maxPixelSize` on its long side (a small one is asked for
/// small: `RemoteImageStore.sizes`), kept in memory for the session and its file on the device
/// (`RemoteImageStore`: the paths name a version, so a kept file never goes stale). One already
/// in memory shows at once, without its placeholder first; another size of the same photo in memory
/// stands in until the right one is there (a recipe's page opened from its card). One that has to be
/// read or loaded fades in.
struct RemoteImage<Placeholder: View>: View {
    @Environment(AppModel.self) private var app
    let path: String?
    var contentMode: ContentMode = .fill
    var maxPixelSize: Int = RemoteImageStore.fullSize
    @ViewBuilder var placeholder: Placeholder
    @State private var loaded: (key: String, image: CGImage)?

    var body: some View {
        let key = key
        let image = key.flatMap { key in
            loaded?.key == key ? loaded?.image : RemoteImageStore.memory(key) ?? standIn
        }
        Group {
            if let image {
                shown(Image(decorative: image, scale: 1).resizable())
                    .transition(.opacity)
            } else {
                placeholder
                    .transition(.opacity)
            }
        }
        .task(id: key) { await load(key) }
    }

    /// Filling, the photo is cut to the room it's given and never takes more: a `.fill` image is as
    /// large as it's drawn, and a wide photo made a recipe's page wider than the screen.
    @ViewBuilder private func shown(_ image: Image) -> some View {
        if contentMode == .fill {
            Color.clear.overlay { image.scaledToFill() }.clipped()
        } else {
            image.scaledToFit()
        }
    }

    private var key: String? {
        guard let path, let client = app.client else { return nil }
        return RemoteImageStore.key(client.baseURL, path, maxPixelSize)
    }

    /// Another size of the photo that is in memory already.
    private var standIn: CGImage? {
        guard let path, let client = app.client else { return nil }
        return RemoteImageStore.standIn(client.baseURL, path, for: maxPixelSize)
    }

    /// What was read or loaded shows: faded in over the placeholder.
    private func show(_ image: CGImage, _ key: String) {
        withAnimation(Motion.fade) { loaded = (key, image) }
    }

    private func load(_ key: String?) async {
        guard let key, let path, let client = app.client else { loaded = nil; return }
        if let image = RemoteImageStore.memory(key) { loaded = (key, image); return }
        let size = RemoteImageStore.size(for: maxPixelSize)
        let file = client.cache.map { RemoteImageStore.file($0, path: path, size: size) }
        // The full photo, when it's here already, does for a small one too.
        let files = [file, size == nil ? nil : client.cache.map { RemoteImageStore.file($0, path: path) }]
        for file in files.compactMap(\.self) {
            guard let image = await RemoteImageStore.decode(file: file, maxPixelSize: maxPixelSize) else { continue }
            RemoteImageStore.remember(image, key)
            show(image.cgImage, key)
            return
        }
        let request = client.request(.get, path, query: ["size": size.map(String.init)])
        guard let (data, _) = try? await client.data(for: request),
              let image = await RemoteImageStore.decode(data, keepingAt: file, maxPixelSize: maxPixelSize),
              !Task.isCancelled else { return }
        RemoteImageStore.remember(image, key)
        show(image.cgImage, key)
    }
}

extension RemoteImage where Placeholder == Color {
    init(path: String?, contentMode: ContentMode = .fill, maxPixelSize: Int = RemoteImageStore.fullSize) {
        self.init(path: path, contentMode: contentMode, maxPixelSize: maxPixelSize) { Color.secondary.opacity(0.12) }
    }
}

/// Where `RemoteImage` keeps what it loaded: the decoded images in memory, the files under the
/// server's `ResponseCache` folder (`images/`, cleared with it on sign out and a new pairing).
nonisolated enum RemoteImageStore {
    /// The server's photos are at most 1024 px (recipes; members' 512).
    static let fullSize = 1024
    /// The smaller ones the server makes of a photo (`?size=`, the long side); an older server
    /// ignores it and sends the full photo.
    static let sizes = [200, 800]

    /// The smallest of `sizes` that has `maxPixelSize`; nil: the full photo.
    static func size(for maxPixelSize: Int) -> Int? {
        sizes.first { $0 >= maxPixelSize }
    }

    /// A decoded image, handed from the decoding thread to the view.
    struct Decoded: @unchecked Sendable {
        let cgImage: CGImage
    }

    private final class Entry {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    private nonisolated(unsafe) static let cache: NSCache<NSString, Entry> = {
        let cache = NSCache<NSString, Entry>()
        cache.countLimit = 300
        // About 300 MB of decoded pixels at most.
        cache.totalCostLimit = 300 << 20
        return cache
    }()

    static func key(_ server: URL, _ path: String, _ size: Int) -> String {
        "\(server.absoluteString)|\(path)|\(size)"
    }

    static func memory(_ key: String) -> CGImage? {
        cache.object(forKey: key as NSString)?.image
    }

    /// The same photo in memory at another size the app shows it in, the largest first.
    static func standIn(_ server: URL, _ path: String, for size: Int) -> CGImage? {
        ([fullSize] + sizes.reversed()).lazy.filter { $0 != size }
            .compactMap { memory(key(server, path, $0)) }.first
    }

    static func remember(_ image: Decoded, _ key: String) {
        let image = image.cgImage
        cache.setObject(Entry(image), forKey: key as NSString, cost: image.bytesPerRow * image.height)
    }

    /// Where a photo is kept; `size`: one of the smaller ones, beside the full photo.
    static func file(_ cache: ResponseCache, path: String, size: Int? = nil) -> URL {
        let name = String(path.map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_" ? $0 : "-" })
        return cache.directory.appending(path: "images/\(size.map { "\($0)-" } ?? "")\(name)")
    }

    /// The kept file, decoded; nil without one.
    @concurrent
    static func decode(file: URL, maxPixelSize: Int) async -> Decoded? {
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return nil }
        return decoded(data, maxPixelSize: maxPixelSize)
    }

    /// A loaded image, decoded, and its file kept at `file` when it decodes.
    @concurrent
    static func decode(_ data: Data, keepingAt file: URL?, maxPixelSize: Int) async -> Decoded? {
        guard let image = decoded(data, maxPixelSize: maxPixelSize) else { return nil }
        if let file {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
        return image
    }

    /// Decoded now (not when first drawn, on the main thread), upright, at most `maxPixelSize`.
    private static func decoded(_ data: Data, maxPixelSize: Int) -> Decoded? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map(Decoded.init)
    }
}
