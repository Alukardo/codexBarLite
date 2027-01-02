import CFNetwork
import CryptoKit
import Foundation
import Network

extension Notification.Name {
    static let gatewayActivityChanged = Notification.Name("codexBarLite.gatewayActivityChanged")
    static let poolQuotaInterrupted = Notification.Name("codexBarLite.poolQuotaInterrupted")
    static let openAIAccountGatewayDidRouteAccount = Notification.Name(
        "lzl.codexbar.openai-gateway.did-route-account"
    )
}

struct PoolLoginPolicy: Equatable {
    var manualOrder: [String] = []
    var reservedIDs: Set<String> = []
    var preferHTTP = false
}

protocol OpenAIAccountGatewayControlling: AnyObject {
    func setLegacyRoute(_ route: LegacyThreadRoute?)
    var isRouteListenerReady: Bool { get }
    func startIfNeeded()
    func stop()
    func updateState(
        accounts: [TokenAccount],
        quotaSortSettings: CodexBarOpenAISettings.QuotaSortSettings,
        accountUsageMode: CodexBarOpenAIAccountUsageMode,
        reserveActiveAccountQuota: Bool,
        reserveActiveAccountQuotaPercent: Int,
        loginPolicy: PoolLoginPolicy,
        defaultProxy: OpenAIAccountGatewayConfiguredProxy?,
        proxyByAccountID: [String: OpenAIAccountGatewayConfiguredProxy]
    )
    func currentRoutedAccountID() -> String?
    func trafficSnapshot() -> GatewayTraffic
    func recheckConnectionIssue() async
    func stickyBindingsSnapshot() -> [OpenAIAggregateStickyBindingSnapshot]
    @discardableResult func clearStickyBinding(threadID: String) -> Bool
    func clearStickyBinding(ifUnchanged binding: OpenAIAggregateStickyBindingSnapshot) -> Bool
}

nonisolated struct GatewayTraffic: Equatable, Sendable {
    struct Request: Equatable, Sendable {
        let model: String
        let time: Date
    }
    enum Issue: Equatable, Sendable {
        case tls, network, interrupted, noAccount, quota, http(Int)
    }
    var issue: Issue?
    var issueTime: Date?
    var lastRequest: Request?
    var active: Set<String> = []
    var blocked: Set<String> = []
    var exhausted: Set<String> = []
    var failures: [String: Int] = [:]

    // 请求参数错误只影响该请求。登录、限流及上游故障仍需等待。
    func permitsAutomaticUse(_ id: String) -> Bool {
        guard !blocked.contains(id) else { return false }
        guard let status = failures[id] else { return true }
        return status != 401 && status != 403 && status != 429 && status < 500
    }
}

extension OpenAIAccountGatewayControlling {
    func clearStickyBinding(ifUnchanged binding: OpenAIAggregateStickyBindingSnapshot) -> Bool {
        guard stickyBindingsSnapshot().contains(binding) else { return false }
        return clearStickyBinding(threadID: binding.threadID)
    }
    func trafficSnapshot() -> GatewayTraffic { GatewayTraffic() }
    func recheckConnectionIssue() async {}
    func setLegacyRoute(_ route: LegacyThreadRoute?) {}
    var isRouteListenerReady: Bool { false }
}

enum OpenAIAccountGatewayConfiguration {
    // 显式用 IPv4 环回地址而不是 "localhost"：部分系统代理客户端（如 v2rayN/Clash）在核心
    // 重启或切换节点时会重写系统代理的例外列表，且历史上出现过把 "::1" 和其他代理域名用中文
    // 逗号拼接、导致 macOS 无法把它识别为独立例外的情况。一旦例外列表被写坏，"localhost" 解析出的
    // IPv6 "::1" 连接就会被误路由进系统代理，而 "127.0.0.0/8" 这条例外始终是独立的、未被牵连。
    // 直接写死 127.0.0.1，跳过 DNS/地址族选择，从根上避免这条连接被系统代理例外列表的状态影响。
    static let host = "127.0.0.1"
    static let port: UInt16 = 1456
    static let apiKey = "codexbar-local-gateway"
    static let originator = "codexbar"
    static let defaultCodexCLIVersion = "0.125.0"
    static let reasoningIncludeMarker = "reasoning.encrypted_content"
    static let upstreamResponsesURL = URL(string: "https://chatgpt.com/backend-api/codex/responses")!
    static let upstreamResponsesCompactURL = URL(string: "https://chatgpt.com/backend-api/codex/responses/compact")!
    static let upstreamImagesGenerationsURL = URL(string: "https://chatgpt.com/backend-api/codex/images/generations")!
    static let upstreamImagesEditsURL = URL(string: "https://chatgpt.com/backend-api/codex/images/edits")!

    static var baseURLString: String {
        "http://\(self.host):\(self.port)/v1"
    }
}

struct OpenAIAccountGatewayRuntimeConfiguration {
    var host: String
    var port: UInt16
    var upstreamResponsesURL: URL
    var upstreamResponsesCompactURL: URL
    var upstreamImagesGenerationsURL: URL
    var upstreamImagesEditsURL: URL

    static let live = OpenAIAccountGatewayRuntimeConfiguration(
        host: OpenAIAccountGatewayConfiguration.host,
        port: OpenAIAccountGatewayConfiguration.port,
        upstreamResponsesURL: OpenAIAccountGatewayConfiguration.upstreamResponsesURL,
        upstreamResponsesCompactURL: OpenAIAccountGatewayConfiguration.upstreamResponsesCompactURL,
        upstreamImagesGenerationsURL: OpenAIAccountGatewayConfiguration.upstreamImagesGenerationsURL,
        upstreamImagesEditsURL: OpenAIAccountGatewayConfiguration.upstreamImagesEditsURL
    )
}

enum OpenAIAccountGatewayUpstreamProxyResolutionMode: Equatable {
    case systemDefault
    case loopbackProxySafe
}

private enum OpenAIAccountGatewaySystemProxyKind: CaseIterable {
    case http
    case https
    case socks

    var enableKey: String {
        switch self {
        case .http:
            return kCFNetworkProxiesHTTPEnable as String
        case .https:
            return kCFNetworkProxiesHTTPSEnable as String
        case .socks:
            return kCFNetworkProxiesSOCKSEnable as String
        }
    }

    var hostKey: String {
        switch self {
        case .http:
            return kCFNetworkProxiesHTTPProxy as String
        case .https:
            return kCFNetworkProxiesHTTPSProxy as String
        case .socks:
            return kCFNetworkProxiesSOCKSProxy as String
        }
    }

    var portKey: String {
        switch self {
        case .http:
            return kCFNetworkProxiesHTTPPort as String
        case .https:
            return kCFNetworkProxiesHTTPSPort as String
        case .socks:
            return kCFNetworkProxiesSOCKSPort as String
        }
    }
}

struct OpenAIAccountGatewaySystemProxyEndpoint: Equatable {
    let kind: String
    let host: String
    let port: Int

    var isLoopback: Bool {
        let normalizedHost = self.host
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .lowercased()
        return normalizedHost == "localhost" || normalizedHost == "127.0.0.1" || normalizedHost == "::1"
    }
}

struct OpenAIAccountGatewaySystemProxySnapshot: Equatable {
    let http: OpenAIAccountGatewaySystemProxyEndpoint?
    let https: OpenAIAccountGatewaySystemProxyEndpoint?
    let socks: OpenAIAccountGatewaySystemProxyEndpoint?
    /// 系统代理例外名单，例如 `localhost`、`*.local`。
    let exceptions: [String]
    let excludesSimpleHostnames: Bool

    var hasEnabledProxy: Bool {
        self.http != nil || self.https != nil || self.socks != nil
    }

    static func captureCurrent() -> OpenAIAccountGatewaySystemProxySnapshot? {
        guard let unmanagedSettings = CFNetworkCopySystemProxySettings() else {
            return nil
        }
        let settings = unmanagedSettings.takeRetainedValue() as NSDictionary
        return self.init(settings: settings as? [AnyHashable: Any] ?? [:])
    }

    init(
        http: OpenAIAccountGatewaySystemProxyEndpoint?,
        https: OpenAIAccountGatewaySystemProxyEndpoint?,
        socks: OpenAIAccountGatewaySystemProxyEndpoint?,
        exceptions: [String] = [],
        excludesSimpleHostnames: Bool = false
    ) {
        self.http = http
        self.https = https
        self.socks = socks
        self.exceptions = exceptions
        self.excludesSimpleHostnames = excludesSimpleHostnames
    }

    init?(settings: [AnyHashable: Any]) {
        let http = Self.proxyEndpoint(kind: .http, settings: settings)
        let https = Self.proxyEndpoint(kind: .https, settings: settings)
        let socks = Self.proxyEndpoint(kind: .socks, settings: settings)
        if http == nil, https == nil, socks == nil {
            return nil
        }
        self.init(
            http: http,
            https: https,
            socks: socks,
            exceptions: Self.stringList(settings[kCFNetworkProxiesExceptionsList as String]),
            excludesSimpleHostnames: Self.boolValue(settings[kCFNetworkProxiesExcludeSimpleHostnames as String]) == true
        )
    }

    func applyingLoopbackSafePolicy() -> (effectiveSnapshot: OpenAIAccountGatewaySystemProxySnapshot?, applied: Bool) {
        let filtered = OpenAIAccountGatewaySystemProxySnapshot(
            http: self.http?.isLoopback == true ? nil : self.http,
            https: self.https?.isLoopback == true ? nil : self.https,
            socks: self.socks?.isLoopback == true ? nil : self.socks,
            exceptions: self.exceptions,
            excludesSimpleHostnames: self.excludesSimpleHostnames
        )
        let applied = filtered != self
        return (
            effectiveSnapshot: filtered.hasEnabledProxy ? filtered : nil,
            applied: applied
        )
    }

    var connectionProxyDictionary: [AnyHashable: Any] {
        var dictionary = Self.disabledConnectionProxyDictionary
        if let http = self.http {
            dictionary[kCFNetworkProxiesHTTPEnable as String] = 1
            dictionary[kCFNetworkProxiesHTTPProxy as String] = http.host
            dictionary[kCFNetworkProxiesHTTPPort as String] = http.port
        }
        if let https = self.https {
            dictionary[kCFNetworkProxiesHTTPSEnable as String] = 1
            dictionary[kCFNetworkProxiesHTTPSProxy as String] = https.host
            dictionary[kCFNetworkProxiesHTTPSPort as String] = https.port
        }
        if let socks = self.socks {
            dictionary[kCFNetworkProxiesSOCKSEnable as String] = 1
            dictionary[kCFNetworkProxiesSOCKSProxy as String] = socks.host
            dictionary[kCFNetworkProxiesSOCKSPort as String] = socks.port
        }
        if self.exceptions.isEmpty == false {
            dictionary[kCFNetworkProxiesExceptionsList as String] = self.exceptions
        }
        if self.excludesSimpleHostnames {
            dictionary[kCFNetworkProxiesExcludeSimpleHostnames as String] = 1
        }
        return dictionary
    }

    static var disabledConnectionProxyDictionary: [AnyHashable: Any] {
        [
            kCFNetworkProxiesHTTPEnable as String: 0,
            kCFNetworkProxiesHTTPSEnable as String: 0,
            kCFNetworkProxiesSOCKSEnable as String: 0,
        ]
    }

    private static func proxyEndpoint(
        kind: OpenAIAccountGatewaySystemProxyKind,
        settings: [AnyHashable: Any]
    ) -> OpenAIAccountGatewaySystemProxyEndpoint? {
        guard self.boolValue(settings[kind.enableKey]) == true,
              let host = (settings[kind.hostKey] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              host.isEmpty == false,
              let port = self.intValue(settings[kind.portKey]),
              port > 0 else {
            return nil
        }

        return OpenAIAccountGatewaySystemProxyEndpoint(
            kind: String(describing: kind),
            host: host,
            port: port
        )
    }

    private static func stringList(_ value: Any?) -> [String] {
        let rawValues: [String]
        if let values = value as? [String] {
            rawValues = values
        } else if let values = value as? [Any] {
            rawValues = values.compactMap { $0 as? String }
        } else {
            return []
        }
        return rawValues
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.isEmpty == false }
    }

    private static func boolValue(_ value: Any?) -> Bool? {
        switch value {
        case let value as Bool:
            return value
        case let value as NSNumber:
            return value.boolValue
        case let value as Int:
            return value != 0
        case let value as String:
            return Int(value).map { $0 != 0 }
        default:
            return nil
        }
    }

    private static func intValue(_ value: Any?) -> Int? {
        switch value {
        case let value as Int:
            return value
        case let value as NSNumber:
            return value.intValue
        case let value as String:
            return Int(value)
        default:
            return nil
        }
    }
}

struct OpenAIAccountGatewayConfiguredProxy: Hashable {
    enum Kind: String {
        case http
        case socks
    }

    let kind: Kind
    let host: String
    let port: Int
    let username: String?
    let password: String?

    init?(
        kind: Kind,
        host: String,
        port: Int,
        username: String? = nil,
        password: String? = nil
    ) {
        let normalizedHost = host
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard normalizedHost.isEmpty == false,
              port > 0 else {
            return nil
        }
        self.kind = kind
        self.host = normalizedHost
        self.port = port
        self.username = Self.normalizedOptionalString(username)
        self.password = Self.normalizedOptionalString(password)
    }

    init?(address: String?) {
        guard let raw = address?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.isEmpty == false else {
            return nil
        }
        if raw.contains("|"),
           let profile = Self(proxyKey: raw) {
            self = profile
            return
        }

        let candidate = raw.contains("://") ? raw : "http://\(raw)"
        guard let components = URLComponents(string: candidate),
              let kind = Self.kind(fromProtocolName: components.scheme),
              let host = components.host,
              let port = components.port else {
            return nil
        }
        self.init(
            kind: kind,
            host: host,
            port: port,
            username: components.percentEncodedUser?.removingPercentEncoding,
            password: components.percentEncodedPassword?.removingPercentEncoding
        )
    }

    init?(proxyKey: String?) {
        guard let raw = proxyKey?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.isEmpty == false else {
            return nil
        }
        let parts = raw.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 3,
              let kind = Self.kind(fromProtocolName: parts[0]),
              let port = Int(parts[2]) else {
            return nil
        }
        self.init(
            kind: kind,
            host: parts[1],
            port: port,
            username: parts.count > 3 ? parts[3] : nil,
            password: parts.count > 4 ? parts[4] : nil
        )
    }

    init?(interopObject object: [String: Any]) {
        if Self.isDisabledStatus(object["status"]) {
            return nil
        }

        let proxyKey = Self.trimmedString(object["proxy_key"])
        let protocolName = Self.trimmedString(object["protocol"])
            ?? Self.trimmedString(object["scheme"])
            ?? proxyKey?.split(separator: "|", omittingEmptySubsequences: false).first.map(String.init)
        guard let kind = Self.kind(fromProtocolName: protocolName),
              let host = Self.trimmedString(object["host"])
                ?? proxyKey.flatMap({ Self.proxyKeyPart($0, index: 1) }),
              let port = Self.intValue(object["port"])
                ?? proxyKey.flatMap({ Self.proxyKeyPart($0, index: 2) }).flatMap(Int.init) else {
            if let proxyKey {
                self.init(proxyKey: proxyKey)
                return
            }
            return nil
        }

        self.init(
            kind: kind,
            host: host,
            port: port,
            username: Self.trimmedString(object["username"])
                ?? Self.trimmedString(object["user"])
                ?? proxyKey.flatMap({ Self.proxyKeyPart($0, index: 3) }),
            password: Self.trimmedString(object["password"])
                ?? proxyKey.flatMap({ Self.proxyKeyPart($0, index: 4) })
        )
    }

    static func profilesByKey(fromInteropProxiesJSON json: String?) -> [String: OpenAIAccountGatewayConfiguredProxy] {
        guard let json,
              let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let items = object as? [[String: Any]] else {
            return [:]
        }

        var result: [String: OpenAIAccountGatewayConfiguredProxy] = [:]
        for item in items {
            guard let proxyKey = self.trimmedString(item["proxy_key"]),
                  let profile = OpenAIAccountGatewayConfiguredProxy(interopObject: item) else {
                continue
            }
            result[proxyKey] = profile
        }
        return result
    }

    var connectionProxyDictionary: [AnyHashable: Any] {
        var dictionary = OpenAIAccountGatewaySystemProxySnapshot.disabledConnectionProxyDictionary
        switch self.kind {
        case .http:
            dictionary[kCFNetworkProxiesHTTPEnable as String] = 1
            dictionary[kCFNetworkProxiesHTTPProxy as String] = self.host
            dictionary[kCFNetworkProxiesHTTPPort as String] = self.port
            dictionary[kCFNetworkProxiesHTTPSEnable as String] = 1
            dictionary[kCFNetworkProxiesHTTPSProxy as String] = self.host
            dictionary[kCFNetworkProxiesHTTPSPort as String] = self.port
        case .socks:
            dictionary[kCFNetworkProxiesSOCKSEnable as String] = 1
            dictionary[kCFNetworkProxiesSOCKSProxy as String] = self.host
            dictionary[kCFNetworkProxiesSOCKSPort as String] = self.port
        }
        return dictionary
    }

    private static func kind(fromProtocolName protocolName: String?) -> Kind? {
        switch protocolName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "http", "https":
            return .http
        case "socks", "socks5", "socks5h":
            return .socks
        default:
            return nil
        }
    }

    private static func normalizedOptionalString(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              trimmed.isEmpty == false else {
            return nil
        }
        return trimmed
    }

    private static func trimmedString(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        return self.normalizedOptionalString(string)
    }

    private static func intValue(_ value: Any?) -> Int? {
        switch value {
        case let value as Int:
            return value
        case let value as NSNumber:
            return value.intValue
        case let value as String:
            return Int(value.trimmingCharacters(in: .whitespacesAndNewlines))
        default:
            return nil
        }
    }

    private static func proxyKeyPart(_ proxyKey: String, index: Int) -> String? {
        let parts = proxyKey.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.indices.contains(index) else { return nil }
        return self.normalizedOptionalString(parts[index])
    }

    private static func isDisabledStatus(_ value: Any?) -> Bool {
        guard let status = self.trimmedString(value)?.lowercased() else { return false }
        return ["disabled", "inactive", "off"].contains(status)
    }
}

