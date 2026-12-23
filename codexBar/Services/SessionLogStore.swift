import Foundation

final class SessionLogStore: @unchecked Sendable {
    static let shared = SessionLogStore()
    static let unknownModelID = "unknown"

    private static let skippedTopLevelLineTypes: Set<String> = ["response_item"]
    private static let topLevelTypeKey = Data("type".utf8)

    enum TaskLifecycleState: String, Codable, Equatable {
        case running
        case completed
    }

    struct SessionLifecycleRecord: Codable, Equatable {
        let id: String
        let startedAt: Date
        let lastActivityAt: Date
        let isArchived: Bool
        let taskLifecycleState: TaskLifecycleState?
    }

    private struct FileFingerprint: Codable, Equatable {
        let fileSize: Int
        let modificationDate: Date
        // 旧缓存没有文件身份时仍可解码，但下次读取必须重新解析。
        let fileSystemNumber: UInt64?
        let fileNumber: UInt64?
    }

    private struct CachedSessionLifecycleRecord: Codable {
        let fingerprint: FileFingerprint
        let record: SessionLifecycleRecord?
        /// Parser state at the last complete line, so an appended rollout file resumes instead of re-reading from byte 0.
        var resumeState: SessionLifecycleResumeState? = nil
    }

    private struct SessionLifecycleResumeState: Codable, Equatable {
        let parsedBytes: Int
        let sessionID: String?
        let sessionDate: Date?
        let taskLifecycleState: TaskLifecycleState?
    }

    private let fileManager: FileManager
    private let codexRootURL: URL
    private let queue = DispatchQueue(label: "lzl.codexbar.session-log-store", qos: .utility)
    private var sessionLifecycleCache: [URL: CachedSessionLifecycleRecord] = [:]
    /// The running-thread refresh asks for a handful of session ids every few seconds; re-walking every
    /// year/month/day directory each time dominated its cost. Paths (not URLs) are kept so each lookup
    /// builds a fresh URL and never reads stale cached resource values.
    private var lifecycleFileListPaths: [String] = []
    private var lifecycleFileListScannedAt: TimeInterval?
    private let lifecycleFileListMaxAge: TimeInterval = 60

    init(fileManager: FileManager = .default, codexRootURL: URL = CodexPaths.codexRoot) {
        self.fileManager = fileManager
        self.codexRootURL = codexRootURL
    }

    func currentSessionLifecycleRecords(
        matchingSessionIDs: Set<String>? = nil
    ) -> [SessionLifecycleRecord] {
        guard matchingSessionIDs?.isEmpty != true else { return [] }

        return self.reduceSessionLifecycle(
            into: [SessionLifecycleRecord](),
            matchingSessionIDs: matchingSessionIDs
        ) { result, record in
            result.append(record)
        }
        .filter { $0.isArchived == false }
    }

    private func reduceSessionLifecycle<Result>(
        into initialResult: Result,
        matchingSessionIDs: Set<String>?,
        _ update: (inout Result, SessionLifecycleRecord) -> Void
    ) -> Result {
        self.queue.sync {
            var result = initialResult
            self.reduceCachedSessionLifecycleLocked(
                into: &result,
                matchingSessionIDs: matchingSessionIDs
            ) { partialResult, cached in
                if let record = cached.record {
                    update(&partialResult, record)
                }
            }
            return result
        }
    }

    private func reduceCachedSessionLifecycleLocked<Result>(
        into result: inout Result,
        matchingSessionIDs: Set<String>?,
        _ update: (inout Result, CachedSessionLifecycleRecord) -> Void
    ) {
        let files = self.lifecycleSessionFiles(matchingSessionIDs: matchingSessionIDs)
        var nextLifecycleCache: [URL: CachedSessionLifecycleRecord] = [:]
        nextLifecycleCache.reserveCapacity(files.count)

        for fileURL in files {
            autoreleasepool {
                if let matchingSessionIDs,
                   self.matchesSessionLifecycleFilter(
                        fileURL: fileURL,
                        sessionIDs: matchingSessionIDs
                   ) == false {
                    return
                }

                guard let fingerprint = self.fingerprint(for: fileURL) else { return }

                if let cached = self.sessionLifecycleCache[fileURL], cached.fingerprint == fingerprint {
                    nextLifecycleCache[fileURL] = cached
                    update(&result, cached)
                    return
                }

                let cached = self.parseSessionLifecycle(
                    fileURL,
                    fingerprint: fingerprint,
                    resumingFrom: self.sessionLifecycleCache[fileURL].flatMap {
                        self.resumableLifecycleState(cached: $0, current: fingerprint)
                    }
                )
                nextLifecycleCache[fileURL] = cached
                update(&result, cached)
            }
        }

        if matchingSessionIDs == nil {
            self.sessionLifecycleCache = nextLifecycleCache
        } else {
            // A filtered pass only visited the requested files; keep the rest so they stay resumable.
            self.sessionLifecycleCache.merge(nextLifecycleCache) { _, next in next }
        }
    }

