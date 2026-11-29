# Android 优先开发与 main 配置复用

更新：2026-11-29。按用户最新要求，下一阶段以 Android 为优先；Windows 暂不进行系统代理、路由和 TUN 的整机改动或验证。

**用户已将目标固定为高频使用路径。** 按 [handoff.md 的当前入口](../handoff.md) 逐项推进：导入订阅 → 订阅切换 → 节点选择与未连接测速 → 开启连接 → 连接中切换/测速 → 网络切换恢复 → 统计 → 自如启停。第 6 项实现及模拟器验收见下节，真实 Wi-Fi/蜂窝互切待真机验证；下一项为第 7 项统计口径。

## 2026-11-29 第 6 项：网络切换恢复

以 vp_core 1.7.10 为内核基础，平台网络回调参考 Floway main 的 FlClash 实现。宿主契约升级到 **5**，Android 声明 networkChange；新增服务内物理网络监视、单调网络 revision、等待/恢复状态、有限重试及取消保护。停止时注销监视，回调和恢复完成不能越过服务 epoch/最新网络/用户停止意图。

网络丢失时保留 VPN 接口与路由，显示“等待网络恢复”；新网络到来更新 VpnService underlying networks，并重建 vp_core 运行时，保留最近成功的配置与选择、fake-IP 映射及系统 VPN。新 socket 在 protect 后绑定到所选物理 Network，libc DNS 指定同一 Network 并丢弃切换期间的旧结果。完整重建会刷新节点解析、DNS 缓存、协议连接池与后台任务；不承诺旧 TCP 无损迁移。当前没有新增公网可用性探测。

`android_network_test.dart` 在 Android 15 x86_64 / `127.0.0.1:5555` 实测通过：

- 真实关闭并重新启用模拟器 Wi-Fi，旧 Network handle 更换后恢复；断网状态仍保持 VPN 用户意图。期间改选 B，恢复后独立 UID 的新 TCP 及原有同一个 UDP socket 都收到 B 出口标记，配置 revision 保持。
- 节点使用测试域名与受控 DNS，恢复后重新查询；本轮累计 3 次节点 DNS 查询。26 次 socket 物理绑定成功，bindFailures/protectFailures 均 0，断网时记录 1 次被阻止的新 socket。
- 断网期间点击停止，联网后仍停止；明确重新连接可用。通知实际点击停止后再切网，服务未重建。稳定连接时 TUN FD 为 3，停止后为 0，服务退出。
- 向原生提交旧 networkRevision 的恢复请求被拒绝，generation 不变。4 项 Kotlin 单元测试另覆盖迟到完成、旧服务事件、停止后重试、失败次数重置及仅自动 generation 区间允许重基；Dart 测试覆盖恢复状态仍可停止。

测试控制也做了修正：MuMu 关闭 Wi-Fi 会同时断开 ADB/Flutter VM 通道。因此用 `nohup` 在设备预先安排断网与 8 秒后恢复，测试 APK 独立运行，在私有文件写出最终 verdict；不能把 Flutter 主机断连当作应用失败或成功。第一次普通 flutter test 的断连记录保留，另一次通知步骤被尚未关闭的系统互联网面板挡住；关闭面板后完整通过，未跳过通知断言。最终凭证为 `.artifacts/android-network-final-verdict.json`（passed=true）、`android-network-final-proof.json`、`android-network-final-device.log`、`android-network-final-companion.log`。

复现网络专用验收（先构建 Android 原生库，另一个终端运行 `py tools/probe_android_vpn.py --serial 127.0.0.1:5555`）：

```powershell
flutter build apk --debug --target integration_test/android_network_test.dart --target-platform android-arm64,android-x64 --dart-define=INTEGRATION_TEST_SHOULD_REPORT_RESULTS_TO_NATIVE=false
adb -s 127.0.0.1:5555 install -r build/app/outputs/flutter-apk/app-debug.apk
adb -s 127.0.0.1:5555 shell run-as io.flvpcore.app rm -f files/android-network-verdict.json files/android-network-proof.json
adb -s 127.0.0.1:5555 shell am start -n io.flvpcore.app/.MainActivity
# 辅助程序打印 Action: done 后，读取设备保存的最终结果。
adb -s 127.0.0.1:5555 shell run-as io.flvpcore.app cat files/android-network-verdict.json
```

