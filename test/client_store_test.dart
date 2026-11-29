import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:floway/core/bridge.dart';
import 'package:floway/core/controller.dart';
import 'package:floway/core/profile.dart';
import 'package:floway/core/snapshot_store.dart';
import 'package:floway/ui/store/client_store.dart';
import 'package:floway/ui/store/models.dart';

import 'fake_host.dart';

const node = ProxyNode(
  id: '97bf1420-1849-4963-96c8-d836aa75a5c5',
  displayName: '已保存 HTTP 节点',
  protocol: NodeProtocol.http,
  server: '127.0.0.1',
  port: 8080,
);

void main() {
  late Directory root;
  late FakeHost host;
  late ClientController controller;
  late FlvpClientStore store;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('flvp-client-store-');
    final snapshots = SnapshotStore(root);
    await snapshots.initialize();
    await snapshots.saveClientState(
      Profile.initial().copyWith(nodes: [node]),
      17932,
      node.id,
    );
    host = FakeHost();
    controller = ClientController(store: snapshots, bridge: CoreBridge(host));
    store = FlvpClientStore(controller);
    await store.initializeClient();
  });
  tearDown(() async {
    store.dispose();
    await controller.close();
    controller.dispose();
    await root.delete(recursive: true);
  });

  test(
    'loads existing nodes and port without overwriting disk or demo data',
    () async {
      expect(store.running, isFalse);
      expect(store.nodes.map((n) => n.id), [directTarget, node.id]);
      expect(store.selectedNodeId, node.id);
      expect(store.settings.mixedPort, '17932');
      expect(store.subs, isEmpty);
      expect(store.traffic.up, 0);
      expect(store.hist['down'], everyElement(0));
      expect((await controller.store.loadProfile()).nodes.single.id, node.id);
      expect(host.operations, ['capabilities', 'status']);
    },
  );

  test(
    'appearance persists independently of the active configuration',
    () async {
      store.setSettings((s) => s.copyWith(theme: FlvpThemeMode.dark));
      await store.flushSettings();
      expect((await controller.store.loadAppearance())['theme'], 'dark');
      await store.initializeClient();
      expect(store.settings.theme, FlvpThemeMode.dark);
      expect(host.operations, isNot(contains('apply')));
      expect((await controller.store.loadProfile()).nodes.single.id, node.id);
    },
  );

  test(
    'real delay action keeps current selection and publishes measured latency',
    () async {
      await store.toggleRunning();
      store.testNodes();
      await controller.nodeTestsDone;
      expect(store.testing, false);
      expect(store.nodes.firstWhere((n) => n.id == node.id).latency, 42);
      expect(store.selectedNodeId, node.id);
      expect(host.operations.where((op) => op == 'apply'), isEmpty);
      await store.selectNode(directTarget);
      expect(store.nodes.firstWhere((n) => n.id == node.id).latency, 42);
    },
  );

  test('closing during delay testing cancels later batches', () async {
    await controller.save(
      controller.profile.copyWith(
        nodes: [
          for (var i = 0; i < 9; i++)
            ProxyNode(
              id: '97bf1420-1849-4963-96c8-${i.toString().padLeft(12, '0')}',
              displayName: 'Node $i',
              protocol: NodeProtocol.http,
              server: '127.0.0.1',
              port: 8080,
            ),
        ],
      ),
    );
    await store.toggleRunning();
    host.probeGate = Completer<void>();
    host.probeEntered = Completer<void>();
    store.testNodes();
    await host.probeEntered!.future;
    final closing = store.close();
    host.probeGate!.complete();
    await closing;
    expect(host.operations.where((op) => op == 'startProbe').length, 1);
    expect(store.running, false);
    expect(store.testing, false);
  });

  test(
    'power delegates start/stop and reflects native failure and rollback',
    () async {
      await store.toggleRunning();
      expect(store.running, isTrue);
      host.failApply = true;
      store.setSettings((s) => s.copyWith(mode: FlvpProxyMode.global));
      await store.flushSettings();
      expect(store.settings.mode, FlvpProxyMode.rule);
      expect(store.toast!.message, contains('已恢复上一配置'));
      expect(store.running, isTrue);
      await store.toggleRunning();
      expect(store.running, isFalse);
    },
  );

  test(
    'mode and node apply persist while appearance never restarts native core',
    () async {
      await store.toggleRunning();
      final operationCount = host.operations.length;
      store.toggleTheme();
      await store.flushSettings();
      expect(host.operations.length, operationCount);
      store.setSettings((s) => s.copyWith(mode: FlvpProxyMode.global));
      await store.selectNode(directTarget);
      expect(controller.profile.mode, RoutingMode.global);
      expect(controller.selectedNodeId, directTarget);
      expect(store.selectedNodeId, directTarget);
      expect((await controller.store.loadProfile()).mode, RoutingMode.global);
    },
  );

  test(
    'debounced fields apply only full valid port and preserve existing nodes',
    () async {
      store.setSettings((s) => s.copyWith(mixedPort: '1'));
      store.setSettings((s) => s.copyWith(mixedPort: '17934'));
      await store.flushSettings();
      expect(controller.mixedPort, 17934);
      expect(controller.profile.nodes.single.id, node.id);
      store.setSettings((s) => s.copyWith(mixedPort: '70000'));
      await store.flushSettings();
      expect(store.settings.mixedPort, '17934');
      expect(controller.mixedPort, 17934);
      expect(store.toast!.message, contains('1024–65535'));
    },
  );

  test(
    'unsupported operations never fake success or mutate settings',
    () async {
      store.setSettings((s) => s.copyWith(systemProxy: true));
      expect(store.settings.systemProxy, isFalse);
      // 普通宿主没有管理员协助进程：TUN 开关必须被拒绝而不是伪造成功。
      store.setSettings((s) => s.copyWith(tunMode: true));
      expect(store.settings.tunMode, isFalse);
      expect(store.subs, isEmpty);
      expect(store.toast!.message, contains('TUN'));
      expect(host.operations, ['capabilities', 'status']);
    },
  );

  test(
    'system proxy requires a running listener and follows native state',
    () async {
      host.supportsSystemProxy = true;
      // Capabilities were loaded during setup; initialize a fresh controller to
      // exercise the Windows capability handshake.
      store.dispose();
      controller.dispose();
      controller = ClientController(
        store: controller.store,
        bridge: CoreBridge(host),
      );
      store = FlvpClientStore(controller);
      await store.initializeClient();

      store.setSettings((s) => s.copyWith(systemProxy: true));
      expect(store.settings.systemProxy, isFalse);
      expect(store.toast!.message, contains('先启动'));

      await store.toggleRunning();
      store.setSettings((s) => s.copyWith(systemProxy: true));
      await store.flushSettings();
      expect(host.operations.last, 'enableSystemProxy');
      expect(store.settings.systemProxy, isTrue);

      store.setSettings((s) => s.copyWith(systemProxy: false));
      await store.flushSettings();
      expect(host.operations.last, 'disableSystemProxy');
      expect(store.settings.systemProxy, isFalse);
      host.failSystemProxy = true;
      store.setSettings((s) => s.copyWith(systemProxy: true));
      await store.flushSettings();
      expect(store.settings.systemProxy, isFalse);
      expect(store.toast!.message, contains('test WinINet failure'));
    },
  );

  test('second power press cancels in-flight native start', () async {
    host.startGate = Completer<void>();
    host.startEntered = Completer<void>();
    final starting = store.toggleRunning();
    expect(store.runtime.label, '正在连接');
    expect(store.runtime.powerOn, true);
    expect(store.runtime.powerBusy, true);
    expect(store.running, false);
    await host.startEntered!.future;
    final stopping = store.toggleRunning();
    expect(store.runtime.label, '正在停止');
    expect(store.runtime.powerOn, false);
    host.startGate!.complete();
    await Future.wait([starting, stopping]);
    expect(store.running, isFalse);
    expect(host.operations.last, 'stop');
    expect(await controller.store.hasPending(), isFalse);
  });

  test('network recovery preserves run intent and remains stoppable', () async {
    await store.toggleRunning();
    for (final phase in ['waiting', 'recovering', 'failed']) {
      host.status = {
        ...host.status,
        'state': phase == 'waiting' ? 'running' : 'recovering',
        'networkRecovery': phase,
        'networkRevision': 7,
        'networkHandle': phase == 'waiting' ? 0 : 1234,
      };
      await controller.refresh();
      expect(store.runtime.powerOn, true);
      expect(store.runtime.powerBusy, true);
      expect(store.runtime.label, phase == 'waiting' ? '等待网络恢复' : '正在恢复连接');
      expect(controller.status.networkRevision, 7);
    }
    final starts = host.operations.where((op) => op == 'start').length;
    host.stopGate = Completer<void>();
    host.stopEntered = Completer<void>();
    final stopping = store.toggleRunning();
    expect(store.runtime.powerOn, false);
    expect(store.runtime.label, '正在停止');
    await host.stopEntered!.future;
    host.stopGate!.complete();
    await stopping;
    expect(store.running, false);
    expect(host.operations.where((op) => op == 'start').length, starts);
  });

  test(
    'stop feedback precedes acknowledgement and restart keeps latest intent',
    () async {
      await store.toggleRunning();
      host.stopGate = Completer<void>();
      host.stopEntered = Completer<void>();
      final stopping = store.toggleRunning();
      expect(store.runtime.label, '正在停止');
      expect(store.runtime.powerOn, false);
      expect(store.running, true);
      await host.stopEntered!.future;
      final restarting = store.toggleRunning();
      expect(store.runtime.label, '正在连接');
      expect(store.runtime.powerOn, true);
      host.stopGate!.complete();
      await Future.wait([stopping, restarting]);
      expect(store.running, true);
      expect(store.runtime.label, '已连接');
      expect(host.operations.last, 'start');
    },
  );

  test('later settings draft survives an in-flight node switch', () async {
    await store.toggleRunning();
    host.selectGate = Completer<void>();
    host.selectEntered = Completer<void>();
    final switching = store.selectNode(directTarget);
    await host.selectEntered!.future;
    store.setSettings((s) => s.copyWith(mode: FlvpProxyMode.global));
    host.selectGate!.complete();
    await switching;
    expect(store.settings.mode, FlvpProxyMode.global);
    await store.flushSettings();
    expect(controller.profile.mode, RoutingMode.global);
    expect(controller.selectedNodeId, directTarget);
  });

  test(
    'dispose during native response leaves Android runtime running',
    () async {
      host.startGate = Completer<void>();
      host.startEntered = Completer<void>();
      final starting = store.toggleRunning();
      await host.startEntered!.future;
      store.dispose();
      host.startGate!.complete();
      await starting;
      expect(controller.status.running, isTrue);
      // TearDown still owns disposal; replace the already disposed adapter.
      store = FlvpClientStore(controller);
    },
  );
}
