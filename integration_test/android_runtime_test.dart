import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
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
import 'package:floway/ui/store/client_store.dart';

Future<String> _request(int port, String authority) async {
  final socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
  socket.write(
    'GET http://$authority/check HTTP/1.1\r\nHost: $authority\r\nConnection: close\r\n\r\n',
  );
  try {
    return await utf8.decoder
        .bind(socket)
        .join()
        .timeout(const Duration(seconds: 6));
  } finally {
    socket.destroy();
  }
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('Android JNI, resources, forwarding, rollback and reattachment', (
    tester,
  ) async {
    final support = await getApplicationSupportDirectory();
    final parent = await Directory('${support.path}/integration')
        .create(recursive: true);
    final root = await parent.createTemp('runtime-');
    final reservation = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final port = reservation.port;
    await reservation.close();
    ClientController makeController() => ClientController(
      store: SnapshotStore(root),
      bridge: CoreBridge(AndroidHostTransport(supportDirectory: root.path)),
    );
    var c = makeController();
    var store = FlvpClientStore(c);
    final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    origin.listen((request) async {
      request.response.write('FLOWAY_ANDROID_DIRECT_OK');
      await request.response.close();
    });
    var invalid = false;
    final subscription = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    subscription.listen((request) async {
      if (request.uri.path == '/rules') {
        request.response.write('payload:\n  - +.blocked.invalid\n');
      } else {
        request.response.headers.set(
          'subscription-userinfo',
          'upload=1000000000;download=2000000000;total=10000000000',
        );
        request.response.write(
          jsonEncode({
            'proxies': [
              {
                'name': 'Local fixture',
                'type': 'http',
                'server': '127.0.0.1',
                'port': origin.port,
              },
            ],
            'rule-providers': {
              'ads': {
                'type': 'http',
                'behavior': 'domain',
                'url': 'http://127.0.0.1:${subscription.port}/rules',
              },
            },
            'rules': ['RULE-SET,ads,REJECT', 'MATCH,DIRECT'],
            'tun': {'enable': true, 'auto-route': true},
            if (invalid) 'proxies': [],
          }),
        );
      }
      await request.response.close();
    });
    addTearDown(() async {
      await c.close();
      store.dispose();
      c.dispose();
      await origin.close(force: true);
      await subscription.close(force: true);
      if (await root.exists()) await root.delete(recursive: true);
    });
    await store.initializeClient();
    expect(c.error, isNull);
    expect(c.bridge.features.coreVersion, '1.7.10');
    expect(c.bridge.features.vpn, false);
    await c.save(c.profile, port: port);
    await c.importConfiguration(
      'Android test subscription',
      ConfigurationSourceKind.remote,
      url: 'http://127.0.0.1:${subscription.port}/sub',
    );
    expect(c.error, isNull);
    final sourceId = c.library.activeId!;
    expect(c.profile.tun.enabled, true);
    expect(c.tunEnabled, false);
    expect(c.lastImportWarnings.join(), contains('Android VPN'));
    await store.initializeClient();
    await tester.pumpWidget(FlvpApp(store: store));
    await store.toggleRunning();
    expect(c.error, isNull);
    expect(store.running, true);
    expect(
      await _request(port, '127.0.0.1:${origin.port}'),
      contains('FLOWAY_ANDROID_DIRECT_OK'),
    );
    expect(
      await _request(port, 'blocked.invalid:80'),
      startsWith('HTTP/1.1 403'),
    );
    expect(store.subs.single.used, 3);
    expect(store.subs.single.total, 10);
    final delays = await c.bridge.probe([
      'DIRECT',
    ], url: 'http://127.0.0.1:${origin.port}/check');
    expect(delays['DIRECT'], greaterThanOrEqualTo(0));
    final occupied = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    await c.save(c.profile, port: occupied.port);
    expect(c.error, contains('已恢复上一配置'));
    expect(c.status.mixedPort, port);
    await occupied.close();
    invalid = true;
    final revision = c.status.appliedRevision;
    await c.refreshConfiguration(sourceId);
    expect(c.error, isNotNull);
    expect(c.status.appliedRevision, revision);
    expect(
      await _request(port, '127.0.0.1:${origin.port}'),
      contains('FLOWAY_ANDROID_DIRECT_OK'),
    );
    final generation = c.status.generation;
    await tester.pumpWidget(const SizedBox());
    store.dispose();
    c.dispose();
    c = makeController();
    store = FlvpClientStore(c);
    await store.initializeClient();
    expect(c.error, isNull);
    expect(c.status.generation, generation);
    expect(store.running, true);
    await store.toggleRunning();
    expect(store.running, false);
    await store.toggleRunning();
    expect(store.running, true);
    expect(
      await _request(port, 'blocked.invalid:80'),
      startsWith('HTTP/1.1 403'),
    );
    await tester.pumpWidget(
      FlvpApp(store: store, initialPage: FlvpPageKey.info),
    );
    await tester.pump(const Duration(milliseconds: 700));
    await binding.convertFlutterSurfaceToImage();
    await tester.pump();
    final screenshot = await binding.takeScreenshot('android-runtime');
    await File('${support.path}/android-runtime.png').writeAsBytes(screenshot);
    if (const bool.fromEnvironment('FLOWAY_BACKGROUND_PROBE')) {
      final ready = File('${support.path}/android-background-ready.json');
      final done = File('${support.path}/android-background-done');
      if (await done.exists()) await done.delete();
      await ready.writeAsString(
        jsonEncode({'port': port, 'originPort': origin.port}),
        flush: true,
      );
      final deadline = DateTime.now().add(const Duration(seconds: 45));
      while (!await done.exists() && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      await ready.delete();
      expect(
        await done.exists(),
        true,
        reason: 'External background probe did not complete',
      );
      if (await done.exists()) await done.delete();
      await c.refresh();
      expect(c.status.running, true);
    }
    await tester.pumpWidget(const SizedBox());
    await store.close();
    expect(c.status.running, false);
    final released = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      port,
    );
    await released.close();
  }, timeout: const Timeout(Duration(minutes: 3)));
}
