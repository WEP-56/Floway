import 'package:flutter/widgets.dart';

/// Present the requested state before synchronous configuration work starts.
/// Background windows may not receive frames; never stall their operations.
Future<void> presentActionFeedback() async {
  final binding = WidgetsBinding.instance;
  if (binding.lifecycleState != AppLifecycleState.resumed) return;
  await binding.endOfFrame.timeout(
    const Duration(milliseconds: 100),
    onTimeout: () {},
  );
}
