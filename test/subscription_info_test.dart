import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:floway/core/bridge.dart';
import 'package:floway/core/configuration_library.dart';
import 'package:floway/core/controller.dart';
import 'package:floway/core/snapshot_store.dart';
import 'package:floway/core/subscription_info.dart';
import 'package:floway/ui/store/client_store.dart';

import 'fake_host.dart';

void main() {
  test('subscription metadata handles decimal values, absent quota and invalid dates', () {
    final info = SubscriptionInfo.fromHeader(
      'Upload = 100.9; download=200; total=50; expire=1800000000',
    );
    expect(info.used, 300);
    expect(info.hasQuota, true);
    expect(info.expireDate, isNotNull);
    final bad = SubscriptionInfo.fromHeader(
      'upload=-1;download=NaN;total=Infinity;expire=1e30',
    );
    expect(bad.used, 0);
    expect(bad.hasQuota, false);
    expect(bad.expireDate, null);
    expect(SubscriptionInfo.fromHeader(null).hasQuota, false);
  });

  test(
    'metadata and rule resources survive inactive import and failed refresh',
    () async {
      final root = await Directory.systemTemp.createTemp('floway-sub-test-');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var broken = false;
      var payload = 'payload:\n  - +.original.invalid\n';
      server.listen((request) async {
        if (request.uri.path == '/rules') {
          request.response.write(payload);
        } else {
          request.response.headers.set(
            'subscription-userinfo',
            broken ? 'total=99' : 'upload=1000000000; download=2000000000; total=10000000000; expire=1800000000',
          );
          request.response.write(
            jsonEncode({
              'proxies': [
                {
                  'name': 'A',
                  'type': 'http',
                  'server': '127.0.0.1',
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
              'rules': ['RULE-SET,ads,REJECT', 'MATCH,DIRECT'],
              if (broken) 'proxies': [],
            }),
          );
        }
        await request.response.close();
      });
      final controller = ClientController(
        store: SnapshotStore(root),
        bridge: CoreBridge(FakeHost()),
      );
      final store = FlvpClientStore(controller);
      addTearDown(() async {
        store.dispose();
        await controller.close();
        controller.dispose();
        await server.close(force: true);
        await root.delete(recursive: true);
      });
      await store.initializeClient();
      await controller.importConfiguration(
        'Quota',
        ConfigurationSourceKind.remote,
        url: 'http://127.0.0.1:${server.port}/sub',
      );
      expect(controller.error, null);
      final id = controller.library.activeId!;
      final provider = controller.ruleProviders;
      final oldIndex = await provider.index.readAsString();
      final oldManifest = await provider.manifest(id).readAsString();
      final entry = (jsonDecode(oldIndex)['providers'] as List).single;
      final oldFile = File('${provider.root.path}/${entry['file']}');
      await controller.importConfiguration(
        'Inactive',
        ConfigurationSourceKind.file,
        text: 'http://other.test:8080',
      );
      expect(await provider.index.readAsString(), oldIndex);
      await controller.removeConfiguration(id);
      expect(controller.error, contains('先切换'));
      expect(await oldFile.exists(), true);
      broken = true;
      payload = 'payload:\n  - +.changed.invalid\n';
      await controller.refreshConfiguration(id);
      expect(controller.error, isNotNull);
      expect(await provider.index.readAsString(), oldIndex);
      expect(await provider.manifest(id).readAsString(), oldManifest);
      expect(await oldFile.readAsString(), contains('original.invalid'));
      expect(controller.library.active!.subscriptionInfo!.total, 10000000000);
      await store.initializeClient();
      expect(store.subs.firstWhere((s) => s.id == id).used, 3);
      expect(store.subs.firstWhere((s) => s.id == id).hasQuota, true);
    },
  );
}
