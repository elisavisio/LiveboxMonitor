import 'dart:math';

import '../models/server_models.dart';
import '../storage/monitor_database.dart';

class DetectedAnomalyCandidate {
  final AnomalyType type;
  final AnomalySeverity severity;
  final String title;
  final String description;
  final Map<String, dynamic> metrics;

  const DetectedAnomalyCandidate({
    required this.type,
    required this.severity,
    required this.title,
    required this.description,
    required this.metrics,
  });
}

/// Behavioral anomaly detection engine calibrated on real Livebox event streams.
///
/// Design principles:
/// - Uses robust statistics (median, p95, MAD) over historical SQLite data
///   (`bandwidth_samples`, `presence_history`) so single past spikes do not
///   skew baselines.
/// - Filters real-world Livebox noise observed on Wi-Fi devices (Ring, iPad):
///   - Collapses Wi-Fi power-save micro-cuts (< [AnomalyConfig.microCutDebounceSeconds])
///     before counting flapping transitions.
///   - Strictly separates IPv4 DHCP churn from normal IPv6 SLAAC rotation.
///   - Requires a configurable learning period ([AnomalyConfig.learningHours])
///     before firing statistical bandwidth or hourly-profile alerts.
/// - Enforces persistent per-(MAC, AnomalyType) email cooldown (default: 2 hours).
class AnomalyDetector {
  static final RegExp ipv4Regex = RegExp(
    r'^(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d)$',
  );

  /// Minimum interval between two persisted anomaly rows for the same `(mac, type)`.
  final Duration recordDedupInterval;

  AnomalyConfig _config;

  // Rolling in-memory detectors (lightweight, bounded per MAC)
  final Map<String, List<double>> _recentUploadSpikes = <String, List<double>>{};
  final Map<String, List<double>> _recentDownloadSpikes = <String, List<double>>{};
  final Map<String, List<({int tsMs, String ip})>> _ipv4History =
      <String, List<({int tsMs, String ip})>>{};
  final Map<String, List<({int tsMs, int errors})>> _packetErrorWindow =
      <String, List<({int tsMs, int errors})>>{};
  final Map<String, List<int>> _rssiHistory = <String, List<int>>{};
  final Map<String, int> _consecutiveRssiDrops = <String, int>{};
  final Map<String, int> _lastRecordedMs = <String, int>{};
  final Map<String, int> _lastEmailSentMs = <String, int>{};

  /// Number of consecutive valid samples above threshold required before
  /// raising a bandwidth spike anomaly (eliminates single-poll glitches).
  static const int requiredSpikeConfirmationSamples = 3;

  /// Returns a conservative physical ceiling (bytes/sec) above which a rate
  /// sample is considered a counter-reset artifact rather than real traffic.
  static double maxPlausibleBytesPerSec(ServerDevice? device, {bool isWifi = false}) {
    final wifi = isWifi || (device?.isWifi ?? false);
    final linkMbps = device?.linkSpeedMbps;
    if (wifi) {
      // Wi-Fi 5/6/6E home LAN: cap at 312.5 MB/s (2.5 Gbps) or 1.25x negotiated PHY
      if (linkMbps != null && linkMbps > 0) {
        return max(250e6, min(500e6, (linkMbps * 125000.0) * 1.25));
      }
      return 312.5e6; // 2.5 Gbps
    }
    // Ethernet (up to 10G LAN port on Livebox 7): cap at 1.25 GB/s (10 Gbps)
    if (linkMbps != null && linkMbps > 0) {
      return max(312.5e6, min(1250e6, (linkMbps * 125000.0) * 1.25));
    }
    return 1250e6; // 10 Gbps
  }

  AnomalyDetector({
    AnomalyConfig config = const AnomalyConfig(),
    this.recordDedupInterval = const Duration(minutes: 15),
  }) : _config = config;

  AnomalyConfig get config => _config;

  void updateConfig(AnomalyConfig next) {
    _config = next;
  }

  void resetState() {
    _recentUploadSpikes.clear();
    _recentDownloadSpikes.clear();
    _ipv4History.clear();
    _packetErrorWindow.clear();
    _rssiHistory.clear();
    _consecutiveRssiDrops.clear();
    _lastRecordedMs.clear();
    _lastEmailSentMs.clear();
  }

