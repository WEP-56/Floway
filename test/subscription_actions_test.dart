import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:floway/core/bridge.dart';
import 'package:floway/core/compiler.dart';
import 'package:floway/core/configuration_library.dart';
import 'package:floway/core/controller.dart';
import 'package:floway/core/operation_cancellation.dart';
import 'package:floway/core/snapshot_store.dart';
import 'package:floway/ui/store/client_store.dart';

import 'fake_host.dart';

void main() {
  late Directory root;
  late ClientController c;
  late FlvpClientStore store;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('floway-sub-actions-');
    c = ClientController(
      store: SnapshotStore(root),
      bridge: CoreBridge(FakeHost()),
    );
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
    store.dispose();
    await c.close();
    c.dispose();
    await root.delete(recursive: true);
  });

  for (final provider in [false, true]) {
    test(
      'cancels ${provider ? 'provider' : 'subscription'} download without changing source or index',
      () async {
        final before = canonicalJson(c.library.toJson());
        final index = await c.ruleProviders.index.readAsString();
        final entered = Completer<void>();
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((request) async {
          if (provider && request.uri.path == '/sub') {
            request.response.write(
              jsonEncode({
                'proxies': [
                  {
                    'name': 'B',
                    'type': 'http',
                    'server': 'b.test',
                    'port': 8080,
                  },
                ],
                'rule-providers': {
                  'ads': {
                    'type': 'http',
                    'behavior': 'domain',
                    'url': 'http://127.0.0.1:${server.port}/rules',
                  },
                },
                'rules': ['RULE-SET,ads,REJECT', 'MATCH,B'],
              }),
            );
            await request.response.close();
          } else {
            entered.complete();
            // The server deliberately never sends headers.
          }
        });
        final cancellation = OperationCancellation();
        try {
          final importing = store.importRemoteConfiguration(
            'B',
            'http://127.0.0.1:${server.port}/sub',
            cancellation: cancellation,
          );
          await entered.future.timeout(const Duration(seconds: 3));
          expect(cancellation.cancel(), true);
          expect(await importing.timeout(const Duration(seconds: 3)), false);
          expect(c.error, null);
          expect(canonicalJson(c.library.toJson()), before);
          expect(canonicalJson((await c.store.loadLibrary()).toJson()), before);
          expect(await c.ruleProviders.index.readAsString(), index);
          expect(c.busy, false);
        } finally {
          await server.close(force: true);
        }
      },
    );
  }

  test(
    'cancel before queued work skips download and leaves the queue usable',
    () async {
      final cancellation = OperationCancellation()..cancel();
      expect(
        await store.importRemoteConfiguration(
          'cancelled',
          'http://127.0.0.1:1/',
          cancellation: cancellation,
        ),
        false,
      );
      expect(c.error, null);
      expect(c.library.sources.length, 1);
      await store.selectNode(c.profile.nodes.last.id);
      expect(c.selectedNodeId, c.profile.nodes.last.id);
    },
  );

  test('queued node selection cannot replace a newly selected subscription default', () async {
    await c.importConfiguration(
      'B',
      ConfigurationSourceKind.file,
      text: 'http://b.test:8080#B1',
    );
    final aId = c.library.activeId!;
    final aSelection = c.selectedNodeId;
    final b = c.library.sources.last;
    final oldNode = c.profile.nodes.last.id;
    store.activateSub(b.id);
    expect(store.activeSub.id, b.id);
    expect(store.nodes.any((n) => n.id == oldNode), false);
    await store.selectNode(oldNode);
    expect(store.toast?.message, contains('节点已不存在'));
    await store.flushSettings();
    expect(c.library.activeId, b.id);
    expect(c.selectedNodeId, b.selectedNodeId);
    expect(c.library.source(aId).selectedNodeId, aSelection);
    expect(store.toast?.message, '已切换活动配置');
  });

  test('compatibility diagnostics survive reload and do not leak into a switch toast', () async {
    await c.importConfiguration(
      'Partial',
      ConfigurationSourceKind.file,
      text:
          '''
proxies:
  - {name: available, type: http, server: example.test, port: 8080}
  - {name: unsupported, type: wireguard, server: example.test, port: 8081}
rules: [MATCH,available]
'''
              .replaceFirst(
                'rules: [MATCH,available]',
                'rules: ["MATCH,available"]',
              ),
    );
    expect(c.error, null);
    final source = c.library.sources.last;
    expect(source.warnings, isNotEmpty);
    await store.initializeClient();
    expect(store.subs.last.nodeCount, 1);
    expect(store.subs.last.warnings, source.warnings);
    store.activateSub(source.id);
    await store.flushSettings();
    expect(store.toast?.message, '已切换活动配置');
    expect((await c.store.loadLibrary()).active!.warnings, source.warnings);
  });
}