struct OpenAIAccountGatewayResolvedUpstreamTransportPolicy: Equatable {
    let proxyResolutionMode: OpenAIAccountGatewayUpstreamProxyResolutionMode
    let systemProxySnapshot: OpenAIAccountGatewaySystemProxySnapshot?
    let effectiveProxySnapshot: OpenAIAccountGatewaySystemProxySnapshot?
    let loopbackProxySafeApplied: Bool

    var connectionProxyDictionary: [AnyHashable: Any]? {
        if let effectiveProxySnapshot {
            return effectiveProxySnapshot.connectionProxyDictionary
        }
        if self.loopbackProxySafeApplied {
            return OpenAIAccountGatewaySystemProxySnapshot.disabledConnectionProxyDictionary
        }
        return nil
    }

    static func resolve(
        proxyResolutionMode: OpenAIAccountGatewayUpstreamProxyResolutionMode,
        systemProxySnapshot: OpenAIAccountGatewaySystemProxySnapshot?
    ) -> OpenAIAccountGatewayResolvedUpstreamTransportPolicy {
        switch proxyResolutionMode {
        case .systemDefault:
            return OpenAIAccountGatewayResolvedUpstreamTransportPolicy(
                proxyResolutionMode: proxyResolutionMode,
                systemProxySnapshot: systemProxySnapshot,
                effectiveProxySnapshot: systemProxySnapshot,
                loopbackProxySafeApplied: false
            )
        case .loopbackProxySafe:
            guard let systemProxySnapshot else {
                return OpenAIAccountGatewayResolvedUpstreamTransportPolicy(
                    proxyResolutionMode: proxyResolutionMode,
                    systemProxySnapshot: nil,
                    effectiveProxySnapshot: nil,
                    loopbackProxySafeApplied: false
                )
            }
            let resolved = systemProxySnapshot.applyingLoopbackSafePolicy()
            return OpenAIAccountGatewayResolvedUpstreamTransportPolicy(
                proxyResolutionMode: proxyResolutionMode,
                systemProxySnapshot: systemProxySnapshot,
                effectiveProxySnapshot: resolved.effectiveSnapshot,
                loopbackProxySafeApplied: resolved.applied
            )
        }
    }
}

struct OpenAIAccountGatewayUpstreamTransportConfiguration {
    var requestTimeout: TimeInterval
    var resourceTimeout: TimeInterval
    var webSocketReadyBudget: TimeInterval
    var waitsForConnectivity: Bool
    var proxyResolutionMode: OpenAIAccountGatewayUpstreamProxyResolutionMode
    var proxySnapshotProvider: () -> OpenAIAccountGatewaySystemProxySnapshot?

    init(
        requestTimeout: TimeInterval,
        resourceTimeout: TimeInterval,
        webSocketReadyBudget: TimeInterval,
        waitsForConnectivity: Bool,
        proxyResolutionMode: OpenAIAccountGatewayUpstreamProxyResolutionMode = .loopbackProxySafe,
        proxySnapshotProvider: @escaping () -> OpenAIAccountGatewaySystemProxySnapshot? = {
            OpenAIAccountGatewaySystemProxySnapshot.captureCurrent()
        }
    ) {
        self.requestTimeout = requestTimeout
        self.resourceTimeout = resourceTimeout
        self.webSocketReadyBudget = webSocketReadyBudget
        self.waitsForConnectivity = waitsForConnectivity
        self.proxyResolutionMode = proxyResolutionMode
        self.proxySnapshotProvider = proxySnapshotProvider
    }

    // 聚合模式下这条 WebSocket 会一直陪着一次完整的对话/长任务存活，中途可能有很长一段
    // "模型在思考、没有任何帧往来"的静默期，也可能整段会话本身就跑几十分钟。
    // `timeoutIntervalForResource` 是从连接建立起算的硬性总时长上限，不会因为一直有数据
    // 收发而重置；旧值 120 秒意味着任何超过 2 分钟的长任务/长对话都会被 codexbar 自己的这条
    // 上游连接强制判定超时，进而把客户端这一侧也一起断开，表现为 ChatGPT/Codex 反复「正在
    // 重新连接」。`timeoutIntervalForRequest` 是空闲超时（多久没有收发数据才算超时），旧值
    // 30 秒对模型长时间推理的静默期也偏紧。这里把两者都放宽到明显覆盖真实使用场景的量级，
    // 只在连接真的僵死很久时才兜底切断。
    static let live = OpenAIAccountGatewayUpstreamTransportConfiguration(
        requestTimeout: 300,
        resourceTimeout: 3600,
        webSocketReadyBudget: 8,
        waitsForConnectivity: false
    )

    /// Image generation is a single buffered JSON response with no incremental
    /// bytes while the model is drawing, so it needs a much longer idle/total
    /// budget than the streaming Responses path before codexbar gives up on it.
    static let liveImages = OpenAIAccountGatewayUpstreamTransportConfiguration(
        requestTimeout: 60,
        resourceTimeout: 180,
        webSocketReadyBudget: 8,
        waitsForConnectivity: false
    )

    func makeURLSessionConfiguration() -> URLSessionConfiguration {
        self.resolvedURLSessionConfiguration().configuration
    }

    func makeURLSessionConfiguration(
        explicitProxy: OpenAIAccountGatewayConfiguredProxy
    ) -> URLSessionConfiguration {
        let configuration = self.makeBaseURLSessionConfiguration()
        configuration.connectionProxyDictionary = explicitProxy.connectionProxyDictionary
        return configuration
    }

    func resolvedTransportPolicy() -> OpenAIAccountGatewayResolvedUpstreamTransportPolicy {
        OpenAIAccountGatewayResolvedUpstreamTransportPolicy.resolve(
            proxyResolutionMode: self.proxyResolutionMode,
            systemProxySnapshot: self.proxySnapshotProvider()
        )
    }

    func resolvedURLSessionConfiguration() -> (
        configuration: URLSessionConfiguration,
        policy: OpenAIAccountGatewayResolvedUpstreamTransportPolicy
    ) {
        let configuration = self.makeBaseURLSessionConfiguration()
        let policy = self.resolvedTransportPolicy()
        if let connectionProxyDictionary = policy.connectionProxyDictionary {
            configuration.connectionProxyDictionary = connectionProxyDictionary
        }
        return (configuration, policy)
    }

    private func makeBaseURLSessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = self.requestTimeout
        configuration.timeoutIntervalForResource = self.resourceTimeout
        configuration.waitsForConnectivity = self.waitsForConnectivity
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        return configuration
    }
}

enum OpenAIAccountGatewayFailoverDisposition: Equatable {
    case failover
    case doNotFailover
}

enum OpenAIAccountGatewayFailureClass: String, Equatable {
    case accountStatus
    case upstreamStatus
    case transport
    case protocolViolation
}

enum OpenAIAccountGatewayUpstreamFailure: Error {
    case accountStatus(Int)
    case upstreamStatus(Int)
    case transport(Error)
    case protocolViolation(Error)

    var failoverDisposition: OpenAIAccountGatewayFailoverDisposition {
        switch self {
        case .accountStatus, .upstreamStatus:
            return .failover
        case .transport, .protocolViolation:
            return .doNotFailover
        }
    }

    var failureClass: OpenAIAccountGatewayFailureClass {
        switch self {
        case .accountStatus:
            return .accountStatus
        case .upstreamStatus:
            return .upstreamStatus
        case .transport:
            return .transport
        case .protocolViolation:
            return .protocolViolation
        }
    }

    var statusCode: Int? {
        switch self {
        case .accountStatus(let statusCode), .upstreamStatus(let statusCode):
            return statusCode
        case .transport, .protocolViolation:
            return nil
        }
    }

    var underlyingError: Error? {
        switch self {
        case .transport(let error), .protocolViolation(let error):
            return error
        case .accountStatus, .upstreamStatus:
            return nil
        }
    }
}

struct OpenAIAccountGatewayUpstreamFailureDiagnostic: Equatable {
    let route: String
    let failureClass: OpenAIAccountGatewayFailureClass
    let statusCode: Int?
    let errorDomain: String?
    let errorCode: Int?
    let loopbackProxySafeApplied: Bool
}

private struct OpenAIAccountGatewaySnapshot {
    var accounts: [TokenAccount]
    var quotaSortSettings: CodexBarOpenAISettings.QuotaSortSettings
    var accountUsageMode: CodexBarOpenAIAccountUsageMode
    var reserveActiveAccountQuota: Bool
    var reserveActiveAccountQuotaPercent: Int
    var loginPolicy: PoolLoginPolicy
    var defaultProxy: OpenAIAccountGatewayConfiguredProxy?
    var proxyByAccountID: [String: OpenAIAccountGatewayConfiguredProxy]
    var stickyBindings: [String: StickyBinding]
    var runtimeBlockedUntilByAccountID: [String: Date]

    func permits(_ account: TokenAccount, at now: Date) -> Bool {
        account.isAvailableForNextUseRouting && (account.expiresAt ?? .distantFuture) > now &&
            (accountUsageMode == .aggregateGateway || account.isActive) &&
            !reservesOrdinaryQuota(for: account) &&
            (runtimeBlockedUntilByAccountID[account.accountId] ?? .distantPast) <= now
    }

    func reservesOrdinaryQuota(for account: TokenAccount) -> Bool {
        self.accountUsageMode == .aggregateGateway &&
            account.isReservedForPool(enabled: reserveActiveAccountQuota, reservedIDs: loginPolicy.reservedIDs,
                                      percent: reserveActiveAccountQuotaPercent)
    }
}

enum OpenAIAccountGatewayQuotaReserveError: Error, LocalizedError, Equatable {
    case activePrimaryQuotaReserved(reservePercent: Int)
    case accountUnavailable

    var errorDescription: String? {
        switch self {
        case .accountUnavailable:
            return "This account is no longer available. Reconnect to continue on an eligible pool account."
        case .activePrimaryQuotaReserved(let reservePercent):
            let percent = CodexBarOpenAISettings.normalizedReserveActiveAccountQuotaPercent(reservePercent)
            return "Codexbar is reserving this account's last \(percent)% of its 5-hour quota. Reconnect this task to select another available account."
        }
    }

    var eventData: Data {
        let event: [String: Any] = [
            "type": "error",
            "error": [
                "type": "invalid_request_error",
                "code": self == .accountUnavailable ? "codexbar_account_unavailable" : "codexbar_primary_quota_reserved",
                "message": self.errorDescription ?? "The account's remaining 5-hour quota is reserved.",
            ],
        ]
        return (try? JSONSerialization.data(withJSONObject: event)) ?? Data()
    }
}

private struct StickyBinding {
    let turnID: String?
    let receivedAt: ContinuousClock.Instant
    let accountID: String
    let updatedAt: Date
}

private struct RuntimeBlockedAccount {
    var quotaUntil = Date.distantPast
    var quotaReportedAt = Date.distantPast
    var limitedUntil = Date.distantPast
    var retryAt: Date { max(quotaUntil, limitedUntil) }
}

private struct OpenAIAccountProtocolSignal {
    var exhausted = false
    let message: String?
    let retryAt: Date?
}

private enum OpenAIAccountGatewayProtocolPreviewDecision {
    case needMoreData
    case streamNow
    case accountSignal(OpenAIAccountProtocolSignal)
}

private enum OpenAIAccountGatewayWebSocketPreviewDecision {
    case forward([URLSessionWebSocketTask.Message])
    case accountSignal(OpenAIAccountProtocolSignal)
}

private enum OpenAIAccountGatewayPOSTDisposition {
    case streamed(bindSticky: Bool)
    case accountSignal(OpenAIAccountProtocolSignal)
}

private enum OpenAIAccountGatewayPOSTAttemptOutcome<Success> {
    case completed(Success, bindSticky: Bool)
    case retryNextCandidate
}

private struct OpenAIAccountGatewayPreBytePOSTFailure: Error {
    let failure: OpenAIAccountGatewayUpstreamFailure
}

struct ParsedGatewayRequest {
    var receivedAt = ContinuousClock.now
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data

    // 仅供调度和历史校验。无需改写历史时按原编码透传，避免放大上行流量。
    func routingRequest() -> Self {
        guard headers["content-encoding"]?.lowercased() == "zstd", !body.isEmpty else { return self }
        return body.withUnsafeBytes { source in
            let limit = 32 * 1024 * 1024
            let bound = ZSTD_decompressBound(source.baseAddress, source.count)
            guard bound > 0, bound != UInt64.max else { return self }
            var decoded = Data(count: Int(min(bound, UInt64(limit))))
            let size = decoded.withUnsafeMutableBytes {
                ZSTD_decompress($0.baseAddress, $0.count, source.baseAddress, source.count)
            }
            guard ZSTD_isError(size) == 0, size > 0 else { return self }
            decoded.count = size
            var fields = headers
            fields.removeValue(forKey: "content-encoding")
            fields.removeValue(forKey: "content-length")
            return Self(receivedAt: receivedAt, method: method, path: path, headers: fields, body: decoded)
        }
    }
}

private struct ParsedWebSocketFrame {
    let opcode: UInt8
    let payload: Data
    let isFinal: Bool
}

private struct WebSocketFragmentState {
    var opcode: UInt8?
    var payload = Data()
}

private enum OpenAIAccountGatewayResponsesRoute: Equatable {
    case responses
    case compact
    case images
    case imagesEdits

    init?(requestPath: String) {
        switch Self.normalizedPath(from: requestPath) {
        case "/v1/responses",
             "/responses",
             "/backend-api/codex/responses",
             "/openai/v1/responses":
            self = .responses
        case "/v1/responses/compact",
             "/responses/compact",
             "/backend-api/codex/responses/compact",
             "/openai/v1/responses/compact":
            self = .compact
        case "/v1/images/generations",
             "/images/generations",
             "/backend-api/codex/images/generations",
             "/openai/v1/images/generations":
            self = .images
        case "/v1/images/edits",
             "/images/edits",
             "/backend-api/codex/images/edits",
             "/openai/v1/images/edits":
            self = .imagesEdits
        default:
            return nil
        }
    }

    private static func normalizedPath(from requestPath: String) -> String {
        let trimmed = requestPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedPath = URLComponents(string: trimmed)?.path ?? trimmed
        var path = parsedPath.isEmpty ? trimmed : parsedPath
        if let queryIndex = path.firstIndex(of: "?") {
            path = String(path[..<queryIndex])
        }
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    func upstreamURL(using configuration: OpenAIAccountGatewayRuntimeConfiguration) -> URL {
        switch self {
        case .responses:
            return configuration.upstreamResponsesURL
        case .compact:
            return configuration.upstreamResponsesCompactURL
        case .images:
            return configuration.upstreamImagesGenerationsURL
        case .imagesEdits:
            return configuration.upstreamImagesEditsURL
        }
    }

    var diagnosticName: String {
        switch self {
        case .responses:
            return "responses"
        case .compact:
            return "compact"
        case .images:
            return "images"
        case .imagesEdits:
            return "images-edits"
        }
    }
}

final class OpenAIAccountGatewayService: OpenAIAccountGatewayControlling {
    static let shared = OpenAIAccountGatewayService()
    nonisolated static let mockRequestBodyPropertyKey = "codexbar.mockRequestBody"

    private let listenerQueue = DispatchQueue(label: "lzl.codexbar.openai-gateway.listener")
    private let stateQueue = DispatchQueue(label: "lzl.codexbar.openai-gateway.state")
    private let explicitProxySessionQueue = DispatchQueue(label: "lzl.codexbar.openai-gateway.explicit-proxy-session")
    private let urlSession: URLSession
    private let imagesURLSession: URLSession
    private let upstreamTransportConfiguration: OpenAIAccountGatewayUpstreamTransportConfiguration
    private let imagesUpstreamTransportConfiguration: OpenAIAccountGatewayUpstreamTransportConfiguration
    private let upstreamTransportPolicy: OpenAIAccountGatewayResolvedUpstreamTransportPolicy
    private let runtimeConfiguration: OpenAIAccountGatewayRuntimeConfiguration
    private let routeJournalStore: OpenAIAggregateRouteJournalStoring
    private let diagnosticsReporter: (OpenAIAccountGatewayUpstreamFailureDiagnostic) -> Void

    private var legacyRoute: LegacyThreadRoute?
    private var ready = false
    var isRouteListenerReady: Bool { self.stateQueue.sync { self.ready } }


    func setLegacyRoute(_ route: LegacyThreadRoute?) {
        self.stateQueue.sync { self.legacyRoute = route }
    }

    private var listener: NWListener?
    private var accounts: [TokenAccount] = []
    private var quotaSortSettings = CodexBarOpenAISettings.QuotaSortSettings()
    private var accountUsageMode: CodexBarOpenAIAccountUsageMode = .switchAccount
    private var reserveActiveAccountQuota = false
    private var reserveActiveAccountQuotaPercent = 5
    private var loginPolicy = PoolLoginPolicy()
    private var defaultProxy: OpenAIAccountGatewayConfiguredProxy?
    private var proxyByAccountID: [String: OpenAIAccountGatewayConfiguredProxy] = [:]
    private var explicitProxySessions: [OpenAIAccountGatewayConfiguredProxy: URLSession] = [:]
    private var explicitProxyImagesSessions: [OpenAIAccountGatewayConfiguredProxy: URLSession] = [:]
    private var stickyBindings: [String: StickyBinding] = [:]
    private var runtimeBlockedAccounts: [String: RuntimeBlockedAccount] = [:]
    // 仅保存完整轮次的摘要。线程、响应、输入前缀必须同时匹配，不能猜测增量请求缺少的内容。
    private struct HistoryProof {
        let account: String
        let responseID: String
        let count: Int
        let digest: SHA256.Digest
        let receivedAt: ContinuousClock.Instant
        let time = Date()
    }
    private var historyProofs: [String: HistoryProof] = [:]

    private static func historyDigest(_ items: [Any]) -> SHA256.Digest? {
        guard let data = try? JSONSerialization.data(withJSONObject: items, options: [.sortedKeys]) else { return nil }
        return SHA256.hash(data: data)
    }

