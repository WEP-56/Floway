import '../../core/bridge.dart';
import '../../core/capabilities.dart';

/// A presentation snapshot shared by desktop and mobile. Widgets do not talk
/// to MethodChannel, native processes or kernel-specific controller APIs.
class RuntimeView {
  const RuntimeView({
    this.initialized = false,
    this.available = false,
    this.busy = false,
    this.state = CoreState.stopped,
    this.status = const CoreStatus(),
    this.capabilities = const CoreCapabilities(),
    this.events = const [],
    this.error,
    this.pendingLabel,
  });
  final bool initialized, available, busy;
  final CoreState state;
  final CoreStatus status;
  final CoreCapabilities capabilities;
  final List<CoreOperationEvent> events;
  final String? error;
  final String? pendingLabel;

  bool get powerBusy =>
      const {
        CoreState.preparing,
        CoreState.starting,
        CoreState.stopping,
      }.contains(state) ||
      status.running &&
          const {
            'waiting',
            'recovering',
            'failed',
          }.contains(status.networkRecovery);
  bool get powerOn =>
      state == CoreState.preparing ||
      state == CoreState.starting ||
      (state != CoreState.stopping &&
          (state == CoreState.running || status.running));

  String get label {
    if (!initialized) return '正在初始化';
    if (!available) return '内核未就绪';
    if (state != CoreState.stopping && status.running) {
      if (status.networkRecovery == 'waiting') return '等待网络恢复';
      if (const {'recovering', 'failed'}.contains(status.networkRecovery)) {
        return '正在恢复连接';
      }
    }
    if (pendingLabel != null && !powerBusy) return pendingLabel!;
    return switch (state) {
      CoreState.stopped => '未连接',
      CoreState.preparing => '准备连接',
      CoreState.starting => '正在连接',
      CoreState.running => '已连接',
      CoreState.applying =>
        capabilities.applyStrategy == ApplyStrategy.hotReload
            ? '正在应用配置'
            : '正在重启并应用',
      CoreState.stopping => '正在停止',
      CoreState.switching => '正在切换节点',
      CoreState.recovering => '正在恢复连接',
      CoreState.failed => '连接失败',
    };
  }
}