    private func lifecycleSessionFiles(matchingSessionIDs: Set<String>?) -> [URL] {
        let now = ProcessInfo.processInfo.systemUptime
        if let matchingSessionIDs,
           let scannedAt = self.lifecycleFileListScannedAt,
           now - scannedAt < self.lifecycleFileListMaxAge {
            let candidates = self.lifecycleFileListPaths.filter { path in
                let filename = (path as NSString).lastPathComponent
                return matchingSessionIDs.contains { filename.contains($0) }
            }
            // A brand-new thread has no file in the cached list yet; fall through to a fresh walk.
            let coversAllIDs = matchingSessionIDs.allSatisfy { sessionID in
                candidates.contains { ($0 as NSString).lastPathComponent.contains(sessionID) }
            }
            if coversAllIDs {
                return candidates.map { URL(fileURLWithPath: $0) }
            }
        }

        let files = self.sessionFiles()
        self.lifecycleFileListPaths = files.map(\.path)
        self.lifecycleFileListScannedAt = now
        return self.lifecycleFileListPaths.map { URL(fileURLWithPath: $0) }
    }

    private func resumableLifecycleState(
        cached: CachedSessionLifecycleRecord,
        current: FileFingerprint
    ) -> SessionLifecycleResumeState? {
        guard let resumeState = cached.resumeState,
              resumeState.parsedBytes > 0,
              let fileSystemNumber = cached.fingerprint.fileSystemNumber,
              let fileNumber = cached.fingerprint.fileNumber,
              current.fileSystemNumber == fileSystemNumber,
              current.fileNumber == fileNumber,
              current.fileSize > cached.fingerprint.fileSize,
              current.fileSize >= resumeState.parsedBytes,
              current.modificationDate >= cached.fingerprint.modificationDate else {
            return nil
        }
        return resumeState
    }

    private func matchesSessionLifecycleFilter(
        fileURL: URL,
        sessionIDs: Set<String>
    ) -> Bool {
        let filename = fileURL.lastPathComponent
        return sessionIDs.contains { filename.contains($0) }
    }

    private func sessionFiles() -> [URL] {
        let root = codexRootURL.appendingPathComponent("sessions", isDirectory: true)
        guard let entries = fileManager.enumerator(at: root, includingPropertiesForKeys: nil,
                                                    options: [.skipsHiddenFiles]) else { return [] }
        return entries.compactMap { item in
            guard let url = item as? URL, url.pathExtension == "jsonl" else { return nil }
            return url
        }
    }

    private func fingerprint(for fileURL: URL) -> FileFingerprint? {
        guard let attributes = try? self.fileManager.attributesOfItem(atPath: fileURL.path),
              attributes[.type] as? FileAttributeType == .typeRegular else { return nil }

        let modificationDate = attributes[.modificationDate] as? Date ?? .distantPast
        let normalizedModificationTime = (
            modificationDate.timeIntervalSince1970 * 1_000
        ).rounded() / 1_000
        return FileFingerprint(
            fileSize: (attributes[.size] as? NSNumber)?.intValue ?? 0,
            modificationDate: Date(timeIntervalSince1970: normalizedModificationTime),
            fileSystemNumber: (attributes[.systemNumber] as? NSNumber)?.uint64Value,
            fileNumber: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
        )
    }

