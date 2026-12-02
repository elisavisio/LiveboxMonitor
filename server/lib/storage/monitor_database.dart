import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqlite3/open.dart' as sqlite_open;
import 'package:sqlite3/sqlite3.dart';

import '../models/server_models.dart';

/// Persistent, lightweight SQLite storage for Livebox devices, known/unknown
/// tags, presence history, per-device bandwidth time-series, event log,
/// and behavioral anomaly alerts.
class MonitorDatabase {
  final Database _db;
  static bool _loaderConfigured = false;

  MonitorDatabase._(this._db);

  static void _ensureLinuxSqliteLoader() {
    if (_loaderConfigured || !Platform.isLinux) return;
    _loaderConfigured = true;
    sqlite_open.open.overrideFor(sqlite_open.OperatingSystem.linux, () {
      for (final candidate in const [
        'libsqlite3.so.0',
        'libsqlite3.so',
        '/usr/lib/x86_64-linux-gnu/libsqlite3.so.0',
        '/usr/lib/aarch64-linux-gnu/libsqlite3.so.0',
      ]) {
        try {
          return DynamicLibrary.open(candidate);
        } catch (_) {}
      }
      return DynamicLibrary.open('libsqlite3.so');
    });
  }

  static MonitorDatabase open({required String dataDir}) {
    _ensureLinuxSqliteLoader();
    Directory(dataDir).createSync(recursive: true);
    final dbPath = p.join(dataDir, 'livebox_monitor.db');
    final db = sqlite3.open(dbPath);
    db.execute('PRAGMA journal_mode = WAL;');
    db.execute('PRAGMA synchronous = NORMAL;');
    final instance = MonitorDatabase._(db);
    instance._migrate();
    return instance;
  }

  static MonitorDatabase openInMemory() {
    _ensureLinuxSqliteLoader();
    final db = sqlite3.openInMemory();
    final instance = MonitorDatabase._(db);
    instance._migrate();
    return instance;
  }

  void _migrate() {
    _db.execute('''
      CREATE TABLE IF NOT EXISTS devices (
        mac TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        note TEXT NOT NULL DEFAULT '',
        vendor TEXT NOT NULL DEFAULT '',
        device_type TEXT NOT NULL DEFAULT 'Unknown',
        ip_address TEXT NOT NULL DEFAULT '',
        ipv6_address TEXT NOT NULL DEFAULT '',
        active INTEGER NOT NULL DEFAULT 0,
        link_type TEXT NOT NULL DEFAULT 'eth',
        interface_name TEXT NOT NULL DEFAULT '',
        parent_node_id TEXT NOT NULL DEFAULT 'LIVEBOX',
        rssi INTEGER,
        link_speed_mbps INTEGER,
        rx_bytes INTEGER NOT NULL DEFAULT 0,
        tx_bytes INTEGER NOT NULL DEFAULT 0,
        rx_bps REAL NOT NULL DEFAULT 0,
        tx_bps REAL NOT NULL DEFAULT 0,
        trust TEXT NOT NULL DEFAULT 'unknown',
        first_seen_ms INTEGER NOT NULL,
        last_seen_ms INTEGER NOT NULL,
        last_changed_ms INTEGER NOT NULL
      );

      CREATE TABLE IF NOT EXISTS presence_history (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        mac TEXT NOT NULL,
        ts_ms INTEGER NOT NULL,
        online INTEGER NOT NULL
      );
      CREATE INDEX IF NOT EXISTS idx_presence_mac_ts
        ON presence_history(mac, ts_ms);

      CREATE TABLE IF NOT EXISTS bandwidth_samples (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        mac TEXT NOT NULL,
        ts_ms INTEGER NOT NULL,
        rx_bps REAL NOT NULL,
        tx_bps REAL NOT NULL,
        rx_bytes INTEGER NOT NULL,
        tx_bytes INTEGER NOT NULL
      );
      CREATE INDEX IF NOT EXISTS idx_bw_mac_ts
        ON bandwidth_samples(mac, ts_ms);
      CREATE INDEX IF NOT EXISTS idx_bw_ts
        ON bandwidth_samples(ts_ms);

      CREATE TABLE IF NOT EXISTS events (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        ts_ms INTEGER NOT NULL,
        mac TEXT NOT NULL,
        device_name TEXT NOT NULL,
        reason TEXT NOT NULL,
        summary TEXT NOT NULL,
        raw_json TEXT NOT NULL
      );
      CREATE INDEX IF NOT EXISTS idx_events_ts ON events(ts_ms DESC);
      CREATE INDEX IF NOT EXISTS idx_events_reason_ts ON events(reason, ts_ms DESC);

      CREATE TABLE IF NOT EXISTS anomalies (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        ts_ms INTEGER NOT NULL,
        mac TEXT NOT NULL,
        device_name TEXT NOT NULL,
        type TEXT NOT NULL,
        severity TEXT NOT NULL,
        title TEXT NOT NULL,
        description TEXT NOT NULL,
        metrics_json TEXT NOT NULL DEFAULT '{}',
        email_sent INTEGER NOT NULL DEFAULT 0,
        acknowledged INTEGER NOT NULL DEFAULT 0
      );
      CREATE INDEX IF NOT EXISTS idx_anomalies_ts
        ON anomalies(ts_ms DESC);
      CREATE INDEX IF NOT EXISTS idx_anomalies_mac_type_ts
        ON anomalies(mac, type, ts_ms DESC);

      CREATE TABLE IF NOT EXISTS kv_settings (
        key TEXT PRIMARY KEY,
        value TEXT NOT NULL
      );
    ''');
  }