  bool _isExcluded(String mac) {
    if (!_config.enabled) return true;
    final norm = mac.toUpperCase();
    return _config.normalizedExcludedMacs.contains(norm);
  }

  String _pairKey(String mac, AnomalyType type) =>
      '${mac.toUpperCase()}:${type.name}';

  bool _canRecord(MonitorDatabase db, String mac, AnomalyType type, int nowMs) {
    final key = _pairKey(mac, type);
    final memLast = _lastRecordedMs[key];
    final dbLast = db.getLastAnomalyMs(mac, type);
    final last = _maxNullable(memLast, dbLast);
    if (last != null && (nowMs - last) < recordDedupInterval.inMilliseconds) {
      return false;
    }
    return true;
  }

  bool isEmailMuted(String mac) =>
      _config.normalizedEmailMutedMacs.contains(mac.trim().toUpperCase());

  /// Returns true if an email may be sent for `(mac, type)` at [nowMs] given
  /// the per-device email mute list and [AnomalyConfig.emailCooldownMinutes]
  /// (default 120 min = 2h).
  bool canSendEmail(
    MonitorDatabase db,
    String mac,
    AnomalyType type, {
    int? nowMs,
  }) {
    if (!_config.enabled || !_config.emailEnabled) return false;
    if (isEmailMuted(mac)) return false;
    final ts = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final cooldownMs = _config.emailCooldownMinutes * 60 * 1000;
    final key = _pairKey(mac, type);
    final memLast = _lastEmailSentMs[key];
    final dbLast = db.getLastAnomalyEmailMs(mac, type);
    final last = _maxNullable(memLast, dbLast);
    if (last == null) return true;
    return (ts - last) >= cooldownMs;
  }

  /// Marks that an email was dispatched for `(mac, type)` at [tsMs].
  void markEmailDispatched(String mac, AnomalyType type, int tsMs) {
    _lastEmailSentMs[_pairKey(mac, type)] = tsMs;
  }

  /// Persists a candidate anomaly if not deduplicated.
  DeviceAnomaly? _persistIfAllowed(
    MonitorDatabase db,
    ServerDevice device,
    DetectedAnomalyCandidate candidate,
    int nowMs,
  ) {
    if (!_canRecord(db, device.mac, candidate.type, nowMs)) {
      return null;
    }
    final saved = db.insertAnomaly(
      deviceMac: device.mac,
      deviceName: device.name,
      type: candidate.type,
      severity: candidate.severity,
      title: candidate.title,
      description: candidate.description,
      metrics: candidate.metrics,
      emailSent: false,
      tsMs: nowMs,
    );
    _lastRecordedMs[_pairKey(device.mac, candidate.type)] = nowMs;
    return saved;
  }

  // ---------------------------------------------------------------------------
  // 1. BANDWIDTH SPIKE & UNUSUAL-HOUR TRAFFIC DETECTION
  // ---------------------------------------------------------------------------

  List<DeviceAnomaly> evaluateBandwidthSample(
    MonitorDatabase db,
    ServerDevice device, {
    required double rxBps,
    required double txBps,
    int? nowMs,
  }) {
    final ts = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final mac = device.mac.toUpperCase();
    if (_isExcluded(mac)) return const [];

    final anomalies = <DeviceAnomaly>[];

    // Check upload spike (potential exfiltration / compromised IoT)
    final uploadCand = _checkRateSpike(
      db,
      device,
      observedBps: txBps,
      isUpload: true,
      nowMs: ts,
    );
    if (uploadCand != null) {
      final saved = _persistIfAllowed(db, device, uploadCand, ts);
      if (saved != null) anomalies.add(saved);
    }

    // Check download spike
    final downloadCand = _checkRateSpike(
      db,
      device,
      observedBps: rxBps,
      isUpload: false,
      nowMs: ts,
    );
    if (downloadCand != null) {
      final saved = _persistIfAllowed(db, device, downloadCand, ts);
      if (saved != null) anomalies.add(saved);
    }

    // Check unusual-hour traffic (meaningful transfer >= 50 KB/s during dead hours)
    if ((rxBps + txBps) >= 50 * 1024) {
      final hourCand = _checkUnusualHourActivity(
        db,
        device,
        nowMs: ts,
        triggerReason:
            'Trafic actif (↓ ${_fmtBytesRate(rxBps)}, ↑ ${_fmtBytesRate(txBps)})',
      );
      if (hourCand != null) {
        final saved = _persistIfAllowed(db, device, hourCand, ts);
        if (saved != null) anomalies.add(saved);
      }
    }

    return anomalies;
  }

