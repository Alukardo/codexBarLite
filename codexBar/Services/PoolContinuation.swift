import Combine
import Darwin
import Foundation

/// 只跟踪网关实际看到的额度中断。不会扫描旧任务，也不会在本地保存请求正文。
@MainActor
final class PoolContinuation: ObservableObject {
    typealias Observation = CodexQuotaResumeObservationStore.Observation
    struct Incident: Codable, Equatable {
        let id: UUID
        let time: Date
        var turn: String?
        var revision: String?
        var directory: String?
        var attempted = false
        var priorTurn: String?
        var latestSignal: Date?
    }
    private struct State: Codable {
        var enabled = false
        var threads: [String: Incident] = [:]
    }

    static let shared = PoolContinuation(
        file: CodexPaths.codexBarRoot.appendingPathComponent("lite-pool-continuation.json"),
        bridge: CodexThreadContinuationBridge(),
        read: { [root = CodexPaths.codexRoot] in try CodexQuotaResumeObservationStore(codexRootURL: root).observation(threadID: $0) },
        inPool: {
            let store = TokenStore.shared
            return store.isOfficialPoolSelected && store.resolvedRoute?.routesOpenAITargetThroughGateway == true
        },
        ready: {
            let store = TokenStore.shared
            store.verifySavedRoute()
            guard store.routeIssue == nil, !store.routeFileMismatch, store.isRouteListenerReady,
                  store.pendingTargetChange == nil else { return false }
            let traffic = store.gatewayTraffic
            let prefs = store.config.openAI
            return store.accounts.contains { account in
                account.isAvailableForNextUseRouting && !traffic.blocked.contains(account.accountId) &&
                    traffic.failures[account.accountId] == nil && (account.expiresAt ?? .distantFuture) > Date() &&
                    !account.isUsageSnapshotStale(maxAge: OpenAIUsagePollingPolicy.allAccountsRefreshInterval) &&
                    !(prefs.reserveActiveAccountQuota &&
                      (account.isActive || prefs.reservedPoolAccountIDs.contains(account.accountId)) &&
                      account.hasReachedPrimaryReserve(reservePercent: prefs.reserveActiveAccountQuotaPercent))
            }
        }
    )

    @Published private var state = State()
    @Published private(set) var detail: String?
    var enabled: Bool { state.enabled }
    var waiting: Int { state.threads.values.filter { !$0.attempted }.count }
    private let file: URL
    private let bridge: any CodexThreadContinuing
    private let read: @Sendable (String) throws -> Observation?
    private let inPool: () -> Bool
    private let ready: () -> Bool
    private var subscription: AnyCancellable?
    private var poolSubscription: AnyCancellable?
    private var loop: Task<Void, Never>?
    private var checking = false
    private var failed = false
    private var lock: Int32 = -1

