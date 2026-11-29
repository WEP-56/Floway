//! Floway's shared native host: versioned operations, ordinary proxy lifecycle,
//! transactional configuration changes and Windows system-proxy/TUN integration.

#[cfg(target_os = "android")]
mod android_vpn;
mod config;
mod dns;
pub mod elevation;
mod geo;
mod node_options;
mod probe;
mod providers;
mod selection;
mod system_dns;
mod system_proxy;
mod tun_state;
mod wintun;

use std::ffi::{CStr, CString, c_char};
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::path::Path;
use std::sync::{Arc, Mutex, Once, OnceLock};
use std::time::Duration;

use serde::Deserialize;
use serde_json::{Value, json};
use vp_app::App;
use vp_config::Format;

use config::PreparedConfig;

pub const CORE_COMMIT: &str = "c88e1a5754a6aa1884e608426f5d80652ecc0649";
pub const MAX_REQUEST_BYTES: usize = 1024 * 1024;
pub const PROTOCOL_VERSION: u32 = 1;
/// 宿主与 Dart 侧的配置契约版本：任何字段/语义变更必须+1，
/// 旧宿主与旧界面会在握手时直接报错，避免落成难懂的 CONFIG_REJECTED。
pub const CONTRACT_VERSION: u32 = 5;

// Android supplies an app-private directory before the first host request.
// Do not mutate process-wide environment variables after JVM threads start.
#[cfg(target_os = "android")]
static ANDROID_SUPPORT_ROOT: OnceLock<std::path::PathBuf> = OnceLock::new();

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Request {
    request_id: String,
    operation: String,
    #[serde(default)]
    expected_generation: Option<u64>,
    #[serde(default)]
    expected_applied_revision: Option<u64>,
    #[serde(default)]
    arguments: Value,
}

struct Running {
    app: Arc<App>,
    runtime: tokio::runtime::Runtime,
    config: PreparedConfig,
    #[cfg(target_os = "android")]
    vpn: Arc<android_vpn::Session>,
}

impl Running {
    fn start(config: PreparedConfig) -> Result<Self, String> {
        #[cfg(target_os = "android")]
        if !config.tun_enabled
            || config.tun_auto_route
            || config.tun_address != "172.19.0.1"
            || config.tun_netmask != "255.255.255.252"
        {
            return Err("Android 连接需要系统 VPN 配置，请重新生成连接快照".into());
        }
        #[cfg(target_os = "android")]
        let vpn = android_vpn::require()?;
        // GEO databases are maintained by Dart in this directory. Supplying
        // the same base to the core prevents preflight/runtime disagreement.
        let base_dir = app_support_root()
            .map(|root| root.join("geo"))
            .unwrap_or_else(|| Path::new(".").to_path_buf());
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .thread_name("flvp-core")
            .build()
            .map_err(|_| "Cannot create core runtime".to_owned())?;
        let result = runtime.block_on(async {
            tokio::time::timeout(
                Duration::from_secs(12),
                async {
                    #[cfg(target_os = "android")]
                    {
                        let fd = vpn.duplicate_tun()?;
                        let mut runtime_config: Value = serde_json::from_str(&config.text).map_err(|_| "Invalid VPN configuration")?;
                        // Upstream otherwise tries 0.0.0.0:53 for TUN. Android
                        // DNS enters through TUN, so keep its auxiliary listener
                        // private and let the OS allocate an unprivileged port.
                        runtime_config["dns"]["listen"] = json!("127.0.0.1:0");
                        let runtime_text = runtime_config.to_string();
                        let start = App::start_with_tun_fd(&runtime_text, Format::Json, &base_dir,
                            true, Some(android_vpn::fd_number(&fd)));
                        tokio::select! {
                            result = start => result.map_err(|e| e.to_string()),
                            _ = async {
                                while !vpn.cancelled() { tokio::time::sleep(Duration::from_millis(20)).await; }
                            } => Err("VPN 连接已取消".to_owned()),
                        }
                    }
                    #[cfg(not(target_os = "android"))]
                    App::start(&config.text, Format::Json, &base_dir, true).await.map_err(|e| e.to_string())
                },
            )
            .await
        });
        let app = match result {
            Ok(Ok(app)) => app,
            _ => {
                runtime.shutdown_timeout(Duration::from_secs(2));
                return Err("Core assembly failed or timed out".to_owned());
            }
        };
        // Upstream may swallow bind failures. Require this instance's bound port,
        // then a real SOCKS handshake; never accept an unrelated existing listener.
        let listeners: Vec<_> = app
            .listen_ports
            .iter()
            .filter(|(tag, _)| !(cfg!(target_os = "android") && tag == "dns"))
            .collect();
        let bound = listeners.len() == 1 && listeners.iter().any(|(_, p)| *p == config.port);
        if !bound || !socks_ready(config.port) {
            app.router.current().abort_background_tasks();
            app.conns.close_all();
            drop(app);
            runtime.shutdown_timeout(Duration::from_secs(2));
            return Err("Required mixed listener is not ready".to_owned());
        }
        // TUN 在核心里是可失败的旁路：设备/路由建不起来只会 warn。这里读回真实
        // 运行时状态，否则界面会显示「TUN 已开启」而实际没有任何流量被接管。
        if config.tun_enabled && !tun_runtime_active(&app) {
            app.conns.close_all();
            app.router.current().abort_background_tasks();
            drop(app);
            runtime.shutdown_timeout(Duration::from_secs(2));
            return Err(if cfg!(target_os = "android") {
                "VPN 数据面未建立或已退出，已释放隧道".to_owned()
            } else {
                "TUN 虚拟网卡未建立：内核拒绝创建 Wintun 设备（通常是驱动缺失或权限不足）"
                    .to_owned()
            });
        }
        #[cfg(target_os = "android")]
        if !vpn.attach(&app) {
            app.conns.close_all();
            app.router.current().abort_background_tasks();
            drop(app);
            runtime.shutdown_timeout(Duration::from_secs(2));
            return Err("VPN 连接已取消".into());
        }
        Ok(Self {
            app,
            runtime,
            config,
            #[cfg(target_os = "android")]
            vpn,
        })
    }

    fn stop(self) {
        // App can still be held by cancelled tasks. Flush after they exit, before
        // the replacement App loads this pool (Android keeps the VPN interface).
        let fakeip = self.app.fakeip_persister.clone();
        self.app.conns.close_all();
        self.app.router.current().abort_background_tasks();
        drop(self.app);
        // Runs outside Tokio. Runtime cancellation releases all listener sockets.
        self.runtime.shutdown_timeout(Duration::from_secs(2));
        if let Some(fakeip) = fakeip {
            fakeip.flush();
        }
    }
}

