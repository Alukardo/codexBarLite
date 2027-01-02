# codexBarLite 1.0.11

A Codex-only macOS menu bar utility based on [Build 86](https://github.com/Alukardo/codexbar-ALK/releases/tag/v2.0.4-86) and [lizhelang/codexbar](https://github.com/lizhelang/codexbar). See [the Chinese guide](README.md).

Use + for an OpenAI account or a compatible provider. Multiple providers, keys, OpenRouter, Responses and Chat Completions remain supported. Automatic routing uses OpenAI accounts only. Turning it off restores the previous manual target. Existing sessions may still charge the previous provider. Restart Codex and any standalone CLI sessions after saving work. Only use providers you trust with conversation history and tool results.

In manual mode, green means the saved target is selected, even when idle. In automatic mode, green marks available accounts with session bindings, including after a turn completes. Gray means available and unbound. Orange indicates temporary rate limiting. Red indicates exhausted quota, a protected reserve or another unavailable state. Choose a completed session with an empty queue to unbind it without deleting history. Bindings expire after six idle hours and are rebuilt on subsequent requests after a gateway restart.

For HTTP streaming, new sessions and new user turns prefer the first available account in weighted quota order or saved manual order. Tool results, identified retries and requests that depend on private server state retain the existing account when available. The request account can differ from the login. When the base account reaches its five-hour reserve or runs out of quota, the login moves to an eligible account. Reserved quota remains protected until recovery. Pinning keeps the login stable. The gateway preserves client-supplied history, tool results and session IDs. Account-specific server state may be unavailable after a switch.

Automatic rotation preserves the pool model and each account’s manual preference. The menu shows the latest gateway request model when it differs from the default. On HTTP failover, the gateway drops a previous response reference only when the session, response ID and complete history prefix match. It keeps up to 128 in-memory digests for matching within six hours. Incremental requests may require the client to resend history.

Optional desktop continuation is off by default under Accounts and routing. Only verified quota failures seen by the pool and the original desktop thread qualify. The app checks the latest turn, queue, tool status, project, folder and permissions before asking the original thread to continue. It waits up to seven days. Turning it off cancels waiting checks. Check queued messages in the original thread. Uncertain submissions are never retried automatically. Automatic pool transport prefers HTTP streaming. An idle WebSocket can switch upstream accounts on a self-contained new user turn while keeping the client connected. When all eligible accounts are exhausted or at their reserve, the gateway returns HTTP 429 and protects the reserve.

Quit the full version before installing Lite. The two builds share an app identity, account storage and one `~/.codex`. Reinstall Build 86 to return to cross-tool monitoring, cost history, exports and device sync. Lite leaves existing monitoring files in place.

Open codexbar.xcodeproj in Xcode to build. Local package for Apple Silicon, macOS 13 or later, ad-hoc signed without notarization.

[MIT license](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md)

The updater reads release-feed/stable.json on main first and uses the GitHub Releases API only as a fallback. After publishing verified assets, refresh the manifest with the new version, URLs and SHA-256 digests.
