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

// Companion: py tools/probe_android_vpn.py --serial 127.0.0.1:5555
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('VPN permission, external TCP/UDP/DNS, revoke and reliable stop', (
    tester,
  ) async {
    final support = await getApplicationSupportDirectory();
    final parent = await Directory('${support.path}/integration')
        .create(recursive: true);
    final root = await parent.createTemp('vpn-');
    final marker = File('${support.path}/android-vpn-command.json');
    final result = File('${support.path}/android-vpn-result.json');
    var sequence = 0;
    Future<Map<String, dynamic>> command(String action) async {
      final id = '${DateTime.now().microsecondsSinceEpoch}-${sequence++}';
      final temporary = File('${marker.path}.tmp');
      await temporary.writeAsString(jsonEncode({'id': id, 'action': action}));
      await temporary.rename(marker.path);
      final deadline = DateTime.now().add(const Duration(seconds: 55));
      while (DateTime.now().isBefore(deadline)) {
        if (await result.exists()) {
          try {
            final response =
                jsonDecode(await result.readAsString()) as Map<String, dynamic>;
            if (response['id'] == id) {
              expect(response['error'], isNull, reason: '$action: $response');
              return response;
            }
          } on FormatException {
            /* The helper is writing its response. */
          }
        }
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      throw StateError('Companion did not complete $action');
    }

    final transport = AndroidHostTransport(supportDirectory: root.path);
    final bridge = CoreBridge(transport);
    final controller = ClientController(
      store: SnapshotStore(root),
      bridge: bridge,
    );
    final reservation = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    final port = reservation.port;
    await reservation.close();
    await tester.pumpWidget(
      const Directionality(
        textDirection: TextDirection.ltr,
        child: Center(child: Text('Floway VPN device acceptance')),
      ),
    );
    try {
      await controller.initialize();
      await controller.importConfiguration(
        'VPN acceptance',
        ConfigurationSourceKind.file,
        text: '''
proxies:
  - {name: VPN fixture, type: socks5, server: 10.0.2.2, port: 18082, udp: true}
rules:
  - DOMAIN,blocked-proof.invalid,REJECT
  - MATCH,PROXY
''',
      );
      await controller.save(controller.profile, port: port);
      expect(controller.error, isNull);
      expect(bridge.features.vpn, true);
      expect(bridge.features.socketProtect, true);

      Future<void> stopped() async {
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        do {
          await Future<void>.delayed(const Duration(milliseconds: 150));
          await bridge.refresh();
        } while (bridge.status.running && DateTime.now().isBefore(deadline));
        expect(bridge.status.running, false);
        await Future<void>.delayed(const Duration(milliseconds: 400));
        final fd = await command('inspect');
        expect(fd['tunFds'], 0, reason: '$fd');
        expect(fd['service'], false, reason: '$fd');
        final bind = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          port,
        );
        await bind.close();
      }

      await command('reset-permission');
      final denied = command('deny');
      await controller.connect();
      await denied;
      expect(
        controller.error,
        contains('未获得 VPN 授权'),
        reason:
            '${controller.status.state}: ${bridge.events.map((e) => "${e.operation}:${e.errorCode}").join(", ")}',
      );
      expect(controller.hostAvailable, true);
      await stopped();

      final visible = command('permission-visible');
      final pending = controller.connect();
      await visible;
      await controller.stop();
      await pending;
      await command(
        'allow',
      ); // late approval must not resurrect cancelled start
      await stopped();

      await controller.connect();
      expect(controller.error, isNull);
      expect(bridge.status.running, true);
      expect(bridge.status.tunEnabled, true);
      final activeResources = await command('inspect');
      expect(activeResources['tunFds'], greaterThan(0));
      expect(activeResources['service'], true);
      final connected = await command('connected');
      expect(connected['vpn'], true, reason: '$connected');
      for (final key in ['dnsUdp', 'dnsTcp', 'systemDns']) {
        expect(
          connected[key],
          startsWith('198.18.'),
          reason: '$key: $connected',
        );
      }
      expect(
        connected['tcp'],
        contains('FLOWAY_TCP_VIA_SOCKS'),
        reason: '$connected',
      );
      expect(connected['udp'], 'FLOWAY_UDP_VIA_SOCKS', reason: '$connected');
      expect(connected['blocked'], isNot(contains('FLOWAY_TCP_VIA_SOCKS')));
      expect(
        (connected['events'] as List).where(
          (e) => e['host'] == 'blocked-proof.invalid',
        ),
        isEmpty,
      );
      final native = await transport.request({
        'requestId': 'vpn-proof-status',
        'operation': 'status',
      });
      final diagnostics = (native['result'] as Map)['vpn'] as Map;
      expect(diagnostics['protectedSockets'], greaterThan(0));
      expect(diagnostics['protectFailures'], 0);

      await command('notification-stop');
      await stopped();
      final disconnected = await command('disconnected');
      expect(disconnected['vpn'], false);
      expect(disconnected['tcp'], contains('FLOWAY_TCP_DIRECT'));
      expect(disconnected['udp'], 'FLOWAY_UDP_DIRECT');

      await controller.connect();
      expect(controller.error, isNull);
      await command('revoke');
      await stopped();
      expect(bridge.status.runtimeError, contains('撤销'));
      await command('reset-permission');
      final allowed = command('allow');
      await controller.connect();
      await allowed;
      expect(controller.error, isNull);
      expect(bridge.status.running, true);
      await controller.stop();
      await stopped();

      // Failed bind must tear down the already established VPN as well.
      final occupied = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        port,
      );
      await controller.connect();
      expect(controller.error, isNotNull);
      expect(controller.status.running, false);
      await occupied.close();
      await stopped();

      for (var i = 0; i < 5; i++) {
        final start = controller.connect();
        await Future<void>.delayed(Duration(milliseconds: 5 + i * 15));
        await controller.stop();
        await start;
        await stopped();
        await controller.connect();
        expect(controller.error, isNull, reason: 'restart $i');
        expect(controller.status.running, true);
        await controller.stop();
        await stopped();
      }
      await command('done');
    } finally {
      await controller.stop();
      controller.dispose();
      await bridge.transport.close();
      if (await marker.exists()) await marker.delete();
      if (await result.exists()) await result.delete();
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 10)));
}