  void close() => _db.dispose();

  void runInTransaction(void Function() action) {
    _db.execute('BEGIN');
    try {
      action();
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  ServerDevice _rowToDevice(Row r) => ServerDevice(
        mac: r['mac'] as String,
        name: r['name'] as String,
        note: (r['note'] as String?) ?? '',
        vendor: (r['vendor'] as String?) ?? '',
        deviceType: (r['device_type'] as String?) ?? 'Unknown',
        ipAddress: (r['ip_address'] as String?) ?? '',
        ipv6Address: (r['ipv6_address'] as String?) ?? '',
        active: (r['active'] as int) == 1,
        linkType: (r['link_type'] as String?) ?? 'eth',
        interfaceName: (r['interface_name'] as String?) ?? '',
        parentNodeId: (r['parent_node_id'] as String?) ?? 'LIVEBOX',
        rssi: r['rssi'] as int?,
        linkSpeedMbps: r['link_speed_mbps'] as int?,
        rxBytes: (r['rx_bytes'] as int?) ?? 0,
        txBytes: (r['tx_bytes'] as int?) ?? 0,
        rxBytesPerSec: (r['rx_bps'] as num?)?.toDouble() ?? 0.0,
        txBytesPerSec: (r['tx_bps'] as num?)?.toDouble() ?? 0.0,
        trust: DeviceTrust.fromString(r['trust'] as String?),
        firstSeenMs: r['first_seen_ms'] as int,
        lastSeenMs: r['last_seen_ms'] as int,
        lastChangedMs: r['last_changed_ms'] as int,
      );

  ServerDevice? getDevice(String mac) {
    final norm = mac.toUpperCase();
    final res = _db.select('SELECT * FROM devices WHERE mac = ?', [norm]);
    if (res.isEmpty) return null;
    return _rowToDevice(res.first);
  }

  List<ServerDevice> listDevices() {
    final res = _db.select('SELECT * FROM devices ORDER BY active DESC, name COLLATE NOCASE ASC');
    return res.map(_rowToDevice).toList();
  }

  /// Inserts or updates a device while preserving user-assigned `trust` and `note`.
  /// Returns `isNew = true` if this MAC was never seen before in the database.
  ({ServerDevice device, bool isNew, bool presenceChanged}) upsertDevice(
    ServerDevice incoming, {
    int? nowMs,
  }) {
    final ts = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final mac = incoming.mac.toUpperCase();
    final existing = getDevice(mac);

    if (existing == null) {
      final created = ServerDevice(
        mac: mac,
        name: incoming.name.isNotEmpty ? incoming.name : mac,
        note: incoming.note,
        vendor: incoming.vendor,
        deviceType: incoming.deviceType,
        ipAddress: incoming.ipAddress,
        ipv6Address: incoming.ipv6Address,
        active: incoming.active,
        linkType: incoming.linkType,
        interfaceName: incoming.interfaceName,
        parentNodeId: incoming.parentNodeId,
        rssi: incoming.rssi,
        linkSpeedMbps: incoming.linkSpeedMbps,
        rxBytes: incoming.rxBytes,
        txBytes: incoming.txBytes,
        rxBytesPerSec: incoming.rxBytesPerSec,
        txBytesPerSec: incoming.txBytesPerSec,
        trust: incoming.trust,
        firstSeenMs: incoming.firstSeenMs > 0 ? incoming.firstSeenMs : ts,
        lastSeenMs: ts,
        lastChangedMs: ts,
      );

      _db.execute(
        '''
        INSERT INTO devices (
          mac, name, note, vendor, device_type, ip_address, ipv6_address,
          active, link_type, interface_name, parent_node_id, rssi, link_speed_mbps,
          rx_bytes, tx_bytes, rx_bps, tx_bps, trust, first_seen_ms, last_seen_ms, last_changed_ms
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ''',
        [
          created.mac,
          created.name,
          created.note,
          created.vendor,
          created.deviceType,
          created.ipAddress,
          created.ipv6Address,
          created.active ? 1 : 0,
          created.linkType,
          created.interfaceName,
          created.parentNodeId,
          created.rssi,
          created.linkSpeedMbps,
          created.rxBytes,
          created.txBytes,
          created.rxBytesPerSec,
          created.txBytesPerSec,
          created.trust.name,
          created.firstSeenMs,
          created.lastSeenMs,
          created.lastChangedMs,
        ],
      );
      recordPresence(mac, created.active, ts);
      return (device: created, isNew: true, presenceChanged: true);
    }

    final presenceChanged = existing.active != incoming.active;
    final merged = existing.copyWith(
      name: incoming.name.isNotEmpty ? incoming.name : existing.name,
      vendor: incoming.vendor.isNotEmpty ? incoming.vendor : existing.vendor,
      deviceType: incoming.deviceType != 'Unknown' ? incoming.deviceType : existing.deviceType,
      ipAddress: incoming.ipAddress.isNotEmpty ? incoming.ipAddress : existing.ipAddress,
      ipv6Address: incoming.ipv6Address.isNotEmpty ? incoming.ipv6Address : existing.ipv6Address,
      active: incoming.active,
      linkType: incoming.linkType.isNotEmpty ? incoming.linkType : existing.linkType,
      interfaceName:
          incoming.interfaceName.isNotEmpty ? incoming.interfaceName : existing.interfaceName,
      parentNodeId:
          incoming.parentNodeId.isNotEmpty ? incoming.parentNodeId : existing.parentNodeId,
      rssi: incoming.rssi ?? existing.rssi,
      linkSpeedMbps: incoming.linkSpeedMbps ?? existing.linkSpeedMbps,
      rxBytes: incoming.rxBytes > 0 ? incoming.rxBytes : existing.rxBytes,
      txBytes: incoming.txBytes > 0 ? incoming.txBytes : existing.txBytes,
      rxBytesPerSec: incoming.rxBytesPerSec,
      txBytesPerSec: incoming.txBytesPerSec,
      lastSeenMs: incoming.active ? ts : existing.lastSeenMs,
      lastChangedMs: presenceChanged ? ts : existing.lastChangedMs,
    );

    _db.execute(
      '''
      UPDATE devices SET
        name = ?, vendor = ?, device_type = ?, ip_address = ?, ipv6_address = ?,
        active = ?, link_type = ?, interface_name = ?, parent_node_id = ?,
        rssi = ?, link_speed_mbps = ?, rx_bytes = ?, tx_bytes = ?,
        rx_bps = ?, tx_bps = ?, last_seen_ms = ?, last_changed_ms = ?
      WHERE mac = ?
      ''',
      [
        merged.name,
        merged.vendor,
        merged.deviceType,
        merged.ipAddress,
        merged.ipv6Address,
        merged.active ? 1 : 0,
        merged.linkType,
        merged.interfaceName,
        merged.parentNodeId,
        merged.rssi,
        merged.linkSpeedMbps,
        merged.rxBytes,
        merged.txBytes,
        merged.rxBytesPerSec,
        merged.txBytesPerSec,
        merged.lastSeenMs,
        merged.lastChangedMs,
        mac,
      ],
    );

    if (presenceChanged) {
      recordPresence(mac, merged.active, ts);
    }

    return (device: merged, isNew: false, presenceChanged: presenceChanged);
  }

  ServerDevice? setDeviceTrust(String mac, DeviceTrust trust, {String? note}) {
    final norm = mac.toUpperCase();
    final existing = getDevice(norm);
    if (existing == null) return null;
    final newNote = note ?? existing.note;
    _db.execute(
      'UPDATE devices SET trust = ?, note = ? WHERE mac = ?',
      [trust.name, newNote, norm],
    );
    return getDevice(norm);
  }

  void updateDeviceBandwidth({
    required String mac,
    required int rxBytes,
    required int txBytes,
    required double rxBytesPerSec,
    required double txBytesPerSec,
    int? tsMs,
  }) {
    final norm = mac.toUpperCase();
    final ts = tsMs ?? DateTime.now().millisecondsSinceEpoch;
    _db.execute(
      '''
      UPDATE devices
      SET rx_bytes = CASE WHEN ? > rx_bytes THEN ? ELSE rx_bytes END,
          tx_bytes = CASE WHEN ? > tx_bytes THEN ? ELSE tx_bytes END,
          rx_bps = ?, tx_bps = ?, last_seen_ms = ?
      WHERE mac = ?
      ''',
      [rxBytes, rxBytes, txBytes, txBytes, rxBytesPerSec, txBytesPerSec, ts, norm],
    );
    _db.execute(
      '''
      INSERT INTO bandwidth_samples (mac, ts_ms, rx_bps, tx_bps, rx_bytes, tx_bytes)
      VALUES (?, ?, ?, ?, ?, ?)
      ''',
      [norm, ts, rxBytesPerSec, txBytesPerSec, rxBytes, txBytes],
    );
  }

  void recordPresence(String mac, bool online, int tsMs) {
    _db.execute(
      'INSERT INTO presence_history (mac, ts_ms, online) VALUES (?, ?, ?)',
      [mac.toUpperCase(), tsMs, online ? 1 : 0],
    );
  }

  /// Computes continuous [PresenceSpan] intervals across `[sinceMs, nowMs]` plus uptime ratio.
  ({List<PresenceSpan> spans, double uptimePercent}) getPresenceTimeline(
    String mac, {
    required int sinceMs,
    int? untilMs,
  }) {
    final norm = mac.toUpperCase();
    final endMs = untilMs ?? DateTime.now().millisecondsSinceEpoch;
    final dev = getDevice(norm);

    // State immediately prior to `sinceMs`
    final prior = _db.select(
      'SELECT online FROM presence_history WHERE mac = ? AND ts_ms <= ? ORDER BY ts_ms DESC LIMIT 1',
      [norm, sinceMs],
    );
    bool currentOnline = prior.isNotEmpty
        ? (prior.first['online'] as int) == 1
        : (dev?.active ?? false);

    final rows = _db.select(
      'SELECT ts_ms, online FROM presence_history WHERE mac = ? AND ts_ms > ? AND ts_ms <= ? ORDER BY ts_ms ASC',
      [norm, sinceMs, endMs],
    );

    final spans = <PresenceSpan>[];
    int cursor = sinceMs;
    int onlineDurationMs = 0;

    for (final r in rows) {
      final ts = r['ts_ms'] as int;
      final nextOnline = (r['online'] as int) == 1;
      if (ts > cursor) {
        spans.add(PresenceSpan(startMs: cursor, endMs: ts, online: currentOnline));
        if (currentOnline) onlineDurationMs += ts - cursor;
        cursor = ts;
      }
      currentOnline = nextOnline;
    }

    if (endMs > cursor) {
      spans.add(PresenceSpan(startMs: cursor, endMs: endMs, online: currentOnline));
      if (currentOnline) onlineDurationMs += endMs - cursor;
    }

    final totalMs = (endMs - sinceMs).clamp(1, 1 << 62);
    final pct = (onlineDurationMs / totalMs) * 100.0;
    return (spans: spans, uptimePercent: pct);
  }

  List<BandwidthPoint> getBandwidthHistory(
    String mac, {
    required int sinceMs,
    int maxPoints = 240,
  }) {
    final norm = mac.toUpperCase();
    final rows = _db.select(
      '''
      SELECT ts_ms, rx_bps, tx_bps, rx_bytes, tx_bytes
      FROM bandwidth_samples
      WHERE mac = ? AND ts_ms >= ?
      ORDER BY ts_ms ASC
      ''',
      [norm, sinceMs],
    );
    final all = rows
        .map((r) => BandwidthPoint(
              timestampMs: r['ts_ms'] as int,
              rxBytesPerSec: (r['rx_bps'] as num).toDouble(),
              txBytesPerSec: (r['tx_bps'] as num).toDouble(),
              rxBytes: r['rx_bytes'] as int,
              txBytes: r['tx_bytes'] as int,
            ))
        .toList();

    if (all.length <= maxPoints) return all;
    // Downsample evenly while preserving peaks
    final step = all.length / maxPoints;
    final out = <BandwidthPoint>[];
    for (int i = 0; i < maxPoints; i++) {
      final idx = (i * step).floor().clamp(0, all.length - 1);
      out.add(all[idx]);
    }
    return out;
  }

  static int _defaultBucketMsForSpan(int spanMs) {
    if (spanMs <= 3600 * 1000) return 60 * 1000; // 1h -> 1 min buckets
    if (spanMs <= 6 * 3600 * 1000) return 3 * 60 * 1000; // 6h -> 3 min buckets
    if (spanMs <= 24 * 3600 * 1000) return 10 * 60 * 1000; // 24h -> 10 min buckets
    return 60 * 60 * 1000; // 7d -> 1 hour buckets
  }

  /// Aggregates bandwidth consumed across all devices over `[sinceMs, untilMs]`.
  ///
  /// Within each time bucket, samples are averaged per MAC first (so frequent
  /// 5s Wi-Fi polls are not over-counted compared to 60s Ethernet statistics),
  /// then summed across all devices active in that bucket.
  List<BandwidthPoint> getTotalBandwidthHistory({
    required int sinceMs,
    int? untilMs,
    int? bucketMs,
    int maxPoints = 240,
  }) {
    final endMs = untilMs ?? DateTime.now().millisecondsSinceEpoch;
    final spanMs = (endMs - sinceMs).clamp(1, 1 << 62);
    final resolvedBucketMs =
        (bucketMs ?? _defaultBucketMsForSpan(spanMs)).clamp(1000, 86400 * 1000);

    final rows = _db.select(
      '''
      SELECT
        bucket_ts,
        SUM(avg_rx) AS total_rx_bps,
        SUM(avg_tx) AS total_tx_bps,
        SUM(max_rx_bytes) AS total_rx_bytes,
        SUM(max_tx_bytes) AS total_tx_bytes
      FROM (
        SELECT
          CAST((ts_ms / ?) * ? AS INTEGER) AS bucket_ts,
          mac,
          AVG(rx_bps) AS avg_rx,
          AVG(tx_bps) AS avg_tx,
          MAX(rx_bytes) AS max_rx_bytes,
          MAX(tx_bytes) AS max_tx_bytes
        FROM bandwidth_samples
        WHERE ts_ms >= ? AND ts_ms <= ?
        GROUP BY bucket_ts, mac
      )
      GROUP BY bucket_ts
      ORDER BY bucket_ts ASC
      ''',
      [resolvedBucketMs, resolvedBucketMs, sinceMs, endMs],
    );

    final all = rows
        .map((r) => BandwidthPoint(
              timestampMs: r['bucket_ts'] as int,
              rxBytesPerSec: (r['total_rx_bps'] as num).toDouble(),
              txBytesPerSec: (r['total_tx_bps'] as num).toDouble(),
              rxBytes: (r['total_rx_bytes'] as num).toInt(),
              txBytes: (r['total_tx_bytes'] as num).toInt(),
            ))
        .toList();

    if (all.length <= maxPoints) return all;
    final step = all.length / maxPoints;
    final out = <BandwidthPoint>[];
    for (int i = 0; i < maxPoints; i++) {
      final idx = (i * step).floor().clamp(0, all.length - 1);
      out.add(all[idx]);
    }
    return out;
  }

  /// Counts distinct devices that reported bandwidth samples in `[sinceMs, untilMs]`.
  int countBandwidthDevices({
    required int sinceMs,
    int? untilMs,
  }) {
    final endMs = untilMs ?? DateTime.now().millisecondsSinceEpoch;
    final rows = _db.select(
      'SELECT COUNT(DISTINCT mac) AS cnt FROM bandwidth_samples WHERE ts_ms >= ? AND ts_ms <= ?',
      [sinceMs, endMs],
    );
    return rows.isEmpty ? 0 : (rows.first['cnt'] as int);
  }

  MonitorEvent insertEvent({
    required String deviceMac,
    required String deviceName,
    required String reason,
    required String summary,
    required String rawJson,
    int? tsMs,
  }) {
    final ts = tsMs ?? DateTime.now().millisecondsSinceEpoch;
    _db.execute(
      '''
      INSERT INTO events (ts_ms, mac, device_name, reason, summary, raw_json)
      VALUES (?, ?, ?, ?, ?, ?)
      ''',
      [ts, deviceMac.toUpperCase(), deviceName, reason, summary, rawJson],
    );
    final id = _db.lastInsertRowId;
    return MonitorEvent(
      id: id,
      timestampMs: ts,
      deviceMac: deviceMac.toUpperCase(),
      deviceName: deviceName,
      reason: reason,
      summary: summary,
      rawJson: rawJson,
    );
  }

  List<MonitorEvent> listEvents({int limit = 150, String? mac}) {
    final rows = mac != null && mac.isNotEmpty
        ? _db.select(
            'SELECT * FROM events WHERE mac = ? ORDER BY ts_ms DESC LIMIT ?',
            [mac.toUpperCase(), limit],
          )
        : _db.select(
            'SELECT * FROM events ORDER BY ts_ms DESC LIMIT ?',
            [limit],
          );
    return rows
        .map((r) => MonitorEvent(
              id: r['id'] as int,
              timestampMs: r['ts_ms'] as int,
              deviceMac: r['mac'] as String,
              deviceName: r['device_name'] as String,
              reason: r['reason'] as String,
              summary: r['summary'] as String,
              rawJson: r['raw_json'] as String,
            ))
        .toList();
  }

  // ---------------------------------------------------------------------------
  // BASELINE QUERIES & ANOMALY STORAGE
  // ---------------------------------------------------------------------------

  /// Returns raw bandwidth samples in `[sinceMs, untilMs]` for statistical baseline
  /// analysis (e.g. median / p95 / MAD).
  List<({int tsMs, double rxBps, double txBps})> getRawBandwidthWindow(
    String mac, {
    required int sinceMs,
    required int untilMs,
  }) {
    final norm = mac.toUpperCase();
    final rows = _db.select(
      '''
      SELECT ts_ms, rx_bps, tx_bps
      FROM bandwidth_samples
      WHERE mac = ? AND ts_ms >= ? AND ts_ms <= ?
      ORDER BY ts_ms ASC
      ''',
      [norm, sinceMs, untilMs],
    );
    return rows
        .map((r) => (
              tsMs: r['ts_ms'] as int,
              rxBps: (r['rx_bps'] as num).toDouble(),
              txBps: (r['tx_bps'] as num).toDouble(),
            ))
        .toList();
  }

  /// Returns ordered presence transitions in `[sinceMs, untilMs]`.
  List<({int tsMs, bool online})> getPresenceTransitions(
    String mac, {
    required int sinceMs,
    required int untilMs,
  }) {
    final norm = mac.toUpperCase();
    final rows = _db.select(
      '''
      SELECT ts_ms, online
      FROM presence_history
      WHERE mac = ? AND ts_ms >= ? AND ts_ms <= ?
      ORDER BY ts_ms ASC
      ''',
      [norm, sinceMs, untilMs],
    );
    return rows
        .map((r) => (
              tsMs: r['ts_ms'] as int,
              online: (r['online'] as int) == 1,
            ))
        .toList();
  }

  /// Returns the latest known presence state strictly before [beforeMs], or null.
  bool? getPriorPresenceState(String mac, {required int beforeMs}) {
    final norm = mac.toUpperCase();
    final rows = _db.select(
      '''
      SELECT online FROM presence_history
      WHERE mac = ? AND ts_ms < ?
      ORDER BY ts_ms DESC LIMIT 1
      ''',
      [norm, beforeMs],
    );
    if (rows.isEmpty) return null;
    return (rows.first['online'] as int) == 1;
  }

  DeviceAnomaly _rowToAnomaly(Row r) {
    Map<String, dynamic> metrics = const {};
    try {
      final decoded = jsonDecode((r['metrics_json'] as String?) ?? '{}');
      if (decoded is Map) {
        metrics = Map<String, dynamic>.from(decoded);
      }
    } catch (_) {}
    return DeviceAnomaly(
      id: r['id'] as int,
      timestampMs: r['ts_ms'] as int,
      deviceMac: r['mac'] as String,
      deviceName: r['device_name'] as String,
      type: AnomalyType.fromString(r['type'] as String?),
      severity: AnomalySeverity.fromString(r['severity'] as String?),
      title: r['title'] as String,
      description: r['description'] as String,
      metrics: metrics,
      emailSent: (r['email_sent'] as int? ?? 0) == 1,
      acknowledged: (r['acknowledged'] as int? ?? 0) == 1,
    );
  }

  DeviceAnomaly insertAnomaly({
    required String deviceMac,
    required String deviceName,
    required AnomalyType type,
    required AnomalySeverity severity,
    required String title,
    required String description,
    Map<String, dynamic> metrics = const {},
    bool emailSent = false,
    int? tsMs,
  }) {
    final ts = tsMs ?? DateTime.now().millisecondsSinceEpoch;
    final norm = deviceMac.toUpperCase();
    _db.execute(
      '''
      INSERT INTO anomalies (
        ts_ms, mac, device_name, type, severity, title, description, metrics_json, email_sent, acknowledged
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0)
      ''',
      [
        ts,
        norm,
        deviceName,
        type.name,
        severity.name,
        title,
        description,
        jsonEncode(metrics),
        emailSent ? 1 : 0,
      ],
    );
    final id = _db.lastInsertRowId;
    return DeviceAnomaly(
      id: id,
      timestampMs: ts,
      deviceMac: norm,
      deviceName: deviceName,
      type: type,
      severity: severity,
      title: title,
      description: description,
      metrics: metrics,
      emailSent: emailSent,
      acknowledged: false,
    );
  }

  void markAnomalyEmailSent(int id) {
    _db.execute('UPDATE anomalies SET email_sent = 1 WHERE id = ?', [id]);
  }

  List<DeviceAnomaly> listAnomalies({
    int limit = 100,
    String? mac,
    bool unacknowledgedOnly = false,
  }) {
    final where = <String>[];
    final args = <Object?>[];
    if (mac != null && mac.isNotEmpty) {
      where.add('mac = ?');
      args.add(mac.toUpperCase());
    }
    if (unacknowledgedOnly) {
      where.add('acknowledged = 0');
    }
    final whereSql = where.isEmpty ? '' : 'WHERE ${where.join(' AND ')}';
    args.add(limit);
    final rows = _db.select(
      'SELECT * FROM anomalies $whereSql ORDER BY ts_ms DESC LIMIT ?',
      args,
    );
    return rows.map(_rowToAnomaly).toList();
  }

  int countUnacknowledgedAnomalies() {
    final rows = _db.select(
      'SELECT COUNT(*) AS cnt FROM anomalies WHERE acknowledged = 0',
    );
    return rows.isEmpty ? 0 : (rows.first['cnt'] as int);
  }

  bool acknowledgeAnomaly(int id) {
    _db.execute('UPDATE anomalies SET acknowledged = 1 WHERE id = ?', [id]);
    return _db.updatedRows > 0;
  }

  int acknowledgeAllAnomalies() {
    _db.execute('UPDATE anomalies SET acknowledged = 1 WHERE acknowledged = 0');
    return _db.updatedRows;
  }

  /// Timestamp (ms) of the last anomaly of [type] recorded for [mac].
  int? getLastAnomalyMs(String mac, AnomalyType type) {
    final rows = _db.select(
      '''
      SELECT ts_ms FROM anomalies
      WHERE mac = ? AND type = ?
      ORDER BY ts_ms DESC LIMIT 1
      ''',
      [mac.toUpperCase(), type.name],
    );
    return rows.isEmpty ? null : (rows.first['ts_ms'] as int);
  }

  /// Timestamp (ms) of the last anomaly email actually sent for `(mac, type)`.
  /// Used to enforce the persistent email cooldown (default 2h) across restarts.
  int? getLastAnomalyEmailMs(String mac, AnomalyType type) {
    final rows = _db.select(
      '''
      SELECT ts_ms FROM anomalies
      WHERE mac = ? AND type = ? AND email_sent = 1
      ORDER BY ts_ms DESC LIMIT 1
      ''',
      [mac.toUpperCase(), type.name],
    );
    return rows.isEmpty ? null : (rows.first['ts_ms'] as int);
  }

  AnomalyConfig loadAnomalyConfig() {
    final rows = _db.select(
      'SELECT value FROM kv_settings WHERE key = ?',
      ['anomaly_config'],
    );
    if (rows.isEmpty) return const AnomalyConfig();
    try {
      final decoded = jsonDecode(rows.first['value'] as String);
      if (decoded is Map<String, dynamic>) {
        return AnomalyConfig.fromJson(decoded);
      }
      if (decoded is Map) {
        return AnomalyConfig.fromJson(Map<String, dynamic>.from(decoded));
      }
    } catch (_) {}
    return const AnomalyConfig();
  }

  void saveAnomalyConfig(AnomalyConfig config) {
    _db.execute(
      '''
      INSERT INTO kv_settings (key, value) VALUES (?, ?)
      ON CONFLICT(key) DO UPDATE SET value = excluded.value
      ''',
      ['anomaly_config', jsonEncode(config.toJson())],
    );
  }

  /// Keeps SQLite compact using differential retention:
  /// - `bandwidth_samples`: [retentionDays] (default 14 days for robust baselines)
  /// - Verbose telemetry events (`Statistics`, `HomeLan`): last 2 000 rows / 48h
  /// - Meaningful lifecycle/security events: 30 days (capped at 20 000 rows)
  /// - `presence_history` & `anomalies`: 90 days
  void pruneOldHistory({
    int retentionDays = 14,
    int? nowMs,
  }) {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final bwCutoff = now - Duration(days: retentionDays).inMilliseconds;
    final telemetryCutoff = now - const Duration(hours: 48).inMilliseconds;
    final eventCutoff = now - const Duration(days: 30).inMilliseconds;
    final longCutoff = now - const Duration(days: 90).inMilliseconds;

    _db.execute('DELETE FROM bandwidth_samples WHERE ts_ms < ?', [bwCutoff]);

    // Scrub legacy impossible counter-reset artifacts (e.g. 859 MB/s = 2^32 / 5s)
    _db.execute(
      '''
      DELETE FROM bandwidth_samples
      WHERE rx_bps > 1250000000 OR tx_bps > 1250000000
         OR ((rx_bps > 400000000 OR tx_bps > 400000000)
             AND mac IN (SELECT mac FROM devices WHERE link_type != 'eth'))
      ''',
    );

    // Verbose telemetry events (Statistics / HomeLan) are capped aggressively so
    // they do not evict meaningful device state/security events.
    _db.execute(
      '''
      DELETE FROM events
      WHERE reason IN ('Statistics', 'HomeLan')
        AND (
          ts_ms < ?
          OR id NOT IN (
            SELECT id FROM events
            WHERE reason IN ('Statistics', 'HomeLan')
            ORDER BY ts_ms DESC LIMIT 2000
          )
        )
      ''',
      [telemetryCutoff],
    );

    // Meaningful events kept for 30 days (up to 20 000 rows).
    _db.execute(
      '''
      DELETE FROM events
      WHERE reason NOT IN ('Statistics', 'HomeLan')
        AND (
          ts_ms < ?
          OR id NOT IN (
            SELECT id FROM events
            WHERE reason NOT IN ('Statistics', 'HomeLan')
            ORDER BY ts_ms DESC LIMIT 20000
          )
        )
      ''',
      [eventCutoff],
    );

    _db.execute('DELETE FROM presence_history WHERE ts_ms < ?', [longCutoff]);
    _db.execute(
      '''
      DELETE FROM anomalies
      WHERE ts_ms < ?
         OR id NOT IN (SELECT id FROM anomalies ORDER BY ts_ms DESC LIMIT 5000)
      ''',
      [longCutoff],
    );
  }

  /// Removes demo/simulated device records (e.g. left over from an earlier run
  /// in Demo Mode) from all tables while preserving real Livebox devices.
  int purgeDemoArtifacts(List<String> demoMacs, {String? simulatedPrefix}) {
    int removed = 0;
    for (final rawMac in demoMacs) {
      final mac = rawMac.toUpperCase();
      final existed = getDevice(mac) != null;
      _db.execute('DELETE FROM devices WHERE mac = ?', [mac]);
      _db.execute('DELETE FROM presence_history WHERE mac = ?', [mac]);
      _db.execute('DELETE FROM bandwidth_samples WHERE mac = ?', [mac]);
      _db.execute('DELETE FROM events WHERE mac = ?', [mac]);
      _db.execute('DELETE FROM anomalies WHERE mac = ?', [mac]);
      if (existed) removed++;
    }
    if (simulatedPrefix != null && simulatedPrefix.isNotEmpty) {
      final pattern = '${simulatedPrefix.toUpperCase()}%';
      final rows = _db.select(
        'SELECT mac FROM devices WHERE mac LIKE ?',
        [pattern],
      );
      removed += rows.length;
      _db.execute('DELETE FROM devices WHERE mac LIKE ?', [pattern]);
      _db.execute('DELETE FROM presence_history WHERE mac LIKE ?', [pattern]);
      _db.execute('DELETE FROM bandwidth_samples WHERE mac LIKE ?', [pattern]);
      _db.execute('DELETE FROM events WHERE mac LIKE ?', [pattern]);
      _db.execute('DELETE FROM anomalies WHERE mac LIKE ?', [pattern]);
    }
    return removed;
  }
}
