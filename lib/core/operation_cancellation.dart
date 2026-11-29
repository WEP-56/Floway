/// Cancellation is accepted until publishing begins. Network clients subscribe
/// so a cancelled import releases its connection and the controller queue.
class OperationCancellation {
  bool _cancelled = false;
  bool _committing = false;
  final _listeners = <void Function()>[];

  bool get cancelled => _cancelled;

  bool cancel() {
    if (_committing) return false;
    if (_cancelled) return true;
    _cancelled = true;
    for (final listener in _listeners.toList()) {
      listener();
    }
    _listeners.clear();
    return true;
  }

  void check() {
    if (_cancelled) throw const OperationCancelled();
  }

  void beginCommit() {
    check();
    _committing = true;
  }

  void Function() onCancel(void Function() listener) {
    if (_cancelled) {
      listener();
    } else {
      _listeners.add(listener);
    }
    return () => _listeners.remove(listener);
  }
}

class OperationCancelled implements Exception {
  const OperationCancelled();
}
