import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'bridge.dart';
import 'compiler.dart';
import 'configuration_library.dart';
import 'configuration_importer.dart';
import 'elevated_host.dart';

import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import 'geo_resources.dart';
import 'profile.dart';
import 'rule_providers.dart';
import 'snapshot_store.dart';
import 'transport.dart';
import 'operation_cancellation.dart';

class ClientController extends ChangeNotifier {
  ClientController({
    required this.store,
    required this.bridge,
    this.delayTestUrl,
  });
  final SnapshotStore store;
  final CoreBridge bridge;
  final String? delayTestUrl;
  ConfigCompiler get compiler => store.compiler;
  GeoResources get geoResources =>
      GeoResources(Directory(p.join(store.root.path, 'geo')));
  RuleProviderStore get ruleProviders =>
      RuleProviderStore(Directory(p.join(store.root.path, 'providers')));
  Profile profile = Profile.initial();
  ConfigurationLibrary library = ConfigurationLibrary();
  int mixedPort = 17890;
  String? selectedNodeId = directTarget;
  String? error;

  /// 最近一次导入/刷新被忽略的顶层字段、规则与 DNS 选项（逐项中文说明）。
  List<String> lastImportWarnings = const [];
  CoreState? transition;
  bool initialized = false;
  bool busy = false;
  bool _desiredRunning = false;
  bool _disposed = false;
  Timer? _poller;
  Future<void> _queue = Future.value();
  final Map<String, OperationCancellation> _switches = {};

  void cancelPendingSwitches() {
    for (final request in _switches.values) {
      request.cancel();
    }
    _switches.clear();
  }

  Future<void> _switch(
    String key,
    Future<void> Function(OperationCancellation) action,
  ) {
    _switches[key]?.cancel();
    final cancellation = OperationCancellation();
    _switches[key] = cancellation;
    return _execute(() async {
      try {
        cancellation.check();
        await action(cancellation);
      } finally {
        if (identical(_switches[key], cancellation)) _switches.remove(key);
      }
    });
  }

  Future<void> selectNode(String id, {String? sourceId}) {
    final source = sourceId ?? library.activeId;
    return _switch('node:$source', (cancellation) async {
      requireConfig(source == library.activeId, '配置已切换，请重新选择节点');
      requireConfig(
        id == directTarget || profile.nodes.any((n) => n.id == id),
        '选择的节点已不存在',
      );
      if (id == selectedNodeId) return;
      await _save(
        profile,
        selection: id,
        liveSelection: true,
        cancellation: cancellation,
      );
    });
  }

  Future<void> selectGroupMember(
    String groupId,
    String memberId, {
    String? sourceId,
  }) {
    final source = sourceId ?? library.activeId;
    return _switch('group:$source:$groupId', (cancellation) async {
      requireConfig(source == library.activeId, '配置已切换，请重新选择策略组成员');
      final group = profile.groups.where((g) => g.id == groupId).firstOrNull;
      requireConfig(
        group != null &&
            group.kind == GroupKind.select &&
            group.members.contains(memberId),
        '策略组或成员已不存在',
      );
      if ((group!.selectedId ?? group.members.first) == memberId) return;
      await _save(
        profile.copyWith(
          groups: [
            for (final g in profile.groups)
              g.id == groupId ? g.select(memberId) : g,
          ],
        ),
        liveSelection: true,
        cancellation: cancellation,
      );
    });
  }

  CoreState get state => transition ?? bridge.status.state;
  CoreStatus get status => bridge.status;
  bool get hostAvailable => bridge.capabilities != null;
  final Map<String, int> nodeDelays = {};
  final Set<String> testingNodes = {};
  bool testing = false;
  int _probeEpoch = 0;
  String? _probeId;
  Future<void> _probeFuture = Future.value();
  Future<void> get nodeTestsDone => _probeFuture;

  Future<void> testNodeDelays({String? nodeId, String? url}) {
    if (testing || _disposed) return _probeFuture;
    final nodes = profile.nodes
        .where((n) => nodeId == null || n.id == nodeId)
        .toList();
    if (nodes.isEmpty) return Future.value();
    final epoch = ++_probeEpoch;
    final sourceId = library.activeId;
    testing = true;
    testingNodes.addAll(nodes.map((n) => n.id));
    for (final node in nodes) {
      nodeDelays.remove(node.id);
    }
    _notify();
    return _probeFuture = _measureNodes(nodes, sourceId, epoch, url);
  }

