import 'package:uuid/uuid.dart';

import 'snapshot_store.dart';
import 'transport.dart';
import 'capabilities.dart';

enum CoreState {
  stopped,
  preparing,
  starting,
  running,
  applying,
  switching,
  recovering,
  stopping,
  failed,
}

class CoreStatus {
  const CoreStatus({
    this.state = CoreState.stopped,
    this.generation = 0,
    this.appliedRevision = 0,
    this.configHash,
    this.mixedPort,
    this.upload = 0,
    this.download = 0,
    this.connections = 0,
    this.selected,
    this.systemProxy = false,
    this.systemProxyRecoveryError,
    this.tunEnabled = false,
    this.tunRecovery,
    this.runtimeError,
    this.networkRecovery,
    this.networkRevision = 0,
    this.networkHandle = 0,
  });
  final CoreState state;
  final int generation;
  final int appliedRevision;
  final String? configHash;
  final int? mixedPort;
  final int upload;
  final int download;
  final int connections;
  final String? selected;
  final bool systemProxy;
  final String? systemProxyRecoveryError;
  final bool tunEnabled;
  final String? tunRecovery;
  final String? runtimeError;
  final String? networkRecovery;
  final int networkRevision, networkHandle;
  // The VPN is still user-enabled while awaiting physical network recovery.
  bool get running =>
      state == CoreState.running || state == CoreState.recovering;

  factory CoreStatus.fromJson(Map<String, dynamic> json) => CoreStatus(
    state: CoreState.values.byName(json['state'] as String),
    generation: json['generation'] as int,
    appliedRevision: json['appliedRevision'] as int,
    configHash: json['configHash'] as String?,
    mixedPort: json['mixedPort'] as int?,
    upload: json['upload'] as int,
    download: json['download'] as int,
    connections: json['connections'] as int,
    selected: json['selected'] as String?,
    systemProxy: json['systemProxy'] as bool? ?? false,
    systemProxyRecoveryError: json['systemProxyRecoveryError'] as String?,
    tunEnabled: json['tunEnabled'] as bool? ?? false,
    tunRecovery: json['tunRecovery'] as String?,
    runtimeError: json['runtimeError'] as String?,
    networkRecovery: json['networkRecovery'] as String?,
    networkRevision: json['networkRevision'] as int? ?? 0,
    networkHandle: json['networkHandle'] as int? ?? 0,
  );
}

class CoreFailure implements Exception {
  const CoreFailure(this.code, this.message, this.rollbackStatus);
  final String code;
  final String message;
  final String? rollbackStatus;
  @override
  String toString() =>
      '$code: $message${rollbackStatus == 'restored' ? '（已恢复上一配置）' : ''}';
}

class CoreBridge {
  CoreBridge(this.transport);
  HostTransport transport;
  CoreStatus status = const CoreStatus();
  Map<String, dynamic>? capabilities;
  CoreCapabilities get features => CoreCapabilities.fromJson(capabilities);
  final List<CoreOperationEvent> _events = [];
  List<CoreOperationEvent> get events => List.unmodifiable(_events);

  /// TUN 需要切换到管理员协助进程，切换后旧连接与状态都作废。
  Future<void> switchTransport(HostTransport next) async {
    if (identical(next, transport)) return;
    final previous = transport;
    transport = next;
    status = const CoreStatus();
    capabilities = null;
    await previous.close();
  }

  Future<Map<String, dynamic>> _request(
    String operation, [
    Map<String, Object?> arguments = const {},
  ]) async {
    final clock = Stopwatch()..start();
    var succeeded = false;
    String? errorCode;
    try {
      final result = await _send(operation, arguments);
      succeeded = true;
      return result;
    } on CoreFailure catch (error) {
      errorCode = error.code;
      rethrow;
    } catch (_) {
      errorCode = 'HOST_TRANSPORT';
      rethrow;
    } finally {
      // Successful polls are intentionally omitted so useful transitions stay
      // visible. A failed poll is retained for diagnosing a lost host.
      if (!{'status', 'pollProbe'}.contains(operation) || !succeeded) {
        _events.add(
          CoreOperationEvent(
            operation: operation,
            at: DateTime.now(),
            elapsed: clock.elapsed,
            succeeded: succeeded,
            errorCode: errorCode,
          ),
        );
        if (_events.length > 100) _events.removeAt(0);
      }
    }
  }