    private func rememberHistory(_ request: ParsedGatewayRequest, response: [String: Any], account: String) {
        guard let key = threadKey(request.headers), !key.isEmpty, key.utf8.count <= 128,
              let id = response["id"] as? String, !id.isEmpty, id.utf8.count <= 256,
              response["status"] as? String == "completed",
              let output = response["output"] as? [Any], !output.isEmpty,
              let body = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
              body["previous_response_id"] == nil, body["conversation"] == nil,
              let input = body["input"] as? [Any], !input.isEmpty,
              let digest = Self.historyDigest(input + output) else { return }
        stateQueue.sync {
            guard canCommitRouteLocked(account, key: key, receivedAt: request.receivedAt),
                  historyProofs[key].map({ $0.receivedAt <= request.receivedAt }) ?? true else { return }
            if historyProofs.count >= 128, historyProofs[key] == nil,
               let oldest = historyProofs.min(by: { $0.value.time < $1.value.time })?.key {
                historyProofs.removeValue(forKey: oldest)
            }
            historyProofs[key] = HistoryProof(account: account, responseID: id,
                                              count: input.count + output.count, digest: digest, receivedAt: request.receivedAt)
        }
    }

    private func completeHistoryRequest(_ request: ParsedGatewayRequest, account: String) -> ParsedGatewayRequest {
        guard let key = threadKey(request.headers),
              let proof = stateQueue.sync(execute: { historyProofs[key] }),
              proof.account != account, Date().timeIntervalSince(proof.time) < 21600,
              request.body.range(of: Data("previous_response_id".utf8)) != nil,
              var body = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
              body["previous_response_id"] as? String == proof.responseID, body["conversation"] == nil,
              let input = body["input"] as? [[String: Any]], input.count > proof.count,
              !input.contains(where: { $0["type"] as? String == "item_reference" }),
              Self.historyDigest(Array(input.prefix(proof.count))) == proof.digest else { return request }
        body.removeValue(forKey: "previous_response_id")
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return request }
        return ParsedGatewayRequest(receivedAt: request.receivedAt, method: request.method, path: request.path, headers: request.headers, body: data)
    }

    private var lastRequest: GatewayTraffic.Request?