本地 143 项 Flutter 测试通过，1 项既有上游 DIRECT/DNS 回归保持跳过；Rust 30 项、Kotlin 4 项通过，Flutter analyze、Rust fmt、Windows/Android Clippy 通过。arm64-v8a 与 x86_64 均构建，仅后者有设备证据。恢复重建的统计 generation 已透出，第 7 项将核验速率、连接时长与累计流量口径。

新增绑定与恢复代码下，`android_switch_test.dart` 和 `android_vpn_test.dart` 均重新通过，分别覆盖节点/订阅切换、缓存 fake-IP、测速隔离、失败回滚，以及授权拒绝/重试、独立 TCP/UDP/DNS、通知停止、系统撤权和重复启停。日志 `.artifacts/android-network-switch-regression.log`、`android-network-vpn-regression.log` 及对应 companion。此前偶发 mixed listener 就绪失败本轮未复现，仍保留原始记录，未宣称已根治。

边界：模拟器只有一条可用物理网络。真实 Wi-Fi A→B、Wi-Fi→移动数据、移动数据→Wi-Fi、漫游、长期后台与系统回收仍待有条件的真机实测，不能用此次 Wi-Fi 断开重连替代。always-on、进程死亡恢复未扩展。

## 2026-11-29 第 5 项：连接中快速切换

### 同日后续：切换与启停即时反馈

用户反馈节点/订阅切换与连接启停需等待后才有视觉变化。定位到前端原先把选择展示绑在整个队列、快照写盘、宿主请求与提交结束之后；节点页还会随状态通知重建全部节点行。本次未修改 Rust/Kotlin 内核：增加前端请求态、首帧反馈边界、实际状态回执的立即通知，并复用未变化的节点行。

订阅卡片与节点列表立即展示目标，标记“切换中”；节点/组立即高亮，失败回到实际选择。新订阅尚在应用时可以选择其节点，待订阅成功后顺序执行。旧回执不覆盖最新请求态，已生效出口与运行统计不冒充目标状态。启停立即改变按钮及进度，启动中可取消、停止中可再次连接。

`android_feedback_test.dart` 使用每份 120 节点、1500 条规则的两份本地配置，在 Android 15 x86_64 Debug 实测：订阅首帧 42/53 ms、宿主 apply 99/100 ms、全流程 304/297 ms；节点首帧 78 ms、宿主 select 49 ms、全流程 317 ms；停止首帧 44 ms、宿主 64 ms、总计 79 ms；启动首帧 55 ms、宿主 124 ms、总计 327 ms。首帧计时到 Flutter post-frame（不是屏幕扫描输出时间），宿主计时包含平台通道与原生处理；配置写盘/提交约占 120–173 ms，其他时间包含编译和 UI 工作。仅是受控设备样本，不能等同真实订阅或公网耗时。

用例通过阻塞配置暂存验证下一帧已显示“正在连接”和“切换中”，实际内核仍保持旧状态；也覆盖切订阅后立即浏览/选择新节点，以及失败回退。对应日志 `.artifacts/android-feedback-device.log`。本地测试增加请求态、失败恢复、旧回执隔离与启停连点，现为 142 项通过，1 项既有上游跳过；静态检查通过。

`android_switch_test.dart` 的独立 UID 流量回归最终通过（`.artifacts/android-feedback-switch-device-retry.log`）。前一次同用例在“取消规则下载并停止后重新连接”报 `CORE_START_FAILED: Required mixed listener is not ready`；未修改原生代码或断言，重跑通过。失败日志 `.artifacts/android-feedback-switch-device.log` 保留，这次监听就绪失败的原因未查明，后续启停长稳需继续定位，不把重跑通过算成已根治。

### 初次实现与流量验收

用户已反馈真实订阅下网络访问可用。本项使用 vp_core 的手动策略组选择能力；FlClash / Floway main 仅作为客户端行为参考。契约保持 4，Android 新增可选 liveSelection；旧宿主/Windows 继续使用完整 apply。

