import CryptoKit
import Foundation
import os

/// The speech models, kept in Application Support/Portal/SpeechModels. They're too big to ship
/// in every update (730 MB), so they're fetched once: copied from Toasty when it's installed
/// (an APFS clone, so no extra disk), else downloaded from Hugging Face at a pinned revision
/// and checked against its sha256. Nothing else is ever downloaded, and no audio leaves the Mac.
nonisolated enum SpeechModels {
    private static let log = Logger(subsystem: "com.martyvasquez.portal", category: "speech")

    enum Failure: Error, CustomStringConvertible {
        case missing(String)
        case wrongSize(String, expected: Int, found: Int)
        case checksum(String)
        case download(String)

        var description: String {
            switch self {
            case .missing(let file): "The speech model \(file) isn't installed."
            case .wrongSize(let file, let expected, let found):
                "The speech model \(file) is damaged (\(found) bytes, expected \(expected))."
            case .checksum(let file): "The downloaded speech model \(file) didn't match its checksum."
            case .download(let reason): "The speech model couldn't be downloaded: \(reason)"
            }
        }
    }

    static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Portal", isDirectory: true)
            .appendingPathComponent(DictationConfig.modelsFolder, isDirectory: true)
    }

    /// Toasty's bundled copy, when Toasty is installed.
    static var toastyFolder: URL? {
        let candidates = ["/Applications/Toasty.app", NSHomeDirectory() + "/Applications/Toasty.app"]
        return candidates.lazy
            .map { URL(fileURLWithPath: $0).appendingPathComponent("Contents/Resources/\(DictationConfig.modelsFolder)") }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Only the size is checked here (hashing 730 MB at every launch would cost seconds); the
    /// full checksum is checked when a model is installed.
    static func url(for model: DictationConfig.BundledModel, in folder: URL = folder) throws -> URL {
        let url = folder.appendingPathComponent(model.file)
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int else {
            throw Failure.missing(model.file)
        }
        guard size == model.bytes else { throw Failure.wrongSize(model.file, expected: model.bytes, found: size) }
        return url
    }

    static var installed: Bool {
        DictationConfig.models.allSatisfy { (try? url(for: $0)) != nil }
    }

    static var installedBytes: Int {
        DictationConfig.models.reduce(0) { total, model in
            total + (((try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(model.file).path))?[.size] as? Int) ?? 0)
        }
    }

    static func remove() {
        for model in DictationConfig.models {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(model.file))
        }
    }

    /// Installs whatever is missing. `progress` gets 0…1 of the bytes still to fetch.
    static func install(progress: @escaping @Sendable (Double) -> Void) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let missing = DictationConfig.models.filter { (try? url(for: $0)) == nil }
        let total = Double(missing.reduce(0) { $0 + $1.bytes })
        var done = 0.0
        for model in missing {
            let destination = folder.appendingPathComponent(model.file)
            try? FileManager.default.removeItem(at: destination)
            if let toasty = toastyFolder?.appendingPathComponent(model.file),
               (try? url(for: model, in: toasty.deletingLastPathComponent())) != nil,
               (try? FileManager.default.copyItem(at: toasty, to: destination)) != nil {
                log.info("speech model \(model.file, privacy: .public) copied from Toasty")
            } else {
                let base = done
                try await download(model, to: destination) { fraction in
                    progress(total > 0 ? (base + fraction * Double(model.bytes)) / total : 1)
                }
            }
            done += Double(model.bytes)
            progress(total > 0 ? done / total : 1)
        }
    }

    private static func download(_ model: DictationConfig.BundledModel, to destination: URL,
                                 progress: @escaping @Sendable (Double) -> Void) async throws {
        log.info("downloading \(model.file, privacy: .public) from \(model.repo, privacy: .public)")
        // A classic download task, not `session.download(from:)`: the async form never calls
        // the delegate's progress method, so the indicator sat empty for the whole 730 MB.
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let temporary = destination.appendingPathExtension("part")
        try? FileManager.default.removeItem(at: temporary)
        defer { try? FileManager.default.removeItem(at: temporary) }
        var observation: NSKeyValueObservation?
        defer { observation?.invalidate() }
        let status: Int = try await withCheckedThrowingContinuation { continuation in
            let task = session.downloadTask(with: model.downloadURL) { location, response, error in
                if let error { return continuation.resume(throwing: Failure.download(error.localizedDescription)) }
                // The system deletes `location` when this returns: keep it first.
                guard let location, (try? FileManager.default.moveItem(at: location, to: temporary)) != nil else {
                    return continuation.resume(throwing: Failure.download("the download couldn't be saved"))
                }
                continuation.resume(returning: (response as? HTTPURLResponse)?.statusCode ?? 0)
            }
            observation = task.observe(\.countOfBytesReceived) { task, _ in
                progress(min(1, Double(task.countOfBytesReceived) / Double(model.bytes)))
            }
            task.resume()
        }
        guard status == 200 else { throw Failure.download("the server answered \(status)") }
        let size = ((try? FileManager.default.attributesOfItem(atPath: temporary.path))?[.size] as? Int) ?? 0
        guard size == model.bytes else {
            throw Failure.wrongSize(model.file, expected: model.bytes, found: size)
        }
        guard try sha256(temporary) == model.sha256 else { throw Failure.checksum(model.file) }
        try FileManager.default.moveItem(at: temporary, to: destination)
    }

    private static func sha256(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
