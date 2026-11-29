# Floway vp_core 恢复开发记录

更新：2026-11-29。当前开发目录 `D:\FLVPcore`，分支 `vp_core`。本文件描述实际接入范围；与 10 月的交接记录冲突时，以这里为准。

**同日后续方向已调整为 Android 优先。** 最新实现、设备验收和 main 配置复用边界见 [Android 开发记录](android-development.md)。以下为首轮恢复开发的记录。

同日后续已完成 VPN 接管、快速切换与网络恢复实现，当前契约为 5。网络恢复已通过模拟器 Wi-Fi 断开重连、独立应用流量、DNS 与停止优先验收；真实 Wi-Fi/蜂窝互切待真机验证，下一项为统计口径。以下“契约 3”“VPN 未接入”等为首轮历史状态，不能覆盖 [最新记录](android-development.md)。

## 目标与来源

先把 main 上已经验证的界面迁入，让客户端开发能够独立向前推进，再逐步补齐平台接管、协议与交互。main 前端来源为 `f41bea76`，vp_core 分支起点为 `c241254`。本次没有合并 main 的 FlClash / mihomo 运行时，也没有引入 Go 构建链路。

Rust 依赖固定为 vp_core v1.7.10 / `c88e1a5754a6aa1884e608426f5d80652ecc0649`，由 Cargo.lock 锁定传递依赖。Rust 工具链固定为 1.100.0。`native/vendor/` 里的 1.1.0 P001/P002 源码保留用于历史追溯，已从宿主 Cargo patch 配置移除，不参与当前构建。

## 前端迁移范围

- 采用 main 的颜色与间距令牌、图标、交互组件、桌面侧栏、移动端悬浮导航和仪表盘布局。
- 页面入口统一为首页、代理、配置、信息、设置；移动端的信息页从设置进入。
- 节点页按策略组筛选与选择；配置页沿用 vp_core 已有的订阅、本地文件、手动配置业务，使用迁入后的通用视觉组件。
- 设置使用 main 的分组行样式，接入主题、强调色、端口、系统代理、TUN 和流量显示偏好。尚未实现的自动更新、备份等入口不显示成功占位行为。
- 信息页显示真实内核版本、运行状态、应用方式、当前连接数和最近的宿主操作记录。完整连接列表、原生日志检索、出口 IP 检测及 main 的高级设置/规则编辑页仍待接入。
- 应用名、图标及 Windows 可执行文件名统一为 Floway。Android 现有 applicationId / JNI 包名保持一致，避免本次更名破坏原生符号与通信。

这是一轮视觉与基础交互迁移，不是 main 所有功能的逐项移植。

## 客户端基础接口

调用链：`Flutter UI → FlvpClientStore → ClientController → CoreBridge → HostTransport → Rust Host → vp_core`。

- Windows 使用 JSONL 进程宿主；TUN 使用原有提权协助进程传输。
- Android 使用 MethodChannel → 前台服务 → JNI → 同一 Rust Host，复用相同请求与响应 envelope。
- `CoreCapabilities` 为能力声明提供类型边界，缺失或未知能力默认关闭。客户端只接受 `protocolVersion=1 / contractVersion=3`。
- 配置应用声明为 `restart-with-rollback`。现阶段不依赖上游 reload 对 DNS 等对象的更新语义；运行中修改先预检，再重启，失败恢复上一份有效快照。
- `RuntimeView` 统一界面状态：初始化、宿主不可用、运行中、配置应用中、停止与失败。能力和状态来自真实宿主，预览数据仍单独注入。
- `CoreBridge.events` 最多保留 100 条操作摘要，界面显示最近 25 条；成功的 status 轮询不挤占记录。摘要只包含操作、时间、耗时、结果和错误码，不保存配置正文、订阅 URL 或凭据。
- 原 `probe` 为运行中同步测速接口；最新 UI 已改用 `independentDelayTest` 声明的异步独立测速任务，可在未连接时测试、停止，且不回填策略组选择。上游每个目标超时 4 秒，默认目标可能再走一次备用目标；见 [Android 第 1–3 项验收](android-development.md)。
- 外观设置存储到独立文件，使用原子写入；不通过重启内核保存配色。vp_core 数据在应用支持目录的 `vp_core/` 子目录，与 main 的数据区分。

## 1.7.10 升级适配

rule-provider 编译接口由字符串转换成新 API 要求的字节内容。节点域名现在经 `default-nameserver` 引导解析，因此增加该字段的导入、持久化、验证和编译：显式配置优先；未提供时使用已有的 UDP nameserver。发给内核的 bootstrap 地址为裸 IPv4 / IPv4:port，避免上游忽略 `udp://` 前缀。仅有加密 nameserver 且未提供 bootstrap 时仍使用内核默认引导解析器。