/// 内核是否真的建立了 TUN 运行时（数据面 + fake-ip DNS + 路由守卫）。
fn tun_runtime_active(app: &App) -> bool {
    app.tun_runtime
        .read()
        .map(|guard| {
            guard
                .as_ref()
                .is_some_and(|tun| !tun.data_plane.is_finished())
        })
        .unwrap_or(false)
}

fn socks_ready(port: u16) -> bool {
    let address = SocketAddr::from(([127, 0, 0, 1], port));
    let Ok(mut stream) = TcpStream::connect_timeout(&address, Duration::from_secs(1)) else {
        return false;
    };
    let _ = stream.set_read_timeout(Some(Duration::from_secs(1)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(1)));
    let mut response = [0u8; 2];
    stream.write_all(&[5, 1, 0]).is_ok()
        && stream.read_exact(&mut response).is_ok()
        && response == [5, 0]
}

#[derive(Default)]
pub struct Host {
    running: Option<Running>,
    #[cfg(target_os = "android")]
    recovery_config: Option<PreparedConfig>,
    probe: Option<probe::ProbeJob>,
    generation: u64,
    failed: bool,
    network_recovered: bool,
    network_recovery_error: Option<String>,
    network_lock: Option<std::fs::File>,
    tun_recovery: Option<String>,
    /// 当前是否已把系统 DNS 指向内核的 fake-IP 解析器。
    dns_hijacked: bool,
}

impl Host {
    pub fn request(&mut self, text: &str) -> Value {
        if text.len() > MAX_REQUEST_BYTES {
            return self.error("", "REQUEST_TOO_LARGE", "Request exceeds 1 MiB", None);
        }
        let req: Request = match serde_json::from_str(text) {
            Ok(req) => req,
            Err(_) => return self.error("", "INVALID_REQUEST", "Invalid request envelope", None),
        };
        if req.request_id.is_empty() || req.request_id.len() > 128 {
            return self.error("", "INVALID_REQUEST", "Invalid request ID", None);
        }
        let result = self.dispatch(&req);
        match result {
            Ok(value) => json!({
                "requestId": req.request_id, "ok": true,
                "generation": self.generation, "result": value,
            }),
            Err((code, message, rollback)) => self.error(&req.request_id, code, &message, rollback),
        }
    }

    fn error(&self, id: &str, code: &str, message: &str, rollback: Option<&str>) -> Value {
        json!({"requestId": id, "ok": false, "generation": self.generation,
            "error": {"code": code, "message": message, "rollbackStatus": rollback},
            "status": self.status()})
    }

    fn dispatch(
        &mut self,
        req: &Request,
    ) -> Result<Value, (&'static str, String, Option<&'static str>)> {
        self.recover_network_state();
        // 锁只保护「本实例当前在改动系统网络状态」这段时间。只读操作不碰锁；
        // 启停清理也不碰锁，否则一个拿不到锁的实例连自己的核心都停不掉。
        let mutating = !matches!(
            req.operation.as_str(),
            "capabilities"
                | "status"
                | "stop"
                | "quit"
                | "probe"
                | "startProbe"
                | "pollProbe"
                | "cancelProbe"
        );
        if mutating && !self.acquire_lock() {
            return Err((
                "NETWORK_OWNER_BUSY",
                "另一个实例正在管理系统代理，或数据目录无法加锁".into(),
                None,
            ));
        }
        let result = self.dispatch_locked(req);
        if mutating {
            // 立刻归还：常驻协助进程如果一直攥着锁，普通宿主就再也拿不到，
            // 表现为「系统代理被另一个实例管理」。
            self.release_lock();
        }
        result
    }

