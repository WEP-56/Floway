# Android 内核通信与生命周期

更新：2026-11-29。当前实现使用 vp_core **1.7.10** / `c88e1a5754a6aa1884e608426f5d80652ecc0649`，宿主契约 **5**。平台适配参考基于 FlClash 的 Floway main；内核行为以 vp_core 源码为依据。本文替代早期 Android 设计草案，设备验收结果见 `android-development.md`。

## 连接链路

Flutter `ClientController` → `AndroidHostTransport` → MainActivity MethodChannel → `CoreRuntime` 单线程工作队列 → `ProxyService : VpnService` → 自建 JNI `libflvp_host.so` → `vp_app::App::start_with_tun_fd`。

服务与 Activity 位于同一应用进程。Activity/Flutter 控制器销毁不停止已有连接，重新附着先查询真实状态。native 进程崩溃会结束整个应用，Android 随进程死亡收回 VPN。服务使用 START_NOT_STICKY，暂不支持 always-on 或进程死亡后自动恢复；存活连接的物理网络恢复见下节。

## 授权与状态

首次连接先申请通知权限，再调用 VpnService.prepare。通知被拒不阻挡 VPN，VPN 被拒返回 VPN_PERMISSION_DENIED，保持宿主可重试。取消等待中的授权立即结束原请求；迟到的授权返回不会重启连接；旧对话框未关闭期间的新请求明确返回 VPN_PERMISSION_BUSY。

MainActivity 只负责首次 start 的授权，不持有内核。CoreRuntime 的单调意图版本覆盖排队启动、apply 和 select，服务 epoch 排除旧实例的销毁回调。JNI 请求串行执行；取消通过独立 MethodChannel 入口直接撤销隧道，不等长启动请求返回。Dart 35 秒传输超时也发送取消，不能超时后后台悄悄连接。apply/select 只允许使用仍在接管的服务；通知停止或系统撤权后，它们不能重新 prepare/establish。

连接只有在必需 mixed listener 的实际 SOCKS 握手、TUN 数据面任务、服务 descriptor 和 protect 会话均就绪后返回 running。服务每 2 秒检查 native 状态；数据面退出则释放隧道，UI 可读回错误。这个检查不代表公网节点健康测试，节点不通仍由测速/实际请求反馈。

## Builder 与配置

Android 编译使用专属运行策略：IPv4 地址 172.19.0.1/30、DNS 172.19.0.2、MTU 1500、路由 0.0.0.0/0，fake-IP 池 198.18.0.0/16。未启用 IPv6 地址族或 allowBypass，IPv6 由系统阻断，不能宣称支持 IPv6 转发。没有排除自身包、其他 UID 或使用进程级网络绑定。

订阅原始 TUN 字段保留；Android 不使用桌面 auto-route、Wintun、提权或物理网卡 DNS 修改。运行配置的 DNS 继承已支持的订阅 DNS 设置，未配置时使用客户端既有 TUN 默认上游。UDP/TCP 53 从 TUN 进入同一 vp_core fake-IP 逻辑。vp-app 的辅助 DNS 监听改为 127.0.0.1:0，避免在 Android 绑定 0.0.0.0:53；该注入不改变已验证快照的 SHA-256 身份。

离线测速仍编译为无 TUN 配置，使用不监听的临时 App，不触发 VPN 授权。连接中 apply 复用同一系统接口并完整重启内核，失败可用原 FD 重建上一份配置；这是有短暂中断的回滚，不是无缝热重载。

## 节点与订阅快速切换

可选能力 `liveSelection` 在契约 4 引入，当前仅 Android 声明。缺少该能力时沿用 apply。select 接收完整快照和 generation/revision 比较条件；验证配置只改变手动 select 组的成员顺序后，通过 vp_core Group.set_selected 修改选择。规则、节点参数、DNS、端口、自动策略组等变化均拒绝，不能借此绕过完整应用流程。

成功后保存新 revision/hash 与当前快照，generation、内核运行时、TUN、DNS 池和统计对象不重建。A002 取消已有非 DNS TUN 会话；旧 TCP 关闭后由应用重连，UDP 后续数据包重新选出口。界面点击时立即高亮请求的选择并标注“切换中”，内核成功后确认，失败恢复实际状态。“当前出口”和运行统计始终取已生效状态。切换不包含节点可用性探测，测速仍是独立操作。

订阅切换使用 apply 与失败回滚。停止旧运行时后同步刷出 vp_core fake-IP 映射，再构建新运行时，缓存中的 fake-IP 在相同池配置下可以继续反查。回滚采用最近一次成功选择的快照。配置资源预检失败会恢复原规则索引和活动订阅；磁盘发布失败保留事务记录，重新附着时按内核真实 revision/hash 恢复。

Dart 按节点/策略组合并未提交的请求，订阅切换取消旧订阅的待办；已经提交内核的操作完成后才执行最新请求。应用停止会取消排队切换及资源下载，并立即撤销平台隧道。节点切换不取消独立测速；订阅切换取消旧测速，旧结果不能写入新订阅。

前端请求态与内核状态分开：订阅卡片和节点列表先展示目标订阅，后续节点/组选择与测速等待该订阅成功应用，失败则丢弃。旧操作回执不得覆盖新的请求态。启停点击立即更新按钮动画和“正在连接/停止”，允许取消启动或停止后再次请求连接；内核回执到达后立即通知界面，不等待事务文件提交。真实应用先渲染一帧再做同步配置工作；后台无帧时有上限等待。节点页复用未变化的行，避免状态轮询或选择时重建全部节点。