  DetectedAnomalyCandidate? _checkRateSpike(
    MonitorDatabase db,
    ServerDevice device, {
    required double observedBps,
    required bool isUpload,
    required int nowMs,
  }) {
    final mac = device.mac.toUpperCase();
    final bufferMap =
        isUpload ? _recentUploadSpikes : _recentDownloadSpikes;
    final floor = isUpload
        ? _config.minUploadBytesPerSec
        : _config.minDownloadBytesPerSec;
    final maxPlausible = maxPlausibleBytesPerSec(device);

    // Reject physically impossible counter-reset artifacts (e.g. 32-bit wrap glitch = 859 MB/s on Wi-Fi)
    if (!observedBps.isFinite || observedBps < floor || observedBps > maxPlausible) {
      bufferMap.remove(mac);
      return null;
    }

    // Baseline window: last 7 days, excluding the most recent 10 minutes
    // so an ongoing spike never inflates its own baseline.
    final baselineEnd = nowMs - const Duration(minutes: 10).inMilliseconds;
    final baselineStart = nowMs - const Duration(days: 7).inMilliseconds;
    final rawSamples = db.getRawBandwidthWindow(
      mac,
      sinceMs: baselineStart,
      untilMs: baselineEnd,
    );

    // Exclude legacy counter-glitch outliers from baseline statistics
    final samples = rawSamples
        .where((s) {
          final v = isUpload ? s.txBps : s.rxBps;
          return v.isFinite && v >= 0 && v <= maxPlausible;
        })
        .toList();

    if (samples.length < 20) {
      bufferMap.remove(mac);
      return null;
    }

    final historySpanMs = samples.last.tsMs - samples.first.tsMs;
    final requiredSpanMs = _config.learningHours * 3600 * 1000;
    if (historySpanMs < requiredSpanMs) {
      bufferMap.remove(mac);
      return null;
    }

    // Aggregate baseline samples into 15-minute buckets (mean per bucket) so
    // dense 5-second Wi-Fi bursts cannot disproportionately inflate the 95th
    // percentile compared to sparser Ethernet or idle periods.
    const bucketMs = 15 * 60 * 1000;
    final bucketSums = <int, double>{};
    final bucketCounts = <int, int>{};
    for (final s in samples) {
      final b = s.tsMs ~/ bucketMs;
      final v = isUpload ? s.txBps : s.rxBps;
      bucketSums[b] = (bucketSums[b] ?? 0) + v;
      bucketCounts[b] = (bucketCounts[b] ?? 0) + 1;
    }

    final values = bucketSums.entries
        .map((e) => e.value / bucketCounts[e.key]!)
        .toList()
      ..sort();

    final median = _percentile(values, 0.50);
    final p95 = _percentile(values, 0.95);
    final absDevs = values.map((v) => (v - median).abs()).toList()..sort();
    final mad = _percentile(absDevs, 0.50);
    final robustStd = mad * 1.4826;

    final (p95Mult, madMult) = switch (_config.sensitivity) {
      'high' => (2.5, 5.0),
      'low' => (5.0, 10.0),
      _ => (3.5, 7.0),
    };

    final threshold = max(
      floor,
      max(p95 * p95Mult, median + madMult * robustStd),
    );

    if (observedBps < threshold) {
      bufferMap.remove(mac);
      return null;
    }

    final buf = bufferMap.putIfAbsent(mac, () => <double>[]);
    buf.add(observedBps);
    if (buf.length > requiredSpikeConfirmationSamples) {
      buf.removeAt(0);
    }

    // Always require sustained traffic across 3 consecutive samples (no single-sample bypass)
    if (buf.length < requiredSpikeConfirmationSamples) {
      return null;
    }

    final sortedRecent = List<double>.from(buf)..sort();
    final smoothedBps = _percentile(sortedRecent, 0.50);
    if (smoothedBps < threshold) {
      return null;
    }

    final ratio = p95 > 1024 ? smoothedBps / p95 : smoothedBps / max(median, 1024);
    final isCritical = smoothedBps >= threshold * 2.5 ||
        (isUpload && device.trust == DeviceTrust.unknown);

    return DetectedAnomalyCandidate(
      type: isUpload ? AnomalyType.uploadSpike : AnomalyType.downloadSpike,
      severity: isCritical ? AnomalySeverity.critical : AnomalySeverity.warning,
      title: isUpload
          ? "Pic d'upload inhabituel sur ${device.name}"
          : 'Pic de téléchargement inhabituel sur ${device.name}',
      description: isUpload
          ? '${device.name} émet actuellement ${_fmtBytesRate(smoothedBps)} (${_fmtBitRate(smoothedBps)}, lissé sur ${buf.length} mesures), soit ${ratio.toStringAsFixed(1)}× son niveau habituel (P95 : ${_fmtBytesRate(p95)}).'
          : '${device.name} télécharge actuellement ${_fmtBytesRate(smoothedBps)} (${_fmtBitRate(smoothedBps)}, lissé sur ${buf.length} mesures), soit ${ratio.toStringAsFixed(1)}× son niveau habituel (P95 : ${_fmtBytesRate(p95)}).',
      metrics: {
        'Débit observé (médiane ${buf.length} mesures)':
            '${_fmtBytesRate(smoothedBps)} (${_fmtBitRate(smoothedBps)})',
        'Médiane habituelle (7j)': _fmtBytesRate(median),
        '95e percentile (7j)': _fmtBytesRate(p95),
        "Seuil d'alerte": _fmtBytesRate(threshold),
        'Facteur vs P95': '${ratio.toStringAsFixed(1)}×',
        'Échantillons baseline': samples.length,
      },
    );
  }