节点与手动策略组选择只更新已验证的选择及快照 revision/hash，保持运行时、generation、TUN、DNS 池和统计对象。连续点击按节点或组保留最后待办；独立组的更改基于最新状态组合，切订阅清理旧待办。初版在内核确认后展示选择，现已按上节调整即时反馈。订阅切换复用系统 VPN、完整替换内核并支持回滚；同步刷出 fake-IP 映射，原缓存地址可继续使用。磁盘提交失败保留事务记录以便重附着恢复。

实测发现并修复两个上游依赖边界：ConnTable::close_all 不拥有 TUN UDP 和快速 TCP relay 任务；直接丢弃 ipstack TCP stream 又不会通知应用关闭。A002 增加非 DNS TUN 会话取消，并在仅 Android 使用的 ipstack 1.0.1 副本补上 RST 和失效 ACK 处理。保留依赖许可证/版本来源，未编辑 Cargo 缓存。细节见 [局部补丁](../native/vendor/android-vpn/README.md)。

设备用例 `integration_test/android_switch_test.dart` 配合 `tools/probe_android_vpn.py` 已在 Android 15 x86_64 的 `127.0.0.1:5555` 通过：

- 三个 SOCKS 出口返回不同标记，独立 UID 应用的 TCP/UDP 与节点、策略组及活动订阅一致；四次节点连点只提交一次 select，三次订阅连点只提交一次 apply。
- 保持同一个 UDP socket，切 B→C 后收到 C 标记；保持 TCP 长连接，切换后旧连接关闭，新连接收到 C 标记。generation 在节点/组选择时不变，TUN FD 稳定为 3。
- 测速期间切节点不取消测速或改其目标；测速期间切订阅取消旧任务，不向新订阅写入旧结果。无效 select 快照、规则资源缺失均保留旧出口；占用端口导致 apply 失败后恢复最新选择，缓存 fake-IP 仍可访问。
- 控制器重附着恢复活动订阅与选择；规则下载被卡住时，停止取消下载并在 3 秒断言内完成；停止后 TUN FD 为 0、服务退出。通知停止后的迟到订阅 apply 不会重建 VPN，明确点击连接仍可重新启动。

最后一次 Debug 设备样本：7 次单节点操作为 94/80/134/223/158/157/99 ms；3 次订阅切换为 816/93/125 ms，第一项包含取消正在进行的测速。计时从 UI store 发起到提交结束，不包含后续流量探针；这是本地受控小配置的观测，不能当作真实大订阅或公网的延迟承诺。

验证：137 项 Flutter 本地测试通过，1 项已有上游 DIRECT/DNS 回归继续默认跳过；Rust 30 项通过；Flutter analyze、Windows/Android 宿主 Clippy 通过，arm64-v8a/x86_64 均完成构建。日志为 `.artifacts/android-switch-device-test.log`、`android-switch-companion.log`、`android-switch-all-tests.log`、`android-switch-rust-test.log`。全部测试使用私有 integration 临时目录，保留用户 files/vp_core 数据。

A002 完成后重新运行 `android_vpn_test.dart`，授权拒绝/取消/同意、独立应用 TCP/UDP/DNS、通知停止、系统撤权与 5 轮取消/重连全部通过。日志为 `.artifacts/android-switch-vpn-regression.log` 和 `android-switch-vpn-companion.log`。

结束时已重建正常 `lib/main.dart` 入口，使用 `adb install -r` 覆盖安装并启动，用户数据保留、VPN 服务停止；独立 probe APK 已卸载。

边界：节点切换让连接重新建立，订阅切换有短暂重连；不保证既有 TCP 无损迁移。切换校验与节点可用性探测分开，坏节点由测速/实际请求反馈。没有扩大协议或平台范围；第 6 项切网自动恢复尚未接入。

## 2026-11-29 第 4 项：VPN 接管与可靠停止

内核依据 vp_core 1.7.10 源码；平台与客户端行为参考基于 FlClash 的 Floway main。宿主契约 **4**，Android 主连接使用 VpnService，独立测速保持原有不启动 VPN 的路径。具体接口与 FD 契约见 [Android 通信与生命周期](bridge-android.md)。

