//! Android's service owns the VPN permission. This module owns a duplicate of
//! its TUN descriptor and protects every Internet socket created by this .so.
//! No package exclusions or process-wide network binding are used.
use std::os::fd::{AsRawFd, BorrowedFd, OwnedFd};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock, Weak};

use jni::objects::{GlobalRef, JClass, JObject, JValue};
use jni::sys::{JNI_FALSE, jboolean, jint, jlong};
use jni::{JNIEnv, JavaVM};
use libc::{addrinfo, c_char, c_int};

static JVM: OnceLock<JavaVM> = OnceLock::new();
static SESSION: Mutex<Option<Arc<Session>>> = Mutex::new(None);

pub struct Session {
    epoch: i64,
    service: GlobalRef,
    network: Mutex<(u64, u64)>, // handle, monotonically increasing revision
    fd: Mutex<Option<OwnedFd>>,
    cancelled: AtomicBool,
    app: Mutex<Weak<vp_app::App>>,
    protected: AtomicU64,
    rejected: AtomicU64,
    bound: AtomicU64,
    bind_failures: AtomicU64,
    offline_sockets: AtomicU64,
}

impl Session {
    pub fn network(&self) -> (u64, u64) {
        *self.network.lock().unwrap_or_else(|e| e.into_inner())
    }

    pub fn network_matches(&self, revision: u64) -> bool {
        !self.cancelled() && self.network().1 == revision
    }
    pub fn cancelled(&self) -> bool {
        self.cancelled.load(Ordering::SeqCst)
    }

    pub fn duplicate_tun(&self) -> Result<OwnedFd, String> {
        if self.cancelled() {
            return Err("VPN 连接已取消".into());
        }
        self.fd
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_ref()
            .ok_or_else(|| "VPN 描述符已关闭".to_owned())?
            .try_clone()
            .map_err(|_| "无法复制 VPN 描述符".into())
    }

    pub fn attach(&self, app: &Arc<vp_app::App>) -> bool {
        let mut guard = self.app.lock().unwrap_or_else(|e| e.into_inner());
        if self.cancelled() {
            return false;
        }
        *guard = Arc::downgrade(app);
        true
    }

    fn cancel(&self) {
        self.cancelled.store(true, Ordering::SeqCst);
        self.fd.lock().unwrap_or_else(|e| e.into_inner()).take();
        let app = self.app.lock().unwrap_or_else(|e| e.into_inner()).upgrade();
        if let Some(app) = app {
            if let Some(tun) = app
                .tun_runtime
                .write()
                .unwrap_or_else(|e| e.into_inner())
                .take()
            {
                tun.shutdown();
            }
            app.conns.close_all();
            app.router.current().abort_background_tasks();
        }
    }

    fn protect(&self, fd: c_int) -> bool {
        let result = (|| {
            if self.cancelled() {
                return None;
            }
            let mut env = JVM.get()?.attach_current_thread().ok()?;
            let result = env.call_method(
                self.service.as_obj(),
                "protectSocket",
                "(I)Z",
                &[JValue::Int(fd)],
            );
            // Never leave a pending Java exception on a Tokio worker.
            if env.exception_check().unwrap_or(true) {
                let _ = env.exception_clear();
                return None;
            }
            result.ok()?.z().ok().filter(|ok| *ok)
        })()
        .is_some();
        if result {
            self.protected.fetch_add(1, Ordering::Relaxed);
        } else {
            self.rejected.fetch_add(1, Ordering::Relaxed);
        }
        if !result {
            return false;
        }
        let binding = self.network.lock().unwrap_or_else(|e| e.into_inner());
        if binding.0 == 0 {
            self.offline_sockets.fetch_add(1, Ordering::Relaxed);
            return false;
        }
        // Bind the new descriptor before any connect/send, including sockets
        // created by QUIC/DNS dependencies. No process-wide network binding.
        if unsafe { android_setsocknetwork(binding.0, fd) } != 0 {
            self.bind_failures.fetch_add(1, Ordering::Relaxed);
            return false;
        }
        self.bound.fetch_add(1, Ordering::Relaxed);
        true
    }
}

pub fn current() -> Option<Arc<Session>> {
    SESSION.lock().unwrap_or_else(|e| e.into_inner()).clone()
}

pub fn require() -> Result<Arc<Session>, String> {
    current()
        .filter(|s| !s.cancelled())
        .ok_or_else(|| "Android VPN 尚未授权或隧道已关闭".into())
}

