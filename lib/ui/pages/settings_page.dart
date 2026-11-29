import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../design/accents.dart';
import '../design/motion.dart';
import '../design/theme_scope.dart';
import '../design/tokens.dart';
import '../icons/flvp_icon.dart';
import '../nav.dart';
import '../store/models.dart';
import '../store/store_scope.dart';
import '../widgets/controls.dart';
import '../widgets/feedback.dart';
import '../widgets/settings_section.dart';
import '../widgets/surfaces.dart';

class FlvpSettingsPage extends StatelessWidget {
  const FlvpSettingsPage({super.key, required this.platform, this.onNavigate});
  final FlvpPlatform platform;
  final ValueChanged<FlvpPageKey>? onNavigate;

  void _theme(BuildContext context) {
    final host = FlvpModalHost.of(context);
    host.show((context) {
      final store = FlvpStoreScope.of(context);
      return FlvpModal(
        platform: platform,
        title: '主题',
        subtitle: '外观模式与动态配色',
        onClose: host.close,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 24,
          children: [
            FlvpRadioList<FlvpThemeMode>(
              value: store.settings.theme,
              onChanged: (value) =>
                  store.setSettings((s) => s.copyWith(theme: value)),
              options: [
                for (final mode in FlvpThemeMode.values)
                  FlvpRadioOption(mode, flvpThemeLabels[mode]!),
              ],
            ),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                for (final accent in FlvpAccent.values)
                  _AccentSwatch(
                    accent: accent,
                    selected: store.settings.accent == accent,
                    onTap: () =>
                        store.setSettings((s) => s.copyWith(accent: accent)),
                  ),
              ],
            ),
          ],
        ),
      );
    });
  }

  void _port(BuildContext context) {
    final host = FlvpModalHost.of(context);
    host.show((context) {
      final store = FlvpStoreScope.of(context);
      return FlvpModal(
        platform: platform,
        title: '入站端口',
        subtitle: 'HTTP 与 SOCKS5 共用本地混合端口；运行时修改会重新连接',
        onClose: host.close,
        child: FlvpField(
          label: '混合端口',
          value: store.settings.mixedPort,
          onChanged: (value) =>
              store.setSettings((s) => s.copyWith(mixedPort: value)),
        ),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final store = FlvpStoreScope.of(context);
    final caps = store.runtime.capabilities;
    final s = store.settings;
    final pc = platform == FlvpPlatform.pc;
    final groups = <Widget>[
      if (!pc && onNavigate != null)
        FlvpSettingsSection(
          title: '运行信息',
          children: [
            FlvpSettingsLink(
              icon: 'Activity',
              title: '信息',
              subtitle: '内核状态与通信记录',
              onTap: () => onNavigate!(FlvpPageKey.info),
            ),
          ],
        ),
      FlvpSettingsSection(
        title: '通用',
        children: [
          FlvpSettingsLink(
            icon: 'Palette',
            title: '主题',
            subtitle:
                '${flvpThemeLabels[s.theme]} · ${flvpAccentSpecs[s.accent]!.label}',
            onTap: () => _theme(context),
          ),
          const FlvpRow(title: '语言', subtitle: '简体中文'),
        ],
      ),
      FlvpSettingsSection(
        title: '连接',
        children: [
          FlvpSettingsLink(
            icon: 'Network',
            title: '入站端口',
            subtitle: '127.0.0.1:${s.mixedPort} · HTTP / SOCKS5',
            onTap: () => _port(context),
          ),
          if (pc && caps.systemProxy)
            FlvpSettingsToggle(
              icon: 'Globe',
              title: '系统代理',
              subtitle: '连接后接管使用系统代理的应用',
              value: s.systemProxy,
              onChanged: (value) =>
                  store.setSettings((s) => s.copyWith(systemProxy: value)),
            ),
          if (pc && (caps.tun || caps.tunInstallable))
            FlvpSettingsToggle(
              icon: 'Network',
              title: 'TUN 接管',
              subtitle: '首次开启需要管理员授权',
              value: s.tunMode,
              onChanged: (value) =>
                  store.setSettings((s) => s.copyWith(tunMode: value)),
            ),
          if (!pc && !caps.vpn)
            const FlvpRow(
              title: 'VPN 接管',
              subtitle: '尚未接入，目前提供本地 HTTP / SOCKS5 代理',
            ),
          if (!pc && caps.vpn)
            const FlvpRow(title: 'VPN 接管', subtitle: '接管 IPv4 流量；当前切换网络后需重新连接'),
          if (pc && caps.tunInstallable)
            FlvpSettingsLink(
              icon: 'Trash2',
              title: '卸载管理员协助进程',
              subtitle: '停止 TUN 并移除后台协助进程，需要管理员授权',
              onTap: store.uninstallTunHelper,
            ),
        ],
      ),
      FlvpSettingsSection(
        title: '流量统计',
        children: [
          FlvpSettingsToggle(
            icon: 'Activity',
            title: '显示累计流量',
            subtitle: '关闭后仅显示本次连接',
            value: s.statsScope == FlvpStatsScope.total,
            onChanged: (value) => store.setSettings(
              (s) => s.copyWith(
                statsScope: value
                    ? FlvpStatsScope.total
                    : FlvpStatsScope.session,
              ),
            ),
          ),
        ],
      ),
      FlvpSettingsSection(
        title: '关于',
        children: [
          const FlvpRow(title: 'Floway', subtitle: 'vp_core 开发分支 · 0.1.0'),
          FlvpRow(
            title: '内核版本',
            subtitle: caps.coreVersion == null
                ? '等待宿主连接'
                : 'vp_core ${caps.coreVersion}',
          ),
          if (caps.limitations.contains('ss-native-udp'))
            const FlvpRow(
              title: 'Shadowsocks UDP',
              subtitle: '当前内核版本的原生 UDP 互通仍待修复',
            ),
        ],
      ),
    ];
    return LayoutBuilder(
      builder: (context, constraints) {
        if (!pc || constraints.maxWidth < 672) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: groups,
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 20,
          children: [
            for (final parity in [0, 1])
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var i = parity; i < groups.length; i += 2) groups[i],
                  ],
                ),
              ),
          ],
        );
      },
    );
  }
}