实现：通知与 VPN 授权、拒绝/取消/重试；服务持有系统接口，JNI/内核各自拥有 descriptor 副本；原子取消与意图版本使启动中停止、迟到授权、通知停止、onRevoke/onDestroy 收敛。Android 使用固定 IPv4 地址/路由/DNS，继承已支持的 DNS 上游设置，保留订阅原文中的桌面 TUN 字段。native 链接层 socket protect 和物理 Network 的系统解析覆盖出站防环路；未排除自身包。A001 只修补 vp-tun Android FD 所有权、TCP DNS 53 和任务退出处理；附加 DNS 监听在回环临时端口。停止与 35 秒通道超时均主动取消，不遗留后台启动。系统撤权/数据面失败原因可从状态返回到界面。

`integration_test/android_vpn_test.dart` 配合 `tools/probe_android_vpn.py`，在 `127.0.0.1:5555` / Android 15 API 35 x86_64 **完整通过**：

- 真实 VPN 系统对话框拒绝、取消后迟到批准、重新连接；失败后宿主仍可用。
- 独立包名 `io.flvpcore.vpnprobe`（不同 UID）无代理设置，系统显示其活动网络为 VPN。UDP DNS、TCP DNS、系统 getByName 得到同一 fake-IP；TCP 请求由受控 SOCKS5 节点返回标记，UDP 经 SOCKS5 UDP ASSOCIATE 往返；REJECT 域名未发往代理。native protectedSockets > 0、protectFailures = 0。
- 自动程序实际点击通知“停止”；之后测试应用的 TCP 和 UDP 恢复直连响应。系统 VPN 设置中断开触发 onRevoke，状态显示撤权原因，再授权可启动。单纯改 app-ops 不等于运行中撤权，正式测试使用系统设置路径。
- mixed 端口被占用时启动失败并收回已建立的 VPN。5 轮启动中取消、随后完整启停均通过；连接时 3 个 TUN FD，停止后 0，服务退出且 mixed 端口可重新绑定；最后几轮进程总 FD 数保持 138。
- 测试应用前台发流量时 Floway 位于后台，原生 VPN 持续处理请求。此证据不覆盖长时间后台、系统进程回收或设备真实 Wi-Fi/蜂窝迁移。

既有 `android_latency_test.dart` 设备回归也通过：未连接单/批量测速、切订阅隔离、连接中测速后 2 秒内停止并释放端口，未因 VPN 改动失效。日志 `.artifacts/android-vpn-latency-regression.log`。

构建 arm64-v8a 与 x86_64 原生库均通过；仅后者有设备实测。128 项 Flutter 本地测试通过，1 项已知上游 DIRECT/DNS 回归继续默认跳过；Rust 28 项、宿主 Windows/Android Clippy 与 Flutter analyze 通过。日志为 `.artifacts/android-vpn-device-test.log`、`android-vpn-companion.log`、`android-vpn-all-tests.log`、`android-vpn-rust-test.log`、`android-vpn-android-clippy.log`；外部应用结果保存在 `.artifacts/android-vpn-probe/`。

复现：先运行 `py tools/probe_android_vpn.py --serial 127.0.0.1:5555`，另一个终端运行 `flutter test integration_test/android_vpn_test.dart -d 127.0.0.1:5555 --no-uninstall`。只使用测试私有目录及无凭据的受控节点，保持 `files/vp_core/` 用户数据。辅助 APK 只用于验收；结束恢复正常入口 APK。

边界：当前 IPv4 接管，未启用 IPv6 地址族或 allowBypass；不支持 always-on、切网自动恢复。网络切换后需要手动重连。SS 原生 UDP、DIRECT/DNS fallback 的上游问题保留；VPN UDP 测试通过不表示所有协议都已互通。后续第 5 项切换证据见本文上节，不宣称无缝切换。

以下为第 1–3 项及更早的历史开发记录，其中“下一项 VPN”与“尚未接入 VPN”描述的是当时状态，以本节为准。

## 2026-11-29 高频路径第 1–3 项验收

### 真实订阅反馈回归（同日后续）