    private func parseSessionLifecycle(
        _ fileURL: URL,
        fingerprint: FileFingerprint,
        resumingFrom resumeState: SessionLifecycleResumeState? = nil
    ) -> CachedSessionLifecycleRecord {
        var sessionID = resumeState?.sessionID
        var sessionDate = resumeState?.sessionDate
        var taskLifecycleState = resumeState?.taskLifecycleState

        let consume: (String?) -> Void = { line in
            guard let line else { return }
            self.consumeSessionMetadata(in: line, sessionID: &sessionID, sessionDate: &sessionDate)
            self.consumeTaskLifecycle(in: line, taskLifecycleState: &taskLifecycleState)
        }
        var scan = self.enumerateCompleteLines(
            in: fileURL,
            fromOffset: resumeState?.parsedBytes ?? 0,
            handleLine: consume
        )
        if scan == nil, resumeState != nil {
            // The resume anchor no longer sits on a line boundary (file rewritten): start over.
            sessionID = nil
            sessionDate = nil
            taskLifecycleState = nil
            scan = self.enumerateCompleteLines(in: fileURL, fromOffset: 0, handleLine: consume)
        }
        let didRead = scan != nil
        let nextResumeState = scan.map {
            SessionLifecycleResumeState(
                parsedBytes: $0.parsedBytes,
                sessionID: sessionID,
                sessionDate: sessionDate,
                taskLifecycleState: taskLifecycleState
            )
        }
        // An unterminated final line still counts for this record, but not for the resume state.
        if let trailingLine = scan?.trailingLine, trailingLine.isEmpty == false {
            self.emitLine(from: trailingLine[trailingLine.startIndex..<trailingLine.endIndex], handleLine: consume)
        }

        let record: SessionLifecycleRecord?
        if didRead,
           let startedAt = sessionDate {
            record = SessionLifecycleRecord(
                id: sessionID ?? fileURL.deletingPathExtension().lastPathComponent,
                startedAt: startedAt,
                lastActivityAt: fingerprint.modificationDate,
                isArchived: self.isArchivedSessionFile(fileURL),
                taskLifecycleState: taskLifecycleState
            )
        } else {
            record = nil
        }

        return CachedSessionLifecycleRecord(
            fingerprint: fingerprint,
            record: record,
            resumeState: nextResumeState
        )
    }

    private func isArchivedSessionFile(_ fileURL: URL) -> Bool {
        let archivedRoot = self.codexRootURL
            .appendingPathComponent("archived_sessions", isDirectory: true)
            .standardizedFileURL
            .path
        return fileURL.standardizedFileURL.path.hasPrefix(archivedRoot)
    }

    private func consumeSessionMetadata(in line: String, sessionID: inout String?, sessionDate: inout Date?) {
        guard sessionDate == nil,
              line.contains("\"type\":\"session_meta\"") else { return }

        if let payload = self.payloadSlice(in: line) {
            if sessionID == nil {
                sessionID = self.extractString("id", in: payload)
            }
            if let timestamp = self.extractString("timestamp", in: payload) {
                sessionDate = ISO8601Parsing.parse(timestamp)
            }
        }

        if sessionDate == nil,
           let payload = self.parsePayload(from: line) {
            if sessionID == nil {
                sessionID = payload["id"] as? String
            }
            if let timestamp = payload["timestamp"] as? String {
                sessionDate = ISO8601Parsing.parse(timestamp)
            }
        }
    }

    private func consumeTaskLifecycle(
        in line: String,
        taskLifecycleState: inout TaskLifecycleState?
    ) {
        guard line.contains("\"type\":\"event_msg\""),
              line.contains("\"task_"),
              let payload = self.parsePayload(from: line),
              let payloadType = payload["type"] as? String else {
            return
        }

        switch payloadType {
        case "task_started":
            taskLifecycleState = .running
        case "task_complete", "task_cancelled", "task_failed":
            taskLifecycleState = .completed
        default:
            break
        }
    }

    private func parsePayload(from line: String) -> [String: Any]? {
        guard let jsonData = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else { return nil }
        return object["payload"] as? [String: Any]
    }

    private func payloadSlice(in line: String) -> Substring? {
        guard let range = line.range(of: "\"payload\":{") else { return nil }
        return line[range.upperBound...]
    }

    private func objectSlice(named key: String, in line: String) -> Substring? {
        guard let range = line.range(of: "\"\(key)\":{") else { return nil }
        return line[range.upperBound...]
    }

    private func extractString(_ key: String, in text: Substring) -> String? {
        guard let range = text.range(of: "\"\(key)\":\"") else { return nil }
        let valueStart = range.upperBound
        guard let valueEnd = text[valueStart...].firstIndex(of: "\"") else { return nil }
        return String(text[valueStart..<valueEnd])
    }

    private func enumerateCompleteLines(
        in fileURL: URL,
        fromOffset offset: Int,
        handleLine: (String?) -> Void
    ) -> (parsedBytes: Int, trailingLine: Data)? {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? handle.close() }