  // ---------------------------------------------------------------------------
  // 2. PRESENCE, DEBOUNCED FLAPPING, DORMANT RETURN & UNUSUAL HOURS
  // ---------------------------------------------------------------------------

  List<DeviceAnomaly> evaluatePresenceChange(
    MonitorDatabase db,
    ServerDevice device, {
    required bool isOnline,
    int? previousLastSeenMs,
    int? nowMs,
  }) {
    final ts = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final mac = device.mac.toUpperCase();
    if (_isExcluded(mac)) return const [];

    final anomalies = <DeviceAnomaly>[];

    // 2a. Dormant device suddenly coming back online
    if (isOnline && previousLastSeenMs != null && previousLastSeenMs > 0) {
      final offlineMs = ts - previousLastSeenMs;
      final dormantMs = Duration(days: _config.dormantDays).inMilliseconds;
      if (offlineMs >= dormantMs) {
        final days = (offlineMs / Duration.millisecondsPerDay).floor();
        final cand = DetectedAnomalyCandidate(
          type: AnomalyType.dormantDeviceReturn,
          severity: device.trust == DeviceTrust.unknown
              ? AnomalySeverity.warning
              : AnomalySeverity.info,
          title: 'Réapparition de ${device.name} après $days jours d\'absence',
          description:
              'L\'équipement ${device.name} ($mac) n\'avait plus été vu depuis $days jours et vient de se reconnecter au réseau.',
          metrics: {
            'Durée d\'absence': '$days jours',
            'Seuil configuré': '${_config.dormantDays} jours',
            'Confiance': device.trust == DeviceTrust.known ? 'Connu' : 'Inconnu',
          },
        );
        final saved = _persistIfAllowed(db, device, cand, ts);
        if (saved != null) anomalies.add(saved);
      }
    }

    // 2b. Unusual hour wake-up (device coming online during a dead hour window)
    if (isOnline) {
      final hourCand = _checkUnusualHourActivity(
        db,
        device,
        nowMs: ts,
        triggerReason: 'Connexion au réseau détectée',
      );
      if (hourCand != null) {
        final saved = _persistIfAllowed(db, device, hourCand, ts);
        if (saved != null) anomalies.add(saved);
      }
    }

    // 2c. Debounced connection flapping (ignores Wi-Fi power-save micro-cuts)
    final flapCand = _checkConnectionFlapping(db, device, nowMs: ts);
    if (flapCand != null) {
      final saved = _persistIfAllowed(db, device, flapCand, ts);
      if (saved != null) anomalies.add(saved);
    }

    return anomalies;
  }