pub fn diagnostics() -> serde_json::Value {
    match current() {
        Some(s) => serde_json::json!({"active": !s.cancelled(),
            "protectedSockets": s.protected.load(Ordering::Relaxed),
            "protectFailures": s.rejected.load(Ordering::Relaxed),
            "boundSockets": s.bound.load(Ordering::Relaxed),
            "bindFailures": s.bind_failures.load(Ordering::Relaxed),
            "offlineSockets": s.offline_sockets.load(Ordering::Relaxed),
            "networkHandle": s.network().0, "networkRevision": s.network().1}),
        None => serde_json::json!({"active": false, "protectedSockets": 0, "protectFailures": 0}),
    }
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_io_flvpcore_app_CoreNative_beginVpn(
    env: JNIEnv,
    _class: JClass,
    service: JObject,
    fd: jint,
    network: jlong,
    epoch: jlong,
    network_revision: jlong,
) -> jboolean {
    let result = (|| {
        if fd < 0 || network == 0 {
            return None;
        }
        if JVM.get().is_none() {
            let _ = JVM.set(env.get_java_vm().ok()?);
        }
        let service = env.new_global_ref(service).ok()?;
        // Kotlin keeps the descriptor open until this synchronous call returns.
        let fd = unsafe { BorrowedFd::borrow_raw(fd) }
            .try_clone_to_owned()
            .ok()?;
        let mut current = SESSION.lock().unwrap_or_else(|e| e.into_inner());
        if current.is_some() {
            return None;
        }
        *current = Some(Arc::new(Session {
            epoch,
            service,
            network: Mutex::new((network as u64, network_revision as u64)),
            fd: Mutex::new(Some(fd)),
            cancelled: AtomicBool::new(false),
            app: Mutex::new(Weak::new()),
            protected: AtomicU64::new(0),
            rejected: AtomicU64::new(0),
            bound: AtomicU64::new(0),
            bind_failures: AtomicU64::new(0),
            offline_sockets: AtomicU64::new(0),
        }));
        Some(())
    })();
    if result.is_some() { 1 } else { JNI_FALSE }
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_io_flvpcore_app_CoreNative_updateNetwork(
    _env: JNIEnv,
    _class: JClass,
    epoch: jlong,
    network: jlong,
    revision: jlong,
) -> jboolean {
    let Some(session) = current().filter(|s| s.epoch == epoch && !s.cancelled()) else {
        return JNI_FALSE;
    };
    {
        let mut binding = session.network.lock().unwrap_or_else(|e| e.into_inner());
        if revision <= binding.1 as i64 {
            return JNI_FALSE;
        }
        *binding = (network as u64, revision as u64);
    }
    vp_tun::reset_android_sessions();
    if let Some(app) = session
        .app
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .upgrade()
    {
        app.conns.close_all();
    }
    1
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_io_flvpcore_app_CoreNative_cancelVpn(
    _env: JNIEnv,
    _class: JClass,
    epoch: jlong,
) {
    if let Some(session) = current().filter(|s| s.epoch == epoch) {
        session.cancel();
    }
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_io_flvpcore_app_CoreNative_endVpn(
    _env: JNIEnv,
    _class: JClass,
    epoch: jlong,
) {
    let mut current = SESSION.lock().unwrap_or_else(|e| e.into_inner());
    if current.as_ref().is_some_and(|s| s.epoch == epoch)
        && let Some(session) = current.take()
    {
        session.cancel();
    }
}

unsafe extern "C" {
    fn android_setsocknetwork(network: u64, fd: c_int) -> c_int;
    fn __real_socket(domain: c_int, kind: c_int, protocol: c_int) -> c_int;
    fn __real_getaddrinfo(
        node: *const c_char,
        service: *const c_char,
        hints: *const addrinfo,
        result: *mut *mut addrinfo,
    ) -> c_int;
}
#[link(name = "android")]
unsafe extern "C" {
    fn android_getaddrinfofornetwork(
        network: u64,
        node: *const c_char,
        service: *const c_char,
        hints: *const addrinfo,
        result: *mut *mut addrinfo,
    ) -> c_int;
}

/// Linker wrapping applies only inside libflvp_host.so. Failure is closed:
/// no unprotected TCP/UDP socket can subsequently connect into our own VPN.
#[unsafe(no_mangle)]
unsafe extern "C" fn __wrap_socket(domain: c_int, kind: c_int, protocol: c_int) -> c_int {
    let fd = unsafe { __real_socket(domain, kind, protocol) };
    if fd >= 0
        && (domain == libc::AF_INET || domain == libc::AF_INET6)
        && let Some(session) = current()
        && !session.protect(fd)
    {
        unsafe {
            libc::close(fd);
            *libc::__errno() = libc::EPERM;
        }
        return -1;
    }
    fd
}

/// libc's resolver creates sockets internally, outside --wrap=socket. Resolve
/// explicitly on the physical Network selected before Builder.establish().
#[unsafe(no_mangle)]
unsafe extern "C" fn __wrap_getaddrinfo(
    node: *const c_char,
    service: *const c_char,
    hints: *const addrinfo,
    result: *mut *mut addrinfo,
) -> c_int {
    if let Some(session) = current() {
        let binding = session.network();
        if session.cancelled() || binding.0 == 0 {
            return libc::EAI_AGAIN;
        }
        let code =
            unsafe { android_getaddrinfofornetwork(binding.0, node, service, hints, result) };
        if session.cancelled() || session.network() != binding {
            if code == 0 && !result.is_null() {
                unsafe {
                    libc::freeaddrinfo(*result);
                    *result = std::ptr::null_mut();
                }
            }
            libc::EAI_AGAIN
        } else {
            code
        }
    } else {
        unsafe { __real_getaddrinfo(node, service, hints, result) }
    }
}

pub fn fd_number(fd: &OwnedFd) -> i32 {
    fd.as_raw_fd()
}