        let newline = UInt8(ascii: "\n")
        do {
            if offset > 0 {
                try handle.seek(toOffset: UInt64(offset - 1))
                guard let previous = try handle.read(upToCount: 1), previous.first == newline else {
                    return nil
                }
            }

            var consumed = offset
            var buffer = Data()
            var scanFrom = 0
            while let chunk = try handle.read(upToCount: 64 * 1024), chunk.isEmpty == false {
                buffer.append(chunk)
                var lineStart = buffer.startIndex
                var searchStart = buffer.index(buffer.startIndex, offsetBy: scanFrom)
                while let newlineIndex = buffer[searchStart...].firstIndex(of: newline) {
                    autoreleasepool {
                        self.emitLine(from: buffer[lineStart..<newlineIndex], handleLine: handleLine)
                    }
                    lineStart = buffer.index(after: newlineIndex)
                    searchStart = lineStart
                }
                let processed = buffer.distance(from: buffer.startIndex, to: lineStart)
                consumed += processed
                if processed > 0 {
                    // Drop the processed prefix once per chunk instead of once per line.
                    buffer = Data(buffer[lineStart...])
                }
                // A long line spanning chunks is not rescanned from its start.
                scanFrom = buffer.count
            }
            return (consumed, buffer)
        } catch {
            return nil
        }
    }

    private func emitLine(from bytes: Data.SubSequence, handleLine: (String?) -> Void) {
        if let lineType = self.topLevelType(in: bytes),
           Self.skippedTopLevelLineTypes.contains(lineType) {
            return
        }
        if bytes.isEmpty || (bytes.count == 1 && bytes.first == UInt8(ascii: "\r")) {
            return
        }
        handleLine(self.normalizedLine(from: bytes))
    }

    private func topLevelType(in bytes: Data.SubSequence) -> String? {
        var index = bytes.startIndex
        var depth = 0

        while index < bytes.endIndex {
            let byte = bytes[index]
            if byte == UInt8(ascii: "\"") {
                let tokenStart = bytes.index(after: index)
                var tokenEnd = tokenStart
                var escaped = false

                while tokenEnd < bytes.endIndex {
                    let tokenByte = bytes[tokenEnd]
                    if escaped {
                        escaped = false
                    } else if tokenByte == UInt8(ascii: "\\") {
                        escaped = true
                    } else if tokenByte == UInt8(ascii: "\"") {
                        break
                    }
                    tokenEnd = bytes.index(after: tokenEnd)
                }

                guard tokenEnd < bytes.endIndex else { return nil }
                if depth == 1,
                   bytes[tokenStart..<tokenEnd].elementsEqual(Self.topLevelTypeKey) {
                    var valueStart = bytes.index(after: tokenEnd)
                    while valueStart < bytes.endIndex, Self.isJSONWhitespace(bytes[valueStart]) {
                        valueStart = bytes.index(after: valueStart)
                    }
                    if valueStart < bytes.endIndex, bytes[valueStart] == UInt8(ascii: ":") {
                        valueStart = bytes.index(after: valueStart)
                        while valueStart < bytes.endIndex, Self.isJSONWhitespace(bytes[valueStart]) {
                            valueStart = bytes.index(after: valueStart)
                        }
                        if valueStart < bytes.endIndex, bytes[valueStart] == UInt8(ascii: "\"") {
                            let valueEnd = bytes[valueStart...].dropFirst().firstIndex(of: UInt8(ascii: "\""))
                            if let valueEnd {
                                return String(decoding: bytes[bytes.index(after: valueStart)..<valueEnd], as: UTF8.self)
                            }
                        }
                    }
                }

                index = bytes.index(after: tokenEnd)
                continue
            }

            if byte == UInt8(ascii: "{") || byte == UInt8(ascii: "[") {
                depth += 1
            } else if byte == UInt8(ascii: "}") || byte == UInt8(ascii: "]") {
                depth -= 1
            }
            index = bytes.index(after: index)
        }

        return nil
    }

    private static func isJSONWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    private func normalizedLine(from bytes: Data.SubSequence) -> String? {
        var slice = bytes
        if slice.last == UInt8(ascii: "\r") {
            slice = slice.dropLast()
        }
        guard slice.isEmpty == false,
              let line = String(data: Data(slice), encoding: .utf8) else { return nil }
        return line
    }

}
