import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:floway/core/transport.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('io.flvpcore/core');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test(
    'Android passes the private data directory and verifies correlation',
    () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        final args = call.arguments as Map;
        expect(args['supportDirectory'], '/data/user/0/app/files/vp_core');
        final envelope = jsonDecode(args['request'] as String) as Map;
        return jsonEncode({
          'requestId': envelope['requestId'],
          'ok': true,
          'result': {},
        });
      });
      const host = AndroidHostTransport(
        supportDirectory: '/data/user/0/app/files/vp_core',
      );
      expect(
        (await host.request({'requestId': 'a', 'operation': 'status'}))['ok'],
        true,
      );
      messenger.setMockMethodCallHandler(
        channel,
        (_) async => '{"requestId":"old","ok":true}',
      );
      await expectLater(
        host.request({'requestId': 'b'}),
        throwsA(isA<HostTransportException>()),
      );
    },
  );

  test('Android timeout is bounded and cancellation uses a separate channel command', () async {
    final pending = Completer<String>();
    var cancellations = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'cancelPendingStart') {
        cancellations++;
        return null;
      }
      return pending.future;
    });
    const host = AndroidHostTransport(timeout: Duration(milliseconds: 15));
    await expectLater(
      host.request({'requestId': 'a', 'operation': 'start'}),
      throwsA(isA<HostTransportException>()),
    );
    expect(cancellations, 1);
    await host.cancelPendingStart();
    pending.complete('{"requestId":"a","ok":true}');
  });
}
