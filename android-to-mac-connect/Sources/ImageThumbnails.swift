import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum ImageThumbnails {
    private static let commonExtensions: Set<String> = [
        "jpg", "jpeg", "jpe", "jfif", "png", "heic", "heif", "gif", "webp", "avif",
        "tif", "tiff", "bmp", "ico", "dng",
    ]

    static func isImage(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        if commonExtensions.contains(ext) { return true }
        return !ext.isEmpty && UTType(filenameExtension: ext)?.conforms(to: .image) == true
    }

    static func phone(_ entry: PhoneEntry, in folder: PhoneFolder, backend: any PhoneBackend,
                      shouldContinue: @escaping () -> Bool) throws -> CGImage? {
        guard shouldContinue() else { return nil }
        let image: PhoneEntry
        if entry.isFolder {
            let children = try backend.entries(in: PhoneFolder(storageID: folder.storageID, objectID: entry.id))
            guard let firstImage = children.first(where: { !$0.isFolder && isImage($0.name) }) else { return nil }
            image = firstImage
        } else {
            guard isImage(entry.name) else { return nil }
            image = entry
        }
        guard shouldContinue() else { return nil }
        if let embedded = try backend.embeddedThumbnail(for: image),
           let thumbnail = decode(CGImageSourceCreateWithData(embedded as CFData, nil)) {
            return thumbnail
        }

        let limit: UInt64 = 16 * 1024 * 1024
        guard image.size > 0, image.size <= limit, shouldContinue() else { return nil }
        let path = FileManager.default.temporaryDirectory.appending(path: "usb-thumbnail-XXXXXX").path
        var template = path.utf8CString
        let file = template.withUnsafeMutableBufferPointer { buffer -> Int32 in
            guard let name = buffer.baseAddress else { return -1 }
            let descriptor = mkstemp(name)
            if descriptor >= 0, unlink(name) != 0 {
                close(descriptor)
                return -1
            }
            return descriptor
        }
        guard file >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        try backend.download(image, to: file) { count, _ in
            shouldContinue() && count <= limit + 1024
        }
        guard shouldContinue() else { return nil }
        try handle.seek(toOffset: 0)
        guard let data = try handle.read(upToCount: Int(limit) + 1), data.count <= limit else { return nil }
        return decode(CGImageSourceCreateWithData(data as CFData, nil))
    }

    private static func decode(_ source: CGImageSource?) -> CGImage? {
        guard let source else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 310,
        ] as CFDictionary)
    }
}
