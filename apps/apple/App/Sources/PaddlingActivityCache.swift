import Foundation
import WaterKit

/// The motion evidence of paddling recordings (`PaddlingActivity`), cached so History can
/// replay moving time as session detail does without reading the motion stream (tens of MB
/// per hour) on every launch. Kept beside the trims, outside the recording folders, so
/// sharing a recording never carries it. An entry is used only for the same recording files
/// and analyzer version; anything else is detected afresh.
struct PaddlingActivityCache: Sendable {
    let directory: URL

    private struct Entry: Codable {
        var key: String
        var activity: PaddlingActivity
    }

    static func key(for revision: [RawSessionReader.FileRevision]) -> String {
        "\(SessionReplay.analyzerVersion)|\(String(describing: revision))"
    }

    private func url(sessionId: UUID) -> URL {
        directory.appendingPathComponent("\(sessionId.uuidString.lowercased()).json")
    }

    func activity(sessionId: UUID, revision: [RawSessionReader.FileRevision]) -> PaddlingActivity? {
        guard let data = try? Data(contentsOf: url(sessionId: sessionId)),
            let entry = try? JSONDecoder().decode(Entry.self, from: data), entry.key == Self.key(for: revision)
        else { return nil }
        return entry.activity
    }

    func save(_ activity: PaddlingActivity, sessionId: UUID, revision: [RawSessionReader.FileRevision]) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(Entry(key: Self.key(for: revision), activity: activity))
            try data.write(to: url(sessionId: sessionId), options: .atomic)
        } catch {
            // Only a cache: the next analysis detects it again.
            print("PaddlingActivityCache: could not save: \(error)")
        }
    }

    func remove(sessionId: UUID) {
        try? FileManager.default.removeItem(at: url(sessionId: sessionId))
    }
}