- 一份真实订阅包含中文 DOMAIN-SUFFIX，原先在 `RuleSpec.validate` 的 ASCII 检查整份失败。Clash 导入现在先将完整 Unicode 域名做 NFC 规范化与 Punycode 编码，使用 `punycoder` / `unorm_dart`；保持原始快照、规则顺序及目标，DOMAIN-KEYWORD 保持原义。空标签、控制字符、非法字符和过长标签继续拒绝，错误带第几条/规则类型，不回显原内容。
- 同源复测发现 71 个 VLESS 节点含 `flow: null`，之前在字符串检查被跳过。Clash 的可选 null 字段及空 flow 现在按缺省处理；错误类型、未支持 flow 与缺失 UUID/密码仍拒绝。最终该样本 84 个节点中导入 22 个，剩余 10 个 gRPC、45 个 XHTTP、7 个 TUIC 按现有能力提示跳过，未将其计为支持。
- 原 `ConfigurationLibrary.upsert` 删除旧条目再追加，选择订阅、保存节点或刷新都会改变顺序。现改为按 ID 原位替换，只有新条目追加；不从更新时间重新排序。现有持久化顺序及任意自定义顺序可继续保留。
- 验证：127 项本地 Flutter 测试通过，1 项原有上游 DIRECT/DNS 回归默认跳过；`flutter analyze` 无问题。`integration_test/android_subscription_regression_test.dart` 在 `127.0.0.1:5555` 通过：链接弹窗导入 Unicode/空 flow 配置、三份卡片切换顺序、修改选择、刷新、controller 重建、ASCII 线上域名实际命中中文规则并返回 403。通过仅存在内存的回环中继导入用户实际订阅，得到 22 节点/513 条非 MATCH 规则；未保存链接或凭据到测试源代码、APK 常量或日志，测试私有目录结束清理，保留用户配置。

日志为 `.artifacts/android-subscription-regression.log`、`.artifacts/subscription-regression-all-tests.log` 与 `.artifacts/subscription-regression-analyze.log`。常规复现不需要真实订阅，运行 `flutter test integration_test/android_subscription_regression_test.dart -d 127.0.0.1:5555 --no-uninstall`；结束恢复正常入口 APK。

### 首次第 1–3 项验收记录

- 导入：链接与 Android DocumentsUI 本地文件导入；取消系统文件选择、取消下载（含规则集下载）、HTTP 错误、部分不支持节点。取消在发布配置前生效并关闭下载连接，原配置及规则索引保留；发布阶段开始后等待事务完成。文件转为应用内快照，不依赖原文件后续存在。
- 配置切换：当前订阅节点与策略组隔离，各自记住节点/策略组选择。兼容提示随配置保存并可展开查看，卡片显示可用节点数；失败或切换不会复用上一轮的警告。排队选择携带来源身份，旧订阅节点选择不再把新订阅重置为 DIRECT。修复手机悬浮按钮缩小时溢出及底部切换被遮挡。
- 重启：第一次界面测试保存测试状态；另一次保留数据安装、启动测试 APK，验证活动配置、节点/策略组选择、配额、兼容提示、规则索引正确恢复。测试仅使用私有 `files/integration/`，未清空 `files/vp_core/`。
- 测速：节点延迟区域启动单节点测速，顶部按钮测试当前订阅/停止。通过真实 HTTP CONNECT 与 HTTP 204 返回延迟；失败用负值、未测无值，0 ms 也作为有效结果。批量并发最多 8 个请求，直接调用上游出站测速，不写自动策略组选择。上游对默认测速地址可进行第二目标回退，每个目标期限为 4 秒，不能把它写成每个节点总共 4 秒。
- 生命周期：新增可选能力 `independentDelayTest` 与异步任务 `startProbe/pollProbe/cancelProbe`，兼容契约 3。离线临时 `App` 不启动监听、DNS 服务、TUN 或前台服务，不发布用户连接快照，结束/取消后关闭运行时；连接中测量使用现有出站与运行时，避免改变全局 DNS 或中断共享协议会话。启动/应用连接前先取消并释放离线测速，避免旧初始化写回全局解析器。测量等待独立于控制器修改队列，旧任务不能回写新订阅。