    fn dispatch_locked(
        &mut self,
        req: &Request,
    ) -> Result<Value, (&'static str, String, Option<&'static str>)> {
        if matches!(
            req.operation.as_str(),
            "start"
                | "apply"
                | "stop"
                | "quit"
                | "select"
                | "probe"
                | "enableSystemProxy"
                | "disableSystemProxy"
        ) {
            let revision = self.running.as_ref().map(|r| r.config.revision);
            #[cfg(target_os = "android")]
            let revision = revision.or_else(|| self.recovery_config.as_ref().map(|c| c.revision));
            let revision = revision.unwrap_or(0);
            if req.expected_generation != Some(self.generation)
                || req.expected_applied_revision != Some(revision)
            {
                return Err((
                    "STATE_CONFLICT",
                    "Host state changed; query before retrying".into(),
                    None,
                ));
            }
        }
        match req.operation.as_str() {
            "capabilities" => {
                self.recover_network_state();
                Ok(json!({
                    "protocolVersion": PROTOCOL_VERSION,
                    "contractVersion": CONTRACT_VERSION,
                    "coreCommit": CORE_COMMIT,
                    "coreVersion": "1.7.10",
                    "hostVersion": env!("CARGO_PKG_VERSION"),
                    "coreBuildId": format!("{CORE_COMMIT}/floway-host-{}", env!("CARGO_PKG_VERSION")),
                    "patches": ["A001-android-tun-ownership-dns", "A002-android-tun-selection-reset"],
                    "ordinaryProxy": true, "vpn": cfg!(target_os = "android"),
                    "tun": cfg!(target_os = "windows") && elevation::is_elevated()
                        && wintun::locate().is_some(),
                    "elevated": elevation::is_elevated(),
                    "tunDriver": wintun::locate().map(|path| path.display().to_string()),
                    "tunHelperPort": elevation::HELPER_PORT,
                    "tunInstallable": cfg!(target_os = "windows"),
                    "systemProxy": cfg!(target_os = "windows")
                        && app_support_root().is_some(), "subscriptionImport": false,
                    "systemProxyRecoveryError": self.network_recovery_error,
                    "hotReload": false, "applyStrategy": "restart-with-rollback",
                    "socketProtect": cfg!(target_os = "android"), "networkChange": cfg!(target_os = "android"),
                    "delayTest": true,
                    "independentDelayTest": true,
                    "liveSelection": cfg!(target_os = "android"),
                    "knownLimitations": ["ss-native-udp", "direct-dns-fallback-deadline",
                        if cfg!(target_os = "android") { "android-cellular-handover-needs-device-validation" }
                        else { "windows-tun-needs-device-validation" }],
                    "protocols": ["socks5", "http", "ss", "vmess", "vless", "trojan", "anytls", "hysteria", "hysteria2"],
                    "groupTypes": ["select", "url-test", "fallback"],
                    "lazyHealthChecks": false,
                    "dnsResolver": {"modes": ["system", "redir-host"],
                        "transports": ["udp-ipv4", "tcp-ipv4", "dot-ipv4", "doh"],
                        "fallbackFilter": ["ipcidr", "domain-suffix"],
                        "systemDns": false, "fakeIp": false},
                    "ruleTypes": ["DOMAIN", "DOMAIN-SUFFIX", "DOMAIN-KEYWORD", "IP-CIDR", "NETWORK", "DST-PORT", "MATCH"]
                }))
            }
            "status" => {
                #[cfg(target_os = "android")]
                if self
                    .running
                    .as_ref()
                    .is_some_and(|r| r.vpn.cancelled() || !tun_runtime_active(&r.app))
                {
                    self.stop();
                    self.failed = true;
                }
                if let Some(root) = app_support_root()
                    && root.join("state/system-proxy.json").exists()
                    && !system_proxy::is_active(&root)
                {
                    self.network_recovery_error =
                        Some("系统代理事务待恢复或已被外部修改；未覆盖新设置".into());
                }
                Ok(self.status())
            }
            "enableSystemProxy" => {
                let Some(running) = self.running.as_ref() else {
                    return Err((
                        "NOT_RUNNING",
                        "请先启动本地代理，再启用系统代理".into(),
                        None,
                    ));
                };
                let port = running.config.port;
                if running.config.tun_enabled {
                    return Err((
                        "SYSTEM_PROXY_CONFLICT",
                        "TUN 与系统代理互斥，请先关闭 TUN 再开启系统代理".into(),
                        None,
                    ));
                }
                if !socks_ready(port) {
                    return Err((
                        "LISTENER_NOT_READY",
                        "本实例代理监听已失效，未开启系统代理".into(),
                        None,
                    ));
                }
                let root = app_support_root().ok_or((
                    "STORAGE_UNAVAILABLE",
                    "无法确定应用数据目录".into(),
                    None,
                ))?;
                system_proxy::enable(&root, port).map_err(|e| ("SYSTEM_PROXY_FAILED", e, None))?;
                self.network_recovery_error = None;
                self.generation += 1;
                Ok(self.status())
            }
            "disableSystemProxy" => {
                let root = app_support_root().ok_or((
                    "STORAGE_UNAVAILABLE",
                    "无法确定应用数据目录".into(),
                    None,
                ))?;
                system_proxy::restore(&root).map_err(|e| ("SYSTEM_PROXY_CONFLICT", e, None))?;
                self.network_recovery_error = None;
                self.generation += 1;
                Ok(self.status())
            }
            "startProbe" => {
                let config = PreparedConfig::from_arguments(&req.arguments["snapshot"])
                    .map_err(|e| (e.code, e.message, None))?;
                if config.tun_enabled {
                    return Err(("INVALID_ARGUMENT", "测速配置不能启用 TUN".into(), None));
                }
                let names: Vec<String> = serde_json::from_value(req.arguments["names"].clone())
                    .map_err(|_| ("INVALID_ARGUMENT", "测速节点列表无效".into(), None))?;
                if names.is_empty() || names.len() > 1024 {
                    return Err(("INVALID_ARGUMENT", "测速需包含 1–1024 个节点".into(), None));
                }
                let url = req.arguments["url"]
                    .as_str()
                    .unwrap_or("https://www.gstatic.com/generate_204");
                if !url.starts_with("http://") && !url.starts_with("https://") {
                    return Err(("INVALID_ARGUMENT", "测速地址必须为 HTTP(S)".into(), None));
                }
                if self
                    .probe
                    .as_ref()
                    .is_some_and(|job| job.status()["done"] != true)
                {
                    return Err(("PROBE_BUSY", "上一轮测速正在结束，请稍后重试".into(), None));
                }
                self.probe = Some(
                    probe::ProbeJob::start(
                        req.request_id.clone(),
                        config.text,
                        names,
                        url.to_owned(),
                        app_support_root()
                            .unwrap_or_else(|| Path::new(".").to_path_buf())
                            .join("geo"),
                        self.running
                            .as_ref()
                            .map(|running| (running.app.clone(), running.runtime.handle().clone())),
                    )
                    .map_err(|e| ("PROBE_FAILED", e, None))?,
                );
                Ok(self.probe.as_ref().unwrap().status())
            }
            "pollProbe" | "cancelProbe" => {
                let job = self
                    .probe
                    .as_mut()
                    .filter(|job| req.arguments["id"].as_str() == Some(&job.id))
                    .ok_or(("PROBE_NOT_FOUND", "测速任务已结束或被替换".into(), None))?;
                if req.operation == "cancelProbe" {
                    job.cancel();
                }
                Ok(job.status())
            }
            "select" => {
                let config = PreparedConfig::from_arguments(&req.arguments)
                    .map_err(|e| (e.code, e.message, None))?;
                let running = self.running.as_mut().ok_or((
                    "NOT_RUNNING",
                    "连接已停止，请重新连接".into(),
                    None,
                ))?;
                if config.revision <= running.config.revision {
                    return Err(("REVISION_CONFLICT", "Revision must increase".into(), None));
                }
                let changes = selection::plan(&running.config.text, &config.text)
                    .map_err(|e| ("SELECTION_CONFIG_MISMATCH", e, None))?;
                let router = running.app.router.current();
                let mut groups = Vec::new();
                for (name, selected) in changes {
                    let group = router.get_group(&name).ok_or((
                        "INVALID_SELECTION",
                        "策略组已不存在".into(),
                        None,
                    ))?;
                    if group.ty() != vp_router::group::GroupType::Select
                        || !group
                            .member_states()
                            .iter()
                            .any(|(member, _, _)| member.as_ref() == selected)
                    {
                        return Err(("INVALID_SELECTION", "节点不属于手动策略组".into(), None));
                    }
                    let previous = group.selected_name();
                    if previous.as_ref() != selected {
                        groups.push((group, selected, previous));
                    }
                }
                #[cfg(target_os = "android")]
                if running.vpn.cancelled() {
                    return Err(("START_CANCELLED", "连接已停止".into(), None));
                }
                for (group, selected, _) in &groups {
                    if !group.set_selected(selected) {
                        for (group, _, previous) in &groups {
                            group.set_selected(previous);
                        }
                        return Err((
                            "SELECTION_FAILED",
                            "切换失败，已保留原选择".into(),
                            Some("restored"),
                        ));
                    }
                }
                if !groups.is_empty() {
                    #[cfg(target_os = "android")]
                    vp_tun::reset_android_sessions();
                    running.app.conns.close_all();
                }
                running.config = config;
                // No runtime restart: counters, DNS pool, TUN and generation
                // stay alive; the committed snapshot advances atomically.
                Ok(self.status())
            }
            "probe" => {
                let running = self.running.as_ref().ok_or((
                    "NOT_RUNNING",
                    "请先启动代理再测速".into(),
                    None,
                ))?;
                let names = req
                    .arguments
                    .get("names")
                    .and_then(Value::as_array)
                    .ok_or(("INVALID_ARGUMENT", "测速节点列表无效".into(), None))?;
                if names.is_empty() || names.len() > 8 || names.iter().any(|n| !n.is_string()) {
                    return Err(("INVALID_ARGUMENT", "每批测速需包含 1–8 个节点".into(), None));
                }
                let url = req
                    .arguments
                    .get("url")
                    .and_then(Value::as_str)
                    .unwrap_or("https://www.gstatic.com/generate_204")
                    .to_owned();
                if !url.starts_with("http://") && !url.starts_with("https://") {
                    return Err(("INVALID_ARGUMENT", "测速地址必须为 HTTP(S)".into(), None));
                }
                let router = running.app.router.current();
                let names: Vec<String> = names
                    .iter()
                    .filter_map(Value::as_str)
                    .map(str::to_owned)
                    .collect();
                if names.iter().any(|name| router.outbound(name).is_none()) {
                    return Err(("INVALID_ARGUMENT", "测速节点不属于当前配置".into(), None));
                }
                let delays = running.runtime.block_on(async {
                    let mut tasks = tokio::task::JoinSet::new();
                    for name in names {
                        let router = router.clone();
                        let url = url.clone();
                        tasks.spawn(async move {
                            let value = router
                                .url_test_node_with_timeout(&name, &url, Duration::from_secs(4))
                                .await;
                            (name, value.map(i64::from).unwrap_or(-1))
                        });
                    }
                    let mut delays = serde_json::Map::new();
                    while let Some(result) = tasks.join_next().await {
                        if let Ok((name, value)) = result {
                            delays.insert(name, json!(value));
                        }
                    }
                    delays
                });
                Ok(json!({"status": self.status(), "delays": delays}))
            }
            "start" | "apply" => {
                #[cfg(target_os = "android")]
                if android_vpn::current().is_some_and(|s| s.network().0 == 0) {
                    return Err((
                        "NETWORK_UNAVAILABLE",
                        "网络已断开，请等待网络恢复后重试".into(),
                        None,
                    ));
                }
                // Finish disposing the standalone runtime before App assembly
                // publishes a new global node resolver. Its late initialization
                // must never overwrite the user's newly started connection.
                self.probe.take();
                let config = PreparedConfig::from_arguments(&req.arguments)
                    .map_err(|e| (e.code, e.message, None))?;
                if req.operation == "start" && self.running.is_some() {
                    return Err(("ALREADY_RUNNING", "Core is already running".into(), None));
                }
                if req.operation == "apply" {
                    let Some(current) = self.running.as_ref() else {
                        return Err(("NOT_RUNNING", "Core is stopped".into(), None));
                    };
                    if config.revision <= current.config.revision {
                        return Err(("REVISION_CONFLICT", "Revision must increase".into(), None));
                    }
                }
                let root = app_support_root();
                let reenable =
                    !config.tun_enabled && root.as_deref().is_some_and(system_proxy::is_active);
                if let Some(root) = &root
                    && system_proxy::is_active(root)
                {
                    system_proxy::restore(root).map_err(|e| ("SYSTEM_PROXY_CONFLICT", e, None))?;
                }
                let tun_target = config
                    .tun_enabled
                    .then(|| (config.tun_address.clone(), config.tun_netmask.clone()));
                if let (Some(root), Some((address, netmask))) = (&root, &tun_target) {
                    let _ = tun_state::record(root, address, netmask);
                }
                let start = |config: PreparedConfig| -> Result<Running, String> {
                    let tun = config.tun_enabled;
                    let running = Running::start(config)?;
                    if reenable
                        && let Some(root) = &root
                        && let Err(error) = system_proxy::enable(root, running.config.port)
                    {
                        running.stop();
                        return Err(error);
                    }
                    // TUN 只把 fake-IP 网段路由进隧道，域名必须先解析成 fake-IP
                    // 才会进入代理。不接管 DNS 时域名解析成真实 IP，流量走物理
                    // 网卡——表现就是「TUN 开着，出口还是本机 IP」。
                    if tun
                        && cfg!(target_os = "windows")
                        && let Some(root) = &root
                        && let Err(error) = system_dns::enable(root)
                    {
                        running.stop();
                        return Err(format!("TUN 已建立但无法接管系统 DNS：{error}"));
                    }
                    Ok(running)
                };
                let previous = self.running.take().map(|running| {
                    let config = running.config.clone();
                    running.stop();
                    config
                });
                self.generation += 1;
                match start(config) {
                    Ok(running) => {
                        self.running = Some(running);
                        self.failed = false;
                        if tun_target.is_none()
                            && let Some(root) = &root
                        {
                            tun_state::clear(root);
                            // 新配置不再用 TUN：把系统 DNS 还回去。
                            if let Err(error) = system_dns::restore(root) {
                                self.network_recovery_error = Some(error);
                            }
                        }
                        self.dns_hijacked = root.as_deref().is_some_and(system_dns::has_journal);
                        Ok(self.status())
                    }
                    Err(error) => {
                        if let Some(previous) = previous {
                            self.generation += 1;
                            match start(previous) {
                                Ok(restored) => {
                                    let restart_tun = (
                                        restored.config.tun_enabled,
                                        restored.config.tun_address.clone(),
                                        restored.config.tun_netmask.clone(),
                                    );
                                    self.running = Some(restored);
                                    self.failed = false;
                                    if let Some(root) = &root {
                                        if restart_tun.0 {
                                            let _ = tun_state::record(
                                                root,
                                                &restart_tun.1,
                                                &restart_tun.2,
                                            );
                                        } else {
                                            tun_state::clear(root);
                                            // 回滚到非 TUN 配置：DNS 必须一起归还，
                                            // 否则留着 127.0.0.1 而 TUN 不在，整机解析全废。
                                            if let Err(error) = system_dns::restore(root) {
                                                self.network_recovery_error = Some(error);
                                            }
                                        }
                                    }
                                    self.dns_hijacked =
                                        root.as_deref().is_some_and(system_dns::has_journal);
                                    Err(("APPLY_FAILED", error, Some("restored")))
                                }
                                Err(_) => {
                                    self.failed = true;
                                    Err(("ROLLBACK_FAILED", error, Some("failed")))
                                }
                            }
                        } else {
                            self.failed = true;
                            if let (Some(root), Some((address, netmask))) = (&root, &tun_target) {
                                tun_state::cleanup_routes(address, netmask);
                                tun_state::clear(root);
                            }
                            Err(("CORE_START_FAILED", error, None))
                        }
                    }
                }
            }
            "stop" | "quit" => {
                let restore = app_support_root()
                    .map(|root| system_proxy::restore(&root))
                    .unwrap_or(Ok(false));
                self.stop();
                if let Err(error) = restore {
                    self.network_recovery_error = Some(error.clone());
                    return Err(("SYSTEM_PROXY_CONFLICT", error, None));
                }
                self.network_recovery_error = None;
                Ok(self.status())
            }
            #[cfg(target_os = "android")]
            "recoverNetwork" => {
                let revision = req.arguments["networkRevision"].as_u64().ok_or((
                    "INVALID_ARGUMENT",
                    "Missing network revision".into(),
                    None,
                ))?;
                let session = android_vpn::require().map_err(|e| ("START_CANCELLED", e, None))?;
                if !session.network_matches(revision) || session.network().0 == 0 {
                    return Err((
                        "RECOVERY_SUPERSEDED",
                        "网络已变化，等待最新事件".into(),
                        None,
                    ));
                }
                let config = self
                    .running
                    .as_ref()
                    .map(|r| r.config.clone())
                    .or_else(|| self.recovery_config.clone())
                    .ok_or(("NOT_RUNNING", "连接已停止".into(), None))?;
                self.recovery_config = Some(config.clone());
                self.probe.take();
                if let Some(running) = self.running.take() {
                    running.stop();
                }
                if !session.network_matches(revision) || session.network().0 == 0 {
                    return Err((
                        "RECOVERY_SUPERSEDED",
                        "网络已变化，等待最新事件".into(),
                        None,
                    ));
                }
                self.generation += 1;
                let running =
                    Running::start(config).map_err(|e| ("NETWORK_RECOVERY_FAILED", e, None))?;
                if !session.network_matches(revision) {
                    running.stop();
                    return Err((
                        "RECOVERY_SUPERSEDED",
                        "网络已变化，等待最新事件".into(),
                        None,
                    ));
                }
                self.running = Some(running);
                self.recovery_config = None;
                self.failed = false;
                Ok(self.status())
            }
            _ => Err((
                "UNSUPPORTED_OPERATION",
                "Operation is not supported".into(),
                None,
            )),
        }
    }

