import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:floway/core/bridge.dart';
import 'package:floway/core/configuration_library.dart';
import 'package:floway/core/controller.dart';
import 'package:floway/core/snapshot_store.dart';
import 'package:floway/ui/store/client_store.dart';

import 'fake_host.dart';

void main() {
  late Directory root;
  late FakeHost host;
  late ClientController c;
  late FlvpClientStore store;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('floway-probe-');
    host = FakeHost();
    c = ClientController(store: SnapshotStore(root), bridge: CoreBridge(host));
    store = FlvpClientStore(c);
    await store.initializeClient();
    await c.importConfiguration(
      'A',
      ConfigurationSourceKind.file,
      text: 'http://a.test:8080#A1\nhttp://a.test:8081#A2',
    );
    await store.initializeClient();
  });
  tearDown(() async {
    await store.close();
    store.dispose();
    c.dispose();
    await root.delete(recursive: true);
  });

  test('disconnected single and batch tests never create a user connection or runtime journal', () async {
    final selection = c.selectedNodeId;
    store.testNode(c.profile.nodes.last.id);
    await c.nodeTestsDone;
    expect(c.error, null);
    expect(c.nodeDelays.keys, [c.profile.nodes.last.id]);
    expect(c.nodeDelays.values.single, 42);
    expect(store.running, false);
    expect(c.selectedNodeId, selection);
    expect(await c.store.hasPending(), false);
    expect(await Directory('${root.path}/runtime').list().isEmpty, true);
    store.testNodes();
    await c.nodeTestsDone;
    expect(c.nodeDelays.length, 2);
    expect(host.operations, isNot(contains('start')));
    expect(store.running, false);
  });

  test(
    'stopping during a stalled measurement does not wait for its timeout',
    () async {
      await c.connect();
      host.probeEntered = Completer<void>();
      host.probeGate = Completer<void>();
      store.testNodes();
      await host.probeEntered!.future;
      await c.stop().timeout(const Duration(milliseconds: 500));
      expect(store.running, false);
      await c.nodeTestsDone.timeout(const Duration(seconds: 1));
      expect(host.operations, contains('cancelProbe'));
      expect(c.nodeDelays, isEmpty);
      expect(c.testingNodes, isEmpty);
    },
  );

  test('late measurements cannot overwrite a switched subscription or its selection', () async {
    await c.importConfiguration(
      'B',
      ConfigurationSourceKind.file,
      text: 'http://b.test:8080#B1',
    );
    final b = c.library.sources.last;
    host.probeEntered = Completer<void>();
    host.probeGate = Completer<void>();
    store.testNodes();
    await host.probeEntered!.future;
    store.activateSub(b.id);
    await store.flushSettings();
    expect(c.library.activeId, b.id);
    expect(c.selectedNodeId, b.selectedNodeId);
    host.probeGate!.complete();
    await c.nodeTestsDone;
    expect(c.nodeDelays, isEmpty);
    expect(store.nodes.where((n) => n.latency != null), isEmpty);
  });

  test('a queued cancelled measurement is never launched', () async {
    store.testNodes();
    store.cancelNodeTests();
    await c.nodeTestsDone;
    expect(host.operations, isNot(contains('startProbe')));
    expect(c.testing, false);
  });
}
