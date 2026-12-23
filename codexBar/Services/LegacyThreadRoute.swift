import Foundation

/// Codex 的 thread/resume 固定 provider ID。仅在选择第三方时接管旧的
/// OpenAI 请求地址；任何错误都由这个目标返回，绝不进入 OAuth 候选列表。
struct LegacyThreadRoute: Equatable, Sendable {
    let prefix: String
    let destination: URL
    let model: String
    private let key: String

    var localURL: String { "http://127.0.0.1:1456" + prefix }

    init(_ route: ResolvedCodexRoute) throws {
        let provider = route.targetProvider
        guard provider.kind != .openAIOAuth,
              let apiKey = route.targetAccount.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines),
              !apiKey.isEmpty else { throw CodexSyncError.missingAPIKey }
        let base: String
        if provider.kind == .openRouter {
            base = OpenRouterGatewayConfiguration.baseURLString
            key = OpenRouterGatewayConfiguration.apiKey
        } else if provider.usesChatCompletionsGateway {
            base = ChatCompletionsGatewayConfiguration.baseURLString
            key = apiKey
        } else {
            base = provider.baseURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            key = apiKey
        }
        guard let url = URL(string: base), let host = url.host?.lowercased(),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.user == nil, url.password == nil, url.fragment == nil,
              !(url.port == Int(OpenAIAccountGatewayConfiguration.port) &&
                ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)),
              !(host == "chatgpt.com" && url.path.hasPrefix("/backend-api/codex"))
        else { throw CodexSyncError.missingProviderBaseURL }
        destination = url
        model = route.effectiveModel
        // 独立于账号，在应用重启后仍能识别本机旧线程。仅保存在受限文件内。
        let file = CodexPaths.codexBarRoot.appendingPathComponent("legacy-route-id")
        let identifier: UUID
        if FileManager.default.fileExists(atPath: file.path) {
            guard let value = UUID(uuidString: try String(contentsOf: file, encoding: .utf8)) else {
                throw CodexSyncError.missingRequestTarget
            }
            identifier = value
        } else {
            identifier = UUID()
            try CodexPaths.writeSecureFile(Data(identifier.uuidString.utf8), to: file)
        }
        prefix = "/alk/" + identifier.uuidString.lowercased() + "/v1"
    }

    /// 新建请求而不复制客户端认证、Cookie、组织、账号、会话头或查询参数。
    func upstream(_ request: ParsedGatewayRequest) throws -> URLRequest {
        guard request.method == "POST", let path = request.path.split(separator: "?").first,
              path == prefix + "/responses" || path == prefix + "/responses/compact",
              var payload = try JSONSerialization.jsonObject(with: request.body) as? [String: Any]
        else { throw URLError(.badURL) }
        payload["model"] = model
        payload.removeValue(forKey: "service_tier")
        var result = URLRequest(url: destination.appendingPathComponent(String(path.dropFirst(prefix.count + 1))))
        result.httpMethod = "POST"
        result.timeoutInterval = 600
        result.setValue("application/json", forHTTPHeaderField: "Content-Type")
        result.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        result.setValue(payload["stream"] as? Bool == true ? "text/event-stream" : "application/json",
                        forHTTPHeaderField: "Accept")
        result.httpBody = try JSONSerialization.data(withJSONObject: payload)
        return result
    }
}

final class NoRouteRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config, delegate: NoRouteRedirect(), delegateQueue: nil)
    }()
}
