import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:floway/ui/app.dart';
import 'package:floway/ui/nav.dart';
import 'package:floway/ui/store/design_store.dart';

void main() {
  final capture = Platform.environment['FLOWAY_CAPTURE_UI'] == '1';
  for (final (shell, size) in [
    (FlvpShellKind.desktop, const Size(1280, 800)),
    (FlvpShellKind.mobile, const Size(360, 800)),
  ]) {
    for (final page in FlvpPageKey.values) {
      testWidgets('$shell ${page.name} renders at $size', (tester) async {
        final previous = FlutterError.onError;
        FlutterError.onError = (details) {
          FlutterError.dumpErrorToConsole(details, forceReport: true);
          previous?.call(details);
        };
        addTearDown(() => FlutterError.onError = previous);
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        if (capture) {
          await tester.runAsync(() async {
            final file = File('C:/Windows/Fonts/msyh.ttc');
            if (await file.exists()) {
              final loader = FontLoader('Segoe UI Variable Text');
              loader.addFont(
                Future.value(ByteData.sublistView(await file.readAsBytes())),
              );
              await loader.load();
            }
          });
        }
        final store = FlvpDesignStore(simulate: false);
        final key = GlobalKey();
        await tester.pumpWidget(
          RepaintBoundary(
            key: key,
            child: FlvpApp(
              store: store,
              shell: shell,
              preview: true,
              initialPage: page,
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 700));
        if (capture) {
          await tester.runAsync(() async {
            final boundary =
                key.currentContext!.findRenderObject()!
                    as RenderRepaintBoundary;
            final image = await boundary.toImage();
            final bytes = await image.toByteData(
              format: ui.ImageByteFormat.png,
            );
            final dir = await Directory('.artifacts/ui')
                .create(recursive: true);
            await File('${dir.path}/${shell.name}-${page.name}.png')
                .writeAsBytes(bytes!.buffer.asUint8List());
            image.dispose();
          });
        }
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
        store.dispose();
      });
    }
  }
}
