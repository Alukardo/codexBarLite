import CFNetwork
import Foundation
import Network
import os
import XCTest

final class OpenAIAccountGatewayServiceTests: CodexBarTestCase {
    func testPoolCycleAcrossTurnsAndConcurrentTools() async throws {
        let gateway = makeService()
        var accounts = ["a","b","c"].map { primaryQuotaReserveAccount($0, used: 10, active: $0 == "a") }
        func publish() {
            gateway.updateState(accounts: accounts, quotaSortSettings: .init(), accountUsageMode: .aggregateGateway,
                                loginPolicy: .init(manualOrder: ["a","b","c"]))
        }
        MockURLProtocol.handler = { request in
            let id = request.value(forHTTPHeaderField: "chatgpt-account-id") ?? ""
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(id.utf8))
        }
        func check(_ id: String, _ turn: String, key: String = "main", tool: Bool = false) async throws {
            let result = try await postToGateway(service: gateway, stickyKey: key,
                body: tool ? #"{"input":[{"type":"function_call_output","call_id":"x","output":"ok"}]}"# : #"{"input":"start"}"#, turnID: turn)
            XCTAssertEqual(result.statusCode, 200)
            XCTAssertEqual(result.body, "remote-" + id)
        }
        publish()
        try await check("a", "1")
        accounts[0].primaryUsedPercent = 100
        publish()
        try await check("b", "1", tool: true)
        accounts[1].secondaryUsedPercent = 100
        publish()
        try await check("c", "1", tool: true)
        accounts[0].primaryUsedPercent = 0
        accounts[0].lastChecked = Date()
        publish()
        try await check("c", "1", tool: true)
        try await check("a", "2")
        XCTAssertTrue(gateway.noteInBandAccountSignalForTesting(
            #"{"type":"error","code":"rate_limit_exceeded","retry_after":0.5}"#, accountID: "a", stickyKey: "main"))
        XCTAssertFalse(gateway.trafficSnapshot().exhausted.contains("a"))
        try await check("c", "3", key: "other")
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertFalse(gateway.trafficSnapshot().blocked.contains("a"))
        try await check("a", "4")
        for i in 0..<32 {
            let body = #"{"input":[{"type":"function_call_output","call_id":"call-\#(i)","output":"ok"}]}"#
            async let first = postToGateway(service: gateway, stickyKey: "main", body: body, turnID: "4")
            async let second = postToGateway(service: gateway, stickyKey: "other", body: body, turnID: "3")
            let (a, c) = try await (first, second)
            XCTAssertEqual([a.statusCode, c.statusCode], [200, 200])
            XCTAssertEqual([a.body, c.body], ["remote-a", "remote-c"])
        }
        XCTAssertEqual(gateway.stickyBindingsSnapshot().count, 2)
        for error in [URLError.Code.notConnectedToInternet, .cannotConnectToHost, .secureConnectionFailed] {
            MockURLProtocol.handler = { _ in throw URLError(error) }
            let failed = try await postToGateway(service: gateway, stickyKey: "transport", body: "{}")
            XCTAssertEqual(failed.statusCode, 502)
            XCTAssertTrue(gateway.trafficSnapshot().blocked.isEmpty)
            MockURLProtocol.handler = { request in
                let id = request.value(forHTTPHeaderField: "chatgpt-account-id") ?? ""
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(id.utf8))
            }
            try await check("a", "retry", key: "transport")
        }
    }

    func testQuotaWaitNormalizesThreadWithoutTreatingWindowAsThread() async throws {
        let service = makeService()
        let held = primaryQuotaReserveAccount("held")
        let empty = primaryQuotaReserveAccount("empty", used: 100, active: false)
        service.updateState(accounts: [held, empty], quotaSortSettings: .init(), accountUsageMode: .aggregateGateway,
                            reserveActiveAccountQuota: true)
        let id = UUID().uuidString.lowercased()
        let seen = expectation(description: "仅确认线程触发一次续跑")
        seen.assertForOverFulfill = true
        let identity = ObjectIdentifier(service)
        let token = NotificationCenter.default.addObserver(forName: .poolQuotaInterrupted, object: nil, queue: nil) { note in
            guard let sender = note.object as? OpenAIAccountGatewayService, ObjectIdentifier(sender) == identity else { return }
            XCTAssertEqual(note.userInfo?["threadID"] as? String, id)
            seen.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(token) }
        for headers in [["session_id": id + ":419"], ["session_id": id + ":bad"], ["x-codex-window-id": id]] {
            let result = try await service.postResponsesProbeForTesting(request: .init(method: "POST", path: "/v1/responses",
                headers: headers, body: Data("{}".utf8)))
            XCTAssertEqual(result.statusCode, 429)
            XCTAssertTrue(String(decoding: result.body, as: UTF8.self).contains("usage_limit_exceeded"))
        }
        await fulfillment(of: [seen], timeout: 1)
    }

    func testRetryRechecksSpareAndOlderFailureCannotClearNewBinding() async throws {
        let service = makeService()
        let a = primaryQuotaReserveAccount("a", used: 5)
        let b = primaryQuotaReserveAccount("b", used: 10, active: false)
        let c = primaryQuotaReserveAccount("c", used: 30, active: false)
        let order = PoolLoginPolicy(manualOrder: ["a","b","c"])
        service.updateState(accounts: [a,b,c], quotaSortSettings: .init(), accountUsageMode: .aggregateGateway, loginPolicy: order)
        let old = ParsedGatewayRequest(method: "POST", path: "/v1/responses", headers: ["session_id":"key"], body: Data("{}".utf8))
        MockURLProtocol.handler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
        }
        _ = try await postToGateway(service: service, stickyKey: "key", body: "{}")
        MockURLProtocol.handler = { request in
            let id = request.value(forHTTPHeaderField: "chatgpt-account-id")
            XCTAssertNotEqual(id, b.remoteAccountId)
            if id == a.remoteAccountId {
                var drained = b
                drained.primaryUsedPercent = 100
                service.updateState(accounts: [a,drained,c], quotaSortSettings: .init(), accountUsageMode: .aggregateGateway, loginPolicy: order)
            }
            let status = id == a.remoteAccountId ? 401 : 200
            return (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, Data((id ?? "").utf8))
        }
        let result = try await service.postResponsesProbeForTesting(request: old)
        XCTAssertEqual(String(decoding: result.body, as: UTF8.self), c.remoteAccountId)
        XCTAssertEqual(service.stickyBindingsSnapshot().first?.accountID, "a")
    }

