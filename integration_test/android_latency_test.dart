import 'dart:async';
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
import 'package:floway/ui/store/client_store.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'Android disconnected single/batch delay, navigation, cancellation and connection stop',
    (tester) async {
      final support = await getApplicationSupportDirectory();
      final root = await Directory('${support.path}/integration')
          .create(recursive: true)
          .then((d) => d.createTemp('latency-'));
      var requests = 0;
      final good = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final goodSockets = <Socket>[];
      good.listen((socket) {
        goodSockets.add(socket);
        var buffer = '', connected = false, replied = false;
        socket.listen(
          (bytes) async {
            buffer += utf8.decode(bytes);
            if (!connected && buffer.contains('\r\n\r\n')) {
              expectSync(buffer, startsWith('CONNECT '));
              buffer = buffer.substring(buffer.indexOf('\r\n\r\n') + 4);
              connected = true;
              socket.write('HTTP/1.1 200 Connection Established\r\n\r\n');
            }
            if (connected && !replied && buffer.contains('\r\n\r\n')) {
              replied = true;
              expectSync(buffer, startsWith('GET /measure '));
              requests++;
              await Future<void>.delayed(const Duration(milliseconds: 40));
              socket.write(
                'HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n',
              );
              await socket.close();
            }
          },
          onError: (_) => socket.destroy(),
          onDone: socket.destroy,
        );
      });
      var slowEntered = Completer<void>();
      final slowSockets = <Socket>[];
      final slow = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      var liveSlowSockets = 0;
      slow.listen((socket) {
        slowSockets.add(socket);
        liveSlowSockets++;
        socket.listen(
          (_) {
            if (!slowEntered.isCompleted) slowEntered.complete();
          },
          onDone: () {
            liveSlowSockets--;
            socket.destroy();
          },
        );
      });
      final missing = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final failPort = missing.port;
      await missing.close();
      final occupied = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final c = ClientController(
        store: SnapshotStore(root),
        bridge: CoreBridge(AndroidHostTransport(supportDirectory: root.path)),
        delayTestUrl: 'http://127.0.0.1:${good.port}/measure',
      );
      final store = FlvpClientStore(c);
      addTearDown(() async {
        await c.close();
        store.dispose();
        c.dispose();
        await good.close();
        await slow.close();
        await occupied.close();
        for (final socket in slowSockets) {
          socket.destroy();
        }
        for (final socket in goodSockets) {
          socket.destroy();
        }
        if (await root.exists()) await root.delete(recursive: true);
      });
      await store.initializeClient();
      expect(c.bridge.features.independentDelayTest, true);
      await c.save(c.profile, port: occupied.port);
      await c.importConfiguration(
        'Latency A',
        ConfigurationSourceKind.file,
        text: jsonEncode({
          'proxies': [
            {
              'name': 'Good',
              'type': 'http',
              'server': '127.0.0.1',
              'port': good.port,
            },
            {
              'name': 'Failed',
              'type': 'http',
              'server': '127.0.0.1',
              'port': failPort,
            },
            {
              'name': 'Slow',
              'type': 'http',
              'server': '127.0.0.1',
              'port': slow.port,
            },
          ],
        }),
      );
      await store.initializeClient();
      final a = c.library.active!;
      final selected = c.selectedNodeId;
      final goodNode = c.profile.nodes.first;
      await tester.pumpWidget(
        FlvpApp(
          store: store,
          shell: FlvpShellKind.mobile,
          initialPage: FlvpPageKey.proxies,
        ),
      );
      await tester.pump(const Duration(milliseconds: 600));
      Future<void> waitFor(bool Function() ready) async {
        final deadline = DateTime.now().add(const Duration(seconds: 15));
        while (!ready() && DateTime.now().isBefore(deadline)) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(ready(), true);
        expect(tester.takeException(), null);
      }

      Future<void> tap(Finder finder) async {
        await tester.ensureVisible(finder);
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(finder);
        await tester.pump(const Duration(milliseconds: 100));
      }

      Finder nodeTest(String label) => find.byWidgetPredicate(
        (w) => w is Semantics && w.properties.label == label,
      );
      await tap(nodeTest('测试延迟 Good'));
      await waitFor(() => !store.testing);
      expect(c.error, null);
      expect(c.nodeDelays[goodNode.id], greaterThanOrEqualTo(0));
      expect(requests, 1);
      expect(c.nodeDelays.length, 1);
      expect(store.running, false);
      expect(c.selectedNodeId, selected);
      expect(await c.store.hasPending(), false);
      expect(await Directory('${root.path}/runtime').list().isEmpty, true);
      await tap(find.byKey(const ValueKey('nav-dashboard')));
      await tap(find.byKey(const ValueKey('nav-proxies')));
      expect(c.nodeDelays[goodNode.id], greaterThanOrEqualTo(0));

      await tap(find.byTooltip('测试延迟'));
      await waitFor(() => slowEntered.isCompleted && c.nodeDelays.length == 2);
      expect(store.testing, true);
      expect(c.nodeDelays[c.profile.nodes[1].id], -1);
      expect(find.text('失败'), findsOneWidget);
      expect(find.text('测试中'), findsOneWidget);
      expect(c.selectedNodeId, selected);
      await binding.convertFlutterSurfaceToImage();
      await tester.pump();
      await File('${support.path}/android-latency.png')
          .writeAsBytes(await binding.takeScreenshot('android-latency'));
      await tap(find.byTooltip('停止测速').first);
      await waitFor(() => !store.testing && liveSlowSockets == 0);
      expect(c.nodeDelays.containsKey(c.profile.nodes.last.id), false);
      expect(store.running, false);

      // The next batch is allowed to finish, including the real timeout result.
      slowEntered = Completer<void>();
      await tap(find.byTooltip('测试延迟'));
      await waitFor(() => !store.testing);
      expect(c.nodeDelays.length, 3);
      expect(c.nodeDelays[c.profile.nodes.last.id], -1);
      expect(c.selectedNodeId, selected);

      await c.importConfiguration(
        'Latency B',
        ConfigurationSourceKind.file,
        text: 'http://127.0.0.1:${good.port}#B',
      );
      final b = c.library.sources.last;
      slowEntered = Completer<void>();
      store.testNodes();
      await waitFor(() => slowEntered.isCompleted);
      store.activateSub(b.id);
      await store.flushSettings();
      await waitFor(() => !store.testing && liveSlowSockets == 0);
      expect(c.library.activeId, b.id);
      expect(c.nodeDelays, isEmpty);
      expect(store.selectedNodeId, b.selectedNodeId);

      // Connected measurement also leaves the active listener/selection intact;
      // stopping the user connection must not wait for a slow HTTP response.
      await occupied.close();
      await c.activateConfiguration(a.id);
      await store.initializeClient();
      await store.toggleRunning();
      expect(store.running, true);
      final generation = c.status.generation;
      slowEntered = Completer<void>();
      store.testNodes();
      await waitFor(() => slowEntered.isCompleted);
      expect(c.status.generation, generation);
      expect(c.selectedNodeId, selected);
      final stopping = Stopwatch()..start();
      await store.toggleRunning();
      expect(stopping.elapsed, lessThan(const Duration(seconds: 2)));
      expect(store.running, false);
      await waitFor(() => !store.testing && liveSlowSockets == 0);
      final released = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        c.mixedPort,
      );
      await released.close();
      await tester.pumpWidget(const SizedBox());
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
