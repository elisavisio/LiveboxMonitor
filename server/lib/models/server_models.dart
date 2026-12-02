enum DeviceTrust {
  known,
  unknown;

  static DeviceTrust fromString(String? raw) =>
      raw?.toLowerCase() == 'known' ? DeviceTrust.known : DeviceTrust.unknown;
}

class ServerDevice {
  final String mac;
  final String name;
  final String note;
  final String vendor;
  final String deviceType;
  final String ipAddress;
  final String ipv6Address;
  final bool active;
  final String linkType; // eth | wifi24 | wifi5 | wifi6 | guest
  final String interfaceName;
  final String parentNodeId; // LIVEBOX or Repeater MAC
  final int? rssi;
  final int? linkSpeedMbps;
  final int rxBytes;
  final int txBytes;
  final double rxBytesPerSec;
  final double txBytesPerSec;
  final DeviceTrust trust;
  final int firstSeenMs;
  final int lastSeenMs;
  final int lastChangedMs;

  const ServerDevice({
    required this.mac,
    required this.name,
    this.note = '',
    required this.vendor,
    required this.deviceType,
    required this.ipAddress,
    this.ipv6Address = '',
    required this.active,
    required this.linkType,
    required this.interfaceName,
    this.parentNodeId = 'LIVEBOX',
    this.rssi,
    this.linkSpeedMbps,
    this.rxBytes = 0,
    this.txBytes = 0,
    this.rxBytesPerSec = 0,
    this.txBytesPerSec = 0,
    this.trust = DeviceTrust.unknown,
    required this.firstSeenMs,
    required this.lastSeenMs,
    required this.lastChangedMs,
  });

  bool get isWifi => linkType.startsWith('wifi') || linkType == 'guest' || rssi != null;
  bool get hasIp => ipAddress.trim().isNotEmpty;
  bool get isActiveWithIp => active && hasIp;
  double get totalBytesPerSec => rxBytesPerSec + txBytesPerSec;

  ServerDevice copyWith({
    String? name,
    String? note,
    String? vendor,
    String? deviceType,
    String? ipAddress,
    String? ipv6Address,
    bool? active,
    String? linkType,
    String? interfaceName,
    String? parentNodeId,
    int? rssi,
    int? linkSpeedMbps,
    int? rxBytes,
    int? txBytes,
    double? rxBytesPerSec,
    double? txBytesPerSec,
    DeviceTrust? trust,
    int? lastSeenMs,
    int? lastChangedMs,
  }) =>
      ServerDevice(
        mac: mac,
        name: name ?? this.name,
        note: note ?? this.note,
        vendor: vendor ?? this.vendor,
        deviceType: deviceType ?? this.deviceType,
        ipAddress: ipAddress ?? this.ipAddress,
        ipv6Address: ipv6Address ?? this.ipv6Address,
        active: active ?? this.active,
        linkType: linkType ?? this.linkType,
        interfaceName: interfaceName ?? this.interfaceName,
        parentNodeId: parentNodeId ?? this.parentNodeId,
        rssi: rssi ?? this.rssi,
        linkSpeedMbps: linkSpeedMbps ?? this.linkSpeedMbps,
        rxBytes: rxBytes ?? this.rxBytes,
        txBytes: txBytes ?? this.txBytes,
        rxBytesPerSec: rxBytesPerSec ?? this.rxBytesPerSec,
        txBytesPerSec: txBytesPerSec ?? this.txBytesPerSec,
        trust: trust ?? this.trust,
        firstSeenMs: firstSeenMs,
        lastSeenMs: lastSeenMs ?? this.lastSeenMs,
        lastChangedMs: lastChangedMs ?? this.lastChangedMs,
      );

  Map<String, dynamic> toJson() => {
        'mac': mac,
        'name': name,
        'note': note,
        'vendor': vendor,
        'deviceType': deviceType,
        'ipAddress': ipAddress,
        'ipv6Address': ipv6Address,
        'active': active,
        'isActiveWithIp': isActiveWithIp,
        'linkType': linkType,
        'interfaceName': interfaceName,
        'parentNodeId': parentNodeId,
        'rssi': rssi,
        'linkSpeedMbps': linkSpeedMbps,
        'rxBytes': rxBytes,
        'txBytes': txBytes,
        'rxBytesPerSec': rxBytesPerSec,
        'txBytesPerSec': txBytesPerSec,
        'trust': trust.name,
        'firstSeenMs': firstSeenMs,
        'lastSeenMs': lastSeenMs,
        'lastChangedMs': lastChangedMs,
      };
}