    private func observeRequestedModel(_ object: [String: Any]) {
        guard let model = object["model"] as? String, !model.isEmpty, model.utf8.count <= 96,
              model.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || [45,46,95].contains($0) }) else { return }
        stateQueue.sync { self.lastRequest = .init(model: model, time: Date()) }
    }

    private var trafficCounts: [String: Int] = [:]
    // WebSocket 握手和空闲保活均不算请求。按连接跟踪在途响应。
    private var pendingSockets: [ObjectIdentifier: (account: String, count: Int)] = [:]
    private var recentFailures: [String: (Int, Date)] = [:]

    // 解除绑定时排除仍有请求在途的会话。
    private var pendingRoutes: [ContinuousClock.Instant: (key: String, accountID: String)] = [:]

    private func updateActivity(_ change: () -> Void) {
        stateQueue.sync(execute: change)
        NotificationCenter.default.post(name: .gatewayActivityChanged, object: self)
    }

    private func trackTraffic(_ id: String, key: String?, receivedAt: ContinuousClock.Instant, delta: Int) {
        updateActivity {
            let count = (self.trafficCounts[id] ?? 0) + delta
            self.trafficCounts[id] = count > 0 ? count : nil
            if let key { pendingRoutes[receivedAt] = delta > 0 ? (key, id) : nil }
        }
    }

    // 仅供状态行显示，不参与选路。成功后清除，不保存请求内容。
    private struct Alert {
        let issue: GatewayTraffic.Issue
        let time: Date
        let accountID: String?
        let route: OpenAIAccountGatewayResponsesRoute

        var connectionFailure: Bool { issue == .network || issue == .tls }
        func visible(at now: Date) -> Bool { now.timeIntervalSince(time) < (connectionFailure ? 60 : 300) }
    }

    private var lastIssue: Alert?
    private var latestResult: ContinuousClock.Instant?
    private var checkingConnection = false

    private func showIssue(_ issue: GatewayTraffic.Issue?, receivedAt: ContinuousClock.Instant,
                           accountID: String? = nil, route: OpenAIAccountGatewayResponsesRoute = .responses,
                           headersOnly: Bool = false) {
        let changed = stateQueue.sync {
            if let latestResult, receivedAt < latestResult { return false }
            latestResult = receivedAt
            if headersOnly && lastIssue?.connectionFailure != true { return false }
            let previous = lastIssue
            lastIssue = issue.map { Alert(issue: $0, time: Date(), accountID: accountID, route: route) }
            return previous != nil || issue != nil
        }
        if changed { NotificationCenter.default.post(name: .gatewayActivityChanged, object: self) }
    }

    // 只验证发生故障的线路。GET 不提交模型输入，401/405 也说明 TLS、HTTP 已连通。
    func recheckConnectionIssue() async {
        guard let alert = stateQueue.sync(execute: { () -> Alert? in
            guard !checkingConnection, let alert = lastIssue, alert.connectionFailure,
                  alert.visible(at: Date()), accounts.contains(where: { $0.accountId == alert.accountID }) else { return nil }
            checkingConnection = true
            return alert
        }) else { return }
        defer { stateQueue.sync { checkingConnection = false } }
        guard let id = alert.accountID, let account = account(withID: id) else { return }
        let config = upstreamSession(for: account, route: alert.route).configuration
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.httpAdditionalHeaders = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 5
        let session = URLSession(configuration: config, delegate: NoRouteRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let url = alert.route.upstreamURL(using: runtimeConfiguration)
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
        guard let (_, response) = try? await session.bytes(for: request),
              let http = response as? HTTPURLResponse, http.url == url,
              (200...299).contains(http.statusCode) || [401, 405].contains(http.statusCode) else { return }
        let cleared = stateQueue.sync {
            guard lastIssue?.time == alert.time else { return false }
            lastIssue = nil
            return true
        }
        if cleared { NotificationCenter.default.post(name: .gatewayActivityChanged, object: self) }
    }

    private func trackStatus(_ id: String, _ status: Int) {
        stateQueue.sync {
            self.recentFailures[id] = status >= 400 ? (status, Date()) : nil
        }
    }

    func trafficSnapshot() -> GatewayTraffic {
        stateQueue.sync {
            let now = Date()
            let active = Set(self.trafficCounts.keys).union(self.pendingSockets.values.map(\.account))
            let blocked = Set(self.runtimeBlockedAccounts.filter { $0.value.retryAt > now }.keys)
            let failures = self.recentFailures.filter { now.timeIntervalSince($0.value.1) < 300 }.mapValues { $0.0 }
            let exhausted = blocked.filter { (self.runtimeBlockedAccounts[$0]?.quotaUntil ?? .distantPast) > now }
            let alert = lastIssue.flatMap { $0.visible(at: now) ? $0 : nil }
            return GatewayTraffic(issue: alert?.issue, issueTime: alert?.time, lastRequest: self.lastRequest, active: active, blocked: blocked, exhausted: exhausted, failures: failures)
        }
    }

    private var lastRoutedAccountID: String?

    init(
        urlSession: URLSession? = nil,
        imagesURLSession: URLSession? = nil,
        upstreamTransportConfiguration: OpenAIAccountGatewayUpstreamTransportConfiguration = .live,
        imagesUpstreamTransportConfiguration: OpenAIAccountGatewayUpstreamTransportConfiguration = .liveImages,
        runtimeConfiguration: OpenAIAccountGatewayRuntimeConfiguration = .live,
        routeJournalStore: OpenAIAggregateRouteJournalStoring = OpenAIAggregateRouteJournalStore(),
        diagnosticsReporter: @escaping (OpenAIAccountGatewayUpstreamFailureDiagnostic) -> Void = OpenAIAccountGatewayService.liveDiagnosticsReporter
    ) {
        let resolvedTransportConfiguration = upstreamTransportConfiguration.resolvedURLSessionConfiguration()
        self.urlSession = urlSession ?? Self.makeDedicatedUpstreamSession(using: resolvedTransportConfiguration.configuration)
        let resolvedImagesTransportConfiguration = imagesUpstreamTransportConfiguration.resolvedURLSessionConfiguration()
        self.imagesURLSession = imagesURLSession ?? Self.makeDedicatedUpstreamSession(using: resolvedImagesTransportConfiguration.configuration)
        self.upstreamTransportConfiguration = upstreamTransportConfiguration
        self.imagesUpstreamTransportConfiguration = imagesUpstreamTransportConfiguration
        self.upstreamTransportPolicy = resolvedTransportConfiguration.policy
        self.runtimeConfiguration = runtimeConfiguration
        self.routeJournalStore = routeJournalStore
        self.diagnosticsReporter = diagnosticsReporter
    }

    private static func makeDedicatedUpstreamSession(
        using configuration: URLSessionConfiguration
    ) -> URLSession {
        URLSession(configuration: configuration)
    }

    nonisolated private static func liveDiagnosticsReporter(
        _ diagnostic: OpenAIAccountGatewayUpstreamFailureDiagnostic
    ) {
        let status = diagnostic.statusCode.map(String.init) ?? "-"
        let errorDomain = diagnostic.errorDomain ?? "-"
        let errorCode = diagnostic.errorCode.map(String.init) ?? "-"
        NSLog(
            "codexbar OpenAI gateway upstream failure route=%@ failureClass=%@ status=%@ errorDomain=%@ errorCode=%@ loopbackProxySafe=%@",
            diagnostic.route,
            diagnostic.failureClass.rawValue,
            status,
            errorDomain,
            errorCode,
            diagnostic.loopbackProxySafeApplied ? "true" : "false"
        )
    }

    func startIfNeeded() {
        self.listenerQueue.async { [self] in
            guard self.listener == nil else { return }

            do {
                let port = NWEndpoint.Port(rawValue: self.runtimeConfiguration.port)!
                let parameters = NWParameters.tcp
                parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
                let listener = try NWListener(using: parameters)
                listener.newConnectionHandler = { [weak self] connection in
                    guard let self else { return }
                    connection.start(queue: self.listenerQueue)
                    self.receiveRequest(on: connection, buffer: RequestBuffer())
                }
                listener.stateUpdateHandler = { [weak self, weak listener] state in
                    guard let self, let listener, self.listener === listener else { return }
                    self.stateQueue.sync {
                        if case .ready = state { self.ready = true } else { self.ready = false }
                    }
                    if case .failed = state { self.listener = nil }
                }
                self.listener = listener
                listener.start(queue: self.listenerQueue)
            } catch {
                NSLog("codexbar OpenAI gateway failed to start: %@", error.localizedDescription)
            }
        }
    }

    func stop() {
        self.listenerQueue.sync {
            self.listener?.cancel()
            self.listener = nil
            self.stateQueue.sync {
                self.ready = false
                self.historyProofs.removeAll()
                self.lastRequest = nil
                self.lastIssue = nil
                self.pendingRoutes.removeAll()
            }
        }
    }

    func updateState(
        accounts: [TokenAccount],
        quotaSortSettings: CodexBarOpenAISettings.QuotaSortSettings,
        accountUsageMode: CodexBarOpenAIAccountUsageMode,
        reserveActiveAccountQuota: Bool = false,
        reserveActiveAccountQuotaPercent: Int = 5,
        loginPolicy: PoolLoginPolicy = .init(),
        defaultProxy: OpenAIAccountGatewayConfiguredProxy? = nil,
        proxyByAccountID: [String: OpenAIAccountGatewayConfiguredProxy] = [:]
    ) {
        let knownIDs = Set(accounts.map(\.accountId))
        let filteredProxyByAccountID = proxyByAccountID.filter { knownIDs.contains($0.key) }
        let proxiesInUse = Set(Array(filteredProxyByAccountID.values) + [defaultProxy].compactMap { $0 })
        self.stateQueue.async {
            self.recentFailures = self.recentFailures.filter { knownIDs.contains($0.key) }
            if self.accountUsageMode != accountUsageMode { self.lastIssue = nil }
            self.loginPolicy = loginPolicy
            self.accounts = accounts
            self.quotaSortSettings = quotaSortSettings
            self.accountUsageMode = accountUsageMode
            self.reserveActiveAccountQuota = reserveActiveAccountQuota
            self.reserveActiveAccountQuotaPercent = CodexBarOpenAISettings.normalizedReserveActiveAccountQuotaPercent(
                reserveActiveAccountQuotaPercent
            )
            self.defaultProxy = defaultProxy
            self.proxyByAccountID = filteredProxyByAccountID
            self.stickyBindings = self.stickyBindings.filter { knownIDs.contains($0.value.accountID) }
            self.historyProofs = self.historyProofs.filter { accountUsageMode == .aggregateGateway && knownIDs.contains($0.value.account) }
            self.runtimeBlockedAccounts = self.runtimeBlockedAccounts.filter { knownIDs.contains($0.key) }
            if let lastRoutedAccountID = self.lastRoutedAccountID,
               knownIDs.contains(lastRoutedAccountID) == false {
                self.lastRoutedAccountID = nil
            }
            self.pruneStickyBindingsLocked()
            let now = Date()
            var recovered = false
            for account in accounts {
                // lastChecked 是成功用量请求的开始时间。忽略迟到的旧快照及缺少窗口的默认零值。
                guard var block = self.runtimeBlockedAccounts[account.accountId],
                      block.quotaUntil > now, let checked = account.lastChecked,
                      checked > block.quotaReportedAt, checked <= now,
                      account.primaryLimitWindowSeconds != nil || account.primaryResetAt != nil,
                      !account.quotaExhausted else { continue }
                block.quotaUntil = .distantPast
                self.runtimeBlockedAccounts[account.accountId] = block
                recovered = true
            }
            self.pruneRuntimeBlockedAccountsLocked(now: now)
            if recovered {
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .gatewayActivityChanged, object: self)
                }
            }
        }
        self.pruneExplicitProxySessions(keeping: proxiesInUse)
    }

    func currentRoutedAccountID() -> String? {
        self.stateQueue.sync {
            self.lastRoutedAccountID
        }
    }

    func stickyBindingsSnapshot() -> [OpenAIAggregateStickyBindingSnapshot] {
        self.stateQueue.sync {
            self.pruneStickyBindingsLocked()
            return self.stickyBindings.map { key, value in
                OpenAIAggregateStickyBindingSnapshot(
                    threadID: key,
                    accountID: value.accountID,
                    updatedAt: value.updatedAt
                )
            }
            .sorted { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt {
                    return lhs.updatedAt > rhs.updatedAt
                }
                return lhs.threadID < rhs.threadID
            }
        }
    }

    @discardableResult
    func clearStickyBinding(threadID: String) -> Bool {
        let removed = stateQueue.sync { stickyBindings.removeValue(forKey: threadID) != nil }
        if removed { NotificationCenter.default.post(name: .gatewayActivityChanged, object: self) }
        return removed
    }

    func clearStickyBinding(ifUnchanged binding: OpenAIAggregateStickyBindingSnapshot) -> Bool {
        let removed = stateQueue.sync {
            pruneStickyBindingsLocked()
            guard let current = stickyBindings[binding.threadID],
                  current.updatedAt == binding.updatedAt, current.accountID == binding.accountID,
                  !pendingSockets.values.contains(where: { $0.account == binding.accountID }),
                  !pendingRoutes.values.contains(where: { $0.key == binding.threadID }) else { return false }
            stickyBindings.removeValue(forKey: binding.threadID)
            return true
        }
        if removed { NotificationCenter.default.post(name: .gatewayActivityChanged, object: self) }
        return removed
    }

    // 仅由该连接串行的 receive 回调访问。按实际收包增长，不按对端声明的长度提前分配。
    private final class RequestBuffer: @unchecked Sendable {
        var bytes = Data()
        var expectedSize = 0
    }

    private func receiveRequest(on connection: NWConnection, buffer: RequestBuffer) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 131_072) { [weak self] data, _, isComplete, error in
            guard let self else { return }

            if let error {
                NSLog("codexbar OpenAI gateway receive failed: %@", error.localizedDescription)
                connection.cancel()
                return
            }

            if let data { buffer.bytes.append(data) }
            if buffer.bytes.count >= buffer.expectedSize,
               let request = self.parseRequest(from: buffer.bytes, buffer: buffer) {
                self.handle(request: request, on: connection)
                return
            }

            if isComplete {
                connection.cancel()
                return
            }

            self.receiveRequest(on: connection, buffer: buffer)
        }
    }

    private func parseRequest(from data: Data, buffer: RequestBuffer? = nil) -> ParsedGatewayRequest? {
        let delimiter = Data("\r\n\r\n".utf8)
        guard let headerRange = data.range(of: delimiter) else { return nil }

        let headerData = data.subdata(in: 0..<headerRange.lowerBound)
        guard let headerText = String(data: headerData, encoding: .utf8) else { return nil }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let requestParts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard requestParts.count >= 3 else { return nil }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let separator = line.firstIndex(of: ":") else { continue }
            let name = line[..<separator].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = line[line.index(after: separator)...].trimmingCharacters(in: .whitespacesAndNewlines)
            headers[name] = value
        }

        let contentLength = Int(headers["content-length"] ?? "") ?? 0
        let bodyOffset = headerRange.upperBound
        guard contentLength >= 0, contentLength <= Int.max - bodyOffset else { return nil }
        guard contentLength <= data.count - bodyOffset else {
            buffer?.expectedSize = bodyOffset + contentLength
            return nil
        }

        let body = data.subdata(in: bodyOffset..<(bodyOffset + contentLength))
        return ParsedGatewayRequest(
            method: String(requestParts[0]),
            path: String(requestParts[1]),
            headers: headers,
            body: body
        )
    }

    private func handle(request: ParsedGatewayRequest, on connection: NWConnection) {
        if let legacy = self.stateQueue.sync(execute: { self.legacyRoute }) {
            // 旧聚合路径、图片及未识别的请求一律拒绝，不能落入官方账号候选池。
            guard request.path.hasPrefix(legacy.prefix + "/"),
                  request.headers["host"] == "127.0.0.1:\(self.runtimeConfiguration.port)" else {
                self.sendJSONResponse(on: connection, statusCode: 409,
                                      body: #"{"error":{"message":"Route changed. Restart Codex and resume this thread."}}"#)
                return
            }
            if request.method == "GET" {
                // Codex 内置 openai 可能先尝试 WebSocket，426 使其改用同地址的 HTTP。
                self.sendJSONResponse(on: connection, statusCode: 426,
                                      body: #"{"error":{"message":"Use HTTP Responses."}}"#)
                return
            }
            Task { await self.relayLegacyRequest(request, via: legacy, on: connection) }
            return
        }
        let method = request.method.uppercased()
        let route = OpenAIAccountGatewayResponsesRoute(requestPath: request.path)

        switch (method, route) {
        case ("GET", .responses):
            let state = snapshot()
            if state.accountUsageMode == .aggregateGateway && state.loginPolicy.preferHTTP {
                // 自动模式让 Codex 使用可逐轮重新选账号的 HTTP，保留用户显式开启的 WebSocket。
                self.sendJSONResponse(on: connection, statusCode: 426,
                                      body: #"{"error":{"message":"Use HTTP Responses for account pooling."}}"#)
                return
            }
            Task {
                await self.handleResponsesWebSocketUpgrade(request: request, on: connection)
            }
        case ("POST", let route?):
            Task {
                await self.forwardResponsesRequest(request, on: connection, route: route)
            }
        default:
            self.sendJSONResponse(
                on: connection,
                statusCode: 404,
                body: #"{"error":{"message":"not found"}}"#
            )
        }
    }

    private func relayLegacyRequest(_ request: ParsedGatewayRequest, via route: LegacyThreadRoute,
                                    on connection: NWConnection) async {
        var started = false
        do {
            let upstream = try route.upstream(request)
            guard self.stateQueue.sync(execute: { self.legacyRoute == route }) else { throw URLError(.cancelled) }
            let (bytes, response) = try await NoRouteRedirect.session.bytes(for: upstream)
            guard let http = response as? HTTPURLResponse, !(300...399).contains(http.statusCode) else {
                throw URLError(.badServerResponse)
            }
            let type = http.value(forHTTPHeaderField: "Content-Type") ?? "application/json"
            let headers = "HTTP/1.1 \(http.statusCode) \(HTTPURLResponse.localizedString(forStatusCode: http.statusCode))\r\nContent-Type: \(type)\r\nConnection: close\r\n\r\n"
            started = true
            try await self.send(Data(headers.utf8), on: connection)
            var buffer = Data()
            for try await byte in bytes {
                buffer.append(byte)
                if byte == 10 || buffer.count >= 16384 {
                    try await self.send(buffer, on: connection)
                    buffer.removeAll(keepingCapacity: true)
                }
            }
            if !buffer.isEmpty { try await self.send(buffer, on: connection) }
            connection.cancel()
        } catch {
            if started { connection.cancel() }
            else {
                self.sendJSONResponse(on: connection, statusCode: 502,
                                      body: #"{"error":{"message":"Selected provider failed. No OpenAI fallback."}}"#)
            }
        }
    }

    private func handleResponsesWebSocketUpgrade(
        request: ParsedGatewayRequest,
        on connection: NWConnection
    ) async {
        guard request.headers["upgrade"]?.lowercased() == "websocket",
              let secKey = request.headers["sec-websocket-key"],
              secKey.isEmpty == false else {
            self.sendJSONResponse(
                on: connection,
                statusCode: 400,
                body: #"{"error":{"message":"websocket upgrade headers are missing"}}"#
            )
            return
        }

        let stickyKey = self.stickySessionKey(for: request.headers)
        do {
            // 上游通常要等客户端发出 response.create。先完成握手，避免两端互等首帧。
            let established = try await self.establishUpstreamWebSocket(request: request, stickyKey: stickyKey)
            let response = self.makeWebSocketHandshakeResponse(
                for: secKey,
                selectedProtocol: established.selectedProtocol
            )
            try await self.send(Data(response.utf8), on: connection)

            let link = SocketLink(request, stickyKey, established.task, established.account.accountId, established.selectedProtocol)
            self.pipeUpstreamMessages(link, to: connection)
            self.receiveClientWebSocketMessages(on: connection, link: link, buffer: Data(), fragments: WebSocketFragmentState())
        } catch {
            if let body = quotaWaitBody(request, route: .responses) {
                self.sendJSONResponse(on: connection, statusCode: 429, body: body)
                return
            }
            self.sendJSONResponse(
                on: connection,
                statusCode: 502,
                body: #"{"error":{"message":"failed to establish upstream websocket"}}"#
            )
        }
    }

    private func snapshot() -> OpenAIAccountGatewaySnapshot {
        self.stateQueue.sync {
            self.pruneStickyBindingsLocked()
            return OpenAIAccountGatewaySnapshot(
                accounts: self.accounts,
                quotaSortSettings: self.quotaSortSettings,
                accountUsageMode: self.accountUsageMode,
                reserveActiveAccountQuota: self.reserveActiveAccountQuota,
                reserveActiveAccountQuotaPercent: self.reserveActiveAccountQuotaPercent,
                loginPolicy: self.loginPolicy,
                defaultProxy: self.defaultProxy,
                proxyByAccountID: self.proxyByAccountID,
                stickyBindings: self.stickyBindings,
                runtimeBlockedUntilByAccountID: self.runtimeBlockedAccounts.mapValues(\.retryAt)
            )
        }
    }

    private func threadKey(_ headers: [String: String]) -> String? {
        [headers["session_id"], headers["conversation_id"]]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }

    private func stickySessionKey(for headers: [String: String]) -> String? {
        if let thread = threadKey(headers) { return thread }
        guard let window = headers["x-codex-window-id"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !window.isEmpty else { return nil }
        return window
    }

    private func stickySessionKey(
        for request: ParsedGatewayRequest,
        route: OpenAIAccountGatewayResponsesRoute
    ) -> String? {
        if let headerKey = self.stickySessionKey(for: request.headers) {
            return headerKey
        }
        guard route == .compact else { return nil }
        return self.compactSessionSeed(from: request.body)
    }

    private func compactSessionSeed(from body: Data) -> String? {
        guard let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            return nil
        }
        let candidates = [
            json["prompt_cache_key"] as? String,
            json["session_id"] as? String,
            json["conversation_id"] as? String,
        ]
        return candidates
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { $0.isEmpty == false })
    }

    // 有明确轮次标识时，同一轮重试和工具回传保持绑定。缺少标识时只认末尾用户输入。
    private func userTurnID(_ request: ParsedGatewayRequest) -> String? {
        if let id = request.headers["x-codex-turn-id"], !id.isEmpty { return id }
        if let raw = request.headers["x-codex-turn-metadata"], let info = jsonObject(from: raw),
           let id = (info["turn_id"] ?? info["turnId"]) as? String, !id.isEmpty { return id }
        return nil
    }

    private func startsUserTurn(_ request: ParsedGatewayRequest, turnID: String?, binding: StickyBinding, candidateID: String) -> Bool {
        if let turnID, turnID == binding.turnID { return false }
        guard let body = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
              body["conversation"] == nil,
              !(body["input"] as? [[String: Any]] ?? []).contains(where: { $0["type"] as? String == "item_reference" }) else { return false }
        // 跨账号前须能用完整历史替代私有引用。
        if body["previous_response_id"] is String,
           completeHistoryRequest(request, account: candidateID).body == request.body { return false }
        if let input = body["input"] as? String { return !input.isEmpty }
        guard let last = (body["input"] as? [Any])?.last as? [String: Any],
              last["role"] as? String == "user" else { return false }
        return last["type"] == nil || last["type"] as? String == "message"
    }

    // 保留初次排序，每次换号重新读取凭据、预留线和阻断状态。
    private func retryAccount(_ id: String, mode: CodexBarOpenAIAccountUsageMode) -> TokenAccount? {
        let current = snapshot()
        guard current.accountUsageMode == mode else { return nil }
        return current.accounts.first { $0.accountId == id && current.permits($0, at: Date()) }
    }

    private func candidates(
        for snapshot: OpenAIAccountGatewaySnapshot, stickyKey: String?,
        responsesRequest: ParsedGatewayRequest? = nil, turnID: String? = nil
    ) -> [TokenAccount] {
        let now = Date()
        let usable = snapshot.accounts.filter { snapshot.permits($0, at: now) }
        guard snapshot.accountUsageMode == .aggregateGateway else { return usable }
        var ordered = OpenAIAccountListLayout.routingOrder(
            usable, quotaSortSettings: snapshot.quotaSortSettings, manualOrder: snapshot.loginPolicy.manualOrder
        )
        if let stickyKey, let binding = snapshot.stickyBindings[stickyKey],
           let index = ordered.firstIndex(where: { $0.accountId == binding.accountID }), index > 0 {
            if let request = responsesRequest,
               startsUserTurn(request, turnID: turnID, binding: binding, candidateID: ordered[0].accountId) {
                return ordered
            }
            let bound = ordered.remove(at: index)
            ordered.insert(bound, at: 0)
        }
        return ordered
    }

    // 迟到的响应仍交给原调用方，但不得撤销已完成的换号或恢复已失效的绑定。
    private func canCommitRouteLocked(_ accountID: String, key: String?, receivedAt: ContinuousClock.Instant) -> Bool {
        guard accounts.contains(where: { $0.accountId == accountID }),
              (runtimeBlockedAccounts[accountID]?.retryAt ?? .distantPast) <= Date() else { return false }
        if let key, let bound = stickyBindings[key], bound.receivedAt > receivedAt { return false }
        return true
    }

    private func bind(stickyKey: String?, accountID: String, receivedAt: ContinuousClock.Instant = .now, turnID: String? = nil) {
        var routeChanged = false
        var shouldRecordRoute = false
        self.stateQueue.sync {
            guard canCommitRouteLocked(accountID, key: stickyKey, receivedAt: receivedAt) else { return }
            // A sticky thread can fail over to the same account another thread just used.
            if let base = self.accounts.first(where: { $0.isActive }),
               (self.runtimeBlockedAccounts[base.accountId]?.quotaUntil ?? .distantPast) > Date() {
                routeChanged = true
            }
            if self.lastRoutedAccountID != accountID {
                self.lastRoutedAccountID = accountID
                shouldRecordRoute = true
                routeChanged = true
            }
            if let stickyKey, stickyKey.isEmpty == false {
                if self.stickyBindings[stickyKey]?.accountID != accountID {
                    shouldRecordRoute = true
                }
                self.stickyBindings[stickyKey] = StickyBinding(
                    turnID: turnID ?? self.stickyBindings[stickyKey]?.turnID,
                    receivedAt: receivedAt,
                    accountID: accountID,
                    updatedAt: Date()
                )
            }
            self.pruneStickyBindingsLocked()
        }
        if shouldRecordRoute { NotificationCenter.default.post(name: .gatewayActivityChanged, object: self) }
        if shouldRecordRoute, let stickyKey, stickyKey.isEmpty == false {
            self.routeJournalStore.recordRoute(
                threadID: stickyKey,
                accountID: accountID,
                timestamp: Date()
            )
        }
        if routeChanged {
            NotificationCenter.default.post(
                name: .openAIAccountGatewayDidRouteAccount,
                object: self,
                userInfo: ["accountID": accountID]
            )
        }
    }

    private func clearBinding(stickyKey: String?, accountID: String, receivedAt: ContinuousClock.Instant) {
        guard let stickyKey, stickyKey.isEmpty == false else { return }
        let removed = stateQueue.sync {
            guard let binding = stickyBindings[stickyKey], binding.accountID == accountID, binding.receivedAt <= receivedAt else { return false }
            stickyBindings.removeValue(forKey: stickyKey)
            return true
        }
        if removed { NotificationCenter.default.post(name: .gatewayActivityChanged, object: self) }
    }

    private func pruneStickyBindingsLocked() {
        let expirationInterval: TimeInterval = 60 * 60 * 6
        let cutoff = Date().addingTimeInterval(-expirationInterval)
        self.stickyBindings = self.stickyBindings.filter { $0.value.updatedAt >= cutoff }

        let maxEntries = 256
        guard self.stickyBindings.count > maxEntries else { return }
        let sortedKeys = self.stickyBindings
            .sorted { $0.value.updatedAt < $1.value.updatedAt }
            .map(\.key)
        for key in sortedKeys.prefix(self.stickyBindings.count - maxEntries) {
            self.stickyBindings.removeValue(forKey: key)
        }
    }

    private func pruneRuntimeBlockedAccountsLocked(now: Date = Date()) {
        self.runtimeBlockedAccounts = self.runtimeBlockedAccounts.filter {
            $0.value.retryAt.timeIntervalSince(now) > 0
        }
    }

    private func runtimeBlockAccount(
        _ account: TokenAccount,
        suggestedRetryAt: Date?,
        exhausted: Bool = false
    ) {
        let retryAt = self.resolvedRuntimeBlockRetryAt(
            for: account,
            suggestedRetryAt: suggestedRetryAt
        )
        self.stateQueue.sync {
            // 有明确阻断期限后，以该期限为准，避免最近失败记录再阻止调度五分钟。
            if self.recentFailures[account.accountId]?.0 == 429 {
                self.recentFailures.removeValue(forKey: account.accountId)
            }
            var block = self.runtimeBlockedAccounts[account.accountId] ?? RuntimeBlockedAccount()
            if exhausted {
                block.quotaReportedAt = Date()
                block.quotaUntil = max(block.quotaUntil, retryAt)
            } else {
                block.limitedUntil = max(block.limitedUntil, retryAt)
            }
            self.runtimeBlockedAccounts[account.accountId] = block
            if self.lastRoutedAccountID == account.accountId {
                self.lastRoutedAccountID = nil
            }
            self.pruneRuntimeBlockedAccountsLocked()
        }
        NotificationCenter.default.post(name: .gatewayActivityChanged, object: self)
    }

    private func resolvedRuntimeBlockRetryAt(
        for account: TokenAccount,
        suggestedRetryAt: Date?
    ) -> Date {
        let now = Date()
        if let suggestedRetryAt,
           suggestedRetryAt.timeIntervalSince(now) > 0 {
            return suggestedRetryAt
        }
        if account.quotaExhausted,
           let availabilityResetAt = account.availabilityResetAt(now: now),
           availabilityResetAt.timeIntervalSince(now) > 0 {
            return availabilityResetAt
        }
        return now.addingTimeInterval(10 * 60)
    }

    private func runtimeBlockAccountStatusIfNeeded(
        statusCode: Int,
        response: HTTPURLResponse?,
        account: TokenAccount
    ) {
        guard statusCode == 429 else { return }
        guard let retryAt = self.retryAt(from: response) else { return }
        self.runtimeBlockAccount(
            account,
            suggestedRetryAt: retryAt
        )
    }

    private func retryAt(from response: HTTPURLResponse?) -> Date? {
        guard let retryAfter = response?.value(forHTTPHeaderField: "Retry-After") else { return nil }
        return self.retryAt(fromRetryAfterValue: retryAfter)
    }

    private func retryAt(fromRetryAfterValue value: String) -> Date? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let seconds = TimeInterval(trimmed) {
            return Date().addingTimeInterval(seconds)
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: trimmed)
    }

    private func noteQuotaInterruption(_ signal: OpenAIAccountProtocolSignal, threadID: String?) {
        guard signal.exhausted, let threadID, let uuid = CodexQuotaResumeObservationStore.threadUUID(threadID),
              snapshot().accountUsageMode == .aggregateGateway else { return }
        NotificationCenter.default.post(name: .poolQuotaInterrupted, object: self,
                                        userInfo: ["threadID": uuid, "time": Date()])
    }

    private func handleInBandAccountSignalIfNeeded(
        text: String,
        accountID: String,
        stickyKey: String?,
        receivedAt: ContinuousClock.Instant = .now,
        threadID: String? = nil
    ) -> Bool {
        guard let signal = self.accountProtocolSignal(in: text),
              let account = self.account(withID: accountID) else {
            return false
        }

        self.runtimeBlockAccount(account, suggestedRetryAt: signal.retryAt, exhausted: signal.exhausted)
        self.clearBinding(stickyKey: stickyKey, accountID: accountID, receivedAt: receivedAt)
        noteQuotaInterruption(signal, threadID: threadID)
        return true
    }

    private func account(withID accountID: String) -> TokenAccount? {
        self.stateQueue.sync {
            self.accounts.first(where: { $0.accountId == accountID })
        }
    }

    private func gatewayFailureBody(_ failure: OpenAIAccountGatewayUpstreamFailure?, accountID: String,
                                    request: ParsedGatewayRequest, route: OpenAIAccountGatewayResponsesRoute) -> String {
        let error = failure?.underlyingError as NSError?
        if error?.domain == NSURLErrorDomain, error?.code == URLError.secureConnectionFailed.rawValue {
            showIssue(.tls, receivedAt: request.receivedAt, accountID: accountID, route: route)
            return #"{"error":{"code":"upstream_tls_error","message":"codexbar could not establish a secure connection to the upstream service."}}"#
        }
        if error?.code != URLError.cancelled.rawValue {
            showIssue(error?.domain == NSURLErrorDomain && failure?.failureClass == .transport ? .network : .http(502),
                      receivedAt: request.receivedAt, accountID: accountID, route: route)
        }
        return #"{"error":{"message":"codexbar gateway failed to reach OpenAI upstream"}}"#
    }

    private func quotaWaitBody(_ request: ParsedGatewayRequest, route: OpenAIAccountGatewayResponsesRoute, socketEvent: Bool = false) -> String? {
        let pool = snapshot()
        guard route == .responses || route == .compact, pool.accountUsageMode == .aggregateGateway else { return nil }
        let blocked = trafficSnapshot().exhausted
        let now = Date()
        let usable = pool.accounts.filter { !$0.isSuspended && !$0.tokenExpired && ($0.expiresAt ?? .distantFuture) > now }
        guard !usable.isEmpty, usable.allSatisfy({
            $0.quotaExhausted || blocked.contains($0.accountId) || pool.reservesOrdinaryQuota(for: $0)
        }) else { return nil }
        showIssue(.quota, receivedAt: request.receivedAt)
        if route == .responses {
            noteQuotaInterruption(.init(exhausted: true, message: nil, retryAt: nil), threadID: threadKey(request.headers))
        }
        let error = #"{"type":"usage_limit_reached","code":"usage_limit_exceeded","message":"No pool quota available outside the configured reserve."}"#
        return socketEvent ? #"{"type":"error","error":\#(error)}"# : #"{"error":\#(error)}"#
    }

    private func forwardResponsesRequest(
        _ request: ParsedGatewayRequest,
        on connection: NWConnection,
        route: OpenAIAccountGatewayResponsesRoute
    ) async {
        _ = await self.routePOSTResponsesCandidates(
            request,
            route: route,
            onNoCandidates: {
                if let body = self.quotaWaitBody(request, route: route) {
                    self.sendJSONResponse(on: connection, statusCode: 429, body: body)
                    return
                }
                self.showIssue(.noAccount, receivedAt: request.receivedAt)
                self.sendJSONResponse(
                    on: connection,
                    statusCode: 503,
                    body: #"{"error":{"message":"aggregate gateway unavailable: no routable OpenAI account"}}"#
                )
            },
            onSyntheticGatewayFailure: { failure, id in
                self.sendJSONResponse(
                    on: connection,
                    statusCode: 502,
                    body: self.gatewayFailureBody(failure, accountID: id, request: request, route: route)
                )
            }
        ) { response, bytes, account, stickyKey, allowInBandFailover, sent in
            let disposition: OpenAIAccountGatewayPOSTDisposition
            do {
                disposition = try await self.stream(
                    result: (response, bytes),
                    request: sent,
                    isResponses: route == .responses,
                    account: account,
                    stickyKey: stickyKey,
                    to: connection,
                    allowInBandFailover: allowInBandFailover
                )
            } catch let early as OpenAIAccountGatewayPreBytePOSTFailure {
                throw early
            } catch {
                // 已尝试向下游写入，禁止追加第二份 HTTP 响应、重新绑定或重放。
                self.showIssue(.interrupted, receivedAt: request.receivedAt)
                self.reportPOSTFailureDiagnostic(route: route, failure: self.resolvedPOSTFailure(from: error))
                connection.cancel()
                return .completed((), bindSticky: false)
            }
            switch disposition {
            case .streamed(let bindSticky):
                if bindSticky {
                    self.showIssue(response.statusCode < 400 ? nil : .http(response.statusCode), receivedAt: request.receivedAt)
                } else {
                    let exhausted = self.trafficSnapshot().exhausted.contains(account.accountId)
                    self.showIssue(exhausted ? .quota : (self.snapshot().runtimeBlockedUntilByAccountID[account.accountId] != nil ? .http(429) : .interrupted), receivedAt: request.receivedAt)
                }
                return .completed((), bindSticky: bindSticky)
            case .accountSignal:
                return .retryNextCandidate
            }
        }
    }

    private func proxyPOSTResponses(
        _ request: ParsedGatewayRequest,
        account: TokenAccount,
        route: OpenAIAccountGatewayResponsesRoute
    ) async throws -> (response: HTTPURLResponse, bytes: URLSession.AsyncBytes) {
        let normalizedBody = request.headers["content-encoding"] == nil
            ? self.normalizeRequestBody(request.body, route: route) : request.body
        var upstreamRequest = URLRequest(url: route.upstreamURL(using: self.runtimeConfiguration))
        upstreamRequest.httpMethod = "POST"
        upstreamRequest.httpBody = normalizedBody
        let mutableRequest = (upstreamRequest as NSURLRequest).mutableCopy() as! NSMutableURLRequest
        URLProtocol.setProperty(
            normalizedBody,
            forKey: Self.mockRequestBodyPropertyKey,
            in: mutableRequest
        )
        upstreamRequest = mutableRequest as URLRequest

        for (name, value) in request.headers {
            switch name {
            case "host", "content-length", "authorization", "chatgpt-account-id", "connection", "originator":
                continue
            default:
                upstreamRequest.setValue(value, forHTTPHeaderField: name)
            }
        }

        upstreamRequest.setValue("Bearer \(account.accessToken)", forHTTPHeaderField: "authorization")
        upstreamRequest.setValue(account.remoteAccountId, forHTTPHeaderField: "chatgpt-account-id")
        upstreamRequest.setValue(OpenAIAccountGatewayConfiguration.originator, forHTTPHeaderField: "originator")
        switch route {
        case .responses:
            upstreamRequest.setValue("responses=experimental", forHTTPHeaderField: "OpenAI-Beta")
        case .compact:
            upstreamRequest.setValue("responses=experimental", forHTTPHeaderField: "OpenAI-Beta")
            upstreamRequest.setValue("application/json", forHTTPHeaderField: "accept")
            if upstreamRequest.value(forHTTPHeaderField: "version") == nil {
                upstreamRequest.setValue(OpenAIAccountGatewayConfiguration.defaultCodexCLIVersion, forHTTPHeaderField: "version")
            }
            if let compactSessionSeed = self.compactSessionSeed(from: request.body) {
                if upstreamRequest.value(forHTTPHeaderField: "session_id") == nil {
                    upstreamRequest.setValue(compactSessionSeed, forHTTPHeaderField: "session_id")
                }
                if upstreamRequest.value(forHTTPHeaderField: "conversation_id") == nil {
                    upstreamRequest.setValue(compactSessionSeed, forHTTPHeaderField: "conversation_id")
                }
            }
        case .images, .imagesEdits:
            break
        }

        let (bytes, response) = try await self.upstreamSession(for: account, route: route).bytes(for: upstreamRequest)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw OpenAIAccountGatewayUpstreamFailure.protocolViolation(URLError(.badServerResponse))
        }

        return (httpResponse, bytes)
    }

    private func normalizeRequestBody(_ body: Data, route: OpenAIAccountGatewayResponsesRoute) -> Data {
        switch route {
        case .responses:
            return self.normalizeResponsesRequestBody(body)
        case .compact:
            return self.normalizeCompactRequestBody(body)
        case .images, .imagesEdits:
            return body
        }
    }

    private func makeUpstreamWebSocketTask(
        request: ParsedGatewayRequest,
        account: TokenAccount
    ) throws -> URLSessionWebSocketTask {
        guard var components = URLComponents(
            url: self.runtimeConfiguration.upstreamResponsesURL,
            resolvingAgainstBaseURL: false
        ) else {
            throw URLError(.badURL)
        }
        #if DEBUG
        components.scheme = components.host == "127.0.0.1" && components.scheme == "ws" ? "ws" : "wss"
        #else
        components.scheme = "wss"
        #endif
        guard let upstreamURL = components.url else { throw URLError(.badURL) }

        var upstreamRequest = URLRequest(url: upstreamURL)
        for (name, value) in request.headers {
            switch name {
            case "host",
                 "connection",
                 "upgrade",
                 "sec-websocket-version",
                 "sec-websocket-key",
                  "sec-websocket-extensions",
                 "authorization",
                 "chatgpt-account-id",
                 "originator":
                continue
            default:
                upstreamRequest.setValue(value, forHTTPHeaderField: name)
            }
        }

        upstreamRequest.setValue("Bearer \(account.accessToken)", forHTTPHeaderField: "authorization")
        upstreamRequest.setValue(account.remoteAccountId, forHTTPHeaderField: "chatgpt-account-id")
        upstreamRequest.setValue(OpenAIAccountGatewayConfiguration.originator, forHTTPHeaderField: "originator")

        let task = self.upstreamSession(for: account, route: .responses).webSocketTask(with: upstreamRequest)
        task.resume()
        return task
    }

    private func upstreamSession(
        for account: TokenAccount,
        route: OpenAIAccountGatewayResponsesRoute
    ) -> URLSession {
        let usesImagesTimeout = route == .images || route == .imagesEdits
        guard let proxy = self.configuredProxy(forAccountID: account.accountId) else {
            return usesImagesTimeout ? self.imagesURLSession : self.urlSession
        }
        return self.explicitProxySession(for: proxy, usesImagesTimeout: usesImagesTimeout)
    }

    private func configuredProxy(forAccountID accountID: String) -> OpenAIAccountGatewayConfiguredProxy? {
        self.stateQueue.sync {
            self.proxyByAccountID[accountID] ?? self.defaultProxy
        }
    }

    private func explicitProxySession(
        for proxy: OpenAIAccountGatewayConfiguredProxy,
        usesImagesTimeout: Bool
    ) -> URLSession {
        self.explicitProxySessionQueue.sync {
            if usesImagesTimeout {
                if let existing = self.explicitProxyImagesSessions[proxy] {
                    return existing
                }
                let session = URLSession(
                    configuration: self.imagesUpstreamTransportConfiguration.makeURLSessionConfiguration(
                        explicitProxy: proxy
                    )
                )
                self.explicitProxyImagesSessions[proxy] = session
                return session
            }
            if let existing = self.explicitProxySessions[proxy] {
                return existing
            }
            let session = URLSession(
                configuration: self.upstreamTransportConfiguration.makeURLSessionConfiguration(
                    explicitProxy: proxy
                )
            )
            self.explicitProxySessions[proxy] = session
            return session
        }
    }

    private func pruneExplicitProxySessions(keeping proxies: Set<OpenAIAccountGatewayConfiguredProxy>) {
        self.explicitProxySessionQueue.async {
            self.explicitProxySessions = self.explicitProxySessions.filter { proxies.contains($0.key) }
            self.explicitProxyImagesSessions = self.explicitProxyImagesSessions.filter { proxies.contains($0.key) }
        }
    }

    private func normalizeResponsesRequestBody(_ body: Data) -> Data {
        guard var json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            return body
        }

        self.observeRequestedModel(json)
        json["store"] = false
        json["stream"] = true
        json.removeValue(forKey: "max_output_tokens")
        json.removeValue(forKey: "temperature")
        json.removeValue(forKey: "top_p")

        if json["instructions"] == nil || json["instructions"] is NSNull {
            json["instructions"] = ""
        }
        if json["tools"] == nil || json["tools"] is NSNull {
            json["tools"] = []
        }
        if json["parallel_tool_calls"] == nil || json["parallel_tool_calls"] is NSNull {
            json["parallel_tool_calls"] = false
        }

        var includes = (json["include"] as? [Any]) ?? []
        let hasReasoningMarker = includes.contains {
            ($0 as? String) == OpenAIAccountGatewayConfiguration.reasoningIncludeMarker
        }
        if hasReasoningMarker == false {
            includes.append(OpenAIAccountGatewayConfiguration.reasoningIncludeMarker)
        }
        json["include"] = includes

        guard JSONSerialization.isValidJSONObject(json),
              let data = try? JSONSerialization.data(withJSONObject: json) else {
            return body
        }
        return data
    }

    private func normalizeCompactRequestBody(_ body: Data) -> Data {
        guard var json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            return body
        }

        let allowedFields = [
            "model",
            "input",
            "instructions",
            "previous_response_id",
        ]
        json = json.filter { allowedFields.contains($0.key) }

        if json["instructions"] == nil || json["instructions"] is NSNull {
            json["instructions"] = ""
        }

        guard JSONSerialization.isValidJSONObject(json),
              let data = try? JSONSerialization.data(withJSONObject: json) else {
            return body
        }
        return data
    }

    private func routeUpstreamWebSocketCandidate<TaskType>(
        request: ParsedGatewayRequest,
        stickyKey: String?,
        attempt: (_ account: TokenAccount, _ requestedProtocol: String?, _ readyBudget: TimeInterval) async throws
            -> (task: TaskType, selectedProtocol: String?)
    ) async throws -> (task: TaskType, account: TokenAccount, selectedProtocol: String?) {
        let snapshot = self.snapshot()
        let candidates = self.candidates(for: snapshot, stickyKey: stickyKey)
        guard candidates.isEmpty == false else {
            throw URLError(.userAuthenticationRequired)
        }

        let requestedProtocol = request.headers["sec-websocket-protocol"]
        let readyBudget = self.upstreamTransportConfiguration.webSocketReadyBudget
        var lastFailure: Error = URLError(.cannotConnectToHost)
        var usedStickyContextRecovery = false

        for (index, initial) in candidates.enumerated() {
            guard let account = index == 0 ? initial : retryAccount(initial.accountId, mode: snapshot.accountUsageMode) else { continue }
            do {
                let established = try await attempt(account, requestedProtocol, readyBudget)
                self.trackStatus(account.accountId, 101)
                return (established.task, account, established.selectedProtocol)
            } catch {
                let failure = self.classifyWebSocketFailure(error)
                lastFailure = failure
                if !Task.isCancelled { self.trackStatus(account.accountId, failure.statusCode ?? 502) }
                if case .accountStatus(let statusCode) = failure {
                    self.runtimeBlockAccountStatusIfNeeded(
                        statusCode: statusCode,
                        response: nil,
                        account: account
                    )
                }
                if usedStickyContextRecovery {
                    throw failure
                }
                if failure.failoverDisposition == .failover,
                   index < candidates.count - 1 {
                    continue
                }
                if self.shouldAttemptStickyContextRecovery(
                    failure: failure,
                    snapshot: snapshot,
                    stickyKey: stickyKey,
                    failedAccountID: account.accountId,
                    candidateIndex: index,
                    candidateCount: candidates.count,
                    usedStickyContextRecovery: usedStickyContextRecovery
                ) {
                    usedStickyContextRecovery = true
                    continue
                }
                throw failure
            }
        }

        throw lastFailure
    }

    private func shouldAttemptStickyContextRecovery(
        failure: OpenAIAccountGatewayUpstreamFailure,
        snapshot: OpenAIAccountGatewaySnapshot,
        stickyKey: String?,
        failedAccountID: String,
        candidateIndex: Int,
        candidateCount: Int,
        usedStickyContextRecovery: Bool
    ) -> Bool {
        guard usedStickyContextRecovery == false,
              candidateIndex == 0,
              candidateCount > 1,
              let stickyKey,
              stickyKey.isEmpty == false,
              snapshot.stickyBindings[stickyKey]?.accountID == failedAccountID else {
            return false
        }

        switch failure {
        case .transport, .protocolViolation:
            return true
        case .accountStatus, .upstreamStatus:
            return false
        }
    }

    private func establishUpstreamWebSocket(
        request: ParsedGatewayRequest,
        stickyKey: String?
    ) async throws -> (task: URLSessionWebSocketTask, account: TokenAccount, selectedProtocol: String?) {
        try await self.routeUpstreamWebSocketCandidate(request: request, stickyKey: stickyKey) {
            account,
            requestedProtocol,
            readyBudget in
            let task = try self.makeUpstreamWebSocketTask(request: request, account: account)
            do {
                let selectedProtocol = try await self.awaitUpstreamWebSocketReady(
                    task,
                    requestedProtocol: requestedProtocol,
                    readyBudget: readyBudget
                )
                return (task, selectedProtocol)
            } catch {
                task.cancel(with: .goingAway, reason: nil)
                throw error
            }
        }
    }

    private func awaitUpstreamWebSocketReady(
        _ task: URLSessionWebSocketTask,
        requestedProtocol: String?,
        readyBudget: TimeInterval
    ) async throws -> String? {
        try await withThrowingTaskGroup(of: String?.self) { group in
            group.addTask { [weak self] in
                guard let self else { return nil }
                do {
                    try await self.sendPing(on: task)
                } catch {
                    throw self.classifyWebSocketReadyFailure(error, response: task.response)
                }
                return try self.validateUpstreamWebSocketHandshake(
                    task.response,
                    requestedProtocol: requestedProtocol
                )
            }
            group.addTask {
                let nanoseconds = UInt64((readyBudget * 1_000_000_000).rounded())
                try await Task.sleep(nanoseconds: nanoseconds)
                throw OpenAIAccountGatewayUpstreamFailure.transport(URLError(.timedOut))
            }

            guard let result = try await group.next() else {
                throw OpenAIAccountGatewayUpstreamFailure.transport(URLError(.timedOut))
            }
            group.cancelAll()
            return result
        }
    }

    private func sendPing(on task: URLSessionWebSocketTask) async throws {
        // AsyncThrowingStream 的等待可被任务组取消，即使上游永远没有回调。
        let pong = AsyncThrowingStream<Void, Error> { continuation in
            task.sendPing { error in
                if let error { continuation.finish(throwing: error) }
                else { continuation.finish() }
            }
        }
        for try await _ in pong {}
        try Task.checkCancellation()
    }

    nonisolated private func validateUpstreamWebSocketHandshake(
        _ response: URLResponse?,
        requestedProtocol: String?
    ) throws -> String? {
        guard let httpResponse = response as? HTTPURLResponse else {
            throw OpenAIAccountGatewayUpstreamFailure.transport(URLError(.cannotParseResponse))
        }

        if httpResponse.statusCode != 101 {
            if let failure = self.failureForHTTPStatus(httpResponse.statusCode) {
                throw failure
            }
            throw OpenAIAccountGatewayUpstreamFailure.protocolViolation(URLError(.badServerResponse))
        }

        let negotiatedProtocol = httpResponse.value(forHTTPHeaderField: "Sec-WebSocket-Protocol")
        if let requestedProtocol,
           requestedProtocol.isEmpty == false,
           let negotiatedProtocol,
           negotiatedProtocol.isEmpty {
            throw OpenAIAccountGatewayUpstreamFailure.protocolViolation(URLError(.cannotParseResponse))
        }
        return negotiatedProtocol
    }

    nonisolated private func classifyPOSTFailure(_ error: Error) -> OpenAIAccountGatewayUpstreamFailure {
        if let failure = error as? OpenAIAccountGatewayUpstreamFailure {
            return failure
        }
        if let urlError = error as? URLError,
           urlError.code == .badServerResponse || urlError.code == .cannotParseResponse {
            return .protocolViolation(urlError)
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain,
           nsError.code == URLError.badServerResponse.rawValue ||
            nsError.code == URLError.cannotParseResponse.rawValue {
            return .protocolViolation(error)
        }
        return .transport(error)
    }

    nonisolated private func classifyWebSocketFailure(_ error: Error) -> OpenAIAccountGatewayUpstreamFailure {
        if let failure = error as? OpenAIAccountGatewayUpstreamFailure {
            return failure
        }
        return .transport(error)
    }

    nonisolated private func classifyWebSocketReadyFailure(
        _ error: Error,
        response: URLResponse?
    ) -> OpenAIAccountGatewayUpstreamFailure {
        if let failure = error as? OpenAIAccountGatewayUpstreamFailure {
            return failure
        }

        if let httpResponse = response as? HTTPURLResponse {
            if let failure = self.failureForHTTPStatus(httpResponse.statusCode) {
                return failure
            }
            if httpResponse.statusCode != 101 {
                return .protocolViolation(error)
            }
        }

        return .transport(error)
    }

    nonisolated private func failureForHTTPStatus(_ statusCode: Int) -> OpenAIAccountGatewayUpstreamFailure? {
        if self.isAccountScopedStatus(statusCode) {
            return .accountStatus(statusCode)
        }
        if (500...599).contains(statusCode) {
            return .upstreamStatus(statusCode)
        }
        return nil
    }

    nonisolated private func isAccountScopedStatus(_ statusCode: Int) -> Bool {
        statusCode == 401 || statusCode == 403 || statusCode == 429
    }

    nonisolated private func shouldRetry(statusCode: Int) -> Bool {
        switch self.failureForHTTPStatus(statusCode)?.failoverDisposition {
        case .failover?:
            return true
        default:
            return false
        }
    }

    private func resolvedPOSTFailure(from error: Error) -> OpenAIAccountGatewayUpstreamFailure {
        if let preByteFailure = error as? OpenAIAccountGatewayPreBytePOSTFailure {
            return preByteFailure.failure
        }
        return self.classifyPOSTFailure(error)
    }

    private func routePOSTResponsesCandidates<Success>(
        _ request: ParsedGatewayRequest,
        route: OpenAIAccountGatewayResponsesRoute,
        onNoCandidates: () -> Success,
        onSyntheticGatewayFailure: (OpenAIAccountGatewayUpstreamFailure?, String) -> Success,
        consumeResult: (
            _ response: HTTPURLResponse,
            _ bytes: URLSession.AsyncBytes,
            _ account: TokenAccount,
            _ stickyKey: String?,
            _ allowInBandFailover: Bool,
            _ sent: ParsedGatewayRequest
        ) async throws -> OpenAIAccountGatewayPOSTAttemptOutcome<Success>
    ) async -> Success {
        let original = request
        let request = route == .responses || route == .compact ? original.routingRequest() : original
        if route == .responses, original.headers["content-encoding"] != nil,
           request.headers["content-encoding"] == nil,
           let body = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] {
            self.observeRequestedModel(body)
        }
        let snapshot = self.snapshot()
        let stickyKey = self.stickySessionKey(for: request, route: route)
        let turnID = route == .responses ? userTurnID(request) : nil
        let candidates = self.candidates(for: snapshot, stickyKey: stickyKey,
                                         responsesRequest: route == .responses ? request : nil, turnID: turnID)
        var usedStickyContextRecovery = false

        guard candidates.isEmpty == false else {
            return onNoCandidates()
        }

        for (index, initial) in candidates.enumerated() {
            guard let account = index == 0 ? initial : retryAccount(initial.accountId, mode: snapshot.accountUsageMode) else { continue }
            self.trackTraffic(account.accountId, key: stickyKey, receivedAt: request.receivedAt, delta: 1)
            defer { self.trackTraffic(account.accountId, key: stickyKey, receivedAt: request.receivedAt, delta: -1) }
            let canTryNextCandidate = usedStickyContextRecovery == false && index < candidates.count - 1
            do {
                let sent = route == .responses && snapshot.accountUsageMode == .aggregateGateway
                    ? completeHistoryRequest(request, account: account.accountId) : request
                let wire = original.headers["content-encoding"] != nil && sent.body == request.body ? original : sent
                let result = try await self.proxyPOSTResponses(wire, account: account, route: route)
                if (200...299).contains(result.response.statusCode) {
                    self.showIssue(nil, receivedAt: request.receivedAt, headersOnly: true)
                }
                self.trackStatus(account.accountId, result.response.statusCode)
                let responseFailure = self.failureForHTTPStatus(result.response.statusCode)
                if let failure = responseFailure {
                    self.reportPOSTFailureDiagnostic(route: route, failure: failure)
                }
                if self.shouldRetry(statusCode: result.response.statusCode) {
                    self.runtimeBlockAccountStatusIfNeeded(
                        statusCode: result.response.statusCode,
                        response: result.response,
                        account: account
                    )
                }
                if self.shouldRetry(statusCode: result.response.statusCode),
                   canTryNextCandidate {
                    if result.response.statusCode == 429, result.response.mimeType == "application/json" {
                        // This error body would otherwise be discarded before retrying.
                        var body = Data()
                        do {
                            for try await byte in result.bytes.prefix(16_384) { body.append(byte) }
                            if let signal = self.accountProtocolSignal(in: String(decoding: body, as: UTF8.self)),
                               signal.exhausted || signal.retryAt != nil {
                                self.runtimeBlockAccount(account, suggestedRetryAt: signal.retryAt ?? self.retryAt(from: result.response),
                                                         exhausted: signal.exhausted)
                            }
                        } catch { /* Preserve normal gateway failover on an unreadable error body. */ }
                    }
                    self.clearBinding(stickyKey: stickyKey, accountID: account.accountId, receivedAt: request.receivedAt)
                    continue
                }

                do {
                    let outcome = try await consumeResult(
                        result.response,
                        result.bytes,
                        account,
                        stickyKey,
                        canTryNextCandidate,
                        sent
                    )
                    switch outcome {
                    case .completed(let success, let bindSticky):
                        if self.shouldBindStickyAfterPOSTCompletion(
                            response: result.response,
                            usedStickyContextRecovery: usedStickyContextRecovery,
                            allowsBinding: bindSticky
                        ) {
                            self.bind(stickyKey: stickyKey, accountID: account.accountId, receivedAt: request.receivedAt, turnID: turnID)
                        }
                        return success
                    case .retryNextCandidate:
                        continue
                    }
                } catch {
                    let failure = self.resolvedPOSTFailure(from: error)
                    self.reportPOSTFailureDiagnostic(route: route, failure: failure)
                    if case .accountStatus(let statusCode) = failure {
                        self.runtimeBlockAccountStatusIfNeeded(
                            statusCode: statusCode,
                            response: nil,
                            account: account
                        )
                    }
                    if failure.failoverDisposition == .failover,
                       canTryNextCandidate {
                        self.clearBinding(stickyKey: stickyKey, accountID: account.accountId, receivedAt: request.receivedAt)
                        continue
                    }
                    if error is OpenAIAccountGatewayPreBytePOSTFailure,
                       self.shouldAttemptStickyContextRecovery(
                            failure: failure,
                            snapshot: snapshot,
                            stickyKey: stickyKey,
                            failedAccountID: account.accountId,
                            candidateIndex: index,
                            candidateCount: candidates.count,
                            usedStickyContextRecovery: usedStickyContextRecovery
                       ) {
                        usedStickyContextRecovery = true
                        continue
                    }
                    return onSyntheticGatewayFailure(failure, account.accountId)
                }
            } catch {
                let failure = self.resolvedPOSTFailure(from: error)
                if !Task.isCancelled && (error as? URLError)?.code != .cancelled {
                    self.trackStatus(account.accountId, failure.statusCode ?? 502)
                }
                self.reportPOSTFailureDiagnostic(route: route, failure: failure)
                if case .accountStatus(let statusCode) = failure {
                    self.runtimeBlockAccountStatusIfNeeded(
                        statusCode: statusCode,
                        response: nil,
                        account: account
                    )
                }
                if failure.failoverDisposition == .failover,
                   canTryNextCandidate {
                    self.clearBinding(stickyKey: stickyKey, accountID: account.accountId, receivedAt: request.receivedAt)
                    continue
                }
                if self.shouldAttemptStickyContextRecovery(
                    failure: failure,
                    snapshot: snapshot,
                    stickyKey: stickyKey,
                    failedAccountID: account.accountId,
                    candidateIndex: index,
                    candidateCount: candidates.count,
                    usedStickyContextRecovery: usedStickyContextRecovery
                ) {
                    usedStickyContextRecovery = true
                    continue
                }
                return onSyntheticGatewayFailure(failure, account.accountId)
            }
        }

        return onNoCandidates()
    }

    private func shouldBindStickyAfterPOSTCompletion(
        response: HTTPURLResponse,
        usedStickyContextRecovery: Bool,
        allowsBinding: Bool
    ) -> Bool {
        guard allowsBinding, (200...299).contains(response.statusCode) else { return false }
        guard usedStickyContextRecovery else { return true }
        return self.failureForHTTPStatus(response.statusCode) == nil
    }

    private func reportPOSTFailureDiagnostic(
        route: OpenAIAccountGatewayResponsesRoute,
        failure: OpenAIAccountGatewayUpstreamFailure
    ) {
        self.diagnosticsReporter(self.makePOSTFailureDiagnostic(route: route, failure: failure))
    }

    private func makePOSTFailureDiagnostic(
        route: OpenAIAccountGatewayResponsesRoute,
        failure: OpenAIAccountGatewayUpstreamFailure
    ) -> OpenAIAccountGatewayUpstreamFailureDiagnostic {
        let underlyingError = failure.underlyingError as NSError?
        return OpenAIAccountGatewayUpstreamFailureDiagnostic(
            route: route.diagnosticName,
            failureClass: failure.failureClass,
            statusCode: failure.statusCode,
            errorDomain: underlyingError?.domain,
            errorCode: underlyingError?.code,
            loopbackProxySafeApplied: self.upstreamTransportPolicy.loopbackProxySafeApplied
        )
    }

    private static let errorMarker = Data(#""error""#.utf8)
    private static let failedMarker = Data("response.failed".utf8)
    private static let completedMarker = Data("response.completed".utf8)

    private func stream(
        result: (response: HTTPURLResponse, bytes: URLSession.AsyncBytes),
        request: ParsedGatewayRequest,
        isResponses: Bool,
        account: TokenAccount,
        stickyKey: String?,
        to connection: NWConnection,
        allowInBandFailover: Bool
    ) async throws -> OpenAIAccountGatewayPOSTDisposition {
        let headers = self.renderResponseHeaders(from: result.response)
        let isEventStream = result.response
            .value(forHTTPHeaderField: "Content-Type")?
            .lowercased()
            .contains("text/event-stream") == true
        var didSendHeaders = false
        var didAttemptDownstreamWrite = false

        // Once any output is visible never replay this turn. Parse only terminal error
        // events, with bounded memory even for a single very large tool result.
        var event = Data()
        var overflow = false
        var blank = true
        var bindSticky = true
        func inspectEvent() {
            defer { event.removeAll(keepingCapacity: true); overflow = false }
            guard bindSticky, !overflow, !event.isEmpty else { return }
            // 普通流式增量只需转发，跳过逐行分割、去空白和 JSON 解析。
            guard event.range(of: Self.errorMarker) != nil ||
                  event.range(of: Self.failedMarker) != nil ||
                  event.range(of: Self.completedMarker) != nil else { return }
            let payload = self.ssePayload(from: String(decoding: event, as: UTF8.self))
            if isResponses, result.response.statusCode == 200, payload.contains("response.completed"),
               let object = self.jsonObject(from: payload), object["type"] as? String == "response.completed",
               let response = object["response"] as? [String: Any],
               self.snapshot().accountUsageMode == .aggregateGateway {
                self.rememberHistory(request, response: response, account: account.accountId)
                return
            }
            guard payload.contains("response.failed") || payload.contains("\"error\""), let object = self.jsonObject(from: payload),
                  let type = object["type"] as? String, ["response.failed", "error"].contains(type) else { return }
            guard let signal = self.accountProtocolSignal(in: payload) else { bindSticky = false; return }
            guard didSendHeaders else { return }
            bindSticky = false
            self.runtimeBlockAccount(account, suggestedRetryAt: signal.retryAt ?? self.retryAt(from: result.response), exhausted: signal.exhausted)
            self.clearBinding(stickyKey: stickyKey, accountID: account.accountId, receivedAt: request.receivedAt)
            self.noteQuotaInterruption(signal, threadID: isResponses ? threadKey(request.headers) : nil)
        }

        var buffer = Data()
        var iterator = result.bytes.makeAsyncIterator()
        while true {
            let nextByte: UInt8?
            do {
                nextByte = try await iterator.next()
            } catch {
                if didAttemptDownstreamWrite == false {
                    throw OpenAIAccountGatewayPreBytePOSTFailure(
                        failure: self.classifyPOSTFailure(error)
                    )
                }
                throw error
            }

            guard let byte = nextByte else { break }
            let eventEnded = isEventStream && byte == 10 && blank
            if isEventStream {
                if bindSticky {
                    if event.count < 1024 * 1024 { event.append(byte) } else { overflow = true }
                    if eventEnded { inspectEvent() }
                }
                if byte == 10 {
                    blank = true
                } else if byte != 13 { blank = false }
            }
            buffer.append(byte)
            if didSendHeaders == false {
                // 预读只在事件边界或达到上限时解析，避免逐字节重复复制大型 JSON。
                if buffer.count < 64 * 1024 && !eventEnded { continue }
                switch self.protocolPreviewDecision(
                    buffer: buffer,
                    isEventStream: isEventStream,
                    isFinal: false
                ) {
                case .needMoreData:
                    continue
                case .streamNow:
                    didAttemptDownstreamWrite = true
                    try await self.send(Data(headers.utf8), on: connection)
                    didSendHeaders = true
                case .accountSignal(let signal):
                    self.runtimeBlockAccount(account, suggestedRetryAt: signal.retryAt ?? self.retryAt(from: result.response), exhausted: signal.exhausted)
                    self.clearBinding(stickyKey: stickyKey, accountID: account.accountId, receivedAt: request.receivedAt)
                    if allowInBandFailover {
                        return .accountSignal(signal)
                    }
                    bindSticky = false
                    noteQuotaInterruption(signal, threadID: isResponses ? threadKey(request.headers) : nil)
                    didAttemptDownstreamWrite = true
                    try await self.send(Data(headers.utf8), on: connection)
                    didSendHeaders = true
                }
            }
            // 已决定转发后立即发送完整 SSE 事件，短回复无需等到连接关闭。
            if eventEnded || buffer.count >= 8192 {
                didAttemptDownstreamWrite = true
                try await self.send(buffer, on: connection)
                buffer.removeAll(keepingCapacity: true)
            }
        }

        if isEventStream { inspectEvent() }
        if didSendHeaders == false {
            switch self.protocolPreviewDecision(
                buffer: buffer,
                isEventStream: isEventStream,
                isFinal: true
            ) {
            case .needMoreData, .streamNow:
                didAttemptDownstreamWrite = true
                try await self.send(Data(headers.utf8), on: connection)
                didSendHeaders = true
            case .accountSignal(let signal):
                self.runtimeBlockAccount(account, suggestedRetryAt: signal.retryAt ?? self.retryAt(from: result.response), exhausted: signal.exhausted)
                self.clearBinding(stickyKey: stickyKey, accountID: account.accountId, receivedAt: request.receivedAt)
                if allowInBandFailover {
                    return .accountSignal(signal)
                }
                bindSticky = false
                noteQuotaInterruption(signal, threadID: isResponses ? threadKey(request.headers) : nil)
                didAttemptDownstreamWrite = true
                try await self.send(Data(headers.utf8), on: connection)
                didSendHeaders = true
            }
        }

        if buffer.isEmpty == false {
            didAttemptDownstreamWrite = true
            try await self.send(buffer, on: connection)
        }

        connection.cancel()
        return .streamed(bindSticky: bindSticky)
    }

    private func protocolPreviewDecision(
        buffer: Data,
        isEventStream: Bool,
        isFinal: Bool
    ) -> OpenAIAccountGatewayProtocolPreviewDecision {
        let previewLimit = 64 * 1024
        guard let text = String(data: buffer, encoding: .utf8) else {
            if isFinal || buffer.count >= previewLimit {
                return .streamNow
            }
            return .needMoreData
        }

        if isEventStream {
            let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
            // EOF can terminate the final error event without a trailing blank line.
            let components = normalized.components(separatedBy: "\n\n")
            let completeComponents = isFinal ? components : Array(components.dropLast())

            if completeComponents.isEmpty {
                if isFinal || buffer.count >= previewLimit {
                    if let signal = self.accountProtocolSignal(in: normalized) {
                        return .accountSignal(signal)
                    }
                    return .streamNow
                }
                return .needMoreData
            }

            for component in completeComponents where !component.isEmpty {
                let payload = self.ssePayload(from: component)
                if let signal = self.accountProtocolSignal(in: payload) {
                    return .accountSignal(signal)
                }
                if self.shouldKeepBufferingSSEPayload(payload) == false {
                    return .streamNow
                }
            }

            if isFinal || buffer.count >= previewLimit {
                return .streamNow
            }
            return .needMoreData
        }

        if isFinal {
            if let signal = self.accountProtocolSignal(in: text) {
                return .accountSignal(signal)
            }
            return .streamNow
        }

        if buffer.count >= previewLimit {
            if let signal = self.accountProtocolSignal(in: text) {
                return .accountSignal(signal)
            }
            return .streamNow
        }

        return .needMoreData
    }

    private func ssePayload(from event: String) -> String {
        let dataLines = event
            .components(separatedBy: "\n")
            .compactMap { line -> String? in
                if line.hasPrefix("data:") {
                    return line.dropFirst("data:".count).trimmingCharacters(in: .whitespaces)
                }
                return nil
            }

        if dataLines.isEmpty == false {
            return dataLines.joined(separator: "\n")
        }

        return event.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func shouldKeepBufferingSSEPayload(_ payload: String) -> Bool {
        guard let json = self.jsonObject(from: payload),
              let type = json["type"] as? String else {
            return false
        }

        switch type {
        case "response.created",
             "response.in_progress",
             "response.output_item.added",
             "response.content_part.added":
            return true
        default:
            return false
        }
    }

    private func webSocketMessageText(_ message: URLSessionWebSocketTask.Message) -> String? {
        switch message {
        case .string(let text):
            return text
        case .data(let data):
            return String(data: data, encoding: .utf8)
        @unknown default:
            return nil
        }
    }

    private func webSocketMessageByteCount(_ message: URLSessionWebSocketTask.Message) -> Int {
        switch message {
        case .string(let text):
            return text.utf8.count
        case .data(let data):
            return data.count
        @unknown default:
            return 0
        }
    }

    private func webSocketPreviewDecision(
        afterAppending message: URLSessionWebSocketTask.Message,
        buffered: inout [URLSessionWebSocketTask.Message],
        bufferedBytes: inout Int,
        previewLimitBytes: Int,
        previewLimitMessages: Int
    ) -> OpenAIAccountGatewayWebSocketPreviewDecision? {
        buffered.append(message)
        bufferedBytes += self.webSocketMessageByteCount(message)

        if let text = self.webSocketMessageText(message),
           let signal = self.accountProtocolSignal(in: text) {
            return .accountSignal(signal)
        }

        guard let text = self.webSocketMessageText(message),
              self.shouldKeepBufferingSSEPayload(text),
              bufferedBytes < previewLimitBytes,
              buffered.count < previewLimitMessages else {
            return .forward(buffered)
        }

        return nil
    }

    private func previewBufferedWebSocketMessages(
        _ messages: [URLSessionWebSocketTask.Message],
        previewLimitBytes: Int = 64 * 1024,
        previewLimitMessages: Int = 16
    ) -> OpenAIAccountGatewayWebSocketPreviewDecision {
        var buffered: [URLSessionWebSocketTask.Message] = []
        var bufferedBytes = 0

        for message in messages {
            if let decision = self.webSocketPreviewDecision(
                afterAppending: message,
                buffered: &buffered,
                bufferedBytes: &bufferedBytes,
                previewLimitBytes: previewLimitBytes,
                previewLimitMessages: previewLimitMessages
            ) {
                return decision
            }
        }

        return .forward(buffered)
    }

    private func accountProtocolSignal(in payload: String) -> OpenAIAccountProtocolSignal? {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else { return nil }

        if let json = self.jsonObject(from: trimmed) {
            if let type = json["type"] as? String, type.hasPrefix("response."), type != "response.failed",
               json["error"] == nil { return nil }
            guard var signal = self.accountProtocolSignal(in: json, rawText: trimmed) else { return nil }
            // Only structured errors can change a login. Plain rate limits just pause routing.
            let response = json["response"] as? [String: Any]
            let error = (json["error"] as? [String: Any]) ?? (response?["error"] as? [String: Any]) ?? response ?? json
            signal.exhausted = ["code", "type"].contains { key in
                guard let value = error[key] as? String else { return false }
                return ["usage_limit_exceeded", "usage_limit_reached", "insufficient_quota"].contains(value.lowercased())
            }
            return signal
        }

        if self.isRuntimeLimitSignal(code: nil, errorType: nil, message: trimmed) {
            return OpenAIAccountProtocolSignal(
                message: trimmed,
                retryAt: self.retryAt(fromHumanMessage: trimmed)
            )
        }

        return nil
    }

    private func accountProtocolSignal(
        in object: [String: Any],
        rawText: String
    ) -> OpenAIAccountProtocolSignal? {
        if object["error"] == nil, object["response"] == nil, let signal = self.makeProtocolSignal(
            code: object["code"] as? String,
            errorType: object["type"] as? String,
            message: object["message"] as? String,
            object: object,
            rawText: rawText
        ) {
            return signal
        }

        if let error = object["error"] as? [String: Any],
           let signal = self.makeProtocolSignal(
               code: error["code"] as? String,
               errorType: error["type"] as? String ?? object["type"] as? String,
               message: error["message"] as? String,
               object: error,
               rawText: rawText
           ) {
            return signal
        }

        if let response = object["response"] as? [String: Any] {
            if response["error"] == nil, let signal = self.makeProtocolSignal(
                code: response["code"] as? String,
                errorType: response["type"] as? String ?? object["type"] as? String,
                message: response["message"] as? String,
                object: response,
                rawText: rawText
            ) {
                return signal
            }

            if let error = response["error"] as? [String: Any],
               let signal = self.makeProtocolSignal(
                   code: error["code"] as? String,
                   errorType: error["type"] as? String ?? response["type"] as? String ?? object["type"] as? String,
                   message: error["message"] as? String,
                   object: error,
                   rawText: rawText
               ) {
                return signal
            }
        }

        return nil
    }

    private func makeProtocolSignal(
        code: String?,
        errorType: String?,
        message: String?,
        object: [String: Any],
        rawText: String
    ) -> OpenAIAccountProtocolSignal? {
        guard self.isRuntimeLimitSignal(code: code, errorType: errorType, message: message ?? rawText) else {
            return nil
        }

        let retryAt =
            self.retryAt(fromJSONObject: object) ??
            message.flatMap(self.retryAt(fromHumanMessage:)) ??
            self.retryAt(fromHumanMessage: rawText)
        return OpenAIAccountProtocolSignal(message: message, retryAt: retryAt)
    }

    private func isRuntimeLimitSignal(
        code: String?,
        errorType: String?,
        message: String?
    ) -> Bool {
        let normalizedCode = code?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let normalizedType = errorType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let normalizedMessage = message?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""

        if normalizedCode.contains("usage_limit") ||
            normalizedCode.contains("rate_limit") ||
            normalizedCode.contains("insufficient_quota") {
            return true
        }

        if normalizedType.contains("usage_limit") || normalizedType.contains("rate_limit") || normalizedType == "insufficient_quota" {
            return true
        }

        if normalizedMessage.contains("usage limit") &&
            (normalizedMessage.contains("hit") || normalizedMessage.contains("reached")) {
            return true
        }

        if normalizedMessage.contains("rate limit") &&
            (normalizedMessage.contains("hit") || normalizedMessage.contains("reached") || normalizedMessage.contains("exceeded")) {
            return true
        }

        return false
    }

    private func retryAt(fromJSONObject object: [String: Any]) -> Date? {
        if let retryAfter = object["retry_after"] as? String {
            return self.retryAt(fromRetryAfterValue: retryAfter)
        }
        if let retryAfter = object["retry_after"] as? Double {
            return Date().addingTimeInterval(retryAfter)
        }
        if let retryAfterSeconds = object["retry_after_seconds"] as? Double {
            return Date().addingTimeInterval(retryAfterSeconds)
        }
        if let resetAt = object["reset_at"] as? TimeInterval {
            return Date(timeIntervalSince1970: resetAt)
        }
        if let resetsAt = object["resets_at"] as? TimeInterval {
            return Date(timeIntervalSince1970: resetsAt)
        }
        return nil
    }

    private func retryAt(fromHumanMessage message: String) -> Date? {
        let pattern = #"(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)\s+\d{1,2}(?:st|nd|rd|th)?(?:,\s*\d{4})?\s+\d{1,2}:\d{2}\s*(?:AM|PM)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }

        let range = NSRange(message.startIndex..., in: message)
        guard let match = regex.firstMatch(in: message, range: range),
              let matchRange = Range(match.range, in: message) else {
            return nil
        }

        let rawDate = String(message[matchRange])
            .replacingOccurrences(
                of: #"(\d)(st|nd|rd|th)"#,
                with: "$1",
                options: .regularExpression
            )

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = rawDate.contains(",")
            ? "MMM d, yyyy h:mm a"
            : "MMM d h:mm a"

        guard let parsed = formatter.date(from: rawDate) else { return nil }
        if rawDate.contains(",") {
            return parsed
        }

        let currentYear = Calendar.current.component(.year, from: Date())
        var components = Calendar.current.dateComponents([.month, .day, .hour, .minute], from: parsed)
        components.year = currentYear
        return Calendar.current.date(from: components)
    }

    private func jsonObject(from text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object
    }

    private func renderResponseHeaders(from response: HTTPURLResponse) -> String {
        var lines = ["HTTP/1.1 \(response.statusCode) \(HTTPURLResponse.localizedString(forStatusCode: response.statusCode).capitalized)"]

        for (nameAny, valueAny) in response.allHeaderFields {
            guard let name = nameAny as? String,
                  let value = valueAny as? String else {
                continue
            }
            let lowercased = name.lowercased()
            if lowercased == "content-length" || lowercased == "transfer-encoding" || lowercased == "connection" {
                continue
            }
            lines.append("\(name): \(value)")
        }

        lines.append("Connection: close")
        lines.append("")
        lines.append("")
        return lines.joined(separator: "\r\n")
    }

    private func makeWebSocketHandshakeResponse(
        for secWebSocketKey: String,
        selectedProtocol: String? = nil
    ) -> String {
        let accept = self.secWebSocketAcceptValue(for: secWebSocketKey)
        var lines = [
            "HTTP/1.1 101 Switching Protocols",
            "Upgrade: websocket",
            "Connection: Upgrade",
            "Sec-WebSocket-Accept: \(accept)",
        ]
        if let selectedProtocol,
           selectedProtocol.isEmpty == false {
            lines.append("Sec-WebSocket-Protocol: \(selectedProtocol)")
        }
        lines.append("")
        lines.append("")
        return lines.joined(separator: "\r\n")
    }

    private func secWebSocketAcceptValue(for key: String) -> String {
        let value = key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        let digest = Insecure.SHA1.hash(data: Data(value.utf8))
        return Data(digest).base64EncodedString()
    }

    // 客户端逐帧串行写入，反向读取在 stateQueue 核对连接代次，旧连接退出不关闭新连接。
    nonisolated private final class SocketLink {
        let handshake: ParsedGatewayRequest
        let key: String?
        let selected: String?
        var task: URLSessionWebSocketTask
        var id: String
        var time: ContinuousClock.Instant
        var closed = false

        init(_ handshake: ParsedGatewayRequest, _ key: String?, _ task: URLSessionWebSocketTask, _ id: String, _ selected: String?) {
            self.handshake = handshake
            self.key = key
            self.selected = selected
            self.task = task
            self.id = id
            self.time = handshake.receivedAt
        }
    }

    private func receiveClientWebSocketMessages(
        on connection: NWConnection,
        link: SocketLink,
        buffer: Data,
        fragments: WebSocketFragmentState
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }

            Task { @MainActor in
                if let error {
                    link.task.cancel(with: .goingAway, reason: nil)
                    self.clearBinding(stickyKey: link.key, accountID: link.id, receivedAt: link.time)
                    connection.cancel()
                    NSLog("codexbar websocket receive failed: %@", error.localizedDescription)
                    return
                }

                var buffer = buffer
                if let data {
                    buffer.append(data)
                }

                var fragments = fragments
                do {
                    while let frame = try self.parseNextWebSocketFrame(from: &buffer) {
                        try await self.handleClientWebSocketFrame(
                            frame,
                            fragments: &fragments,
                            connection: connection,
                            link: link
                        )
                    }
                } catch {
                    try? await self.send(
                        self.makeWebSocketFrame(
                            opcode: 0x8,
                            payload: self.makeWebSocketClosePayload(code: 1002)
                        ),
                        on: connection
                    )
                    link.task.cancel(with: .protocolError, reason: nil)
                    self.clearBinding(stickyKey: link.key, accountID: link.id, receivedAt: link.time)
                    connection.cancel()
                    return
                }

                if isComplete {
                    link.task.cancel(with: .goingAway, reason: nil)
                    self.clearBinding(stickyKey: link.key, accountID: link.id, receivedAt: link.time)
                    connection.cancel()
                    return
                }

                self.receiveClientWebSocketMessages(
                    on: connection,
                    link: link,
                    buffer: buffer,
                    fragments: fragments
                )
            }
        }
    }

    private func handleClientWebSocketFrame(
        _ frame: ParsedWebSocketFrame,
        fragments: inout WebSocketFragmentState,
        connection: NWConnection,
        link: SocketLink
    ) async throws {
        switch frame.opcode {
        case 0x0:
            guard let fragmentedOpcode = fragments.opcode else {
                throw URLError(.cannotParseResponse)
            }
            fragments.payload.append(frame.payload)
            guard frame.isFinal else { return }
            let payload = fragments.payload
            fragments = WebSocketFragmentState()
            try await self.forwardWebSocketMessage(
                opcode: fragmentedOpcode,
                payload: payload,
                clientConnection: connection,
                link: link
            )
        case 0x1, 0x2:
            if frame.isFinal {
                try await self.forwardWebSocketMessage(
                    opcode: frame.opcode,
                    payload: frame.payload,
                    clientConnection: connection,
                    link: link
                )
            } else {
                fragments.opcode = frame.opcode
                fragments.payload = frame.payload
            }
        case 0x8:
            let payload = frame.payload
            try? await self.send(
                self.makeWebSocketFrame(opcode: 0x8, payload: payload),
                on: connection
            )
            link.task.cancel(with: .normalClosure, reason: payload)
            self.clearBinding(stickyKey: link.key, accountID: link.id, receivedAt: link.time)
            connection.cancel()
        case 0x9:
            try? await self.send(
                self.makeWebSocketFrame(opcode: 0xA, payload: frame.payload),
                on: connection
            )
        case 0xA:
            break
        default:
            throw URLError(.cannotParseResponse)
        }
    }

    private func routedWebSocketPayload(
        _ payload: Data,
        accountID: String,
        socket: ObjectIdentifier? = nil
    ) throws -> Data {
        guard let object = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              object["type"] as? String == "response.create" else { return payload }
        let snapshot = self.snapshot()
        if let account = snapshot.accounts.first(where: { $0.accountId == accountID }),
           snapshot.reservesOrdinaryQuota(for: account) {
            throw OpenAIAccountGatewayQuotaReserveError.activePrimaryQuotaReserved(
                reservePercent: snapshot.reserveActiveAccountQuotaPercent
            )
        }
        guard candidates(for: snapshot, stickyKey: nil).contains(where: { $0.accountId == accountID }) else {
            throw OpenAIAccountGatewayQuotaReserveError.accountUnavailable
        }
        self.observeRequestedModel(object)
        if let socket {
            updateActivity { pendingSockets[socket, default: (accountID, 0)].count += 1 }
        }
        return payload
    }

    // 只迁移空闲连接的独立新请求。控制帧、工具回传和私有引用继续使用原连接。
    private func socketTarget(_ payload: Data, headers: [String: String], current: String, busy: Bool)
        -> (id: String, turn: String?)? {
        guard !busy, let body = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              body["type"] as? String == "response.create" else { return nil }
        let pool = snapshot()
        let turn = body["turn_id"] as? String ?? (body["metadata"] as? [String: Any])?["turn_id"] as? String
        guard pool.accountUsageMode == .aggregateGateway, body["conversation"] == nil,
              body["previous_response_id"] == nil,
              let first = candidates(for: pool, stickyKey: nil).first else { return (current, turn) }
        let key = stickySessionKey(for: headers)
        let bound = key.flatMap { pool.stickyBindings[$0] } ??
            StickyBinding(turnID: nil, receivedAt: .now, accountID: current, updatedAt: Date())
        let frame = ParsedGatewayRequest(method: "POST", path: "/responses", headers: headers, body: payload)
        guard startsUserTurn(frame, turnID: turn, binding: bound, candidateID: first.accountId) else {
            return (current, turn)
        }
        return (first.accountId, turn)
    }

    private func forwardWebSocketMessage(
        opcode: UInt8,
        payload: Data,
        clientConnection: NWConnection,
        link: SocketLink
    ) async throws {
        let receivedAt = ContinuousClock.now
        let busy = stateQueue.sync { pendingSockets[ObjectIdentifier(link.task)] != nil }
        let decision = socketTarget(payload, headers: link.handshake.headers, current: link.id, busy: busy)
        if let decision, decision.id != link.id,
           let next = retryAccount(decision.id, mode: .aggregateGateway) {
            let replacement = try makeUpstreamWebSocketTask(request: link.handshake, account: next)
            do {
                let selected = try await awaitUpstreamWebSocketReady(replacement,
                    requestedProtocol: link.handshake.headers["sec-websocket-protocol"],
                    readyBudget: upstreamTransportConfiguration.webSocketReadyBudget)
                guard selected == link.selected,
                      retryAccount(next.accountId, mode: .aggregateGateway)?.accessToken == next.accessToken else {
                    throw URLError(.cancelled)
                }
                let old = stateQueue.sync { () -> URLSessionWebSocketTask? in
                    guard !link.closed else { return nil }
                    let old = link.task
                    link.task = replacement
                    link.id = next.accountId
                    link.time = receivedAt
                    return old
                }
                guard let old else { throw URLError(.cancelled) }
                old.cancel(with: .goingAway, reason: nil)
                pipeUpstreamMessages(link, to: clientConnection)
            } catch {
                // 新握手失败时仍由下方逐帧校验原账号，尚未发送正文。
                replacement.cancel(with: .goingAway, reason: nil)
            }
        }
        let upstreamTask = link.task
        let accountID = link.id
        let routed: Data
        do {
            routed = try self.routedWebSocketPayload(
                payload,
                accountID: accountID,
                socket: ObjectIdentifier(upstreamTask)
            )
        } catch let error as OpenAIAccountGatewayQuotaReserveError {
            if let event = quotaWaitBody(link.handshake, route: .responses, socketEvent: true) {
                try await send(makeWebSocketFrame(opcode: 0x1, payload: Data(event.utf8)), on: clientConnection)
                return
            }
            // 只拒绝本次新请求；保留上游连接，让已经发出的响应与取消控制消息继续完成。
            try await self.send(self.makeWebSocketFrame(opcode: 0x1, payload: error.eventData), on: clientConnection)
            if error == .accountUnavailable {
                try await self.send(self.makeWebSocketFrame(opcode: 0x8, payload: self.makeWebSocketClosePayload(code: 1012)), on: clientConnection)
                upstreamTask.cancel(with: .goingAway, reason: nil)
            }
            return
        }
        if let decision {
            stateQueue.sync { link.time = receivedAt }
            bind(stickyKey: link.key, accountID: accountID, receivedAt: receivedAt, turnID: decision.turn)
        }
        let payload = routed
        switch opcode {
        case 0x1:
            guard let text = String(data: payload, encoding: .utf8) else {
                throw URLError(.cannotDecodeContentData)
            }
            try await self.sendUpstreamWebSocketMessage(.string(text), on: upstreamTask)
        case 0x2:
            try await self.sendUpstreamWebSocketMessage(.data(payload), on: upstreamTask)
        default:
            throw URLError(.unsupportedURL)
        }
    }

    private func sendUpstreamWebSocketMessage(
        _ message: URLSessionWebSocketTask.Message,
        on task: URLSessionWebSocketTask
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            task.send(message) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    private func pipeUpstreamMessages(_ link: SocketLink, to connection: NWConnection) {
        let upstreamTask = link.task
        let accountID = link.id
        let stickyKey = link.key
        Task { [weak self] in
            guard let self else { return }
            let socket = ObjectIdentifier(upstreamTask)
            defer { self.updateActivity { self.pendingSockets[socket] = nil } }
            do {
                while true {
                    let message = try await upstreamTask.receive()
                    guard let time = self.stateQueue.sync(execute: { link.task === upstreamTask ? link.time : nil }) else { return }
                    if let text = self.webSocketMessageText(message),
                       text.contains("response.completed") || text.contains("response.failed") || text.contains("response.incomplete") || text.contains("response.cancelled") || text.contains(#""error""#),
                       let type = self.jsonObject(from: text)?["type"] as? String,
                       ["response.completed", "response.failed", "response.incomplete", "response.cancelled", "error"].contains(type) {
                        self.updateActivity {
                            guard let pending = self.pendingSockets[socket] else { return }
                            self.pendingSockets[socket] = pending.count > 1 ? (accountID, pending.count - 1) : nil
                        }
                    }
                    try await self.forwardUpstreamWebSocketMessage(
                        message,
                        to: connection,
                        stickyKey: stickyKey,
                        accountID: accountID, receivedAt: time, threadID: self.threadKey(link.handshake.headers)
                    )
                }
            } catch {
                guard let time = self.stateQueue.sync(execute: { () -> ContinuousClock.Instant? in
                    guard link.task === upstreamTask else { return nil }
                    link.closed = true
                    return link.time
                }) else { return }
                try? await self.send(
                    self.makeWebSocketFrame(
                        opcode: 0x8,
                        payload: self.makeWebSocketClosePayload(code: 1000)
                    ),
                    on: connection
                )
                upstreamTask.cancel(with: .goingAway, reason: nil)
                self.clearBinding(stickyKey: stickyKey, accountID: accountID, receivedAt: time)
                connection.cancel()
            }
        }
    }

    private func forwardUpstreamWebSocketMessage(
        _ message: URLSessionWebSocketTask.Message,
        to connection: NWConnection,
        stickyKey: String?,
        accountID: String, receivedAt: ContinuousClock.Instant, threadID: String?
    ) async throws {
        let frame: Data
        switch message {
        case .string(let text):
            _ = self.handleInBandAccountSignalIfNeeded(
                text: text,
                accountID: accountID,
                stickyKey: stickyKey, receivedAt: receivedAt, threadID: threadID
            )
            frame = self.makeWebSocketFrame(opcode: 0x1, payload: Data(text.utf8))
        case .data(let data):
            if let text = String(data: data, encoding: .utf8) {
                _ = self.handleInBandAccountSignalIfNeeded(
                    text: text,
                    accountID: accountID,
                    stickyKey: stickyKey, receivedAt: receivedAt, threadID: threadID
                )
            }
            frame = self.makeWebSocketFrame(opcode: 0x2, payload: data)
        @unknown default:
            frame = self.makeWebSocketFrame(
                opcode: 0x8,
                payload: self.makeWebSocketClosePayload(code: 1011)
            )
        }
        try await self.send(frame, on: connection)
    }

    private func parseNextWebSocketFrame(from buffer: inout Data) throws -> ParsedWebSocketFrame? {
        guard buffer.count >= 2 else { return nil }

        let first = buffer[buffer.startIndex]
        let second = buffer[buffer.startIndex + 1]
        let isFinal = (first & 0x80) != 0
        let reservedBits = first & 0x70
        let opcode = first & 0x0F
        let isMasked = (second & 0x80) != 0

        guard reservedBits == 0 else {
            throw URLError(.cannotParseResponse)
        }
        guard isMasked else {
            throw URLError(.cannotParseResponse)
        }

        var payloadLength = Int(second & 0x7F)
        var cursor = 2

        if payloadLength == 126 {
            guard buffer.count >= cursor + 2 else { return nil }
            payloadLength = Int(buffer[cursor]) << 8 | Int(buffer[cursor + 1])
            cursor += 2
        } else if payloadLength == 127 {
            guard buffer.count >= cursor + 8 else { return nil }
            let length = buffer[cursor..<(cursor + 8)].reduce(UInt64(0)) { partial, byte in
                (partial << 8) | UInt64(byte)
            }
            guard length <= UInt64(Int.max) else {
                throw URLError(.cannotDecodeRawData)
            }
            payloadLength = Int(length)
            cursor += 8
        }

        if opcode >= 0x8 {
            guard isFinal, payloadLength <= 125 else {
                throw URLError(.cannotParseResponse)
            }
        }

        let maskLength = isMasked ? 4 : 0
        guard buffer.count >= cursor + maskLength + payloadLength else { return nil }

        let mask: [UInt8]
        if isMasked {
            mask = Array(buffer[cursor..<(cursor + 4)])
            cursor += 4
        } else {
            mask = []
        }

        var payload = Data(buffer[cursor..<(cursor + payloadLength)])
        if isMasked {
            for index in payload.indices {
                let offset = payload.distance(from: payload.startIndex, to: index)
                payload[index] ^= mask[offset % 4]
            }
        }

        buffer.removeSubrange(0..<(cursor + payloadLength))
        return ParsedWebSocketFrame(opcode: opcode, payload: payload, isFinal: isFinal)
    }

    private func makeWebSocketFrame(
        opcode: UInt8,
        payload: Data = Data(),
        isFinal: Bool = true
    ) -> Data {
        var frame = Data()
        frame.append((isFinal ? 0x80 : 0x00) | opcode)

        switch payload.count {
        case 0...125:
            frame.append(UInt8(payload.count))
        case 126...65_535:
            frame.append(126)
            frame.append(UInt8((payload.count >> 8) & 0xFF))
            frame.append(UInt8(payload.count & 0xFF))
        default:
            frame.append(127)
            let length = UInt64(payload.count)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((length >> UInt64(shift)) & 0xFF))
            }
        }

        frame.append(payload)
        return frame
    }

    private func makeWebSocketClosePayload(code: UInt16) -> Data {
        Data([
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF),
        ])
    }

    private func sendJSONResponse(on connection: NWConnection, statusCode: Int, body: String) {
        let data = Data(body.utf8)
        let head = [
            "HTTP/1.1 \(statusCode) \(HTTPURLResponse.localizedString(forStatusCode: statusCode).capitalized)",
            "Content-Type: application/json",
            "Content-Length: \(data.count)",
            "Connection: close",
            "",
            "",
        ].joined(separator: "\r\n")
        connection.send(content: Data(head.utf8) + data, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func send(_ data: Data, on connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }
}

#if DEBUG
struct OpenAIAccountGatewayTestResponse {
    let statusCode: Int
    let headers: [String: String]
    let body: Data
}

extension OpenAIAccountGatewayService {
    func socketTargetForTesting(_ payload: Data, key: String, current: String, busy: Bool = false) -> String? {
        socketTarget(payload, headers: ["session_id": key], current: current, busy: busy)?.id
    }

    func routedWebSocketPayloadForTesting(
        _ payload: Data,
        accountID: String
    ) throws -> Data {
        try self.routedWebSocketPayload(payload, accountID: accountID)
    }

    func currentRoutedAccountIDForTesting() -> String? {
        self.currentRoutedAccountID()
    }

    func runtimeBlockedUntilForTesting(accountID: String) -> Date? {
        self.snapshot().runtimeBlockedUntilByAccountID[accountID]
    }

    func usesDedicatedUpstreamSessionForTesting() -> Bool {
        self.urlSession !== URLSession.shared
    }

    func upstreamTransportConfigurationForTesting() -> OpenAIAccountGatewayUpstreamTransportConfiguration {
        self.upstreamTransportConfiguration
    }

    func imagesUpstreamTransportConfigurationForTesting() -> OpenAIAccountGatewayUpstreamTransportConfiguration {
        self.imagesUpstreamTransportConfiguration
    }

    func usesDedicatedImagesUpstreamSessionForTesting() -> Bool {
        self.imagesURLSession !== self.urlSession
    }

    func upstreamTransportPolicyForTesting() -> OpenAIAccountGatewayResolvedUpstreamTransportPolicy {
        self.upstreamTransportPolicy
    }

    func classifyPOSTFailureForTesting(_ error: Error) -> OpenAIAccountGatewayUpstreamFailure {
        self.classifyPOSTFailure(error)
    }

    func upstreamFailureDiagnosticForTesting(
        routePath: String,
        failure: OpenAIAccountGatewayUpstreamFailure
    ) -> OpenAIAccountGatewayUpstreamFailureDiagnostic? {
        guard let route = OpenAIAccountGatewayResponsesRoute(requestPath: routePath) else {
            return nil
        }
        return self.makePOSTFailureDiagnostic(route: route, failure: failure)
    }

    func noteInBandAccountSignalForTesting(
        _ payload: String,
        accountID: String,
        stickyKey: String?
    ) -> Bool {
        self.handleInBandAccountSignalIfNeeded(
            text: payload,
            accountID: accountID,
            stickyKey: stickyKey
        )
    }

    func recoverableResponsesWebSocketPreviewProbeForTesting(
        request: ParsedGatewayRequest,
        messagesByAccountID: [String: [URLSessionWebSocketTask.Message]],
        bindOnSuccess: Bool = false
    ) async throws -> (accountID: String, previewedTexts: [String]) {
        guard request.headers["upgrade"]?.lowercased() == "websocket",
              request.headers["sec-websocket-key"]?.isEmpty == false else {
            throw OpenAIAccountGatewayUpstreamFailure.protocolViolation(URLError(.badURL))
        }

        let stickyKey = self.stickySessionKey(for: request.headers)
        var messagesByAccountID = messagesByAccountID

        while true {
            let established = try await self.routeUpstreamWebSocketCandidate(
                request: request,
                stickyKey: stickyKey
            ) { account, _, _ in
                (
                    messagesByAccountID.removeValue(forKey: account.accountId) ?? [],
                    nil
                )
            }

            switch self.previewBufferedWebSocketMessages(established.task) {
            case .forward(let messages):
                if bindOnSuccess {
                    self.bind(stickyKey: stickyKey, accountID: established.account.accountId)
                }
                return (
                    established.account.accountId,
                    messages.compactMap(self.webSocketMessageText)
                )
            case .accountSignal(let signal):
                self.runtimeBlockAccount(established.account, suggestedRetryAt: signal.retryAt, exhausted: signal.exhausted)
                self.clearBinding(stickyKey: stickyKey, accountID: established.account.accountId, receivedAt: request.receivedAt)
                continue
            }
        }
    }

    func parseRequestForTesting(from data: Data) -> ParsedGatewayRequest? {
        self.parseRequest(from: data)
    }

    func webSocketUpgradeProbeForTesting(
        request: ParsedGatewayRequest
    ) -> OpenAIAccountGatewayTestResponse {
        guard request.headers["upgrade"]?.lowercased() == "websocket",
              let secKey = request.headers["sec-websocket-key"],
              secKey.isEmpty == false else {
            return OpenAIAccountGatewayTestResponse(
                statusCode: 400,
                headers: ["Content-Type": "application/json"],
                body: Data(#"{"error":{"message":"websocket upgrade headers are missing"}}"#.utf8)
            )
        }

        let snapshot = self.snapshot()
        let stickyKey = self.stickySessionKey(for: request.headers)
        guard let account = self.candidates(for: snapshot, stickyKey: stickyKey).first else {
            return OpenAIAccountGatewayTestResponse(
                statusCode: 503,
                headers: ["Content-Type": "application/json"],
                body: Data(#"{"error":{"message":"aggregate gateway unavailable: no routable OpenAI account"}}"#.utf8)
            )
        }

        self.bind(stickyKey: stickyKey, accountID: account.accountId)
        return OpenAIAccountGatewayTestResponse(
            statusCode: 101,
            headers: [
                "Upgrade": "websocket",
                "Connection": "Upgrade",
                "Sec-WebSocket-Accept": self.secWebSocketAcceptValue(for: secKey),
            ],
            body: Data()
        )
    }

    func establishResponsesWebSocketProbeForTesting(
        request: ParsedGatewayRequest,
        bindOnSuccess: Bool = false,
        attempt: (_ account: TokenAccount, _ requestedProtocol: String?, _ readyBudget: TimeInterval) async throws
            -> String?
    ) async throws -> (accountID: String, selectedProtocol: String?) {
        guard request.headers["upgrade"]?.lowercased() == "websocket",
              request.headers["sec-websocket-key"]?.isEmpty == false else {
            throw OpenAIAccountGatewayUpstreamFailure.protocolViolation(URLError(.badURL))
        }

        let stickyKey = self.stickySessionKey(for: request.headers)
        let established = try await self.routeUpstreamWebSocketCandidate(
            request: request,
            stickyKey: stickyKey
        ) { account, requestedProtocol, readyBudget in
            let selectedProtocol = try await attempt(account, requestedProtocol, readyBudget)
            return ((), selectedProtocol)
        }

        if bindOnSuccess {
            self.bind(stickyKey: stickyKey, accountID: established.account.accountId)
        }

        return (established.account.accountId, established.selectedProtocol)
    }

    func postResponsesProbeForTesting(
        request: ParsedGatewayRequest
    ) async throws -> OpenAIAccountGatewayTestResponse {
        try await self.bufferedResponsesRequestForTesting(request)
    }

    func postResponsesConsumeFailureProbeForTesting(
        request: ParsedGatewayRequest,
        failure: Error
    ) async -> OpenAIAccountGatewayTestResponse {
        guard let route = OpenAIAccountGatewayResponsesRoute(requestPath: request.path) else {
            return OpenAIAccountGatewayTestResponse(
                statusCode: 404,
                headers: ["Content-Type": "application/json"],
                body: Data(#"{"error":{"message":"not found"}}"#.utf8)
            )
        }

        return await self.routePOSTResponsesCandidates(
            request,
            route: route,
            onNoCandidates: {
                if let body = self.quotaWaitBody(request, route: route) {
                    return OpenAIAccountGatewayTestResponse(statusCode: 429, headers: ["Content-Type": "application/json"], body: Data(body.utf8))
                }
                return OpenAIAccountGatewayTestResponse(
                    statusCode: 503,
                    headers: ["Content-Type": "application/json"],
                    body: Data(#"{"error":{"message":"aggregate gateway unavailable: no routable OpenAI account"}}"#.utf8)
                )
            },
            onSyntheticGatewayFailure: { failure, id in
                OpenAIAccountGatewayTestResponse(
                    statusCode: 502,
                    headers: ["Content-Type": "application/json"],
                    body: Data(self.gatewayFailureBody(failure, accountID: id, request: request, route: route).utf8)
                )
            }
        ) { _, _, _, _, _, _ in
            throw failure
        }
    }

    private func bufferedResponsesRequestForTesting(
        _ request: ParsedGatewayRequest
    ) async throws -> OpenAIAccountGatewayTestResponse {
        guard let route = OpenAIAccountGatewayResponsesRoute(requestPath: request.path) else {
            return OpenAIAccountGatewayTestResponse(
                statusCode: 404,
                headers: ["Content-Type": "application/json"],
                body: Data(#"{"error":{"message":"not found"}}"#.utf8)
            )
        }

        return await self.routePOSTResponsesCandidates(
            request,
            route: route,
            onNoCandidates: {
                if let body = self.quotaWaitBody(request, route: route) {
                    return OpenAIAccountGatewayTestResponse(statusCode: 429, headers: ["Content-Type": "application/json"], body: Data(body.utf8))
                }
                return OpenAIAccountGatewayTestResponse(
                    statusCode: 503,
                    headers: ["Content-Type": "application/json"],
                    body: Data(#"{"error":{"message":"aggregate gateway unavailable: no routable OpenAI account"}}"#.utf8)
                )
            },
            onSyntheticGatewayFailure: { failure, id in
                OpenAIAccountGatewayTestResponse(
                    statusCode: 502,
                    headers: ["Content-Type": "application/json"],
                    body: Data(self.gatewayFailureBody(failure, accountID: id, request: request, route: route).utf8)
                )
            }
        ) { response, bytes, account, stickyKey, allowInBandFailover, _ in
            let body = try await self.readAllBytesForTesting(from: bytes)
            if case .accountSignal(let signal) = self.protocolPreviewDecision(
                buffer: body, isEventStream: response.mimeType == "text/event-stream", isFinal: true
            ) {
                self.runtimeBlockAccount(account, suggestedRetryAt: signal.retryAt ?? self.retryAt(from: response), exhausted: signal.exhausted)
                self.clearBinding(stickyKey: stickyKey, accountID: account.accountId, receivedAt: request.receivedAt)
                if allowInBandFailover {
                    return .retryNextCandidate
                }
                return .completed(
                    OpenAIAccountGatewayTestResponse(
                        statusCode: 429,
                        headers: ["Content-Type": "application/json", "Connection": "close"],
                        body: Data(
                            self.gatewayErrorBody(
                                message: signal.message ?? "You've hit your usage limit."
                            ).utf8
                        )
                    ),
                    bindSticky: false
                )
            }

            return .completed(
                OpenAIAccountGatewayTestResponse(
                    statusCode: response.statusCode,
                    headers: self.responseHeadersForTesting(from: response),
                    body: body
                ),
                bindSticky: true
            )
        }
    }

    private func responseHeadersForTesting(from response: HTTPURLResponse) -> [String: String] {
        var headers: [String: String] = [:]
        for (nameAny, valueAny) in response.allHeaderFields {
            guard let name = nameAny as? String,
                  let value = valueAny as? String else {
                continue
            }
            let lowercased = name.lowercased()
            if lowercased == "content-length" || lowercased == "transfer-encoding" || lowercased == "connection" {
                continue
            }
            headers[name] = value
        }
        headers["Connection"] = "close"
        return headers
    }

    private func gatewayErrorBody(message: String) -> String {
        let payload: [String: Any] = ["error": ["message": message]]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let body = String(data: data, encoding: .utf8) else {
            return #"{"error":{"message":"codexbar gateway failed to reach OpenAI upstream"}}"#
        }
        return body
    }

    private func readAllBytesForTesting(from bytes: URLSession.AsyncBytes) async throws -> Data {
        var data = Data()
        var iterator = bytes.makeAsyncIterator()
        while true {
            let nextByte: UInt8?
            do {
                nextByte = try await iterator.next()
            } catch {
                if data.isEmpty {
                    throw OpenAIAccountGatewayPreBytePOSTFailure(
                        failure: self.classifyPOSTFailure(error)
                    )
                }
                throw error
            }

            guard let byte = nextByte else { break }
            data.append(byte)
        }
        return data
    }
}
#endif
