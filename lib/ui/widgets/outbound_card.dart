import 'package:flutter/material.dart';

import '../design/theme_scope.dart';
import '../icons/flvp_icon.dart';
import '../store/store_scope.dart';
import 'surfaces.dart';

/// The core reports the selected route, not a measured public IP.
class FlvpOutboundCard extends StatelessWidget {
  const FlvpOutboundCard({super.key});

  @override
  Widget build(BuildContext context) {
    final store = FlvpStoreScope.of(context);
    final colors = FlvpThemeScope.colorsOf(context);
    final runtime = store.runtime;
    return FlvpCard(
      padding: const EdgeInsets.all(20),
      child: Row(
        spacing: 16,
        children: [
          FlvpIcon('Globe', size: 24, color: colors.primary),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 5,
              children: [
                Text('当前出口', style: flvpText(12, color: colors.ink3)),
                Text(
                  store.running ? store.appliedNode.name : runtime.label,
                  style: flvpText(16, color: colors.ink),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                Text(
                  runtime.error ??
                      runtime.pendingLabel ??
                      (store.running ? '出口 IP 尚未检测' : '连接后可查看当前代理'),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: flvpText(
                    12,
                    color: runtime.error == null ? colors.ink3 : colors.err,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