  /// Collapses rapid micro-cuts shorter than [debounceMs] so normal Wi-Fi
  /// sleep/wake cycles (e.g. Ring camera 1.7s–8.9s or iPad 0.8s–0.9s observed
  /// in real Livebox S logs) are never flagged as flapping.
  static List<({int tsMs, bool online})> debounceTransitions(
    List<({int tsMs, bool online})> raw, {
    required int debounceMs,
  }) {
    if (raw.isEmpty) return const [];

    // First remove consecutive duplicate states (e.g. online -> online)
    final dedup = <({int tsMs, bool online})>[];
    for (final t in raw) {
      if (dedup.isEmpty || dedup.last.online != t.online) {
        dedup.add(t);
      }
    }
    if (debounceMs <= 0 || dedup.length < 2) return dedup;

    // Iteratively collapse any brief state excursion shorter than debounceMs
    // when immediately followed by a return to the previous state.
    final collapsed = <({int tsMs, bool online})>[];
    int i = 0;
    while (i < dedup.length) {
      final curr = dedup[i];
      if (i + 1 < dedup.length) {
        final next = dedup[i + 1];
        if (next.online != curr.online && (next.tsMs - curr.tsMs) < debounceMs) {
          // If this excursion returns to the state we were already in, drop both!
          if (collapsed.isNotEmpty && collapsed.last.online == next.online) {
            i += 2;
            continue;
          }
        }
      }
      if (collapsed.isEmpty || collapsed.last.online != curr.online) {
        collapsed.add(curr);
      }
      i++;
    }
    return collapsed;
  }

  DetectedAnomalyCandidate? _checkConnectionFlapping(
    MonitorDatabase db,
    ServerDevice device, {
    required int nowMs,
  }) {
    final mac = device.mac.toUpperCase();
    final windowMs = _config.flappingWindowMinutes * 60 * 1000;
    final sinceMs = nowMs - windowMs;
    final raw = db.getPresenceTransitions(mac, sinceMs: sinceMs, untilMs: nowMs);
    if (raw.length < 4) return null;

    final prior = db.getPriorPresenceState(mac, beforeMs: sinceMs);
    final withPrior = <({int tsMs, bool online})>[
      if (prior != null) (tsMs: sinceMs, online: prior),
      ...raw,
    ];

    final debounceMs = _config.microCutDebounceSeconds * 1000;
    final debounced = debounceTransitions(withPrior, debounceMs: debounceMs);

    // Count actual state changes inside the window
    final transitionsInWindow =
        debounced.where((t) => t.tsMs > sinceMs).length;

    final int effectiveMin = switch (_config.sensitivity) {
      'high' => max(4, _config.flappingMinTransitions - 2),
      'low' => _config.flappingMinTransitions + 4,
      _ => _config.flappingMinTransitions,
    };

    if (transitionsInWindow < effectiveMin) return null;

    final isCritical = transitionsInWindow >= effectiveMin * 2;
    return DetectedAnomalyCandidate(
      type: AnomalyType.connectionFlapping,
      severity: isCritical ? AnomalySeverity.critical : AnomalySeverity.warning,
      title: 'Instabilité / flapping détecté sur ${device.name}',
      description:
          '${device.name} a subi $transitionsInWindow changements d\'état en ligne/hors ligne (hors micro-coupures < ${_config.microCutDebounceSeconds}s) en ${_config.flappingWindowMinutes} minutes.',
      metrics: {
        'Transitions réelles': '$transitionsInWindow en ${_config.flappingWindowMinutes} min',
        'Transitions brutes': raw.length,
        'Filtre micro-coupures': '${_config.microCutDebounceSeconds} s',
        'Seuil d\'alerte': '$effectiveMin transitions',
      },
    );
  }