    func testCompressedTurnAndIdleSocketFollowSameOrder() async throws {
        let service = makeService()
        let a = primaryQuotaReserveAccount("a", used: 5)
        let b = primaryQuotaReserveAccount("b", used: 10, active: false)
        service.updateState(accounts: [a,b], quotaSortSettings: .init(), accountUsageMode: .aggregateGateway,
                            loginPolicy: .init(manualOrder: ["a","b"]))
        MockURLProtocol.handler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
        }
        _ = try await postToGateway(service: service, stickyKey: "key", body: #"{"input":"start"}"#, turnID: "one")
        service.updateState(accounts: [a,b], quotaSortSettings: .init(), accountUsageMode: .aggregateGateway,
                            loginPolicy: .init(manualOrder: ["b","a"]))
        func target(_ text: String, busy: Bool = false) -> String? {
            service.socketTargetForTesting(Data(text.utf8), key: "key", current: "a", busy: busy)
        }
        let next = #"{"type":"response.create","turn_id":"two","input":"next"}"#
        XCTAssertEqual(target(next), "b")
        XCTAssertNil(target(next, busy: true))
        XCTAssertEqual(target(#"{"type":"response.create","turn_id":"one","input":"retry"}"#), "a")
        XCTAssertEqual(target(#"{"type":"response.create","input":[{"type":"function_call_output"}]}"#), "a")
        XCTAssertEqual(target(#"{"type":"response.create","input":"next","previous_response_id":"private"}"#), "a")
        let compressed = try XCTUnwrap(Data(base64Encoded: "KLUv/QRYgQAAeyJpbnB1dCI6Im5leHQifaZ/mcY="))
        let req = ParsedGatewayRequest(method: "POST", path: "/v1/responses",
            headers: ["session_id":"key","content-encoding":"zstd","x-codex-turn-id":"two"], body: compressed)
        XCTAssertEqual(String(decoding: req.routingRequest().body, as: UTF8.self), #"{"input":"next"}"#)
        _ = try await service.postResponsesProbeForTesting(request: req)
        XCTAssertEqual(service.stickyBindingsSnapshot().first?.accountID, "b")
    }

    #if DEBUG
    func testLoopbackSocketMovesOnlyBetweenTurns() async throws {
        let options = NWProtocolWebSocket.Options()
        options.autoReplyPing = true
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        params.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        let listener = try NWListener(using: params)
        let queue = DispatchQueue(label: "test.loopback.ws")
        let count = OSAllocatedUnfairLock(initialState: 0)
        listener.newConnectionHandler = { client in
            let index = count.withLock { $0 += 1; return $0 }
            client.start(queue: queue)
            @Sendable func receive() {
                client.receiveMessage { data, context, _, error in
                    guard error == nil, data != nil else { client.cancel(); return }
                    let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
                    guard meta?.opcode == .text else { receive(); return }
                    let frame = NWProtocolWebSocket.Metadata(opcode: .text)
                    let context = NWConnection.ContentContext(identifier: "reply", metadata: [frame])
                    let response = "{\"type\":\"response.completed\",\"socket\":\(index)}"
                    client.send(content: Data(response.utf8), contentContext: context, isComplete: true,
                                completion: .contentProcessed { _ in receive() })
                }
            }
            receive()
        }
        listener.start(queue: queue)
        defer { listener.cancel() }
        for _ in 0..<100 where (listener.port?.rawValue ?? 0) == 0 { try await Task.sleep(nanoseconds: 20_000_000) }
        let upstream = try XCTUnwrap(listener.port)
        var runtime = OpenAIAccountGatewayRuntimeConfiguration.live
        runtime.port = UInt16(46000 + ProcessInfo.processInfo.processIdentifier % 1000)
        runtime.upstreamResponsesURL = URL(string: "ws://127.0.0.1:\(upstream.rawValue)/responses")!
        let service = OpenAIAccountGatewayService(runtimeConfiguration: runtime)
        defer { service.stop() }
        func order(_ ids: [String]) {
            service.updateState(accounts: [routingTestAccount("a"), routingTestAccount("b")],
                                quotaSortSettings: .init(), accountUsageMode: .aggregateGateway, loginPolicy: .init(manualOrder: ids))
        }
        order(["a","b"])
        service.startIfNeeded()
        for _ in 0..<100 where !service.isRouteListenerReady { try await Task.sleep(nanoseconds: 20_000_000) }
        var request = URLRequest(url: URL(string: "ws://127.0.0.1:\(runtime.port)/v1/responses")!)
        request.setValue("socket-test", forHTTPHeaderField: "session_id")
        let client = URLSession.shared.webSocketTask(with: request)
        client.resume()
        let timeout = Task {
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard !Task.isCancelled else { return }
            client.cancel(with: .goingAway, reason: nil)
        }
        defer { timeout.cancel(); client.cancel(with: .normalClosure, reason: nil) }
        func send(_ frame: String, socket: Int, id: String) async throws {
            try await client.send(.string(frame))
            guard case .string(let reply) = try await client.receive() else { return XCTFail("无文本响应") }
            XCTAssertTrue(reply.contains("\"socket\":\(socket)"), reply)
            XCTAssertEqual(service.stickyBindingsSnapshot().first?.accountID, id)
        }
        try await send(#"{"type":"response.create","input":"start","turn_id":"1"}"#, socket: 1, id: "a")
        order(["b","a"])
        try await send(#"{"type":"response.create","input":[{"type":"function_call_output"}]}"#, socket: 1, id: "a")
        try await send(#"{"type":"response.create","input":"next","turn_id":"2"}"#, socket: 2, id: "b")
        try await send(#"{"type":"response.create","input":"retry","turn_id":"2"}"#, socket: 2, id: "b")
    }
    #endif

    func testFreshQuotaRestoresRoutingWithoutClearingIndependentRateLimit() async throws {
        let service = makeService()
        var account = primaryQuotaReserveAccount("plus", used: 0)
        account.lastChecked = Date().addingTimeInterval(-60)
        func publish() {
            service.updateState(accounts: [account], quotaSortSettings: .init(), accountUsageMode: .aggregateGateway)
        }
        let quota = #"{"type":"error","code":"usage_limit_exceeded","retry_after":3600}"#
        publish()
        XCTAssertTrue(service.noteInBandAccountSignalForTesting(quota, accountID: "plus", stickyKey: nil))
        publish()
        XCTAssertTrue(service.trafficSnapshot().exhausted.contains("plus"))
        account.secondaryUsedPercent = 100
        account.lastChecked = Date()
        publish()
        XCTAssertTrue(service.trafficSnapshot().exhausted.contains("plus"))
        account.secondaryUsedPercent = 0
        account.lastChecked = Date()
        publish()
        XCTAssertTrue(service.trafficSnapshot().blocked.isEmpty)
        XCTAssertTrue(service.stickyBindingsSnapshot().isEmpty)
        MockURLProtocol.handler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
        }
        let result = try await postToGateway(service: service, stickyKey: "restored", body: #"{"input":"next"}"#)
        XCTAssertEqual(result.statusCode, 200)
        XCTAssertEqual(service.stickyBindingsSnapshot().first?.accountID, "plus")
        XCTAssertTrue(service.noteInBandAccountSignalForTesting(quota, accountID: "plus", stickyKey: "restored"))
        XCTAssertTrue(service.noteInBandAccountSignalForTesting(
            #"{"type":"error","code":"rate_limit_exceeded","retry_after":60}"#, accountID: "plus", stickyKey: nil))
        account.lastChecked = Date()
        publish()
        XCTAssertTrue(service.trafficSnapshot().exhausted.isEmpty)
        XCTAssertTrue(service.trafficSnapshot().blocked.contains("plus"))
        XCTAssertLessThan(try XCTUnwrap(service.runtimeBlockedUntilForTesting(accountID: "plus")).timeIntervalSinceNow, 65)
    }

    func testEstablishedSocketRejectsBlockedAndExhaustedAccount() throws {
        let service = makeService()
        var a = primaryQuotaReserveAccount("a",used: 10)
        let b = primaryQuotaReserveAccount("b",used: 10,active: false)
        let request = Data(#"{"type":"response.create","input":[]}"#.utf8)
        service.updateState(accounts:[a,b],quotaSortSettings:.init(),accountUsageMode:.aggregateGateway)
        XCTAssertTrue(service.noteInBandAccountSignalForTesting(#"{"type":"error","code":"usage_limit_exceeded"}"#,accountID:"a",stickyKey:"shared"))
        XCTAssertFalse(service.noteInBandAccountSignalForTesting(
            #"{"type":"response.output_text.delta","delta":"You have hit your usage limit"}"#, accountID: "b", stickyKey: "other"))
        let blocked = service.trafficSnapshot().blocked.contains("a")
        XCTAssertTrue(blocked)
        XCTAssertThrowsError(try service.routedWebSocketPayloadForTesting(request, accountID:"a"))
        a.primaryUsedPercent = 100
        service.updateState(accounts:[a,b],quotaSortSettings:.init(),accountUsageMode:.aggregateGateway)
        XCTAssertThrowsError(try service.routedWebSocketPayloadForTesting(request, accountID:"a"))
    }

    @MainActor
    func testPoolContinuityWithRealLoopbackAndLateFailure() async throws {
        let upstreamServer = try ScriptedLocalHTTPResponseServer { request in
            let who = request.headers["chatgpt-account-id"] ?? "?"
            let body = String(decoding: request.body, as: UTF8.self)
            if body.contains("drop-partial") { return .partialThenClose }
            if body.contains("stop-"+who) {
                let wait = 60
                let failure = "{\"error\":{\"code\":\"usage_limit_exceeded\",\"retry_after\":\(wait)}}"
                return .respond(statusCode: 429, contentType: "application/json", body: Data(failure.utf8))
            }
            if body.contains("history-seed-turn") {
                let event = #"{"type":"response.completed","response":{"id":"resp-A","status":"completed","output":[{"role":"assistant","content":"reply-40"}]}}"#
                return .respond(statusCode: 200, contentType: "text/event-stream", body: Data("data: \(event)\n\n".utf8))
            }
            if who != "A", body.contains("previous_response_id") {
                return .respond(statusCode: 400, contentType: "application/json",
                                body: Data(#"{"error":{"code":"previous_response_not_found"}}"#.utf8))
            }
            if body.contains("late-error") {
                return .respond(statusCode: 200, contentType: "text/event-stream", body: Data("data: {\"type\":\"response.output_text.delta\",\"delta\":\"partial\"}\n\ndata: {\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"usage_limit_exceeded\"}}}\n\n".utf8))
            }
            return .respond(statusCode: 200, contentType: "text/event-stream", body: Data("data: ok-\(who)\n\n".utf8))
        }
        defer { upstreamServer.stop() }
        let port = UInt16(48_000 + ProcessInfo.processInfo.processIdentifier % 1000)
        let service = OpenAIAccountGatewayService(runtimeConfiguration: .init(
            host:"127.0.0.1", port:port, upstreamResponsesURL:upstreamServer.url(path:"/v1/responses"),
            upstreamResponsesCompactURL:upstreamServer.url(path:"/v1/responses/compact"),
            upstreamImagesGenerationsURL:upstreamServer.url(path:"/v1/images/generations"),
            upstreamImagesEditsURL:upstreamServer.url(path:"/v1/images/edits")))
        defer { service.stop() }
        let store = TokenStore(openAIAccountGatewayService:service,codexRunningProcessIDs:{[123]},loadServiceTierCatalog:{nil})
        var owners = [String:String]()
        for id in ["A","B","C"] {
            var a = try makeOAuthAccount(accountID:id,email:id+"@example.invalid")
            a.idToken = try makeJWT(payload:["https://api.openai.com/auth":["chatgpt_user_id":"u"+id]])
            a.primaryUsedPercent = id == "C" ? 88 : 1
            a.lastChecked = Date()
            store.addOrUpdate(a)
            let data = try JSONSerialization.data(withJSONObject:["tokens":["account_id":id,"id_token":a.idToken]])
            owners[id] = try XCTUnwrap(CodexDesktopOwnerHash.compute(fromAuthJSONData:data))
        }
        try store.activate(XCTUnwrap(store.oauthAccount(accountID:"A")))
        try store.setOfficialPoolEnabled(true)
        let key = "electron-owner-value:selected-project:"
        let roots = "electron-owner-value:active-workspace-roots:"
        let hints = "electron-owner-value:thread-workspace-root-hints:"
        let state: [String:Any] = [key+owners["A"]!:"project-A",roots+owners["A"]!:["/repo/A"],
                                    hints+owners["A"]!:["shared":"/repo/A"],
                                    "electron-owner-value:thread-writable-roots:"+owners["A"]!:["shared":["/repo/A"]],
                                    hints+owners["B"]!:["shared":"/repo/B"],
                                    key+owners["B"]!:"project-B",roots+owners["B"]!:["/repo/B"]]
        try CodexPaths.writeSecureFile(JSONSerialization.data(withJSONObject:state),to:CodexPaths.desktopGlobalStateJSONURL)
        let file = CodexPaths.codexRoot.appendingPathComponent("sessions/shared.jsonl")
        try FileManager.default.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
        try Data("history-seed".utf8).write(to:file)
        for _ in 0..<100 where !service.isRouteListenerReady { try await Task.sleep(nanoseconds:20_000_000) }
        XCTAssertTrue(service.isRouteListenerReady)
        var upgrade = URLRequest(url: URL(string:"http://127.0.0.1:\(port)/v1/responses")!)
        upgrade.setValue("websocket", forHTTPHeaderField:"Upgrade")
        let (_, upgradeResponse) = try await URLSession.shared.data(for: upgrade)
        XCTAssertEqual((upgradeResponse as? HTTPURLResponse)?.statusCode, 426)
        let indicator = GatewayTrafficIndicator()
        indicator.start(store)
        defer { indicator.stop() }
        var history = [["role":"user","content":"origin"],["type":"function_call","call_id":"tool1","name":"build","arguments":"{}"],["type":"function_call_output","call_id":"tool1","output":"artifact"]]
        func post(_ marker:String) async throws -> Int {
            var payload: [String:Any] = ["model":"gpt-5.5","instructions":marker,"input":history]
            if marker.hasPrefix("retry-") { payload["previous_response_id"] = "resp-A" }
            let data = try JSONSerialization.data(withJSONObject:payload)
            let before = upstreamServer.requests.count
            let result = try await postToRunningGateway(port:port,stickyKey:"shared",body:String(decoding:data,as:UTF8.self))
            let attempts = upstreamServer.requests.dropFirst(before)
            for req in attempts {
                XCTAssertEqual(req.headers["session_id"],"shared")
                let sent = try Self.jsonObject(req.body)
                XCTAssertTrue((sent["input"] as? [[String:String]]) == history)
                if marker == "retry-with-client-history" { XCTAssertNil(sent["previous_response_id"]) }
                if marker == "retry-incomplete" { XCTAssertEqual(sent["previous_response_id"] as? String, "resp-A") }
            }
            if marker != "normal" {
                try await Task.sleep(nanoseconds:100_000_000)
                if marker == "history-seed-turn" {
                    XCTAssertEqual(indicator.boundIDs, ["A"])
                    XCTAssertTrue(service.trafficSnapshot().active.isEmpty)
                }
                if marker == "stop-B" {
                    XCTAssertEqual(indicator.boundIDs, ["C"])
                    XCTAssertNil(service.trafficSnapshot().issue)
                }
                if marker == "late-error" {
                    XCTAssertFalse(indicator.boundIDs.contains("A"))
                    XCTAssertTrue(result.body.contains("partial"))
                    XCTAssertTrue(result.body.contains("response.failed"))
                    XCTAssertEqual(attempts.count, 1)
                }
            }
            return result.statusCode
        }
        // 手动顺序先选 C。切回用量排序后，工具结果仍走 C，下一条用户消息再选 A。
        func order(_ mode: CodexBarOpenAIAccountOrderingMode) throws {
            try store.saveOpenAIAccountSettings(.init(
                accountOrder: ["C", "B", "A"], accountUsageMode: .aggregateGateway, accountOrderingMode: mode,
                manualActivationBehavior: .updateConfigOnly, remoteConnectionAccountID: nil,
                hybridTargetSelection: nil, reserveActiveAccountQuota: false
            ))
        }
        try order(.manual)
        _ = try await post("normal")
        XCTAssertEqual(upstreamServer.requests.last?.headers["chatgpt-account-id"], "C")
        try order(.quotaSort)
        _ = try await post("normal")
        XCTAssertEqual(upstreamServer.requests.last?.headers["chatgpt-account-id"], "C")
        XCTAssertEqual(store.activeAccount()?.accountId, "A")
        for i in 1...120 {
            history.append(["role":"user","content":"turn-\(i)"])
            let status = try await post(i == 40 ? "history-seed-turn" : i == 41 ? "late-error" : i == 81 ? "stop-B" : "normal")
            XCTAssertEqual(status,200)
            if i == 1 { XCTAssertEqual(upstreamServer.requests.last?.headers["chatgpt-account-id"], "A") }
            if i == 41 {
                XCTAssertEqual(service.trafficSnapshot().lastRequest?.model, "gpt-5.5")
                XCTAssertTrue(service.trafficSnapshot().exhausted.contains("A"))
                XCTAssertFalse(service.stickyBindingsSnapshot().contains { $0.accountID == "A" })
                let origin = history.removeFirst()
                let incomplete = try await post("retry-incomplete")
                XCTAssertEqual(incomplete, 400)
                history.insert(origin, at: 0)
                let recovered = try await post("retry-with-client-history")
                XCTAssertEqual(recovered, 200)
                XCTAssertEqual(upstreamServer.requests.last?.headers["chatgpt-account-id"], "B")
            }
            history.append(["role":"assistant","content":"reply-\(i)"])
        }
        XCTAssertEqual(store.activeAccount()?.accountId,"C")
        let saved = try Self.jsonObject(Data(contentsOf:CodexPaths.desktopGlobalStateJSONURL))
        for id in ["A","B","C"] {
            let owner = try XCTUnwrap(owners[id])
            if id != "A" { XCTAssertNil(saved["electron-owner-value:thread-writable-roots:" + owner]) }
            XCTAssertEqual(saved[key+owner] as? String, "project-A")
            XCTAssertEqual(saved[roots+owner] as? [String], ["/repo/A"])
            XCTAssertEqual((saved[hints+owner] as? [String:String])?["shared"], "/repo/A")
        }
        XCTAssertEqual(try Data(contentsOf:file),Data("history-seed".utf8))
        let n = upstreamServer.requests.count
        let truncated = try await postToRunningGateway(port: port, stickyKey: "shared",
            body: #"{"model":"gpt-5.5","input":"drop-partial"}"#)
        XCTAssertEqual(truncated.statusCode, 200)
        XCTAssertTrue(truncated.body.contains("partial"))
        XCTAssertFalse(truncated.body.contains("HTTP/1.1"))
        XCTAssertEqual(service.trafficSnapshot().issue, .interrupted)
        XCTAssertEqual(upstreamServer.requests.count, n + 1)
        let last = try await post("stop-C")
        XCTAssertEqual(last,429)
        let empty = try await post("pool-empty")
        XCTAssertEqual(empty,429)
        let compact = try await postToRunningGateway(port: port, path: "/v1/responses/compact",
                                                     stickyKey: "shared", body: #"{"input":[]}"#)
        XCTAssertEqual(compact.statusCode, 429)
        XCTAssertEqual(service.trafficSnapshot().issue, .quota)
        XCTAssertTrue(compact.body.contains("usage_limit_exceeded"))
    }

    func testDefaultServiceUsesDedicatedUpstreamSessionConfiguration() {
        let service = OpenAIAccountGatewayService()

        XCTAssertTrue(service.usesDedicatedUpstreamSessionForTesting())

        let configuration = service.upstreamTransportConfigurationForTesting()
        XCTAssertEqual(configuration.requestTimeout, 300)
        XCTAssertEqual(configuration.resourceTimeout, 3600)
        XCTAssertEqual(configuration.webSocketReadyBudget, 8)
        XCTAssertFalse(configuration.waitsForConnectivity)
    }

    func testDefaultServiceUsesDedicatedImagesUpstreamSessionWithLongerTimeouts() {
        let service = OpenAIAccountGatewayService()

        XCTAssertTrue(service.usesDedicatedImagesUpstreamSessionForTesting())

        let imagesConfiguration = service.imagesUpstreamTransportConfigurationForTesting()
        XCTAssertEqual(imagesConfiguration.requestTimeout, 60)
        XCTAssertEqual(imagesConfiguration.resourceTimeout, 180)

        // 聚合聊天/长任务的 WebSocket 会话可能持续几十分钟，且中途有很长的静默「思考」期，
        // 因此它的超时预算现在明显比一次性、无增量字节的图片生成请求更宽松。
        let responsesConfiguration = service.upstreamTransportConfigurationForTesting()
        XCTAssertGreaterThan(responsesConfiguration.requestTimeout, imagesConfiguration.requestTimeout)
        XCTAssertGreaterThan(responsesConfiguration.resourceTimeout, imagesConfiguration.resourceTimeout)
    }

    func testLoopbackProxySafePolicyOnlyAppliesToLoopbackProxySnapshots() {
        let loopbackConfiguration = self.makeTransportConfiguration(
            proxyResolutionMode: .loopbackProxySafe,
            snapshot: self.makeProxySnapshot(
                httpHost: "127.0.0.1",
                httpPort: 1082,
                httpsHost: "localhost",
                httpsPort: 1082
            )
        )
        let loopbackService = self.makeService(upstreamTransportConfiguration: loopbackConfiguration)
        let loopbackPolicy = loopbackService.upstreamTransportPolicyForTesting()

        XCTAssertTrue(loopbackPolicy.loopbackProxySafeApplied)
        XCTAssertEqual(loopbackPolicy.systemProxySnapshot?.http?.host, "127.0.0.1")
        XCTAssertNil(loopbackPolicy.effectiveProxySnapshot?.http)
        XCTAssertNil(loopbackPolicy.effectiveProxySnapshot?.https)

        let corpConfiguration = self.makeTransportConfiguration(
            proxyResolutionMode: .loopbackProxySafe,
            snapshot: self.makeProxySnapshot(
                httpHost: "corp-proxy.example.com",
                httpPort: 8080,
                httpsHost: "corp-proxy.example.com",
                httpsPort: 8080
            )
        )
        let corpService = self.makeService(upstreamTransportConfiguration: corpConfiguration)
        let corpPolicy = corpService.upstreamTransportPolicyForTesting()

        XCTAssertFalse(corpPolicy.loopbackProxySafeApplied)
        XCTAssertEqual(corpPolicy.effectiveProxySnapshot?.http?.host, "corp-proxy.example.com")
        XCTAssertEqual(corpPolicy.effectiveProxySnapshot?.https?.host, "corp-proxy.example.com")
    }

    func testSystemProxyExceptionsSurviveLoopbackFiltering() throws {
        let settings: [AnyHashable: Any] = [
            kCFNetworkProxiesHTTPEnable as String: 1,
            kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPPort as String: 7890,
            kCFNetworkProxiesHTTPSEnable as String: 1,
            kCFNetworkProxiesHTTPSProxy as String: "corp-proxy.example.com",
            kCFNetworkProxiesHTTPSPort as String: 8080,
            kCFNetworkProxiesExceptionsList as String: [" localhost ", "*.local", ""],
            kCFNetworkProxiesExcludeSimpleHostnames as String: 1,
        ]
        let captured = try XCTUnwrap(OpenAIAccountGatewaySystemProxySnapshot(settings: settings))
        XCTAssertEqual(captured.exceptions, ["localhost", "*.local"])
        XCTAssertTrue(captured.excludesSimpleHostnames)

        let filtered = try XCTUnwrap(captured.applyingLoopbackSafePolicy().effectiveSnapshot)
        XCTAssertNil(filtered.http)
        XCTAssertEqual(filtered.https?.host, "corp-proxy.example.com")
        XCTAssertEqual(filtered.exceptions, captured.exceptions)
        XCTAssertTrue(filtered.excludesSimpleHostnames)

        let transport = self.makeTransportConfiguration(
            proxyResolutionMode: .loopbackProxySafe,
            snapshot: captured
        )
        let applied = try XCTUnwrap(transport.resolvedURLSessionConfiguration().configuration.connectionProxyDictionary)
        XCTAssertEqual(applied[kCFNetworkProxiesHTTPEnable as String] as? Int, 0)
        XCTAssertEqual(applied[kCFNetworkProxiesHTTPSEnable as String] as? Int, 1)
        XCTAssertEqual(applied[kCFNetworkProxiesExceptionsList as String] as? [String], ["localhost", "*.local"])
        XCTAssertEqual(applied[kCFNetworkProxiesExcludeSimpleHostnames as String] as? Int, 1)
    }

    func testConfiguredProxyParsesAddressProxyKeyAndInteropProfiles() throws {
        let httpProxy = try XCTUnwrap(
            OpenAIAccountGatewayConfiguredProxy(address: "http://127.0.0.1:7890")
        )
        XCTAssertEqual(httpProxy.kind, .http)
        XCTAssertEqual(httpProxy.host, "127.0.0.1")
        XCTAssertEqual(httpProxy.port, 7890)
        XCTAssertEqual(httpProxy.connectionProxyDictionary[kCFNetworkProxiesHTTPEnable as String] as? Int, 1)
        XCTAssertEqual(httpProxy.connectionProxyDictionary[kCFNetworkProxiesHTTPSEnable as String] as? Int, 1)

        let socksProxy = try XCTUnwrap(
            OpenAIAccountGatewayConfiguredProxy(address: "socks5://localhost:1080")
        )
        XCTAssertEqual(socksProxy.kind, .socks)
        XCTAssertEqual(socksProxy.host, "localhost")
        XCTAssertEqual(socksProxy.port, 1080)
        XCTAssertEqual(socksProxy.connectionProxyDictionary[kCFNetworkProxiesSOCKSEnable as String] as? Int, 1)

        let remoteDNSProxy = try XCTUnwrap(
            OpenAIAccountGatewayConfiguredProxy(address: "socks5h://localhost:1080")
        )
        XCTAssertEqual(remoteDNSProxy.kind, .socks)
        XCTAssertEqual(remoteDNSProxy.host, "localhost")

        let keyProxy = try XCTUnwrap(
            OpenAIAccountGatewayConfiguredProxy(proxyKey: "http|192.168.31.165|7897||")
        )
        XCTAssertEqual(keyProxy.kind, .http)
        XCTAssertEqual(keyProxy.host, "192.168.31.165")
        XCTAssertEqual(keyProxy.port, 7897)

        let profiles = OpenAIAccountGatewayConfiguredProxy.profilesByKey(
            fromInteropProxiesJSON: """
            [
              {"proxy_key":"http|127.0.0.1|7890||","protocol":"http","host":"127.0.0.1","port":7890,"status":"active"},
              {"proxy_key":"http|127.0.0.1|9999||","protocol":"http","host":"127.0.0.1","port":9999,"status":"inactive"}
            ]
            """
        )
        XCTAssertEqual(profiles["http|127.0.0.1|7890||"], httpProxy)
        XCTAssertNil(profiles["http|127.0.0.1|9999||"])
    }

    func testPOSTFailureDiagnosticsExposeFailureClassOutput() throws {
        let service = self.makeService(
            upstreamTransportConfiguration: self.makeTransportConfiguration(
                proxyResolutionMode: .loopbackProxySafe,
                snapshot: self.makeProxySnapshot(
                    httpsHost: "127.0.0.1",
                    httpsPort: 1082
                )
            )
        )

        let transportDiagnostic = try XCTUnwrap(
            service.upstreamFailureDiagnosticForTesting(
                routePath: "/v1/responses/compact",
                failure: .transport(URLError(.timedOut))
            )
        )
        XCTAssertEqual(transportDiagnostic.route, "compact")
        XCTAssertEqual(transportDiagnostic.failureClass, .transport)
        XCTAssertEqual(transportDiagnostic.errorDomain, NSURLErrorDomain)
        XCTAssertEqual(transportDiagnostic.errorCode, URLError.timedOut.rawValue)
        XCTAssertTrue(transportDiagnostic.loopbackProxySafeApplied)

        let upstreamStatusDiagnostic = try XCTUnwrap(
            service.upstreamFailureDiagnosticForTesting(
                routePath: "/v1/responses/compact",
                failure: .upstreamStatus(502)
            )
        )
        XCTAssertEqual(upstreamStatusDiagnostic.failureClass, .upstreamStatus)
        XCTAssertEqual(upstreamStatusDiagnostic.statusCode, 502)

        let protocolFailure = service.classifyPOSTFailureForTesting(URLError(.badServerResponse))
        XCTAssertEqual(protocolFailure.failureClass, .protocolViolation)
        let protocolDiagnostic = try XCTUnwrap(
            service.upstreamFailureDiagnosticForTesting(
                routePath: "/v1/responses/compact",
                failure: protocolFailure
            )
        )
        XCTAssertEqual(protocolDiagnostic.failureClass, .protocolViolation)
        XCTAssertEqual(protocolDiagnostic.errorCode, URLError.badServerResponse.rawValue)

        let accountStatusDiagnostic = try XCTUnwrap(
            service.upstreamFailureDiagnosticForTesting(
                routePath: "/v1/responses/compact",
                failure: .accountStatus(429)
            )
        )
        XCTAssertEqual(accountStatusDiagnostic.failureClass, .accountStatus)
        XCTAssertEqual(accountStatusDiagnostic.statusCode, 429)
    }

    func testResponsesCompactPOSTLoopbackProxySafePolicyAvoidsSynthetic502OnEquivalentRuntimePath() async throws {
        let upstreamServer = try LocalHTTPResponseServer(
            statusCode: 200,
            contentType: "application/json",
            responseBody: #"{"ok":true}"#
        )
        let rejectingProxy = try RejectingHTTPProxyServer()
        defer {
            upstreamServer.stop()
            rejectingProxy.stop()
        }

        let runtimeConfiguration = OpenAIAccountGatewayRuntimeConfiguration(
            host: "127.0.0.1",
            port: 1456,
            upstreamResponsesURL: upstreamServer.url(path: "/v1/responses"),
            upstreamResponsesCompactURL: upstreamServer.url(path: "/v1/responses/compact"),
            upstreamImagesGenerationsURL: upstreamServer.url(path: "/v1/images/generations"),
            upstreamImagesEditsURL: upstreamServer.url(path: "/v1/images/edits")
        )
        let proxySnapshot = self.makeProxySnapshot(
            httpHost: "127.0.0.1",
            httpPort: Int(rejectingProxy.port)
        )
        let account = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "plus"
        )

        let legacyDiagnosticsQueue = DispatchQueue(label: "OpenAIAccountGatewayServiceTests.legacyDiagnostics")
        var legacyDiagnostics: [OpenAIAccountGatewayUpstreamFailureDiagnostic] = []
        let legacyService = OpenAIAccountGatewayService(
            upstreamTransportConfiguration: self.makeTransportConfiguration(
                requestTimeout: 2,
                resourceTimeout: 2,
                proxyResolutionMode: .systemDefault,
                snapshot: proxySnapshot
            ),
            runtimeConfiguration: runtimeConfiguration,
            routeJournalStore: OpenAIAggregateRouteJournalStore(
                fileURL: CodexPaths.openAIGatewayRouteJournalURL
            ),
            diagnosticsReporter: { diagnostic in
                legacyDiagnosticsQueue.sync {
                    legacyDiagnostics.append(diagnostic)
                }
            }
        )
        legacyService.updateState(
            accounts: [account],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        let legacyResponse = try await self.postToGateway(
            service: legacyService,
            path: "/v1/responses/compact",
            stickyKey: "compact-loopback-legacy",
            body: """
            {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"compact hello"}]}],"service_tier":"priority","store":true,"max_output_tokens":128,"temperature":0.7,"top_p":0.9,"stream":false,"include":["reasoning.encrypted_content"],"tools":[{"type":"noop"}],"parallel_tool_calls":true}
            """
        )

        XCTAssertEqual(legacyResponse.statusCode, 502)
        XCTAssertEqual(
            legacyResponse.body,
            #"{"error":{"message":"codexbar gateway failed to reach OpenAI upstream"}}"#
        )
        let proxyHitsAfterLegacy = rejectingProxy.connectionCount
        XCTAssertGreaterThanOrEqual(proxyHitsAfterLegacy, 1)
        XCTAssertTrue(upstreamServer.requests.isEmpty)
        XCTAssertEqual(legacyDiagnosticsQueue.sync { legacyDiagnostics.last?.route }, "compact")
        XCTAssertEqual(legacyDiagnosticsQueue.sync { legacyDiagnostics.last?.loopbackProxySafeApplied }, false)

        let fixedDiagnosticsQueue = DispatchQueue(label: "OpenAIAccountGatewayServiceTests.fixedDiagnostics")
        var fixedDiagnostics: [OpenAIAccountGatewayUpstreamFailureDiagnostic] = []
        let fixedService = OpenAIAccountGatewayService(
            upstreamTransportConfiguration: self.makeTransportConfiguration(
                requestTimeout: 2,
                resourceTimeout: 2,
                proxyResolutionMode: .loopbackProxySafe,
                snapshot: proxySnapshot
            ),
            runtimeConfiguration: runtimeConfiguration,
            routeJournalStore: OpenAIAggregateRouteJournalStore(
                fileURL: CodexPaths.openAIGatewayRouteJournalURL
            ),
            diagnosticsReporter: { diagnostic in
                fixedDiagnosticsQueue.sync {
                    fixedDiagnostics.append(diagnostic)
                }
            }
        )
        fixedService.updateState(
            accounts: [account],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        let fixedResponse = try await self.postToGateway(
            service: fixedService,
            path: "/v1/responses/compact",
            stickyKey: "compact-loopback-fixed",
            body: """
            {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"compact hello"}]}],"service_tier":"priority","store":true,"max_output_tokens":128,"temperature":0.7,"top_p":0.9,"stream":false,"include":["reasoning.encrypted_content"],"tools":[{"type":"noop"}],"parallel_tool_calls":true}
            """
        )

        XCTAssertEqual(fixedResponse.statusCode, 200)
        XCTAssertEqual(fixedResponse.body, #"{"ok":true}"#)
        XCTAssertEqual(rejectingProxy.connectionCount, proxyHitsAfterLegacy)
        XCTAssertEqual(upstreamServer.requests.count, 1)
        XCTAssertEqual(upstreamServer.requests.first?.path, "/v1/responses/compact")
        let compactBody = try XCTUnwrap(
            try JSONSerialization.jsonObject(
                with: try XCTUnwrap(upstreamServer.requests.first?.body)
            ) as? [String: Any]
        )
        self.assertCompactBody(compactBody, expectedText: "compact hello")
        XCTAssertTrue(fixedDiagnosticsQueue.sync { fixedDiagnostics.isEmpty })
    }

    func testResponsesPOSTRecordsRouteForStickySession() async throws {
        let routeJournalStore = OpenAIAggregateRouteJournalStore(
            fileURL: CodexPaths.openAIGatewayRouteJournalURL
        )
        let service = self.makeService(routeJournalStore: routeJournalStore)

        let account = TokenAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "plus",
            primaryUsedPercent: 10,
            secondaryUsedPercent: 10
        )
        service.updateState(
            accounts: [account],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        MockURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (response, Data("data: ok\n\n".utf8))
        }

        _ = try await self.postToGateway(
            service: service,
            stickyKey: "thread-aggregate-1",
            body: """
            {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"hello"}]}]}
            """
        )

        let routeHistory = routeJournalStore.routeHistory()
        XCTAssertEqual(routeHistory.count, 1)
        XCTAssertEqual(routeHistory.first?.threadID, "thread-aggregate-1")
        XCTAssertEqual(routeHistory.first?.accountID, "acct-alpha")
    }

    func testStickyBindingsSnapshotAndClearOnlyAffectInMemoryBinding() async throws {
        let routeJournalStore = OpenAIAggregateRouteJournalStore(
            fileURL: CodexPaths.openAIGatewayRouteJournalURL
        )
        let service = self.makeService(routeJournalStore: routeJournalStore)
        let account = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "plus"
        )
        service.updateState(
            accounts: [account],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        MockURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (response, Data("data: ok\n\n".utf8))
        }

        _ = try await self.postToGateway(
            service: service,
            stickyKey: "thread-sticky-clear",
            body: """
            {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"hello"}]}]}
            """
        )

        XCTAssertEqual(service.stickyBindingsSnapshot().map(\.threadID), ["thread-sticky-clear"])
        let first = try XCTUnwrap(service.stickyBindingsSnapshot().first)
        _ = try await self.postToGateway(service: service, stickyKey: first.threadID,
                                         body: #"{"model":"gpt-5.5","input":[]}"#)
        XCTAssertFalse(service.clearStickyBinding(ifUnchanged: first))
        let refreshed = try XCTUnwrap(service.stickyBindingsSnapshot().first)
        XCTAssertTrue(service.clearStickyBinding(ifUnchanged: refreshed))
        XCTAssertTrue(service.stickyBindingsSnapshot().isEmpty)
        XCTAssertEqual(routeJournalStore.routeHistory().map(\.threadID), ["thread-sticky-clear"])
    }

    @MainActor
    func testLightsFollowMultipleIdleBindingsUntilLastRelease() async throws {
        let gateway = makeService()
        let store = TokenStore(openAIAccountGatewayService: gateway, codexRunningProcessIDs: { [] })
        for id in ["A", "B"] {
            store.addOrUpdate(try makeOAuthAccount(accountID: id, email: id + "@example.invalid"))
        }
        try store.activate(XCTUnwrap(store.oauthAccount(accountID: "A")))
        try store.setOfficialPoolEnabled(true)
        let indicator = GatewayTrafficIndicator()
        indicator.start(store)
        defer { indicator.stop(); gateway.stop() }
        XCTAssertTrue(indicator.boundIDs.isEmpty)
        MockURLProtocol.handler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
        }
        func bind(_ thread: String, to id: String) async throws {
            gateway.updateState(accounts: store.accounts, quotaSortSettings: .init(), accountUsageMode: .aggregateGateway,
                                loginPolicy: .init(manualOrder: [id]))
            _ = try await postToGateway(service: gateway, stickyKey: thread, body: #"{"input":"next"}"#)
            indicator.refresh(store)
        }
        try await bind("first", to: "A")
        try await bind("second", to: "A")
        try await bind("third", to: "B")
        XCTAssertTrue(gateway.trafficSnapshot().active.isEmpty)
        XCTAssertEqual(indicator.boundIDs, ["A","B"])
        let first = try XCTUnwrap(indicator.bindings.first { $0.threadID == "first" })
        XCTAssertTrue(gateway.clearStickyBinding(ifUnchanged: first))
        indicator.refresh(store)
        XCTAssertEqual(indicator.boundIDs, ["A","B"])
        try await bind("second", to: "B")
        XCTAssertEqual(indicator.boundIDs, ["B"])
        for binding in indicator.bindings { XCTAssertTrue(gateway.clearStickyBinding(ifUnchanged: binding)) }
        indicator.refresh(store)
        XCTAssertTrue(indicator.boundIDs.isEmpty)
    }

    func testResponsesProbeGETBuildsWebSocketHandshakeWhenHeadersAndAccountExist() async throws {
        let service = self.makeService()

        let account = TokenAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "plus",
            primaryUsedPercent: 10,
            secondaryUsedPercent: 10
        )
        service.updateState(
            accounts: [account],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        let request = try XCTUnwrap(
            service.parseRequestForTesting(
                from: self.rawRequest(
                    lines: [
                        "GET /v1/responses HTTP/1.1",
                        "Host: 127.0.0.1:1456",
                        "Connection: Upgrade",
                        "Upgrade: websocket",
                        "Sec-WebSocket-Version: 13",
                        "Sec-WebSocket-Key: dGVzdC1jb2RleGJhcg==",
                    ]
                )
            )
        )

        let response = service.webSocketUpgradeProbeForTesting(request: request)

        XCTAssertEqual(response.statusCode, 101)
        XCTAssertEqual(
            response.headers["Sec-WebSocket-Accept"],
            "jbsNjU5oGfarrt3XvjT/Dv7jeRU="
        )
        XCTAssertEqual(response.headers["Upgrade"], "websocket")
        XCTAssertEqual(response.headers["Connection"], "Upgrade")
        XCTAssertTrue(response.body.isEmpty)
    }

    func testWebSocketReadyBudgetIsInjectableAndObservable() async throws {
        let service = self.makeService(
            upstreamTransportConfiguration: .init(
                requestTimeout: 11,
                resourceTimeout: 13,
                webSocketReadyBudget: 7,
                waitsForConnectivity: false
            )
        )
        let account = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "plus"
        )
        service.updateState(
            accounts: [account],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        let request = try XCTUnwrap(
            service.parseRequestForTesting(
                from: self.rawRequest(
                    lines: [
                        "GET /v1/responses HTTP/1.1",
                        "Host: 127.0.0.1:1456",
                        "Connection: Upgrade",
                        "Upgrade: websocket",
                        "Sec-WebSocket-Version: 13",
                        "Sec-WebSocket-Key: dGVzdC1jb2RleGJhcg==",
                    ]
                )
            )
        )

        var observedBudgets: [TimeInterval] = []
        let selection = try await service.establishResponsesWebSocketProbeForTesting(request: request) {
            account,
            requestedProtocol,
            readyBudget in
            observedBudgets.append(readyBudget)
            XCTAssertEqual(account.accountId, "acct-alpha")
            XCTAssertNil(requestedProtocol)
            return nil
        }

        XCTAssertEqual(selection.accountID, "acct-alpha")
        XCTAssertEqual(observedBudgets, [7])
    }

    func testResponsesWebSocketTransportFailureDoesNotFailoverAcrossAccounts() async throws {
        let service = self.makeService()
        let primary = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "plus"
        )
        let secondary = self.makeGatewayAccount(
            email: "beta@example.com",
            accountId: "acct-beta",
            openAIAccountId: "openai-beta",
            accessToken: "token-beta",
            refreshToken: "refresh-beta",
            idToken: "id-beta",
            planType: "free"
        )
        service.updateState(
            accounts: [primary, secondary],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        let request = try XCTUnwrap(
            service.parseRequestForTesting(from: self.makeWebSocketUpgradeRequest(stickyKey: "ws-transport-failure"))
        )

        var attemptedAccountIDs: [String] = []
        do {
            _ = try await service.establishResponsesWebSocketProbeForTesting(request: request) {
                account,
                _,
                _ in
                attemptedAccountIDs.append(account.accountId)
                throw OpenAIAccountGatewayUpstreamFailure.transport(URLError(.timedOut))
            }
            XCTFail("expected websocket transport failure")
        } catch let failure as OpenAIAccountGatewayUpstreamFailure {
            XCTAssertEqual(failure.failoverDisposition, .doNotFailover)
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        XCTAssertEqual(attemptedAccountIDs, ["acct-alpha"])
        XCTAssertNil(service.currentRoutedAccountIDForTesting())
    }

    func testResponsesWebSocketProtocolFailureDoesNotFailoverWithoutStickyBinding() async throws {
        let service = self.makeService()
        let primary = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "plus"
        )
        let secondary = self.makeGatewayAccount(
            email: "beta@example.com",
            accountId: "acct-beta",
            openAIAccountId: "openai-beta",
            accessToken: "token-beta",
            refreshToken: "refresh-beta",
            idToken: "id-beta",
            planType: "free"
        )
        service.updateState(
            accounts: [primary, secondary],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        let request = try XCTUnwrap(
            service.parseRequestForTesting(from: self.makeWebSocketUpgradeRequest(stickyKey: "ws-protocol-no-sticky-binding"))
        )

        var attemptedAccountIDs: [String] = []
        do {
            _ = try await service.establishResponsesWebSocketProbeForTesting(request: request) {
                account, _, _ in
                attemptedAccountIDs.append(account.accountId)
                throw OpenAIAccountGatewayUpstreamFailure.protocolViolation(URLError(.cannotParseResponse))
            }
            XCTFail("expected websocket protocol failure")
        } catch let failure as OpenAIAccountGatewayUpstreamFailure {
            XCTAssertEqual(failure.failoverDisposition, .doNotFailover)
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        XCTAssertEqual(attemptedAccountIDs, ["acct-alpha"])
        XCTAssertNil(service.currentRoutedAccountIDForTesting())
    }

    func testResponsesWebSocketTransportFailureRecoversOnceInStickyContext() async throws {
        let routeJournalStore = OpenAIAggregateRouteJournalStore(
            fileURL: CodexPaths.openAIGatewayRouteJournalURL
        )
        let service = self.makeService(routeJournalStore: routeJournalStore)
        let primary = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "plus"
        )
        let secondary = self.makeGatewayAccount(
            email: "beta@example.com",
            accountId: "acct-beta",
            openAIAccountId: "openai-beta",
            accessToken: "token-beta",
            refreshToken: "refresh-beta",
            idToken: "id-beta",
            planType: "free"
        )
        service.updateState(
            accounts: [primary, secondary],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        let request = try XCTUnwrap(
            service.parseRequestForTesting(from: self.makeWebSocketUpgradeRequest(stickyKey: "ws-transport-sticky-context"))
        )

        let seeded = service.webSocketUpgradeProbeForTesting(request: request)
        XCTAssertEqual(seeded.statusCode, 101)
        XCTAssertEqual(routeJournalStore.routeHistory().map(\.accountID), ["acct-alpha"])
        XCTAssertEqual(service.currentRoutedAccountIDForTesting(), "acct-alpha")

        var attemptedAccountIDs: [String] = []
        let selection = try await service.establishResponsesWebSocketProbeForTesting(
            request: request,
            bindOnSuccess: true
        ) { account, _, _ in
            attemptedAccountIDs.append(account.accountId)
            if account.accountId == "acct-alpha" {
                throw OpenAIAccountGatewayUpstreamFailure.transport(URLError(.networkConnectionLost))
            }
            return nil
        }

        XCTAssertEqual(selection.accountID, "acct-beta")
        XCTAssertEqual(attemptedAccountIDs, ["acct-alpha", "acct-beta"])
        XCTAssertEqual(service.currentRoutedAccountIDForTesting(), "acct-beta")
        XCTAssertEqual(routeJournalStore.routeHistory().map(\.accountID), ["acct-alpha", "acct-beta"])
    }

    func testResponsesWebSocketProtocolFailureRecoversOnceInStickyContext() async throws {
        let routeJournalStore = OpenAIAggregateRouteJournalStore(
            fileURL: CodexPaths.openAIGatewayRouteJournalURL
        )
        let service = self.makeService(routeJournalStore: routeJournalStore)
        let primary = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "plus"
        )
        let secondary = self.makeGatewayAccount(
            email: "beta@example.com",
            accountId: "acct-beta",
            openAIAccountId: "openai-beta",
            accessToken: "token-beta",
            refreshToken: "refresh-beta",
            idToken: "id-beta",
            planType: "free"
        )
        service.updateState(
            accounts: [primary, secondary],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        let request = try XCTUnwrap(
            service.parseRequestForTesting(from: self.makeWebSocketUpgradeRequest(stickyKey: "ws-protocol-sticky-context"))
        )

        let seeded = service.webSocketUpgradeProbeForTesting(request: request)
        XCTAssertEqual(seeded.statusCode, 101)
        XCTAssertEqual(routeJournalStore.routeHistory().count, 1)
        XCTAssertEqual(service.currentRoutedAccountIDForTesting(), "acct-alpha")

        var attemptedAccountIDs: [String] = []
        let selection = try await service.establishResponsesWebSocketProbeForTesting(
            request: request,
            bindOnSuccess: true
        ) { account, _, _ in
            attemptedAccountIDs.append(account.accountId)
            if account.accountId == "acct-alpha" {
                throw OpenAIAccountGatewayUpstreamFailure.protocolViolation(URLError(.cannotParseResponse))
            }
            return nil
        }

        XCTAssertEqual(selection.accountID, "acct-beta")
        XCTAssertEqual(attemptedAccountIDs, ["acct-alpha", "acct-beta"])
        XCTAssertEqual(service.currentRoutedAccountIDForTesting(), "acct-beta")
        XCTAssertEqual(routeJournalStore.routeHistory().map(\.accountID), ["acct-alpha", "acct-beta"])
    }

    func testResponsesWebSocketStickyContextRecoveryIsBoundedToOneAlternateCandidate() async throws {
        let routeJournalStore = OpenAIAggregateRouteJournalStore(
            fileURL: CodexPaths.openAIGatewayRouteJournalURL
        )
        let service = self.makeService(routeJournalStore: routeJournalStore)
        let primary = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "plus",
            primaryUsedPercent: 5,
            secondaryUsedPercent: 5
        )
        let secondary = self.makeGatewayAccount(
            email: "beta@example.com",
            accountId: "acct-beta",
            openAIAccountId: "openai-beta",
            accessToken: "token-beta",
            refreshToken: "refresh-beta",
            idToken: "id-beta",
            planType: "free",
            primaryUsedPercent: 80,
            secondaryUsedPercent: 80
        )
        let tertiary = self.makeGatewayAccount(
            email: "gamma@example.com",
            accountId: "acct-gamma",
            openAIAccountId: "openai-gamma",
            accessToken: "token-gamma",
            refreshToken: "refresh-gamma",
            idToken: "id-gamma",
            planType: "free",
            primaryUsedPercent: 90,
            secondaryUsedPercent: 90
        )
        service.updateState(
            accounts: [primary, secondary, tertiary],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        let request = try XCTUnwrap(
            service.parseRequestForTesting(from: self.makeWebSocketUpgradeRequest(stickyKey: "ws-bounded-sticky-context"))
        )

        let seeded = service.webSocketUpgradeProbeForTesting(request: request)
        XCTAssertEqual(seeded.statusCode, 101)
        XCTAssertEqual(routeJournalStore.routeHistory().map(\.accountID), ["acct-alpha"])

        var attemptedAccountIDs: [String] = []
        do {
            _ = try await service.establishResponsesWebSocketProbeForTesting(request: request) {
                account, _, _ in
                attemptedAccountIDs.append(account.accountId)
                throw OpenAIAccountGatewayUpstreamFailure.transport(URLError(.timedOut))
            }
            XCTFail("expected bounded websocket transport failure")
        } catch let failure as OpenAIAccountGatewayUpstreamFailure {
            XCTAssertEqual(failure.failoverDisposition, .doNotFailover)
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        XCTAssertEqual(attemptedAccountIDs, ["acct-alpha", "acct-beta"])
        XCTAssertEqual(service.currentRoutedAccountIDForTesting(), "acct-alpha")
        XCTAssertEqual(routeJournalStore.routeHistory().map(\.accountID), ["acct-alpha"])
    }

    func testResponsesWebSocketStickyContextRecoveryStopsAfterAlternateCandidateAccountStatusFailure() async throws {
        let routeJournalStore = OpenAIAggregateRouteJournalStore(
            fileURL: CodexPaths.openAIGatewayRouteJournalURL
        )
        let service = self.makeService(routeJournalStore: routeJournalStore)
        let primary = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "plus",
            primaryUsedPercent: 5,
            secondaryUsedPercent: 5
        )
        let secondary = self.makeGatewayAccount(
            email: "beta@example.com",
            accountId: "acct-beta",
            openAIAccountId: "openai-beta",
            accessToken: "token-beta",
            refreshToken: "refresh-beta",
            idToken: "id-beta",
            planType: "free",
            primaryUsedPercent: 80,
            secondaryUsedPercent: 80
        )
        let tertiary = self.makeGatewayAccount(
            email: "gamma@example.com",
            accountId: "acct-gamma",
            openAIAccountId: "openai-gamma",
            accessToken: "token-gamma",
            refreshToken: "refresh-gamma",
            idToken: "id-gamma",
            planType: "free",
            primaryUsedPercent: 90,
            secondaryUsedPercent: 90
        )
        service.updateState(
            accounts: [primary, secondary, tertiary],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        let request = try XCTUnwrap(
            service.parseRequestForTesting(from: self.makeWebSocketUpgradeRequest(stickyKey: "ws-bounded-sticky-context-account-status"))
        )

        let seeded = service.webSocketUpgradeProbeForTesting(request: request)
        XCTAssertEqual(seeded.statusCode, 101)
        XCTAssertEqual(routeJournalStore.routeHistory().map(\.accountID), ["acct-alpha"])

        var attemptedAccountIDs: [String] = []
        do {
            _ = try await service.establishResponsesWebSocketProbeForTesting(request: request) {
                account, _, _ in
                attemptedAccountIDs.append(account.accountId)
                if account.accountId == "acct-alpha" {
                    throw OpenAIAccountGatewayUpstreamFailure.transport(URLError(.timedOut))
                }
                throw OpenAIAccountGatewayUpstreamFailure.accountStatus(429)
            }
            XCTFail("expected bounded websocket sticky-context failure")
        } catch let failure as OpenAIAccountGatewayUpstreamFailure {
            if case .accountStatus(let statusCode) = failure {
                XCTAssertEqual(statusCode, 429)
            } else {
                XCTFail("expected account status failure, got \(failure)")
            }
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        XCTAssertEqual(attemptedAccountIDs, ["acct-alpha", "acct-beta"])
        XCTAssertEqual(service.currentRoutedAccountIDForTesting(), "acct-alpha")
        XCTAssertEqual(routeJournalStore.routeHistory().map(\.accountID), ["acct-alpha"])
    }

    func testResponsesWebSocketAccountStatusesStillFailOver() async throws {
        for statusCode in [401, 403, 429] {
            let service = self.makeService()
            let primary = self.makeGatewayAccount(
                email: "alpha@example.com",
                accountId: "acct-alpha",
                openAIAccountId: "openai-alpha",
                accessToken: "token-alpha",
                refreshToken: "refresh-alpha",
                idToken: "id-alpha",
                planType: "plus"
            )
            let secondary = self.makeGatewayAccount(
                email: "beta@example.com",
                accountId: "acct-beta",
                openAIAccountId: "openai-beta",
                accessToken: "token-beta",
                refreshToken: "refresh-beta",
                idToken: "id-beta",
                planType: "free"
            )
            service.updateState(
                accounts: [primary, secondary],
                quotaSortSettings: .init(),
                accountUsageMode: .aggregateGateway
            )

            let request = try XCTUnwrap(
                service.parseRequestForTesting(
                    from: self.makeWebSocketUpgradeRequest(stickyKey: "ws-account-\(statusCode)")
                )
            )

            var attemptedAccountIDs: [String] = []
            let selection = try await service.establishResponsesWebSocketProbeForTesting(request: request) {
                account,
                _,
                _ in
                attemptedAccountIDs.append(account.accountId)
                if account.accountId == "acct-alpha" {
                    throw OpenAIAccountGatewayUpstreamFailure.accountStatus(statusCode)
                }
                return nil
            }

            XCTAssertEqual(selection.accountID, "acct-beta", "status \(statusCode) should fail over")
            XCTAssertEqual(
                attemptedAccountIDs,
                ["acct-alpha", "acct-beta"],
                "status \(statusCode) should try the next account"
            )
        }
    }

    func testResponsesWebSocketRetainsExisting5xxFailoverSemantics() async throws {
        let service = self.makeService()
        let primary = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "plus"
        )
        let secondary = self.makeGatewayAccount(
            email: "beta@example.com",
            accountId: "acct-beta",
            openAIAccountId: "openai-beta",
            accessToken: "token-beta",
            refreshToken: "refresh-beta",
            idToken: "id-beta",
            planType: "free"
        )
        service.updateState(
            accounts: [primary, secondary],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        let request = try XCTUnwrap(
            service.parseRequestForTesting(from: self.makeWebSocketUpgradeRequest(stickyKey: "ws-5xx"))
        )

        var attemptedAccountIDs: [String] = []
        let selection = try await service.establishResponsesWebSocketProbeForTesting(request: request) {
            account,
            _,
            _ in
            attemptedAccountIDs.append(account.accountId)
            if account.accountId == "acct-alpha" {
                throw OpenAIAccountGatewayUpstreamFailure.upstreamStatus(502)
            }
            return nil
        }

        XCTAssertEqual(selection.accountID, "acct-beta")
        XCTAssertEqual(attemptedAccountIDs, ["acct-alpha", "acct-beta"])
    }

    func testResponsesPOSTPrefersEarlierResetWhenWeightedQuotaTies() async throws {
        let service = self.makeService()

        let laterResetPlus = TokenAccount(
            email: "plus@example.com",
            accountId: "acct-plus",
            openAIAccountId: "openai-plus",
            accessToken: "token-plus",
            refreshToken: "refresh-plus",
            idToken: "id-plus",
            planType: "plus",
            primaryUsedPercent: 90,
            secondaryUsedPercent: 90,
            primaryResetAt: Date(timeIntervalSinceNow: 2 * 60 * 60),
            secondaryResetAt: Date(timeIntervalSinceNow: 7 * 24 * 60 * 60)
        )
        let earlierResetFree = TokenAccount(
            email: "free@example.com",
            accountId: "acct-free",
            openAIAccountId: "openai-free",
            accessToken: "token-free",
            refreshToken: "refresh-free",
            idToken: "id-free",
            planType: "free",
            primaryUsedPercent: 0,
            secondaryUsedPercent: 0,
            primaryResetAt: Date(timeIntervalSinceNow: 60 * 60),
            secondaryResetAt: Date(timeIntervalSinceNow: 6 * 24 * 60 * 60)
        )

        service.updateState(
            accounts: [laterResetPlus, earlierResetFree],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        let observedQueue = DispatchQueue(label: "OpenAIAccountGatewayServiceTests.tieBreakObserved")
        var forwardedAuthorizations: [String] = []
        var forwardedAccountIDs: [String] = []

        MockURLProtocol.handler = { request in
            observedQueue.sync {
                forwardedAuthorizations.append(request.value(forHTTPHeaderField: "authorization") ?? "")
                forwardedAccountIDs.append(request.value(forHTTPHeaderField: "chatgpt-account-id") ?? "")
            }

            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (response, Data("data: ok\n\n".utf8))
        }

        let response = try await self.postToGateway(
            service: service,
            stickyKey: "session-reset-tie",
            body: """
            {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"hello"}]}]}
            """
        )

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.body, "data: ok\n\n")
        XCTAssertEqual(
            observedQueue.sync { forwardedAuthorizations },
            ["Bearer token-free"]
        )
        XCTAssertEqual(
            observedQueue.sync { forwardedAccountIDs },
            ["openai-free"]
        )
        XCTAssertEqual(service.currentRoutedAccountIDForTesting(), "acct-free")
    }

    func testResponsesPOSTUsesProWeightInsteadOfFreeFallback() async throws {
        let service = self.makeService()

        let free = self.makeGatewayAccount(
            email: "free@example.com",
            accountId: "acct-free",
            openAIAccountId: "openai-free",
            accessToken: "token-free",
            refreshToken: "refresh-free",
            idToken: "id-free",
            planType: "free",
            primaryUsedPercent: 0,
            secondaryUsedPercent: 0
        )
        let pro = self.makeGatewayAccount(
            email: "pro@example.com",
            accountId: "acct-pro",
            openAIAccountId: "openai-pro",
            accessToken: "token-pro",
            refreshToken: "refresh-pro",
            idToken: "id-pro",
            planType: "pro",
            primaryUsedPercent: 92,
            secondaryUsedPercent: 92
        )

        service.updateState(
            accounts: [free, pro],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        let observedQueue = DispatchQueue(label: "OpenAIAccountGatewayServiceTests.proObserved")
        var forwardedAuthorizations: [String] = []
        var forwardedAccountIDs: [String] = []

        MockURLProtocol.handler = { request in
            observedQueue.sync {
                forwardedAuthorizations.append(request.value(forHTTPHeaderField: "authorization") ?? "")
                forwardedAccountIDs.append(request.value(forHTTPHeaderField: "chatgpt-account-id") ?? "")
            }

            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (response, Data("data: ok\n\n".utf8))
        }

        let response = try await self.postToGateway(
            service: service,
            stickyKey: "session-pro-default",
            body: """
            {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"hello"}]}]}
            """
        )

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(
            observedQueue.sync { forwardedAuthorizations },
            ["Bearer token-pro"]
        )
        XCTAssertEqual(
            observedQueue.sync { forwardedAccountIDs },
            ["openai-pro"]
        )
        XCTAssertEqual(service.currentRoutedAccountIDForTesting(), "acct-pro")
    }

    func testResponsesPOSTClampsCustomProRatioToMinimumWhenRankingCandidates() async throws {
        let service = self.makeService()

        let free = self.makeGatewayAccount(
            email: "free@example.com",
            accountId: "acct-free",
            openAIAccountId: "openai-free",
            accessToken: "token-free",
            refreshToken: "refresh-free",
            idToken: "id-free",
            planType: "free",
            primaryUsedPercent: 0,
            secondaryUsedPercent: 0
        )
        let pro = self.makeGatewayAccount(
            email: "pro@example.com",
            accountId: "acct-pro",
            openAIAccountId: "openai-pro",
            accessToken: "token-pro",
            refreshToken: "refresh-pro",
            idToken: "id-pro",
            planType: "pro",
            primaryUsedPercent: 79,
            secondaryUsedPercent: 79
        )

        service.updateState(
            accounts: [free, pro],
            quotaSortSettings: .init(
                plusRelativeWeight: 1,
                proRelativeToPlusMultiplier: 1.0,
                teamRelativeToPlusMultiplier: 2
            ),
            accountUsageMode: .aggregateGateway
        )

        let observedQueue = DispatchQueue(label: "OpenAIAccountGatewayServiceTests.proCustomObserved")
        var forwardedAuthorizations: [String] = []
        var forwardedAccountIDs: [String] = []

        MockURLProtocol.handler = { request in
            observedQueue.sync {
                forwardedAuthorizations.append(request.value(forHTTPHeaderField: "authorization") ?? "")
                forwardedAccountIDs.append(request.value(forHTTPHeaderField: "chatgpt-account-id") ?? "")
            }

            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (response, Data("data: ok\n\n".utf8))
        }

        let response = try await self.postToGateway(
            service: service,
            stickyKey: "session-pro-custom",
            body: """
            {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"hello"}]}]}
            """
        )

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(
            observedQueue.sync { forwardedAuthorizations },
            ["Bearer token-pro"]
        )
        XCTAssertEqual(
            observedQueue.sync { forwardedAccountIDs },
            ["openai-pro"]
        )
        XCTAssertEqual(service.currentRoutedAccountIDForTesting(), "acct-pro")
    }

    func testResponsesPOSTFailoverRebindsStickySessionAndRewritesHeaders() async throws {
        let service = self.makeService()

        let primary = TokenAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "plus",
            primaryUsedPercent: 10,
            secondaryUsedPercent: 10
        )
        let secondary = TokenAccount(
            email: "beta@example.com",
            accountId: "acct-beta",
            openAIAccountId: "openai-beta",
            accessToken: "token-beta",
            refreshToken: "refresh-beta",
            idToken: "id-beta",
            planType: "free",
            primaryUsedPercent: 10,
            secondaryUsedPercent: 10
        )

        service.updateState(
            accounts: [primary, secondary],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        let observedQueue = DispatchQueue(label: "OpenAIAccountGatewayServiceTests.observed")
        var forwardedURLs: [String] = []
        var forwardedAuthorizations: [String] = []
        var forwardedAccountIDs: [String] = []
        var forwardedOriginators: [String] = []
        var forwardedBodies: [[String: Any]] = []

        MockURLProtocol.handler = { request in
            let url = request.url?.absoluteString ?? ""
            let authorization = request.value(forHTTPHeaderField: "authorization") ?? ""
            let accountID = request.value(forHTTPHeaderField: "chatgpt-account-id") ?? ""
            let originator = request.value(forHTTPHeaderField: "originator") ?? ""
            let bodyData =
                request.httpBody ??
                (URLProtocol.property(
                    forKey: OpenAIAccountGatewayService.mockRequestBodyPropertyKey,
                    in: request
                ) as? Data) ??
                Data()
            let body =
                (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ??
                [:]

            observedQueue.sync {
                forwardedURLs.append(url)
                forwardedAuthorizations.append(authorization)
                forwardedAccountIDs.append(accountID)
                forwardedOriginators.append(originator)
                forwardedBodies.append(body)
            }

            let statusCode: Int
            let payload: String
            switch authorization {
            case "Bearer token-alpha":
                statusCode = 429
                payload = "retry alpha"
            case "Bearer token-beta":
                statusCode = 200
                payload = "data: ok\n\n"
            default:
                statusCode = 500
                payload = "unexpected"
            }

            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (response, Data(payload.utf8))
        }

        let firstResponse = try await self.postToGateway(
            service: service,
            stickyKey: "session-1",
            body: """
            {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"hello"}]}],"service_tier":"priority","max_output_tokens":128,"temperature":0.7,"top_p":0.9,"stream":false}
            """, turnID: "same-task"
        )
        let secondResponse = try await self.postToGateway(
            service: service,
            stickyKey: "session-1",
            body: """
            {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"again"}]}],"service_tier":"priority","max_output_tokens":64,"temperature":0.2,"top_p":0.5}
            """, turnID: "same-task"
        )

        XCTAssertEqual(firstResponse.statusCode, 200)
        XCTAssertEqual(firstResponse.body, "data: ok\n\n")
        XCTAssertEqual(secondResponse.statusCode, 200)
        XCTAssertEqual(secondResponse.body, "data: ok\n\n")

        let observed = observedQueue.sync {
            (
                forwardedURLs,
                forwardedAuthorizations,
                forwardedAccountIDs,
                forwardedOriginators,
                forwardedBodies
            )
        }

        XCTAssertEqual(
            observed.0,
            [
                "https://example.invalid/v1/responses",
                "https://example.invalid/v1/responses",
                "https://example.invalid/v1/responses",
            ]
        )
        XCTAssertEqual(
            observed.1,
            ["Bearer token-alpha", "Bearer token-beta", "Bearer token-beta"]
        )
        XCTAssertEqual(
            observed.2,
            ["openai-alpha", "openai-beta", "openai-beta"]
        )
        XCTAssertEqual(
            observed.3,
            ["codexbar", "codexbar", "codexbar"]
        )
        XCTAssertEqual(service.currentRoutedAccountIDForTesting(), "acct-beta")

        self.assertNormalizedBody(observed.4[0], expectedText: "hello", expectedServiceTier: "priority")
        self.assertNormalizedBody(observed.4[1], expectedText: "hello", expectedServiceTier: "priority")
        self.assertNormalizedBody(observed.4[2], expectedText: "again", expectedServiceTier: "priority")
    }

    @MainActor
    func testConnectionNoticeRecheckAndLateFailure() async throws {
        let service = makeService()
        service.updateState(accounts: [routingTestAccount("a")], quotaSortSettings: .init(), accountUsageMode: .aggregateGateway)
        let earlier = ParsedGatewayRequest(method: "POST", path: "/v1/responses", headers: [:], body: Data("{}".utf8))
        MockURLProtocol.handler = { _ in throw URLError(.networkConnectionLost) }
        _ = try await postToGateway(service: service, stickyKey: "lost", body: "{}")
        let alert = service.trafficSnapshot()
        XCTAssertEqual(alert.issue, .network)
        XCTAssertNotNil(alert.issueTime)
        let time = try XCTUnwrap(alert.issueTime)
        for (elapsed, expected) in [(-1, "刚刚"), (0, "刚刚"), (5, "5 秒前"), (15, "15 秒前"),
                                    (60, "1 分钟前"), (65, "1 分 5 秒前")] {
            XCTAssertEqual(MenuBarView.timedNotice("上次连接失败 · 502", at: time,
                now: time.addingTimeInterval(Double(elapsed)), chinese: true), "上次连接失败 · 502 · " + expected)
        }
        await service.recheckConnectionIssue()
        XCTAssertEqual(service.trafficSnapshot().issueTime, alert.issueTime)
        MockURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertNil(request.httpBody)
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(request.value(forHTTPHeaderField: "chatgpt-account-id"))
            return (HTTPURLResponse(url: request.url!, statusCode: 405, httpVersion: nil, headerFields: nil)!, Data())
        }
        await service.recheckConnectionIssue()
        XCTAssertNil(service.trafficSnapshot().issue)
        XCTAssertNil(service.trafficSnapshot().issueTime)
        MockURLProtocol.handler = { _ in XCTFail("没有告警时不应探测"); throw URLError(.cancelled) }
        await service.recheckConnectionIssue()
        MockURLProtocol.handler = { _ in throw URLError(.secureConnectionFailed) }
        _ = try await postToGateway(service: service, stickyKey: "tls", body: "{}")
        XCTAssertEqual(service.trafficSnapshot().issue, .tls)
        MockURLProtocol.handler = { request in
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
        }
        _ = try await postToGateway(service: service, stickyKey: "ok", body: "{}")
        XCTAssertNil(service.trafficSnapshot().issue)
        MockURLProtocol.handler = { _ in throw URLError(.timedOut) }
        _ = try await service.postResponsesProbeForTesting(request: earlier)
        XCTAssertNil(service.trafficSnapshot().issue)
    }

    func testTLSFailureIsDistinctFromExhaustion() async throws {
        let service = makeService()
        service.updateState(accounts: [routingTestAccount("a")], quotaSortSettings: .init(), accountUsageMode: .aggregateGateway)
        MockURLProtocol.handler = { _ in throw URLError(.secureConnectionFailed) }
        let response = try await postToGateway(service: service, stickyKey: "tls", body: #"{"input":"test"}"#)
        XCTAssertEqual(response.statusCode, 502)
        XCTAssertTrue(response.body.contains("upstream_tls_error"))
        XCTAssertEqual(service.trafficSnapshot().issue, .tls)
        XCTAssertTrue(service.trafficSnapshot().exhausted.isEmpty)
    }

    func testResponsesPOSTTransportFailureDoesNotFailoverAcrossAccounts() async throws {
        let service = self.makeService()
        let primary = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "plus"
        )
        let secondary = self.makeGatewayAccount(
            email: "beta@example.com",
            accountId: "acct-beta",
            openAIAccountId: "openai-beta",
            accessToken: "token-beta",
            refreshToken: "refresh-beta",
            idToken: "id-beta",
            planType: "free"
        )
        service.updateState(
            accounts: [primary, secondary],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        let observedQueue = DispatchQueue(label: "OpenAIAccountGatewayServiceTests.transportObserved")
        var forwardedAuthorizations: [String] = []

        MockURLProtocol.handler = { request in
            let authorization = request.value(forHTTPHeaderField: "authorization") ?? ""
            observedQueue.sync {
                forwardedAuthorizations.append(authorization)
            }

            switch authorization {
            case "Bearer token-alpha":
                throw URLError(.timedOut)
            case "Bearer token-beta":
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "text/event-stream"]
                )!
                return (response, Data("data: unexpected beta\n\n".utf8))
            default:
                throw URLError(.badServerResponse)
            }
        }

        let response = try await self.postToGateway(
            service: service,
            stickyKey: "post-transport-failure",
            body: """
            {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"hello"}]}]}
            """
        )

        XCTAssertEqual(response.statusCode, 502)
        XCTAssertEqual(
            observedQueue.sync { forwardedAuthorizations },
            ["Bearer token-alpha"]
        )
        XCTAssertNil(service.currentRoutedAccountIDForTesting())
    }

    func testResponsesPOSTTransportFailureRecoversOnceInStickyContext() async throws {
        let routeJournalStore = OpenAIAggregateRouteJournalStore(
            fileURL: CodexPaths.openAIGatewayRouteJournalURL
        )
        let service = self.makeService(routeJournalStore: routeJournalStore)
        let primary = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "plus"
        )
        let secondary = self.makeGatewayAccount(
            email: "beta@example.com",
            accountId: "acct-beta",
            openAIAccountId: "openai-beta",
            accessToken: "token-beta",
            refreshToken: "refresh-beta",
            idToken: "id-beta",
            planType: "free"
        )
        service.updateState(
            accounts: [primary, secondary],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        MockURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (response, Data("data: ok\n\n".utf8))
        }

        let seeded = try await self.postToGateway(
            service: service,
            stickyKey: "post-transport-sticky",
            body: """
            {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"seed"}]}]}
            """
        )
        XCTAssertEqual(seeded.statusCode, 200)
        XCTAssertEqual(service.currentRoutedAccountIDForTesting(), "acct-alpha")
        XCTAssertEqual(routeJournalStore.routeHistory().count, 1)

        let observedQueue = DispatchQueue(label: "OpenAIAccountGatewayServiceTests.transportStickyObserved")
        var secondAttemptAuthorizations: [String] = []
        MockURLProtocol.handler = { request in
            let authorization = request.value(forHTTPHeaderField: "authorization") ?? ""
            observedQueue.sync {
                secondAttemptAuthorizations.append(authorization)
            }

            switch authorization {
            case "Bearer token-alpha":
                throw URLError(.networkConnectionLost)
            case "Bearer token-beta":
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "text/event-stream"]
                )!
                return (response, Data("data: recovered beta\n\n".utf8))
            default:
                throw URLError(.badServerResponse)
            }
        }

        let response = try await self.postToGateway(
            service: service,
            stickyKey: "post-transport-sticky",
            body: """
            {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"retry"}]}]}
            """
        )

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.body, "data: recovered beta\n\n")
        XCTAssertEqual(
            observedQueue.sync { secondAttemptAuthorizations },
            ["Bearer token-alpha", "Bearer token-beta"]
        )
        XCTAssertEqual(service.currentRoutedAccountIDForTesting(), "acct-beta")
        XCTAssertEqual(routeJournalStore.routeHistory().map(\.accountID), ["acct-alpha", "acct-beta"])
    }

    func testResponsesPOSTProtocolFailureRecoversOnceInStickyContext() async throws {
        let routeJournalStore = OpenAIAggregateRouteJournalStore(
            fileURL: CodexPaths.openAIGatewayRouteJournalURL
        )
        let service = self.makeService(routeJournalStore: routeJournalStore)
        let primary = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "plus"
        )
        let secondary = self.makeGatewayAccount(
            email: "beta@example.com",
            accountId: "acct-beta",
            openAIAccountId: "openai-beta",
            accessToken: "token-beta",
            refreshToken: "refresh-beta",
            idToken: "id-beta",
            planType: "free"
        )
        service.updateState(
            accounts: [primary, secondary],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        MockURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (response, Data("data: ok\n\n".utf8))
        }

        let seeded = try await self.postToGateway(
            service: service,
            stickyKey: "post-protocol-sticky",
            body: """
            {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"seed"}]}]}
            """
        )
        XCTAssertEqual(seeded.statusCode, 200)
        XCTAssertEqual(service.currentRoutedAccountIDForTesting(), "acct-alpha")
        XCTAssertEqual(routeJournalStore.routeHistory().count, 1)

        let observedQueue = DispatchQueue(label: "OpenAIAccountGatewayServiceTests.protocolStickyObserved")
        var secondAttemptAuthorizations: [String] = []
        MockURLProtocol.handler = { request in
            let authorization = request.value(forHTTPHeaderField: "authorization") ?? ""
            observedQueue.sync {
                secondAttemptAuthorizations.append(authorization)
            }

            switch authorization {
            case "Bearer token-alpha":
                throw URLError(.badServerResponse)
            case "Bearer token-beta":
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "text/event-stream"]
                )!
                return (response, Data("data: recovered beta protocol\n\n".utf8))
            default:
                throw URLError(.cannotParseResponse)
            }
        }

        let response = try await self.postToGateway(
            service: service,
            stickyKey: "post-protocol-sticky",
            body: """
            {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"retry"}]}]}
            """
        )

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.body, "data: recovered beta protocol\n\n")
        XCTAssertEqual(
            observedQueue.sync { secondAttemptAuthorizations },
            ["Bearer token-alpha", "Bearer token-beta"]
        )
        XCTAssertEqual(service.currentRoutedAccountIDForTesting(), "acct-beta")
        XCTAssertEqual(routeJournalStore.routeHistory().map(\.accountID), ["acct-alpha", "acct-beta"])
    }

    func testResponsesPOSTStickyContextRecoveryIsBoundedToOneAlternateCandidate() async throws {
        let routeJournalStore = OpenAIAggregateRouteJournalStore(
            fileURL: CodexPaths.openAIGatewayRouteJournalURL
        )
        let service = self.makeService(routeJournalStore: routeJournalStore)
        let primary = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "plus",
            primaryUsedPercent: 5,
            secondaryUsedPercent: 5
        )
        let secondary = self.makeGatewayAccount(
            email: "beta@example.com",
            accountId: "acct-beta",
            openAIAccountId: "openai-beta",
            accessToken: "token-beta",
            refreshToken: "refresh-beta",
            idToken: "id-beta",
            planType: "free",
            primaryUsedPercent: 80,
            secondaryUsedPercent: 80
        )
        let tertiary = self.makeGatewayAccount(
            email: "gamma@example.com",
            accountId: "acct-gamma",
            openAIAccountId: "openai-gamma",
            accessToken: "token-gamma",
            refreshToken: "refresh-gamma",
            idToken: "id-gamma",
            planType: "free",
            primaryUsedPercent: 90,
            secondaryUsedPercent: 90
        )
        service.updateState(
            accounts: [primary, secondary, tertiary],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        MockURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (response, Data("data: ok\n\n".utf8))
        }

        let seeded = try await self.postToGateway(
            service: service,
            stickyKey: "post-bounded-sticky",
            body: """
            {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"seed"}]}]}
            """
        )
        XCTAssertEqual(seeded.statusCode, 200)
        XCTAssertEqual(routeJournalStore.routeHistory().map(\.accountID), ["acct-alpha"])

        let observedQueue = DispatchQueue(label: "OpenAIAccountGatewayServiceTests.boundedStickyObserved")
        var attemptedAuthorizations: [String] = []
        MockURLProtocol.handler = { request in
            let authorization = request.value(forHTTPHeaderField: "authorization") ?? ""
            observedQueue.sync {
                attemptedAuthorizations.append(authorization)
            }
            throw URLError(.timedOut)
        }

        let response = try await self.postToGateway(
            service: service,
            stickyKey: "post-bounded-sticky",
            body: """
            {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"retry"}]}]}
            """
        )

        XCTAssertEqual(response.statusCode, 502)
        XCTAssertEqual(
            observedQueue.sync { attemptedAuthorizations },
            ["Bearer token-alpha", "Bearer token-beta"]
        )
        XCTAssertEqual(service.currentRoutedAccountIDForTesting(), "acct-alpha")
        XCTAssertEqual(routeJournalStore.routeHistory().map(\.accountID), ["acct-alpha"])
    }

    func testResponsesPOSTStickyContextRecoveryStopsAfterAlternateCandidateAccountStatusFailure() async throws {
        let routeJournalStore = OpenAIAggregateRouteJournalStore(
            fileURL: CodexPaths.openAIGatewayRouteJournalURL
        )
        let service = self.makeService(routeJournalStore: routeJournalStore)
        let primary = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "plus",
            primaryUsedPercent: 5,
            secondaryUsedPercent: 5
        )
        let secondary = self.makeGatewayAccount(
            email: "beta@example.com",
            accountId: "acct-beta",
            openAIAccountId: "openai-beta",
            accessToken: "token-beta",
            refreshToken: "refresh-beta",
            idToken: "id-beta",
            planType: "free",
            primaryUsedPercent: 80,
            secondaryUsedPercent: 80
        )
        let tertiary = self.makeGatewayAccount(
            email: "gamma@example.com",
            accountId: "acct-gamma",
            openAIAccountId: "openai-gamma",
            accessToken: "token-gamma",
            refreshToken: "refresh-gamma",
            idToken: "id-gamma",
            planType: "free",
            primaryUsedPercent: 90,
            secondaryUsedPercent: 90
        )
        service.updateState(
            accounts: [primary, secondary, tertiary],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        MockURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (response, Data("data: ok\n\n".utf8))
        }

        let seeded = try await self.postToGateway(
            service: service,
            stickyKey: "post-sticky-account-status",
            body: """
            {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"seed"}]}]}
            """
        )
        XCTAssertEqual(seeded.statusCode, 200)
        XCTAssertEqual(routeJournalStore.routeHistory().map(\.accountID), ["acct-alpha"])

        let observedQueue = DispatchQueue(label: "OpenAIAccountGatewayServiceTests.stickyAccountStatusObserved")
        var attemptedAuthorizations: [String] = []
        MockURLProtocol.handler = { request in
            let authorization = request.value(forHTTPHeaderField: "authorization") ?? ""
            observedQueue.sync {
                attemptedAuthorizations.append(authorization)
            }

            let statusCode: Int
            let payload: String
            switch authorization {
            case "Bearer token-alpha":
                throw URLError(.networkConnectionLost)
            case "Bearer token-beta":
                statusCode = 429
                payload = "retry beta"
            default:
                statusCode = 200
                payload = "unexpected gamma"
            }

            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/plain"]
            )!
            return (response, Data(payload.utf8))
        }

        let response = try await self.postToGateway(
            service: service,
            stickyKey: "post-sticky-account-status",
            body: """
            {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"retry"}]}]}
            """
        )

        XCTAssertEqual(response.statusCode, 429)
        XCTAssertEqual(response.body, "retry beta")
        XCTAssertEqual(
            observedQueue.sync { attemptedAuthorizations },
            ["Bearer token-alpha", "Bearer token-beta"]
        )
        XCTAssertEqual(service.currentRoutedAccountIDForTesting(), "acct-alpha")
        XCTAssertEqual(routeJournalStore.routeHistory().map(\.accountID), ["acct-alpha"])
    }

    func testResponsesCompactPOSTStickyTransportFailureUsesSharedRecoveryLogic() async throws {
        let routeJournalStore = OpenAIAggregateRouteJournalStore(
            fileURL: CodexPaths.openAIGatewayRouteJournalURL
        )
        let service = self.makeService(routeJournalStore: routeJournalStore)
        let primary = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "plus"
        )
        let secondary = self.makeGatewayAccount(
            email: "beta@example.com",
            accountId: "acct-beta",
            openAIAccountId: "openai-beta",
            accessToken: "token-beta",
            refreshToken: "refresh-beta",
            idToken: "id-beta",
            planType: "free"
        )
        service.updateState(
            accounts: [primary, secondary],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        MockURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(#"{"ok":"alpha"}"#.utf8))
        }

        let seeded = try await self.postToGateway(
            service: service,
            path: "/v1/responses/compact",
            stickyKey: "compact-transport-sticky",
            body: """
            {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"seed compact"}]}],"service_tier":"priority","store":true}
            """
        )
        XCTAssertEqual(seeded.statusCode, 200)
        XCTAssertEqual(service.currentRoutedAccountIDForTesting(), "acct-alpha")
        XCTAssertEqual(routeJournalStore.routeHistory().map(\.accountID), ["acct-alpha"])

        let observedQueue = DispatchQueue(label: "OpenAIAccountGatewayServiceTests.compactStickyObserved")
        var secondAttemptAuthorizations: [String] = []
        MockURLProtocol.handler = { request in
            let authorization = request.value(forHTTPHeaderField: "authorization") ?? ""
            observedQueue.sync {
                secondAttemptAuthorizations.append(authorization)
            }

            switch authorization {
            case "Bearer token-alpha":
                throw URLError(.networkConnectionLost)
            case "Bearer token-beta":
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (response, Data(#"{"ok":"beta"}"#.utf8))
            default:
                throw URLError(.badServerResponse)
            }
        }

        let response = try await self.postToGateway(
            service: service,
            path: "/v1/responses/compact",
            stickyKey: "compact-transport-sticky",
            body: """
            {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"retry compact"}]}],"service_tier":"priority","store":true}
            """
        )

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.body, #"{"ok":"beta"}"#)
        XCTAssertEqual(
            observedQueue.sync { secondAttemptAuthorizations },
            ["Bearer token-alpha", "Bearer token-beta"]
        )
        XCTAssertEqual(service.currentRoutedAccountIDForTesting(), "acct-beta")
        XCTAssertEqual(routeJournalStore.routeHistory().map(\.accountID), ["acct-alpha", "acct-beta"])
    }

    func testResponsesPOSTProductionPathRecoversFromPreByteDisconnectInStickyContext() async throws {
        let routeJournalStore = OpenAIAggregateRouteJournalStore(
            fileURL: CodexPaths.openAIGatewayRouteJournalURL
        )
        let upstreamServer = try ScriptedLocalHTTPResponseServer { request in
            let authorization = request.headers["authorization"] ?? ""
            let bodyText = String(data: request.body, encoding: .utf8) ?? ""

            switch authorization {
            case "Bearer token-alpha":
                if bodyText.contains("\"seed\"") {
                    return .respond(
                        statusCode: 200,
                        contentType: "text/event-stream",
                        body: Data("data: ok\n\n".utf8)
                    )
                }
                return .closeAfterHeaders(
                    statusCode: 200,
                    contentType: "text/event-stream",
                    declaredContentLength: 12
                )
            case "Bearer token-beta":
                return .respond(
                    statusCode: 200,
                    contentType: "text/event-stream",
                    body: Data("data: recovered prod\n\n".utf8)
                )
            default:
                return .respond(
                    statusCode: 500,
                    contentType: "text/plain",
                    body: Data("unexpected".utf8)
                )
            }
        }
        defer { upstreamServer.stop() }

        let gatewayPort = UInt16(47_000 + (ProcessInfo.processInfo.processIdentifier % 1_000))
        let service = OpenAIAccountGatewayService(
            upstreamTransportConfiguration: self.makeTransportConfiguration(
                requestTimeout: 2,
                resourceTimeout: 2,
                proxyResolutionMode: .loopbackProxySafe,
                snapshot: nil
            ),
            runtimeConfiguration: OpenAIAccountGatewayRuntimeConfiguration(
                host: "127.0.0.1",
                port: gatewayPort,
                upstreamResponsesURL: upstreamServer.url(path: "/v1/responses"),
                upstreamResponsesCompactURL: upstreamServer.url(path: "/v1/responses/compact"),
                upstreamImagesGenerationsURL: upstreamServer.url(path: "/v1/images/generations"),
                upstreamImagesEditsURL: upstreamServer.url(path: "/v1/images/edits")
            ),
            routeJournalStore: routeJournalStore
        )
        defer { service.stop() }

        let primary = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "plus"
        )
        let secondary = self.makeGatewayAccount(
            email: "beta@example.com",
            accountId: "acct-beta",
            openAIAccountId: "openai-beta",
            accessToken: "token-beta",
            refreshToken: "refresh-beta",
            idToken: "id-beta",
            planType: "free"
        )
        service.updateState(
            accounts: [primary, secondary],
            quotaSortSettings: CodexBarOpenAISettings.QuotaSortSettings(),
            accountUsageMode: CodexBarOpenAIAccountUsageMode.aggregateGateway
        )
        service.startIfNeeded()

        let seeded = try await self.postToRunningGateway(
            port: gatewayPort,
            stickyKey: "prod-prebyte-sticky",
            body: """
            {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"seed"}]}]}
            """
        )
        XCTAssertEqual(seeded.statusCode, 200)
        XCTAssertEqual(seeded.body, "data: ok\n\n")
        XCTAssertEqual(service.currentRoutedAccountIDForTesting(), "acct-alpha")

        let response = try await self.postToRunningGateway(
            port: gatewayPort,
            stickyKey: "prod-prebyte-sticky",
            body: """
            {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"retry"}]}]}
            """
        )

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.body, "data: recovered prod\n\n")
        XCTAssertEqual(service.currentRoutedAccountIDForTesting(), "acct-beta")
        XCTAssertEqual(routeJournalStore.routeHistory().map(\.accountID), ["acct-alpha", "acct-beta"])
        XCTAssertEqual(
            upstreamServer.requests.map { $0.headers["authorization"] ?? "" },
            ["Bearer token-alpha", "Bearer token-alpha", "Bearer token-beta"]
        )
    }

    func testResponsesPOSTStickyContextDoesNotRecoverOnNonPreByteConsumptionFailure() async throws {
        let routeJournalStore = OpenAIAggregateRouteJournalStore(
            fileURL: CodexPaths.openAIGatewayRouteJournalURL
        )
        let service = self.makeService(routeJournalStore: routeJournalStore)
        let primary = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "plus"
        )
        let secondary = self.makeGatewayAccount(
            email: "beta@example.com",
            accountId: "acct-beta",
            openAIAccountId: "openai-beta",
            accessToken: "token-beta",
            refreshToken: "refresh-beta",
            idToken: "id-beta",
            planType: "free"
        )
        service.updateState(
            accounts: [primary, secondary],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        MockURLProtocol.handler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (response, Data("data: ok\n\n".utf8))
        }

        let seeded = try await self.postToGateway(
            service: service,
            stickyKey: "post-consume-sticky",
            body: """
            {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"seed"}]}]}
            """
        )
        XCTAssertEqual(seeded.statusCode, 200)
        XCTAssertEqual(routeJournalStore.routeHistory().map(\.accountID), ["acct-alpha"])

        let observedQueue = DispatchQueue(label: "OpenAIAccountGatewayServiceTests.consumeFailureObserved")
        var attemptedAuthorizations: [String] = []
        MockURLProtocol.handler = { request in
            let authorization = request.value(forHTTPHeaderField: "authorization") ?? ""
            observedQueue.sync {
                attemptedAuthorizations.append(authorization)
            }

            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (response, Data("data: would-have-streamed\n\n".utf8))
        }

        let retryBody = #"{"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"retry"}]}]}"#
        let request = try XCTUnwrap(
            service.parseRequestForTesting(
                from: self.rawRequest(
                    lines: [
                        "POST /v1/responses HTTP/1.1",
                        "Host: 127.0.0.1:1456",
                        "Content-Type: application/json",
                        "Authorization: Bearer \(OpenAIAccountGatewayConfiguration.apiKey)",
                        "chatgpt-account-id: local-placeholder",
                        "session_id: post-consume-sticky",
                        "Content-Length: \(Data(retryBody.utf8).count)",
                        "Connection: close",
                    ],
                    body: retryBody
                )
            )
        )

        let response = await service.postResponsesConsumeFailureProbeForTesting(
            request: request,
            failure: URLError(.networkConnectionLost)
        )

        XCTAssertEqual(response.statusCode, 502)
        XCTAssertEqual(
            String(data: response.body, encoding: .utf8),
            #"{"error":{"message":"codexbar gateway failed to reach OpenAI upstream"}}"#
        )
        XCTAssertEqual(
            observedQueue.sync { attemptedAuthorizations },
            ["Bearer token-alpha"]
        )
        XCTAssertEqual(service.currentRoutedAccountIDForTesting(), "acct-alpha")
        XCTAssertEqual(routeJournalStore.routeHistory().map(\.accountID), ["acct-alpha"])
    }

    func testResponsesPOSTAccountStatusesStillFailOver() async throws {
        for statusCode in [401, 403, 429] {
            let service = self.makeService()
            let primary = self.makeGatewayAccount(
                email: "alpha@example.com",
                accountId: "acct-alpha",
                openAIAccountId: "openai-alpha",
                accessToken: "token-alpha",
                refreshToken: "refresh-alpha",
                idToken: "id-alpha",
                planType: "plus"
            )
            let secondary = self.makeGatewayAccount(
                email: "beta@example.com",
                accountId: "acct-beta",
                openAIAccountId: "openai-beta",
                accessToken: "token-beta",
                refreshToken: "refresh-beta",
                idToken: "id-beta",
                planType: "free"
            )
            service.updateState(
                accounts: [primary, secondary],
                quotaSortSettings: .init(),
                accountUsageMode: .aggregateGateway
            )

            let observedQueue = DispatchQueue(label: "OpenAIAccountGatewayServiceTests.accountStatus\(statusCode)")
            var forwardedAuthorizations: [String] = []
            MockURLProtocol.handler = { request in
                let authorization = request.value(forHTTPHeaderField: "authorization") ?? ""
                observedQueue.sync {
                    forwardedAuthorizations.append(authorization)
                }

                let status: Int
                let payload: String
                switch authorization {
                case "Bearer token-alpha":
                    status = statusCode
                    payload = "retry alpha"
                case "Bearer token-beta":
                    status = 200
                    payload = "data: ok\n\n"
                default:
                    status = 500
                    payload = "unexpected"
                }

                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: status,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "text/event-stream"]
                )!
                return (response, Data(payload.utf8))
            }

            let response = try await self.postToGateway(
                service: service,
                stickyKey: "post-account-\(statusCode)",
                body: """
                {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"hello"}]}]}
                """
            )

            XCTAssertEqual(response.statusCode, 200, "status \(statusCode) should fail over")
            XCTAssertEqual(
                observedQueue.sync { forwardedAuthorizations },
                ["Bearer token-alpha", "Bearer token-beta"],
                "status \(statusCode) should try the next account"
            )
            XCTAssertEqual(service.currentRoutedAccountIDForTesting(), "acct-beta")
        }
    }

    func testResponsesPOST429WithoutRetryAfterDoesNotBlockSingleAccountForFutureCandidates() async throws {
        let service = self.makeService()
        let account = self.makeGatewayAccount(
            email: "solo@example.com",
            accountId: "acct-solo",
            openAIAccountId: "openai-solo",
            accessToken: "token-solo",
            refreshToken: "refresh-solo",
            idToken: "id-solo",
            planType: "plus"
        )
        service.updateState(
            accounts: [account],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        let observedQueue = DispatchQueue(label: "OpenAIAccountGatewayServiceTests.retryable429Observed")
        var forwardedAuthorizations: [String] = []
        var attempt = 0
        MockURLProtocol.handler = { request in
            let authorization = request.value(forHTTPHeaderField: "authorization") ?? ""
            observedQueue.sync {
                forwardedAuthorizations.append(authorization)
                attempt += 1
            }

            let statusCode = observedQueue.sync { attempt == 1 ? 429 : 200 }
            let payload = statusCode == 429 ? "retry solo" : "data: ok\n\n"
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (response, Data(payload.utf8))
        }

        let firstResponse = try await self.postToGateway(
            service: service,
            stickyKey: "single-429-1",
            body: """
            {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"first"}]}]}
            """
        )
        let secondResponse = try await self.postToGateway(
            service: service,
            stickyKey: "single-429-2",
            body: """
            {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"second"}]}]}
            """
        )

        XCTAssertEqual(firstResponse.statusCode, 429)
        XCTAssertEqual(secondResponse.statusCode, 200)
        XCTAssertEqual(
            observedQueue.sync { forwardedAuthorizations },
            ["Bearer token-solo", "Bearer token-solo"]
        )
    }

    func testResponsesPOST429WithRetryAfterStillBlocksSingleAccountForFutureCandidates() async throws {
        let service = self.makeService()
        let account = self.makeGatewayAccount(
            email: "solo@example.com",
            accountId: "acct-solo",
            openAIAccountId: "openai-solo",
            accessToken: "token-solo",
            refreshToken: "refresh-solo",
            idToken: "id-solo",
            planType: "plus"
        )
        service.updateState(
            accounts: [account],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        let observedQueue = DispatchQueue(label: "OpenAIAccountGatewayServiceTests.retryAfterObserved")
        var forwardedAuthorizations: [String] = []
        MockURLProtocol.handler = { request in
            let authorization = request.value(forHTTPHeaderField: "authorization") ?? ""
            observedQueue.sync {
                forwardedAuthorizations.append(authorization)
            }

            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 429,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "text/event-stream",
                    "Retry-After": "120",
                ]
            )!
            return (response, Data("retry later".utf8))
        }

        let firstResponse = try await self.postToGateway(
            service: service,
            stickyKey: "single-retry-after-1",
            body: """
            {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"first"}]}]}
            """
        )
        let secondResponse = try await self.postToGateway(
            service: service,
            stickyKey: "single-retry-after-2",
            body: """
            {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"second"}]}]}
            """
        )

        XCTAssertEqual(firstResponse.statusCode, 429)
        XCTAssertTrue(service.trafficSnapshot().exhausted.isEmpty)
        XCTAssertEqual(secondResponse.statusCode, 503)
        XCTAssertEqual(
            observedQueue.sync { forwardedAuthorizations },
            ["Bearer token-solo"]
        )
    }

    func testResponsesPOSTRetainsExisting5xxFailoverSemantics() async throws {
        let service = self.makeService()
        let primary = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "plus"
        )
        let secondary = self.makeGatewayAccount(
            email: "beta@example.com",
            accountId: "acct-beta",
            openAIAccountId: "openai-beta",
            accessToken: "token-beta",
            refreshToken: "refresh-beta",
            idToken: "id-beta",
            planType: "free"
        )
        service.updateState(
            accounts: [primary, secondary],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        let observedQueue = DispatchQueue(label: "OpenAIAccountGatewayServiceTests.5xxObserved")
        var forwardedAuthorizations: [String] = []
        MockURLProtocol.handler = { request in
            let authorization = request.value(forHTTPHeaderField: "authorization") ?? ""
            observedQueue.sync {
                forwardedAuthorizations.append(authorization)
            }

            let statusCode: Int
            let payload: String
            switch authorization {
            case "Bearer token-alpha":
                statusCode = 502
                payload = "retry alpha"
            case "Bearer token-beta":
                statusCode = 200
                payload = "data: ok\n\n"
            default:
                statusCode = 500
                payload = "unexpected"
            }

            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (response, Data(payload.utf8))
        }

        let response = try await self.postToGateway(
            service: service,
            stickyKey: "post-5xx",
            body: """
            {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"hello"}]}]}
            """
        )

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(
            observedQueue.sync { forwardedAuthorizations },
            ["Bearer token-alpha", "Bearer token-beta"]
        )
        XCTAssertEqual(service.currentRoutedAccountIDForTesting(), "acct-beta")
    }

    func testResponsesPOSTInBandUsageLimitErrorFailsOverAndBlocksExhaustedAccount() async throws {
        let service = self.makeService()
        let primary = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "plus",
            primaryUsedPercent: 10,
            secondaryUsedPercent: 0,
            primaryResetAt: Date(timeIntervalSinceNow: 5 * 60 * 60)
        )
        let secondary = self.makeGatewayAccount(
            email: "beta@example.com",
            accountId: "acct-beta",
            openAIAccountId: "openai-beta",
            accessToken: "token-beta",
            refreshToken: "refresh-beta",
            idToken: "id-beta",
            planType: "free"
        )
        service.updateState(
            accounts: [primary, secondary],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        let observedQueue = DispatchQueue(label: "OpenAIAccountGatewayServiceTests.inBandUsageLimitObserved")
        var forwardedAuthorizations: [String] = []
        MockURLProtocol.handler = { request in
            let authorization = request.value(forHTTPHeaderField: "authorization") ?? ""
            observedQueue.sync {
                forwardedAuthorizations.append(authorization)
            }

            let payload: String
            switch authorization {
            case "Bearer token-alpha":
                payload = """
                data: {\"type\":\"response.created\"}

                data: {\"type\":\"response.failed\",\"response\":{\"status\":\"failed\",\"error\":{\"code\":\"usage_limit_exceeded\",\"message\":\"You've hit your usage limit. Upgrade to Plus to continue using Codex (https://chatgpt.com/explore/plus), or try again at Apr 22nd, 2026 3:50 PM.\"}}}

                """
            case "Bearer token-beta":
                payload = "data: ok\\n\\n"
            default:
                payload = "data: unexpected\\n\\n"
            }

            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (response, Data(payload.utf8))
        }

        let firstResponse = try await self.postToGateway(
            service: service,
            stickyKey: "post-inband-usage-limit-1",
            body: """
            {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"hello"}]}]}
            """
        )
        let secondResponse = try await self.postToGateway(
            service: service,
            stickyKey: "post-inband-usage-limit-2",
            body: """
            {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"again"}]}]}
            """
        )

        XCTAssertEqual(firstResponse.statusCode, 200)
        XCTAssertTrue(firstResponse.body.contains("data: ok"))
        XCTAssertEqual(secondResponse.statusCode, 200)
        XCTAssertTrue(secondResponse.body.contains("data: ok"))
        XCTAssertEqual(
            observedQueue.sync { forwardedAuthorizations },
            ["Bearer token-alpha", "Bearer token-beta", "Bearer token-beta"]
        )
        XCTAssertEqual(service.trafficSnapshot().exhausted, ["acct-alpha"])
        XCTAssertEqual(service.currentRoutedAccountIDForTesting(), "acct-beta")
    }

    func testResponsesWebSocketRecoversFromInBandUsageLimitBeforeForwardingAnyFrames() async throws {
        let routeJournalStore = OpenAIAggregateRouteJournalStore(
            fileURL: CodexPaths.openAIGatewayRouteJournalURL
        )
        let service = self.makeService(routeJournalStore: routeJournalStore)
        let primary = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "free",
            primaryUsedPercent: 10,
            secondaryUsedPercent: 0,
            primaryResetAt: Date(timeIntervalSinceNow: 5 * 60 * 60)
        )
        let secondary = self.makeGatewayAccount(
            email: "beta@example.com",
            accountId: "acct-beta",
            openAIAccountId: "openai-beta",
            accessToken: "token-beta",
            refreshToken: "refresh-beta",
            idToken: "id-beta",
            planType: "plus",
            primaryUsedPercent: 90,
            secondaryUsedPercent: 0
        )
        service.updateState(
            accounts: [primary, secondary],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        let request = try XCTUnwrap(
            service.parseRequestForTesting(
                from: self.makeWebSocketUpgradeRequest(stickyKey: "ws-inband-usage-limit-recovery")
            )
        )

        let result = try await service.recoverableResponsesWebSocketPreviewProbeForTesting(
            request: request,
            messagesByAccountID: [
                "acct-alpha": [
                    .string(#"{"type":"response.created"}"#),
                    .string(#"{"type":"response.failed","response":{"status":"failed","error":{"code":"usage_limit_exceeded","message":"You've hit your usage limit."}}}"#),
                ],
                "acct-beta": [
                    .string(#"{"type":"response.created"}"#),
                    .string(#"{"type":"response.output_text.delta","delta":"B"}"#),
                ],
            ],
            bindOnSuccess: true
        )

        XCTAssertEqual(result.accountID, "acct-beta")
        XCTAssertEqual(
            result.previewedTexts,
            [
                #"{"type":"response.created"}"#,
                #"{"type":"response.output_text.delta","delta":"B"}"#,
            ]
        )
        XCTAssertEqual(service.currentRoutedAccountIDForTesting(), "acct-beta")
        XCTAssertEqual(routeJournalStore.routeHistory().map(\.accountID), ["acct-beta"])
    }

    func testWebSocketInBandUsageLimitSignalBlocksAccountForFutureCandidates() throws {
        let service = self.makeService()
        let primary = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "free",
            primaryUsedPercent: 10,
            secondaryUsedPercent: 0,
            primaryResetAt: Date(timeIntervalSinceNow: 5 * 60 * 60)
        )
        let secondary = self.makeGatewayAccount(
            email: "beta@example.com",
            accountId: "acct-beta",
            openAIAccountId: "openai-beta",
            accessToken: "token-beta",
            refreshToken: "refresh-beta",
            idToken: "id-beta",
            planType: "plus"
        )
        service.updateState(
            accounts: [primary, secondary],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        let noted = service.noteInBandAccountSignalForTesting(
            #"{"type":"error","code":"usage_limit_exceeded","message":"You've hit your usage limit. Upgrade to Plus to continue using Codex (https://chatgpt.com/explore/plus), or try again at Apr 22nd, 2026 3:50 PM."}"#,
            accountID: "acct-alpha",
            stickyKey: "ws-usage-limit"
        )
        XCTAssertTrue(noted)

        let request = try XCTUnwrap(
            service.parseRequestForTesting(
                from: self.makeWebSocketUpgradeRequest(stickyKey: "ws-usage-limit-next")
            )
        )
        let response = service.webSocketUpgradeProbeForTesting(request: request)

        XCTAssertEqual(response.statusCode, 101)
        XCTAssertEqual(service.currentRoutedAccountIDForTesting(), "acct-beta")
    }

    func testInBandUsageLimitSignalWithoutRetryAtFallsBackToDefaultRuntimeBlockWhenQuotaAvailable() throws {
        let service = self.makeService()
        let primary = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "plus",
            primaryUsedPercent: 10,
            secondaryUsedPercent: 0,
            primaryResetAt: Date(timeIntervalSinceNow: 5 * 60 * 60)
        )
        service.updateState(
            accounts: [primary],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        let noted = service.noteInBandAccountSignalForTesting(
            #"{"type":"error","code":"usage_limit_exceeded","message":"You've hit your usage limit."}"#,
            accountID: "acct-alpha",
            stickyKey: nil
        )
        XCTAssertTrue(noted)

        let blockedUntil = try XCTUnwrap(service.runtimeBlockedUntilForTesting(accountID: "acct-alpha"))
        let remaining = blockedUntil.timeIntervalSinceNow
        XCTAssertGreaterThan(remaining, 8 * 60)
        XCTAssertLessThan(remaining, 12 * 60)
    }

    func testInBandUsageLimitSignalWithoutRetryAtStillUsesResetAtWhenQuotaExhausted() throws {
        let service = self.makeService()
        let resetAt = Date(timeIntervalSinceNow: 5 * 60 * 60)
        let primary = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "plus",
            primaryUsedPercent: 100,
            secondaryUsedPercent: 0,
            primaryResetAt: resetAt
        )
        service.updateState(
            accounts: [primary],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        let noted = service.noteInBandAccountSignalForTesting(
            #"{"type":"error","code":"usage_limit_exceeded","message":"You've hit your usage limit."}"#,
            accountID: "acct-alpha",
            stickyKey: nil
        )
        XCTAssertTrue(noted)

        let blockedUntil = try XCTUnwrap(service.runtimeBlockedUntilForTesting(accountID: "acct-alpha"))
        XCTAssertEqual(blockedUntil.timeIntervalSince1970, resetAt.timeIntervalSince1970, accuracy: 2)
    }

    func testAggregateReserveCanBeToggledWithoutRestartWhenOtherAccountsAreExhausted() async throws {
        let service = self.makeService()
        let active = TokenAccount(
            email: "active@example.com", accountId: "acct-active", accessToken: "token-active",
            planType: "plus", primaryUsedPercent: 95, secondaryUsedPercent: 10,
            primaryLimitWindowSeconds: 18_000, isActive: true
        )
        let exhausted = TokenAccount(
            email: "empty@example.com", accountId: "acct-empty", accessToken: "token-empty",
            planType: "plus", primaryUsedPercent: 100, secondaryUsedPercent: 10
        )
        let observedQueue = DispatchQueue(label: "OpenAIAccountGatewayServiceTests.reserveToggle")
        var forwardedAuthorizations: [String] = []
        MockURLProtocol.handler = { request in
            observedQueue.sync {
                forwardedAuthorizations.append(request.value(forHTTPHeaderField: "authorization") ?? "")
            }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (response, Data("data: ok\n\n".utf8))
        }

        // 不传开关时使用默认关闭行为，即使只剩当前账号的最后 5% 也可派发。
        service.updateState(accounts: [active, exhausted], quotaSortSettings: .init(), accountUsageMode: .aggregateGateway)
        let initial = try await self.postToGateway(
            service: service, stickyKey: "reserve-toggle", body: #"{"model":"gpt-5.6-sol","input":"ping"}"#
        )
        XCTAssertEqual(initial.statusCode, 200)

        for enabled in [true, false] {
            service.updateState(
                accounts: [active, exhausted], quotaSortSettings: .init(), accountUsageMode: .aggregateGateway,
                reserveActiveAccountQuota: enabled
            )
            let response = try await self.postToGateway(
                service: service, stickyKey: "reserve-toggle", body: #"{"model":"gpt-5.6-sol","input":"ping"}"#
            )
            XCTAssertEqual(response.statusCode, enabled ? 429 : 200)
        }
        XCTAssertEqual(observedQueue.sync { forwardedAuthorizations }, ["Bearer token-active", "Bearer token-active"])
    }

    func testAggregateReserveOffKeepsStickyAccountAndOnExcludesIt() async throws {
        let service = self.makeService()
        let active = TokenAccount(
            email: "active@example.com", accountId: "acct-active", accessToken: "token-active",
            planType: "plus", primaryUsedPercent: 95, secondaryUsedPercent: 10,
            primaryLimitWindowSeconds: 18_000, isActive: true
        )
        let spare = TokenAccount(
            email: "spare@example.com", accountId: "acct-spare", accessToken: "token-spare",
            planType: "plus", primaryUsedPercent: 40, secondaryUsedPercent: 10
        )
        let observedQueue = DispatchQueue(label: "OpenAIAccountGatewayServiceTests.reserveSticky")
        var forwardedAuthorizations: [String] = []
        MockURLProtocol.handler = { request in
            observedQueue.sync {
                forwardedAuthorizations.append(request.value(forHTTPHeaderField: "authorization") ?? "")
            }
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (response, Data("data: ok\n\n".utf8))
        }

        service.updateState(accounts: [active], quotaSortSettings: .init(), accountUsageMode: .aggregateGateway)
        let bound = try await self.postToGateway(
            service: service, stickyKey: "reserve-sticky", body: #"{"model":"gpt-5.6-sol","input":"ping"}"#, turnID: "same-task"
        )
        XCTAssertEqual(bound.statusCode, 200)
        for enabled in [false, true] {
            service.updateState(
                accounts: [active, spare], quotaSortSettings: .init(), accountUsageMode: .aggregateGateway,
                reserveActiveAccountQuota: enabled
            )
            let response = try await self.postToGateway(
                service: service, stickyKey: "reserve-sticky", body: #"{"model":"gpt-5.6-sol","input":"ping"}"#, turnID: "same-task"
            )
            XCTAssertEqual(response.statusCode, 200)
            XCTAssertEqual(service.currentRoutedAccountIDForTesting(), enabled ? "acct-spare" : "acct-active")
        }
        XCTAssertEqual(observedQueue.sync { forwardedAuthorizations }, [
            "Bearer token-active", "Bearer token-active", "Bearer token-spare",
        ])
    }

    func testQuotaReserveDoesNotApplyToSwitchAccountMode() async throws {
        let service = self.makeService()
        let active = TokenAccount(
            email: "active@example.com", accountId: "acct-active", accessToken: "token-active",
            planType: "plus", primaryUsedPercent: 99, secondaryUsedPercent: 10, isActive: true
        )
        service.updateState(
            accounts: [active], quotaSortSettings: .init(), accountUsageMode: .switchAccount,
            reserveActiveAccountQuota: true
        )
        MockURLProtocol.handler = { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "authorization"), "Bearer token-active")
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (response, Data("data: ok\n\n".utf8))
        }
        let response = try await self.postToGateway(
            service: service, stickyKey: "reserve-switch", body: #"{"model":"gpt-5.6-sol","input":"ping"}"#
        )
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(service.currentRoutedAccountIDForTesting(), "acct-active")
    }

    func testAggregateRoutingSkipsActiveAccountOncePrimaryReserveThresholdIsReached() async throws {
        let service = self.makeService()
        var active = self.makeGatewayAccount(
            email: "active@example.com",
            accountId: "acct-active",
            openAIAccountId: "openai-active",
            accessToken: "token-active",
            refreshToken: "refresh-active",
            idToken: "id-active",
            planType: "plus",
            primaryUsedPercent: 95,
            secondaryUsedPercent: 10,
            isActive: true
        )
        active.primaryLimitWindowSeconds = 18_000
        let spare = self.makeGatewayAccount(
            email: "spare@example.com",
            accountId: "acct-spare",
            openAIAccountId: "openai-spare",
            accessToken: "token-spare",
            refreshToken: "refresh-spare",
            idToken: "id-spare",
            planType: "plus",
            primaryUsedPercent: 40,
            secondaryUsedPercent: 10
        )
        service.updateState(
            accounts: [active, spare],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway,
            reserveActiveAccountQuota: true
        )

        let observedQueue = DispatchQueue(label: "OpenAIAccountGatewayServiceTests.activePrimaryReserve")
        var forwardedAuthorizations: [String] = []
        MockURLProtocol.handler = { request in
            observedQueue.sync {
                forwardedAuthorizations.append(request.value(forHTTPHeaderField: "authorization") ?? "")
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (response, Data("data: ok\n\n".utf8))
        }

        let response = try await self.postToGateway(
            service: service,
            stickyKey: "reserve-skip-active",
            body: #"{"model":"gpt-5.6-sol","input":"ping"}"#
        )
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(observedQueue.sync { forwardedAuthorizations }, ["Bearer token-spare"])
        XCTAssertEqual(service.currentRoutedAccountIDForTesting(), "acct-spare")
    }

    func testAggregateRoutingKeepsActivePrimaryReserveEvenWhenOtherAccountsAreExhausted() async throws {
        let service = self.makeService()
        var active = self.makeGatewayAccount(
            email: "active@example.com",
            accountId: "acct-active",
            openAIAccountId: "openai-active",
            accessToken: "token-active",
            refreshToken: "refresh-active",
            idToken: "id-active",
            planType: "plus",
            primaryUsedPercent: 95,
            secondaryUsedPercent: 10,
            isActive: true
        )
        active.primaryLimitWindowSeconds = 18_000
        let exhausted = self.makeGatewayAccount(
            email: "empty@example.com",
            accountId: "acct-empty",
            openAIAccountId: "openai-empty",
            accessToken: "token-empty",
            refreshToken: "refresh-empty",
            idToken: "id-empty",
            planType: "plus",
            primaryUsedPercent: 100,
            secondaryUsedPercent: 10
        )
        service.updateState(
            accounts: [active, exhausted],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway,
            reserveActiveAccountQuota: true
        )

        MockURLProtocol.handler = { request in
            XCTFail("upstream should not be contacted when only the active reserve remains")
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 500,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data())
        }

        let response = try await self.postToGateway(
            service: service,
            stickyKey: "reserve-hard-lock",
            body: #"{"model":"gpt-5.6-sol","input":"ping"}"#
        )
        XCTAssertEqual(response.statusCode, 429)
        XCTAssertNil(service.currentRoutedAccountIDForTesting())
    }

    func testAggregateRoutingStillAllowsActiveAccountBelowPrimaryReserveThreshold() async throws {
        let service = self.makeService()
        let active = self.makeGatewayAccount(
            email: "active@example.com",
            accountId: "acct-active",
            openAIAccountId: "openai-active",
            accessToken: "token-active",
            refreshToken: "refresh-active",
            idToken: "id-active",
            planType: "plus",
            primaryUsedPercent: 94.9,
            secondaryUsedPercent: 10,
            isActive: true
        )
        service.updateState(
            accounts: [active],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway,
            reserveActiveAccountQuota: true
        )

        let observedQueue = DispatchQueue(label: "OpenAIAccountGatewayServiceTests.activeBelowReserve")
        var forwardedAuthorizations: [String] = []
        MockURLProtocol.handler = { request in
            observedQueue.sync {
                forwardedAuthorizations.append(request.value(forHTTPHeaderField: "authorization") ?? "")
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (response, Data("data: ok\n\n".utf8))
        }

        let response = try await self.postToGateway(
            service: service,
            stickyKey: "reserve-below-threshold",
            body: #"{"model":"gpt-5.6-sol","input":"ping"}"#
        )
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(observedQueue.sync { forwardedAuthorizations }, ["Bearer token-active"])
        XCTAssertEqual(service.currentRoutedAccountIDForTesting(), "acct-active")
    }

    func testAggregateRoutingDoesNotReservePrimaryQuotaForInactiveAccounts() async throws {
        let service = self.makeService()
        let active = self.makeGatewayAccount(
            email: "active@example.com",
            accountId: "acct-active",
            openAIAccountId: "openai-active",
            accessToken: "token-active",
            refreshToken: "refresh-active",
            idToken: "id-active",
            planType: "plus",
            primaryUsedPercent: 96,
            secondaryUsedPercent: 10,
            isActive: true
        )
        let inactiveNearCap = self.makeGatewayAccount(
            email: "other@example.com",
            accountId: "acct-other",
            openAIAccountId: "openai-other",
            accessToken: "token-other",
            refreshToken: "refresh-other",
            idToken: "id-other",
            planType: "plus",
            primaryUsedPercent: 95,
            secondaryUsedPercent: 10
        )
        service.updateState(
            accounts: [active, inactiveNearCap],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway,
            reserveActiveAccountQuota: true
        )

        let observedQueue = DispatchQueue(label: "OpenAIAccountGatewayServiceTests.inactiveNotReserved")
        var forwardedAuthorizations: [String] = []
        MockURLProtocol.handler = { request in
            observedQueue.sync {
                forwardedAuthorizations.append(request.value(forHTTPHeaderField: "authorization") ?? "")
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream"]
            )!
            return (response, Data("data: ok\n\n".utf8))
        }

        let response = try await self.postToGateway(
            service: service,
            stickyKey: "reserve-inactive-ok",
            body: #"{"model":"gpt-5.6-sol","input":"ping"}"#
        )
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(observedQueue.sync { forwardedAuthorizations }, ["Bearer token-other"])
        XCTAssertEqual(service.currentRoutedAccountIDForTesting(), "acct-other")
    }

    func testResponsesCompactPOSTUsesCompactUpstreamAndRetainsFailoverSemantics() async throws {
        let service = self.makeService()

        let primary = TokenAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "plus",
            primaryUsedPercent: 10,
            secondaryUsedPercent: 10
        )
        let secondary = TokenAccount(
            email: "beta@example.com",
            accountId: "acct-beta",
            openAIAccountId: "openai-beta",
            accessToken: "token-beta",
            refreshToken: "refresh-beta",
            idToken: "id-beta",
            planType: "free",
            primaryUsedPercent: 10,
            secondaryUsedPercent: 10
        )

        service.updateState(
            accounts: [primary, secondary],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        let observedQueue = DispatchQueue(label: "OpenAIAccountGatewayServiceTests.compactObserved")
        var forwardedURLs: [String] = []
        var forwardedAuthorizations: [String] = []
        var forwardedAccountIDs: [String] = []
        var forwardedOriginators: [String] = []
        var forwardedBodies: [[String: Any]] = []

        MockURLProtocol.handler = { request in
            let url = request.url?.absoluteString ?? ""
            let authorization = request.value(forHTTPHeaderField: "authorization") ?? ""
            let accountID = request.value(forHTTPHeaderField: "chatgpt-account-id") ?? ""
            let originator = request.value(forHTTPHeaderField: "originator") ?? ""
            let bodyData =
                request.httpBody ??
                (URLProtocol.property(
                    forKey: OpenAIAccountGatewayService.mockRequestBodyPropertyKey,
                    in: request
                ) as? Data) ??
                Data()
            let body =
                (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ??
                [:]

            observedQueue.sync {
                forwardedURLs.append(url)
                forwardedAuthorizations.append(authorization)
                forwardedAccountIDs.append(accountID)
                forwardedOriginators.append(originator)
                forwardedBodies.append(body)
            }

            let statusCode: Int
            let payload: String
            switch authorization {
            case "Bearer token-alpha":
                statusCode = 429
                payload = "retry alpha compact"
            case "Bearer token-beta":
                statusCode = 200
                payload = #"{"ok":true}"#
            default:
                statusCode = 500
                payload = "unexpected"
            }

            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(payload.utf8))
        }

        let firstResponse = try await self.postToGateway(
            service: service,
            path: "/v1/responses/compact",
            stickyKey: "compact-session-1",
            body: """
            {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"compact hello"}]}],"previous_response_id":"resp_prev_compact","service_tier":"priority","prompt_cache_key":"compact-cache-seed","metadata":{"drop":true},"reasoning":{"effort":"high"},"store":true,"max_output_tokens":128,"temperature":0.7,"top_p":0.9,"stream":false,"include":["reasoning.encrypted_content"],"tools":[{"type":"noop"}],"parallel_tool_calls":true}
            """
        )
        let secondResponse = try await self.postToGateway(
            service: service,
            path: "/v1/responses/compact",
            stickyKey: "compact-session-1",
            body: """
            {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"compact again"}]}],"previous_response_id":"resp_next_compact","service_tier":"priority","prompt_cache_key":"compact-cache-next","metadata":{"drop":true},"store":true,"max_output_tokens":64,"temperature":0.2,"top_p":0.5,"include":["reasoning.encrypted_content"],"tools":[{"type":"noop"}],"parallel_tool_calls":true}
            """
        )

        XCTAssertEqual(firstResponse.statusCode, 200)
        XCTAssertEqual(firstResponse.body, #"{"ok":true}"#)
        XCTAssertEqual(secondResponse.statusCode, 200)
        XCTAssertEqual(secondResponse.body, #"{"ok":true}"#)

        let observed = observedQueue.sync {
            (
                forwardedURLs,
                forwardedAuthorizations,
                forwardedAccountIDs,
                forwardedOriginators,
                forwardedBodies
            )
        }

        XCTAssertEqual(
            observed.0,
            [
                "https://example.invalid/v1/responses/compact",
                "https://example.invalid/v1/responses/compact",
                "https://example.invalid/v1/responses/compact",
            ]
        )
        XCTAssertEqual(
            observed.1,
            ["Bearer token-alpha", "Bearer token-beta", "Bearer token-beta"]
        )
        XCTAssertEqual(
            observed.2,
            ["openai-alpha", "openai-beta", "openai-beta"]
        )
        XCTAssertEqual(
            observed.3,
            ["codexbar", "codexbar", "codexbar"]
        )
        XCTAssertEqual(service.currentRoutedAccountIDForTesting(), "acct-beta")

        self.assertCompactBody(
            observed.4[0],
            expectedText: "compact hello",
            expectedPreviousResponseID: "resp_prev_compact"
        )
        self.assertCompactBody(
            observed.4[1],
            expectedText: "compact hello",
            expectedPreviousResponseID: "resp_prev_compact"
        )
        self.assertCompactBody(
            observed.4[2],
            expectedText: "compact again",
            expectedPreviousResponseID: "resp_next_compact"
        )
    }

    func testResponsesCompactPOSTAcceptsSub2APIAliasPathsAndQueries() async throws {
        let service = self.makeService()
        let account = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "plus"
        )
        service.updateState(
            accounts: [account],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        let observedQueue = DispatchQueue(label: "OpenAIAccountGatewayServiceTests.compactAliasObserved")
        var forwardedURLs: [String] = []
        var forwardedBodies: [[String: Any]] = []

        MockURLProtocol.handler = { request in
            let bodyData =
                request.httpBody ??
                (URLProtocol.property(
                    forKey: OpenAIAccountGatewayService.mockRequestBodyPropertyKey,
                    in: request
                ) as? Data) ??
                Data()
            let body =
                (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ??
                [:]

            observedQueue.sync {
                forwardedURLs.append(request.url?.absoluteString ?? "")
                forwardedBodies.append(body)
            }

            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(#"{"ok":true}"#.utf8))
        }

        for path in [
            "/responses/compact",
            "/backend-api/codex/responses/compact",
            "/v1/responses/compact?source=codex",
        ] {
            let response = try await self.postToGateway(
                service: service,
                path: path,
                stickyKey: "compact-alias-\(path.hashValue)",
                body: """
                {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"alias compact"}]}],"service_tier":"priority","prompt_cache_key":"drop-me","store":true,"stream":false}
                """
            )
            XCTAssertEqual(response.statusCode, 200, "path \(path)")
        }

        let observed = observedQueue.sync { (forwardedURLs, forwardedBodies) }
        XCTAssertEqual(
            observed.0,
            [
                "https://example.invalid/v1/responses/compact",
                "https://example.invalid/v1/responses/compact",
                "https://example.invalid/v1/responses/compact",
            ]
        )
        XCTAssertEqual(observed.1.count, 3)
        for body in observed.1 {
            self.assertCompactBody(body, expectedText: "alias compact")
        }
    }

    func testImagesGenerationsPOSTForwardsToUpstreamWithAccountHeadersAndPassthroughBody() async throws {
        let service = self.makeService()
        let account = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "plus"
        )
        service.updateState(
            accounts: [account],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        let observedQueue = DispatchQueue(label: "OpenAIAccountGatewayServiceTests.imagesObserved")
        var forwardedURLs: [String] = []
        var forwardedAuthorizations: [String] = []
        var forwardedAccountIDs: [String] = []
        var forwardedOriginators: [String] = []
        var forwardedBetas: [String] = []
        var forwardedBodies: [[String: Any]] = []

        let imagesRequestBody = #"{"model":"gpt-image-2","prompt":"a red cube on white","size":"1024x1024"}"#

        MockURLProtocol.handler = { request in
            let bodyData =
                request.httpBody ??
                (URLProtocol.property(
                    forKey: OpenAIAccountGatewayService.mockRequestBodyPropertyKey,
                    in: request
                ) as? Data) ??
                Data()
            let body =
                (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ??
                [:]

            observedQueue.sync {
                forwardedURLs.append(request.url?.absoluteString ?? "")
                forwardedAuthorizations.append(request.value(forHTTPHeaderField: "authorization") ?? "")
                forwardedAccountIDs.append(request.value(forHTTPHeaderField: "chatgpt-account-id") ?? "")
                forwardedOriginators.append(request.value(forHTTPHeaderField: "originator") ?? "")
                forwardedBetas.append(request.value(forHTTPHeaderField: "OpenAI-Beta") ?? "")
                forwardedBodies.append(body)
            }

            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(#"{"created":1,"data":[{"b64_json":"AAAA"}]}"#.utf8))
        }

        let response = try await self.postToGateway(
            service: service,
            path: "/v1/images/generations",
            stickyKey: "images-session-1",
            body: imagesRequestBody
        )

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.body, #"{"created":1,"data":[{"b64_json":"AAAA"}]}"#)

        let observed = observedQueue.sync {
            (forwardedURLs, forwardedAuthorizations, forwardedAccountIDs, forwardedOriginators, forwardedBetas, forwardedBodies)
        }
        XCTAssertEqual(observed.0, ["https://example.invalid/v1/images/generations"])
        XCTAssertEqual(observed.1, ["Bearer token-alpha"])
        XCTAssertEqual(observed.2, ["openai-alpha"])
        XCTAssertEqual(observed.3, ["codexbar"])
        // Images requests should not carry the Responses-only beta header.
        XCTAssertEqual(observed.4, [""])
        XCTAssertEqual(observed.5.count, 1)
        // The body is forwarded verbatim: no store/stream/instructions injection
        // like the Responses route performs.
        XCTAssertEqual(observed.5[0]["model"] as? String, "gpt-image-2")
        XCTAssertEqual(observed.5[0]["prompt"] as? String, "a red cube on white")
        XCTAssertEqual(observed.5[0]["size"] as? String, "1024x1024")
        XCTAssertNil(observed.5[0]["store"])
        XCTAssertNil(observed.5[0]["stream"])
        XCTAssertNil(observed.5[0]["instructions"])
    }

    func testImagesGenerationsPOSTAcceptsAliasPathsAndQueries() async throws {
        let service = self.makeService()
        let account = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "plus"
        )
        service.updateState(
            accounts: [account],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        let observedQueue = DispatchQueue(label: "OpenAIAccountGatewayServiceTests.imagesAliasObserved")
        var forwardedURLs: [String] = []

        MockURLProtocol.handler = { request in
            observedQueue.sync {
                forwardedURLs.append(request.url?.absoluteString ?? "")
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(#"{"ok":true}"#.utf8))
        }

        for path in [
            "/images/generations",
            "/backend-api/codex/images/generations",
            "/openai/v1/images/generations",
            "/v1/images/generations?source=codex",
        ] {
            let response = try await self.postToGateway(
                service: service,
                path: path,
                stickyKey: "images-alias-\(path.hashValue)",
                body: #"{"model":"gpt-image-2","prompt":"alias probe","size":"1024x1024"}"#
            )
            XCTAssertEqual(response.statusCode, 200, "path \(path)")
        }

        let observed = observedQueue.sync { forwardedURLs }
        XCTAssertEqual(observed, Array(repeating: "https://example.invalid/v1/images/generations", count: 4))
    }

    func testImagesGenerationsPOSTSharesStickyAccountWithResponsesRoute() async throws {
        let routeJournalStore = OpenAIAggregateRouteJournalStore(
            fileURL: CodexPaths.openAIGatewayRouteJournalURL
        )
        let service = self.makeService(routeJournalStore: routeJournalStore)
        let alpha = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "pro",
            primaryUsedPercent: 5,
            secondaryUsedPercent: 5
        )
        let beta = self.makeGatewayAccount(
            email: "beta@example.com",
            accountId: "acct-beta",
            openAIAccountId: "openai-beta",
            accessToken: "token-beta",
            refreshToken: "refresh-beta",
            idToken: "id-beta",
            planType: "free",
            primaryUsedPercent: 95,
            secondaryUsedPercent: 95
        )
        service.updateState(
            accounts: [alpha, beta],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        let observedQueue = DispatchQueue(label: "OpenAIAccountGatewayServiceTests.imagesStickyObserved")
        var forwardedAuthorizations: [String] = []

        MockURLProtocol.handler = { request in
            observedQueue.sync {
                forwardedAuthorizations.append(request.value(forHTTPHeaderField: "authorization") ?? "")
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(#"{"ok":true}"#.utf8))
        }

        // First establish a sticky binding on the chat/Responses route for this thread.
        let firstResponse = try await self.postToGateway(
            service: service,
            path: "/v1/responses",
            stickyKey: "shared-thread-1",
            body: #"{"model":"gpt-5.5","input":"ping"}"#
        )
        XCTAssertEqual(firstResponse.statusCode, 200)

        // A follow-up image generation for the same thread should reuse the same
        // sticky-bound account instead of picking a fresh one.
        let secondResponse = try await self.postToGateway(
            service: service,
            path: "/v1/images/generations",
            stickyKey: "shared-thread-1",
            body: #"{"model":"gpt-image-2","prompt":"same thread cube","size":"1024x1024"}"#
        )
        XCTAssertEqual(secondResponse.statusCode, 200)

        let observed = observedQueue.sync { forwardedAuthorizations }
        XCTAssertEqual(observed.count, 2)
        XCTAssertEqual(observed[0], observed[1])
        XCTAssertEqual(service.currentRoutedAccountIDForTesting(), observed[0] == "Bearer token-alpha" ? "acct-alpha" : "acct-beta")
    }

    func testImagesEditsPOSTForwardsMultipartBodyVerbatimWithBoundaryPreserved() async throws {
        let service = self.makeService()
        let account = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "plus"
        )
        service.updateState(
            accounts: [account],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        // Real image-edit requests are multipart/form-data with a binary file part,
        // not JSON. The gateway must forward this kind of body byte-for-byte and
        // keep the original Content-Type (including its boundary) intact.
        let boundary = "codexbar-edit-boundary"
        let multipartBody =
            "--\(boundary)\r\n" +
            "Content-Disposition: form-data; name=\"model\"\r\n\r\n" +
            "gpt-image-1\r\n" +
            "--\(boundary)\r\n" +
            "Content-Disposition: form-data; name=\"prompt\"\r\n\r\n" +
            "add a hat\r\n" +
            "--\(boundary)\r\n" +
            "Content-Disposition: form-data; name=\"image\"; filename=\"otter.png\"\r\n" +
            "Content-Type: image/png\r\n\r\n" +
            "\u{0}\u{1}\u{2}not-really-png-bytes\r\n" +
            "--\(boundary)--\r\n"

        let observedQueue = DispatchQueue(label: "OpenAIAccountGatewayServiceTests.imagesEditsObserved")
        var forwardedURLs: [String] = []
        var forwardedContentTypes: [String] = []
        var forwardedBetas: [String] = []
        var forwardedBodies: [Data] = []

        MockURLProtocol.handler = { request in
            let bodyData =
                request.httpBody ??
                (URLProtocol.property(
                    forKey: OpenAIAccountGatewayService.mockRequestBodyPropertyKey,
                    in: request
                ) as? Data) ??
                Data()

            observedQueue.sync {
                forwardedURLs.append(request.url?.absoluteString ?? "")
                forwardedContentTypes.append(request.value(forHTTPHeaderField: "content-type") ?? "")
                forwardedBetas.append(request.value(forHTTPHeaderField: "OpenAI-Beta") ?? "")
                forwardedBodies.append(bodyData)
            }

            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(#"{"created":1,"data":[{"b64_json":"AAAA"}]}"#.utf8))
        }

        let response = try await self.postToGateway(
            service: service,
            path: "/v1/images/edits",
            stickyKey: "images-edits-session-1",
            body: multipartBody,
            contentType: "multipart/form-data; boundary=\(boundary)"
        )

        XCTAssertEqual(response.statusCode, 200)

        let observed = observedQueue.sync {
            (forwardedURLs, forwardedContentTypes, forwardedBetas, forwardedBodies)
        }
        XCTAssertEqual(observed.0, ["https://example.invalid/v1/images/edits"])
        // The multipart boundary must survive untouched, or upstream can't parse the body.
        XCTAssertEqual(observed.1, ["multipart/form-data; boundary=\(boundary)"])
        // Images requests should not carry the Responses-only beta header.
        XCTAssertEqual(observed.2, [""])
        XCTAssertEqual(observed.3.count, 1)
        XCTAssertEqual(observed.3[0], Data(multipartBody.utf8))
    }

    func testImagesEditsPOSTAcceptsAliasPaths() async throws {
        let service = self.makeService()
        let account = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "plus"
        )
        service.updateState(
            accounts: [account],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        let observedQueue = DispatchQueue(label: "OpenAIAccountGatewayServiceTests.imagesEditsAliasObserved")
        var forwardedURLs: [String] = []

        MockURLProtocol.handler = { request in
            observedQueue.sync {
                forwardedURLs.append(request.url?.absoluteString ?? "")
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(#"{"ok":true}"#.utf8))
        }

        for path in [
            "/images/edits",
            "/backend-api/codex/images/edits",
            "/openai/v1/images/edits",
            "/v1/images/edits?source=codex",
        ] {
            let response = try await self.postToGateway(
                service: service,
                path: path,
                stickyKey: "images-edits-alias-\(path.hashValue)",
                body: #"{"images":[{"image_url":"https://example.invalid/source.png"}],"prompt":"alias probe"}"#
            )
            XCTAssertEqual(response.statusCode, 200, "path \(path)")
        }

        let observed = observedQueue.sync { forwardedURLs }
        XCTAssertEqual(observed, Array(repeating: "https://example.invalid/v1/images/edits", count: 4))
    }

    func testImagesEditsPOSTSharesStickyAccountWithResponsesRoute() async throws {
        let routeJournalStore = OpenAIAggregateRouteJournalStore(
            fileURL: CodexPaths.openAIGatewayRouteJournalURL
        )
        let service = self.makeService(routeJournalStore: routeJournalStore)
        let alpha = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "pro",
            primaryUsedPercent: 5,
            secondaryUsedPercent: 5
        )
        let beta = self.makeGatewayAccount(
            email: "beta@example.com",
            accountId: "acct-beta",
            openAIAccountId: "openai-beta",
            accessToken: "token-beta",
            refreshToken: "refresh-beta",
            idToken: "id-beta",
            planType: "free",
            primaryUsedPercent: 95,
            secondaryUsedPercent: 95
        )
        service.updateState(
            accounts: [alpha, beta],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        let observedQueue = DispatchQueue(label: "OpenAIAccountGatewayServiceTests.imagesEditsStickyObserved")
        var forwardedAuthorizations: [String] = []

        MockURLProtocol.handler = { request in
            observedQueue.sync {
                forwardedAuthorizations.append(request.value(forHTTPHeaderField: "authorization") ?? "")
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(#"{"ok":true}"#.utf8))
        }

        // First establish a sticky binding on the chat/Responses route for this thread.
        let firstResponse = try await self.postToGateway(
            service: service,
            path: "/v1/responses",
            stickyKey: "shared-thread-edits-1",
            body: #"{"model":"gpt-5.5","input":"ping"}"#
        )
        XCTAssertEqual(firstResponse.statusCode, 200)

        // A follow-up image edit for the same thread should reuse the same
        // sticky-bound account instead of picking a fresh one.
        let secondResponse = try await self.postToGateway(
            service: service,
            path: "/v1/images/edits",
            stickyKey: "shared-thread-edits-1",
            body: #"{"images":[{"image_url":"https://example.invalid/source.png"}],"prompt":"same thread edit"}"#
        )
        XCTAssertEqual(secondResponse.statusCode, 200)

        let observed = observedQueue.sync { forwardedAuthorizations }
        XCTAssertEqual(observed.count, 2)
        XCTAssertEqual(observed[0], observed[1])
        XCTAssertEqual(service.currentRoutedAccountIDForTesting(), observed[0] == "Bearer token-alpha" ? "acct-alpha" : "acct-beta")
    }

    func testResponsesCompactPOSTUsesPromptCacheKeyAsStickyFallback() async throws {
        let routeJournalStore = OpenAIAggregateRouteJournalStore(
            fileURL: CodexPaths.openAIGatewayRouteJournalURL
        )
        let service = self.makeService(routeJournalStore: routeJournalStore)
        let alpha = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "pro",
            primaryUsedPercent: 5,
            secondaryUsedPercent: 5
        )
        let beta = self.makeGatewayAccount(
            email: "beta@example.com",
            accountId: "acct-beta",
            openAIAccountId: "openai-beta",
            accessToken: "token-beta",
            refreshToken: "refresh-beta",
            idToken: "id-beta",
            planType: "free",
            primaryUsedPercent: 95,
            secondaryUsedPercent: 95
        )
        service.updateState(
            accounts: [alpha, beta],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        let observedQueue = DispatchQueue(label: "OpenAIAccountGatewayServiceTests.compactPromptCacheObserved")
        var forwardedAuthorizations: [String] = []
        var forwardedAccepts: [String] = []
        var forwardedVersions: [String] = []
        var forwardedBetas: [String] = []
        var forwardedSessionIDs: [String] = []
        var forwardedConversationIDs: [String] = []
        var forwardedBodies: [[String: Any]] = []

        MockURLProtocol.handler = { request in
            let bodyData =
                request.httpBody ??
                (URLProtocol.property(
                    forKey: OpenAIAccountGatewayService.mockRequestBodyPropertyKey,
                    in: request
                ) as? Data) ??
                Data()
            let body =
                (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ??
                [:]

            observedQueue.sync {
                forwardedAuthorizations.append(request.value(forHTTPHeaderField: "authorization") ?? "")
                forwardedAccepts.append(request.value(forHTTPHeaderField: "accept") ?? "")
                forwardedVersions.append(request.value(forHTTPHeaderField: "version") ?? "")
                forwardedBetas.append(request.value(forHTTPHeaderField: "OpenAI-Beta") ?? "")
                forwardedSessionIDs.append(request.value(forHTTPHeaderField: "session_id") ?? "")
                forwardedConversationIDs.append(request.value(forHTTPHeaderField: "conversation_id") ?? "")
                forwardedBodies.append(body)
            }

            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(#"{"ok":true}"#.utf8))
        }

        let compactBody = """
        {"model":"gpt-5.5","input":[{"role":"user","content":[{"type":"input_text","text":"sticky compact"}]}],"prompt_cache_key":"compact-sticky-seed","store":true,"stream":false}
        """
        let firstRequest = try XCTUnwrap(
            service.parseRequestForTesting(
                from: self.rawRequest(
                    lines: [
                        "POST /v1/responses/compact HTTP/1.1",
                        "Host: 127.0.0.1:1456",
                        "Content-Type: application/json",
                        "Authorization: Bearer \(OpenAIAccountGatewayConfiguration.apiKey)",
                        "chatgpt-account-id: local-placeholder",
                        "Content-Length: \(Data(compactBody.utf8).count)",
                        "Connection: close",
                    ],
                    body: compactBody
                )
            )
        )
        let firstResponse = try await service.postResponsesProbeForTesting(request: firstRequest)
        XCTAssertEqual(firstResponse.statusCode, 200)

        let alphaAfterUsageIncrease = self.makeGatewayAccount(
            email: "alpha@example.com",
            accountId: "acct-alpha",
            openAIAccountId: "openai-alpha",
            accessToken: "token-alpha",
            refreshToken: "refresh-alpha",
            idToken: "id-alpha",
            planType: "free",
            primaryUsedPercent: 95,
            secondaryUsedPercent: 95
        )
        let betaAfterUsageDrop = self.makeGatewayAccount(
            email: "beta@example.com",
            accountId: "acct-beta",
            openAIAccountId: "openai-beta",
            accessToken: "token-beta",
            refreshToken: "refresh-beta",
            idToken: "id-beta",
            planType: "pro",
            primaryUsedPercent: 5,
            secondaryUsedPercent: 5
        )
        service.updateState(
            accounts: [alphaAfterUsageIncrease, betaAfterUsageDrop],
            quotaSortSettings: .init(),
            accountUsageMode: .aggregateGateway
        )

        let secondRequest = try XCTUnwrap(
            service.parseRequestForTesting(
                from: self.rawRequest(
                    lines: [
                        "POST /v1/responses/compact HTTP/1.1",
                        "Host: 127.0.0.1:1456",
                        "Content-Type: application/json",
                        "Authorization: Bearer \(OpenAIAccountGatewayConfiguration.apiKey)",
                        "chatgpt-account-id: local-placeholder",
                        "Content-Length: \(Data(compactBody.utf8).count)",
                        "Connection: close",
                    ],
                    body: compactBody
                )
            )
        )
        let secondResponse = try await service.postResponsesProbeForTesting(request: secondRequest)
        XCTAssertEqual(secondResponse.statusCode, 200)

        let observed = observedQueue.sync {
            (
                forwardedAuthorizations,
                forwardedAccepts,
                forwardedVersions,
                forwardedBetas,
                forwardedSessionIDs,
                forwardedConversationIDs,
                forwardedBodies
            )
        }
        XCTAssertEqual(observed.0, ["Bearer token-alpha", "Bearer token-alpha"])
        XCTAssertEqual(observed.1, ["application/json", "application/json"])
        XCTAssertEqual(observed.2, ["0.125.0", "0.125.0"])
        XCTAssertEqual(observed.3, ["responses=experimental", "responses=experimental"])
        XCTAssertEqual(observed.4, ["compact-sticky-seed", "compact-sticky-seed"])
        XCTAssertEqual(observed.5, ["compact-sticky-seed", "compact-sticky-seed"])
        XCTAssertEqual(routeJournalStore.routeHistory().map(\.threadID), ["compact-sticky-seed"])
        XCTAssertEqual(routeJournalStore.routeHistory().map(\.accountID), ["acct-alpha"])
        XCTAssertEqual(observed.6.count, 2)
        for body in observed.6 {
            self.assertCompactBody(body, expectedText: "sticky compact")
        }
    }

    func testExplicitQuota429RetriesSameSessionWithHistoryAndToolOutput() async throws {
        let service = makeService()
        let a = primaryQuotaReserveAccount("a", used: 80)
        let b = primaryQuotaReserveAccount("b", used: 10, active: false)
        service.updateState(accounts: [a, b], quotaSortSettings: .init(), accountUsageMode: .aggregateGateway,
                            loginPolicy: .init(manualOrder: ["a", "b"]))
        let body = #"{"model":"gpt-5.5","input":[{"role":"user","content":"first turn"},{"type":"function_call","call_id":"x","name":"test","arguments":"{}"},{"type":"function_call_output","call_id":"x","output":"result"},{"role":"user","content":"continue"}]}"#
        let history = try XCTUnwrap(Self.jsonObject(Data(body.utf8))["input"] as? NSArray)
        let queue = DispatchQueue(label: "test.pool.failover")
        var attempts: [String] = []
        MockURLProtocol.handler = { request in
            let payload = try Self.gatewayTestBody(request)
            XCTAssertEqual(payload["input"] as? NSArray, history)
            XCTAssertEqual(request.value(forHTTPHeaderField: "session_id"), "shared")
            let login = request.value(forHTTPHeaderField: "authorization") ?? ""
            queue.sync { attempts.append(login) }
            let limited = login == "Bearer token-a"
            let response = HTTPURLResponse(url: request.url!, statusCode: limited ? 429 : 200, httpVersion: nil,
                                           headerFields: ["Content-Type": "application/json"])!
            return (response, Data((limited ? #"{"error":{"type":"usage_limit_reached"}}"# : "{}").utf8))
        }
        let result = try await postToGateway(service: service, stickyKey: "shared", body: body)
        XCTAssertEqual(result.statusCode, 200)
        XCTAssertEqual(queue.sync { attempts }, ["Bearer token-a", "Bearer token-b"])
        let traffic = service.trafficSnapshot()
        XCTAssertEqual(traffic.exhausted, ["a"])
        XCTAssertNil(traffic.failures["a"])
        XCTAssertFalse(traffic.permitsAutomaticUse("a"))
        XCTAssertTrue(GatewayTraffic(failures: ["a": 400]).permitsAutomaticUse("a"))
        for code in [401, 403, 429, 502] {
            XCTAssertFalse(GatewayTraffic(failures: ["a": code]).permitsAutomaticUse("a"))
        }
        XCTAssertEqual(service.stickyBindingsSnapshot().first?.accountID, "b")
    }

    func testQuotaReranksOnNextUserTurnButNotToolResultsOrRetries() async throws {
        let service = makeService()
        func publish(_ usedA: Double, _ usedB: Double, manual: [String] = []) {
            let a = primaryQuotaReserveAccount("a", used: usedA)
            let b = primaryQuotaReserveAccount("b", used: usedB, active: false)
            service.updateState(accounts: [a,b], quotaSortSettings: .init(), accountUsageMode: .aggregateGateway,
                                loginPolicy: .init(manualOrder: manual))
        }
        MockURLProtocol.handler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data("{}".utf8))
        }
        let first = #"{"input":[{"role":"user","content":"start"}]}"#
        let tool = #"{"input":[{"role":"user","content":"start"},{"type":"function_call_output","call_id":"t","output":"ok"}]}"#
        let next = #"{"input":[{"role":"user","content":"start"},{"role":"assistant","content":"ok"},{"role":"user","content":"continue"}]}"#
        func check(_ body: String, _ turn: String?, _ expected: String, thread: String = "task") async throws {
            let result = try await postToGateway(service: service, stickyKey: thread, body: body, turnID: turn)
            XCTAssertEqual(result.statusCode, 200)
            XCTAssertEqual(service.stickyBindingsSnapshot().first { $0.threadID == thread }?.accountID, expected)
        }
        publish(80,10)
        try await check(first, "one", "b")
        publish(5,60)
        try await check(first, "one", "b")
        try await check(tool, nil, "b")
        try await check(first, "other", "a", thread: "second")
        try await check(next, "two", "a")
        publish(5,60,manual:["b","a"])
        try await check(tool, "two", "a")
        try await check(#"{"input":"continue","previous_response_id":"private"}"#, "three", "a")
        try await check(next, "four", "b")
        publish(5,100,manual:["b","a"])
        try await check(tool, "four", "a")
    }

    func testManualOrderChoosesNewTurnsAndSkipsReservedAccounts() async throws {
        let service = makeService()
        let a = primaryQuotaReserveAccount("a", used: 80)
        let b = primaryQuotaReserveAccount("b", used: 10, active: false)
        func publish(_ preferred: String, _ held: Set<String> = []) {
            var first = a, second = b
            first.isActive = preferred == "a"
            second.isActive = preferred == "b"
            first.primaryUsedPercent = held.contains("a") ? 95 : 80
            service.updateState(accounts: [first, second], quotaSortSettings: .init(), accountUsageMode: .aggregateGateway,
                                reserveActiveAccountQuota: true, loginPolicy: .init(manualOrder: [preferred], reservedIDs: held))
        }
        let body = #"{"model":"gpt-5.5","input":[{"role":"user","content":"first turn"},{"type":"function_call","call_id":"call-1","name":"test","arguments":"{}"},{"type":"function_call_output","call_id":"call-1","output":"result"},{"role":"user","content":"continue"}]}"#
        let original = try Self.jsonObject(Data(body.utf8))
        let expected = try XCTUnwrap(original["input"] as? NSArray)
        MockURLProtocol.handler = { request in
            let actual = try Self.gatewayTestBody(request)
            XCTAssertEqual(actual["input"] as? NSArray, expected)
            XCTAssertEqual(actual["model"] as? String, "gpt-5.5")
            let thread = request.value(forHTTPHeaderField: "session_id") ?? ""
            let login = request.value(forHTTPHeaderField: "authorization") ?? ""
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data((thread + "/" + login).utf8))
        }
        func check(_ thread: String, _ id: String) async throws {
            let result = try await postToGateway(service: service, stickyKey: thread, body: body)
            XCTAssertEqual(result.body, thread + "/Bearer token-" + id)
        }
        publish("a")
        try await check("shared", "a")
        publish("b")
        try await check("shared", "b")
        try await check("new", "b")
        publish("b", ["a"])
        try await check("shared", "b")
        XCTAssertThrowsError(try service.routedWebSocketPayloadForTesting(Data(#"{"type":"response.create"}"#.utf8), accountID: "a"))
        publish("a")
        try await check("shared", "a")
        try await check("later", "a")
    }

    func testAggregatePrimaryQuotaReserveDefaultsOffAndCanBeToggledWithoutRestart() async throws {
        let service = self.makeService()
        let active = self.primaryQuotaReserveAccount("active")
        let exhausted = self.primaryQuotaReserveAccount("exhausted", used: 100, active: false)
        let observedQueue = DispatchQueue(label: "primary-quota-reserve.toggle")
        var upstreamCalls = 0
        MockURLProtocol.handler = { request in
            observedQueue.sync { upstreamCalls += 1 }
            XCTAssertEqual(request.value(forHTTPHeaderField: "authorization"), "Bearer token-active")
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
        }
        service.updateState(accounts: [active, exhausted], quotaSortSettings: .init(), accountUsageMode: .aggregateGateway)
        let body = #"{"model":"original","input":[]}"#
        let initial = try await self.postToGateway(service: service, stickyKey: "reserve-toggle", body: body)
        XCTAssertEqual(initial.statusCode, 200)
        for enabled in [true, false] {
            service.updateState(accounts: [active, exhausted], quotaSortSettings: .init(), accountUsageMode: .aggregateGateway,
                reserveActiveAccountQuota: enabled)
            let response = try await self.postToGateway(service: service, stickyKey: "reserve-toggle", body: body)
            XCTAssertEqual(response.statusCode, enabled ? 429 : 200)
        }
        XCTAssertEqual(observedQueue.sync { upstreamCalls }, 2)
    }

    func testAggregatePrimaryQuotaReserveCannotBeBypassedByStickyBinding() async throws {
        let service = self.makeService()
        let active = self.primaryQuotaReserveAccount("active")
        let spare = self.primaryQuotaReserveAccount("spare", used: 40, active: false)
        let observedQueue = DispatchQueue(label: "primary-quota-reserve.sticky")
        var forwardedAccounts: [String] = []
        MockURLProtocol.handler = { request in
            observedQueue.sync { forwardedAccounts.append(request.value(forHTTPHeaderField: "authorization") ?? "") }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
        }
        let body = #"{"model":"original","input":[]}"#
        service.updateState(accounts: [active], quotaSortSettings: .init(), accountUsageMode: .aggregateGateway)
        _ = try await self.postToGateway(service: service, stickyKey: "reserve-sticky", body: body)
        for enabled in [false, true] {
            service.updateState(accounts: [active, spare], quotaSortSettings: .init(), accountUsageMode: .aggregateGateway,
                reserveActiveAccountQuota: enabled)
            let response = try await self.postToGateway(service: service, stickyKey: "reserve-sticky", body: body)
            XCTAssertEqual(response.statusCode, 200)
        }
        XCTAssertEqual(observedQueue.sync { forwardedAccounts }, ["Bearer token-active", "Bearer token-active", "Bearer token-spare"])
        XCTAssertEqual(service.stickyBindingsSnapshot().first?.accountID, "spare")
    }

    func testPrimaryQuotaReserveAppliesOnlyToActiveFiveHourAggregateAccountAtThreshold() async throws {
        let cases: [(Double, Bool, Int?, CodexBarOpenAIAccountUsageMode, Int)] = [
            (94.9, true, 18_000, .aggregateGateway, 200),
            (95, true, 18_000, .aggregateGateway, 429),
            (99, true, 18_000, .aggregateGateway, 429),
            (95, false, 18_000, .aggregateGateway, 200),
            (95, true, 604_800, .aggregateGateway, 200),
            (95, true, nil, .aggregateGateway, 200),
            (95, true, 18_000, .switchAccount, 200),
        ]
        for (used, active, window, mode, expectedStatus) in cases {
            let service = self.makeService()
            let account = self.primaryQuotaReserveAccount("target", used: used, active: active, window: window)
            service.updateState(accounts: [account], quotaSortSettings: .init(), accountUsageMode: mode,
                reserveActiveAccountQuota: true)
            MockURLProtocol.handler = { request in
                XCTAssertEqual(expectedStatus, 200, "A reserved account must not receive an upstream request")
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
            }
            let result = try await self.postToGateway(service: service, stickyKey: "threshold", body: #"{"model":"original","input":[]}"#)
            XCTAssertEqual(result.statusCode, expectedStatus, "used=\(used), active=\(active), window=\(String(describing: window)), mode=\(mode)")
        }
    }

    func testPrimaryQuotaReserveDoesNotInterruptAlreadyDispatchedHTTPRequest() async throws {
        let service = self.makeService()
        let account = self.primaryQuotaReserveAccount("active")
        service.updateState(accounts: [account], quotaSortSettings: .init(), accountUsageMode: .aggregateGateway)
        MockURLProtocol.handler = { request in
            // 开关在请求已到达上游后启用；本次响应仍应正常交付，下一次请求才会被拦截。
            service.updateState(accounts: [account], quotaSortSettings: .init(), accountUsageMode: .aggregateGateway,
                reserveActiveAccountQuota: true)
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("already-running".utf8))
        }
        let body = #"{"model":"original","input":[]}"#
        let running = try await self.postToGateway(service: service, stickyKey: "running", body: body)
        XCTAssertEqual(running.statusCode, 200)
        XCTAssertEqual(running.body, "already-running")
        let next = try await self.postToGateway(service: service, stickyKey: "running", body: body)
        XCTAssertEqual(next.statusCode, 429)
    }

    func testCustomPrimaryQuotaReserveUsesConfiguredRemainingPercentageAndPreservesScope() async throws {
        let cases: [(Double, Bool, Int?, CodexBarOpenAIAccountUsageMode, Bool, Int, Int)] = [
            (79.9, true, 18_000, .aggregateGateway, true, 20, 200),
            (80, true, 18_000, .aggregateGateway, true, 20, 429),
            (85, true, 18_000, .aggregateGateway, true, 20, 429),
            (85, true, 18_000, .aggregateGateway, false, 20, 200),
            (85, false, 18_000, .aggregateGateway, true, 20, 200),
            (85, true, 604_800, .aggregateGateway, true, 20, 200),
            (85, true, nil, .aggregateGateway, true, 20, 200),
            (85, true, 18_000, .switchAccount, true, 20, 200),
            (98.9, true, 18_000, .aggregateGateway, true, -10, 200),
            (99, true, 18_000, .aggregateGateway, true, -10, 429),
            (0, true, 18_000, .aggregateGateway, true, 150, 429),
        ]
        for (used, active, window, mode, enabled, percent, expectedStatus) in cases {
            let service = self.makeService()
            let account = self.primaryQuotaReserveAccount("custom", used: used, active: active, window: window)
            service.updateState(accounts: [account], quotaSortSettings: .init(), accountUsageMode: mode,
                reserveActiveAccountQuota: enabled, reserveActiveAccountQuotaPercent: percent)
            MockURLProtocol.handler = { request in
                XCTAssertEqual(expectedStatus, 200, "A reserved account must not receive an upstream request")
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
            }
            let result = try await self.postToGateway(service: service, stickyKey: "custom-threshold", body: #"{"model":"original","input":[]}"#)
            XCTAssertEqual(result.statusCode, expectedStatus, "used=\(used), active=\(active), window=\(String(describing: window)), mode=\(mode), enabled=\(enabled), percent=\(percent)")
        }
    }

    func testCustomPrimaryQuotaReserveCannotBeBypassedByExistingStickyBinding() async throws {
        let service = self.makeService()
        let active = self.primaryQuotaReserveAccount("active", used: 85)
        let spare = self.primaryQuotaReserveAccount("spare", used: 40, active: false)
        let observedQueue = DispatchQueue(label: "primary-quota-reserve.custom-sticky")
        var forwardedAccounts: [String] = []
        MockURLProtocol.handler = { request in
            observedQueue.sync { forwardedAccounts.append(request.value(forHTTPHeaderField: "authorization") ?? "") }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
        }
        let body = #"{"model":"original","input":[]}"#
        service.updateState(accounts: [active], quotaSortSettings: .init(), accountUsageMode: .aggregateGateway,
            reserveActiveAccountQuota: true, reserveActiveAccountQuotaPercent: 5)
        let initial = try await self.postToGateway(service: service, stickyKey: "custom-reserve-sticky", body: body)
        XCTAssertEqual(initial.statusCode, 200)
        service.updateState(accounts: [active, spare], quotaSortSettings: .init(), accountUsageMode: .aggregateGateway,
            reserveActiveAccountQuota: true, reserveActiveAccountQuotaPercent: 20)
        let afterIncrease = try await self.postToGateway(service: service, stickyKey: "custom-reserve-sticky", body: body)
        XCTAssertEqual(afterIncrease.statusCode, 200)
        XCTAssertEqual(observedQueue.sync { forwardedAccounts }, ["Bearer token-active", "Bearer token-spare"])
        XCTAssertEqual(service.stickyBindingsSnapshot().first?.accountID, "spare")
    }

    func testPrimaryQuotaReserveChecksExistingWebSocketOnEveryNewResponse() throws {
        let service = self.makeService()
        var account = self.primaryQuotaReserveAccount("active", used: 94)
        let request = Data(#"{"type":"response.create","model":"original","input":[]}"#.utf8)
        service.updateState(accounts: [account], quotaSortSettings: .init(), accountUsageMode: .aggregateGateway,
            reserveActiveAccountQuota: true)
        XCTAssertEqual(try service.routedWebSocketPayloadForTesting(request, accountID: "active"), request)

        account.primaryUsedPercent = 95
        service.updateState(accounts: [account], quotaSortSettings: .init(), accountUsageMode: .aggregateGateway,
            reserveActiveAccountQuota: true)
        XCTAssertThrowsError(try service.routedWebSocketPayloadForTesting(request, accountID: "active")) {
            XCTAssertEqual($0 as? OpenAIAccountGatewayQuotaReserveError, .activePrimaryQuotaReserved(reservePercent: 5))
        }
        let cancel = Data(#"{"type":"response.cancel","response_id":"already-running"}"#.utf8)
        XCTAssertEqual(try service.routedWebSocketPayloadForTesting(cancel, accountID: "active"), cancel)
        let event = try Self.jsonObject(OpenAIAccountGatewayQuotaReserveError.activePrimaryQuotaReserved(reservePercent: 5).eventData)
        XCTAssertEqual((event["error"] as? [String: Any])?["code"] as? String, "codexbar_primary_quota_reserved")

        service.updateState(accounts: [account], quotaSortSettings: .init(), accountUsageMode: .aggregateGateway,
            reserveActiveAccountQuota: false)
        XCTAssertEqual(try service.routedWebSocketPayloadForTesting(request, accountID: "active"), request)
    }

    func testExistingWebSocketUsesUpdatedReservePercentageWithoutInterruptingControlMessages() throws {
        let service = self.makeService()
        let account = self.primaryQuotaReserveAccount("active", used: 85)
        let request = Data(#"{"type":"response.create","model":"original","input":[]}"#.utf8)
        let cancel = Data(#"{"type":"response.cancel","response_id":"already-running"}"#.utf8)
        service.updateState(accounts: [account], quotaSortSettings: .init(), accountUsageMode: .aggregateGateway,
            reserveActiveAccountQuota: true, reserveActiveAccountQuotaPercent: 5)
        XCTAssertEqual(try service.routedWebSocketPayloadForTesting(request, accountID: "active"), request)

        for percent in [20, 10, 20] {
            service.updateState(accounts: [account], quotaSortSettings: .init(), accountUsageMode: .aggregateGateway,
                reserveActiveAccountQuota: true, reserveActiveAccountQuotaPercent: percent)
            if percent == 20 {
                XCTAssertThrowsError(try service.routedWebSocketPayloadForTesting(request, accountID: "active")) {
                    let error = $0 as? OpenAIAccountGatewayQuotaReserveError
                    XCTAssertEqual(error, .activePrimaryQuotaReserved(reservePercent: 20))
                    XCTAssertTrue(error?.errorDescription?.contains("last 20%") == true)
                    guard let data = error?.eventData,
                          let event = try? Self.jsonObject(data),
                          let errorObject = event["error"] as? [String: Any] else {
                        return XCTFail("The quota error must carry a valid JSON event")
                    }
                    XCTAssertEqual(errorObject["code"] as? String, "codexbar_primary_quota_reserved")
                    XCTAssertTrue((errorObject["message"] as? String)?.contains("last 20%") == true)
                }
            } else {
                XCTAssertEqual(try service.routedWebSocketPayloadForTesting(request, accountID: "active"), request)
            }
            XCTAssertEqual(try service.routedWebSocketPayloadForTesting(cancel, accountID: "active"), cancel)
        }
    }

    func testPrimaryQuotaReserveWebSocketLeavesOtherAccountsAndWindowsAvailable() throws {
        let service = self.makeService()
        let request = Data(#"{"type":"response.create","model":"original","input":[]}"#.utf8)
        let cases: [(Bool, Int?, CodexBarOpenAIAccountUsageMode)] = [
            (false, 18_000, .aggregateGateway), (true, nil, .aggregateGateway),
            (true, 604_800, .aggregateGateway), (true, 18_000, .switchAccount),
        ]
        for (active, window, mode) in cases {
            let account = self.primaryQuotaReserveAccount("account", active: active, window: window)
            service.updateState(accounts: [account], quotaSortSettings: .init(), accountUsageMode: mode,
                reserveActiveAccountQuota: true)
            XCTAssertEqual(try service.routedWebSocketPayloadForTesting(request, accountID: "account"), request)
        }
    }

    private func primaryQuotaReserveAccount(_ id: String, used: Double = 95, active: Bool = true, window: Int? = 18_000) -> TokenAccount {
        var account = self.routingTestAccount(id)
        account.isActive = active
        account.primaryUsedPercent = used
        account.primaryLimitWindowSeconds = window
        return account
    }

    func testResponsesPreserveCallerSelectedModelAndCurrentAccount() async throws {
        let service = self.makeService()
        var active = self.routingTestAccount("active")
        active.isActive = true
        active.lunaReserveUsedPercent = 100
        var other = self.routingTestAccount("other")
        other.lunaReserveUsedPercent = 0
        service.updateState(accounts: [active, other], quotaSortSettings: .init(), accountUsageMode: .switchAccount)
        let observedQueue = DispatchQueue(label: "models.responses")
        var observedModels: [String] = []
        let models = ["gpt-6.1-sol", "gpt-reserve", "caller-model"]
        MockURLProtocol.handler = { request in
            let body = try Self.gatewayTestBody(request)
            XCTAssertEqual(request.value(forHTTPHeaderField: "authorization"), "Bearer token-active")
            XCTAssertEqual(body["service_tier"] as? String, "priority")
            XCTAssertEqual((body["reasoning"] as? [String: Any])?["effort"] as? String, "ultra")
            observedQueue.sync { observedModels.append(body["model"] as? String ?? "") }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
        }
        for model in models {
            let body = #"{"model":"\#(model)","input":[],"service_tier":"priority","reasoning":{"effort":"ultra"}}"#
            let response = try await self.postToGateway(service: service, stickyKey: "selected-model", body: body)
            XCTAssertEqual(response.statusCode, 200)
        }
        XCTAssertEqual(observedQueue.sync { observedModels }, models)
    }

    func testCompactPreservesCallerSelectedModel() async throws {
        let service = self.makeService()
        var active = self.routingTestAccount("active")
        active.isActive = true
        active.lunaReserveUsedPercent = 0
        service.updateState(accounts: [active], quotaSortSettings: .init(), accountUsageMode: .aggregateGateway)
        let observedQueue = DispatchQueue(label: "models.compact")
        var observedModels: [String] = []
        let models = ["gpt-6.1-sol", "gpt-reserve", "caller-model"]
        MockURLProtocol.handler = { request in
            let body = try Self.gatewayTestBody(request)
            XCTAssertEqual(request.url?.absoluteString, "https://example.invalid/v1/responses/compact")
            observedQueue.sync { observedModels.append(body["model"] as? String ?? "") }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
        }
        for model in models {
            let body = #"{"model":"\#(model)","input":[],"instructions":"compact"}"#
            let response = try await self.postToGateway(service: service, path: "/v1/responses/compact",
                stickyKey: "selected-model", body: body)
            XCTAssertEqual(response.statusCode, 200)
        }
        XCTAssertEqual(observedQueue.sync { observedModels }, models)
    }

    func testWebSocketPreservesCallerPayloadAcrossQuotaUpdates() throws {
        let service = self.makeService()
        var account = self.routingTestAccount("active")
        account.isActive = true
        let payloads = [
            #"{"type":"response.create","model":"gpt-6.1-sol","service_tier":"priority","reasoning":{"effort":"ultra"}}"#,
            #"{"type":"response.create","model":"gpt-reserve","reasoning":{"effort":"high"}}"#,
            #"{"type":"response.create","model":"caller-model","response":{"model":"nested-model","service_tier":"priority"}}"#,
            #"{"type":"response.cancel","response_id":"already-running"}"#,
        ].map { Data($0.utf8) }
        for reserveUsed in [0.0, 100.0] {
            account.lunaReserveUsedPercent = reserveUsed
            service.updateState(accounts: [account], quotaSortSettings: .init(), accountUsageMode: .aggregateGateway)
            for payload in payloads {
                XCTAssertEqual(try service.routedWebSocketPayloadForTesting(payload, accountID: "active"), payload)
            }
        }
    }

    private func routingTestAccount(_ id: String) -> TokenAccount {
        self.makeGatewayAccount(email: "\(id)@example.com", accountId: id, openAIAccountId: "remote-\(id)",
            accessToken: "token-\(id)", refreshToken: "refresh-\(id)", idToken: "id-\(id)", planType: "pro")
    }

    private static func gatewayTestBody(_ request: URLRequest) throws -> [String: Any] {
        let data = request.httpBody ?? (URLProtocol.property(forKey: OpenAIAccountGatewayService.mockRequestBodyPropertyKey,
            in: request) as? Data) ?? Data()
        return try self.jsonObject(data)
    }

    private static func jsonObject(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func postToGateway(
        service: OpenAIAccountGatewayService,
        path: String = "/v1/responses",
        stickyKey: String,
        body: String,
        contentType: String = "application/json",
        turnID: String? = nil
    ) async throws -> (statusCode: Int, body: String) {
        let request = try XCTUnwrap(
            service.parseRequestForTesting(
                from: self.rawRequest(
                    lines: [
                        "POST \(path) HTTP/1.1",
                        "Host: 127.0.0.1:1456",
                        "Content-Type: \(contentType)",
                        "Authorization: Bearer \(OpenAIAccountGatewayConfiguration.apiKey)",
                        "chatgpt-account-id: local-placeholder",
                        "session_id: \(stickyKey)",
                        "Content-Length: \(Data(body.utf8).count)",
                        "Connection: close",
                    ] + (turnID.map { ["x-codex-turn-metadata: {\"turn_id\":\"\($0)\"}"] } ?? []),
                    body: body
                )
            )
        )

        let response = try await service.postResponsesProbeForTesting(request: request)
        return (response.statusCode, String(data: response.body, encoding: .utf8) ?? "")
    }

    private func postToRunningGateway(
        port: UInt16,
        path: String = "/v1/responses",
        stickyKey: String,
        body: String
    ) async throws -> (statusCode: Int, body: String) {
        let session = URLSession(configuration: .ephemeral)
        let url = URL(string: "http://127.0.0.1:\(port)\(path)")!

        var lastError: Error?
        for _ in 0..<20 {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.httpBody = Data(body.utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(OpenAIAccountGatewayConfiguration.apiKey)", forHTTPHeaderField: "Authorization")
            request.setValue("local-placeholder", forHTTPHeaderField: "chatgpt-account-id")
            request.setValue(stickyKey, forHTTPHeaderField: "session_id")

            do {
                let (data, response) = try await session.data(for: request)
                let httpResponse = try XCTUnwrap(response as? HTTPURLResponse)
                return (httpResponse.statusCode, String(data: data, encoding: .utf8) ?? "")
            } catch {
                lastError = error
                try await Task.sleep(nanoseconds: 50_000_000)
            }
        }

        throw try XCTUnwrap(lastError)
    }

    private func rawRequest(lines: [String], body: String = "") -> Data {
        var text = lines.joined(separator: "\r\n")
        text += "\r\n\r\n"
        text += body
        return Data(text.utf8)
    }

    private func makeService(
        upstreamTransportConfiguration: OpenAIAccountGatewayUpstreamTransportConfiguration = .live,
        imagesUpstreamTransportConfiguration: OpenAIAccountGatewayUpstreamTransportConfiguration = .liveImages,
        runtimeConfiguration: OpenAIAccountGatewayRuntimeConfiguration = .init(
            host: "127.0.0.1",
            port: 1456,
            upstreamResponsesURL: URL(string: "https://example.invalid/v1/responses")!,
            upstreamResponsesCompactURL: URL(string: "https://example.invalid/v1/responses/compact")!,
            upstreamImagesGenerationsURL: URL(string: "https://example.invalid/v1/images/generations")!,
            upstreamImagesEditsURL: URL(string: "https://example.invalid/v1/images/edits")!
        ),
        routeJournalStore: OpenAIAggregateRouteJournalStoring = OpenAIAggregateRouteJournalStore(
            fileURL: CodexPaths.openAIGatewayRouteJournalURL
        ),
        diagnosticsReporter: @escaping (OpenAIAccountGatewayUpstreamFailureDiagnostic) -> Void = { _ in }
    ) -> OpenAIAccountGatewayService {
        OpenAIAccountGatewayService(
            urlSession: self.makeMockSession(),
            imagesURLSession: self.makeMockSession(),
            upstreamTransportConfiguration: upstreamTransportConfiguration,
            imagesUpstreamTransportConfiguration: imagesUpstreamTransportConfiguration,
            runtimeConfiguration: runtimeConfiguration,
            routeJournalStore: routeJournalStore,
            diagnosticsReporter: diagnosticsReporter
        )
    }

    private func makeWebSocketUpgradeRequest(stickyKey: String) -> Data {
        self.rawRequest(
            lines: [
                "GET /v1/responses HTTP/1.1",
                "Host: 127.0.0.1:1456",
                "Connection: Upgrade",
                "Upgrade: websocket",
                "Sec-WebSocket-Version: 13",
                "Sec-WebSocket-Key: dGVzdC1jb2RleGJhcg==",
                "session_id: \(stickyKey)",
            ]
        )
    }

    private func makeGatewayAccount(
        email: String,
        accountId: String,
        openAIAccountId: String,
        accessToken: String,
        refreshToken: String,
        idToken: String,
        planType: String,
        primaryUsedPercent: Double = 10,
        secondaryUsedPercent: Double = 10,
        primaryResetAt: Date? = nil,
        secondaryResetAt: Date? = nil,
        isActive: Bool = false
    ) -> TokenAccount {
        TokenAccount(
            email: email,
            accountId: accountId,
            openAIAccountId: openAIAccountId,
            accessToken: accessToken,
            refreshToken: refreshToken,
            idToken: idToken,
            planType: planType,
            primaryUsedPercent: primaryUsedPercent,
            secondaryUsedPercent: secondaryUsedPercent,
            primaryResetAt: primaryResetAt,
            secondaryResetAt: secondaryResetAt,
            isActive: isActive
        )
    }

    private func makeTransportConfiguration(
        requestTimeout: TimeInterval = 30,
        resourceTimeout: TimeInterval = 120,
        webSocketReadyBudget: TimeInterval = 8,
        waitsForConnectivity: Bool = false,
        proxyResolutionMode: OpenAIAccountGatewayUpstreamProxyResolutionMode = .loopbackProxySafe,
        snapshot: OpenAIAccountGatewaySystemProxySnapshot? = nil
    ) -> OpenAIAccountGatewayUpstreamTransportConfiguration {
        OpenAIAccountGatewayUpstreamTransportConfiguration(
            requestTimeout: requestTimeout,
            resourceTimeout: resourceTimeout,
            webSocketReadyBudget: webSocketReadyBudget,
            waitsForConnectivity: waitsForConnectivity,
            proxyResolutionMode: proxyResolutionMode,
            proxySnapshotProvider: { snapshot }
        )
    }

    private func makeProxySnapshot(
        httpHost: String? = nil,
        httpPort: Int? = nil,
        httpsHost: String? = nil,
        httpsPort: Int? = nil,
        socksHost: String? = nil,
        socksPort: Int? = nil
    ) -> OpenAIAccountGatewaySystemProxySnapshot? {
        let http = self.makeProxyEndpoint(kind: "http", host: httpHost, port: httpPort)
        let https = self.makeProxyEndpoint(kind: "https", host: httpsHost, port: httpsPort)
        let socks = self.makeProxyEndpoint(kind: "socks", host: socksHost, port: socksPort)
        if http == nil, https == nil, socks == nil {
            return nil
        }
        return OpenAIAccountGatewaySystemProxySnapshot(http: http, https: https, socks: socks)
    }

    private func makeProxyEndpoint(
        kind: String,
        host: String?,
        port: Int?
    ) -> OpenAIAccountGatewaySystemProxyEndpoint? {
        guard let host, host.isEmpty == false,
              let port, port > 0 else {
            return nil
        }
        return OpenAIAccountGatewaySystemProxyEndpoint(kind: kind, host: host, port: port)
    }

    private func assertNormalizedBody(
        _ body: [String: Any],
        expectedText: String,
        expectedServiceTier: String
    ) {
        XCTAssertEqual(body["model"] as? String, "gpt-5.5")
        XCTAssertEqual(body["service_tier"] as? String, expectedServiceTier)
        XCTAssertEqual(body["store"] as? Bool, false)
        XCTAssertEqual(body["stream"] as? Bool, true)
        XCTAssertEqual(body["instructions"] as? String, "")
        XCTAssertEqual(body["parallel_tool_calls"] as? Bool, false)
        XCTAssertNil(body["max_output_tokens"])
        XCTAssertNil(body["temperature"])
        XCTAssertNil(body["top_p"])

        let tools = body["tools"] as? [Any]
        XCTAssertEqual(tools?.count, 0)

        let includes = body["include"] as? [String]
        XCTAssertEqual(includes, ["reasoning.encrypted_content"])

        let text = (((body["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])?.first?["text"] as? String)
        XCTAssertEqual(text, expectedText)
    }

    private func assertCompactBody(
        _ body: [String: Any],
        expectedText: String,
        expectedPreviousResponseID: String? = nil
    ) {
        XCTAssertEqual(body["model"] as? String, "gpt-5.5")
        XCTAssertEqual(body["instructions"] as? String, "")
        XCTAssertNil(body["service_tier"])
        XCTAssertNil(body["prompt_cache_key"])
        XCTAssertNil(body["metadata"])
        XCTAssertNil(body["reasoning"])
        XCTAssertNil(body["store"])
        XCTAssertNil(body["stream"])
        XCTAssertNil(body["include"])
        XCTAssertNil(body["tools"])
        XCTAssertNil(body["parallel_tool_calls"])
        XCTAssertNil(body["max_output_tokens"])
        XCTAssertNil(body["temperature"])
        XCTAssertNil(body["top_p"])
        if let expectedPreviousResponseID {
            XCTAssertEqual(body["previous_response_id"] as? String, expectedPreviousResponseID)
        } else {
            XCTAssertNil(body["previous_response_id"])
        }

        let text = (((body["input"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])?.first?["text"] as? String)
        XCTAssertEqual(text, expectedText)
    }
}

private struct RecordedHTTPRequest: Equatable {
    let path: String
    let body: Data
}

private final class LocalHTTPResponseServer {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "LocalHTTPResponseServer.queue")
    private let responseData: Data
    private let contentType: String

    private(set) var port: UInt16 = 0
    private var recordedRequests: [RecordedHTTPRequest] = []

    var requests: [RecordedHTTPRequest] {
        self.queue.sync { self.recordedRequests }
    }

    init(
        statusCode: Int,
        contentType: String,
        responseBody: String
    ) throws {
        self.responseData = Data(responseBody.utf8)
        self.contentType = contentType
        self.listener = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        var startupError: Error?

        self.listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.port = self?.listener.port?.rawValue ?? 0
                ready.signal()
            case .failed(let error):
                startupError = error
                ready.signal()
            default:
                break
            }
        }
        self.listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection: connection, statusCode: statusCode)
        }
        self.listener.start(queue: self.queue)
        ready.wait()
        if let startupError {
            throw startupError
        }
    }

    func stop() {
        self.listener.cancel()
    }

    func url(path: String) -> URL {
        URL(string: "http://127.0.0.1:\(self.port)\(path)")!
    }

    private func handle(connection: NWConnection, statusCode: Int) {
        connection.start(queue: self.queue)
        self.receive(on: connection, buffer: Data(), statusCode: statusCode)
    }

    private func receive(
        on connection: NWConnection,
        buffer: Data,
        statusCode: Int
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if error != nil {
                connection.cancel()
                return
            }

            var combined = buffer
            if let data {
                combined.append(data)
            }

            if let request = self.parseRequest(from: combined) {
                self.recordedRequests.append(request)
                let header = [
                    "HTTP/1.1 \(statusCode) OK",
                    "Content-Type: \(self.contentType)",
                    "Content-Length: \(self.responseData.count)",
                    "Connection: close",
                    "",
                    "",
                ].joined(separator: "\r\n")
                connection.send(
                    content: Data(header.utf8) + self.responseData,
                    completion: .contentProcessed { _ in
                        connection.cancel()
                    }
                )
                return
            }

            if isComplete {
                connection.cancel()
                return
            }

            self.receive(on: connection, buffer: combined, statusCode: statusCode)
        }
    }

    private func parseRequest(from data: Data) -> RecordedHTTPRequest? {
        let delimiter = Data("\r\n\r\n".utf8)
        guard let headerRange = data.range(of: delimiter),
              let headerText = String(data: data.subdata(in: 0..<headerRange.lowerBound), encoding: .utf8) else {
            return nil
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let requestParts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard requestParts.count >= 2 else { return nil }

        var contentLength = 0
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            if parts[0].lowercased() == "content-length" {
                contentLength = Int(parts[1].trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            }
        }

        let bodyOffset = headerRange.upperBound
        guard data.count >= bodyOffset + contentLength else {
            return nil
        }

        return RecordedHTTPRequest(
            path: String(requestParts[1]),
            body: data.subdata(in: bodyOffset..<(bodyOffset + contentLength))
        )
    }
}

private final class RejectingHTTPProxyServer {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "RejectingHTTPProxyServer.queue")

    private(set) var port: UInt16 = 0
    private var acceptedConnections = 0

    var connectionCount: Int {
        self.queue.sync { self.acceptedConnections }
    }

    init() throws {
        self.listener = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        var startupError: Error?

        self.listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.port = self?.listener.port?.rawValue ?? 0
                ready.signal()
            case .failed(let error):
                startupError = error
                ready.signal()
            default:
                break
            }
        }
        self.listener.newConnectionHandler = { [weak self] connection in
            self?.queue.async {
                self?.acceptedConnections += 1
                connection.start(queue: self?.queue ?? .main)
                connection.cancel()
            }
        }
        self.listener.start(queue: self.queue)
        ready.wait()
        if let startupError {
            throw startupError
        }
    }

    func stop() {
        self.listener.cancel()
    }
}

private struct ScriptedHTTPRequest: Equatable {
    let path: String
    let headers: [String: String]
    let body: Data
}

private enum ScriptedHTTPResponseAction {
    case partialThenClose
    case respond(statusCode: Int, contentType: String, body: Data)
    case closeAfterHeaders(statusCode: Int, contentType: String, declaredContentLength: Int)
}

private final class ScriptedLocalHTTPResponseServer {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ScriptedLocalHTTPResponseServer.queue")
    private let handler: (ScriptedHTTPRequest) -> ScriptedHTTPResponseAction

    private(set) var port: UInt16 = 0
    private var recordedRequests: [ScriptedHTTPRequest] = []

    var requests: [ScriptedHTTPRequest] {
        self.queue.sync { self.recordedRequests }
    }

    init(handler: @escaping (ScriptedHTTPRequest) -> ScriptedHTTPResponseAction) throws {
        self.handler = handler
        self.listener = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        var startupError: Error?

        self.listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.port = self?.listener.port?.rawValue ?? 0
                ready.signal()
            case .failed(let error):
                startupError = error
                ready.signal()
            default:
                break
            }
        }
        self.listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection: connection)
        }
        self.listener.start(queue: self.queue)
        ready.wait()
        if let startupError {
            throw startupError
        }
    }

    func stop() {
        self.listener.cancel()
    }

    func url(path: String) -> URL {
        URL(string: "http://127.0.0.1:\(self.port)\(path)")!
    }

    private func handle(connection: NWConnection) {
        connection.start(queue: self.queue)
        self.receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if error != nil {
                connection.cancel()
                return
            }

            var combined = buffer
            if let data {
                combined.append(data)
            }

            if let request = self.parseRequest(from: combined) {
                self.recordedRequests.append(request)
                self.send(self.handler(request), on: connection)
                return
            }

            if isComplete {
                connection.cancel()
                return
            }

            self.receive(on: connection, buffer: combined)
        }
    }

    private func send(_ action: ScriptedHTTPResponseAction, on connection: NWConnection) {
        let payload: Data
        switch action {
        case .partialThenClose:
            let part = Data("data: {\"type\":\"response.output_text.delta\",\"delta\":\"partial\"}\n\n".utf8)
            payload = self.httpResponseData(statusCode: 200, contentType: "text/event-stream",
                                            contentLength: part.count + 200, body: part)
            connection.send(content: payload, completion: .contentProcessed { _ in
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { connection.cancel() }
            })
            return
        case .respond(let statusCode, let contentType, let body):
            payload = self.httpResponseData(
                statusCode: statusCode,
                contentType: contentType,
                contentLength: body.count,
                body: body
            )
        case .closeAfterHeaders(let statusCode, let contentType, let declaredContentLength):
            payload = self.httpResponseData(
                statusCode: statusCode,
                contentType: contentType,
                contentLength: declaredContentLength,
                body: Data()
            )
        }

        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func httpResponseData(
        statusCode: Int,
        contentType: String,
        contentLength: Int,
        body: Data
    ) -> Data {
        let head = [
            "HTTP/1.1 \(statusCode) \(HTTPURLResponse.localizedString(forStatusCode: statusCode).capitalized)",
            "Content-Type: \(contentType)",
            "Content-Length: \(contentLength)",
            "Connection: close",
            "",
            "",
        ].joined(separator: "\r\n")
        return Data(head.utf8) + body
    }

    private func parseRequest(from data: Data) -> ScriptedHTTPRequest? {
        let delimiter = Data("\r\n\r\n".utf8)
        guard let headerRange = data.range(of: delimiter),
              let headerText = String(data: data.subdata(in: 0..<headerRange.lowerBound), encoding: .utf8) else {
            return nil
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let requestParts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard requestParts.count >= 2 else { return nil }

        var headers: [String: String] = [:]
        var contentLength = 0
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            let name = parts[0].lowercased()
            let value = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            headers[name] = value
            if name == "content-length" {
                contentLength = Int(value) ?? 0
            }
        }

        let bodyOffset = headerRange.upperBound
        guard data.count >= bodyOffset + contentLength else {
            return nil
        }

        return ScriptedHTTPRequest(
            path: String(requestParts[1]),
            headers: headers,
            body: data.subdata(in: bodyOffset..<(bodyOffset + contentLength))
        )
    }
}
