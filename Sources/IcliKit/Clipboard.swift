import Foundation
import IcliSystem
import UIKit

#if !os(tvOS)
private let noClipboardText = "Clipboard text is unavailable to this process."
private func generalPasteboard() throws -> UIPasteboard {
    guard let pb = UIPasteboard(name: .general, create: false) else { throw IcliError.unavailable("The system clipboard is unavailable to this process.") }
    return pb
}
private func updateClipboard(_ message: String, _ apply: (UIPasteboard, Int) -> Bool) throws -> [String: Any] {
    let pb = try generalPasteboard(), before = pb.changeCount
    guard apply(pb, before) else { throw IcliError.unavailable(message) }
    return try clipboardInfo()
}
private func pixelSize(_ i: UIImage) -> CGSize { CGSize(width: (i.size.width * i.scale).rounded(), height: (i.size.height * i.scale).rounded()) }

public func clipboardText() throws -> [String: Any] {
    let pb = try generalPasteboard()
    guard let text = pb.string ?? (pb.numberOfItems == 0 ? "" : nil) else { throw IcliError.unavailable(noClipboardText) }
    return ["text": text, "method": "uipasteboard"]
}

public func clipboardInfo() throws -> [String: Any] {
    let pb = try generalPasteboard(), text = pb.hasStrings ? pb.string : nil
    guard text != nil || !pb.hasStrings else { throw IcliError.unavailable(noClipboardText) }
    let hasImage = pb.hasImages
    var result: [String: Any] = [
        "text": text ?? "", "method": "uipasteboard", "change_count": pb.changeCount,
        "types": pb.types, "items": pb.numberOfItems, "has_text": text != nil, "has_image": hasImage,
    ]
    // Reading pb.image decodes it, so skip unless the pasteboard reports one.
    if hasImage, let image = pb.image {
        let px = pixelSize(image)
        result["image"] = ["width": Int(px.width), "height": Int(px.height), "scale": Double(image.scale)]
    }
    return result
}

public func clipboardInfo(imageOutput: String?) throws -> [String: Any] {
    var result = try clipboardInfo()
    guard let imageOutput else { return result }
    guard let png = try clipboardImagePNG() else { throw IcliError.failed("The clipboard holds no image to write.") }
    try png.write(to: URL(fileURLWithPath: imageOutput), options: .atomic)
    result["image_path"] = imageOutput; result["image_bytes"] = png.count
    return result
}

public func clipboardImagePNG() throws -> Data? {
    let pb = try generalPasteboard()
    guard pb.hasImages, let image = pb.image else { return nil }
    guard let png = image.pngData() else { throw IcliError.failed("The clipboard image could not be encoded as PNG.") }
    return png
}

public func setClipboard(_ text: String) throws -> [String: Any] {
    try updateClipboard("The device did not apply the clipboard change.") { $0.string = text; return $0.string == text && $0.changeCount != $1 }
}
public func setClipboardImage(_ data: Data) throws -> [String: Any] {
    guard let image = UIImage(data: data), image.size.width > 0, image.size.height > 0 else {
        throw IcliError.failed("The image data is not a PNG, JPEG or HEIC image this device can decode.")
    }
    return try updateClipboard("The device did not apply the clipboard image.") {
        $0.image = image; return $0.changeCount != $1 && $0.hasImages && $0.image.map(pixelSize) == pixelSize(image)
    }
}
#else
// tvOS has no UIPasteboard.
private func noClipboard() -> IcliError { .unavailable("tvOS has no system clipboard.") }
public func clipboardText() throws -> [String: Any] { throw noClipboard() }
public func clipboardInfo() throws -> [String: Any] { throw noClipboard() }
public func clipboardInfo(imageOutput: String?) throws -> [String: Any] { throw noClipboard() }
public func clipboardImagePNG() throws -> Data? { throw noClipboard() }
public func setClipboard(_ text: String) throws -> [String: Any] { throw noClipboard() }
public func setClipboardImage(_ data: Data) throws -> [String: Any] { throw noClipboard() }
#endif
