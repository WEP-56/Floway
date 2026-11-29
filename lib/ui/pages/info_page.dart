import 'package:flutter/material.dart';

import '../../core/capabilities.dart';
import '../design/theme_scope.dart';
import '../store/store_scope.dart';
import '../widgets/controls.dart';
import '../widgets/feedback.dart';
import '../widgets/surfaces.dart';

class FlvpInfoPage extends StatelessWidget {
  const FlvpInfoPage({super.key, required this.platform});
  final FlvpPlatform platform;

  @override
  Widget build(BuildContext context) {
    final store = FlvpStoreScope.of(context);
    final view = store.runtime;
    final caps = view.capabilities;
    final colors = FlvpThemeScope.colorsOf(context);
    Widget item(String title, String value) =>
        FlvpRow(title: title, subtitle: value);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 20,
      children: [
        FlvpCard(
          padding: const EdgeInsets.all(12),
          child: Column(
            children: [
              item('运行状态', view.label),
              item(
                '内核',
                caps.coreVersion == null
                    ? '等待宿主连接'
                    : 'vp_core ${caps.coreVersion}',
              ),
              item('配置应用方式', switch (caps.applyStrategy) {
                ApplyStrategy.restartWithRollback => '自动重启；失败恢复上次配置',
                ApplyStrategy.hotReload => '热重载',
                ApplyStrategy.unavailable => '等待宿主声明',
              }),
              item('当前连接数', '${view.status.connections}'),
              if (caps.liveSelection) item('节点切换', '立即应用选择；已有连接重新建立'),
              if (caps.networkChange) item('网络恢复', '断网等待，网络恢复后自动重连'),
              if (view.error != null) item('最近错误', view.error!),
              if (!view.available)
                FlvpButton(
                  label: '重新连接宿主',
                  onPressed: view.busy ? null : store.retryRuntime,
                ),
            ],
          ),
        ),
        FlvpSectionLabel(title: '通信记录'),
        FlvpCard(
          padding: const EdgeInsets.all(20),
          child: view.events.isEmpty
              ? Text('暂无操作记录', style: flvpText(13, color: colors.ink3))
              : Column(
                  children: [
                    for (final event in view.events.reversed.take(25))
                      item(
                        '${event.succeeded ? '✓' : '×'} ${event.operation}',
                        '${event.at.toLocal().toString().substring(11, 19)} · '
                            '${event.elapsed.inMilliseconds} ms'
                            '${event.errorCode == null ? '' : ' · ${event.errorCode}'}',
                      ),
                  ],
                ),
        ),
      ],
    );
  }
}