class PresenceSpan {
  final int startMs;
  final int endMs;
  final bool online;

  const PresenceSpan({
    required this.startMs,
    required this.endMs,
    required this.online,
  });

  Map<String, dynamic> toJson() => {
        'startMs': startMs,
        'endMs': endMs,
        'online': online,
      };
}

class BandwidthPoint {
  final int timestampMs;
  final double rxBytesPerSec;
  final double txBytesPerSec;
  final int rxBytes;
  final int txBytes;

  const BandwidthPoint({
    required this.timestampMs,
    required this.rxBytesPerSec,
    required this.txBytesPerSec,
    required this.rxBytes,
    required this.txBytes,
  });

  Map<String, dynamic> toJson() => {
        'timestampMs': timestampMs,
        'rxBytesPerSec': rxBytesPerSec,
        'txBytesPerSec': txBytesPerSec,
        'rxBytes': rxBytes,
        'txBytes': txBytes,
      };
}

class MonitorEvent {
  final int id;
  final int timestampMs;
  final String deviceMac;
  final String deviceName;
  final String reason;
  final String summary;
  final String rawJson;

  const MonitorEvent({
    required this.id,
    required this.timestampMs,
    required this.deviceMac,
    required this.deviceName,
    required this.reason,
    required this.summary,
    required this.rawJson,
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'timestampMs': timestampMs,
        'deviceMac': deviceMac,
        'deviceName': deviceName,
        'reason': reason,
        'summary': summary,
        'rawJson': rawJson,
      };
}

class LiveboxCredentials {
  final String url;
  final String username;
  final String password;
  final bool demoMode;

  const LiveboxCredentials({
    required this.url,
    this.username = 'admin',
    this.password = '',
    this.demoMode = false,
  });

  Map<String, dynamic> toJson() => {
        'url': url,
        'username': username,
        'password': password,
        'demoMode': demoMode,
      };

  Map<String, dynamic> toRedactedJson() => {
        'url': url,
        'username': username,
        'hasPassword': password.isNotEmpty,
        'demoMode': demoMode,
      };

  factory LiveboxCredentials.fromJson(Map<String, dynamic> json) =>
      LiveboxCredentials(
        url: json['url']?.toString() ?? 'http://livebox.home/',
        username: json['username']?.toString() ?? 'admin',
        password: json['password']?.toString() ?? '',
        demoMode: json['demoMode'] == true,
      );
}

class SmtpConfig {
  final bool enabled;
  final String host;
  final int port;
  final bool useSsl;
  final bool allowInsecure;
  final String username;
  final String password;
  final String fromAddress;
  final String toAddresses; // comma-separated recipients

  const SmtpConfig({
    this.enabled = false,
    this.host = '',
    this.port = 587,
    this.useSsl = false,
    this.allowInsecure = false,
    this.username = '',
    this.password = '',
    this.fromAddress = '',
    this.toAddresses = '',
  });

  List<String> get recipientList => toAddresses
      .split(RegExp(r'[,;\s]+'))
      .map((e) => e.trim())
      .where((e) => e.contains('@'))
      .toList();

  Map<String, dynamic> toJson() => {
        'enabled': enabled,
        'host': host,
        'port': port,
        'useSsl': useSsl,
        'allowInsecure': allowInsecure,
        'username': username,
        'password': password,
        'fromAddress': fromAddress,
        'toAddresses': toAddresses,
      };

  Map<String, dynamic> toRedactedJson() => {
        'enabled': enabled,
        'host': host,
        'port': port,
        'useSsl': useSsl,
        'allowInsecure': allowInsecure,
        'username': username,
        'hasPassword': password.isNotEmpty,
        'fromAddress': fromAddress,
        'toAddresses': toAddresses,
      };

  factory SmtpConfig.fromJson(Map<String, dynamic> json) => SmtpConfig(
        enabled: json['enabled'] == true,
        host: json['host']?.toString() ?? '',
        port: (json['port'] as num?)?.toInt() ?? 587,
        useSsl: json['useSsl'] == true,
        allowInsecure: json['allowInsecure'] == true,
        username: json['username']?.toString() ?? '',
        password: json['password']?.toString() ?? '',
        fromAddress: json['fromAddress']?.toString() ?? '',
        toAddresses: json['toAddresses']?.toString() ?? '',
      );
}

enum AnomalyType {
  uploadSpike,
  downloadSpike,
  unusualHourActivity,
  connectionFlapping,
  ipv4Churn,
  packetErrors,
  signalDegradation,
  dormantDeviceReturn;