    pub fn status(&self) -> Value {
        #[cfg(target_os = "android")]
        if self.running.is_none()
            && let Some(config) = &self.recovery_config
        {
            return json!({"state": "recovering", "generation": self.generation,
                "appliedRevision": config.revision, "configHash": config.hash,
                "mixedPort": config.port, "upload": 0, "download": 0, "connections": 0,
                "selected": null, "systemProxy": false, "tunEnabled": false,
                "tunRequested": true, "vpn": android_vpn::diagnostics()});
        }
        // 系统代理是否生效只看恢复日志与实际 WinINet 值，与锁无关：
        // 锁只表示「此刻有人正在改动」，不代表代理开着。
        let system_proxy = app_support_root()
            .as_deref()
            .is_some_and(system_proxy::is_active);
        if let Some(running) = &self.running {
            let stats = running.app.stats.snapshot();
            let router = running.app.router.current();
            let selected = router
                .get_group("PROXY")
                .map(|g| g.selected_name().to_string());
            let selections: serde_json::Map<String, Value> = router
                .groups()
                .iter()
                .filter(|(_, group)| group.ty() == vp_router::group::GroupType::Select)
                .map(|(name, group)| (name.clone(), json!(group.selected_name().as_ref())))
                .collect();
            #[cfg(target_os = "android")]
            let vpn_diagnostics = android_vpn::diagnostics();
            #[cfg(not(target_os = "android"))]
            let vpn_diagnostics = Value::Null;
            json!({"state": "running", "generation": self.generation,
                "vpn": vpn_diagnostics,
                "appliedRevision": running.config.revision, "configHash": running.config.hash,
                "mixedPort": running.config.port, "upload": stats.upload,
                "download": stats.download, "connections": running.app.conns.list().len(),
                "selected": selected, "systemProxy": system_proxy,
                "selections": selections,
                "tunEnabled": running.config.tun_enabled && tun_runtime_active(&running.app),
                "tunRequested": running.config.tun_enabled,
                "tunAutoRoute": running.config.tun_auto_route,
                "tunDnsHijacked": self.dns_hijacked,
                "configWarnings": running.config.warnings,
                "tunRecovery": self.tun_recovery,
                "systemProxyRecoveryError": self.network_recovery_error})
        } else {
            json!({"state": if self.failed {"failed"} else {"stopped"},
                "generation": self.generation, "appliedRevision": 0,
                "configHash": null, "mixedPort": null,
                "upload": 0, "download": 0, "connections": 0, "selected": null,
                "systemProxy": system_proxy, "tunEnabled": false, "tunAutoRoute": false,
                "tunDnsHijacked": false,
                "configWarnings": Vec::<String>::new(),
                "tunRecovery": self.tun_recovery,
                "systemProxyRecoveryError": self.network_recovery_error})
        }
    }