/// Android-style palette swatch button (theme dialog).
class _AccentSwatch extends StatelessWidget {
  const _AccentSwatch({
    required this.accent,
    required this.selected,
    required this.onTap,
  });

  final FlvpAccent accent;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = FlvpThemeScope.colorsOf(context);
    final swatch = flvpAccentSwatch(accent);
    return FlvpHover(
      builder: (context, hovered) => GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: SizedBox(
          width: 56,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            spacing: 8,
            children: [
              AnimatedScale(
                duration: FlvpMotion.shape,
                curve: FlvpMotion.easeSpring,
                scale: selected ? 1 : (hovered ? 0.95 : 0.86),
                child: Container(
                  width: 48,
                  height: 48,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: SweepGradient(
                      startAngle: math.pi,
                      endAngle: math.pi * 3,
                      colors: [
                        swatch.primary,
                        swatch.primary,
                        swatch.accent,
                        swatch.accent,
                        swatch.secondary,
                        swatch.secondary,
                      ],
                      stops: const [0, 0.5, 0.5, 0.75, 0.75, 1],
                    ),
                    boxShadow: selected ? FlvpElevation.card : null,
                  ),
                  child: selected
                      ? Container(
                          width: 24,
                          height: 24,
                          alignment: Alignment.center,
                          decoration: const BoxDecoration(
                            shape: BoxShape.circle,
                            color: Color(0xe6ffffff),
                          ),
                          child: const FlvpIcon(
                            'Check',
                            size: 14,
                            strokeWidth: 3,
                            color: Color(0xff171717),
                          ),
                        )
                      : null,
                ),
              ),
              Text(
                flvpAccentSpecs[accent]!.label,
                style: flvpText(
                  12,
                  weight: selected ? FontWeight.w600 : FontWeight.w400,
                  color: selected ? colors.ink : colors.ink2,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
