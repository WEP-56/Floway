//! Disposable measurement runtime. No proxy/DNS listeners, TUN, service or
//! user connection state is created; cancellation also drops active sockets.
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::Duration;

use serde_json::{Value, json};
use tokio::sync::oneshot;
use vp_app::App;
use vp_config::Format;

#[derive(Default)]
struct Progress {
    done: bool,
    cancelled: bool,
    error: Option<String>,
    delays: serde_json::Map<String, Value>,
}

pub struct ProbeJob {
    pub id: String,
    progress: Arc<Mutex<Progress>>,
    cancel: Option<oneshot::Sender<()>>,
    worker: Option<JoinHandle<()>>,
}

impl ProbeJob {
    pub fn start(
        id: String,
        config: String,
        names: Vec<String>,
        url: String,
        base: PathBuf,
        running: Option<(Arc<App>, tokio::runtime::Handle)>,
    ) -> Result<Self, String> {
        let progress = Arc::new(Mutex::new(Progress::default()));
        let state = progress.clone();
        let (cancel, cancelled) = oneshot::channel();
        let worker = std::thread::Builder::new().name("floway-probe".into()).spawn(move || {
            let runtime = tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2).enable_all().thread_name("floway-probe-io").build();
            let outcome = match runtime {
                Ok(runtime) => {
                    let outcome = runtime.block_on(async {
                        if let Some((app, handle)) = running {
                            // Reusable protocol sessions must stay on the user
                            // runtime; dropping a probe runtime must not kill a
                            // QUIC/AnyTLS connection cached by a shared outbound.
                            let progress = state.clone();
                            let mut task = handle.spawn(async move {
                                measure(config, names, url, base, Some(app), &progress).await
                            });
                            tokio::select! {
                                _ = cancelled => { task.abort(); let _ = task.await; Ok(true) },
                                result = &mut task => result.map_err(|_| "测速运行环境已停止".to_owned())?.map(|()| false),
                            }
                        } else {
                            tokio::select! {
                                _ = cancelled => Ok(true),
                                result = measure(config, names, url, base, None, &state) => result.map(|()| false),
                            }
                        }
                    });
                    // Publish completion only after the runtime has released IO.
                    runtime.shutdown_timeout(Duration::from_secs(2));
                    outcome
                }
                Err(_) => Err("无法创建测速运行环境".into()),
            };
            let mut state = state.lock().unwrap_or_else(|e| e.into_inner());
            state.done = true;
            match outcome {
                Ok(cancelled) => state.cancelled = cancelled,
                Err(error) => state.error = Some(error),
            }
        }).map_err(|_| "无法创建测速任务".to_owned())?;
        Ok(Self {
            id,
            progress,
            cancel: Some(cancel),
            worker: Some(worker),
        })
    }

    pub fn status(&self) -> Value {
        let state = self.progress.lock().unwrap_or_else(|e| e.into_inner());
        json!({"id": self.id, "done": state.done, "cancelled": state.cancelled,
            "error": state.error, "delays": state.delays})
    }

    pub fn cancel(&mut self) {
        if let Some(cancel) = self.cancel.take() {
            let _ = cancel.send(());
        }
    }
}

impl Drop for ProbeJob {
    fn drop(&mut self) {
        self.cancel();
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}

async fn measure(
    config: String,
    names: Vec<String>,
    url: String,
    base: PathBuf,
    running: Option<Arc<App>>,
    state: &Mutex<Progress>,
) -> Result<(), String> {
    let owned = running.is_none();
    // App assembly changes vp_core's global node resolver. Reuse the live app
    // when connected, so a measurement cannot replace DNS or group selection.
    let app = if let Some(app) = running {
        app
    } else {
        tokio::time::timeout(
            Duration::from_secs(12),
            App::start(&config, Format::Json, &base, false),
        )
        .await
        .map_err(|_| "测速初始化超时".to_owned())?
        .map_err(|_| "测速配置无法加载".to_owned())?
    };
    let router = app.router.current();
    if names.iter().any(|name| router.outbound(name).is_none()) {
        return Err("测速节点不属于指定配置".into());
    }
    for batch in names.chunks(8) {
        let mut tasks = tokio::task::JoinSet::new();
        for name in batch {
            let (outbound, name, url) = (router.outbound(name).unwrap(), name.clone(), url.clone());
            tasks.spawn(async move {
                let delay = vp_router::group::url_test_outbound_with_timeout(
                    &outbound,
                    &url,
                    Duration::from_secs(4),
                )
                .await;
                (name, delay.map(i64::from).unwrap_or(-1))
            });
        }
        while let Some(result) = tasks.join_next().await {
            if let Ok((name, value)) = result {
                state
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .delays
                    .insert(name, json!(value));
            }
        }
    }
    if owned {
        app.conns.close_all();
        router.abort_background_tasks();
    }
    Ok(())
}