    init(file: URL, bridge: any CodexThreadContinuing, read: @escaping @Sendable (String) throws -> Observation?,
         inPool: @escaping () -> Bool, ready: @escaping () -> Bool) {
        self.file = file
        self.bridge = bridge
        self.read = read
        self.inPool = inPool
        self.ready = ready
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            state = try JSONDecoder().decode(State.self, from: Data(contentsOf: file))
            if state.threads.values.contains(where: { $0.attempted }) {
                detail = L.zh ? "已有续跑记录，请在原线程确认进度。不会重复提交同一轮。" : "Check the original thread for progress. The same turn will not be submitted twice."
            }
        } catch { failClosed() }
    }

    func start() {
        guard subscription == nil else { return }
        poolSubscription = TokenStore.shared.$config
            .map { config in
                config.openAI.accountUsageMode == .aggregateGateway &&
                    (try? CodexRouteResolver.resolve(config: config))?.routesOpenAITargetThroughGateway == true
            }
            .removeDuplicates().receive(on: RunLoop.main)
            .sink { [weak self] active in if !active { self?.cancelWaiting() } }
        subscription = NotificationCenter.default.publisher(for: .poolQuotaInterrupted)
            .receive(on: RunLoop.main).sink { [weak self] event in
                guard let self, event.object as? OpenAIAccountGatewayService === OpenAIAccountGatewayService.shared,
                      let key = event.userInfo?["threadID"] as? String,
                      let time = event.userInfo?["time"] as? Date else { return }
                self.record(key, at: time)
            }
        schedule()
    }

    func stop() {
        subscription = nil
        poolSubscription = nil
        loop?.cancel()
        loop = nil
        if lock >= 0 { close(lock); lock = -1 }
    }

    func configure(_ enabled: Bool) {
        guard !failed, state.enabled != enabled else { return }
        var next = state
        next.enabled = enabled
        next.threads = next.threads.filter { $0.value.attempted }
        detail = nil
        save(next)
        schedule()
    }

    func record(_ key: String, at time: Date) {
        guard enabled, inPool(), UUID(uuidString: key) != nil else { return }
        if var old = state.threads[key] {
            guard time > (old.latestSignal ?? old.time) else { return }
            if !old.attempted {
                old.latestSignal = time
                update(key, old)
                return
            }
        }
        var next = state
        next.threads = next.threads.filter { time.timeIntervalSince($0.value.time) < 7 * 86400 }
        var incident = Incident(id: UUID(), time: time)
        // 在新轮次确认前保留上一次发送的标记，迟到的同轮通知不得重复入队。
        if let old = state.threads[key], old.attempted { incident.priorTurn = old.turn }
        next.threads[key] = incident
        save(next)
        schedule()
    }

    func cancelWaiting() {
        guard waiting > 0 else { return }
        var next = state
        next.threads = next.threads.filter { $0.value.attempted }
        save(next)
        schedule()
    }

    private func schedule() {
        guard enabled, waiting > 0, subscription != nil else {
            loop?.cancel()
            loop = nil
            return
        }
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard !Task.isCancelled, let self else { return }
                await self.check()
                if self.waiting == 0 { self.loop = nil; return }
            }
        }
    }

    private static func directory(_ path: String) -> String? {
        guard path.hasPrefix("/"), path != "/" else { return nil }
        let url = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        guard let info = try? FileManager.default.attributesOfItem(atPath: url.path),
              info[.type] as? FileAttributeType == .typeDirectory,
              let device = info[.systemNumber] as? NSNumber, let inode = info[.systemFileNumber] as? NSNumber else { return nil }
        return url.path + "|" + device.stringValue + "|" + inode.stringValue
    }

    private func eligible(_ value: Observation, key: String, incident: Incident) -> Bool {
        guard value.threadID == key, value.toolStateVerified, value.isCurrent, value.unavailableReason == nil,
              value.phase == .quotaBlocked, let at = value.quotaFailureAt, abs(at.timeIntervalSince(incident.time)) < 120,
              let turn = value.turnID, !turn.isEmpty, !value.isSubagent, value.originator == "Codex Desktop",
              value.queuedMessageCount == 0, value.continuationOperationID == nil || value.hasAgentProgress,
              ["openai", "codexbar.openai-oauth"].contains(value.modelProvider ?? ""),
              !ReserveModelPolicy.isReserve(value.model ?? "") else { return false }
        if let revision = incident.revision {
            return incident.turn == turn && value.revision == revision &&
                incident.directory != nil && Self.directory(value.cwd) == incident.directory
        }
        return incident.priorTurn != turn
    }

    func check(now: Date = Date()) async {
        guard !checking, enabled, !failed else { return }
        checking = true
        defer { checking = false }
        for (key, original) in state.threads where !original.attempted {
            guard enabled, !Task.isCancelled else { return }
            let read = self.read
            let observed = await Task.detached(priority: .utility) { try? read(key) }.value
            guard state.threads[key] == original, enabled, !Task.isCancelled else { continue }
            var incident = original
            // 新信号必须对应不同的失败轮次。重复通知不能重置同轮的目录及权限快照。
            if let newer = original.latestSignal, let value = observed, value.isCurrent,
               let turn = value.turnID, turn != original.turn, turn != original.priorTurn,
               value.phase == .quotaBlocked, let at = value.quotaFailureAt,
               abs(at.timeIntervalSince(newer)) < 120 {
                incident = Incident(id: UUID(), time: newer, priorTurn: original.turn ?? original.priorTurn)
            }
            let age = now.timeIntervalSince(incident.time)
            guard inPool(), age >= 0, age < 7 * 86400, let value = observed,
                  eligible(value, key: key, incident: incident), let directory = Self.directory(value.cwd) else {
                // 允许网关报错和 Codex 写入终态之间有短暂延迟。
                if (original.revision == nil || original.latestSignal != nil) &&
                    now.timeIntervalSince(original.latestSignal ?? original.time) < 120 && inPool() &&
                    (observed == nil || observed?.isCurrent == false || observed?.phase == .inProgress) { continue }
                var cancelled = original
                cancelled.turn = original.turn ?? original.priorTurn
                cancelled.attempted = true
                update(key, cancelled)
                detail = L.zh ? "线程状态或工作目录已变化，或无法核实。已停止自动续跑。" : "Thread or folder changed or could not be verified. Automatic continuation stopped."
                continue
            }
            if incident.revision == nil {
                incident.turn = value.turnID
                incident.revision = value.revision
                incident.directory = directory
                update(key, incident)
            }
            guard !failed, ready() else { continue }
            if case .unavailable(let reason) = bridge.capability() {
                if detail != reason { detail = reason }
                continue
            }
            let latest = await Task.detached(priority: .utility) { try? read(key) }.value
            guard enabled, state.threads[key] == incident, !Task.isCancelled, inPool(), ready(),
                  let latest, eligible(latest, key: key, incident: incident) else { continue }
            incident.attempted = true
            update(key, incident)
            guard !failed else { return }
            let submitted = incident
            let outcome = await bridge.enqueue(threadID: key, operationID: incident.id) { [weak self] in
                guard let self else { return false }
                return !self.failed && self.enabled && self.state.threads[key] == submitted && self.inPool() && self.ready()
            }
            guard state.threads[key] == submitted, enabled else { continue }
            switch outcome {
            case .notDispatched(let reason):
                incident.attempted = false
                update(key, incident)
                detail = reason
            case .uncertain(let reason): detail = reason
            case .queued:
                detail = L.zh ? "续跑消息已入队，请在原线程查看执行进度。" : "Continuation queued. Check the original thread for progress."
            }
        }
    }

    private func update(_ key: String, _ incident: Incident?) {
        var next = state
        next.threads[key] = incident
        save(next)
    }

    private func failClosed() {
        failed = true
        state.enabled = false
        detail = L.zh ? "续跑记录不可用，自动续跑已停止。" : "Continuation records unavailable. Automatic continuation stopped."
    }

    private func save(_ next: State) {
        guard !failed else { return }
        do {
            if lock < 0 {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                let fd = open(file.path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
                guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
                guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); throw CocoaError(.fileWriteNoPermission) }
                lock = fd
                if FileManager.default.fileExists(atPath: file.path) {
                    let disk = try JSONDecoder().decode(State.self, from: Data(contentsOf: file))
                    guard disk.threads == state.threads, disk.enabled == state.enabled else { throw CocoaError(.fileWriteUnknown) }
                }
            }
            try CodexPaths.writeSecureFile(JSONEncoder().encode(next), to: file)
            state = next
        } catch { failClosed() }
    }
}
