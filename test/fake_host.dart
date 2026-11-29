import 'dart:async';
import 'dart:convert';

import 'package:floway/core/transport.dart';

class FakeHost implements HostTransport {
  Map<String, dynamic> status = {
    'state': 'stopped',
    'generation': 0,
    'appliedRevision': 0,
    'configHash': null,
    'mixedPort': null,
    'upload': 0,
    'download': 0,
    'connections': 0,
    'selected': null,
  };
  bool failApply = false;
  bool failSelect = false;
  bool supportsLiveSelection = true;
  Completer<void>? selectGate, selectEntered;
  bool supportsSystemProxy = false;
  bool failSystemProxy = false;
  Completer<void>? startGate;
  Completer<void>? startEntered;
  Completer<void>? stopGate, stopEntered;
  Completer<void>? applyGate;
  Completer<void>? applyEntered;
  Completer<void>? probeGate;
  Completer<void>? probeEntered;
  String? probeId;
  List<String> probeNames = [];
  bool probeCancelled = false;
  final List<String> operations = [];

  @override
  Future<Map<String, dynamic>> request(Map<String, Object?> envelope) async {
    final op = envelope['operation'] as String;
    operations.add(op);
    if (op == 'capabilities') {
      return {
        'ok': true,
        'result': {
          'protocolVersion': 1,
          'contractVersion': 5,
          'coreVersion': '1.7.10',
          'hostVersion': 'test',
          'ordinaryProxy': true,
          'applyStrategy': 'restart-with-rollback',
          'delayTest': true,
          'independentDelayTest': true,
          'liveSelection': supportsLiveSelection,
          'systemProxy': supportsSystemProxy,
        },
      };
    }
    if (op == 'start') {
      if (startEntered?.isCompleted == false) startEntered!.complete();
      await startGate?.future;
    }
    if (op == 'stop') {
      stopEntered?.complete();
      await stopGate?.future;
      stopGate = null;
      stopEntered = null;
    }
    if (op == 'startProbe') {
      probeId = envelope['requestId'] as String;
      probeNames = List<String>.from(
        (envelope['arguments'] as Map)['names'] as List,
      );
      probeCancelled = false;
      probeEntered?.complete();
      return {
        'ok': true,
        'result': {'id': probeId},
      };
    }
    if (op == 'pollProbe' || op == 'cancelProbe') {
      if (op == 'cancelProbe') probeCancelled = true;
      final done =
          probeCancelled || probeGate == null || probeGate!.isCompleted;
      return {
        'ok': true,
        'result': {
          'id': probeId,
          'done': done,
          'cancelled': probeCancelled,
          'delays': {
            if (done && !probeCancelled)
              for (final name in probeNames) name: 42,
          },
        },
      };
    }
    if (op == 'probe') {
      probeEntered?.complete();
      await probeGate?.future;
      final args = envelope['arguments'] as Map<String, Object?>;
      return {
        'ok': true,
        'result': {
          'status': Map<String, dynamic>.from(status),
          'delays': {for (final name in args['names'] as List) name: 42},
        },
      };
    }
    if (op == 'enableSystemProxy' && failSystemProxy) {
      return {
        'ok': false,
        'status': Map<String, dynamic>.from(status),
        'error': {
          'code': 'SYSTEM_PROXY_FAILED',
          'message': 'test WinINet failure',
        },
      };
    }
    if (op == 'apply' && applyGate != null) {
      applyEntered?.complete();
      await applyGate!.future;
      applyGate = null;
      applyEntered = null;
    }
    if (op == 'apply' && failApply) {
      status = {...status, 'generation': (status['generation'] as int) + 2};
      return {
        'ok': false,
        'status': status,
        'error': {
          'code': 'APPLY_FAILED',
          'message': 'test occupied port',
          'rollbackStatus': 'restored',
        },
      };
    }
    if (op == 'select') {
      selectEntered?.complete();
      await selectGate?.future;
      selectGate = null;
      selectEntered = null;
      if (failSelect) {
        return {
          'ok': false,
          'status': Map<String, dynamic>.from(status),
          'error': {
            'code': 'INVALID_SELECTION',
            'message': 'injected selection failure',
          },
        };
      }
    }
    if (op == 'start' || op == 'apply' || op == 'select') {
      final args = envelope['arguments'] as Map<String, Object?>;
      final config =
          jsonDecode(args['config'] as String) as Map<String, dynamic>;
      status = {
        ...status,
        'state': 'running',
        'generation': (status['generation'] as int) + (op == 'select' ? 0 : 1),
        'appliedRevision': args['revision'],
        'configHash': args['configHash'],
        'mixedPort': config['mixed-port'],
        'selected':
            ((config['proxy-groups'] as List).first as Map)['proxies'][0],
      };
    } else if (op == 'enableSystemProxy') {
      status = {...status, 'systemProxy': true};
    } else if (op == 'disableSystemProxy') {
      status = {...status, 'systemProxy': false};
    } else if (op == 'stop') {
      status = {
        ...status,
        'state': 'stopped',
        'appliedRevision': 0,
        'configHash': null,
        'mixedPort': null,
        'systemProxy': false,
      };
    }
    return {'ok': true, 'result': Map<String, dynamic>.from(status)};
  }

  @override
  Future<void> close() async {}
}
