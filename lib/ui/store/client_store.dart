import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';

import '../../core/configuration_library.dart';
import '../../core/configuration_importer.dart';
import '../../core/operation_cancellation.dart';

import '../../core/controller.dart';
import '../../core/bridge.dart';
import '../../core/profile.dart';
import '../../core/traffic.dart';
import 'design_store.dart';
import 'models.dart';
import 'runtime_view.dart';
import '../design/accents.dart';

/// Connects the design's existing action/data contract to the native runtime.
/// FlvpDesignStore remains the isolated, injectable design preview.
class FlvpClientStore extends FlvpDesignStore {
  FlvpClientStore(this.controller, {this.presentFeedback})
    : super(
        simulate: false,
        settings: const AppSettings(
          autoStart: false,
          silentStart: false,
          autoConnect: false,
          closeBehavior: FlvpCloseBehavior.quit,
          mixedPort: '17890',
          socksPort: '17890',
          systemProxy: false,
          dns: '',
          sniff: false,
          logLevel: 'warn',
        ),
      ) {
    running = false;
    uptime = 0;
    nodes = [_direct];
    selectedNodeId = directTarget;
    subs = [];
    hist['up'] = List.filled(flvpHistLength, 0);
    hist['down'] = List.filled(flvpHistLength, 0);
    controller.addListener(_onController);
    _clock.start();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      clock = DateTime.now();
      uptime = _traffic.uptime(_clock.elapsed);
      if (!_traffic.fresh(_clock.elapsed)) speed = (up: 0, down: 0);
      hist['up'] = [...hist['up']!.skip(1), speed.up];
      hist['down'] = [...hist['down']!.skip(1), speed.down];
      notifyListeners();
    });
  }

  static const _direct = NodeInfo(
    id: directTarget,
    name: 'DIRECT',
    sub: '内置策略',
    proto: 'DIRECT',
    region: '',
  );
  final ClientController controller;

  /// The mounted app can paint the requested state before compilation starts.
  /// Pure controller/store tests do not need a frame scheduler.
  final Future<void> Function()? presentFeedback;
  final _traffic = TrafficTracker();
  @override
  RuntimeView get runtime => RuntimeView(
    initialized: controller.initialized,
    available: controller.hostAvailable,
    busy: controller.busy,
    state:
        _powerIntent == false &&
            (controller.status.running || controller.transition != null)
        ? CoreState.stopping
        : _powerIntent == true &&
              (!controller.status.running ||
                  controller.transition == CoreState.stopping)
        ? CoreState.starting
        : controller.transition ?? controller.status.state,
    status: controller.status,
    capabilities: controller.bridge.features,
    events: controller.bridge.events,
    error: controller.error ?? controller.status.runtimeError,
    pendingLabel: pendingSourceId != null
        ? '正在切换订阅'
        : _pendingChoices.isNotEmpty
        ? '正在切换节点'
        : null,
  );

  @override
  Future<void> retryRuntime() => initializeClient();
  final _clock = Stopwatch();
  Timer? _ticker;
  Timer? _portTimer;
  Future<void> _queue = Future.value();
  Future<void> _appearanceQueue = Future.value();
  bool _disposed = false;
  bool _closing = false;
  bool? _powerIntent;
  int _powerVersion = 0;
  int _draftVersion = 0;
  String? _shownError;
  Object? _lastStatus;
  String? _shownNetworkRecoveryError;
  String? _shownTunRecovery;
  Profile? _syncedProfile;
  ConfigurationLibrary? _syncedLibrary;
  String? _syncedSelection;

  Future<void> initializeClient() async {
    await controller.initialize();
    if (_disposed) return;
    try {
      final appearance = await controller.store.loadAppearance();
      if (_disposed) return;
      super.setSettings(
        (s) => s.copyWith(
          theme: FlvpThemeMode.values
              .where((v) => v.name == appearance['theme'])
              .firstOrNull,
          accent: FlvpAccent.values
              .where((v) => v.name == appearance['accent'])
              .firstOrNull,
          statsScope: FlvpStatsScope.values
              .where((v) => v.name == appearance['statsScope'])
              .firstOrNull,
        ),
      );
    } catch (_) {
      notify('外观设置读取失败，已使用默认主题');
    }
    _syncConfiguration();
    _onController();
  }

  void _syncConfiguration({bool syncSettings = true}) {
    _syncedProfile = controller.profile;
    _syncedLibrary = controller.library;
    _syncedSelection = controller.selectedNodeId;
    final sourceId = pendingSourceId ?? controller.library.activeId;
    final source = controller.library.sources
        .where((s) => s.id == sourceId)
        .firstOrNull;
    final isApplied = sourceId == controller.library.activeId;
    final profile = isApplied ? controller.profile : source!.profile;
    testing = isApplied && controller.testing;
    testingNodeIds = isApplied ? Set.of(controller.testingNodes) : {};
    final targetNames = {
      directTarget: 'DIRECT',
      rejectTarget: 'REJECT',
      for (final n in profile.nodes) n.id: n.displayName,
      for (final g in profile.groups) g.id: g.displayName,
    };
    policyGroups = [
      for (final g in profile.groups)
        PolicyGroupInfo(
          id: g.id,
          name: g.displayName,
          type: g.coreType,
          members: {for (final id in g.members) id: targetNames[id]!},
          selectedId:
              _pendingChoices['group:$sourceId:${g.id}']?.target ??
              g.selectedId ??
              (g.kind == GroupKind.select ? g.members.first : null),
        ),
    ];
    nodes = [
      _direct,
      for (final node in profile.nodes)
        NodeInfo(
          id: node.id,
          name: node.displayName,
          sub: source?.name ?? '本地配置',
          proto: node.protocol.name.toUpperCase(),
          region: '',
          latency: isApplied ? controller.nodeDelays[node.id] : null,
        ),
    ];
    subs = [
      for (final source in controller.library.sources)
        SubInfo(
          id: source.id,
          name: source.name,
          url: source.kind == ConfigurationSourceKind.remote
              ? Uri.parse(source.url!).host
              : (source.kind == ConfigurationSourceKind.file
                    ? '本地文件快照'
                    : '手动配置'),
          used: (source.subscriptionInfo?.used ?? 0) / 1e9,
          total: (source.subscriptionInfo?.total ?? 0) / 1e9,
          expire:
              source.subscriptionInfo?.expireDate?.toIso8601String().substring(
                0,
                10,
              ) ??
              '',
          updated: source.updatedAt.toLocal().toString().substring(0, 16),
          active: source.id == sourceId,
          pending: source.id == pendingSourceId,
          remote: source.kind == ConfigurationSourceKind.remote,
          hasQuota: source.subscriptionInfo?.hasQuota ?? false,
          warnings: source.warnings,
          nodeCount: source.profile.nodes.length,
        ),
    ];
    selectedNodeId =
        pendingNodeId ??
        (isApplied ? controller.selectedNodeId : source?.selectedNodeId) ??
        directTarget;
    if (!syncSettings) return;
    super.setSettings(
      (s) => s.copyWith(
        mode: FlvpProxyMode.values.byName(controller.profile.mode.name),
        mixedPort: '${controller.mixedPort}',
        socksPort: '${controller.mixedPort}',
        systemProxy: controller.status.systemProxy,
        tunMode: controller.tunEnabled,
      ),
    );
  }

  @override
  Future<void> uninstallTunHelper() async {
    if (_disposed || _closing) return;
    await _enqueue(() async {
      try {
        await controller.uninstallTunHelper();
        if (!_disposed) {
          super.setSettings((s) => s.copyWith(tunMode: controller.tunEnabled));
          notify('已卸载管理员协助进程');
        }
      } catch (error) {
        if (!_disposed) notify('卸载失败：$error');
      }
    });
  }

  void _onController() {
    if (_disposed) return;
    if (!identical(_syncedProfile, controller.profile) ||
        !identical(_syncedLibrary, controller.library) ||
        _syncedSelection != controller.selectedNodeId) {
      _syncConfiguration(syncSettings: false);
    }
    final showingApplied =
        pendingSourceId == null ||
        pendingSourceId == controller.library.activeId;
    testing = showingApplied && controller.testing;
    testingNodeIds = showingApplied ? Set.of(controller.testingNodes) : {};
    nodes = [
      for (final node in nodes)
        node.withLatency(
          showingApplied ? controller.nodeDelays[node.id] : null,
        ),
    ];
    running = controller.status.running;
    if (settings.systemProxy != controller.status.systemProxy) {
      super.setSettings(
        (s) => s.copyWith(systemProxy: controller.status.systemProxy),
      );
    }
    if (!identical(_lastStatus, controller.status)) {
      _lastStatus = controller.status;
      _traffic.sample(controller.status, _clock.elapsed);
      speed = (
        up: _traffic.uploadRate / 1024,
        down: _traffic.downloadRate / 1024,
      );
    }
    if (controller.error != null && controller.error != _shownError) {
      _shownError = controller.error;
      notify(controller.error!);
    } else if (controller.status.tunRecovery != null &&
        controller.status.tunRecovery != _shownTunRecovery) {
      _shownTunRecovery = controller.status.tunRecovery;
      notify(controller.status.tunRecovery!);
    } else if (controller.status.systemProxyRecoveryError != null &&
        controller.status.systemProxyRecoveryError !=
            _shownNetworkRecoveryError) {
      _shownNetworkRecoveryError = controller.status.systemProxyRecoveryError;
      notify(controller.status.systemProxyRecoveryError!);
    } else {
      if (controller.error == null) _shownError = null;
      if (controller.status.systemProxyRecoveryError == null) {
        _shownNetworkRecoveryError = null;
      }
      notifyListeners();
    }
  }

  @override
  FlvpTraffic get traffic => settings.statsScope == FlvpStatsScope.total
      ? FlvpTraffic(
          up: _traffic.totalUpload / 1e9,
          down: _traffic.totalDownload / 1e9,
        )
      : FlvpTraffic(
          up: _traffic.sessionUpload / 1e9,
          down: _traffic.sessionDownload / 1e9,
        );

  Future<void> _enqueue(Future<void> Function() action) {
    if (_disposed || _closing) return Future.value();
    _queue = _queue.then((_) async {
      if (_disposed) return;
      try {
        await action();
      } catch (error) {
        if (!_disposed) notify(error.toString());
      }
    });
    return _queue;
  }

  @override
  Future<void> toggleRunning() async {
    if (_disposed || _closing) return;
    if (!controller.initialized) {
      notify('内核正在初始化');
      return;
    }
    final target = !(_powerIntent ?? controller.status.running);
    final version = ++_powerVersion;
    _powerIntent = target;
    notifyListeners();
    try {
      if (!target) {
        _discardChoices();
        // Cancellation must reach Android immediately, even before a frame.
        await controller.stop();
      } else {
        await presentFeedback?.call();
        await flushSettings();
        if (version != _powerVersion || _disposed || _closing) return;
        await controller.connect();
        if (!_disposed &&
            version == _powerVersion &&
            controller.error == null &&
            running) {
          notify(controller.bridge.features.vpn ? 'VPN 已连接' : '本地代理已启动');
        }
      }
    } finally {
      if (version == _powerVersion) _powerIntent = null;
      if (!_disposed) notifyListeners();
    }
  }

  final Map<String, int> _choiceVersions = {};
  int _choiceEpoch = 0;
  final Set<Future<void>> _choiceWork = {};
  final Map<String, ({int version, String target})> _pendingChoices = {};
  Future<void> _sourceWork = Future.value();

  @override
  String? get pendingSourceId => _pendingChoices['source']?.target;
  @override
  String? get pendingNodeId =>
      _pendingChoices['node:${pendingSourceId ?? controller.library.activeId}']
          ?.target;
  @override
  bool groupSelectionPending(String id) => _pendingChoices.containsKey(
    'group:${pendingSourceId ?? controller.library.activeId}:$id',
  );
  @override
  bool canRemoveSub(String id) =>
      id != controller.library.activeId && id != pendingSourceId;
  @override
  NodeInfo get appliedNode {
    final node = controller.profile.nodes
        .where((n) => n.id == controller.selectedNodeId)
        .firstOrNull;
    return node == null
        ? _direct
        : NodeInfo(
            id: node.id,
            name: node.displayName,
            sub: controller.library.active?.name ?? '本地配置',
            proto: node.protocol.name.toUpperCase(),
            region: '',
            latency: controller.nodeDelays[node.id],
          );
  }

  void _discardChoices() {
    ++_choiceEpoch;
    _pendingChoices.clear();
    controller.cancelPendingSwitches();
    _syncConfiguration(syncSettings: false);
  }

  Future<void> _choose(
    String key,
    Future<void> Function() action,
    String success, {
    required String target,
    Future<void>? prerequisite,
    bool Function()? canRun,
    required bool Function() isApplied,
  }) {
    final version = (_choiceVersions[key] ?? 0) + 1;
    _choiceVersions[key] = version;
    _pendingChoices[key] = (version: version, target: target);
    _syncConfiguration(syncSettings: false);
    notifyListeners();
    final epoch = _choiceEpoch;
    final completion = Completer<void>();
    final work = completion.future;
    _choiceWork.add(work);
    () async {
      try {
        await presentFeedback?.call();
        // Flush only settings/import work. Selection calls enter the controller
        // immediately after that boundary, so it can discard superseded work.
        await _flushDrafts();
        await prerequisite;
        if (_disposed ||
            _closing ||
            epoch != _choiceEpoch ||
            _choiceVersions[key] != version ||
            !(canRun?.call() ?? true)) {
          return;
        }
        final draft = _draftVersion;
        await action();
        if (_disposed) return;
        _syncConfiguration(syncSettings: draft == _draftVersion);
        if (epoch == _choiceEpoch &&
            _choiceVersions[key] == version &&
            controller.error == null &&
            isApplied()) {
          notify(success);
        }
      } catch (error) {
        if (!_disposed &&
            epoch == _choiceEpoch &&
            _choiceVersions[key] == version) {
          notify(error.toString());
        }
      } finally {
        if (_pendingChoices[key]?.version == version) {
          _pendingChoices.remove(key);
        }
        if (!_disposed) {
          _syncConfiguration(syncSettings: false);
          notifyListeners();
        }
        _choiceWork.remove(work);
        completion.complete();
      }
    }();
    return work;
  }

  @override
  Future<void> selectNode(String id) {
    if (_disposed || _closing) return Future.value();
    final sourceId = pendingSourceId ?? controller.library.activeId;
    final node = nodes.where((n) => n.id == id).firstOrNull;
    if (id != directTarget && node == null) {
      notify('选择的节点已不存在');
      return Future.value();
    }
    return _choose(
      'node:$sourceId',
      () => controller.selectNode(id, sourceId: sourceId),
      '已切换到 ${node?.name ?? "DIRECT"}',
      target: id,
      prerequisite: _sourceWork,
      canRun: () => sourceId == controller.library.activeId,
      isApplied: () =>
          sourceId == controller.library.activeId &&
          controller.selectedNodeId == id,
    );
  }

  @override
  Future<void> selectGroupMember(String groupId, String memberId) {
    if (_disposed || _closing) return Future.value();
    final sourceId = pendingSourceId ?? controller.library.activeId;
    return _choose(
      'group:$sourceId:$groupId',
      () => controller.selectGroupMember(groupId, memberId, sourceId: sourceId),
      '策略组选择已保存',
      target: memberId,
      prerequisite: _sourceWork,
      canRun: () => sourceId == controller.library.activeId,
      isApplied: () =>
          sourceId == controller.library.activeId &&
          controller.profile.groups.any(
            (g) => g.id == groupId && g.selectedId == memberId,
          ),
    );
  }

  @override
  void setSettings(AppSettings Function(AppSettings current) mutate) {
    if (_disposed || _closing) return;
    final before = settings;
    final next = mutate(before);
    if (!controller.initialized &&
        (next.mode != before.mode ||
            next.mixedPort != before.mixedPort ||
            next.systemProxy != before.systemProxy)) {
      notify('内核正在初始化');
      return;
    }
    final unsupported = _unsupportedChange(before, next);
    if (unsupported != null) {
      notify('$unsupported尚未实现');
      return;
    }
    if (next.tunMode != before.tunMode) {
      final caps = controller.bridge.capabilities ?? const <String, dynamic>{};
      if (next.tunMode &&
          (!Platform.isWindows ||
              (caps['tun'] != true && caps['tunInstallable'] != true))) {
        notify('TUN 需要管理员宿主，当前宿主不支持');
        return;
      }
      unawaited(
        _enqueue(() async {
          try {
            await controller.setTun(next.tunMode);
            if (!_disposed) {
              super.setSettings(
                (s) => s.copyWith(
                  tunMode: controller.tunEnabled,
                  systemProxy: controller.status.systemProxy,
                ),
              );
              notify(next.tunMode ? 'TUN 已开启（首次需在系统弹窗中授权）' : 'TUN 已关闭，已回到普通代理');
            }
          } catch (error) {
            if (!_disposed) {
              super.setSettings(
                (s) => s.copyWith(tunMode: controller.tunEnabled),
              );
              notify(error.toString());
            }
          }
        }),
      );
      return;
    }
    if (next.systemProxy != before.systemProxy) {
      if (controller.bridge.capabilities?['systemProxy'] != true) {
        notify('系统代理仅支持 Windows');
        return;
      }
      if (next.systemProxy && !controller.status.running) {
        notify('请先启动本地代理，再启用系统代理');
        return;
      }
      unawaited(
        _enqueue(() async {
          try {
            await controller.setSystemProxy(next.systemProxy);
            if (!_disposed) {
              super.setSettings(
                (s) => s.copyWith(systemProxy: controller.status.systemProxy),
              );
              notify(next.systemProxy ? '系统代理已开启' : '系统代理已恢复');
            }
          } catch (error) {
            if (!_disposed) {
              super.setSettings(
                (s) => s.copyWith(systemProxy: controller.status.systemProxy),
              );
              notify(error.toString());
            }
          }
        }),
      );
      return;
    }
    super.setSettings((_) => next);
    if (next.theme != before.theme ||
        next.accent != before.accent ||
        next.statsScope != before.statsScope) {
      final appearance = {
        'theme': next.theme.name,
        'accent': next.accent.name,
        'statsScope': next.statsScope.name,
      };
      _appearanceQueue = _appearanceQueue.then((_) async {
        try {
          await controller.store.saveAppearance(appearance);
        } catch (_) {
          if (!_disposed) notify('外观设置保存失败');
        }
      });
    }
    if (next.mode != before.mode || next.mixedPort != before.mixedPort) {
      _draftVersion++;
      _portTimer?.cancel();
      // Fields report every keystroke; only apply a complete, settled value.
      _portTimer = Timer(const Duration(milliseconds: 650), () {
        _portTimer = null;
        unawaited(_saveSettings());
      });
    }
  }

  String? _unsupportedChange(AppSettings a, AppSettings b) {
    if (a.allowLan != b.allowLan) return '局域网监听';
    if (a.socksPort != b.socksPort) return '独立 SOCKS 端口（请使用混合端口）';
    if (a.dns != b.dns ||
        a.sniff != b.sniff ||
        a.ipv6 != b.ipv6 ||
        a.logLevel != b.logLevel ||
        a.stack != b.stack) {
      return '此内核参数的动态配置';
    }
    if (a.autoStart != b.autoStart ||
        a.silentStart != b.silentStart ||
        a.autoConnect != b.autoConnect) {
      return '自动启动';
    }
    if (a.closeBehavior != b.closeBehavior) return '托盘驻留';
    if (a.language != b.language) return '多语言切换';
    return null;
  }

  Future<void> _saveSettings() {
    final version = _draftVersion;
    final port = int.tryParse(settings.mixedPort);
    final mode = RoutingMode.values.byName(settings.mode.name);
    if (port == null || port < 1024 || port > 65535) {
      _syncConfiguration();
      notify('本地代理端口必须为 1024–65535');
      return Future.value();
    }
    return _enqueue(() async {
      await controller.save(
        controller.profile.copyWith(mode: mode),
        port: port,
      );
      if (_disposed) return;
      // A later draft must survive completion of an earlier native apply.
      if (_draftVersion == version) _syncConfiguration();
    });
  }

  Future<void> _flushDrafts() async {
    if (_portTimer != null) {
      _portTimer!.cancel();
      _portTimer = null;
      await _saveSettings();
    }
    await _queue;
    await _appearanceQueue;
  }

  Future<void> flushSettings() async {
    await _flushDrafts();
    while (_choiceWork.isNotEmpty) {
      await Future.wait(_choiceWork.toList());
    }
  }

  @override
  void testNodes() {
    if (testing) {
      cancelNodeTests();
      return;
    }
    _testNodes();
  }

  @override
  void testNode(String id) {
    if (testing) {
      cancelNodeTests();
      return;
    }
    _testNodes(nodeId: id);
  }

  @override
  void cancelNodeTests() => controller.cancelNodeTests();

  void _testNodes({String? nodeId}) {
    if (_disposed || _closing) return;
    if (!runtime.capabilities.independentDelayTest) {
      notify('当前宿主未提供测速，请更新宿主');
      return;
    }
    if (nodes.length <= 1) {
      notify('请先导入含可用节点的配置');
      return;
    }
    final sourceId = pendingSourceId ?? controller.library.activeId;
    if (pendingSourceId == null) {
      unawaited(controller.testNodeDelays(nodeId: nodeId));
      return;
    }
    final epoch = _choiceEpoch;
    unawaited(() async {
      await _sourceWork;
      if (_disposed ||
          _closing ||
          epoch != _choiceEpoch ||
          sourceId != controller.library.activeId) {
        return;
      }
      await controller.testNodeDelays(nodeId: nodeId);
    }());
  }

  Future<bool> _configurationAction(
    Future<void> Function() action,
    String success, {
    bool showImportWarnings = false,
    OperationCancellation? cancellation,
  }) async {
    if (_disposed || _closing || !controller.initialized) return false;
    if (_portTimer != null) {
      _portTimer!.cancel();
      _portTimer = null;
      unawaited(_saveSettings());
    }
    var completed = false;
    await _enqueue(() async {
      if (cancellation?.cancelled ?? false) return;
      final version = _draftVersion;
      await action();
      if (_disposed) return;
      _syncConfiguration(syncSettings: _draftVersion == version);
      if (cancellation?.cancelled ?? false) return;
      completed = controller.error == null;
      if (completed) {
        final ignored = showImportWarnings
            ? controller.lastImportWarnings
            : const <String>[];
        if (ignored.isEmpty) {
          notify(success);
        } else {
          notify('$success；有 ${ignored.length} 项兼容提示，可在配置卡片查看');
        }
      }
    });
    return completed;
  }

  @override
  void importSub(String name, String url) {
    unawaited(importRemoteConfiguration(name, url));
  }

  @override
  Future<bool> importRemoteConfiguration(
    String name,
    String url, {
    OperationCancellation? cancellation,
  }) => _configurationAction(
    () => controller.importConfiguration(
      name,
      ConfigurationSourceKind.remote,
      url: url,
      cancellation: cancellation,
    ),
    '订阅已导入',
    showImportWarnings: true,
    cancellation: cancellation,
  );

  @override
  Future<bool> importFileConfiguration(
    String name, {
    OperationCancellation? cancellation,
  }) async {
    try {
      final file = await openFile(
        acceptedTypeGroups: [
          const XTypeGroup(
            label: '代理配置',
            extensions: ['json', 'yaml', 'yml', 'txt'],
            // Android document providers often label YAML as plain text or
            // binary data. Parse and size-check the selected snapshot ourselves.
            mimeTypes: [
              'application/json',
              'application/yaml',
              'text/*',
              'application/octet-stream',
            ],
          ),
        ],
      );
      if (file == null) {
        cancellation?.cancel();
        return false;
      }
      if (_disposed || _closing || (cancellation?.cancelled ?? false)) {
        return false;
      }
      requireConfig(await file.length() <= maxImportBytes, '配置文件超过 1 MiB');
      final text = utf8.decode(await file.readAsBytes());
      if (cancellation?.cancelled ?? false) return false;
      return await _configurationAction(
        () => controller.importConfiguration(
          name,
          ConfigurationSourceKind.file,
          text: text,
          cancellation: cancellation,
        ),
        '本地配置已导入',
        showImportWarnings: true,
        cancellation: cancellation,
      );
    } on ConfigurationException catch (error) {
      notify(error.message);
    } catch (_) {
      notify('文件读取失败，请选择可读取的 UTF-8 配置文件');
    }
    return false;
  }

  @override
  Future<bool> createManualConfiguration(
    String name,
    String protocol,
    String server,
    String port, {
    OperationCancellation? cancellation,
  }) async {
    try {
      final number = int.tryParse(port);
      requireConfig(number != null, '端口必须是整数');
      final profile = const ConfigurationImporter().manual(
        name,
        enumValue(NodeProtocol.values, protocol, '节点协议'),
        server,
        number!,
      );
      return await _configurationAction(
        () => controller.importConfiguration(
          name,
          ConfigurationSourceKind.manual,
          manualProfile: profile,
          cancellation: cancellation,
        ),
        '手动配置已创建',
        cancellation: cancellation,
      );
    } on ConfigurationException catch (error) {
      notify(error.message);
      return false;
    }
  }

  @override
  void activateSub(String id) {
    if (_disposed || _closing || !controller.initialized) return;
    if (!controller.library.sources.any((s) => s.id == id)) return;
    _discardChoices();
    _sourceWork = _choose(
      'source',
      () => controller.activateConfiguration(id),
      '已切换活动配置',
      target: id,
      isApplied: () => controller.library.activeId == id,
    );
  }

  @override
  Future<void> refreshSub(String id) async {
    await _configurationAction(
      () => controller.refreshConfiguration(id),
      '订阅已更新',
      showImportWarnings: true,
    );
  }

  @override
  void refreshAllSubs() {
    unawaited(_refreshRemoteSources());
  }

  Future<void> _refreshRemoteSources() async {
    for (final source
        in controller.library.sources
            .where((s) => s.kind == ConfigurationSourceKind.remote)
            .toList()) {
      await _configurationAction(
        () => controller.refreshConfiguration(source.id),
        '已更新「${source.name}」',
        showImportWarnings: true,
      );
    }
  }

  @override
  void removeSub(String id) {
    if (!canRemoveSub(id)) return;
    unawaited(
      _configurationAction(() => controller.removeConfiguration(id), '配置已删除'),
    );
  }

  @override
  Future<void> copySubscriptionUrl(String id) async {
    final source = controller.library.source(id);
    if (source.url == null) {
      notify('本地配置没有订阅链接');
      return;
    }
    await Clipboard.setData(ClipboardData(text: source.url!));
    if (!_disposed) notify('订阅链接已复制');
  }

  Future<void> close() async {
    if (_closing) return;
    _discardChoices();
    controller.cancelNodeTests();
    await flushSettings();
    _closing = true;
    ++_powerVersion;
    _powerIntent = null;
    try {
      await controller.close();
    } catch (_) {
      _closing = false;
      rethrow;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _ticker?.cancel();
    _portTimer?.cancel();
    _clock.stop();
    controller.removeListener(_onController);
    super.dispose();
  }
}
