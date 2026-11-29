import 'dart:collection';
import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'profile.dart';

String canonicalJson(Object? value) {
  Object? sort(Object? item) {
    if (item is Map<String, dynamic>) {
      return SplayTreeMap<String, Object?>.from(
        item.map((key, value) => MapEntry(key, sort(value))),
      );
    }
    if (item is List) return item.map(sort).toList();
    return item;
  }

  return jsonEncode(sort(value));
}

String contentHash(String text) => sha256.convert(utf8.encode(text)).toString();

class CompiledConfig {
  const CompiledConfig({
    required this.text,
    required this.runtimeHash,
    required this.logicalHash,
    required this.mixedPort,
  });
  final String text;
  final String runtimeHash;
  final String logicalHash;
  final int mixedPort;
}

class ConfigCompiler {
  const ConfigCompiler({this.allowTun = true, this.androidVpn = false});
  final bool allowTun;
  final bool androidVpn;
  static const version = 'vp-core-1.7.10.2';

  CompiledConfig compile(
    Profile profile, {
    required int mixedPort,
    String? selectedNodeId,
  }) {
    profile.validate();
    final tun = androidVpn
        ? const TunOptions(
            enabled: true,
            autoRoute: false,
            address: '172.19.0.1',
            netmask: '255.255.255.252',
          )
        : allowTun
        ? profile.tun
        : const TunOptions.disabled();
    requireConfig(
      mixedPort >= 1024 && mixedPort <= 65535,
      '本地代理端口必须为 1024–65535',
    );
    requireConfig(
      selectedNodeId == null ||
          selectedNodeId == directTarget ||
          profile.nodes.any((n) => n.id == selectedNodeId),
      '选择的节点已不存在',
    );
    String target(String id) => switch (id) {
      directTarget => 'DIRECT',
      rejectTarget => 'REJECT',
      proxyTarget => 'PROXY',
      _ =>
        profile.nodes.where((n) => n.id == id).firstOrNull?.coreName ??
            profile.groups.firstWhere((g) => g.id == id).coreName,
    };
    final members = [...profile.nodes.map((n) => n.coreName), 'DIRECT'];
    if (selectedNodeId != null) {
      final selected = target(selectedNodeId);
      members.remove(selected);
      members.insert(0, selected);
    }
    final rules = <String>[];
    if (profile.mode == RoutingMode.rule) {
      for (final rule in profile.rules.where((r) => r.enabled)) {
        rules.add(
          '${rule.coreType},${rule.value},${target(rule.targetId)}${rule.noResolve ? ',no-resolve' : ''}',
        );
      }
    }
    final finalTarget = switch (profile.mode) {
      RoutingMode.direct => 'DIRECT',
      RoutingMode.global => 'PROXY',
      RoutingMode.rule => target(profile.finalTargetId),
    };
    rules.add('MATCH,$finalTarget');
    final text = canonicalJson(<String, dynamic>{
      'mixed-port': mixedPort,
      'allow-lan': false,
      'bind-address': '127.0.0.1',
      'mode': 'rule',
      'log-level': 'warn',
      'ipv6': false,
      'dns': profile.dns.toRuntimeJson(
        fakeIpRange: tun.enabled ? tun.fakeIpRange : null,
      ),
      'tun': tun.toRuntimeJson(),
      'proxies': [
        for (final node in profile.nodes)
          {
            'name': node.coreName,
            'type': node.protocol.name,
            'server': node.server,
            'port': node.port,
            ...node.options.toJson(),
          },
      ],
      'proxy-groups': [
        {'name': 'PROXY', 'type': 'select', 'proxies': members},
        for (final group
            in profile.mode == RoutingMode.rule
                ? profile.groups
                : <PolicyGroup>[])
          {
            'name': group.coreName,
            'type': group.coreType,
            'proxies': [
              if (group.selectedId != null) target(group.selectedId!),
              for (final member in group.members)
                if (member != group.selectedId) target(member),
            ],
            if (group.kind != GroupKind.select) ...{
              'url': group.url,
              'interval': group.interval,
              'lazy': false,
              if (group.kind == GroupKind.urlTest) 'tolerance': group.tolerance,
            },
          },
      ],
      'rules': rules,
    });
    requireConfig(utf8.encode(text).length <= 1024 * 1024, '生成的配置超过 1 MiB');
    final logicalHash = contentHash(
      canonicalJson(<String, dynamic>{
        'compilerVersion': version,
        'allowTun': allowTun,
        if (androidVpn) 'androidVpn': true,
        'profile': profile.toJson(),
        'selectedNodeId': selectedNodeId,
      }),
    );
    return CompiledConfig(
      text: text,
      runtimeHash: contentHash(text),
      logicalHash: logicalHash,
      mixedPort: mixedPort,
    );
  }
}
