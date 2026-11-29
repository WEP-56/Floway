import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:floway/core/bridge.dart';
import 'package:floway/core/configuration_library.dart';
import 'package:floway/core/controller.dart';
import 'package:floway/core/snapshot_store.dart';
import 'package:floway/ui/store/client_store.dart';

import 'fake_host.dart';

const fixture = '''
proxies:
  - {name: A, type: socks5, server: a.test, port: 1080, udp: true}
  - {name: B, type: socks5, server: b.test, port: 1080, udp: true}
  - {name: C, type: socks5, server: c.test, port: 1080, udp: true}
proxy-groups:
  - {name: Group one, type: select, proxies: [A, B, C]}
  - {name: Group two, type: select, proxies: [A, B, C]}
rules:
  - MATCH,PROXY
''';

class CommitFailure extends SnapshotStore {
  CommitFailure(super.root);
  bool fail = false;
  @override
  Future<void> commit(int revision, String hash) async {
    if (fail) {
      fail = false;
      throw const FileSystemException('selection commit failed');
    }
    await super.commit(revision, hash);
  }
}

void main() {
  late Directory root;
  late FakeHost host;
  late ClientController c;
  late CommitFailure snapshots;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('floway-switch-');
    host = FakeHost();
    snapshots = CommitFailure(root);
    c = ClientController(store: snapshots, bridge: CoreBridge(host));
    await c.initialize();
    await c.importConfiguration(
      'Source A',
      ConfigurationSourceKind.file,
      text: fixture,
    );
    await c.connect();
    expect(c.error, isNull);
    host.operations.clear();
  });
  tearDown(() async {
    await c.stop();
    c.dispose();
    await root.delete(recursive: true);
  });

  test('latest node wins without restart, same selection is a no-op', () async {
    final generation = c.status.generation;
    final nodes = c.profile.nodes;
    await Future.wait([
      c.selectNode(nodes[1].id),
      c.selectNode(nodes[0].id),
      c.selectNode(nodes[2].id),
    ]);
    expect(host.operations.where((op) => op == 'select').length, 1);
    expect(host.operations, isNot(contains('apply')));
    expect(c.status.generation, generation);
    expect(c.status.selected, nodes[2].coreName);
    expect(c.selectedNodeId, nodes[2].id);
    expect((await snapshots.loadLibrary()).active!.selectedNodeId, nodes[2].id);
    final revision = c.status.appliedRevision;
    await c.selectNode(nodes[2].id);
    expect(c.status.appliedRevision, revision);
  });

  test(
    'in-flight choice completes then only the latest waiting choice runs',
    () async {
      final nodes = c.profile.nodes;
      host.selectGate = Completer<void>();
      host.selectEntered = Completer<void>();
      final first = c.selectNode(nodes[1].id);
      await host.selectEntered!.future;
      final skipped = c.selectNode(nodes[0].id);
      final last = c.selectNode(nodes[2].id);
      host.selectGate!.complete();
      await Future.wait([first, skipped, last]);
      expect(host.operations.where((op) => op == 'select').length, 2);
      expect(c.selectedNodeId, nodes[2].id);
    },
  );

  test(
    'different selectors compose against the latest committed profile',
    () async {
      final groups = c.profile.groups;
      final nodes = c.profile.nodes;
      await Future.wait([
        c.selectGroupMember(groups[0].id, nodes[1].id),
        c.selectGroupMember(groups[1].id, nodes[2].id),
        c.selectNode(nodes[2].id),
      ]);
      expect(c.error, isNull);
      expect(c.profile.groups[0].selectedId, nodes[1].id);
      expect(c.profile.groups[1].selectedId, nodes[2].id);
      expect(c.selectedNodeId, nodes[2].id);
      expect(host.operations.where((op) => op == 'select').length, 3);
    },
  );

  test(
    'selection failure retains old outlet and clears transaction journal',
    () async {
      final old = c.selectedNodeId;
      final revision = c.status.appliedRevision;
      host.failSelect = true;
      await c.selectNode(c.profile.nodes.last.id);
      expect(c.error, contains('injected selection failure'));
      expect(c.selectedNodeId, old);
      expect(c.status.appliedRevision, revision);
      expect((await snapshots.loadLibrary()).active!.selectedNodeId, old);
      expect(await snapshots.hasPending(), false);
    },
  );

  test(
    'selection commit failure remains recoverable after reattachment',
    () async {
      final node = c.profile.nodes.last;
      snapshots.fail = true;
      await c.selectNode(node.id);
      expect(c.error, contains('selection commit failed'));
      expect(c.selectedNodeId, node.id);
      expect(await snapshots.hasPending(), true);
      c.dispose();
      c = ClientController(store: snapshots, bridge: CoreBridge(host));
      await c.initialize();
      expect(c.error, isNull);
      expect(c.selectedNodeId, node.id);
      expect(await snapshots.hasPending(), false);
    },
  );

  test(
    'switching node does not cancel or redirect independent measurement',
    () async {
      host.probeGate = Completer<void>();
      host.probeEntered = Completer<void>();
      final measured = c.profile.nodes.first;
      final measurement = c.testNodeDelays(nodeId: measured.id);
      await host.probeEntered!.future;
      final node = c.profile.nodes.last;
      await c.selectNode(node.id);
      expect(host.probeCancelled, false);
      host.probeGate!.complete();
      await measurement;
      expect(c.selectedNodeId, node.id);
      expect(c.nodeDelays[measured.id], 42);
    },
  );

  test('latest source wins, stop discards waiting source changes', () async {
    await c.importConfiguration(
      'Source B',
      ConfigurationSourceKind.file,
      text: fixture,
    );
    await c.importConfiguration(
      'Source C',
      ConfigurationSourceKind.file,
      text: fixture,
    );
    final sources = c.library.sources;
    await Future.wait([
      c.activateConfiguration(sources[1].id),
      c.activateConfiguration(sources[2].id),
      c.activateConfiguration(sources[0].id),
    ]);
    expect(host.operations, isNot(contains('apply')));
    host.applyEntered = Completer<void>();
    host.applyGate = Completer<void>();
    final first = c.activateConfiguration(sources[1].id);
    await host.applyEntered!.future;
    final pending = c.activateConfiguration(sources[2].id);
    final stop = c.stop();
    host.applyGate!.complete();
    await Future.wait([first, pending, stop]);
    expect(c.status.running, false);
    expect(c.library.activeId, sources[1].id);
    expect(host.operations.where((op) => op == 'apply').length, 1);
    expect(await snapshots.hasPending(), false);
  });

  test(
    'UI coalesces repeated choices before they reach the native queue',
    () async {
      final ui = FlvpClientStore(c);
      try {
        await ui.initializeClient();
        final nodes = c.profile.nodes;
        await Future.wait([
          ui.selectNode(nodes[1].id),
          ui.selectNode(nodes[0].id),
          ui.selectNode(nodes[2].id),
        ]);
        expect(c.selectedNodeId, nodes[2].id);
        expect(ui.selectedNodeId, nodes[2].id);
        expect(host.operations.where((op) => op == 'select').length, 1);
        expect(ui.toast?.message, contains(nodes[2].displayName));
      } finally {
        ui.dispose();
      }
    },
  );

  test('older compatible hosts use restart fallback', () async {
    host.supportsLiveSelection = false;
    await c.bridge.initialize();
    await c.selectNode(c.profile.nodes.last.id);
    expect(c.error, isNull);
    expect(host.operations, contains('apply'));
    expect(host.operations, isNot(contains('select')));
  });

  test(
    'node feedback is immediate and failure returns to actual selection',
    () async {
      final ui = FlvpClientStore(c);
      try {
        await ui.initializeClient();
        final old = c.selectedNodeId;
        final target = c.profile.nodes.last;
        host.selectGate = Completer<void>();
        host.selectEntered = Completer<void>();
        host.failSelect = true;
        final work = ui.selectNode(target.id);
        expect(ui.selectedNodeId, target.id);
        expect(ui.pendingNodeId, target.id);
        expect(ui.appliedNode.id, old);
        await host.selectEntered!.future;
        expect(c.selectedNodeId, old);
        host.selectGate!.complete();
        await work;
        expect(ui.selectedNodeId, old);
        expect(ui.pendingNodeId, isNull);
        expect(ui.toast!.message, contains('injected selection failure'));
      } finally {
        ui.dispose();
      }
    },
  );

  test(
    'source preview accepts a node choice before source apply finishes',
    () async {
      await c.importConfiguration(
        'Source B',
        ConfigurationSourceKind.file,
        text: fixture,
      );
      final a = c.library.active!, b = c.library.sources.last;
      final ui = FlvpClientStore(c);
      try {
        await ui.initializeClient();
        host.applyGate = Completer<void>();
        host.applyEntered = Completer<void>();
        ui.activateSub(b.id);
        expect(ui.activeSub.id, b.id);
        expect(ui.activeSub.pending, true);
        expect(ui.nodes.last.id, b.profile.nodes.last.id);
        expect(c.library.activeId, a.id);
        final nodeChoice = ui.selectNode(b.profile.nodes.last.id);
        expect(ui.selectedNodeId, b.profile.nodes.last.id);
        await host.applyEntered!.future;
        expect(host.operations, isNot(contains('select')));
        host.applyGate!.complete();
        await nodeChoice;
        await ui.flushSettings();
        expect(c.library.activeId, b.id);
        expect(c.selectedNodeId, b.profile.nodes.last.id);
        expect(ui.pendingSourceId, isNull);
        expect(ui.pendingNodeId, isNull);
      } finally {
        ui.dispose();
      }
    },
  );

  test(
    'source failure restores preview and discards its waiting node choice',
    () async {
      await c.importConfiguration(
        'Source B',
        ConfigurationSourceKind.file,
        text: fixture,
      );
      final a = c.library.active!, b = c.library.sources.last;
      final ui = FlvpClientStore(c);
      try {
        await ui.initializeClient();
        host.failApply = true;
        ui.activateSub(b.id);
        final nodeChoice = ui.selectNode(b.profile.nodes.last.id);
        await nodeChoice;
        await ui.flushSettings();
        expect(ui.activeSub.id, a.id);
        expect(ui.nodes.last.id, a.profile.nodes.last.id);
        expect(ui.pendingSourceId, isNull);
        expect(host.operations, isNot(contains('select')));
        expect(ui.toast!.message, contains('已恢复上一配置'));
      } finally {
        ui.dispose();
      }
    },
  );

  test(
    'late source acknowledgement never overwrites the latest preview',
    () async {
      await c.importConfiguration(
        'Source B',
        ConfigurationSourceKind.file,
        text: fixture,
      );
      await c.importConfiguration(
        'Source C',
        ConfigurationSourceKind.file,
        text: fixture,
      );
      final b = c.library.sources[1], last = c.library.sources[2];
      final ui = FlvpClientStore(c);
      try {
        await ui.initializeClient();
        host.applyGate = Completer<void>();
        host.applyEntered = Completer<void>();
        ui.activateSub(b.id);
        await host.applyEntered!.future;
        ui.activateSub(last.id);
        final seen = <String>[];
        ui.addListener(() {
          seen.add(ui.activeSub.id);
        });
        host.applyGate!.complete();
        await ui.flushSettings();
        expect(c.library.activeId, last.id);
        expect(seen, everyElement(last.id));
        expect(ui.pendingSourceId, isNull);
      } finally {
        ui.dispose();
      }
    },
  );
}
