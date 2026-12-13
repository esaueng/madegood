import Foundation
import Synchronization
import WaterKit

/// The body of a `session.recording` sync record: a recording folder's files packed into one
/// deterministic byte string (docs/formats.md, "Recording container v1"). The same files
/// always pack to the same bytes, so every device that holds a recording holds the same body.
///
/// ```
/// "MGRC" | version (1) | file count (u16) | files, sorted by name:
///     name length (u8) | name (UTF-8) | size (u64) | bytes
/// ```
///
/// Only a recording's own files travel: `meta.json`, its streams (plain or gzipped) and the
/// derived `track.json.gz`. Staging files, transfer markers and anything else stay behind.
enum RecordingContainer {
    static let magic = Data("MGRC".utf8)
    static let version: UInt8 = 1

    struct File: Equatable, Sendable {
        var name: String
        var data: Data
    }

    enum Error: Swift.Error, Equatable {
        case notAContainer
        case unsupportedVersion(UInt8)
        case truncated
        /// Files out of order or repeated, trailing bytes, or no `meta.json`.
        case malformed
        /// A file a recording folder may not contain (or a name that could leave it).
        case unexpectedFile
    }

    /// Whether a file travels in the container: the recording's files and its track.
    static func carries(_ name: String) -> Bool {
        RawSessionReader.isRecordingFileName(name) || name == RecordingStore.trackFileName
    }

    /// Whether a file is part of the recording itself, as opposed to the derived track, which
    /// each device writes again from the raw files and the person's wind direction.
    static func isRaw(_ name: String) -> Bool { RawSessionReader.isRecordingFileName(name) }

    /// The files of `folder` the container carries, sorted by name.
    static func files(in folder: URL) throws -> [File] {
        let fm = FileManager.default
        let names = try fm.contentsOfDirectory(atPath: folder.path).filter(carries).sorted(by: Self.precedes)
        return try names.compactMap { name in
            let url = folder.appendingPathComponent(name)
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { return nil }
            return File(name: name, data: try Data(contentsOf: url))
        }
    }

    static func pack(folder: URL) throws -> Data {
        #if DEBUG
            packed.withLock { $0[folder.lastPathComponent, default: 0] += 1 }
        #endif
        return pack(try files(in: folder))
    }

    #if DEBUG
        /// How many times each folder (by name) was packed: tests check that a recording too
        /// large to send isn't read.
        static let packed = Mutex<[String: Int]>([:])
    #endif

    /// The length `pack(folder:)` would return, from the files' sizes on disk, without
    /// reading them.
    static func packedLength(folder: URL) throws -> Int {
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter(carries)
        var length = magic.count + 1 + 2
        for name in names {
            let values = try folder.appendingPathComponent(name).resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true else { continue }
            length += 1 + name.utf8.count + 8 + (values.fileSize ?? 0)
        }
        return length
    }

    static func pack(_ files: [File]) -> Data {
        let sorted = files.sorted { precedes($0.name, $1.name) }
        var out = Data()
        out.append(magic)
        out.append(version)
        appendBigEndian(UInt16(sorted.count), to: &out)
        for file in sorted {
            let name = Data(file.name.utf8)
            precondition(name.count <= Int(UInt8.max) && carries(file.name))
            out.append(UInt8(name.count))
            out.append(name)
            appendBigEndian(UInt64(file.data.count), to: &out)
            out.append(file.data)
        }
        return out
    }

    /// Reads a container. Rejects unknown versions, files a recording may not contain,
    /// files out of order or repeated, a container without `meta.json`, and trailing bytes.
    static func unpack(_ data: Data) throws -> [File] {
        var offset = data.startIndex
        func take(_ count: Int) throws -> Data {
            guard count >= 0, data.endIndex - offset >= count else { throw Error.truncated }
            defer { offset += count }
            return data[offset..<offset + count]
        }
        func integer<T: FixedWidthInteger>(_: T.Type) throws -> T {
            try take(MemoryLayout<T>.size).reduce(T(0)) { $0 << 8 | T($1) }
        }
        guard data.count >= magic.count, try take(magic.count) == magic else { throw Error.notAContainer }
        let version = try integer(UInt8.self)
        guard version == Self.version else { throw Error.unsupportedVersion(version) }
        let count = Int(try integer(UInt16.self))
        var files: [File] = []
        for _ in 0..<count {
            let nameLength = Int(try integer(UInt8.self))
            guard let name = String(data: try take(nameLength), encoding: .utf8), carries(name) else {
                throw Error.unexpectedFile
            }
            if let previous = files.last, !precedes(previous.name, name) { throw Error.malformed }
            let size = try integer(UInt64.self)
            guard size <= UInt64(data.count) else { throw Error.truncated }
            files.append(File(name: name, data: Data(try take(Int(size)))))
        }
        guard offset == data.endIndex, files.contains(where: { $0.name == RawFormat.metaFileName }) else {
            throw Error.malformed
        }
        return files
    }

    /// Whether two sets of files hold the same recording: the same raw files, byte for byte.
    /// The derived track may differ (another device's wind direction).
    static func sameRecording(_ a: [File], _ b: [File]) -> Bool {
        a.filter { isRaw($0.name) } == b.filter { isRaw($0.name) }
    }

    /// Byte order of the UTF-8 names, so the order never depends on locale.
    private static func precedes(_ a: String, _ b: String) -> Bool {
        Array(a.utf8).lexicographicallyPrecedes(Array(b.utf8))
    }

    private static func appendBigEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }
}