## FD 所有权

1. Builder.establish 返回的 ParcelFileDescriptor 由服务持有。
2. beginVpn 同步复制为 Rust Session 的 OwnedFd；原始 FD 不 detach、不跨进程传整数。
3. 每次内核装配复制一份临时 OwnedFd，局部补丁 A001 在 tun::Device 采用前再次复制；tun 0.8.14 Android Device 关闭自己拥有的副本。这样装配前失败、超时、回滚都不会误关已经复用的 descriptor。
4. 取消设置原子标记、关闭 Session FD 并 abort 已附着的 TUN 数据面，服务关闭自己的 descriptor。装配中任务最多每 20ms 检查取消，运行时关闭回收最后的副本。
5. 完整 native stop 后 endVpn 释放 JNI GlobalRef 和会话；旧 epoch 无权关闭新会话。停止、撤权、启动失败、超时与 onDestroy 共用此清理路径。

A001/A002 源码位于 `native/vendor/android-vpn`。A001 修补 vp-tun Android 的借用 FD 复制、TCP DNS 53 和数据面任务异常退出；A002 补齐选择变化时非 DNS TUN 会话的取消，并对其 ipstack 1.0.1 依赖补充 TCP 关闭时的 RST 与失效会话 ACK 应答。ipstack 副本仅用于 Android，其他 vp_core 依赖仍固定同一个上游提交。源码与许可来源见该目录 README。

## 出站防环路

vp_core 当前无统一 Android protect 回调。自建宿主在 Android 链接时使用 `--wrap=socket`，在 libflvp_host.so 内部覆盖静态链接依赖的 Internet socket 创建，包括 TCP、UDP、QUIC、DNS、DoH。创建后立即通过 JNI 直接调用服务 protectSocket → VpnService.protect；失败关闭该 socket 并返回 EPERM，不把未保护 socket 交给出站。回调不经过 Dart 或 UI 工作队列。

每个已 protect 的 socket 在交给出站前，通过 `android_setsocknetwork` 绑定当前物理 Network；断网或绑定失败时关闭 socket。libc 内部解析器创建 socket 不经过上述链接边界，所以同时包装 getaddrinfo，用 `android_getaddrinfofornetwork` 指定同一物理 Network；解析过程中网络 revision 改变则丢弃旧结果。不会 bindProcessToNetwork。JNI 名称和 protectSocket 由 ProGuard 规则保留。native 状态提供 protectedSockets/protectFailures、boundSockets/bindFailures、offlineSockets 及网络 handle/revision，用于验收而不记录目标、凭据或订阅。

## 物理网络变化与恢复

`NetworkMonitor` 随 VPN 服务注册 INTERNET + NOT_VPN 回调，保留回调提供的 capabilities/link properties，忽略已经 lost 的网络迟到属性。优先有验证的网络，同等条件优先 Wi-Fi、以太网、移动数据；相同条件维持当前网络。地址、路由或 DNS 改变也会产生新 revision，信号强度等噪声不重启内核。普通更新合并 150 ms，丢网立即处理；服务销毁注销回调。

网络变化先同步更新 JNI 的 handle/revision 和 VpnService underlying networks，取消旧非 DNS TUN 会话及连接。没有物理网络时保留 VPN 接口与路由，界面/通知显示等待恢复，新 native socket 不会走错误网络。新网络到来后等待 180 ms，单工作队列调用 `recoverNetwork`：保留最近成功配置和系统 VPN FD，停止旧内核并刷出 fake-IP 池，再创建新 vp_core 运行时，刷新节点 DNS、解析缓存、连接池和协议后台任务。成功后 generation 增加，配置 revision/hash 保持；最多三次尝试，失败回传明确原因并收回服务。

契约 5 新增原生 `recovering` 状态，表示 VPN 用户意图仍开启、原生正在有限重试；并提供 `networkRecovery`（ready/waiting/recovering/failed）、networkRevision、networkHandle。界面显示等待/恢复动画，按钮始终可停止。它不表示公网节点已探测成功。节点选择与订阅操作按当前生效快照串行处理；自动恢复造成的 generation 变化仅在平台记录的连续区间、相同 appliedRevision 下允许重基，其他冲突照常拒绝。

网络回调不修改显式启停意图。每次恢复/重试校验服务 epoch、网络 revision 与活动隧道，迟到完成不能覆盖新网络。应用停止、通知停止、撤权均先取消恢复并关闭 TUN；恢复过程中原生检查取消，下一次网络回调不能重建已停止的 VPN。不承诺已有 TCP 无损迁移。模拟器已验证短暂断网恢复；真实 Wi-Fi A/B 与 Wi-Fi/蜂窝互切仍需真机记录。

## 停止与边界

应用内停止、通知栏停止、系统撤权和服务销毁都会关闭 TUN、取消启动、停止 native、回收 listener/后台任务并移除通知。停止后再次连接重新 prepare/establish；状态冲突时原生停止会先读真实 generation/revision，避免因旧 UI 状态漏停。

Android 14+ 当前使用 specialUse 前台服务类型并声明 VPN 使用目的。manifest 加入 BIND_VPN_SERVICE 和 VpnService intent-filter，禁用 always-on。按应用代理、资源自动更新、原生崩溃隔离和更广协议验收不在此阶段扩展。

上游限制仍保留：SS 原生 UDP 互通，以及 DIRECT 2.5 秒期限与 DNS 3 秒 fallback 冲突。UDP 能力还取决于订阅节点的协议及 udp 设置，不能把 VPN 数据面支持 UDP 等同于所有出站都支持。
