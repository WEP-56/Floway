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
import 'package:floway/core/compiler.dart';
import 'package:floway/core/profile.dart';
import 'package:floway/core/snapshot_store.dart';
import 'package:floway/core/transport.dart';
import 'package:floway/ui/app.dart';
import 'package:floway/ui/store/action_feedback.dart';
import 'package:floway/ui/store/client_store.dart';

class TimedSnapshots extends SnapshotStore {
  TimedSnapshots(super.root);
  final stages = <String, int>{};
  Completer<void>? holdStage;
  bool failStage = false;

  Future<T> timed<T>(String name, Future<T> Function() work) async {
    final watch = Stopwatch()..start();
    try {
      return await work();
    } finally {
      stages[name] = watch.elapsedMilliseconds;
    }
  }

  @override
  Future<RuntimeSnapshot> stage(
    CompiledConfig config, {
    required Profile profile,
    required String? selectedNodeId,
    ConfigurationLibrary? library,
  }) async {
    await holdStage?.future;
    if (failStage) {
      throw const FileSystemException('feedback fixture stage failure');
    }
    return timed(
      'stage',
      () => super.stage(
        config,
        profile: profile,
        selectedNodeId: selectedNodeId,
        library: library,
      ),
    );
  }

  @override
  Future<void> beginApply(RuntimeSnapshot snapshot, int previousRevision) =>
      timed('journal', () => super.beginApply(snapshot, previousRevision));
  @override
  Future<void> commit(int revision, String hash) =>
      timed('commit', () => super.commit(revision, hash));
}

String fixture(String prefix) =>
    '''
proxies:
${List.generate(120, (i) => '  - {name: ${prefix}Node$i, type: http, server: 127.0.0.1, port: 9}').join('\n')}
rules:
${List.generate(1500, (i) => '  - DOMAIN-SUFFIX,${prefix.toLowerCase()}$i.invalid,PROXY').join('\n')}
  - MATCH,PROXY
''';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'first frame feedback, native confirmation and large source timings',
    (tester) async {
      final support = await getApplicationSupportDirectory();
      final parent = await Directory('${support.path}/integration')
          .create(recursive: true);
      final root = await parent.createTemp('feedback-');
      final snapshots = TimedSnapshots(root);
      final c = ClientController(
        store: snapshots,
        bridge: CoreBridge(AndroidHostTransport(supportDirectory: root.path)),
      );
      final ui = FlvpClientStore(c, presentFeedback: presentActionFeedback);
      Future<void> measure(
        String name,
        Future<void> Function() action,
        void Function() immediate,
      ) async {
        snapshots.stages.clear();
        final events = c.bridge.events.length;
        final clock = Stopwatch()..start();
        final frame = Completer<int>();
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => frame.complete(clock.elapsedMilliseconds),
        );
        final work = action();
        immediate();
        await tester.pump();
        final frameMs = await frame.future;
        await work;
        expect(c.error, isNull);
        debugPrint(
          'FEEDBACK_TIMING ${jsonEncode({
            'operation': name,
            'firstFrameMs': frameMs,
            'totalMs': clock.elapsedMilliseconds,
            'storageMs': snapshots.stages,
            'hostMs': [
              for (final e in c.bridge.events.skip(events)) {'op': e.operation, 'ms': e.elapsed.inMilliseconds},
            ],
          })}',
        );
      }

      try {
        await ui.initializeClient();
        await c.importConfiguration(
          'Feedback A',
          ConfigurationSourceKind.file,
          text: fixture('A'),
        );
        await c.importConfiguration(
          'Feedback B',
          ConfigurationSourceKind.file,
          text: fixture('B'),
        );
        await ui.initializeClient();
        final a = c.library.sources[0], b = c.library.sources[1];
        await tester.pumpWidget(
          FlvpApp(store: ui, shell: FlvpShellKind.mobile),
        );
        await tester.pump(const Duration(milliseconds: 300));

        // Keep native work pending so a single rendered frame must show the tap.
        snapshots.holdStage = Completer<void>();
        final start = ui.toggleRunning();
        expect(ui.runtime.label, '正在连接');
        await tester.pump();
        expect(find.text('正在连接'), findsWidgets);
        expect(find.byType(CircularProgressIndicator), findsWidgets);
        expect(c.status.running, false);
        snapshots.holdStage!.complete();
        await start;
        snapshots.holdStage = null;
        expect(c.error, isNull);
        expect(c.status.running, true);

        await tester.tap(find.byKey(const ValueKey('nav-profiles')));
        await tester.pump(const Duration(milliseconds: 350));
        snapshots.holdStage = Completer<void>();
        ui.activateSub(b.id);
        await tester.pump();
        final card = find.byKey(ValueKey(b.id));
        expect(
          find.descendant(of: card, matching: find.text('切换中…')),
          findsOneWidget,
        );
        expect(ui.activeSub.id, b.id);
        expect(ui.nodes.last.id, b.profile.nodes.last.id);
        expect(c.library.activeId, a.id);
        await tester.tap(find.byKey(const ValueKey('nav-proxies')));
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.text('BNode0'), findsOneWidget);
        expect(find.text('ANode0'), findsNothing);
        final choice = ui.selectNode(b.profile.nodes.first.id);
        await tester.pump();
        expect(find.text('HTTP · 切换中…'), findsOneWidget);
        snapshots.holdStage!.complete();
        await choice;
        await ui.flushSettings();
        snapshots.holdStage = null;
        expect(c.error, isNull);
        expect(c.library.activeId, b.id);

        // Measure the real Android host, without any artificial hold/delay.
        await tester.tap(find.byKey(const ValueKey('nav-profiles')));
        await tester.pump(const Duration(milliseconds: 350));
        for (final id in [a.id, b.id]) {
          await measure('source', () {
            ui.activateSub(id);
            return ui.flushSettings();
          }, () => expect(ui.activeSub.id, id));
        }
        await tester.tap(find.byKey(const ValueKey('nav-proxies')));
        await tester.pump(const Duration(milliseconds: 350));
        await measure(
          'node',
          () => ui.selectNode(c.profile.nodes[1].id),
          () => expect(ui.selectedNodeId, c.profile.nodes[1].id),
        );
        await tester.tap(find.byKey(const ValueKey('nav-dashboard')));
        await tester.pump(const Duration(milliseconds: 300));
        await measure('stop', ui.toggleRunning, () {
          expect(ui.runtime.label, '正在停止');
          expect(ui.runtime.powerOn, false);
        });
        await measure('start', ui.toggleRunning, () {
          expect(ui.runtime.label, '正在连接');
          expect(ui.running, false);
        });
        // A failed request rolls the preview back without claiming success.
        snapshots.failStage = true;
        ui.activateSub(a.id);
        expect(ui.activeSub.id, a.id);
        await tester.pump();
        await ui.flushSettings();
        expect(ui.activeSub.id, b.id);
        expect(ui.pendingSourceId, isNull);
        expect(c.status.running, true);
        expect(c.error, contains('feedback fixture stage failure'));
        snapshots.failStage = false;
        expect(tester.takeException(), isNull);
      } finally {
        if (snapshots.holdStage?.isCompleted == false) {
          snapshots.holdStage!.complete();
        }
        await c.stop();
        await tester.pumpWidget(const SizedBox());
        ui.dispose();
        c.dispose();
        await root.delete(recursive: true);
      }
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