  DetectedAnomalyCandidate? _checkUnusualHourActivity(
    MonitorDatabase db,
    ServerDevice device, {
    required int nowMs,
    required String triggerReason,
  }) {
    final mac = device.mac.toUpperCase();
    final nowLocal = DateTime.fromMillisecondsSinceEpoch(nowMs).toLocal();
    final currentHour = nowLocal.hour;
    final todayKey = _dayKey(nowLocal);

    // Look back over the previous 14 days (strictly excluding today)
    final lookbackStart = nowMs - const Duration(days: 14).inMilliseconds;
    final lookbackEnd = nowMs - const Duration(hours: 2).inMilliseconds;
    if (lookbackEnd <= lookbackStart) return null;

    // Always-on 24/7 devices (NAS, IoT sensors, repeaters, cameras) have high
    // presence uptime across all hours -> never flag them as unusual hour.
    final uptimeStart = max(lookbackStart, device.firstSeenMs);
    if (lookbackEnd > uptimeStart) {
      final timeline = db.getPresenceTimeline(
        mac,
        sinceMs: uptimeStart,
        untilMs: lookbackEnd,
      );
      if (timeline.uptimePercent >= 80.0) {
        return null;
      }
    }

    final bwSamples = db.getRawBandwidthWindow(
      mac,
      sinceMs: lookbackStart,
      untilMs: lookbackEnd,
    );
    final presence = db.getPresenceTransitions(
      mac,
      sinceMs: lookbackStart,
      untilMs: lookbackEnd,
    );

    // Track distinct past days where the device was observed at all, and which
    // hours (0..23) had activity on those days.
    final observedDays = <String>{};
    final activeDays = <String>{};
    final activeHoursByDay = <int, Set<String>>{};

    for (final s in bwSamples) {
      final dt = DateTime.fromMillisecondsSinceEpoch(s.tsMs).toLocal();
      final dk = _dayKey(dt);
      if (dk == todayKey) continue;
      observedDays.add(dk);
      if ((s.rxBps + s.txBps) >= 10 * 1024) {
        activeDays.add(dk);
        activeHoursByDay.putIfAbsent(dt.hour, () => <String>{}).add(dk);
      }
    }

    for (final p in presence) {
      final dt = DateTime.fromMillisecondsSinceEpoch(p.tsMs).toLocal();
      final dk = _dayKey(dt);
      if (dk == todayKey) continue;
      observedDays.add(dk);
      if (p.online) {
        activeDays.add(dk);
        activeHoursByDay.putIfAbsent(dt.hour, () => <String>{}).add(dk);
      }
    }

    final requiredDays = max(3, (_config.learningHours / 24).ceil());
    if (observedDays.length < requiredDays || activeDays.length < requiredDays) {
      return null;
    }

    // Require device to have been active at other hours (not permanently silent)
    final activeHoursCount = activeHoursByDay.length;
    if (activeHoursCount == 0 || activeHoursCount >= 20) {
      return null;
    }

    // Check [currentHour - 1, currentHour, currentHour + 1] dead window
    final prevHour = (currentHour + 23) % 24;
    final nextHour = (currentHour + 1) % 24;
    final daysActiveNearHour = <String>{
      ...?activeHoursByDay[prevHour],
      ...?activeHoursByDay[currentHour],
      ...?activeHoursByDay[nextHour],
    };

    if (daysActiveNearHour.isNotEmpty) return null;

    final hh = currentHour.toString().padLeft(2, '0');
    final mm = nowLocal.minute.toString().padLeft(2, '0');
    return DetectedAnomalyCandidate(
      type: AnomalyType.unusualHourActivity,
      severity: device.trust == DeviceTrust.unknown
          ? AnomalySeverity.critical
          : AnomalySeverity.warning,
      title: 'Activité nocturne / horaire inhabituel sur ${device.name} ($hh:$mm)',
      description:
          '$triggerReason à $hh:$mm alors que ${device.name} n\'a jamais montré d\'activité entre ${prevHour.toString().padLeft(2, '0')}h et ${((nextHour + 1) % 24).toString().padLeft(2, '0')}h sur les ${observedDays.length} derniers jours observés.',
      metrics: {
        'Heure observée': '$hh:$mm',
        'Plage habituellement inactive':
            '${prevHour.toString().padLeft(2, '0')}h–${((nextHour + 1) % 24).toString().padLeft(2, '0')}h',
        'Jours d\'historique': observedDays.length,
        'Heures habituellement actives': '$activeHoursCount / 24h',
      },
    );
  }

