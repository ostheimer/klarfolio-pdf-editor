import Foundation
import PDFKit

/// Replaces a PDF only with a completely written, readable file.
///
/// PDFKit's own `write(to:)` must never target an existing document: on a full
/// disk it deletes the original and returns `false`, and across volumes the
/// original is briefly missing or empty (measured on macOS 26.7, see
/// `docs/internal/safe-saving.md`).
struct SafePDFWriter {
    typealias DocumentWriter = (PDFDocument, URL) -> Bool

    enum Failure: Error, Equatable {
        case destinationIsReadOnly
        case noStagingLocation
        case incompleteOutput
        case replacementFailed
    }

    /// Raw PDFKit output, replaceable in tests to simulate failures.
    var writeDocument: DocumentWriter = { $0.write(to: $1) }
    /// Atomic exchange that keeps permissions, tags and creation date.
    var replaceOriginal: (_ original: URL, _ new: URL) throws -> Void = {
        _ = try FileManager.default.replaceItemAt($0, withItemAt: $1)
    }
    var fileManager: FileManager = .default

    func write(_ document: PDFDocument, to url: URL) throws {
        // Replace the file behind a symbolic link, never the link itself.
        let destination = url.resolvingSymlinksInPath()
        let destinationExists = fileManager.fileExists(atPath: destination.path)
        if destinationExists, !fileManager.isWritableFile(atPath: destination.path) {
            throw Failure.destinationIsReadOnly
        }

        // The system's replacement directory is on the destination's volume and,
        // unlike a hidden sibling file, also permitted inside the App Sandbox.
        guard let stagingDirectory = try? fileManager.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: destination,
            create: true
        ) else {
            throw Failure.noStagingLocation
        }
        var keepsStagingDirectory = false
        defer {
            if !keepsStagingDirectory { try? fileManager.removeItem(at: stagingDirectory) }
        }

        let stagedURL = stagingDirectory.appendingPathComponent(destination.lastPathComponent)
        guard writeDocument(document, stagedURL),
              Self.synchronizeToDisk(stagedURL),
              Self.isCompletePDF(at: stagedURL, pageCount: document.pageCount) else {
            throw Failure.incompleteOutput
        }

        do {
            if destinationExists {
                try replaceOriginal(destination, stagedURL)
            } else {
                try fileManager.moveItem(at: stagedURL, to: destination)
            }
        } catch {
            restoreOriginalIfDisplaced(to: destination, after: error)
            // Never delete what may be the only remaining copy.
            keepsStagingDirectory = destinationExists && !fileManager.fileExists(atPath: destination.path)
            throw Failure.replacementFailed
        }
    }

    /// Writes a file that does not exist yet, without a staging copy elsewhere.
    func writeNew(_ document: PDFDocument, to url: URL) throws {
        guard writeDocument(document, url),
              Self.synchronizeToDisk(url),
              Self.isCompletePDF(at: url, pageCount: document.pageCount) else {
            try? fileManager.removeItem(at: url)
            throw Failure.incompleteOutput
        }
    }

    /// Without this, a power loss could leave the new name pointing to data
    /// that never reached the disk.
    static func synchronizeToDisk(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forUpdating: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.synchronize()) != nil
    }

    static func isCompletePDF(at url: URL, pageCount: Int) -> Bool {
        guard pageCount > 0,
              let written = PDFDocument(url: url),
              !written.isLocked,
              written.pageCount == pageCount else {
            return false
        }
        return (0..<pageCount).allSatisfy { written.page(at: $0) != nil }
    }

    /// `replaceItemAt` reports where it left the original if it could not
    /// finish the exchange.
    private func restoreOriginalIfDisplaced(to destination: URL, after error: Error) {
        guard !fileManager.fileExists(atPath: destination.path),
              let original = (error as NSError).userInfo["NSFileOriginalItemLocationKey"] as? URL else {
            return
        }
        try? fileManager.moveItem(at: original, to: destination)
    }
}