    pub fn stop(&mut self) {
        #[cfg(target_os = "android")]
        {
            self.recovery_config = None;
        }
        if let Some(job) = &mut self.probe {
            job.cancel();
        }
        if let Some(root) = app_support_root()
            && let Err(error) = system_proxy::restore(&root)
        {
            self.network_recovery_error = Some(error);
        }
        // DNS 必须先还回去：留着 127.0.0.1 而内核已停，整机域名解析全废。
        if let Some(root) = app_support_root()
            && let Err(error) = system_dns::restore(&root)
        {
            self.network_recovery_error = Some(error);
        }
        self.dns_hijacked = false;
        if let Some(running) = self.running.take() {
            let tun = (
                running.config.tun_enabled,
                running.config.tun_address.clone(),
                running.config.tun_netmask.clone(),
            );
            running.stop();
            if tun.0
                && let Some(root) = app_support_root()
            {
                tun_state::cleanup_routes(&tun.1, &tun.2);
                tun_state::clear(&root);
            }
        }
        self.failed = false;
    }

    /// 尝试在本次变更期间独占数据目录的网络状态锁。
    fn acquire_lock(&mut self) -> bool {
        if self.network_lock.is_some() {
            return true;
        }
        let Some(root) = app_support_root() else {
            // 没有数据目录就没有共享状态可争，单实例场景直接放行。
            return true;
        };
        let lock = (|| -> std::io::Result<std::fs::File> {
            std::fs::create_dir_all(root.join("state"))?;
            let file = std::fs::OpenOptions::new()
                .create(true)
                .truncate(false)
                .read(true)
                .write(true)
                .open(root.join("state/network.lock"))?;
            file.try_lock().map_err(std::io::Error::other)?;
            Ok(file)
        })();
        match lock {
            Ok(file) => {
                self.network_lock = Some(file);
                true
            }
            Err(_) => {
                self.network_recovery_error =
                    Some("系统代理管理锁被其他实例占用，请稍后重试".into());
                false
            }
        }
    }

    fn release_lock(&mut self) {
        // drop 关闭句柄即释放文件锁。
        self.network_lock = None;
    }

