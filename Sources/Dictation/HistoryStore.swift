import DictationCore
import Foundation
import Observation
import os

@MainActor @Observable final class HistoryStore {
    /// Oldest first.
    private(set) var entries: [HistoryEntry]
    let url: URL

    @ObservationIgnored private let log = Logger(subsystem: "com.hunterbohm.dictation", category: "history")

    init(url: URL = SupportFolder.url.appending(path: "history.jsonl")) {
        self.url = url
        entries = Self.load(url, log: log)
    }

    func add(_ entry: HistoryEntry) {
        entries.append(entry)
        do {
            let handle = try openForAppending()
            defer { try? handle.close() }
            let end = try handle.seekToEnd()
            if end > 0 {
                try handle.seek(toOffset: end - 1)
                if try handle.read(upToCount: 1) != Data("\n".utf8) { try handle.write(contentsOf: Data("\n".utf8)) }
            }
            try handle.write(contentsOf: entry.line)
        } catch {
            log.error("could not append to history: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// An entry the file could not give up stays in the list, so nothing looks deleted that is still on disk.
    func delete(_ id: HistoryEntry.ID) {
        guard edit({ HistoryEntry.removing(id, from: $0) }) else { return }
        entries.removeAll { $0.id == id }
    }

    func deleteAll() {
        entries = []
        try? FileManager.default.removeItem(at: url)
    }

    /// How many of `incoming` were new. Nil when they could not be saved, which leaves history as it was. One that the file
    /// already has, on a line this version can't read, is not new, and does not show here as if it were saved.
    func merge(_ incoming: [HistoryEntry]) -> Int? {
        let known = Set(entries.map(\.id)), new = incoming.filter { !known.contains($0.id) }
        guard !new.isEmpty else { return 0 }
        var saved: [HistoryEntry] = []
        guard edit({ file in
            let result = HistoryEntry.adding(new, to: file)
            saved = result.added
            return result.added.isEmpty ? file : result.file
        }) else { return nil }
        entries = HistoryEntry.merging(saved, into: entries).entries
        return saved.count
    }

    /// Changes the file as it is now, never writing it again from `entries`, which lack what this version could not read.
    /// The result takes the file's place in one step, so a crash leaves the old file or the new one. False when the file
    /// is there but can't be read, or can't be written, and then it is left alone.
    private func edit(_ change: (Data) -> Data) -> Bool {
        do {
            let file = try Self.read(url)
            let changed = change(file)
            guard changed != file else { return true }
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try changed.write(to: url, options: .atomic)
        } catch {
            log.error("could not change history: \(error.localizedDescription, privacy: .public)")
            return false
        }
        // The change is on disk by now, so a failure here does not undo it.
        do { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) } catch {
            log.error("could not make history private: \(error.localizedDescription, privacy: .public)")
        }
        return true
    }

    private func openForAppending() throws -> FileHandle {
        if !FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        return try FileHandle(forUpdating: url)
    }

    /// Empty when there is no file yet. Throws for a file that is there but can't be read, so nothing is written over it.
    private static func read(_ url: URL) throws -> Data {
        do { return try Data(contentsOf: url) } catch CocoaError.fileReadNoSuchFile { return Data() }
    }

    private static func load(_ url: URL, log: Logger) -> [HistoryEntry] {
        let data: Data
        do {
            data = try read(url)
        } catch {
            log.error("could not read history: \(error.localizedDescription, privacy: .public)")
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let lines = data.split(separator: UInt8(ascii: "\n"))
        let entries = lines.compactMap { try? decoder.decode(HistoryEntry.self, from: Data($0)) }
        if entries.count < lines.count { log.error("skipped \(lines.count - entries.count) unreadable history lines") }
        return entries.sorted { $0.date < $1.date }
    }
}
