# codexBarLite 1.0.3

A Codex-only macOS menu bar utility based on [Build 86](https://github.com/Alukardo/codexbar-ALK/releases/tag/v2.0.4-86) and [lizhelang/codexbar](https://github.com/lizhelang/codexbar). See [the Chinese guide](README.md).

Use + for an OpenAI account or a compatible provider. Multiple providers, keys, OpenRouter, Responses and Chat Completions remain supported. Automatic routing uses OpenAI accounts only. Turning it off restores the previous manual target. Existing sessions may still charge the previous provider. Restart Codex and any standalone CLI sessions after saving work. Only use providers you trust with conversation history and tool results.

With an unpinned login, new sessions prefer the pool login. Existing sessions keep a usable binding. When the base account reaches its five-hour reserve or runs out of quota, the login moves to an eligible account. Reserved quota remains protected until recovery. Pinning keeps the login stable. The gateway preserves client-supplied history, tool results and session IDs. Account-specific server state may be unavailable after a switch.

Quit the full version before installing Lite. The two builds share an app identity, account storage and one `~/.codex`. Reinstall Build 86 to return to cross-tool monitoring, cost history, exports, device sync and automatic continuation. Lite leaves existing monitoring files in place.

Open codexbar.xcodeproj in Xcode to build. Local package for Apple Silicon, macOS 13 or later, ad-hoc signed without notarization.

[MIT license](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md)

The updater reads release-feed/stable.json on main first and uses the GitHub Releases API only as a fallback. After publishing verified assets, refresh the manifest with the new version, URLs and SHA-256 digests.
