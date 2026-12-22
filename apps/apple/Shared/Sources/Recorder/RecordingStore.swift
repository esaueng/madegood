import Foundation
import WaterKit

/// Where raw recordings live on this device: `Documents/Recordings/<sessionId>/`.
enum RecordingStore {
    static var demoNamespace: UUID? { demoNamespace(arguments: ProcessInfo.processInfo.arguments) }

    /// The isolated demo library a launch with these arguments uses (`-demoHistory` or
    /// `-demoMoments` with `-demoHistoryNamespace <uuid>` in a Debug build), or nil for the
    /// real one.
    static func demoNamespace(arguments: [String]) -> UUID? {
        #if DEBUG
            if arguments.contains("-demoHistory") || arguments.contains("-demoMoments"),
                let index = arguments.firstIndex(of: "-demoHistoryNamespace"),
                arguments.indices.contains(index + 1)
            {
                return UUID(uuidString: arguments[index + 1])
            }
        #endif
        return nil
    }

    static var root: URL {
        #if DEBUG && os(iOS)
            if let demo = DemoOffWater.storage {
                return demo.appendingPathComponent("Recordings", isDirectory: true)
            }
        #endif
        if let demoNamespace {
            let documents = recordingsRoot.deletingLastPathComponent()
            return documents.appendingPathComponent("DemoHistory", isDirectory: true)
                .appendingPathComponent(demoNamespace.uuidString, isDirectory: true)
        }
        return recordingsRoot
    }

    /// Watch transfers always land in the normal library, even during a demo.
    static var recordingsRoot: URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documents.appendingPathComponent("Recordings", isDirectory: true)
    }

    /// The track v1 file the phone writes next to a finished raw recording.
    static let trackFileName = "track.json.gz"

    static func folder(for sessionId: UUID) -> URL {
        root.appendingPathComponent(sessionId.uuidString.lowercased(), isDirectory: true)
    }

    /// File names a recording folder may contain (used to validate transferred files).
    static func isRecordingFileName(_ name: String) -> Bool {
        RawSessionReader.isRecordingFileName(name)
    }

    struct Entry: Identifiable, Hashable, Sendable {
        var id: URL { folder }
        var folder: URL
        var meta: RawFormat.Meta?
        var revision: [RawSessionReader.FileRevision]

        var startedAt: Date? { meta.map { Date(timeIntervalSince1970: $0.startedAt) } }
        var duration: TimeInterval? { meta?.elapsed }
    }

    /// All recordings, newest first.
    static func list() -> [Entry] {
        list(in: root)
    }

    /// The recordings in `directory`, newest first.
    static func list(in directory: URL) -> [Entry] {
        let fm = FileManager.default
        let folders = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { folder -> Entry? in
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                return nil
            }
            return entry(in: folder)
        }
        .sorted { ($0.startedAt ?? .distantPast) > ($1.startedAt ?? .distantPast) }
    }

    private static let transferManifestName = ".watch-transfer.json"

    static func transferManifest(in folder: URL) -> [String: Int64]? {
        let url = folder.appendingPathComponent(transferManifestName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode([String: Int64].self, from: data)
    }

    static func hasTransferManifest(_ expected: [String: Int64]?, in folder: URL) -> Bool {
        guard let stored = transferManifest(in: folder) else { return false }
        return expected.map { stored == $0 } ?? true
    }

    static func saveTransferManifest(_ expected: [String: Int64]?, metaSize: Int64?, in folder: URL) throws {
        // An older sender has no way to prove which optional streams exist. Keep its
        // data staged until a watch update sends the complete list.
        if expected == nil, transferManifest(in: folder) != nil { return }
        let files = expected ?? [:]
        if let expected {
            guard let metaSize, expected[RawFormat.metaFileName] == metaSize,
                expected.allSatisfy({ isRecordingFileName($0.key) && $0.value >= 0 })
            else { throw CocoaError(.fileReadCorruptFile) }
        }
        let url = folder.appendingPathComponent(transferManifestName)
        try JSONEncoder().encode(files).write(to: url, options: .atomic)
    }

    static func entry(in folder: URL) -> Entry {
        let revision = RawSessionReader.revision(of: folder)
        let meta = try? RawSessionReader.readMeta(folder: folder)
        let marker = folder.appendingPathComponent(transferManifestName)
        let fm = FileManager.default
        if fm.fileExists(atPath: marker.path) {
            guard let manifest = transferManifest(in: folder),
                let stored = RecordingTransfer.recordingFiles(in: folder),
                RecordingTransfer.isDelivered(local: manifest, phone: stored)
            else { return Entry(folder: folder, meta: nil, revision: revision) }
        } else if meta?.device.kind == "watch", meta?.endedAt != nil, !TransferParts.held(in: folder).isEmpty {
            // An older watch carries no manifest. Known partial files still block visibility.
            return Entry(folder: folder, meta: nil, revision: revision)
        }
        return Entry(folder: folder, meta: meta, revision: revision)
    }

    /// Prefix of the staging copies `RecordingTransfer` writes before moving a file into place.
    static let stagingPrefix = ".incoming-"

    /// Deletes staging copies left by a transfer that was interrupted (for example by the app
    /// being stopped), or by a stream repair (`RawStreamRepair`). Call at launch, before
    /// transfers and recovery start. They are never part of a
    /// recording, and one from before raw format 2 may hold device uptime.
    static func removeStaleStagingFiles(in root: URL = recordingsRoot) {
        let fm = FileManager.default
        for folder in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(stagingPrefix) {
                try? fm.removeItem(at: folder.appendingPathComponent(name))
            }
            RawStreamRepair.removeLeftovers(in: folder)
        }
    }

    static func delete(_ entry: Entry) throws {
        try FileManager.default.removeItem(at: entry.folder)
    }
}