    fn recover_network_state(&mut self) {
        if self.network_recovered {
            return;
        }
        self.network_recovered = true;
        let Some(root) = app_support_root() else {
            return;
        };
        self.tun_recovery = tun_state::recover(&root);
        // 上次异常退出可能把 DNS 留在 127.0.0.1：内核已经不在，整机解析会全废。
        if system_dns::has_journal(&root)
            && let Err(error) = system_dns::restore(&root)
        {
            self.network_recovery_error = Some(error);
        }
        // 恢复遗留事务需要独占锁；失败就如实报告，但不把锁留给自己。
        if self.acquire_lock()
            && let Err(error) = system_proxy::restore(&root)
        {
            self.network_recovery_error = Some(error);
        }
        self.release_lock();
    }
}

fn app_support_root() -> Option<std::path::PathBuf> {
    // 测试里用线程本地覆盖：cargo 每个测试一个线程，进程级环境变量会被
    // 并行执行的其它用例看到，导致它们莫名其妙地去抢网络锁。
    #[cfg(test)]
    if let Some(root) = tests::support_root_override() {
        return Some(root);
    }
    #[cfg(target_os = "android")]
    if let Some(root) = ANDROID_SUPPORT_ROOT.get() {
        return Some(root.clone());
    }
    std::env::var_os("FLVP_APP_SUPPORT_DIR").map(std::path::PathBuf::from)
}

impl Drop for Host {
    fn drop(&mut self) {
        self.stop();
    }
}

pub fn init_logging() {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        let _ = tracing_subscriber::fmt()
            .with_env_filter("warn")
            .with_ansi(false)
            .with_writer(std::io::stderr)
            .try_init();
    });
}

fn global_request(text: &str) -> String {
    static HOST: OnceLock<Mutex<Host>> = OnceLock::new();
    init_logging();
    let result = std::panic::catch_unwind(|| {
        HOST.get_or_init(|| Mutex::new(Host::default()))
            .lock()
            .map(|mut host| host.request(text))
    });
    match result {
        Ok(Ok(value)) => value.to_string(),
        _ => json!({"requestId": "", "ok": false, "generation": 0,
            "error": {"code": "HOST_FAILURE", "message": "Native host failure; restart required"}})
        .to_string(),
    }
}

/// Host-owned result: the caller must release it with flvp_host_free_string.
/// # Safety
/// Input must point to a valid NUL-terminated UTF-8 buffer for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn flvp_host_request(input: *const c_char) -> *mut c_char {
    if input.is_null() {
        return std::ptr::null_mut();
    }
    let Ok(text) = (unsafe { CStr::from_ptr(input) }).to_str() else {
        return std::ptr::null_mut();
    };
    CString::new(global_request(text))
        .map(CString::into_raw)
        .unwrap_or(std::ptr::null_mut())
}

/// # Safety
/// Only pass NULL or a result returned by flvp_host_request, exactly once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn flvp_host_free_string(value: *mut c_char) {
    if !value.is_null() {
        drop(unsafe { CString::from_raw(value) });
    }
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_io_flvpcore_app_CoreNative_configureSupportDirectory(
    mut env: jni::JNIEnv,
    _class: jni::objects::JClass,
    input: jni::objects::JString,
) -> jni::sys::jboolean {
    let text: String = match env.get_string(&input) {
        Ok(value) => value.into(),
        Err(_) => return jni::sys::JNI_FALSE,
    };
    let root = std::path::PathBuf::from(text);
    if !root.is_absolute() || std::fs::create_dir_all(&root).is_err() {
        return jni::sys::JNI_FALSE;
    }
    let Ok(root) = root.canonicalize() else {
        return jni::sys::JNI_FALSE;
    };
    let _ = ANDROID_SUPPORT_ROOT.set(root.clone());
    u8::from(ANDROID_SUPPORT_ROOT.get() == Some(&root))
}

#[cfg(target_os = "android")]
#[unsafe(no_mangle)]
pub extern "system" fn Java_io_flvpcore_app_CoreNative_request(
    mut env: jni::JNIEnv,
    _class: jni::objects::JClass,
    input: jni::objects::JString,
) -> jni::sys::jstring {
    let text: String = match env.get_string(&input) {
        Ok(value) => value.into(),
        Err(_) => return std::ptr::null_mut(),
    };
    env.new_string(global_request(&text))
        .map(|s| s.into_raw())
        .unwrap_or(std::ptr::null_mut())
}

#[cfg(test)]
mod tests {
    use super::*;
    use sha2::{Digest, Sha256};
    use std::net::TcpListener;

    thread_local! {
        /// 本线程解析出的应用数据目录；只影响发起测试的线程。
        static SUPPORT_ROOT: std::cell::RefCell<Option<std::path::PathBuf>> =
            const { std::cell::RefCell::new(None) };
    }

    pub(super) fn support_root_override() -> Option<std::path::PathBuf> {
        SUPPORT_ROOT.with(|root| root.borrow().clone())
    }