  void cancelNodeTests() {
    if (!testing) return;
    ++_probeEpoch;
    testingNodes.clear();
    _notify();
  }

  Future<void> _measureNodes(
    List<ProxyNode> nodes,
    String? sourceId,
    int epoch,
    String? url,
  ) async {
    try {
      // Only initialization joins the mutation queue. Measuring and polling do
      // not hold up stop, selection, or switching to a different subscription.
      await _execute(() async {
        if (epoch != _probeEpoch || sourceId != library.activeId) return;
        requireConfig(
          bridge.features.independentDelayTest,
          '当前宿主未提供独立测速，请重新构建宿主',
        );
        final probeProfile = profile.copyWith(
          rules: [],
          groups: [],
          finalTargetId: proxyTarget,
          tun: profile.tun.copyWith(enabled: false),
        );
        final config = const ConfigCompiler(allowTun: false).compile(
          probeProfile,
          mixedPort: mixedPort,
          selectedNodeId: nodes.first.id,
        );
        _probeId = await bridge.startProbe(
          RuntimeSnapshot(revision: 1, config: config),
          [for (final node in nodes) node.coreName],
          url: url ?? delayTestUrl,
        );
      });
      final id = _probeId;
      if (id == null) return;
      var cancelSent = false;
      while (true) {
        if ((_disposed || epoch != _probeEpoch) && !cancelSent) {
          await bridge.cancelProbe(id);
          cancelSent = true;
        }
        final progress = await bridge.pollProbe(id);
        if (!_disposed &&
            epoch == _probeEpoch &&
            sourceId == library.activeId) {
          final delays = Map<String, int>.from(progress['delays'] as Map);
          for (final node in nodes) {
            if (delays.containsKey(node.coreName) &&
                profile.nodes.any((current) => identical(current, node))) {
              nodeDelays[node.id] = delays[node.coreName]!;
              testingNodes.remove(node.id);
            }
          }
          if (progress['error'] is String) error = progress['error'] as String;
          _notify();
        }
        if (progress['done'] == true) break;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    } catch (exception) {
      if (!_disposed && epoch == _probeEpoch) error = exception.toString();
      final id = _probeId;
      if (id != null) {
        try {
          await bridge.cancelProbe(id);
        } catch (_) {
          /* Transport unavailable. */
        }
      }
    } finally {
      _probeId = null;
      testingNodes.clear();
      testing = false;
      _notify();
    }
  }

  Future<void> refresh() => _execute(() async {
    if (hostAvailable) await bridge.refresh();
  }, quiet: true);

  Future<void> initialize() async {
    _poller?.cancel();
    await _execute(() async {
      await store.initialize();
      profile = await store.loadProfile();
      final device = await store.loadDeviceSettings();
      mixedPort = device['mixedPort'] as int;
      selectedNodeId =
          (device['selectedNodeId'] as String?) ??
          profile.nodes.firstOrNull?.id ??
          directTarget;
      if (selectedNodeId != null &&
          selectedNodeId != directTarget &&
          !profile.nodes.any((n) => n.id == selectedNodeId)) {
        selectedNodeId = directTarget;
      }
      library = await store.loadLibrary();
      // 上次退出时 TUN 仍开启：先连上协助进程，否则宿主会拒绝含 tun 的快照。
      if (profile.tun.enabled && Platform.isWindows) {
        try {
          await HelperClient.ensureRunning(
            defaultHostExecutable(),
            supportDirectory: store.root.path,
          );
          await bridge.switchTransport(ElevatedHostTransport());
        } catch (exception) {
          profile = profile.copyWith(tun: profile.tun.copyWith(enabled: false));
          // 回退也要同步活动配置，否则后续任何保存都会被
          // 「活动配置与运行源不一致」挡住。
          library = library.saveActive(profile, selectedNodeId ?? directTarget);
          error = 'TUN 未能恢复（${exception.toString()}），已回退为普通代理';
        }
      }
      await bridge.initialize();
      _desiredRunning = bridge.status.running;
      if (await store.hasPending()) {
        if (bridge.status.running) {
          await store.commit(
            bridge.status.appliedRevision,
            bridge.status.configHash!,
          );
        } else {
          await store.clearPending();
        }
        profile = await store.loadProfile();
        library = await store.loadLibrary();
        final recovered = await store.loadDeviceSettings();
        mixedPort = recovered['mixedPort'] as int;
        selectedNodeId =
            (recovered['selectedNodeId'] as String?) ??
            profile.nodes.firstOrNull?.id ??
            directTarget;
      }
    });
    initialized = true;
    _notify();
    _poller = Timer.periodic(const Duration(seconds: 2), (_) {
      if (!busy && !_disposed && hostAvailable) {
        unawaited(
          _execute(() async {
            await bridge.refresh();
          }, quiet: true),
        );
      }
    });
  }

  Future<void> _execute(Future<void> Function() action, {bool quiet = false}) {
    final completion = Completer<void>();
    _queue = _queue.then((_) async {
      if (_disposed) {
        completion.complete();
        return;
      }
      busy = true;
      if (!quiet) error = null;
      _notify();
      try {
        await action();
      } on OperationCancelled {
        // Cancellation is an expected outcome, not a runtime failure.
      } catch (exception) {
        error = exception.toString();
        if (exception is HostTransportException) {
          bridge.status = const CoreStatus(state: CoreState.failed);
          bridge.capabilities = null;
          _desiredRunning = false;
        }
      } finally {
        transition = null;
        busy = false;
        _notify();
        completion.complete();
      }
    });
    return completion.future;
  }

  Future<void> connect() {
    cancelNodeTests();
    _desiredRunning = true;
    return _execute(() async {
      if (!hostAvailable) await bridge.initialize();
      if (!_desiredRunning || bridge.status.running) return;
      transition = CoreState.preparing;
      _notify();
      final config = compiler.compile(
        profile,
        mixedPort: mixedPort,
        selectedNodeId: selectedNodeId,
      );
      final snapshot = await store.stage(
        config,
        profile: profile,
        selectedNodeId: selectedNodeId,
        library: library,
      );
      if (!_desiredRunning) return;
      await store.beginApply(snapshot, bridge.status.appliedRevision);
      transition = CoreState.starting;
      _notify();
      await bridge.start(snapshot);
      if (_desiredRunning) {
        transition = null;
        _notify();
        await store.commit(
          bridge.status.appliedRevision,
          bridge.status.configHash!,
        );
      }
    });
  }

  Future<void> stop() {
    cancelPendingSwitches();
    cancelNodeTests();
    _desiredRunning = false;
    final transport = bridge.transport;
    if (transport is PendingStartCancellation) {
      unawaited((transport as PendingStartCancellation).cancelPendingStart());
    }
    transition = CoreState.stopping;
    _notify();
    return _execute(() async {
      if (!hostAvailable) {
        transition = null;
        return;
      }
      await bridge.stop();
      transition = null;
      _notify();
      await store.clearPending();
    });
  }

  bool get tunEnabled => compiler.allowTun && profile.tun.enabled;

  /// 开启/关闭 TUN。首次开启会安装管理员协助进程（一次 UAC），
  /// 之后走常驻进程静默连接；TUN 与系统代理互斥。
  Future<void> setTun(bool enabled) async {
    await _execute(() async {
      if (enabled == profile.tun.enabled && bridge.status.running) {
        return;
      }
      final previousProfile = profile;
      final previousLibrary = library;
      final previousSelection = selectedNodeId ?? directTarget;
      try {
        if (enabled) {
          await HelperClient.ensureRunning(
            defaultHostExecutable(),
            supportDirectory: store.root.path,
          );
          await bridge.switchTransport(ElevatedHostTransport());
        } else {
          // 先让协助进程停下它的核心并清理 TUN 路由，再切回普通宿主。
          // 直接切走会把 TUN 和路由留在系统里，而新宿主根本不知道它们的存在。
          if (bridge.transport is ElevatedHostTransport) {
            try {
              await bridge.stop();
            } catch (_) {
              // 协助进程已消失时 stop 必然失败；路由由新宿主的启动恢复兜底。
            }
          }
          await bridge.switchTransport(
            WindowsHostTransport(supportDirectory: store.root.path),
          );
        }
        await bridge.initialize();
        final selection = selectedNodeId ?? directTarget;
        final next = profile.copyWith(
          tun: profile.tun.copyWith(enabled: enabled, autoRoute: enabled),
        );
        // 配置仓库里的活动条目必须一起更新：store 会校验
        // 「活动配置 == 运行源」，只改 profile 会直接抛
        // 「活动配置与运行源不一致」，而此时旧宿主已经被切走了。
        final nextLibrary = library.saveActive(next, selection);
        await store.saveClientState(
          next,
          mixedPort,
          selection,
          library: nextLibrary,
        );
        profile = next;
        library = nextLibrary;
        if (!_desiredRunning) return;
        final config = compiler.compile(
          next,
          mixedPort: mixedPort,
          selectedNodeId: selection,
        );
        final snapshot = await store.stage(
          config,
          profile: next,
          selectedNodeId: selection,
          library: nextLibrary,
        );
        await store.beginApply(snapshot, bridge.status.appliedRevision);
        transition = CoreState.starting;
        _notify();
        await bridge.start(snapshot);
        await store.commit(
          bridge.status.appliedRevision,
          bridge.status.configHash!,
        );
      } catch (_) {
        // 切换传输会关掉原宿主，所以失败时必须自己把用户送回可用状态，
        // 否则表现就是「一开 TUN 连接就被关掉」，且再也起不来。
        profile = previousProfile;
        library = previousLibrary;
        await _restoreAfterTunFailure(
          previousProfile,
          previousLibrary,
          previousSelection,
        );
        rethrow;
      }
    });
    if (error != null) throw StateError(error!);
  }

  /// TUN 切换失败后回到普通宿主，并按原配置重新拉起代理。
  /// 每一步都单独兜底：这里已经在错误路径上，不能再抛出新错误盖住原因。
  Future<void> _restoreAfterTunFailure(
    Profile previousProfile,
    ConfigurationLibrary previousLibrary,
    String selection,
  ) async {
    try {
      // 失败发生在切换之前（例如用户取消了 UAC）：原宿主还在正常跑，
      // 此时重新 start 只会撞 ALREADY_RUNNING，直接返回即可。
      if (bridge.transport is! ElevatedHostTransport && bridge.status.running) {
        return;
      }
      if (bridge.transport is ElevatedHostTransport) {
        try {
          await bridge.stop();
        } catch (_) {}
        await bridge.switchTransport(
          WindowsHostTransport(supportDirectory: store.root.path),
        );
        await bridge.initialize();
      }
      if (!_desiredRunning) return;
      await store.saveClientState(
        previousProfile,
        mixedPort,
        selection,
        library: previousLibrary,
      );
      final config = compiler.compile(
        previousProfile,
        mixedPort: mixedPort,
        selectedNodeId: selection,
      );
      final snapshot = await store.stage(
        config,
        profile: previousProfile,
        selectedNodeId: selection,
        library: previousLibrary,
      );
      await store.beginApply(snapshot, bridge.status.appliedRevision);
      await bridge.start(snapshot);
      await store.commit(
        bridge.status.appliedRevision,
        bridge.status.configHash!,
      );
    } catch (_) {
      // 回滚失败时保留原始错误；用户仍可手动重连。
    }
  }

  /// 卸载管理员协助进程并回到普通宿主；TUN 会同时关闭。\r
  Future<void> uninstallTunHelper() async {
    await _execute(() async {
      final selection = selectedNodeId ?? directTarget;
      final next = profile.copyWith(tun: const TunOptions.disabled());
      // 与 setTun 同理：活动配置必须同步，否则 store 校验会拒绝。
      final nextLibrary = library.saveActive(next, selection);
      await store.saveClientState(
        next,
        mixedPort,
        selection,
        library: nextLibrary,
      );
      profile = next;
      library = nextLibrary;
      if (bridge.transport is ElevatedHostTransport) {
        await bridge.switchTransport(
          WindowsHostTransport(supportDirectory: store.root.path),
        );
        await bridge.initialize();
      }
      await HelperClient.uninstall();
    });
    if (error != null) throw StateError(error!);
  }

  Future<void> setSystemProxy(bool enabled) async {
    if (enabled && profile.tun.enabled) {
      throw StateError('TUN 与系统代理互斥，请先关闭 TUN');
    }
    await _execute(() async {
      if (!bridge.status.running && enabled) {
        throw const CoreFailure('NOT_RUNNING', '请先启动本地代理', null);
      }
      await bridge.setSystemProxy(enabled);
    });
    if (error != null) throw StateError(error!);
  }

  Future<void> save(Profile candidate, {int? port, String? selection}) =>
      _execute(() => _save(candidate, port: port, selection: selection));

  Future<void> _save(
    Profile candidate, {
    int? port,
    String? selection,
    ConfigurationLibrary? nextLibrary,
    bool liveSelection = false,
    OperationCancellation? cancellation,
  }) async {
    cancellation?.check();
    final nextPort = port ?? mixedPort;
    final previousNodes = {for (final node in profile.nodes) node.id: node};
    final retainedDelays = {
      for (final node in candidate.nodes)
        if (identical(previousNodes[node.id], node)) node.id,
    };
    var nextSelection = selection ?? selectedNodeId ?? directTarget;
    if (nextSelection != directTarget &&
        !candidate.nodes.any((node) => node.id == nextSelection)) {
      nextSelection = directTarget;
    }
    final candidateLibrary = (nextLibrary ?? library).saveActive(
      candidate,
      nextSelection,
    );
    candidateLibrary.validate();
    final config = compiler.compile(
      candidate,
      mixedPort: nextPort,
      selectedNodeId: nextSelection,
    );
    if (bridge.status.running) {
      final select = liveSelection && bridge.features.liveSelection;
      if (!select) cancelNodeTests();
      final snapshot = await store.stage(
        config,
        profile: candidate,
        selectedNodeId: nextSelection,
        library: candidateLibrary,
      );
      cancellation?.check();
      if (!_desiredRunning) throw const OperationCancelled();
      await store.beginApply(snapshot, bridge.status.appliedRevision);
      if ((cancellation?.cancelled ?? false) || !_desiredRunning) {
        await store.clearPending();
        throw const OperationCancelled();
      }
      cancellation?.beginCommit();
      transition = select ? CoreState.switching : CoreState.applying;
      _notify();
      try {
        if (select) {
          await bridge.select(snapshot);
        } else {
          await bridge.apply(snapshot);
        }
      } catch (_) {
        if (bridge.status.running) {
          await store.commit(
            bridge.status.appliedRevision,
            bridge.status.configHash!,
          );
        }
        rethrow;
      }
      // Reflect actual running state even when publishing to disk fails.
      profile = candidate;
      mixedPort = nextPort;
      selectedNodeId = nextSelection;
      library = candidateLibrary;
      nodeDelays.removeWhere((id, _) => !retainedDelays.contains(id));
      transition = null;
      _notify();
      await store.commit(
        bridge.status.appliedRevision,
        bridge.status.configHash!,
      );
    } else {
      cancellation?.beginCommit();
      await store.saveClientState(
        candidate,
        nextPort,
        nextSelection,
        library: candidateLibrary,
      );
    }
    profile = candidate;
    mixedPort = nextPort;
    selectedNodeId = nextSelection;
    library = candidateLibrary;
    nodeDelays.removeWhere((id, _) => !retainedDelays.contains(id));
  }

  static List<String> _compressWarnings(List<String> raw) {
    final counts = <String, int>{};
    for (final item in raw) {
      counts[item] = (counts[item] ?? 0) + 1;
    }
    return List.unmodifiable([
      for (final entry in counts.entries)
        entry.value == 1 ? entry.key : '${entry.key}（${entry.value} 处）',
    ]);
  }

  Future<void> _withProviderState(
    String sourceId,
    Future<void> Function() action,
  ) async {
    final providers = ruleProviders;
    final index = await providers.index.exists()
        ? await providers.index.readAsString()
        : null;
    final manifest = providers.manifest(sourceId);
    final previous = await manifest.exists()
        ? await manifest.readAsString()
        : null;
    final before = library;
    var published = false;
    Future<void> restore(File file, String? text) async {
      if (text == null) {
        if (await file.exists()) await file.delete();
      } else {
        final temporary = File('${file.path}.${const Uuid().v4()}.tmp');
        try {
          await temporary.writeAsString(text, flush: true);
          await temporary.rename(file.path);
        } finally {
          if (await temporary.exists()) await temporary.delete();
        }
      }
    }

    try {
      await action();
      published = true;
    } finally {
      // _save publishes actual runtime state before a possible disk error.
      final accepted = published || !identical(before, library);
      if (!accepted) await restore(manifest, previous);
      if (!accepted || library.activeId != sourceId) {
        await restore(providers.index, index);
      }
    }
  }

  Future<void> importConfiguration(
    String name,
    ConfigurationSourceKind kind, {
    String? text,
    String? url,
    Profile? manualProfile,
    OperationCancellation? cancellation,
  }) => _execute(() async {
    cancellation?.check();
    lastImportWarnings = const [];
    requireConfig(
      name.trim().isNotEmpty && name.length <= 100,
      '配置名称需为 1–100 个字符',
    );
    final download = kind == ConfigurationSourceKind.remote
        ? await const SubscriptionFetcher().download(
            url!,
            cancellation: cancellation,
          )
        : null;
    cancellation?.check();
    final original =
        download?.text ?? text ?? canonicalJson(manualProfile!.toJson());
    final sourceId = const Uuid().v4();
    await _withProviderState(sourceId, () async {
      await ruleProviders.ensureFor(
        sourceId,
        original,
        cancellation: cancellation,
      );
      cancellation?.check();
      final warnings = <String>[];
      final parsed =
          manualProfile ??
          const ConfigurationImporter().parse(
            original,
            name: name,
            warnings: warnings,
          );
      if (!compiler.allowTun && parsed.tun.enabled) {
        warnings.add('Android 使用系统 VPN 管理隧道地址和路由，订阅 TUN 设置保留在原文中');
      }
      await geoResources.ensureFor(parsed, cancellation: cancellation);
      cancellation?.check();
      final selected = parsed.nodes.firstOrNull?.id ?? directTarget;
      compiler.compile(parsed, mixedPort: mixedPort, selectedNodeId: selected);
      final entry = ConfigurationSource(
        id: sourceId,
        name: name,
        kind: kind,
        original: original,
        profile: parsed,
        selectedNodeId: selected,
        updatedAt: DateTime.now().toUtc(),
        url: url,
        subscriptionInfo: download?.info,
        warnings: _compressWarnings(warnings),
      );
      final next = library.upsert(entry, activate: library.activeId == null);
      next.validate();
      cancellation?.beginCommit();
      if (next.activeId == entry.id) {
        await _save(parsed, selection: selected, nextLibrary: next);
      } else {
        await store.saveClientState(
          profile,
          mixedPort,
          selectedNodeId,
          library: next,
        );
        library = next;
      }
      lastImportWarnings = entry.warnings;
    });
  });

  Future<void> activateConfiguration(String id) {
    cancelPendingSwitches();
    cancelNodeTests();
    return _switch('source', (cancellation) async {
      if (id == library.activeId) return;
      await _withProviderState(id, () async {
        final next = library.select(id);
        final source = next.active!;
        if (!await ruleProviders.activate(source.id)) {
          await ruleProviders.ensureFor(
            source.id,
            source.original,
            cancellation: cancellation,
          );
        }
        await _save(
          source.profile,
          selection: source.selectedNodeId,
          nextLibrary: next,
          cancellation: cancellation,
        );
      });
    });
  }

  Future<void> removeConfiguration(String id) => _execute(() async {
    final next = library.remove(id);
    await ruleProviders.forget(id);
    await store.saveClientState(
      profile,
      mixedPort,
      selectedNodeId,
      library: next,
    );
    library = next;
  });

  Future<void> refreshConfiguration(String id) {
    if (id == library.activeId) cancelNodeTests();
    return _execute(() async {
      lastImportWarnings = const [];
      final old = library.source(id);
      requireConfig(old.kind == ConfigurationSourceKind.remote, '本地配置无需远程更新');
      final download = await const SubscriptionFetcher().download(old.url!);
      final original = download.text;
      const importer = ConfigurationImporter();
      await _withProviderState(old.id, () async {
        await ruleProviders.ensureFor(old.id, original);
        final warnings = <String>[];
        final parsed = importer.reconcile(
          importer.parse(original, name: old.name, warnings: warnings),
          old,
        );
        if (!compiler.allowTun && parsed.tun.enabled) {
          warnings.add('Android 使用系统 VPN 管理隧道地址和路由，订阅 TUN 设置保留在原文中');
        }
        await geoResources.ensureFor(parsed);
        compiler.compile(
          parsed,
          mixedPort: mixedPort,
          selectedNodeId: old.selectedNodeId,
        );
        final entry = ConfigurationSource(
          id: old.id,
          name: old.name,
          kind: old.kind,
          original: original,
          profile: parsed,
          selectedNodeId: old.selectedNodeId,
          updatedAt: DateTime.now().toUtc(),
          url: old.url,
          subscriptionInfo: download.info,
          warnings: _compressWarnings(warnings),
        );
        final next = library.upsert(entry);
        next.validate();
        if (next.activeId == id) {
          await _save(parsed, selection: old.selectedNodeId, nextLibrary: next);
        } else {
          await store.saveClientState(
            profile,
            mixedPort,
            selectedNodeId,
            library: next,
          );
          library = next;
        }
        lastImportWarnings = entry.warnings;
      });
    });
  }

  Future<void> close() async {
    _poller?.cancel();
    await stop();
    await _probeFuture;
    await bridge.close();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    cancelPendingSwitches();
    _disposed = true;
    _poller?.cancel();
    super.dispose();
  }
}
