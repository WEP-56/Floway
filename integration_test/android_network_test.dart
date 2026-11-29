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

// Companion physically disables/enables emulator Wi-Fi. It restores its prior
// setting on exit. This cannot certify a real Wi-Fi/cellular handover.
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  // Flutter's host-side VM connection is itself carried by emulated Wi-Fi.
  // Build this test as an APK and launch it directly; retain a device verdict.
  binding.allTestsPassed.future.then((passed) async {
    final support = await getApplicationSupportDirectory();
    await File('${support.path}/android-network-verdict.json').writeAsString(
      jsonEncode({
        'passed': passed,
        'failures': binding.failureMethodsDetails
            .map((f) => f.toString())
            .toList(),
      }),
      flush: true,
    );
  });
  testWidgets('physical network loss, recovery and stop intent', (
    tester,
  ) async {
    final support = await getApplicationSupportDirectory();
    final root = await Directory('${support.path}/integration')
        .create(recursive: true)
        .then((p) => p.createTemp('network-'));
    final marker = File('${support.path}/android-vpn-command.json');
    final result = File('${support.path}/android-vpn-result.json');
    final transport = AndroidHostTransport(supportDirectory: root.path);
    final c = ClientController(
      store: SnapshotStore(root),
      bridge: CoreBridge(transport),
    );
    final ui = FlvpClientStore(c);
    final dns = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    var dnsQueries = 0;
    dns.listen((event) {
      if (event != RawSocketEvent.read) return;
      final request = dns.receive();
      if (request == null) return;
      final q = request.data;
      var end = 12;
      while (q[end] != 0) {
        end += q[end] + 1;
      }
      end += 5;
      dnsQueries++;
      dns.send(
        [
          q[0],
          q[1],
          0x81,
          0x80,
          0,
          1,
          0,
          1,
          0,
          0,
          0,
          0,
          ...q.sublist(12, end),
          0xc0,
          0x0c,
          0,
          1,
          0,
          1,
          0,
          0,
          0,
          120,
          0,
          4,
          10,
          0,
          2,
          2,
        ],
        request.address,
        request.port,
      );
    });
    Future<Map<String, dynamic>> command(String action) async {
      final id = DateTime.now().microsecondsSinceEpoch.toString();
      final temp = File('${marker.path}.tmp');
      await temp.writeAsString(
        jsonEncode({'id': id, 'action': action, 'quick': true}),
      );
      await temp.rename(marker.path);
      for (var i = 0; i < 450; i++) {
        try {
          final value =
              jsonDecode(await result.readAsString()) as Map<String, dynamic>;
          if (value['id'] == id) {
            expect(value['error'], isNull, reason: '$value');
            return value;
          }
        } on FileSystemException {
          /* companion pending */
        } on FormatException {
          /* writing */
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      throw StateError('Companion timeout $action');
    }

    Future<void> waitFor(bool Function(CoreStatus) condition) async {
      for (var i = 0; i < 100; i++) {
        await c.refresh();
        if (condition(c.status)) return;
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
      throw StateError(
        'Network condition timeout: ${c.status.state} ${c.status.networkRecovery} ${c.error}',
      );
    }

    Future<void> outlet(String suffix) async {
      final proof = await command('connected');
      expect(proof['vpn'], true);
      expect(proof['tcp'], endsWith('FLOWAY_TCP_VIA_SOCKS$suffix'));
      expect(proof['udp'], 'FLOWAY_UDP_VIA_SOCKS$suffix');
    }

    await tester.pumpWidget(
      const Directionality(
        textDirection: TextDirection.ltr,
        child: Center(child: Text('Floway network recovery acceptance')),
      ),
    );
    try {
      await ui.initializeClient();
      await c.importConfiguration(
        'Network fixture',
        ConfigurationSourceKind.file,
        text:
            '''
dns:
  enable: true
  nameserver: ['127.0.0.1:${dns.port}']
  default-nameserver: ['127.0.0.1:${dns.port}']
proxies:
  - {name: A, type: socks5, server: node-network.invalid, port: 18082, udp: true}
  - {name: B, type: socks5, server: node-network.invalid, port: 18085, udp: true}
rules: ['MATCH,PROXY']
''',
      );
      await ui.toggleRunning();
      expect(c.error, isNull);
      expect(c.bridge.features.networkChange, true);
      await outlet('');
      final initialDns = dnsQueries;
      expect(initialDns, greaterThan(0));
      final generation = c.status.generation;
      final oldHandle = c.status.networkHandle;
      final stale = await transport.request({
        'requestId': 'old-network-event',
        'operation': 'recoverNetwork',
        'arguments': {'networkRevision': c.status.networkRevision - 1},
      });
      expect((stale['error'] as Map)['code'], 'RECOVERY_SUPERSEDED');
      expect((stale['status'] as Map)['generation'], generation);
      await command('hold-udp');
      await command('network-cycle');
      await waitFor((s) => s.networkRecovery == 'waiting');
      expect(ui.runtime.label, '等待网络恢复');
      expect(ui.runtime.powerOn, true);
      expect(c.status.networkHandle, 0);
      // Latest node intent survives recovery. It requires no new outbound IO.
      await ui.selectNode(c.profile.nodes.last.id);
      expect(c.error, isNull);
      final selected = c.selectedNodeId;
      final applied = c.status.appliedRevision;
      await waitFor(
        (s) => s.networkRecovery == 'ready' && s.generation > generation,
      );
      expect(c.status.networkHandle, isNot(oldHandle));
      expect(c.selectedNodeId, selected);
      expect(c.status.appliedRevision, applied);
      final held = await command('release-udp');
      expect(held['udpAfter'], 'FLOWAY_UDP_VIA_SOCKS_B');
      await outlet('_B');
      expect(
        dnsQueries,
        greaterThan(initialDns),
        reason: 'Node DNS must be looked up again after network change',
      );
      expect((await command('inspect'))['tunFds'], 3);
      final raw = await transport.request({
        'requestId': 'network-diagnostics',
        'operation': 'status',
      });
      final vpn = (raw['result'] as Map)['vpn'] as Map;
      expect(vpn['bindFailures'], 0);
      expect(vpn['boundSockets'], greaterThan(0));
      // Stop while offline; the returning network must not start any service.
      await command('network-cycle');
      await waitFor((s) => s.networkRecovery == 'waiting');
      await ui.toggleRunning();
      expect(c.status.running, false);
      // The physical network returns automatically even while ADB is offline.
      await Future<void>.delayed(const Duration(seconds: 12));
      await c.refresh();
      expect(c.status.running, false);
      final stopped = await command('inspect');
      expect(stopped['service'], false);
      expect(stopped['tunFds'], 0);
      await ui.toggleRunning();
      expect(c.error, isNull);
      await outlet('_B');
      // Notification stop also removes the monitor after a successful recovery.
      await command('notification-stop');
      await command('network-cycle');
      await Future<void>.delayed(const Duration(seconds: 14));
      await c.refresh();
      expect(c.status.running, false);
      expect((await command('inspect'))['tunFds'], 0);
      final proof = {
        'dnsQueries': dnsQueries,
        'binding': vpn,
        'oldHandle': oldHandle,
      };
      await File('${support.path}/android-network-proof.json')
          .writeAsString(jsonEncode(proof), flush: true);
      debugPrint('NETWORK_RECOVERY_PROOF ${jsonEncode(proof)}');
      await command('done');
    } finally {
      await c.stop();
      ui.dispose();
      c.dispose();
      dns.close();
      if (await marker.exists()) await marker.delete();
      if (await result.exists()) await result.delete();
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 6)));
}
