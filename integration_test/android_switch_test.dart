import 'dart:async';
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
import 'package:floway/ui/store/client_store.dart';

// Run tools/probe_android_vpn.py alongside this test. Traffic originates from
// the separate-UID probe APK; three SOCKS endpoints have distinct markers.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('connected rapid node/source switching, rollback and stop', (
    tester,
  ) async {
    final support = await getApplicationSupportDirectory();
    final root = await Directory('${support.path}/integration')
        .create(recursive: true)
        .then((p) => p.createTemp('switch-'));
    final marker = File('${support.path}/android-vpn-command.json');
    final result = File('${support.path}/android-vpn-result.json');
    var sequence = 0;
    Future<Map<String, dynamic>> command(
      String action, {
      bool quick = true,
      String? host,
    }) async {
      final id = '${DateTime.now().microsecondsSinceEpoch}-${sequence++}';
      final temp = File('${marker.path}.tmp');
      await temp.writeAsString(
        jsonEncode({'id': id, 'action': action, 'quick': quick, 'host': ?host}),
      );
      await temp.rename(marker.path);
      final deadline = DateTime.now().add(const Duration(seconds: 50));
      while (DateTime.now().isBefore(deadline)) {
        try {
          if (await result.exists()) {
            final response =
                jsonDecode(await result.readAsString()) as Map<String, dynamic>;
            if (response['id'] == id) {
              expect(response['error'], isNull, reason: '$action: $response');
              return response;
            }
          }
        } on FormatException {
          /* Writer in flight. */
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      throw StateError('Companion timed out: $action');
    }

    final transport = AndroidHostTransport(supportDirectory: root.path);
    var c = ClientController(
      store: SnapshotStore(root),
      bridge: CoreBridge(transport),
    );
    var ui = FlvpClientStore(c);
    final times = <String, List<int>>{'node': [], 'source': []};
    final slow = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final sockets = <Socket>[];
    var slowEntered = Completer<void>();
    slow.listen((socket) {
      sockets.add(socket);
      socket.listen(
        (_) {
          if (!slowEntered.isCompleted) slowEntered.complete();
        },
        onError: (_) {},
        onDone: socket.destroy,
      );
    });
    final providers = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var providerEntered = Completer<void>();
    var providerRelease = Completer<void>()..complete();
    providers.listen((request) async {
      if (!providerEntered.isCompleted) providerEntered.complete();
      await providerRelease.future;
      request.response.write('payload:\n  - +.blocked-proof.invalid\n');
      await request.response.close();
    });
    String fixture(String prefix, String route) =>
        '''
proxies:
  - {name: ${prefix}A, type: socks5, server: 10.0.2.2, port: 18082, udp: true}
  - {name: ${prefix}B, type: socks5, server: 10.0.2.2, port: 18085, udp: true}
  - {name: ${prefix}C, type: socks5, server: 10.0.2.2, port: 18087, udp: true}
  - {name: ${prefix}Slow, type: http, server: 127.0.0.1, port: ${slow.port}}
proxy-groups:
  - {name: ${prefix}Group, type: select, proxies: [${prefix}A, ${prefix}B, ${prefix}C]}
rule-providers:
  block: {type: http, behavior: domain, url: 'http://127.0.0.1:${providers.port}/rules'}
rules:
  - RULE-SET,block,REJECT
  - MATCH,$route
''';
    Future<void> outlet(String suffix, {String? cached}) async {
      final proof = await command('connected', host: cached);
      expect(proof['vpn'], true);
      expect(
        proof['tcp'],
        contains('FLOWAY_TCP_VIA_SOCKS$suffix'),
        reason: '$proof',
      );
      expect(proof['udp'], 'FLOWAY_UDP_VIA_SOCKS$suffix', reason: '$proof');
      final ending = (proof['tcp'] as String).split('\r\n\r\n').last;
      expect(ending, 'FLOWAY_TCP_VIA_SOCKS$suffix');
    }

    Future<void> stableResources() async {
      final resources = await command('inspect');
      expect(resources['tunFds'], 3, reason: '$resources');
      expect(resources['service'], true);
    }

    Future<void> stopped() async {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      await c.bridge.refresh();
      expect(c.status.running, false);
      final resources = await command('inspect');
      expect(resources['tunFds'], 0);
      expect(resources['service'], false);
    }

    Future<void> select(String id) async {
      final watch = Stopwatch()..start();
      await ui.selectNode(id);
      times['node']!.add(watch.elapsedMilliseconds);
      expect(c.error, isNull);
    }

    Future<void> source(String id) async {
      final watch = Stopwatch()..start();
      ui.activateSub(id);
      await ui.flushSettings();
      times['source']!.add(watch.elapsedMilliseconds);
      expect(c.error, isNull);
      expect(c.library.activeId, id);
    }

    await tester.pumpWidget(
      const Directionality(
        textDirection: TextDirection.ltr,
        child: Center(child: Text('Floway connected switching acceptance')),
      ),
    );
    try {
      await ui.initializeClient();
      await c.importConfiguration(
        'Source A',
        ConfigurationSourceKind.file,
        text: fixture('one', 'PROXY'),
      );
      await c.importConfiguration(
        'Source B',
        ConfigurationSourceKind.file,
        text: fixture('two', 'twoGroup'),
      );
      final a = c.library.sources[0], b = c.library.sources[1];
      await c.connect();
      expect(c.error, isNull);
      expect(c.bridge.features.liveSelection, true);
      final initialGeneration = c.status.generation;
      await outlet('');
      final dns = await command('connected', quick: false);
      final cached = dns['systemDns'] as String;

      await select(a.profile.nodes[1].id);
      await outlet('_B');
      await select(a.profile.nodes[2].id);
      await outlet('_C');
      final before = c.bridge.events
          .where((e) => e.operation == 'select')
          .length;
      await Future.wait([
        ui.selectNode(a.profile.nodes[0].id),
        ui.selectNode(a.profile.nodes[2].id),
        ui.selectNode(a.profile.nodes[0].id),
        ui.selectNode(a.profile.nodes[1].id),
      ]);
      expect(
        c.bridge.events.where((e) => e.operation == 'select').length - before,
        1,
      );
      expect(c.status.generation, initialGeneration);
      await outlet('_B');
      await stableResources();

      final held = await command('hold-udp');
      expect(held['udpBefore'], 'FLOWAY_UDP_VIA_SOCKS_B');
      await select(a.profile.nodes[2].id);
      final released = await command('release-udp');
      expect(released['localPort'], held['localPort']);
      expect(released['udpAfter'], 'FLOWAY_UDP_VIA_SOCKS_C');
      await select(a.profile.nodes[1].id);

      final heldTcp = await command('hold-tcp');
      expect(heldTcp['tcpBefore'], 'FLOWAY_TCP_VIA_SOCKS_B');
      await select(a.profile.nodes[2].id);
      final releasedTcp = await command('release-tcp');
      expect(releasedTcp['tcpClosed'], true);
      expect(releasedTcp['tcpAfter'], 'FLOWAY_TCP_VIA_SOCKS_C');
      await select(a.profile.nodes[1].id);

      // A selection cannot be used to smuggle a rules/port change into a live app.
      final invalid = await c.store.stage(
        c.compiler.compile(
          c.profile,
          mixedPort: c.mixedPort + 1,
          selectedNodeId: c.selectedNodeId,
        ),
        profile: c.profile,
        selectedNodeId: c.selectedNodeId,
        library: c.library,
      );
      final revision = c.status.appliedRevision;
      await expectLater(c.bridge.select(invalid), throwsA(isA<CoreFailure>()));
      expect(c.status.appliedRevision, revision);
      await outlet('_B');

      // Measuring a stalled node does not hold up selection or change its target.
      slowEntered = Completer<void>();
      final measurement = c.testNodeDelays(
        nodeId: a.profile.nodes.last.id,
        url: 'http://probe.invalid/measure',
      );
      await slowEntered.future.timeout(const Duration(seconds: 5));
      await select(a.profile.nodes[2].id);
      expect(c.testing, true);
      c.cancelNodeTests();
      await measurement;
      expect(c.selectedNodeId, a.profile.nodes[2].id);
      await outlet('_C');

      // Source changes restart only the core; Android's tunnel remains owned.
      slowEntered = Completer<void>();
      final sourceMeasurement = c.testNodeDelays(
        nodeId: a.profile.nodes.last.id,
        url: 'http://probe.invalid/source-measure',
      );
      await slowEntered.future.timeout(const Duration(seconds: 5));
      await source(b.id);
      await sourceMeasurement;
      expect(c.testing, false);
      expect(c.nodeDelays, isEmpty);
      expect(c.error, isNull);
      await outlet('', cached: cached);
      await stableResources();
      final group = c.profile.groups.single;
      final groupGeneration = c.status.generation;
      await ui.selectGroupMember(group.id, b.profile.nodes[1].id);
      expect(c.error, isNull);
      expect(c.status.generation, groupGeneration);
      await outlet('_B');
      await source(a.id);
      expect(c.selectedNodeId, a.profile.nodes[2].id);
      await outlet('_C');
      await source(b.id);
      expect(c.profile.groups.single.selectedId, b.profile.nodes[1].id);
      await outlet('_B');

      final beforeSources = c.bridge.events
          .where((e) => e.operation == 'apply')
          .length;
      ui.activateSub(a.id);
      ui.activateSub(b.id);
      ui.activateSub(a.id);
      await ui.flushSettings();
      expect(c.library.activeId, a.id);
      expect(
        c.bridge.events.where((e) => e.operation == 'apply').length -
            beforeSources,
        1,
      );
      await outlet('_C');

      // Resource preflight failure leaves A's rules/index and outlet active.
      final manifest = c.ruleProviders.manifest(b.id);
      final validManifest = await manifest.readAsString();
      final index = await c.ruleProviders.index.readAsString();
      await manifest.writeAsString(
        '{"providers":[{"name":"block","behavior":"domain","file":"missing-test-rule.txt"}]}',
      );
      await c.activateConfiguration(b.id);
      expect(c.error, isNotNull);
      expect(c.library.activeId, a.id);
      expect(await c.ruleProviders.index.readAsString(), index);
      await manifest.writeAsString(validManifest);
      await outlet('_C');

      // Failure after tearing down A must rebuild its latest live selection.
      final occupied = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      await c.save(c.profile, port: occupied.port);
      expect(c.error, contains('已恢复上一配置'));
      await occupied.close();
      expect(c.selectedNodeId, a.profile.nodes[2].id);
      await outlet('_C', cached: cached);
      await stableResources();

      // Reattaching the Dart controller reads the committed source/selection.
      ui.dispose();
      c.dispose();
      c = ClientController(
        store: SnapshotStore(root),
        bridge: CoreBridge(transport),
      );
      ui = FlvpClientStore(c);
      await ui.initializeClient();
      expect(c.error, isNull);
      expect(c.status.running, true);
      expect(c.library.activeId, a.id);
      expect(c.selectedNodeId, a.profile.nodes[2].id);

      // A stalled source resource fetch is cancellable; stop must not wait for it.
      await manifest.delete();
      providerEntered = Completer<void>();
      providerRelease = Completer<void>();
      ui.activateSub(b.id);
      await providerEntered.future.timeout(const Duration(seconds: 5));
      final stopWatch = Stopwatch()..start();
      await ui.toggleRunning();
      await ui.flushSettings();
      expect(stopWatch.elapsed, lessThan(const Duration(seconds: 3)));
      expect(c.library.activeId, a.id);
      await stopped();
      providerRelease.complete();

      await c.connect();
      expect(c.error, isNull);
      await command('notification-stop');
      // Native state may still say running in Dart; apply must never create a
      // fresh VPN after the service was stopped outside Flutter.
      await c.activateConfiguration(b.id);
      await stopped();
      await c.connect();
      expect(c.error, isNull);
      await c.stop();
      await stopped();
      debugPrint('SWITCH_TIMINGS_MS ${jsonEncode(times)}');
      await command('done');
    } finally {
      if (!providerRelease.isCompleted) providerRelease.complete();
      await c.stop();
      ui.dispose();
      c.dispose();
      for (final socket in sockets) {
        socket.destroy();
      }
      await slow.close();
      await providers.close(force: true);
      if (await marker.exists()) await marker.delete();
      if (await result.exists()) await result.delete();
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 10)));
}