  Future<Map<String, dynamic>> _send(
    String operation,
    Map<String, Object?> arguments,
  ) async {
    final response = await transport.request({
      'requestId': const Uuid().v4(),
      'operation': operation,
      'expectedGeneration': status.generation,
      'expectedAppliedRevision': status.appliedRevision,
      'arguments': arguments,
    });
    if (response['ok'] != true) {
      if (!{'startProbe', 'pollProbe', 'cancelProbe'}.contains(operation) &&
          response['status'] is Map<String, dynamic>) {
        status = CoreStatus.fromJson(
          response['status'] as Map<String, dynamic>,
        );
      }
      final error = response['error'] as Map<String, dynamic>;
      if (error['code'] == 'HOST_FAILURE') {
        throw const HostTransportException('原生宿主发生故障，需要重启应用');
      }
      throw CoreFailure(
        error['code'] as String,
        error['message'] as String,
        error['rollbackStatus'] as String?,
      );
    }
    final result = response['result'] as Map<String, dynamic>;
    if (operation != 'capabilities' &&
        !{'startProbe', 'pollProbe', 'cancelProbe'}.contains(operation)) {
      status = CoreStatus.fromJson(
        operation == 'probe'
            ? result['status'] as Map<String, dynamic>
            : result,
      );
    }
    return result;
  }

  /// 与宿主 CONTRACT_VERSION 保持一致；旧宿主会直接报错而不是拖到启动阶段。
  static const contractVersion = 5;

  Future<void> initialize() async {
    capabilities = await _request('capabilities');
    if (capabilities!['contractVersion'] != contractVersion) {
      capabilities = null;
      throw const CoreFailure(
        'HOST_OUTDATED',
        '原生宿主与当前界面版本不一致，请安装配套构建的应用后重试',
        null,
      );
    }
    if (capabilities!['protocolVersion'] != 1) {
      capabilities = null;
      throw const CoreFailure('PROTOCOL_MISMATCH', '原生宿主版本不兼容', null);
    }
    await refresh();
  }

  Future<void> refresh() => _request('status').then((_) {});
  Future<void> start(RuntimeSnapshot snapshot) =>
      _request('start', snapshot.arguments).then((_) {});
  Future<void> apply(RuntimeSnapshot snapshot) =>
      features.applyStrategy == ApplyStrategy.unavailable
      ? Future.error(
          const CoreFailure('APPLY_UNSUPPORTED', '当前宿主未声明配置应用方式，请重新构建宿主', null),
        )
      : _request('apply', snapshot.arguments).then((_) {});
  Future<void> stop() => _request('stop').then((_) {});
  Future<void> select(RuntimeSnapshot snapshot) =>
      _request('select', snapshot.arguments).then((_) {});
  Future<String> startProbe(
    RuntimeSnapshot snapshot,
    List<String> names, {
    String? url,
  }) async {
    final result = await _request('startProbe', {
      'snapshot': snapshot.arguments,
      'names': names,
      'url': ?url,
    });
    return result['id'] as String;
  }

  Future<Map<String, dynamic>> pollProbe(String id) =>
      _request('pollProbe', {'id': id});
  Future<void> cancelProbe(String id) =>
      _request('cancelProbe', {'id': id}).then((_) {});
  Future<Map<String, int>> probe(List<String> names, {String? url}) async {
    if (!features.delayTest) {
      throw const CoreFailure('PROBE_UNSUPPORTED', '当前宿主未提供测速', null);
    }
    final result = await _request('probe', {'names': names, 'url': ?url});
    return Map<String, int>.from(result['delays'] as Map);
  }

  Future<void> setSystemProxy(bool enabled) =>
      _request(enabled ? 'enableSystemProxy' : 'disableSystemProxy')
          .then((_) {});
  Future<void> close() => transport.close();
}
