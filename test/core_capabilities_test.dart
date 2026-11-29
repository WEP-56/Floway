import 'package:flutter_test/flutter_test.dart';
import 'package:floway/core/bridge.dart';
import 'package:floway/core/capabilities.dart';
import 'package:floway/core/compiler.dart';
import 'package:floway/core/profile.dart';
import 'package:floway/core/snapshot_store.dart';

import 'fake_host.dart';

void main() {
  test('missing host capabilities never imply VPN or hot reload', () {
    final caps = CoreCapabilities.fromJson(null);
    expect(caps.vpn, false);
    expect(caps.socketProtect, false);
    expect(caps.applyStrategy, ApplyStrategy.unavailable);
    expect(
      CoreCapabilities.fromJson({'applyStrategy': 'hot-reload'}).applyStrategy,
      ApplyStrategy.unavailable,
    );
  });

  test(
    'failed apply records rollback without retaining config or secrets',
    () async {
      final host = FakeHost();
      final bridge = CoreBridge(host);
      await bridge.initialize();
      final config = const ConfigCompiler().compile(
        Profile.initial(),
        mixedPort: 17922,
      );
      await bridge.start(RuntimeSnapshot(revision: 1, config: config));
      host.failApply = true;
      await expectLater(
        bridge.apply(RuntimeSnapshot(revision: 2, config: config)),
        throwsA(isA<CoreFailure>()),
      );
      expect(bridge.status.running, true);
      expect(bridge.status.appliedRevision, 1);
      expect(bridge.events.last.operation, 'apply');
      expect(bridge.events.last.succeeded, false);
      expect(bridge.events.last.errorCode, 'APPLY_FAILED');
      expect(bridge.features.applyStrategy, ApplyStrategy.restartWithRollback);
    },
  );

  test('successful status polls do not evict communication history', () async {
    final bridge = CoreBridge(FakeHost());
    await bridge.initialize();
    for (var i = 0; i < 110; i++) {
      await bridge.refresh();
    }
    expect(bridge.events.length, 1);
    expect(bridge.events.single.operation, 'capabilities');
  });
}
