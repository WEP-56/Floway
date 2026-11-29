import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:floway/core/bridge.dart';
import 'package:floway/core/compiler.dart';
import 'package:floway/core/controller.dart';
import 'package:floway/core/snapshot_store.dart';
import 'package:floway/core/transport.dart';
import 'package:floway/ui/app.dart';
import 'package:floway/ui/nav.dart';
import 'package:floway/ui/pages/import_sub_modal.dart';
import 'package:floway/ui/store/client_store.dart';
import 'package:floway/ui/widgets/controls.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'Android subscription import, cancel, switch and persisted choices',
    (tester) async {
      final support = await getApplicationSupportDirectory();
      final root = Directory(
        '${support.path}/integration/subscriptions-acceptance',
      );
      final expectation = File('${root.path}/acceptance.json');
      const reopen = bool.fromEnvironment('FLOWAY_IMPORT_REOPEN');
      if (!reopen && await root.exists()) await root.delete(recursive: true);
      final c = ClientController(
        store: SnapshotStore(root),
        bridge: CoreBridge(AndroidHostTransport(supportDirectory: root.path)),
      );
      final store = FlvpClientStore(c);
      addTearDown(() async {
        await c.close();
        store.dispose();
        c.dispose();
      });
      await store.initializeClient();
      expect(c.error, null);
      expect(c.status.running, false);
      await tester.pumpWidget(
        FlvpApp(
          store: store,
          shell: FlvpShellKind.mobile,
          initialPage: FlvpPageKey.profiles,
        ),
      );
      await tester.pump(const Duration(milliseconds: 600));

      Future<void> waitFor(bool Function() ready) async {
        final deadline = DateTime.now().add(const Duration(seconds: 25));
        while (!ready() && DateTime.now().isBefore(deadline)) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(ready(), true);
        expect(tester.takeException(), null);
      }

      Future<void> tap(Finder finder) async {
        await tester.ensureVisible(finder);
        await tester.pump(const Duration(milliseconds: 500));
        await tester.tap(finder);
        await tester.pump(const Duration(milliseconds: 500));
      }

      Future<void> nav(String page) => tap(find.byKey(ValueKey('nav-$page')));
      Finder field(String label) => find.descendant(
        of: find.byWidgetPredicate((w) => w is FlvpField && w.label == label),
        matching: find.byType(TextField),
      );
      Future<void> openImport(
        String name, {
        String? url,
        bool file = false,
      }) async {
        await tap(find.text('添加配置'));
        if (file) await tap(find.text('本地文件'));
        await tester.enterText(field('名称'), name);
        if (url != null) await tester.enterText(field('订阅链接'), url);
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pump(const Duration(milliseconds: 500));
      }

      Future<void> screenshot(String name) async {
        final bytes = await binding.takeScreenshot(name);
        await File('${support.path}/$name.png').writeAsBytes(bytes);
      }

      await binding.convertFlutterSurfaceToImage();
      await tester.pump();
      if (reopen) {
        final expected = jsonDecode(await expectation.readAsString()) as Map;
        expect(c.library.sources.length, 2);
        expect(c.library.activeId, expected['source']);
        expect(c.selectedNodeId, expected['node']);
        expect(c.profile.groups.single.selectedId, expected['member']);
        expect(await c.ruleProviders.index.readAsString(), expected['index']);
        final active = store.subs.singleWhere((sub) => sub.active);
        expect(active.warnings, isNotEmpty);
        expect(active.used, 3);
        expect(active.total, 10);
        await nav('proxies');
        expect(find.text('A1'), findsOneWidget);
        expect(find.text('B1'), findsNothing);
        expect(store.selectedNodeId, expected['node']);
        await screenshot('android-subscriptions-reopened');
        await tester.pumpWidget(const SizedBox());
        await root.delete(recursive: true);
        return;
      }

      final slowEntered = Completer<void>();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      String config(String tag, {bool partial = false}) => jsonEncode({
        'proxies': [
          for (var i = 1; i <= 2; i++)
            {
              'name': '$tag$i',
              'type': 'http',
              'server': '127.0.0.1',
              'port': 18100 + i,
            },
          if (partial)
            {
              'name': 'unsupported',
              'type': 'wireguard',
              'server': '127.0.0.1',
              'port': 18103,
            },
        ],
        'proxy-groups': [
          {
            'name': '$tag group',
            'type': 'select',
            'proxies': ['${tag}1', '${tag}2'],
          },
        ],
        'rule-providers': {
          'ads': {
            'type': 'http',
            'behavior': 'domain',
            'url': 'http://127.0.0.1:${server.port}/rules/$tag',
          },
        },
        'rules': ['RULE-SET,ads,REJECT', 'MATCH,$tag group'],
      });
      server.listen((request) async {
        if (request.uri.path == '/slow') {
          slowEntered.complete();
          return;
        }
        if (request.uri.path.startsWith('/rules/')) {
          request.response.write(
            'payload:\n  - +.${request.uri.pathSegments.last.toLowerCase()}.blocked.invalid\n',
          );
        } else if (request.uri.path == '/bad') {
          request.response.statusCode = 503;
        } else {
          request.response.headers.set(
            'subscription-userinfo',
            'upload=1000000000;download=2000000000;total=10000000000;expire=1893456000',
          );
          request.response.write(config('A', partial: true));
        }
        await request.response.close();
      });
      final base = 'http://127.0.0.1:${server.port}';
      await openImport('Acceptance A', url: '$base/sub');
      await tap(find.text('导入'));
      await waitFor(
        () =>
            store.subs.length == 1 &&
            find.byType(FlvpImportSubModal).evaluate().isEmpty,
      );
      final a = c.library.active!;
      expect(a.warnings, isNotEmpty);
      expect(a.profile.nodes.length, 2);
      expect(store.subs.single.total, 10);
      expect(store.subs.single.used, 3);
      await tap(find.text('${a.warnings.length} 项兼容提示'));
      expect(find.text(a.warnings.first), findsOneWidget);
      await screenshot('android-subscriptions-import');
      await tap(find.text('收起兼容提示'));
      await nav('proxies');
      await tap(find.text('A2'));
      await store.flushSettings();
      expect(c.selectedNodeId, a.profile.nodes.last.id);
      await tap(find.text('A group'));
      await tap(find.text('A2'));
      await store.flushSettings();
      expect(c.profile.groups.single.selectedId, a.profile.nodes.last.id);
      await nav('profiles');

      final before = canonicalJson(c.library.toJson());
      await openImport('Fail', url: '$base/bad');
      await tap(find.text('导入'));
      await waitFor(
        () => find.textContaining('HTTP 503').evaluate().isNotEmpty,
      );
      expect(canonicalJson(c.library.toJson()), before);
      await tap(find.text('取消'));
      await openImport('Cancel', url: '$base/slow');
      await tap(find.text('导入'));
      await waitFor(() => slowEntered.isCompleted);
      expect(find.text('处理中…'), findsOneWidget);
      await tap(find.text('取消'));
      await waitFor(() => !c.busy);
      expect(canonicalJson(c.library.toJson()), before);

      // ADB helper drives the real Android DocumentsUI, never a mocked picker.
      final fixture = File('${support.path}/android-import-fixture.yaml');
      await fixture.writeAsString(config('B'));
      final marker = File('${support.path}/android-import-picker.json');
      addTearDown(() async {
        for (final file in [fixture, marker]) {
          if (await file.exists()) await file.delete();
        }
      });
      for (final action in ['cancel', 'select']) {
        await openImport('Acceptance B', file: true);
        await marker.writeAsString(jsonEncode({'action': action}));
        await tap(find.text('选择文件并导入'));
        await waitFor(() => !marker.existsSync());
        if (action == 'cancel') {
          await waitFor(() => find.text('选择文件并导入').evaluate().isNotEmpty);
          expect(canonicalJson(c.library.toJson()), before);
          expect(find.textContaining('HTTP 503'), findsNothing);
          await tap(find.text('取消'));
        } else {
          await waitFor(
            () =>
                store.subs.length == 2 &&
                find.byType(FlvpImportSubModal).evaluate().isEmpty,
          );
        }
      }
      expect(c.library.activeId, a.id);
      final aIndex = await c.ruleProviders.index.readAsString();
      final b = c.library.sources.last;
      expect(b.kind.name, 'file');
      expect(store.subs.last.hasQuota, false);
      await tap(find.text('切换'));
      await store.flushSettings();
      expect(c.library.activeId, b.id);
      final bIndex = await c.ruleProviders.index.readAsString();
      expect(bIndex, isNot(aIndex));
      expect(bIndex, await c.ruleProviders.manifest(b.id).readAsString());
      await nav('proxies');
      expect(find.text('A1'), findsNothing);
      expect(find.text('A group'), findsNothing);
      expect(find.text('B1'), findsOneWidget);
      await tap(find.text('B2'));
      await store.flushSettings();
      await tap(find.text('B group'));
      await tap(find.text('B2'));
      await store.flushSettings();
      await nav('profiles');
      await tap(find.text('切换'));
      await store.flushSettings();
      expect(c.library.activeId, a.id);
      expect(c.selectedNodeId, a.profile.nodes.last.id);
      expect(c.profile.groups.single.selectedId, a.profile.nodes.last.id);
      expect(await c.ruleProviders.index.readAsString(), aIndex);
      expect(c.library.source(b.id).selectedNodeId, b.profile.nodes.last.id);
      expect(
        c.library.source(b.id).profile.groups.single.selectedId,
        b.profile.nodes.last.id,
      );
      expect(c.status.running, false);
      await expectation.writeAsString(
        jsonEncode({
          'source': a.id,
          'node': c.selectedNodeId,
          'member': c.profile.groups.single.selectedId,
          'index': aIndex,
        }),
      );
      await screenshot('android-subscriptions-switched');
      await tester.pumpWidget(const SizedBox());
    },
    timeout: const Timeout(Duration(minutes: 4)),
  );
}