  String get labelFr {
    switch (this) {
      case AnomalyType.uploadSpike:
        return 'Pic d\'upload anormal';
      case AnomalyType.downloadSpike:
        return 'Pic de download anormal';
      case AnomalyType.unusualHourActivity:
        return 'Activité à heure inhabituelle';
      case AnomalyType.connectionFlapping:
        return 'Déconnexions en boucle (flapping)';
      case AnomalyType.ipv4Churn:
        return 'Changements d\'IPv4 répétés';
      case AnomalyType.packetErrors:
        return 'Rafale d\'erreurs paquets';
      case AnomalyType.signalDegradation:
        return 'Chute brutale du signal Wi-Fi';
      case AnomalyType.dormantDeviceReturn:
        return 'Réapparition d\'appareil dormant';
    }
  }

  static AnomalyType fromString(String? raw) {
    for (final v in AnomalyType.values) {
      if (v.name == raw) return v;
    }
    return AnomalyType.uploadSpike;
  }
}

enum AnomalySeverity {
  info,
  warning,
  critical;

  String get labelFr {
    switch (this) {
      case AnomalySeverity.info:
        return 'INFO';
      case AnomalySeverity.warning:
        return 'AVERTISSEMENT';
      case AnomalySeverity.critical:
        return 'CRITIQUE';
    }
  }

  static AnomalySeverity fromString(String? raw) {
    for (final v in AnomalySeverity.values) {
      if (v.name == raw) return v;
    }
    return AnomalySeverity.warning;
  }
}

class DeviceAnomaly {
  final int id;
  final int timestampMs;
  final String deviceMac;
  final String deviceName;
  final AnomalyType type;
  final AnomalySeverity severity;
  final String title;
  final String description;
  final Map<String, dynamic> metrics;
  final bool emailSent;
  final bool acknowledged;

  const DeviceAnomaly({
    required this.id,
    required this.timestampMs,
    required this.deviceMac,
    required this.deviceName,
    required this.type,
    required this.severity,
    required this.title,
    required this.description,
    this.metrics = const {},
    this.emailSent = false,
    this.acknowledged = false,
  });

  DeviceAnomaly copyWith({
    bool? emailSent,
    bool? acknowledged,
  }) =>
      DeviceAnomaly(
        id: id,
        timestampMs: timestampMs,
        deviceMac: deviceMac,
        deviceName: deviceName,
        type: type,
        severity: severity,
        title: title,
        description: description,
        metrics: metrics,
        emailSent: emailSent ?? this.emailSent,
        acknowledged: acknowledged ?? this.acknowledged,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'timestampMs': timestampMs,
        'deviceMac': deviceMac,
        'deviceName': deviceName,
        'type': type.name,
        'typeLabel': type.labelFr,
        'severity': severity.name,
        'severityLabel': severity.labelFr,
        'title': title,
        'description': description,
        'metrics': metrics,
        'emailSent': emailSent,
        'acknowledged': acknowledged,
      };
}

class AnomalyConfig {
  final bool enabled;
  final bool emailEnabled;
  final int emailCooldownMinutes; // Default: 120 (2h)
  final int learningHours;
  final String sensitivity; // low | medium | high
  final double minUploadBytesPerSec;
  final double minDownloadBytesPerSec;
  final int flappingWindowMinutes;
  final int flappingMinTransitions;
  final int microCutDebounceSeconds;
  final int dormantDays;
  final List<String> excludedMacs;
  final List<String> emailMutedMacs;

  const AnomalyConfig({
    this.enabled = true,
    this.emailEnabled = true,
    this.emailCooldownMinutes = 120,
    this.learningHours = 24,
    this.sensitivity = 'medium',
    this.minUploadBytesPerSec = 512 * 1024, // 512 Ko/s (~4 Mbps)
    this.minDownloadBytesPerSec = 2 * 1024 * 1024, // 2 Mo/s (~16 Mbps)
    this.flappingWindowMinutes = 30,
    this.flappingMinTransitions = 8,
    this.microCutDebounceSeconds = 20,
    this.dormantDays = 14,
    this.excludedMacs = const [],
    this.emailMutedMacs = const [],
  });

  Set<String> get normalizedExcludedMacs =>
      excludedMacs.map((m) => m.trim().toUpperCase()).where((m) => m.isNotEmpty).toSet();

  Set<String> get normalizedEmailMutedMacs =>
      emailMutedMacs.map((m) => m.trim().toUpperCase()).where((m) => m.isNotEmpty).toSet();