  // ---------------------------------------------------------------------------
  // 3. IPv4 DHCP CHURN (IGNORES NORMAL IPv6 SLAAC ROTATION)
  // ---------------------------------------------------------------------------

  DeviceAnomaly? evaluateIpv4Observed(
    MonitorDatabase db,
    ServerDevice device,
    String ip, {
    int? nowMs,
  }) {
    final ts = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final mac = device.mac.toUpperCase();
    if (_isExcluded(mac)) return null;

    final trimmed = ip.trim();
    if (!ipv4Regex.hasMatch(trimmed)) return null;

    const windowMs = 60 * 60 * 1000; // 1 hour
    final list = _ipv4History.putIfAbsent(mac, () => <({int tsMs, String ip})>[]);
    list.removeWhere((e) => (ts - e.tsMs) > windowMs);

    if (list.isEmpty || list.last.ip != trimmed) {
      list.add((tsMs: ts, ip: trimmed));
    }

    final distinctIps = list.map((e) => e.ip).toSet();
    final minDistinct = switch (_config.sensitivity) {
      'high' => 3,
      'low' => 5,
      _ => 3,
    };

    if (distinctIps.length < minDistinct) return null;

    final cand = DetectedAnomalyCandidate(
      type: AnomalyType.ipv4Churn,
      severity: distinctIps.length >= 5
          ? AnomalySeverity.critical
          : AnomalySeverity.warning,
      title: 'Changements d\'IPv4 répétés sur ${device.name}',
      description:
          '${device.name} ($mac) a reçu ${distinctIps.length} adresses IPv4 distinctes au cours de la dernière heure (${distinctIps.join(", ")}).',
      metrics: {
        'IPv4 distinctes (1h)': distinctIps.length,
        'Adresses observées': distinctIps.join(', '),
        'Dernière IPv4': trimmed,
      },
    );
    return _persistIfAllowed(db, device, cand, ts);
  }

  // ---------------------------------------------------------------------------
  // 4. PACKET ERROR BURSTS (FROM LIVEBOX Statistics EVENTS)
  // ---------------------------------------------------------------------------

  DeviceAnomaly? evaluatePacketErrors(
    MonitorDatabase db,
    ServerDevice device, {
    required int deltaRxErrors,
    required int deltaTxErrors,
    int? nowMs,
  }) {
    final int totalDelta = max<int>(0, deltaRxErrors) + max<int>(0, deltaTxErrors);
    if (totalDelta <= 0) return null;

    final ts = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final mac = device.mac.toUpperCase();
    if (_isExcluded(mac)) return null;

    const windowMs = 10 * 60 * 1000; // 10 minutes
    final list = _packetErrorWindow.putIfAbsent(
      mac,
      () => <({int tsMs, int errors})>[],
    );
    list.removeWhere((e) => (ts - e.tsMs) > windowMs);
    list.add((tsMs: ts, errors: totalDelta));

    final sumErrors = list.fold<int>(0, (acc, e) => acc + e.errors);
    final threshold = switch (_config.sensitivity) {
      'high' => 25,
      'low' => 150,
      _ => 50,
    };

    if (sumErrors < threshold) return null;

    final cand = DetectedAnomalyCandidate(
      type: AnomalyType.packetErrors,
      severity: sumErrors >= threshold * 4
          ? AnomalySeverity.critical
          : AnomalySeverity.warning,
      title: 'Rafale d\'erreurs réseau sur ${device.name}',
      description:
          '${device.name} a cumulé $sumErrors erreurs de paquets (Rx/Tx) sur les 10 dernières minutes (dernier delta : Rx=$deltaRxErrors, Tx=$deltaTxErrors).',
      metrics: {
        'Erreurs cumulées (10 min)': sumErrors,
        'Dernier delta Rx/Tx': '$deltaRxErrors / $deltaTxErrors',
        'Seuil d\'alerte': threshold,
      },
    );
    return _persistIfAllowed(db, device, cand, ts);
  }