    /// 把支持目录绑定到本线程，并在作用域结束时还原。
    struct SupportRoot(std::path::PathBuf);
    impl SupportRoot {
        fn new(tag: &str) -> Self {
            let dir = std::env::temp_dir().join(format!("flvp-{tag}-{}", std::process::id()));
            let _ = std::fs::remove_dir_all(&dir);
            std::fs::create_dir_all(&dir).unwrap();
            SUPPORT_ROOT.with(|root| *root.borrow_mut() = Some(dir.clone()));
            Self(dir)
        }
    }
    impl Drop for SupportRoot {
        fn drop(&mut self) {
            SUPPORT_ROOT.with(|root| *root.borrow_mut() = None);
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn port() -> u16 {
        TcpListener::bind("127.0.0.1:0")
            .unwrap()
            .local_addr()
            .unwrap()
            .port()
    }

    fn arguments(port: u16, revision: u64) -> Value {
        let text = json!({"mixed-port": port, "allow-lan": false,
            "bind-address": "127.0.0.1", "mode": "rule", "log-level": "warn",
            "ipv6": false, "dns": {"enable": false},
            "tun": {"enable": false, "auto-route": false},
            "proxies": [], "proxy-groups": [{"name": "PROXY", "type": "select", "proxies": ["DIRECT"]}],
            "rules": ["MATCH,DIRECT"]}).to_string();
        let hash = format!("{:x}", Sha256::digest(text.as_bytes()));
        json!({"config": text, "configHash": hash, "revision": revision})
    }

    fn call(host: &mut Host, operation: &str, args: Value) -> Value {
        let revision = host.status()["appliedRevision"].as_u64().unwrap();
        host.request(
            &json!({"requestId":"test", "operation":operation,
            "expectedGeneration":host.generation, "expectedAppliedRevision":revision,
            "arguments":args})
            .to_string(),
        )
    }

    #[test]
    fn live_selection_keeps_runtime_and_rollback_uses_selected_snapshot() {
        fn snapshot(port: u16, revision: u64, selected: &str, rule: &str) -> Value {
            let mut args = arguments(port, revision);
            let mut config: Value = serde_json::from_str(args["config"].as_str().unwrap()).unwrap();
            config["rules"] = json!([rule]);
            config["proxy-groups"][0]["proxies"] = if selected == "DIRECT" {
                json!(["DIRECT", "REJECT"])
            } else {
                json!(["REJECT", "DIRECT"])
            };
            let text = config.to_string();
            args["configHash"] = json!(format!("{:x}", Sha256::digest(text.as_bytes())));
            args["config"] = json!(text);
            args
        }
        let mut host = Host::default();
        let port = port();
        assert_eq!(
            call(
                &mut host,
                "start",
                snapshot(port, 1, "DIRECT", "MATCH,PROXY")
            )["ok"],
            true
        );
        let app = host.running.as_ref().unwrap().app.clone();
        let generation = host.generation;
        let selected = snapshot(port, 2, "REJECT", "MATCH,PROXY");
        assert_eq!(call(&mut host, "select", selected.clone())["ok"], true);
        assert_eq!(host.generation, generation);
        assert!(Arc::ptr_eq(&app, &host.running.as_ref().unwrap().app));
        assert!(socks_ready(port));
        assert_eq!(host.status()["selected"], "REJECT");
        assert_eq!(host.status()["appliedRevision"], 2);
        assert_eq!(host.status()["configHash"], selected["configHash"]);
        assert_eq!(
            call(
                &mut host,
                "select",
                snapshot(port, 3, "DIRECT", "MATCH,DIRECT")
            )["error"]["code"],
            "SELECTION_CONFIG_MISMATCH"
        );
        assert_eq!(host.status()["selected"], "REJECT");
        let occupied = TcpListener::bind("127.0.0.1:0").unwrap();
        let failed = call(
            &mut host,
            "apply",
            snapshot(
                occupied.local_addr().unwrap().port(),
                3,
                "DIRECT",
                "MATCH,PROXY",
            ),
        );
        assert_eq!(failed["error"]["rollbackStatus"], "restored");
        assert_eq!(host.status()["selected"], "REJECT");
        assert_eq!(host.status()["appliedRevision"], 2);
        host.stop();
    }

    #[test]
    fn failed_bind_does_not_report_running() {
        let occupied = TcpListener::bind("127.0.0.1:0").unwrap();
        let p = occupied.local_addr().unwrap().port();
        let mut host = Host::default();
        let response = call(&mut host, "start", arguments(p, 1));
        assert_eq!(response["ok"], false);
        assert_eq!(response["error"]["code"], "CORE_START_FAILED");
        assert_ne!(host.status()["state"], "running");
    }

    #[test]
    fn apply_failure_restores_old_listener_and_revision() {
        let mut host = Host::default();
        let p = port();
        assert_eq!(call(&mut host, "start", arguments(p, 1))["ok"], true);
        let occupied = TcpListener::bind("127.0.0.1:0").unwrap();
        let response = call(
            &mut host,
            "apply",
            arguments(occupied.local_addr().unwrap().port(), 2),
        );
        assert_eq!(response["error"]["rollbackStatus"], "restored");
        assert_eq!(host.status()["appliedRevision"], 1);
        assert!(socks_ready(p));
        assert_eq!(call(&mut host, "stop", json!({}))["ok"], true);
        assert!(TcpListener::bind(("127.0.0.1", p)).is_ok());
    }

    #[test]
    fn independent_probe_never_binds_or_changes_user_status() {
        let mut host = Host::default();
        let occupied = TcpListener::bind("127.0.0.1:0").unwrap();
        let origin = TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/check", origin.local_addr().unwrap());
        origin.set_nonblocking(true).unwrap();
        let server = std::thread::spawn(move || {
            let start = std::time::Instant::now();
            while start.elapsed() < Duration::from_secs(3) {
                if let Ok((mut socket, _)) = origin.accept() {
                    socket.set_nonblocking(false).unwrap();
                    socket
                        .set_read_timeout(Some(Duration::from_secs(2)))
                        .unwrap();
                    let mut request = [0; 4096];
                    assert!(socket.read(&mut request).unwrap() > 0);
                    socket.write_all(b"HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").unwrap();
                    return;
                }
                std::thread::sleep(Duration::from_millis(5));
            }
            panic!("independent probe never reached origin");
        });
        let before = host.status();
        assert_eq!(
            call(
                &mut host,
                "startProbe",
                json!({"snapshot": arguments(occupied.local_addr().unwrap().port(), 1), "names": ["DIRECT"], "url": url})
            )["ok"],
            true
        );
        let result = wait_probe(&mut host);
        assert!(result["delays"]["DIRECT"].as_i64().unwrap() >= 0);
        assert_eq!(result["error"], Value::Null);
        assert_eq!(host.status(), before);
        server.join().unwrap();
    }

    fn wait_probe(host: &mut Host) -> Value {
        let start = std::time::Instant::now();
        loop {
            let progress = call(host, "pollProbe", json!({"id": "test"}));
            assert_eq!(progress["ok"], true);
            if progress["result"]["done"] == true {
                return progress["result"].clone();
            }
            assert!(
                start.elapsed() < Duration::from_secs(3),
                "probe did not finish: {progress}"
            );
            std::thread::sleep(Duration::from_millis(5));
        }
    }

    #[test]
    fn stop_cancels_an_independent_probe_and_releases_its_socket() {
        let mut host = Host::default();
        let mixed = port();
        assert_eq!(call(&mut host, "start", arguments(mixed, 1))["ok"], true);
        let origin = TcpListener::bind("127.0.0.1:0").unwrap();
        origin.set_nonblocking(true).unwrap();
        let url = format!("http://{}/stall", origin.local_addr().unwrap());
        assert_eq!(
            call(
                &mut host,
                "startProbe",
                json!({"snapshot": arguments(mixed, 1), "names": ["DIRECT"], "url": url})
            )["ok"],
            true
        );
        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        let mut socket = loop {
            if let Ok((socket, _)) = origin.accept() {
                break socket;
            }
            assert!(std::time::Instant::now() < deadline);
            std::thread::sleep(Duration::from_millis(5));
        };
        socket.set_nonblocking(false).unwrap();
        socket
            .set_read_timeout(Some(Duration::from_secs(1)))
            .unwrap();
        let mut request = [0; 4096];
        assert!(socket.read(&mut request).unwrap() > 0);
        assert_eq!(
            call(&mut host, "cancelProbe", json!({"id": "stale"}))["error"]["code"],
            "PROBE_NOT_FOUND"
        );
        let start = std::time::Instant::now();
        assert_eq!(call(&mut host, "stop", json!({}))["ok"], true);
        assert!(start.elapsed() < Duration::from_millis(500));
        assert_eq!(wait_probe(&mut host)["cancelled"], true);
        assert_eq!(socket.read(&mut request).unwrap(), 0);
        assert!(TcpListener::bind(("127.0.0.1", mixed)).is_ok());
    }

    #[test]
    fn independent_probe_reports_connection_failure_and_can_run_again() {
        let mut host = Host::default();
        for _ in 0..2 {
            let args = json!({"snapshot": arguments(port(), 1), "names": ["DIRECT"], "url": format!("http://127.0.0.1:{}/check", port())});
            assert_eq!(call(&mut host, "startProbe", args)["ok"], true);
            assert_eq!(wait_probe(&mut host)["delays"]["DIRECT"], -1);
            assert_eq!(host.status()["state"], "stopped");
        }
    }

    #[test]
    fn probe_checks_http_response_without_changing_configuration() {
        let mut host = Host::default();
        assert_eq!(call(&mut host, "start", arguments(port(), 1))["ok"], true);
        let origin = TcpListener::bind("127.0.0.1:0").unwrap();
        origin.set_nonblocking(true).unwrap();
        let url = format!("http://{}/generate_204", origin.local_addr().unwrap());
        let server = std::thread::spawn(move || {
            let start = std::time::Instant::now();
            while start.elapsed() < Duration::from_secs(6) {
                if let Ok((mut socket, _)) = origin.accept() {
                    socket
                        .set_read_timeout(Some(Duration::from_secs(2)))
                        .unwrap();
                    let mut request = [0; 4096];
                    assert!(socket.read(&mut request).unwrap() > 0);
                    socket.write_all(b"HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").unwrap();
                    return;
                }
                std::thread::sleep(Duration::from_millis(10));
            }
            panic!("probe never reached origin");
        });
        let before = host.status();
        let response = call(&mut host, "probe", json!({"names": ["DIRECT"], "url": url}));
        assert_eq!(response["ok"], true);
        assert!(response["result"]["delays"]["DIRECT"].as_i64().unwrap() >= 0);
        assert_eq!(host.status()["appliedRevision"], before["appliedRevision"]);
        assert_eq!(host.status()["selected"], before["selected"]);
        assert_eq!(
            call(&mut host, "probe", json!({"names": ["missing"]}))["error"]["code"],
            "INVALID_ARGUMENT"
        );
        call(&mut host, "stop", json!({}));
        server.join().unwrap();
    }

    #[test]
    fn rejects_stale_mutations_and_hash_mismatch() {
        let mut host = Host::default();
        let mut args = arguments(port(), 1);
        args["configHash"] = json!("incorrect");
        assert_eq!(
            call(&mut host, "start", args)["error"]["code"],
            "CONFIG_REJECTED"
        );
        let stale = host.request(r#"{"requestId":"stale","operation":"stop","expectedGeneration":9,"expectedAppliedRevision":0}"#);
        assert_eq!(stale["error"]["code"], "STATE_CONFLICT");
    }

    #[test]
    fn geo_rules_need_local_databases() {
        // SAFETY: 测试进程内单线程设置环境变量，不改动其它全局状态。
        unsafe { std::env::set_var("FLVP_GEO_DIR", "C:/__flvp_missing_geo__") };
        let args = arguments(port(), 1);
        let mut config: Value = serde_json::from_str(args["config"].as_str().unwrap()).unwrap();
        config["rules"] = json!(["GEOIP,CN,DIRECT", "MATCH,DIRECT"]);
        let error = config::validate(&config.to_string()).unwrap_err();
        assert!(error.contains("geoip.dat"), "{error}");
        config["rules"] = json!(["GEOSITE,cn,DIRECT", "MATCH,DIRECT"]);
        let error = config::validate(&config.to_string()).unwrap_err();
        assert!(error.contains("geosite.dat"), "{error}");
    }

    #[test]
    fn only_reads_and_cleanup_leave_the_network_lock_free() {
        // 复现场景：常驻协助进程收过 capabilities/status 后仍攥着锁，导致后来
        // 的普通宿主永远拿不到，界面显示「系统代理被另一个实例管理」。
        let _root = SupportRoot::new("lock");
        let mut host = Host::default();
        assert_eq!(call(&mut host, "capabilities", json!({}))["ok"], true);
        assert_eq!(call(&mut host, "status", json!({}))["ok"], true);
        // 只读请求跑完必须归还锁：新宿主能立刻再次拿到。
        let mut second = Host::default();
        assert!(second.acquire_lock(), "只读请求结束后仍占着网络锁");
        second.release_lock();
        assert_eq!(call(&mut host, "stop", json!({}))["ok"], true);
    }

    #[test]
    fn mutation_reports_busy_while_another_holder_exists() {
        let _root = SupportRoot::new("busy");
        let mut holder = Host::default();
        assert!(holder.acquire_lock());
        let mut other = Host::default();
        let response = call(&mut other, "select", json!({"name": "PROXY"}));
        assert_eq!(response["error"]["code"], "NETWORK_OWNER_BUSY");
        // 变更失败后不得把锁顺走，否则持有者释放后仍会互相卡死。
        holder.release_lock();
        assert!(other.acquire_lock());
        other.release_lock();
    }

    #[test]
    fn refuses_vpn_and_unknown_rules_before_start() {
        let args = arguments(port(), 1);
        let mut config: Value = serde_json::from_str(args["config"].as_str().unwrap()).unwrap();
        config["tun"] = json!({"enable": true, "auto-route": true, "stack": "mixed"});
        let validated = config::validate(&config.to_string()).unwrap();
        assert!(validated.tun_enabled && validated.tun_auto_route);
        assert!(validated.warnings.iter().any(|w| w.contains("stack")));
        config["tun"] = json!({"enable": true, "unexpected-key": 1});
        let error = config::validate(&config.to_string()).unwrap_err();
        assert!(error.contains("unexpected-key"), "{error}");
        if !elevation::is_elevated() {
            use sha2::Digest;
            let mut payload = arguments(port(), 1);
            let mut tun_config: Value =
                serde_json::from_str(payload["config"].as_str().unwrap()).unwrap();
            tun_config["tun"] = json!({"enable": true});
            let text = tun_config.to_string();
            payload["configHash"] = json!(format!("{:x}", sha2::Sha256::digest(text.as_bytes())));
            payload["config"] = json!(text);
            let rejected = config::PreparedConfig::from_arguments(&payload)
                .err()
                .unwrap();
            assert_eq!(rejected.code, "TUN_REQUIRES_ADMIN");
        }
        config["tun"]["enable"] = json!(false);
        config["rules"] = json!(["UNKNOWN,example.org,DIRECT", "MATCH,DIRECT"]);
        assert!(config::validate(&config.to_string()).is_err());
    }
}
