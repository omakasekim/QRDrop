import Foundation

/// Writes received files. The name comes from the sender, so it never decides the folder and never
/// replaces a file that is already there.
public nonisolated enum ReceivedFileStore {
    /// Saves into `directory`, adding " (2)", " (3)" ... before the extension if the name is taken.
    public static func save(_ data: Data, named name: String, in directory: URL) throws -> URL {
        let clean = TransferPacket.sanitizeFileName(name)
        var stem = clean, ext = (clean as NSString).pathExtension
        if ext.isEmpty || ext.utf8.count > 32 {
            ext = ""
        } else {
            stem = (clean as NSString).deletingPathExtension
        }
        for attempt in 1...1_000 {
            var candidate = clean
            if attempt > 1 {
                let suffix = " (\(attempt))" + (ext.isEmpty ? "" : ".\(ext)")
                var base = stem
                while !base.isEmpty, base.utf8.count + suffix.utf8.count > TransferPacket.maxFileNameBytes { base.removeLast() }
                candidate = base + suffix
            }
            let url = directory.appendingPathComponent(candidate, isDirectory: false)
            do {
                try data.write(to: url, options: .withoutOverwriting)
                return url
            } catch CocoaError.fileWriteFileExists {
                continue
            }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    /// A private copy for previewing and sharing, in a folder of its own. Remove it with `removeTemporaryCopy`.
    public static func temporaryCopy(of file: TransferredFileInfo) throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("QRDrop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return try save(file.data, named: file.name, in: folder)
    }

    public static func removeTemporaryCopy(_ url: URL) {
        let folder = url.deletingLastPathComponent()
        guard folder.lastPathComponent.hasPrefix("QRDrop-") else { return }
        try? FileManager.default.removeItem(at: folder)
    }
}
