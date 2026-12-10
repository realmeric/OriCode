import CoreGraphics
import Foundation
import ImageIO
import Link
import UniformTypeIdentifiers

/// A watched thread's picture as the phone gets it: no longer than `TalkPicture.edge` on its long
/// edge, turned as it was taken, as HEIC, which keeps a screenshot's transparency at half a JPEG's
/// bytes, or a drawing as PNG, its lines kept sharp. Nothing here touches the main thread.
enum PhonePicture {
    enum Source: Sendable {
        /// A file an agent read, or a sent picture kept by SentPictures.
        case file(URL)
        /// A sent picture's preview, for a message from before pictures were kept.
        case bytes(Data)
        /// A drawing already made into PNG.
        case made(Data)
    }

    /// What `TalkFold` knows of a reply's drawing: made, with its size, or refused by WebKit.
    enum Drawn: Sendable {
        case made(TalkPicture, Data)
        case refused
    }

    /// The kinds of file a Read shows as a picture.
    static let kinds: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tif", "tiff", "bmp"]

    /// Its size as published, read from its header alone.
    static func size(of source: Source) -> (width: Int, height: Int)? {
        guard let image = image(source),
              let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, [kCGImageSourceShouldCache: false] as CFDictionary) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        // Turned a quarter, by EXIF's orientations 5 to 8.
        let turned = ((properties[kCGImagePropertyOrientation] as? Int) ?? 1) >= 5
        return TalkPicture.published(width: turned ? height : width, height: turned ? width : height)
    }

    /// The bytes the phone gets.
    static func make(_ source: Source) -> Data? {
        if case .made(let png) = source { return png }
        guard let image = image(source), let picture = CGImageSourceCreateThumbnailAtIndex(image, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: TalkPicture.edge,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary) else { return nil }
        return encode(picture, as: .heic, quality: 0.75) ?? encode(picture, as: .jpeg, quality: 0.8)
    }

    /// A drawing as the transcript made it, at the Mac's pixels, as PNG, taken down to the edge
    /// when a tall one passes it.
    static func drawing(_ picture: CGImage, id: String) -> Drawn {
        var picture = picture
        let size = TalkPicture.published(width: picture.width, height: picture.height)
        if size.width != picture.width, let smaller = scaled(picture, to: size) { picture = smaller }
        guard let png = encode(picture, as: .png) else { return .refused }
        return .made(TalkPicture(id: id, width: picture.width, height: picture.height), png)
    }

    private static func image(_ source: Source) -> CGImageSource? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        return switch source {
        case .file(let url): CGImageSourceCreateWithURL(url as CFURL, options)
        case .bytes(let data), .made(let data): CGImageSourceCreateWithData(data as CFData, options)
        }
    }

    private static func encode(_ picture: CGImage, as type: UTType, quality: Double? = nil) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, picture, quality.map { [kCGImageDestinationLossyCompressionQuality: $0] as CFDictionary })
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    private static func scaled(_ picture: CGImage, to size: (width: Int, height: Int)) -> CGImage? {
        guard let context = CGContext(data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.interpolationQuality = .high
        context.draw(picture, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
        return context.makeImage()
    }
}