  // ---------------------------------------------------------------------------
  // 5. WI-FI SIGNAL (RSSI) SUDDEN DEGRADATION
  // ---------------------------------------------------------------------------

  DeviceAnomaly? evaluateRssiObserved(
    MonitorDatabase db,
    ServerDevice device,
    int rssi, {
    int? nowMs,
  }) {
    if (rssi >= 0 || rssi < -115) return null; // Ignore invalid/sentinel RSSI
    final ts = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final mac = device.mac.toUpperCase();
    if (_isExcluded(mac)) return null;

    final history = _rssiHistory.putIfAbsent(mac, () => <int>[]);
    if (history.length >= 10) {
      final sorted = List<int>.from(history)..sort();
      final baselineRssi = sorted[sorted.length ~/ 2];
      final dropDbm = baselineRssi - rssi;
      final dropThreshold = switch (_config.sensitivity) {
        'high' => 14,
        'low' => 24,
        _ => 18,
      };
      if (dropDbm >= dropThreshold && rssi <= -78) {
        final streak = (_consecutiveRssiDrops[mac] ?? 0) + 1;
        _consecutiveRssiDrops[mac] = streak;
        if (streak >= 2) {
          final cand = DetectedAnomalyCandidate(
            type: AnomalyType.signalDegradation,
            severity: rssi <= -88 ? AnomalySeverity.critical : AnomalySeverity.warning,
            title: 'Chute brutale du signal Wi-Fi sur ${device.name}',
            description:
                'Le signal Wi-Fi de ${device.name} a chuté à $rssi dBm (soit -$dropDbm dBm par rapport à sa médiane habituelle de $baselineRssi dBm).',
            metrics: {
              'Signal observé': '$rssi dBm',
              'Médiane habituelle': '$baselineRssi dBm',
              'Chute': '-$dropDbm dBm',
            },
          );
          return _persistIfAllowed(db, device, cand, ts);
        }
        return null;
      } else {
        _consecutiveRssiDrops[mac] = 0;
      }
    }

    history.add(rssi);
    if (history.length > 30) {
      history.removeAt(0);
    }
    return null;
  }

  // ---------------------------------------------------------------------------
  // HELPERS
  // ---------------------------------------------------------------------------

  static int? _maxNullable(int? a, int? b) {
    if (a == null) return b;
    if (b == null) return a;
    return a >= b ? a : b;
  }

  static double _percentile(List<double> sorted, double p) {
    if (sorted.isEmpty) return 0;
    final idx = ((sorted.length - 1) * p).round().clamp(0, sorted.length - 1);
    return sorted[idx];
  }

  static String _dayKey(DateTime dt) =>
      '${dt.year}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')}';

  static String _fmtBytesRate(double bps) {
    if (bps >= 1e9) return '${(bps / 1e9).toStringAsFixed(2)} Go/s';
    if (bps >= 1e6) return '${(bps / 1e6).toStringAsFixed(2)} Mo/s';
    if (bps >= 1e3) return '${(bps / 1e3).toStringAsFixed(1)} Ko/s';
    return '${bps.round()} o/s';
  }

  static String _fmtBitRate(double bps) {
    final bits = bps * 8;
    if (bits >= 1e9) return '${(bits / 1e9).toStringAsFixed(2)} Gbps';
    if (bits >= 1e6) return '${(bits / 1e6).toStringAsFixed(2)} Mbps';
    if (bits >= 1e3) return '${(bits / 1e3).toStringAsFixed(1)} Kbps';
    return '${bits.round()} bps';
  }
}