验证结果：`flutter analyze` 无问题，123 项本地 Flutter 测试通过（1 项已知上游回归继续默认跳过）；实际 Windows 宿主已重建后运行本地回归。Rust 28 项与 Clippy 通过。Android 15 / API 35、x86_64、`127.0.0.1:5555` 上新增三个通过的测试阶段：订阅界面、独立进程恢复、独立测速。测速设备测试同时覆盖监听端口被其他服务占用仍可离线测速、页面返回、失败/超时、取消后 socket 关闭、切订阅期间测速结果隔离、连接中测速时快速停止与监听端口释放。

日志：`.artifacts/android-subscriptions-test.log`、`android-subscriptions-reopen.log`、`android-latency-test.log`。截图：`.artifacts/android-subscriptions-import.png`、`android-subscriptions-switched.png`、`android-latency.png`。这些是受控 HTTP 测试节点的结果，不代表所有协议、真实公网订阅质量、VPN 或切网已验收。

复现订阅测试时，在第二个终端运行 `py tools/probe_android_import.py --serial 127.0.0.1:5555`，主终端运行 `flutter test integration_test/android_subscriptions_test.dart -d 127.0.0.1:5555 --no-uninstall`，再运行同命令加 `--dart-define=FLOWAY_IMPORT_REOPEN=true`。测速为 `flutter test integration_test/android_latency_test.dart -d 127.0.0.1:5555 --no-uninstall`。每次结束恢复 `lib/main.dart` 正常入口 APK；保留应用数据。助手仅操作专用测试 YAML，结束删除测试文件。

下一项为 VpnService 授权、FD 所有权、完整 protect 与可靠停止；下面原有开发记录保留作背景。

## 设备与数据隔离

本轮目标设备为 `adb -s 127.0.0.1:5555`，Android 15 / API 35，原生 ABI 为 x86_64。设备列表中的另一条模拟器记录不作为本轮目标。

- vp_core 包名为 `io.flvpcore.app`，main 为 `com.wep56.floway`（开发包另有 `.dev` 后缀），可以并存。
- 正常运行使用应用私有 `files/vp_core/`；Rust 通过 JNI 显式接收与 Dart 一致的目录，不再依赖桌面进程环境变量。
- 原生进程首次使用后固定数据目录；拒绝从平台通道切换到应用私有目录外或另一个目录。
- Android 集成测试使用私有 `files/integration/runtime-*/` 临时目录，结束后清理自己的配置与测试资源。
- 订阅里的 TUN 参数保留在来源模型中。当前 Android 编译策略关闭运行配置的 TUN，并给出导入提示，避免套用 Windows 管理员协助进程路径。

## 本轮实现

1. 修复 Android 规则集与 GEO 数据目录读取；内核运行与宿主预检使用一致的资源根目录。
2. Android MethodChannel 增加响应期限、requestId 校验和独立的待连接取消命令。等待通知授权时的取消或替换不会让旧请求在授权返回后启动。
3. 原生服务继续独立于 Flutter 页面持有内核；旧启动请求在串行执行前检查版本，`probe` 响应按实际嵌套状态更新通知。
4. 从 main 的 `lib/models/profile.dart` 迁入 `SubscriptionInfo.formHString` 的纯 Dart 配额解析逻辑，解耦 Freezed 与 Riverpod；补充负数、非有限值、超大时间戳处理。下载响应中的配额和到期时间随来源配置持久化，首页与配置页使用真实数值。
5. 修复未启用配置导入/刷新覆盖当前规则集索引的问题；规则载荷使用内容摘要命名，失败回滚保留上一份文件，未接受的更新恢复原索引。删除当前配置先校验，再接触规则文件。

## main 中哪些可以复用