本次没有扩大为全部上游协议支持。客户端目前继续接受 http、socks5、ss、vmess、vless、trojan、anytls、hysteria、hysteria2；其他协议与未接入字段继续按既有导入诊断处理。

## 已知限制与下一步

1. **Android 系统接管尚未接入。** 需要 VpnService、TUN FD 所有权、socket protect、网络切换和后台恢复。JNI 复用减少桥接工作，但不能代替这些系统生命周期工作。界面与能力声明均标明当前只有本地代理。
2. **Shadowsocks 原生 UDP 互通。** 前序对 v1.7.10 的协议测试已有失败样本。客户端不能通过 UI 补齐该数据面问题，等待上游修复后重新跑互通测试。
3. **DIRECT 与 DNS fallback 的时间预算冲突。** v1.7.10 的 `vp-protocol/src/consts.rs` 设置直连整体超时 2500 ms，而 `vp-dns` 单次 DNS 超时为 3000 ms。HTTP 入站和通用 TCP dispatch 会先取消解析，随后尝试代理；即使配置为 direct，也可能改走代理。本次本地测试确实收到 `WRONG_ADAPTIVE_PROXY` 而非直连响应。DNS 解析器本身通过 DIRECT probe 可以在约 3 秒后正确使用备用 DNS。该行为需要上游明确直连模式与自动回退语义，并调整时间预算。
4. Windows TUN 沿用既有接入与恢复逻辑，但本次没有开启真实 TUN、修改系统路由或验收 UAC 流程。休眠、断网、切网、宿主异常退出的整机测试仍需补齐。
5. 后续已完成订阅配额元数据、导入/切换界面验收与未连接单节点/批量测速。下一项按 handoff 固定为 Android VPN 与可靠停止；自动刷新、高级配置编辑等不在当前范围。

后续用户已调整为 Android 优先，具体顺序见 [Android 开发记录](android-development.md)。Windows 系统接管整机验收暂缓。

## 验证与复现

真实 Windows 宿主测试覆盖配置切换、策略组/节点选择、HTTP/SOCKS5 转发、DNS UDP/TCP/DoT fallback、回滚、重启与流量统计。新增宿主测速测试使用本地 HTTP 204 服务，检查结果真实且不改变选择或 revision。界面测试覆盖桌面 1280×800 和移动端 360×800 的五个页面，并修正小屏配额卡片的溢出。

以下为恢复开发时的基线结果，后续 Android 设备验收与新增测试见 [Android 开发记录](android-development.md)：

| 检查 | 结果 |
| --- | --- |
| `flutter analyze` | 无问题 |
| `flutter test`（已构建真实 Windows 宿主） | 109 项通过，1 项已知上游回归默认跳过 |
| Rust 宿主单元测试 | 25 项通过 |
| `cargo clippy --all-targets -- -D warnings` | 通过 |
| 五页桌面/移动布局及截图 | 10 项通过；截图人工检查完成 |
| Windows Debug 客户端 | 构建成功，包含匹配的契约 3 宿主与 Wintun |
| Android arm64-v8a / x86_64 原生库及 Debug APK | 构建成功；尚未进行设备运行验收 |

Android Kotlin 编译遇到 Pub 缓存位于 C:、工程位于 D: 时的增量缓存相对路径错误，已在项目的 `gradle.properties` 关闭 Kotlin 增量编译；不改变用户全局 Gradle 设置。本地日志保存于 `.artifacts/vp-*.log`，预览截图在 `.artifacts/ui/`，这些产物不提交到 Git。Debug 构建不用于评价发布包大小、运行速度或内存占用。

Android 打包保留项目显式设置的 arm64-v8a / x86_64 ABI 过滤，关闭 Flutter 自动扩充默认 ABI 的行为，避免第三方 JNI 依赖带入未配套 Rust 宿主的 ARM32 库。

已知的 DIRECT/DNS 回归用例单独保留，默认跳过。可显式启用复现；这是预期失败的上游回归检查，不能当作已修复：

```powershell
$env:FLOWAY_TEST_UPSTREAM_REGRESSIONS = '1'
flutter test test/dns_runtime_test.dart --plain-name 'upstream regression: slow DoT must reach fallback in direct mode'
Remove-Item Env:FLOWAY_TEST_UPSTREAM_REGRESSIONS
```

界面截图是设计预览数据，不是连接某个真实订阅后的运行截图：

```powershell
$env:FLOWAY_CAPTURE_UI = '1'
flutter test test/ui_migration_test.dart
Remove-Item Env:FLOWAY_CAPTURE_UI
```
