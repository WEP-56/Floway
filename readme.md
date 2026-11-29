# Floway · vp_core

Floway 是基于 Flutter 的代理客户端。本分支为 `vp_core` 接入与开发基线；`main` 继续保留 FlClash / mihomo 实现。

当前固定使用 vp_core **v1.7.10**（`c88e1a5754a6aa1884e608426f5d80652ecc0649`）。已经迁入 main 的桌面侧栏、移动端导航、仪表盘、主题与通用组件，并把节点、配置、设置和运行信息页接到本分支的数据与宿主接口。高级配置页面尚未全部迁入。

## 当前范围

- Windows 本地 HTTP / SOCKS5 代理、订阅和本地配置、策略组选择、模式切换、真实流量与节点测速。
- Windows 系统代理及既有 TUN 协助进程接入；本次未进行管理员权限下的真实 TUN 验收。
- Android 共用 Dart 业务逻辑与 Rust 宿主，通过 MethodChannel / JNI 通信。已接入 VpnService、IPv4 TUN、socket protect、UDP/TCP DNS 与可靠停止；切网自动恢复尚未接入。
- 配置修改采用完整重启并在失败时恢复上一份配置；界面区分应用中、成功和失败状态。
- Android 连接中可直接切换节点/手动策略组，保留 VPN 与内核运行时，让已有连接重新建立；连续点击只处理最新待办。切换订阅保留系统 VPN 接口，替换内核配置，失败恢复上一次选择。
- 节点/订阅点击立即反馈并显示切换进度，失败恢复实际选择；启停按钮立即显示连接/停止中，实际生效仍以宿主回执为准。
- 订阅/文件导入可取消，兼容提示随配置保存，节点与策略组选择按订阅记忆。单节点与批量测速无需开启代理，支持停止，不改变当前选择。
- 主题、配色与流量展示偏好单独持久化。vp_core 的数据放在应用支持目录的 `vp_core/` 下。

vp_core 1.7.10 仍有 Shadowsocks 原生 UDP 互通，以及 DIRECT 超时抢先中断 DNS fallback 等已知限制。这里是持续开发基线，不能据此宣称已达到 mihomo 的完整体验。

## 开发

从仓库根目录执行。Rust 版本由 `rust-toolchain.toml` 固定；Windows 需要 Flutter 与 Visual Studio C++ 工具链，Android 需要 SDK 和 NDK 28.2.13676358。

```powershell
flutter pub get
./tools/build_windows.ps1 -Configuration Debug
rustup target add aarch64-linux-android x86_64-linux-android
./tools/build_android.ps1 -Configuration Debug
```

Windows 可执行文件在 `build/windows/x64/runner/Debug/Floway.exe`，Android APK 在 `build/app/outputs/flutter-apk/app-debug.apk`。分发 Windows 应用时需保留整个输出目录。

```powershell
flutter analyze
flutter test
cargo test --locked --manifest-path native/core-host/Cargo.toml --lib
cargo clippy --locked --manifest-path native/core-host/Cargo.toml --all-targets -- -D warnings
```

真实宿主测试需要先构建 Windows Debug 宿主；找不到宿主时会跳过，不能将这种结果视为内核验收通过。

本轮范围、通信契约、验证记录和后续顺序见 [恢复开发记录](docs/resume-vp-core.md)。[docs/README.md](docs/README.md) 中保留先前的架构设计与实施历史。

当前优先推进 Android。设备运行验证和 main 配置能力的复用进度见 [Android 开发记录](docs/android-development.md)。

vp_core 源码与文档是内核基础；FlClash / Floway main 作为平台适配、配置管理、设置项和资源获取的参考。Android 当前宿主契约为 5，配套构建前端与原生库；局部补丁来源见 [A001/A002](native/vendor/android-vpn/README.md)。

## 许可证

应用随本次 main 前端迁移采用仓库 [License](License) 中的 GPL-3.0；原生依赖保留各自的许可证与来源说明。
