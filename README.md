# codexBarLite 1.0.2

Lite 是基于 [完整版本 Build 86](https://github.com/Alukardo/codexbar-ALK/releases/tag/v2.0.4-86) 的独立 macOS 菜单栏项目。上游为 [lizhelang/codexbar](https://github.com/lizhelang/codexbar)。

## 使用

- 点击「＋」登录 OpenAI 官方账号或连接模型服务商。支持多个中转站，每站可维护多个 API Key，保留 Responses 和 Chat Completions 协议适配、OpenRouter 及 DeepSeek 等预设。
- 选择「使用」切换账号，在请求目标下调整模型、推理强度、服务档位和上下文。自动调度只从官方账号中选择，关闭后恢复先前的手动目标。红灯可手动重试，自动调度期间手动按钮禁用。
- 运行中的旧会话可能继续消耗原供应商额度。保存工作后完全退出并重开 Codex 或集成版 ChatGPT，单独重启 CLI。HTTP 观测仅反映可见请求地址。旧线程转发依赖本机网关，请保持应用运行。
- 切换前确认所选服务可信，后续请求可能携带会话历史和工具结果。请勿分享含凭据的配置文件。

## 升级和回退

退出正在运行的完整版本，再把 DMG 中的 codexbar 拖入应用程序。两版共用应用标识、账号配置和一个 `~/.codex`。不要同时运行。需要恢复统计等功能时，退出 Lite，重新安装 Build 86。

Lite 不采集其他软件的用量，不连接其账号，也不运行历史用量分析、定时导出、设备同步或额度恢复后自动继续。旧版的账号和用量文件保留在本机。旧设置中的工具排序等字段保留用于兼容。菜单栏保留官方额度轮询，打开面板时检查路由状态与运行中的线程。

## 开发

使用 Xcode 打开 `codexbar.xcodeproj`，选择 codexbar 方案与 My Mac。此版本本地打包为 macOS 13+ Apple Silicon，使用 ad-hoc 签名，未经 Apple 公证。优先从本仓库 main 分支读取 release-feed/stable.json。读取失败、清单格式错误或缺少匹配安装包时才查询 GitHub Releases API。两条路径都校验 Lite 仓库地址、稳定版本和安装包摘要。

发布新版本时，先上传并核验正式版安装包，再更新 main 分支的稳定清单，确保版本、下载地址和 SHA-256 一致。清单仍然有效时，客户端不会另外查询 API。

保留 [MIT 许可证](LICENSE) 与 [第三方声明](THIRD_PARTY_NOTICES.md)。