| main 来源 | 复用方式 | 边界 |
| --- | --- | --- |
| `lib/models/profile.dart` 的订阅元数据 | 已迁入 `lib/core/subscription_info.dart` | 不需要 mihomo；不得把缺失配额显示成真实 0 GB 套餐 |
| 配置列表、导入弹窗、规则/覆盖项编辑页 | 复用布局、交互、字段编辑与验证，再接本分支 store | 当前 UI 的 Riverpod/数据库引用需要适配 |
| `ProfileOverrides` 的分层覆盖模型 | 可借鉴“订阅原文 → 用户覆盖 → 本机设置 → 运行配置”的结构 | 字段名相同不保证两种内核的执行语义相同 |
| 订阅刷新、更新周期、元数据、重命名、选择记忆 | 可迁移纯客户端逻辑 | 更新成功前不能替换已生效快照；保留本分支事务和原生状态回执 |
| 规则集下载、缓存和引用管理 | 可复用资源管理思路与编辑器 | 最终规则类型、provider behavior、geo 数据格式需 vp_core 校验 |
| `providers/actions/setup.dart` 配置生成 | 拆分后复用与内核无关的部分 | `_core.buildProfile`、`validateProfile` 等实际调用 mihomo，不能原封照搬 |
| DNS、TUN、嗅探、进程规则、配置热重载 | 复用设置界面和能力开关 | 各项需独立接入与验收；不能因 main 有字段就声明 vp_core 已实现 |
| Android 包选择、通知和授权交互 | 可复用产品交互和部分 Kotlin 辅助逻辑 | main 的 Go 桥接、FD 与服务生命周期不能直接混入当前 JNI 宿主 |

因此可以节省大量客户端开发，不必重做所有配置界面。但最终生成运行配置、确认生效范围和错误回执仍由 vp_core 适配层负责。两个分支不共享数据库或直接读写同一份运行配置。

## 早期本地代理验收（历史）

本轮设备测试覆盖：JNI 握手、配置导入、规则文件读取与阻断、普通 HTTP 转发、真实测速、端口占用后的回滚、非法订阅更新保留旧配置、Flutter controller 重建后重新连接现有核心、停止后释放监听端口。测试日志在 `.artifacts/android-device-test.log`；集成测试代码为 `integration_test/android_runtime_test.dart`。

**上述设备集成测试已通过。** 另外通过 ADB 将测试应用置于后台，确认系统仍将 ProxyService 标记为前台服务，并从电脑经临时 ADB 转发端口发送 HTTP 请求，收到设备内测试源站响应。随后返回应用并验证内核仍在运行；临时转发由测试工具移除。它验证本地代理后台运行，不代表 VPN 接管或 Activity 被系统回收后的全部场景。

此前基础接入检查：Flutter 静态检查无问题，114 项本地测试通过（保留 1 项默认跳过的上游 DIRECT/DNS 回归），Rust 宿主 25 项测试与 Clippy 通过。最新第 1–3 项验证数量见本文开头。

自动化重建与验收：

```powershell
./tools/build_android.ps1 -Configuration Debug -SkipFlutter
flutter test integration_test/android_runtime_test.dart -d 127.0.0.1:5555 --no-uninstall
# 集成测试会把测试入口打入 APK；完成后重新构建并安装正式入口。
flutter build apk --debug --target-platform android-arm64,android-x64
adb -s 127.0.0.1:5555 install -r build/app/outputs/flutter-apk/app-debug.apk
```

首次设备测试需处理通知权限，自动化测试可对测试设备上的本应用授予 `POST_NOTIFICATIONS`。Flutter 集成测试默认结束时卸载应用；有已有数据时必须使用 `--no-uninstall`，再安装正式入口 APK。不要通过清空应用数据来解决测试失败。

后台检查需两个终端配合：集成测试增加 `--dart-define=FLOWAY_BACKGROUND_PROBE=true`，同时运行 `py tools/probe_android_background.py --serial 127.0.0.1:5555`。标记文件只存在于集成测试入口中，不进入正常应用流程。设备截图 `.artifacts/android-runtime.png` 使用真实测试运行数据，后台结果在 `.artifacts/android-background-probe.json`。

以上是早期 Android 本地代理与配置管理阶段记录；当时尚未完成 VPN 接管。当前 VpnService、FD、protect 与 TCP/UDP/DNS 的实现及证据见本文第 4 项，网络切换恢复仍待第 6 项。

后续以 [handoff.md 的固定顺序和验收标准](../handoff.md) 为准。按应用代理、自动刷新、配置覆盖编辑等不作为本阶段的扩展目标，除非明确阻挡这条高频路径。
