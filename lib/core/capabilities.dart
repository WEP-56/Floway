/// The host is the authority for features exposed to the client. Unknown
/// features remain unavailable until a successful versioned handshake.
enum ApplyStrategy { unavailable, restartWithRollback, hotReload }

class CoreCapabilities {
  const CoreCapabilities({
    this.coreVersion,
    this.hostVersion,
    this.coreCommit,
    this.ordinaryProxy = false,
    this.systemProxy = false,
    this.tun = false,
    this.tunInstallable = false,
    this.vpn = false,
    this.socketProtect = false,
    this.networkChange = false,
    this.delayTest = false,
    this.independentDelayTest = false,
    this.liveSelection = false,
    this.applyStrategy = ApplyStrategy.unavailable,
    this.protocols = const [],
    this.limitations = const [],
  });

  final String? coreVersion, hostVersion, coreCommit;
  final bool ordinaryProxy, systemProxy, tun, tunInstallable, vpn;
  final bool socketProtect, networkChange, delayTest, independentDelayTest;
  final bool liveSelection;
  final ApplyStrategy applyStrategy;
  final List<String> protocols, limitations;

  factory CoreCapabilities.fromJson(Map<String, dynamic>? json) {
    if (json == null) return const CoreCapabilities();
    List<String> strings(String key) => List.unmodifiable(
      (json[key] is List ? json[key] as List : const []).whereType<String>(),
    );
    String? text(String key) =>
        json[key] is String ? json[key] as String : null;
    return CoreCapabilities(
      coreVersion: text('coreVersion'),
      hostVersion: text('hostVersion'),
      coreCommit: text('coreCommit'),
      ordinaryProxy: json['ordinaryProxy'] == true,
      systemProxy: json['systemProxy'] == true,
      tun: json['tun'] == true,
      tunInstallable: json['tunInstallable'] == true,
      vpn: json['vpn'] == true,
      socketProtect: json['socketProtect'] == true,
      networkChange: json['networkChange'] == true,
      delayTest: json['delayTest'] == true,
      independentDelayTest: json['independentDelayTest'] == true,
      liveSelection: json['liveSelection'] == true,
      applyStrategy: switch (json['applyStrategy']) {
        'restart-with-rollback' => ApplyStrategy.restartWithRollback,
        'hot-reload' when json['hotReload'] == true => ApplyStrategy.hotReload,
        _ => ApplyStrategy.unavailable,
      },
      protocols: strings('protocols'),
      limitations: strings('knownLimitations'),
    );
  }
}

/// Bounded communication diagnostics; no configuration, URLs, credentials or
/// native response bodies are retained here.
class CoreOperationEvent {
  const CoreOperationEvent({
    required this.operation,
    required this.at,
    required this.elapsed,
    required this.succeeded,
    this.errorCode,
  });
  final String operation;
  final DateTime at;
  final Duration elapsed;
  final bool succeeded;
  final String? errorCode;
}
