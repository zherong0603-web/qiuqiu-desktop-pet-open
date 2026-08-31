import Foundation

struct SessionScanResult {
    let events: [LinkEvent]
    let cursors: [String: FileCursor]
    let linkAvailable: Bool
}

final class SessionScanner {
    private let queue = DispatchQueue(label: "com.oldking.qiuqiu-companion.session-scan", qos: .utility)
    private var cursors: [String: FileCursor]
    private var didBootstrapExistingFiles = false
    private var isScanning = false
    private let maximumReadSize = 512 * 1024
    private let maximumLineSize = 256 * 1024
    private let sessionsRoot: URL

    init(cursors: [String: FileCursor]) {
        self.cursors = cursors
        if let override = ProcessInfo.processInfo.environment["QIUQIU_SESSIONS_ROOT"] {
            sessionsRoot = URL(fileURLWithPath: override, isDirectory: true)
        } else {
            sessionsRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/sessions", isDirectory: true)
        }
    }

    func scan(completion: @escaping (SessionScanResult) -> Void) {
        queue.async { [weak self] in
            guard let self, !self.isScanning else { return }
            self.isScanning = true
            let result = self.performScan()
            self.isScanning = false
            DispatchQueue.main.async { completion(result) }
        }
    }

    private func performScan() -> SessionScanResult {
        let fileManager = FileManager.default
        let root = sessionsRoot
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return SessionScanResult(events: [], cursors: cursors, linkAvailable: false)
        }

        let files = sessionFiles(root: root)
        if !didBootstrapExistingFiles {
            for url in files where cursors[url.path] == nil {
                if let metadata = metadata(for: url) {
                    // Do not replay the user's existing sessions on first v2 launch.
                    cursors[url.path] = FileCursor(offset: metadata.size, inode: metadata.inode)
                }
            }
            didBootstrapExistingFiles = true
            return SessionScanResult(events: [], cursors: cursors, linkAvailable: true)
        }

        var events: [LinkEvent] = []
        var errors = 0
        for url in files {
            guard let metadata = metadata(for: url) else { errors += 1; continue }
            var cursor = cursors[url.path] ?? FileCursor(offset: 0, inode: metadata.inode)
            if cursor.inode != metadata.inode || cursor.offset > metadata.size {
                cursor = FileCursor(offset: 0, inode: metadata.inode)
            }
            guard metadata.size > cursor.offset else {
                cursors[url.path] = cursor
                continue
            }

            guard let handle = try? FileHandle(forReadingFrom: url) else { errors += 1; continue }
            do {
                try handle.seek(toOffset: cursor.offset)
                let remaining = Int(min(UInt64(maximumReadSize), metadata.size - cursor.offset))
                let chunk = try handle.read(upToCount: remaining) ?? Data()
                try handle.close()
                consume(chunk, cursor: &cursor, events: &events)
                cursors[url.path] = cursor
            } catch {
                try? handle.close()
                errors += 1
            }
        }
        events.sort { $0.at < $1.at }
        return SessionScanResult(events: events, cursors: cursors, linkAvailable: errors < 3)
    }

    private func consume(_ chunk: Data, cursor: inout FileCursor, events: inout [LinkEvent]) {
        guard !chunk.isEmpty else { return }
        var start = chunk.startIndex

        if cursor.discardingOversizedLine == true {
            guard let newline = chunk.firstIndex(of: 10) else {
                cursor.offset += UInt64(chunk.count)
                return
            }
            let consumed = chunk.distance(from: chunk.startIndex, to: chunk.index(after: newline))
            cursor.offset += UInt64(consumed)
            cursor.discardingOversizedLine = false
            start = chunk.index(after: newline)
        }

        guard start < chunk.endIndex else { return }
        var lineStart = start
        var lastCompleteOffset = chunk.distance(from: chunk.startIndex, to: start)
        for index in chunk.indices where index >= start && chunk[index] == 10 {
            let line = chunk[lineStart..<index]
            if line.count <= maximumLineSize,
               let event = MetadataScanner.event(from: Data(line)) {
                events.append(event)
            }
            lineStart = chunk.index(after: index)
            lastCompleteOffset = chunk.distance(from: chunk.startIndex, to: lineStart)
        }

        if lastCompleteOffset > chunk.distance(from: chunk.startIndex, to: start) {
            cursor.offset += UInt64(lastCompleteOffset - chunk.distance(from: chunk.startIndex, to: start))
        } else if chunk.count >= maximumReadSize {
            // A single JSONL record exceeded the privacy-safe parser budget. Skip it
            // without retaining its body, then resume at the next newline.
            cursor.offset += UInt64(chunk.count)
            cursor.discardingOversizedLine = true
        }
    }

    private func sessionFiles(root: URL) -> [URL] {
        let calendar = Calendar.current
        let dates = [Date(), calendar.date(byAdding: .day, value: -1, to: Date())!]
        return dates.flatMap { date -> [URL] in
            let components = calendar.dateComponents([.year, .month, .day], from: date)
            let directory = root.appendingPathComponent(String(
                format: "%04d/%02d/%02d",
                components.year ?? 0,
                components.month ?? 0,
                components.day ?? 0
            ))
            return ((try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            )) ?? []).filter { $0.pathExtension == "jsonl" }
        }.sorted { $0.path < $1.path }
    }

    private func metadata(for url: URL) -> (size: UInt64, inode: UInt64)? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else { return nil }
        let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        return (size.uint64Value, inode)
    }
}