  AnomalyConfig copyWith({
    bool? enabled,
    bool? emailEnabled,
    int? emailCooldownMinutes,
    int? learningHours,
    String? sensitivity,
    double? minUploadBytesPerSec,
    double? minDownloadBytesPerSec,
    int? flappingWindowMinutes,
    int? flappingMinTransitions,
    int? microCutDebounceSeconds,
    int? dormantDays,
    List<String>? excludedMacs,
    List<String>? emailMutedMacs,
  }) =>
      AnomalyConfig(
        enabled: enabled ?? this.enabled,
        emailEnabled: emailEnabled ?? this.emailEnabled,
        emailCooldownMinutes: emailCooldownMinutes ?? this.emailCooldownMinutes,
        learningHours: learningHours ?? this.learningHours,
        sensitivity: sensitivity ?? this.sensitivity,
        minUploadBytesPerSec: minUploadBytesPerSec ?? this.minUploadBytesPerSec,
        minDownloadBytesPerSec: minDownloadBytesPerSec ?? this.minDownloadBytesPerSec,
        flappingWindowMinutes: flappingWindowMinutes ?? this.flappingWindowMinutes,
        flappingMinTransitions: flappingMinTransitions ?? this.flappingMinTransitions,
        microCutDebounceSeconds: microCutDebounceSeconds ?? this.microCutDebounceSeconds,
        dormantDays: dormantDays ?? this.dormantDays,
        excludedMacs: excludedMacs ?? this.excludedMacs,
        emailMutedMacs: emailMutedMacs ?? this.emailMutedMacs,
      );

  static List<String> _parseMacList(dynamic raw) {
    final result = <String>{};
    if (raw is List) {
      for (final item in raw) {
        final s = item.toString().trim().toUpperCase();
        if (s.isNotEmpty) result.add(s);
      }
    } else if (raw is String) {
      for (final part in raw.split(RegExp(r'[,;\s\n]+'))) {
        final s = part.trim().toUpperCase();
        if (s.isNotEmpty) result.add(s);
      }
    }
    return result.toList();
  }

  Map<String, dynamic> toJson() => {
        'enabled': enabled,
        'emailEnabled': emailEnabled,
        'emailCooldownMinutes': emailCooldownMinutes,
        'learningHours': learningHours,
        'sensitivity': sensitivity,
        'minUploadBytesPerSec': minUploadBytesPerSec,
        'minDownloadBytesPerSec': minDownloadBytesPerSec,
        'flappingWindowMinutes': flappingWindowMinutes,
        'flappingMinTransitions': flappingMinTransitions,
        'microCutDebounceSeconds': microCutDebounceSeconds,
        'dormantDays': dormantDays,
        'excludedMacs': excludedMacs,
        'emailMutedMacs': emailMutedMacs,
      };

  factory AnomalyConfig.fromJson(Map<String, dynamic> json) {
    final sens = json['sensitivity']?.toString().toLowerCase();
    final validSens = (sens == 'low' || sens == 'medium' || sens == 'high') ? sens! : 'medium';
    return AnomalyConfig(
      enabled: json['enabled'] != false,
      emailEnabled: json['emailEnabled'] != false,
      emailCooldownMinutes:
          ((json['emailCooldownMinutes'] as num?)?.toInt() ?? 120).clamp(1, 10080),
      learningHours: ((json['learningHours'] as num?)?.toInt() ?? 24).clamp(0, 168),
      sensitivity: validSens,
      minUploadBytesPerSec:
          ((json['minUploadBytesPerSec'] as num?)?.toDouble() ?? 512 * 1024)
              .clamp(1024, 1e9),
      minDownloadBytesPerSec:
          ((json['minDownloadBytesPerSec'] as num?)?.toDouble() ?? 2 * 1024 * 1024)
              .clamp(1024, 1e9),
      flappingWindowMinutes:
          ((json['flappingWindowMinutes'] as num?)?.toInt() ?? 30).clamp(5, 180),
      flappingMinTransitions:
          ((json['flappingMinTransitions'] as num?)?.toInt() ?? 8).clamp(3, 50),
      microCutDebounceSeconds:
          ((json['microCutDebounceSeconds'] as num?)?.toInt() ?? 20).clamp(0, 300),
      dormantDays: ((json['dormantDays'] as num?)?.toInt() ?? 14).clamp(1, 365),
      excludedMacs: _parseMacList(json['excludedMacs']),
      emailMutedMacs: _parseMacList(json['emailMutedMacs']),
    );
  }
}
