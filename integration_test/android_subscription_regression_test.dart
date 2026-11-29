import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:floway/core/bridge.dart';
import 'package:floway/core/configuration_library.dart';
import 'package:floway/core/controller.dart';
import 'package:floway/core/snapshot_store.dart';
import 'package:floway/core/transport.dart';
import 'package:floway/ui/app.dart';
import 'package:floway/ui/nav.dart';
import 'package:floway/ui/pages/import_sub_modal.dart';
import 'package:floway/ui/store/client_store.dart';
import 'package:floway/ui/widgets/controls.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('Unicode subscription rules and stable ordering on Android', (
    tester,
  ) async {
    final support = await getApplicationSupportDirectory();
    final parent = await Directory('${support.path}/integration')
        .create(recursive: true);
    final root = await parent.createTemp('subscription-regression-');
    ClientController makeController() => ClientController(
      store: SnapshotStore(root),
      bridge: CoreBridge(AndroidHostTransport(supportDirectory: root.path)),
    );
    var c = makeController();
    var store = FlvpClientStore(c);
    final source = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    source.listen((request) async {
      request.response.write('''
proxies:
  - {name: A1, type: vless, server: 127.0.0.1, port: 1, uuid: 11111111-1111-1111-1111-111111111111, flow: null}
  - {name: A2, type: http, server: 127.0.0.1, port: 1}
proxy-groups:
  - {name: Select, type: select, proxies: [A1, A2]}
rules:
  - DOMAIN-SUFFIX,例子.测试,REJECT
  - MATCH,Select
''');
      await request.response.close();
    });
    addTearDown(() async {
      await c.close();
      store.dispose();
      c.dispose();
      await source.close(force: true);
      if (await root.exists()) await root.delete(recursive: true);
    });
    await store.initializeClient();
    await tester.pumpWidget(
      FlvpApp(
        store: store,
        shell: FlvpShellKind.mobile,
        initialPage: FlvpPageKey.profiles,
      ),
    );
    await tester.pump(const Duration(milliseconds: 600));
    Future<void> waitFor(bool Function() ready) async {
      final deadline = DateTime.now().add(const Duration(seconds: 150));
      while (!ready() && DateTime.now().isBefore(deadline)) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(ready(), true);
      expect(tester.takeException(), null);
    }

    Future<void> tap(Finder finder) async {
      await tester.ensureVisible(finder);
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(finder);
      await tester.pump(const Duration(milliseconds: 400));
    }

    Finder field(String name) => find.descendant(
      of: find.byWidgetPredicate((w) => w is FlvpField && w.label == name),
      matching: find.byType(TextField),
    );
    await tap(find.text('添加配置'));
    await tester.enterText(field('名称'), 'A');
    await tester.enterText(
      field('订阅链接'),
      'http://127.0.0.1:${source.port}/sub',
    );
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump(const Duration(milliseconds: 300));
    await tap(find.text('导入'));
    await waitFor(() => find.byType(FlvpImportSubModal).evaluate().isEmpty);
    expect(c.profile.nodes.length, 2);
    expect(c.profile.nodes.first.options.flow, null);
    expect(c.profile.rules.single.value, 'xn--fsqu00a.xn--0zwm56d');
    expect(c.library.active!.original, contains('例子.测试'));
    final a = c.library.activeId!;
    await c.importConfiguration(
      'B',
      ConfigurationSourceKind.file,
      text: 'http://127.0.0.1:1#B',
    );
    final b = c.library.sources.last.id;
    await c.importConfiguration(
      'C',
      ConfigurationSourceKind.file,
      text: 'http://127.0.0.1:1#C',
    );
    final last = c.library.sources.last.id;
    await store.initializeClient();
    await tester.pump(const Duration(milliseconds: 300));
    final order = [a, b, last];
    Future<void> checkOrder() async {
      await tester.pump(const Duration(milliseconds: 300));
      expect(store.subs.map((sub) => sub.id), order);
      final cards = [for (final id in order) find.byKey(ValueKey(id))];
      expect(
        tester.getTopLeft(cards[0]).dy,
        lessThan(tester.getTopLeft(cards[1]).dy),
      );
      expect(
        tester.getTopLeft(cards[1]).dy,
        lessThan(tester.getTopLeft(cards[2]).dy),
      );
    }

    for (final id in [b, a, last, a]) {
      await tap(
        find.descendant(
          of: find.byKey(ValueKey(id)),
          matching: find.text('切换'),
        ),
      );
      await store.flushSettings();
      expect(c.library.activeId, id);
      await checkOrder();
    }
    await store.selectNode(c.profile.nodes.last.id);
    await store.selectGroupMember(
      c.profile.groups.single.id,
      c.profile.nodes.last.id,
    );
    await store.refreshSub(a);
    await checkOrder();
    final selection = c.selectedNodeId;
    await tester.pumpWidget(const SizedBox());
    store.dispose();
    c.dispose();
    c = makeController();
    store = FlvpClientStore(c);
    await store.initializeClient();
    expect(c.library.sources.map((source) => source.id), order);
    expect(c.selectedNodeId, selection);
    expect(c.profile.groups.single.selectedId, selection);

    // Prove the imported Unicode suffix still blocks its ASCII wire form.
    final portReservation = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final port = portReservation.port;
    await portReservation.close();
    await c.save(c.profile, port: port);
    await c.connect();
    expect(c.error, null);
    final socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
    socket.write(
      'GET http://www.xn--fsqu00a.xn--0zwm56d/check HTTP/1.1\r\nHost: www.xn--fsqu00a.xn--0zwm56d\r\nConnection: close\r\n\r\n',
    );
    try {
      expect(
        await utf8.decoder
            .bind(socket)
            .join()
            .timeout(const Duration(seconds: 5)),
        startsWith('HTTP/1.1 403'),
      );
    } finally {
      socket.destroy();
    }
    await c.stop();

    // Optional real sample comes only from an in-memory loopback relay. Never
    // embed a private subscription URL or credentials in the test APK/log.
    const relay = String.fromEnvironment('FLOWAY_SUBSCRIPTION_PROBE_URL');
    if (relay.isNotEmpty) {
      final uri = Uri.parse(relay);
      expect(uri.scheme, 'http');
      expect(uri.host, '127.0.0.1');
      // Reuse public GEO caches when available; do not touch real source data.
      for (final name in ['geoip.dat', 'geosite.dat']) {
        final cached = File('${support.path}/vp_core/geo/$name');
        if (await cached.exists()) {
          await Directory('${root.path}/geo').create(recursive: true);
          await cached.copy('${root.path}/geo/$name');
        }
      }
      final ok = await store.importRemoteConfiguration('Private sample', relay);
      expect(
        ok,
        true,
        reason: 'Real sample must import through the Android controller',
      );
      final sample = c.library.sources.last;
      expect(sample.profile.nodes, isNotEmpty);
      expect(
        sample.profile.rules.any((rule) => rule.value.contains('xn--')),
        true,
      );
      expect(c.library.activeId, a);
      expect(c.library.sources.take(3).map((source) => source.id), order);
      // Counts only: no URLs, endpoint names, rule values or credentials.
      // ignore: avoid_print
      print(
        'PRIVATE_SAMPLE_IMPORT_OK nodes=${sample.profile.nodes.length} rules=${sample.profile.rules.length} warnings=${sample.warnings.length}',
      );
    }
  }, timeout: const Timeout(Duration(minutes: 5)));
}
