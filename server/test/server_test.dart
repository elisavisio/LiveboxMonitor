import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:livebox_client/livebox_client.dart';
import 'package:livebox_monitor_server/models/server_models.dart';
import 'package:livebox_monitor_server/services/anomaly_detector.dart';
import 'package:livebox_monitor_server/services/email_notifier.dart';
import 'package:livebox_monitor_server/services/livebox_monitor_service.dart';
import 'package:livebox_monitor_server/storage/monitor_database.dart';
import 'package:livebox_monitor_server/storage/secret_vault.dart';
import 'package:livebox_monitor_server/utils/base_path.dart';
import 'package:mailer/mailer.dart';
import 'package:mailer/smtp_server.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:test/test.dart';

void main() {
  group('ReadOnlyLiveboxClient strict read-only guard', () {
    final session = LiveboxSession('http://127.0.0.1:9/');
    final client = ReadOnlyLiveboxClient(session);

    for (final forbidden in const [
      'set',
      'setName',
      'reboot',
      'reset',
      'destroyDevice',
      'setPortForwarding',
      'deletePortForwarding',
      'sendWakeOnLan',
      'addRule',
    ]) {
      test('blocks write method "$forbidden" with UnsupportedError', () {
        expect(
          () => client.readOnlyCall('NMC', method: forbidden),
          throwsA(isA<UnsupportedError>()),
        );
        expect(
          () => client.readOnlyCallRaw('NMC', method: forbidden),
          throwsA(isA<UnsupportedError>()),
        );
      });
    }

    test('allowlist contains only read-only methods', () {
      for (final m in ReadOnlyLiveboxClient.allowedReadOnlyMethods) {
        expect(m.startsWith('set'), isFalse);
        expect(m.startsWith('delete'), isFalse);
        expect(m, isNot('reboot'));
        expect(m, isNot('reset'));
      }
    });
  });

  group('SecretVault AES-256-GCM encryption', () {
    late Directory tmpDir;

    setUp(() {
      tmpDir = Directory.systemTemp.createTempSync('lbm_vault_test_');
    });

    tearDown(() {
      if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
    });

    test('encrypts and decrypts Livebox & SMTP credentials without plaintext on disk',
        () async {
      const secretLbPass = 'SuperSecretLivebox#2026!';
      const secretSmtpPass = 'SmtpUltraSecret#99!';

      final vault = SecretVault(
        dataDir: tmpDir.path,
        explicitKey: 'unit-test-master-key-256bit',
      );
      await vault.initialize();

      await vault.saveLiveboxCredentials(
        const LiveboxCredentials(
          url: 'http://192.168.1.1/',
          username: 'admin',
          password: secretLbPass,
          demoMode: false,
        ),
      );
      await vault.saveSmtpConfig(
        const SmtpConfig(
          enabled: true,
          host: 'smtp.example.org',
          port: 587,
          username: 'alerts@example.org',
          password: secretSmtpPass,
          fromAddress: 'alerts@example.org',
          toAddresses: 'owner@example.org',
        ),
      );

      final rawDisk = File(vault.vaultPath).readAsStringSync();
      expect(rawDisk, isNot(contains(secretLbPass)));
      expect(rawDisk, isNot(contains(secretSmtpPass)));
      expect(rawDisk, contains('AES-256-GCM'));

      // Re-open with a fresh vault instance using the same master key
      final reopened = SecretVault(
        dataDir: tmpDir.path,
        explicitKey: 'unit-test-master-key-256bit',
      );
      final loadedLb = await reopened.loadLiveboxCredentials();
      final loadedSmtp = await reopened.loadSmtpConfig();

      expect(loadedLb?.password, equals(secretLbPass));
      expect(loadedLb?.url, equals('http://192.168.1.1/'));
      expect(loadedSmtp.password, equals(secretSmtpPass));
      expect(loadedSmtp.toAddresses, equals('owner@example.org'));
    });
  });

  group('MonitorDatabase SQLite persistence', () {
    late MonitorDatabase db;

    setUp(() {
      db = MonitorDatabase.openInMemory();
    });

    tearDown(() {
      db.close();
    });

    test('tracks new devices, preserves known/unknown trust, presence & bandwidth', () {
      const t0 = 1700000000000;
      final incoming = ServerDevice(
        mac: 'aa:bb:cc:11:22:33',
        name: 'MacBook-Pro',
        vendor: 'Apple',
        deviceType: 'Computer',
        ipAddress: '192.168.1.25',
        active: true,
        linkType: 'wifi6',
        interfaceName: 'Wi-Fi 6 GHz',
        firstSeenMs: t0,
        lastSeenMs: t0,
        lastChangedMs: t0,
      );

      final first = db.upsertDevice(incoming, nowMs: t0);
      expect(first.isNew, isTrue);
      expect(first.device.mac, equals('AA:BB:CC:11:22:33'));
      expect(first.device.trust, equals(DeviceTrust.unknown));

      // Tag as known + note
      final tagged = db.setDeviceTrust(
        'aa:bb:cc:11:22:33',
        DeviceTrust.known,
        note: 'Poste principal',
      );
      expect(tagged?.trust, equals(DeviceTrust.known));
      expect(tagged?.note, equals('Poste principal'));

      // Subsequent Livebox update (default unknown) must NOT overwrite trust or note
      final second = db.upsertDevice(
        incoming.copyWith(active: false),
        nowMs: t0 + 3600000, // offline after 1h
      );
      expect(second.isNew, isFalse);
      expect(second.presenceChanged, isTrue);
      expect(second.device.trust, equals(DeviceTrust.known));
      expect(second.device.note, equals('Poste principal'));

      // Presence over 2h window (1h online, 1h offline => 50%)
      final timeline = db.getPresenceTimeline(
        'AA:BB:CC:11:22:33',
        sinceMs: t0,
        untilMs: t0 + 7200000,
      );
      expect(timeline.spans.length, equals(2));
      expect(timeline.uptimePercent, closeTo(50.0, 0.1));

      // Bandwidth samples
      db.updateDeviceBandwidth(
        mac: 'AA:BB:CC:11:22:33',
        rxBytes: 1000000,
        txBytes: 250000,
        rxBytesPerSec: 500000,
        txBytesPerSec: 125000,
        tsMs: t0 + 60000,
      );
      final bw = db.getBandwidthHistory('AA:BB:CC:11:22:33', sinceMs: t0);
      expect(bw.length, equals(1));
      expect(bw.first.rxBytesPerSec, equals(500000));
    });

    test('aggregates total bandwidth across all devices without over-counting fast polls', () {
      // Align t0 to a 1-minute boundary
      const bucket = 60000;
      const t0 = 1700000040000; // divisible by 60000

      // Device A (Wi-Fi): 3 samples in bucket 0 -> avg Rx = 2000, avg Tx = 400
      db.updateDeviceBandwidth(
        mac: 'AA:AA:AA:00:00:01',
        rxBytes: 10000,
        txBytes: 2000,
        rxBytesPerSec: 1000,
        txBytesPerSec: 200,
        tsMs: t0 + 5000,
      );
      db.updateDeviceBandwidth(
        mac: 'AA:AA:AA:00:00:01',
        rxBytes: 20000,
        txBytes: 4000,
        rxBytesPerSec: 2000,
        txBytesPerSec: 400,
        tsMs: t0 + 10000,
      );
      db.updateDeviceBandwidth(
        mac: 'AA:AA:AA:00:00:01',
        rxBytes: 30000,
        txBytes: 6000,
        rxBytesPerSec: 3000,
        txBytesPerSec: 600,
        tsMs: t0 + 15000,
      );

      // Device B (Ethernet): 1 sample in bucket 0 -> Rx = 5000, Tx = 1000
      db.updateDeviceBandwidth(
        mac: 'BB:BB:BB:00:00:02',
        rxBytes: 50000,
        txBytes: 10000,
        rxBytesPerSec: 5000,
        txBytesPerSec: 1000,
        tsMs: t0 + 30000,
      );

      // Bucket 1: only Device B active -> Rx = 4000, Tx = 800
      db.updateDeviceBandwidth(
        mac: 'BB:BB:BB:00:00:02',
        rxBytes: 90000,
        txBytes: 18000,
        rxBytesPerSec: 4000,
        txBytesPerSec: 800,
        tsMs: t0 + bucket + 20000,
      );

      final points = db.getTotalBandwidthHistory(
        sinceMs: t0,
        untilMs: t0 + 2 * bucket,
        bucketMs: bucket,
      );
      expect(points.length, equals(2));
      expect(points[0].timestampMs, equals(t0));
      // Bucket 0 = avg(A)=2000 + B=5000 = 7000 (NOT 1000+2000+3000+5000=11000)
      expect(points[0].rxBytesPerSec, closeTo(7000, 0.01));
      expect(points[0].txBytesPerSec, closeTo(1400, 0.01));

      expect(points[1].timestampMs, equals(t0 + bucket));
      expect(points[1].rxBytesPerSec, closeTo(4000, 0.01));
      expect(points[1].txBytesPerSec, closeTo(800, 0.01));

      expect(
        db.countBandwidthDevices(sinceMs: t0, untilMs: t0 + 2 * bucket),
        equals(2),
      );
      expect(
        db.countBandwidthDevices(sinceMs: t0 + bucket, untilMs: t0 + 2 * bucket),
        equals(1),
      );
    });
  });

  group('LiveboxTopologyParser', () {
    test('parses Livebox -> Repeater -> Eth/Wi-Fi -> Devices hierarchy', () {
      final rawTopology = [
        {
          'Key': 'HGW',
          'Children': [
            {
              'Key': 'lan',
              'Children': [
                {
                  'Key': 'ETH0',
                  'Name': 'ETH0',
                  'Children': [
                    {
                      'Key': 'AA:BB:CC:10:00:01',
                      'Name': 'Répéteur Salon',
                      'DeviceType': 'SAH AP',
                      'InterfaceType': 'Ethernet',
                      'InterfaceName': 'eth0',
                      'IPAddress': '192.168.1.10',
                      'Active': true,
                      'Children': [
                        {
                          'Key': 'F0:99:B6:EE:55:05',
                          'Name': 'iPhone-16',
                          'DeviceType': 'Phone',
                          'InterfaceType': 'Wi-Fi',
                          'OperatingFrequencyBand': '5GHz',
                          'SignalStrength': -52,
                          'IPAddress': '192.168.1.38',
                          'Active': true,
                        },
                      ],
                    },
                  ],
                },
              ],
            },
          ],
        },
      ];

      final root = LiveboxTopologyParser.parseFromTopology(
        rawTopology: rawTopology,
        liveboxModel: 'Livebox W7',
        liveboxIp: '192.168.1.1',
        liveboxMac: 'AA:BB:CC:00:00:01',
      );

      expect(root.role, equals('livebox'));
      expect(root.children.length, equals(1));
      final rep = root.children.first;
      expect(rep.role, equals('repeater'));
      expect(rep.linkType, equals('eth'));
      expect(rep.children.length, equals(1));
      final phone = rep.children.first;
      expect(phone.role, equals('device'));
      expect(phone.linkType, equals('wifi5'));
      expect(phone.rssi, equals(-52));
    });
  });

  group('LiveboxMonitorService + EmailNotifier integration (Demo Mode)', () {
    late Directory tmpDir;
    late LiveboxMonitorService service;
    final sentMessages = <Message>[];

    setUp(() async {
      tmpDir = Directory.systemTemp.createTempSync('lbm_service_test_');
      sentMessages.clear();
      final vault = SecretVault(
        dataDir: tmpDir.path,
        explicitKey: 'service-test-key',
      );
      await vault.initialize();
      await vault.saveLiveboxCredentials(
        const LiveboxCredentials(url: 'http://livebox.home/', demoMode: true),
      );
      await vault.saveSmtpConfig(
        const SmtpConfig(
          enabled: true,
          host: 'smtp.local',
          port: 1025,
          allowInsecure: true,
          fromAddress: 'livebox@local',
          toAddresses: 'admin@local',
        ),
      );

      final notifier = EmailNotifier(
        sender: (Message msg, SmtpServer server) async {
          sentMessages.add(msg);
        },
      );
      service = LiveboxMonitorService(
        db: MonitorDatabase.openInMemory(),
        vault: vault,
        emailNotifier: notifier,
        dashboardUrl: 'http://localhost:8080',
      );
      await service.start();
    });

    tearDown(() async {
      await service.dispose();
      if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
    });

    test('seeds demo devices/topology and sends SMTP alert on new unknown device',
        () async {
      final overview = service.getOverview();
      expect(overview['demoMode'], isTrue);
      expect(overview['readOnlyEnforced'], isTrue);
      expect((overview['stats'] as Map)['totalDevices'], greaterThanOrEqualTo(8));

      final topo = service.getTopology();
      expect(topo['role'], equals('livebox'));
      expect((topo['children'] as List), isNotEmpty);

      final sseCaptured = <Map<String, dynamic>>[];
      final sub = service.sseEvents.listen(sseCaptured.add);

      final newDev = await service.simulateNewDevice();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await sub.cancel();

      expect(newDev.trust, equals(DeviceTrust.unknown));
      expect(sentMessages.length, equals(1));
      expect(sentMessages.first.subject, contains(newDev.mac));
      expect(sentMessages.first.recipients, contains('admin@local'));
      expect(
        sseCaptured.any((e) => e['type'] == 'new_device'),
        isTrue,
      );

      // User marks the newly discovered device as known
      final updated = service.tagDevice(newDev.mac, DeviceTrust.known, note: 'OK');
      expect(updated?.trust, equals(DeviceTrust.known));
      expect(updated?.note, equals('OK'));

      // Verify enriched topology includes device note & trust for radial map display
      Map<String, dynamic>? findNode(Map<String, dynamic> node, String mac) {
        if (node['id'] == mac) return node;
        for (final c in (node['children'] as List? ?? const [])) {
          final hit = findNode(c as Map<String, dynamic>, mac);
          if (hit != null) return hit;
        }
        return null;
      }

      final topoAfterTag = service.getTopology();
      final taggedNode = findNode(topoAfterTag, newDev.mac);
      expect(taggedNode, isNotNull);
      expect(taggedNode?['trust'], equals('known'));
      expect(taggedNode?['note'], equals('OK'));
    });

    test('returns global aggregated bandwidth history for 1h, 6h, 24h, and 7d (168h)',
        () async {
      final overviewStats = service.getOverview()['stats'] as Map<String, dynamic>;
      for (final hours in const [1, 6, 24, 168]) {
        final payload = service.getTotalBandwidth(hours: hours);
        expect(payload['scope'], equals('all'));
        expect(payload['hours'], equals(hours));
        expect(payload['activeDevices'], equals(overviewStats['activeWithIp']));
        expect(payload['contributingDevices'] as int, greaterThanOrEqualTo(8));
        expect(
          (payload['currentRxBytesPerSec'] as num).toDouble(),
          closeTo((overviewStats['totalRxBytesPerSec'] as num).toDouble(), 0.01),
        );
        expect(
          (payload['currentTxBytesPerSec'] as num).toDouble(),
          closeTo((overviewStats['totalTxBytesPerSec'] as num).toDouble(), 0.01),
        );
        final points = payload['bandwidth'] as List;
        expect(points, isNotEmpty, reason: 'Expected points for ${hours}h window');
        for (int i = 1; i < points.length; i++) {
          expect(
            (points[i] as Map)['timestampMs'] as int,
            greaterThan((points[i - 1] as Map)['timestampMs'] as int),
          );
        }
      }
      // Verify hours clamping (0 -> 1, 999 -> 168)
      expect(service.getTotalBandwidth(hours: 0)['hours'], equals(1));
      expect(service.getTotalBandwidth(hours: 999)['hours'], equals(168));
    });

    test('switching from Demo Mode to real Livebox clears all demo data and preserves real devices',
        () async {
      // Confirm demo mode has seeded devices
      expect(service.isDemoMode, isTrue);
      expect(service.listDevicesJson().length, greaterThanOrEqualTo(10));

      // Switch to real Livebox mode (empty password -> stays disconnected cleanly without network)
      await service.updateLiveboxConfig(
        url: 'http://192.168.1.1/',
        username: 'admin',
        password: '',
        demoMode: false,
      );

      expect(service.isDemoMode, isFalse);
      // Zero demo devices, zero demo events, and liveboxModel reset
      expect(service.listDevicesJson(), isEmpty);
      expect(service.listEventsJson(), isEmpty);
      final ov = service.getOverview();
      expect(ov['liveboxModel'], equals('Livebox'));
      expect(ov['wanIp'], isEmpty);
      expect((service.getTopology()['children'] as List), isEmpty);

      // Verify purgeDemoArtifacts removes legacy demo MACs while keeping real ones
      final realMac = '12:34:56:78:9A:BC';
      service.db.upsertDevice(
        ServerDevice(
          mac: realMac,
          name: 'Mon-Vrai-PC',
          vendor: 'RealVendor',
          deviceType: 'Computer',
          ipAddress: '192.168.1.42',
          active: true,
          linkType: 'eth',
          interfaceName: 'Ethernet ETH1',
          trust: DeviceTrust.known,
          firstSeenMs: 1700000000000,
          lastSeenMs: 1700000000000,
          lastChangedMs: 1700000000000,
        ),
      );
      service.db.upsertDevice(
        ServerDevice(
          mac: LiveboxMonitorService.demoSeedMacs.first,
          name: 'Répéteur Wi-Fi 6 Salon',
          vendor: 'Sagemcom',
          deviceType: 'Wi-Fi Repeater',
          ipAddress: '192.168.1.10',
          active: true,
          linkType: 'eth',
          interfaceName: 'Eth 10G / 1',
          firstSeenMs: 1700000000000,
          lastSeenMs: 1700000000000,
          lastChangedMs: 1700000000000,
        ),
      );

      final purged = service.db.purgeDemoArtifacts(
        LiveboxMonitorService.demoSeedMacs,
        simulatedPrefix: 'DE:AD:BE:EF:',
      );
      expect(purged, equals(1));
      final remaining = service.listDevicesJson();
      expect(remaining.length, equals(1));
      expect(remaining.first['mac'], equals(realMac));
    });

    test('parses real Livebox data-wrapped Statistics, changed, and HomeLan events',
        () async {
      await service.updateLiveboxConfig(
        url: 'http://192.168.1.1/',
        username: 'admin',
        password: '',
        demoMode: false,
      );

      const mac = 'AA:11:22:33:44:55';
      service.db.upsertDevice(
        ServerDevice(
          mac: mac,
          name: 'PC-Bureau',
          vendor: 'Apple',
          deviceType: 'Computer',
          ipAddress: '192.168.1.40',
          active: true,
          linkType: 'eth',
          interfaceName: 'Ethernet ETH1',
          firstSeenMs: 1700000000000,
          lastSeenMs: 1700000000000,
          lastChangedMs: 1700000000000,
        ),
      );

      final t1 = DateTime.now().subtract(const Duration(seconds: 5)).toUtc().toIso8601String();
      final t2 = DateTime.now().toUtc().toIso8601String();

      // 1st Statistics event (baseline) wrapped in `data` like real Orange Livebox
      await service.processLiveboxEvent({
        'data': {
          'handler': 'Devices.Device.$mac',
          'object': {
            'reason': 'Statistics',
            'attributes': {
              mac.toLowerCase(): {
                'RxBytes': 1000000,
                'TxBytes': 200000,
                'Timestamp': t1,
              },
            },
          },
        },
      });

      // 2nd Statistics event 5s later (+500 KB Rx, +100 KB Tx => ~100 KB/s Rx, ~20 KB/s Tx)
      await service.processLiveboxEvent({
        'data': {
          'handler': 'Devices.Device.$mac',
          'object': {
            'reason': 'Statistics',
            'attributes': {
              mac: {
                'RxBytes': 1500000,
                'TxBytes': 300000,
                'Timestamp': t2,
              },
            },
          },
        },
      });

      final updated = service.db.getDevice(mac)!;
      expect(updated.rxBytesPerSec, greaterThan(50000));
      expect(updated.txBytesPerSec, greaterThan(10000));
      final stats = service.getOverview()['stats'] as Map;
      expect(stats['totalRxBytesPerSec'] as num, greaterThan(50000));

      // Real Livebox HomeLan interface event wrapped in `data`
      await service.processLiveboxEvent({
        'data': {
          'handler': 'HomeLan.Interface.eth0.Stats',
          'object': {
            'reason': 'changed',
            'attributes': {
              'BytesReceived': 999999,
              'BytesSent': 111111,
            },
          },
        },
      });

      // Real Livebox device_updated event with nested MAC attributes
      await service.processLiveboxEvent({
        'data': {
          'handler': 'Devices.Device.$mac',
          'object': {
            'reason': 'device_updated',
            'attributes': {
              mac: {
                'Name': 'Mac-Studio-ETH',
                'IPAddress': '192.168.1.40',
                'Active': true,
              },
            },
          },
        },
      });

      expect(service.db.getDevice(mac)!.name, equals('Mac-Studio-ETH'));
      final events = service.listEventsJson();
      expect(events.any((e) => e['reason'] == 'Statistics'), isTrue);
      expect(events.any((e) => e['reason'] == 'HomeLan'), isTrue);
      expect(events.any((e) => e['reason'] == 'device_updated'), isTrue);

      // Fresh 5s Wi-Fi sample (~433 Mbps = 54.125 MB/s) must NOT be clobbered
      // by a slower 60s Devices.Device Statistics average (~90 Mbps)
      service.recordWifiStationSample(
        mac: mac,
        rxBytes: 500000000,
        txBytes: 20000000,
        rxBytesPerSec: 54125000,
        txBytesPerSec: 2500000,
      );
      final t3 = DateTime.now().add(const Duration(seconds: 5)).toUtc().toIso8601String();
      await service.processLiveboxEvent({
        'data': {
          'handler': 'Devices.Device.$mac',
          'object': {
            'reason': 'Statistics',
            'attributes': {
              mac: {
                'RxBytes': 1550000,
                'TxBytes': 310000,
                'Timestamp': t3,
              },
            },
          },
        },
      });
      expect(service.db.getDevice(mac)!.rxBytesPerSec, closeTo(54125000, 1));
      final ovStats = service.getOverview()['stats'] as Map;
      expect(ovStats['totalRxBytesPerSec'] as num, closeTo(54125000, 1));
    });
  });

  group('BasePathConfig (ProxyPass support)', () {
    test('normalizes various BASE_PATH inputs cleanly', () {
      expect(BasePathConfig.normalize(null), equals(''));
      expect(BasePathConfig.normalize(''), equals(''));
      expect(BasePathConfig.normalize('/'), equals(''));
      expect(BasePathConfig.normalize('livebox'), equals('/livebox'));
      expect(BasePathConfig.normalize('/livebox/'), equals('/livebox'));
      expect(BasePathConfig.normalize('//tools//livebox///'), equals('/tools/livebox'));
    });

    test('rewrites index.html asset URLs and injects __LBM_BASE_PATH__', () {
      final cfg = BasePathConfig.fromRaw('/livebox/');
      const sample = '''
<head>
  <link rel="icon" href="/favicon.png" />
  <link rel="stylesheet" href="/styles.css" />
</head>
<body><img src="/favicon.png" /><script src="/app.js"></script></body>
''';
      final rewritten = cfg.rewriteIndexHtml(sample);
      expect(rewritten, contains('window.__LBM_BASE_PATH__="/livebox";'));
      expect(rewritten, contains('href="/livebox/styles.css"'));
      expect(rewritten, contains('src="/livebox/app.js"'));
      expect(rewritten, contains('href="/livebox/favicon.png"'));
      expect(rewritten, contains('src="/livebox/favicon.png"'));

      final versioned = cfg.rewriteIndexHtml(sample, assetVersion: '1.1.6');
      expect(versioned, contains('href="/livebox/styles.css?v=1.1.6"'));
      expect(versioned, contains('src="/livebox/app.js?v=1.1.6"'));
      expect(versioned, contains('href="/livebox/favicon.png"'));

      final rootVersioned = BasePathConfig.fromRaw(null)
          .rewriteIndexHtml(sample, assetVersion: '1.1.6');
      expect(rootVersioned, contains('href="/styles.css?v=1.1.6"'));
      expect(rootVersioned, contains('src="/app.js?v=1.1.6"'));
    });

    test('stripPrefixMiddleware handles exact prefix, nested routes, and already-stripped passthrough',
        () async {
      final cfg = BasePathConfig.fromRaw('/tools/livebox');
      final handler = cfg.buildShelfMiddleware()(
        (shelf.Request req) => shelf.Response.ok('/${req.url.path}'),
      );

      final r1 = await handler(
        shelf.Request('GET', Uri.parse('http://localhost/tools/livebox')),
      );
      expect(await r1.readAsString(), equals('/'));

      final r2 = await handler(
        shelf.Request('GET', Uri.parse('http://localhost/tools/livebox/api/health')),
      );
      expect(await r2.readAsString(), equals('/api/health'));

      // Already-stripped ProxyPass or internal Docker health check passes through
      final r3 = await handler(
        shelf.Request('GET', Uri.parse('http://localhost/api/health')),
      );
      expect(await r3.readAsString(), equals('/api/health'));
    });
  });

  group('LiveboxSession event polling resilience', () {
    test('consecutive long-poll timeouts do not deadlock HttpClient connection pool',
        () async {
      int eventPollCount = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        final body = await utf8.decoder.bind(req).join();
        final decoded = jsonDecode(body) as Map<String, dynamic>;

        if (decoded['method'] == 'createContext') {
          req.response.write(jsonEncode({
            'status': 0,
            'data': {'contextID': 'ctx_timeout_test'},
          }));
          await req.response.close();
          return;
        }
        if (decoded['method'] == 'getTime') {
          req.response.write(jsonEncode({'status': true}));
          await req.response.close();
          return;
        }
        if (decoded.containsKey('events')) {
          final n = ++eventPollCount;
          if (n <= 3) {
            // Simulate Livebox long-poll taking longer than client timeout
            await Future<void>.delayed(const Duration(milliseconds: 500));
            try {
              req.response.write(jsonEncode({
                'channelid': 7,
                'events': <dynamic>[],
              }));
              await req.response.close();
            } catch (_) {}
            return;
          }
          // 4th poll returns an event immediately (would never be reached if pool leaked!)
          req.response.write(
            '${jsonEncode({
              'channelid': 7,
              'events': [
                {
                  'data': {
                    'handler': 'HomeLan.Interface.eth0.Stats',
                    'object': {'reason': 'changed', 'attributes': {'BytesReceived': 1234}},
                  },
                },
              ],
            })}null',
          );
          await req.response.close();
          return;
        }
        req.response.write(jsonEncode({'status': true}));
        await req.response.close();
      });

      final session = LiveboxSession('http://127.0.0.1:${server.port}/');
      addTearDown(session.close);

      expect(await session.signIn('admin', 'secret'), equals(1));

      // Trigger 3 consecutive timeouts (> maxConnectionsPerHost = 2)
      for (int i = 0; i < 3; i++) {
        final res = await session.eventRequest(
          const ['Devices.Device', 'HomeLan'],
          timeout: const Duration(milliseconds: 200),
        );
        expect(res, isNotNull);
        expect(res!['timeout'], isTrue);
      }

      // 4th poll MUST reach the server and receive the live event
      final fourth = await session.eventRequest(
        const ['Devices.Device', 'HomeLan'],
        timeout: const Duration(seconds: 2),
      );
      expect(eventPollCount, equals(4));
      expect(fourth, isNotNull);
      expect(fourth!['timeout'], isNot(isTrue));
      expect((fourth['events'] as List).length, equals(1));
      expect(session.channelId, equals(7));

      // Regular RPC checkSession must also succeed immediately
      expect(await session.checkSession(), isTrue);
    });

    test('recovers from HTTP 401, singular error payload, and missing channelid',
        () async {
      int authCount = 0;
      int eventCall = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        final body = await utf8.decoder.bind(req).join();
        final decoded = jsonDecode(body) as Map<String, dynamic>;

        if (decoded['method'] == 'createContext') {
          authCount++;
          req.response.write(jsonEncode({
            'status': 0,
            'data': {'contextID': 'ctx_$authCount'},
          }));
          await req.response.close();
          return;
        }
        if (decoded['method'] == 'getTime') {
          req.response.write(jsonEncode({'status': true}));
          await req.response.close();
          return;
        }
        if (decoded.containsKey('events')) {
          eventCall++;
          if (eventCall == 1) {
            req.response.write(jsonEncode({'channelid': 42, 'events': <dynamic>[]}));
          } else if (eventCall == 2) {
            // Simulate Livebox omitting channelid -> must reset channelId to 0
            req.response.write(jsonEncode({'events': <dynamic>[]}));
          } else if (eventCall == 3) {
            // Simulate HTTP 401 Unauthorized -> must re-authenticate
            req.response.statusCode = 401;
            req.response.write('null');
          } else if (eventCall == 4) {
            // Simulate singular error object -> must re-authenticate
            req.response.write(jsonEncode({'error': 13, 'description': 'Permission denied'}));
          } else {
            req.response.write(jsonEncode({
              'channelid': 99,
              'events': [
                {'data': {'handler': 'HomeLan.Interface.eth0.Stats', 'object': {'reason': 'changed', 'attributes': <String, dynamic>{}}}},
              ],
            }));
          }
          await req.response.close();
          return;
        }
        req.response.write(jsonEncode({'status': true}));
        await req.response.close();
      });

      final session = LiveboxSession('http://127.0.0.1:${server.port}/');
      addTearDown(session.close);

      expect(await session.signIn('admin', 'secret'), equals(1));
      expect(authCount, equals(1));

      // Call 1: acquires channel 42
      await session.eventRequest(const ['Devices.Device']);
      expect(session.channelId, equals(42));

      // Call 2: missing channelid resets channelId to 0
      await session.eventRequest(const ['Devices.Device']);
      expect(session.channelId, equals(0));

      // Call 3: HTTP 401 triggers re-auth
      final r3 = await session.eventRequest(const ['Devices.Device']);
      expect(r3, isNull);
      expect(authCount, equals(2));

      // Call 4: singular error triggers re-auth
      final r4 = await session.eventRequest(const ['Devices.Device']);
      expect(r4, isNull);
      expect(authCount, equals(3));

      // Call 5: fresh session + fresh channel receives events cleanly
      final r5 = await session.eventRequest(const ['Devices.Device']);
      expect(r5, isNotNull);
      expect((r5!['events'] as List).length, equals(1));
      expect(session.channelId, equals(99));
    });

    test('LiveboxMonitorService watchdog renews silent event channel without dropping connection',
        () async {
      int eventSubCountWithoutChannel = 0;
      int getTimeCalls = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        final body = await utf8.decoder.bind(req).join();
        final decoded = jsonDecode(body) as Map<String, dynamic>;

        if (decoded['method'] == 'createContext') {
          req.response.write(jsonEncode({
            'status': 0,
            'data': {'contextID': 'ctx_watchdog'},
          }));
          await req.response.close();
          return;
        }
        if (decoded['method'] == 'getTime') {
          getTimeCalls++;
          req.response.write(jsonEncode({'status': true}));
          await req.response.close();
          return;
        }
        if (decoded.containsKey('events')) {
          final hasChannel = decoded.containsKey('channelid');
          if (!hasChannel) {
            eventSubCountWithoutChannel++;
            if (eventSubCountWithoutChannel >= 2) {
              // After watchdog reset channelId -> deliver a fresh event!
              req.response.write(jsonEncode({
                'channelid': 20,
                'events': [
                  {
                    'data': {
                      'handler': 'HomeLan.Interface.eth0.Stats',
                      'object': {
                        'reason': 'changed',
                        'attributes': {'BytesReceived': 98765},
                      },
                    },
                  },
                ],
              }));
              await req.response.close();
              return;
            }
          }
          // Initial channel stays silent (empty events)
          req.response.write(jsonEncode({'channelid': 10, 'events': <dynamic>[]}));
          await req.response.close();
          return;
        }
        if (decoded['service'] == 'sysbus.DeviceInfo') {
          req.response.write(jsonEncode({
            'result': {'status': {'ProductClass': 'Livebox S', 'BaseMAC': 'AA:BB:CC:00:00:99'}},
          }));
          await req.response.close();
          return;
        }
        req.response.write(jsonEncode({'result': {'status': <dynamic>[], 'data': <String, dynamic>{}}}));
        await req.response.close();
      });

      final tmpDir = Directory.systemTemp.createTempSync('lbm_watchdog_test_');
      addTearDown(() {
        if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
      });

      final vault = SecretVault(dataDir: tmpDir.path, explicitKey: 'watchdog-test-key');
      await vault.initialize();
      await vault.saveLiveboxCredentials(
        LiveboxCredentials(
          url: 'http://127.0.0.1:${server.port}/',
          username: 'admin',
          password: 'secret',
          demoMode: false,
        ),
      );

      final service = LiveboxMonitorService(
        db: MonitorDatabase.openInMemory(),
        vault: vault,
        eventWatchdogInterval: const Duration(milliseconds: 500),
      );
      addTearDown(service.dispose);

      await service.start();

      // Wait up to 4s for watchdog to verify session, reset channel, and receive the HomeLan event
      final deadline = DateTime.now().add(const Duration(seconds: 4));
      while (DateTime.now().isBefore(deadline)) {
        if (service.listEventsJson().any((e) => e['reason'] == 'HomeLan')) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }

      expect(service.isConnected, isTrue);
      expect(getTimeCalls, greaterThanOrEqualTo(2)); // signIn + watchdog checkSession
      expect(eventSubCountWithoutChannel, greaterThanOrEqualTo(2));
      expect(
        service.listEventsJson().any((e) => e['reason'] == 'HomeLan'),
        isTrue,
      );
    });
  });

  group('AnomalyDetector & real Livebox S event calibration', () {
    late Directory tmpDir;

    setUp(() {
      tmpDir = Directory.systemTemp.createTempSync('lbm_anomaly_test_');
    });

    tearDown(() {
      if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
    });

    Future<({LiveboxMonitorService service, List<Message> sentEmails})>
        createConfiguredService({
      AnomalyConfig anomalyConfig = const AnomalyConfig(),
    }) async {
      final sentEmails = <Message>[];
      final notifier = EmailNotifier(
        sender: (Message message, SmtpServer server) async {
          sentEmails.add(message);
        },
      );
      final vault = SecretVault(dataDir: tmpDir.path, explicitKey: 'anom-key');
      await vault.initialize();
      await vault.saveLiveboxCredentials(
        const LiveboxCredentials(
          url: 'http://livebox.home/',
          username: 'admin',
          password: '',
          demoMode: false,
        ),
      );
      await vault.saveSmtpConfig(
        const SmtpConfig(
          enabled: true,
          host: 'smtp.local',
          port: 1025,
          allowInsecure: true,
          fromAddress: 'alerts@home.local',
          toAddresses: 'owner@home.local',
        ),
      );
      final db = MonitorDatabase.openInMemory();
      db.saveAnomalyConfig(anomalyConfig);

      final service = LiveboxMonitorService(
        db: db,
        vault: vault,
        emailNotifier: notifier,
      );
      await service.start();
      return (service: service, sentEmails: sentEmails);
    }

    test('parses real Livebox S Active "1"/"0", IPv6 ip_address_deleted & filters HomeLan.Device noise',
        () async {
      final ctx = await createConfiguredService();
      addTearDown(ctx.service.dispose);
      final svc = ctx.service;

      const mac = 'EE:C3:E5:E1:31:80';
      const t0 = 1796137000000;

      // Seed device with IPv4
      svc.db.upsertDevice(
        ServerDevice(
          mac: mac,
          name: 'iPad-air-de-michael',
          vendor: 'Apple',
          deviceType: 'Tablet',
          ipAddress: '192.168.1.66',
          active: true,
          linkType: 'wifi5',
          interfaceName: 'Wi-Fi 5 GHz',
          trust: DeviceTrust.known,
          firstSeenMs: t0 - 86400000 * 5,
          lastSeenMs: t0 - 1000,
          lastChangedMs: t0 - 1000,
        ),
        nowMs: t0 - 1000,
      );

      // 1. Real Livebox S ip_address_deleted for IPv6 MUST NOT mark device offline or overwrite IPv4
      await svc.processLiveboxEvent({
        'data': {
          'handler': 'Devices.Device.$mac',
          'object': {
            'reason': 'ip_address_deleted',
            'attributes': {
              mac: {
                'Address': '2a01:cb08:8d0e:f800:85e:aabd:c71a:9c30',
                'Status': 'reachable',
                'Scope': 'global',
                'Family': 'ipv6',
              },
            },
          },
        },
      }, nowMsOverride: t0);

      var dev = svc.db.getDevice(mac)!;
      expect(dev.active, isTrue);
      expect(dev.ipAddress, equals('192.168.1.66'));

      // 2. Real Livebox S Active: '0' -> '1' string parsing
      await svc.processLiveboxEvent({
        'data': {
          'handler': 'Devices.Device.$mac',
          'object': {
            'reason': 'changed',
            'attributes': {'Active': '0'},
          },
        },
      }, nowMsOverride: t0 + 1000);
      expect(svc.db.getDevice(mac)!.active, isFalse);

      await svc.processLiveboxEvent({
        'data': {
          'handler': 'Devices.Device.$mac',
          'object': {
            'reason': 'changed',
            'attributes': {'Active': '1'},
          },
        },
      }, nowMsOverride: t0 + 2000);
      expect(svc.db.getDevice(mac)!.active, isTrue);

      // 3. IPv6 address added must go into ipv6Address, leaving IPv4 intact
      await svc.processLiveboxEvent({
        'data': {
          'handler': 'Devices.Device.$mac',
          'object': {
            'reason': 'ip_address_added',
            'attributes': {
              mac: {
                'Address': '2a01:cb08:8d0e:f800:cdca:443c:ca65:5944',
                'Family': 'ipv6',
              },
            },
          },
        },
      }, nowMsOverride: t0 + 3000);
      dev = svc.db.getDevice(mac)!;
      expect(dev.ipAddress, equals('192.168.1.66'));
      expect(dev.ipv6Address, equals('2a01:cb08:8d0e:f800:cdca:443c:ca65:5944'));

      // 4. HomeLan.Device.* NumberOfStoredMeasures noise is filtered out
      final beforeCount = svc.db.listEvents(limit: 500).length;
      await svc.processLiveboxEvent({
        'data': {
          'handler': 'HomeLan.Device.$mac',
          'object': {
            'reason': 'changed',
            'attributes': {'NumberOfStoredMeasures': '6832'},
          },
        },
      }, nowMsOverride: t0 + 4000);
      expect(svc.db.listEvents(limit: 500).length, equals(beforeCount));
    });

    test('filters real Ring/iPad Wi-Fi micro-cuts (<20s) but detects genuine flapping and sends email',
        () async {
      final ctx = await createConfiguredService(
        anomalyConfig: const AnomalyConfig(
          emailCooldownMinutes: 120,
          microCutDebounceSeconds: 20,
          flappingWindowMinutes: 30,
          flappingMinTransitions: 8,
        ),
      );
      addTearDown(ctx.service.dispose);
      final svc = ctx.service;

      const ringMac = '54:E0:19:F3:10:8A';
      const t0 = 1796137000000;
      svc.db.upsertDevice(
        ServerDevice(
          mac: ringMac,
          name: 'Ring-f3108a',
          vendor: 'Ring',
          deviceType: 'Camera',
          ipAddress: '192.168.1.18',
          active: true,
          linkType: 'wifi24',
          interfaceName: 'Wi-Fi 2.4 GHz',
          trust: DeviceTrust.known,
          firstSeenMs: t0 - 86400000 * 10,
          lastSeenMs: t0 - 60000,
          lastChangedMs: t0 - 60000,
        ),
        nowMs: t0 - 60000,
      );

      // Replay 6 short Wi-Fi micro-cuts (1.7s, 8.9s, 2.1s...) like real Ring logs -> 0 anomalies!
      var cursor = t0;
      for (final durSec in const [2, 9, 2, 5, 3, 8]) {
        await svc.processLiveboxEvent({
          'data': {
            'handler': 'Devices.Device.$ringMac',
            'object': {'reason': 'changed', 'attributes': {'Active': '0'}},
          },
        }, nowMsOverride: cursor);
        await svc.processLiveboxEvent({
          'data': {
            'handler': 'Devices.Device.$ringMac',
            'object': {'reason': 'changed', 'attributes': {'Active': '1'}},
          },
        }, nowMsOverride: cursor + durSec * 1000);
        cursor += 60000;
      }

      expect(svc.db.listAnomalies(mac: ringMac), isEmpty);
      expect(ctx.sentEmails, isEmpty);

      // Now simulate genuine flapping: 5 full offline/online cycles (10 transitions), each lasting 45s (>20s debounce)
      for (int i = 0; i < 5; i++) {
        await svc.processLiveboxEvent({
          'data': {
            'handler': 'Devices.Device.$ringMac',
            'object': {'reason': 'changed', 'attributes': {'Active': '0'}},
          },
        }, nowMsOverride: cursor);
        cursor += 45000;
        await svc.processLiveboxEvent({
          'data': {
            'handler': 'Devices.Device.$ringMac',
            'object': {'reason': 'changed', 'attributes': {'Active': '1'}},
          },
        }, nowMsOverride: cursor);
        cursor += 45000;
      }

      final anomalies = svc.db.listAnomalies(mac: ringMac);
      expect(anomalies, isNotEmpty);
      expect(anomalies.first.type, equals(AnomalyType.connectionFlapping));
      expect(anomalies.first.emailSent, isTrue);
      expect(ctx.sentEmails.length, equals(1));
      expect(ctx.sentEmails.first.subject, contains('Ring-f3108a'));
    });

    test('detects upload spike against 7d baseline and strictly enforces 2-hour email cooldown',
        () async {
      final ctx = await createConfiguredService(
        anomalyConfig: const AnomalyConfig(
          emailCooldownMinutes: 120, // 2h cooldown
          learningHours: 24,
          sensitivity: 'medium',
          minUploadBytesPerSec: 512 * 1024,
        ),
      );
      addTearDown(ctx.service.dispose);
      final svc = ctx.service;

      const mac = 'F8:81:1A:56:34:78';
      const nowMs = 1796200000000;
      svc.db.upsertDevice(
        ServerDevice(
          mac: mac,
          name: 'boxvelux',
          vendor: 'Velux',
          deviceType: 'IoT',
          ipAddress: '192.168.1.40',
          active: true,
          linkType: 'wifi24',
          interfaceName: 'Wi-Fi 2.4 GHz',
          trust: DeviceTrust.known,
          firstSeenMs: nowMs - 86400000 * 7,
          lastSeenMs: nowMs - 60000,
          lastChangedMs: nowMs - 86400000 * 7,
        ),
        nowMs: nowMs - 86400000 * 7,
      );

      // Seed 48h of quiet IoT baseline (~2 Ko/s upload)
      int cumRx = 1000000;
      int cumTx = 1000000;
      for (int h = 48; h >= 1; h--) {
        final ts = nowMs - h * 3600 * 1000;
        cumRx += 50000;
        cumTx += 40000;
        svc.db.updateDeviceBandwidth(
          mac: mac,
          rxBytes: cumRx,
          txBytes: cumTx,
          rxBytesPerSec: 1500,
          txBytesPerSec: 2000 + (h % 5) * 200,
          tsMs: ts,
        );
      }

      // First 2 samples alone MUST NOT trigger yet (requires 3 consecutive samples)
      svc.recordWifiStationSample(
        mac: mac,
        rxBytes: cumRx + 10000,
        txBytes: cumTx + 20000000,
        rxBytesPerSec: 2000,
        txBytesPerSec: 4 * 1024 * 1024,
        tsMs: nowMs,
      );
      svc.recordWifiStationSample(
        mac: mac,
        rxBytes: cumRx + 20000,
        txBytes: cumTx + 40000000,
        rxBytesPerSec: 2000,
        txBytesPerSec: 4 * 1024 * 1024,
        tsMs: nowMs + 5000,
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(ctx.sentEmails, isEmpty);
      expect(svc.db.listAnomalies(mac: mac), isEmpty);

      // 3rd consecutive sample confirms sustained upload spike -> triggers alert + email #1
      svc.recordWifiStationSample(
        mac: mac,
        rxBytes: cumRx + 30000,
        txBytes: cumTx + 60000000,
        rxBytesPerSec: 2000,
        txBytesPerSec: 4 * 1024 * 1024,
        tsMs: nowMs + 10000,
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(ctx.sentEmails.length, equals(1));
      expect(ctx.sentEmails.first.subject, contains('upload'));
      expect(ctx.sentEmails.first.text, contains('2h'));

      // Second spike 30 minutes later -> anomaly recorded (past 15m dedup), BUT NO EMAIL (within 2h cooldown!)
      final tPlus30m = nowMs + 30 * 60 * 1000;
      for (int k = 0; k < 3; k++) {
        svc.recordWifiStationSample(
          mac: mac,
          rxBytes: cumRx + (40000 + k * 10000),
          txBytes: cumTx + (80000000 + k * 20000000),
          rxBytesPerSec: 2000,
          txBytesPerSec: 4 * 1024 * 1024,
          tsMs: tPlus30m + k * 5000,
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final after30m = svc.db.listAnomalies(mac: mac);
      expect(after30m.length, equals(2));
      expect(after30m.first.emailSent, isFalse);
      expect(ctx.sentEmails.length, equals(1));

      // Third spike 2h05m after first email -> cooldown expired, sends email #2!
      final tPlus125m = nowMs + 125 * 60 * 1000;
      for (int k = 0; k < 3; k++) {
        svc.recordWifiStationSample(
          mac: mac,
          rxBytes: cumRx + (70000 + k * 10000),
          txBytes: cumTx + (140000000 + k * 20000000),
          rxBytesPerSec: 2000,
          txBytesPerSec: 4 * 1024 * 1024,
          tsMs: tPlus125m + k * 5000,
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(ctx.sentEmails.length, equals(2));
      expect(svc.db.listAnomalies(mac: mac).first.emailSent, isTrue);
    });

    test('ignores Wi-Fi station counter resets (no bogus 859 MB/s wrap spike) and scrubs legacy glitch rows',
        () async {
      final ctx = await createConfiguredService(
        anomalyConfig: const AnomalyConfig(
          emailCooldownMinutes: 120,
          learningHours: 24,
          sensitivity: 'high',
        ),
      );
      addTearDown(ctx.service.dispose);
      final svc = ctx.service;

      const iphoneMac = '42:8D:D8:67:AA:80';
      const nowMs = 1796210000000;
      svc.db.upsertDevice(
        ServerDevice(
          mac: iphoneMac,
          name: 'iPhoneSophie',
          vendor: 'Apple',
          deviceType: 'Phone',
          ipAddress: '192.168.1.33',
          active: true,
          linkType: 'wifi5',
          interfaceName: 'Wi-Fi 5 GHz',
          trust: DeviceTrust.known,
          firstSeenMs: nowMs - 86400000 * 7,
          lastSeenMs: nowMs - 60000,
          lastChangedMs: nowMs - 86400000 * 7,
        ),
        nowMs: nowMs - 86400000 * 7,
      );

      // Seed 48h baseline (~3 Ko/s)
      for (int h = 48; h >= 1; h--) {
        svc.db.updateDeviceBandwidth(
          mac: iphoneMac,
          rxBytes: 100000 + (48 - h) * 10000,
          txBytes: 50000 + (48 - h) * 5000,
          rxBytesPerSec: 3000,
          txBytesPerSec: 1500,
          tsMs: nowMs - h * 3600 * 1000,
        );
      }

      // 1. Reproduce exact Livebox counter reset on Wi-Fi re-association:
      //    prev RxBytes = 250_000 -> 5s later curr RxBytes = 1_200 (previously treated as 2^32 wrap = 859 MB/s!)
      await svc.processLiveboxEvent({
        'data': {
          'handler': 'Devices.Device.$iphoneMac',
          'object': {
            'reason': 'Statistics',
            'attributes': {
              iphoneMac: {'RxBytes': 250000, 'TxBytes': 80000},
            },
          },
        },
      }, nowMsOverride: nowMs);
      await svc.processLiveboxEvent({
        'data': {
          'handler': 'Devices.Device.$iphoneMac',
          'object': {
            'reason': 'Statistics',
            'attributes': {
              iphoneMac: {'RxBytes': 1200, 'TxBytes': 400},
            },
          },
        },
      }, nowMsOverride: nowMs + 5000);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(svc.db.listAnomalies(mac: iphoneMac), isEmpty);
      expect(ctx.sentEmails, isEmpty);
      expect(svc.db.getDevice(iphoneMac)!.rxBytesPerSec, lessThan(10000));

      // 2. Direct implausible rate (859 MB/s) fed to AnomalyDetector is also rejected
      final bogus = svc.anomalyDetector.evaluateBandwidthSample(
        svc.db,
        svc.db.getDevice(iphoneMac)!,
        rxBps: 859e6,
        txBps: 1000,
        nowMs: nowMs + 10000,
      );
      expect(bogus, isEmpty);

      // 3. Real 32-bit wrap near 0xFFFFFFFF (0xFFFF0000 -> 0x00010000 over 5s = 26214.4 B/s) works cleanly
      await svc.processLiveboxEvent({
        'data': {
          'handler': 'Devices.Device.$iphoneMac',
          'object': {
            'reason': 'Statistics',
            'attributes': {
              iphoneMac: {'RxBytes': 0xFFFF0000, 'TxBytes': 100000},
            },
          },
        },
      }, nowMsOverride: nowMs + 20000);
      await svc.processLiveboxEvent({
        'data': {
          'handler': 'Devices.Device.$iphoneMac',
          'object': {
            'reason': 'Statistics',
            'attributes': {
              iphoneMac: {'RxBytes': 0x00010000, 'TxBytes': 105000},
            },
          },
        },
      }, nowMsOverride: nowMs + 25000);
      expect(svc.db.getDevice(iphoneMac)!.rxBytesPerSec, closeTo(26214.4, 5.0));

      // 4. Legacy 859 MB/s spike already sitting in SQLite is scrubbed by pruneOldHistory
      svc.db.updateDeviceBandwidth(
        mac: iphoneMac,
        rxBytes: 999999999,
        txBytes: 100000,
        rxBytesPerSec: 859000000,
        txBytesPerSec: 1000,
        tsMs: nowMs - 60000,
      );
      svc.db.pruneOldHistory(retentionDays: 14, nowMs: nowMs + 30000);
      final remainingBw = svc.db.getBandwidthHistory(
        iphoneMac,
        sinceMs: nowMs - 86400000 * 3,
        maxPoints: 500,
      );
      expect(remainingBw.any((p) => p.rxBytesPerSec > 400000000), isFalse);
    });

    test('detects unusual nocturnal activity, IPv4 DHCP churn, packet errors, dormant return & respects exclusions',
        () async {
      final ctx = await createConfiguredService(
        anomalyConfig: const AnomalyConfig(
          emailCooldownMinutes: 120,
          learningHours: 24,
          dormantDays: 14,
          excludedMacs: ['AA:AA:AA:AA:AA:99'],
        ),
      );
      addTearDown(ctx.service.dispose);
      final svc = ctx.service;

      // 1. Unusual hour activity at 03:15 local time for a daytime-only laptop
      final nightDt = DateTime(2026, 12, 10, 3, 15);
      final nightMs = nightDt.millisecondsSinceEpoch;
      const laptopMac = 'D4:5D:64:AA:11:01';
      svc.db.upsertDevice(
        ServerDevice(
          mac: laptopMac,
          name: 'PC-Bureau',
          vendor: 'Apple',
          deviceType: 'Computer',
          ipAddress: '192.168.1.24',
          active: false,
          linkType: 'wifi6',
          interfaceName: 'Wi-Fi 6 GHz',
          trust: DeviceTrust.known,
          firstSeenMs: nightMs - 86400000 * 10,
          lastSeenMs: nightMs - 3600000 * 6,
          lastChangedMs: nightMs - 3600000 * 6,
        ),
        nowMs: nightMs - 3600000 * 6,
      );
      // Seed 5 previous days active only between 09:00 and 18:00
      for (int d = 1; d <= 5; d++) {
        for (int h = 9; h <= 18; h += 3) {
          final ts = DateTime(2026, 12, 10 - d, h, 0).millisecondsSinceEpoch;
          svc.db.updateDeviceBandwidth(
            mac: laptopMac,
            rxBytes: 1000000 * d,
            txBytes: 200000 * d,
            rxBytesPerSec: 250000,
            txBytesPerSec: 40000,
            tsMs: ts,
          );
        }
      }
      // Wake up at 03:15 with 200 Ko/s transfer -> unusualHourActivity!
      svc.recordWifiStationSample(
        mac: laptopMac,
        rxBytes: 9000000,
        txBytes: 2000000,
        rxBytesPerSec: 150000,
        txBytesPerSec: 80000,
        tsMs: nightMs,
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(
        svc.db
            .listAnomalies(mac: laptopMac)
            .any((a) => a.type == AnomalyType.unusualHourActivity),
        isTrue,
      );

      // 2. IPv4 DHCP churn (>= 3 distinct IPv4s in 1h)
      for (final (idx, ip) in const ['192.168.1.71', '192.168.1.72', '192.168.1.73'].indexed) {
        await svc.processLiveboxEvent({
          'data': {
            'handler': 'Devices.Device.$laptopMac',
            'object': {
              'reason': 'changed',
              'attributes': {'IPAddress': ip},
            },
          },
        }, nowMsOverride: nightMs + idx * 60000);
      }
      expect(
        svc.db
            .listAnomalies(mac: laptopMac)
            .any((a) => a.type == AnomalyType.ipv4Churn),
        isTrue,
      );

      // 3. Packet error burst from Statistics event
      await svc.processLiveboxEvent({
        'data': {
          'handler': 'Devices.Device.$laptopMac',
          'object': {
            'reason': 'Statistics',
            'attributes': {
              laptopMac: {
                'RxBytes': 10000000,
                'TxBytes': 3000000,
                'DeltaRxErrors': 42,
                'DeltaTxErrors': 18,
              },
            },
          },
        },
      }, nowMsOverride: nightMs + 300000);
      expect(
        svc.db
            .listAnomalies(mac: laptopMac)
            .any((a) => a.type == AnomalyType.packetErrors),
        isTrue,
      );

      // 4. Dormant device return after 20 days offline
      const dormantMac = '11:22:33:44:55:66';
      svc.db.upsertDevice(
        ServerDevice(
          mac: dormantMac,
          name: 'Old-Tablet',
          vendor: 'Samsung',
          deviceType: 'Tablet',
          ipAddress: '192.168.1.99',
          active: false,
          linkType: 'wifi5',
          interfaceName: 'Wi-Fi 5 GHz',
          trust: DeviceTrust.unknown,
          firstSeenMs: nightMs - 86400000 * 40,
          lastSeenMs: nightMs - 86400000 * 20,
          lastChangedMs: nightMs - 86400000 * 20,
        ),
        nowMs: nightMs - 86400000 * 20,
      );
      await svc.processLiveboxEvent({
        'data': {
          'handler': 'Devices.Device.$dormantMac',
          'object': {
            'reason': 'changed',
            'attributes': {'Active': '1'},
          },
        },
      }, nowMsOverride: nightMs);
      expect(
        svc.db
            .listAnomalies(mac: dormantMac)
            .any((a) => a.type == AnomalyType.dormantDeviceReturn),
        isTrue,
      );

      // 5. Excluded MAC generates zero anomalies even on huge packet errors
      const excludedMac = 'AA:AA:AA:AA:AA:99';
      svc.db.upsertDevice(
        ServerDevice(
          mac: excludedMac,
          name: 'Noisy-NAS',
          vendor: 'Synology',
          deviceType: 'NAS',
          ipAddress: '192.168.1.50',
          active: true,
          linkType: 'eth',
          interfaceName: 'ETH1',
          trust: DeviceTrust.known,
          firstSeenMs: nightMs - 86400000 * 30,
          lastSeenMs: nightMs,
          lastChangedMs: nightMs,
        ),
        nowMs: nightMs,
      );
      await svc.processLiveboxEvent({
        'data': {
          'handler': 'Devices.Device.$excludedMac',
          'object': {
            'reason': 'Statistics',
            'attributes': {
              excludedMac: {
                'RxBytes': 5000000,
                'TxBytes': 5000000,
                'DeltaRxErrors': 500,
                'DeltaTxErrors': 500,
              },
            },
          },
        },
      }, nowMsOverride: nightMs + 60000);
      expect(svc.db.listAnomalies(mac: excludedMac), isEmpty);
    });

    test('differential pruneOldHistory retains meaningful events while capping verbose telemetry',
        () {
      final db = MonitorDatabase.openInMemory();
      addTearDown(db.close);
      const nowMs = 1796200000000;

      // Insert 10-day-old meaningful event (should survive 30d retention!)
      db.insertEvent(
        deviceMac: 'AA:BB:CC:00:00:01',
        deviceName: 'NAS',
        reason: 'anomaly',
        summary: 'Old anomaly still within 30d',
        rawJson: '{}',
        tsMs: nowMs - const Duration(days: 10).inMilliseconds,
      );
      // Insert 3-day-old Statistics event (should be pruned by 48h telemetry cutoff!)
      db.insertEvent(
        deviceMac: 'AA:BB:CC:00:00:01',
        deviceName: 'NAS',
        reason: 'Statistics',
        summary: 'Old stats',
        rawJson: '{}',
        tsMs: nowMs - const Duration(days: 3).inMilliseconds,
      );
      // Insert recent Statistics event (should survive)
      db.insertEvent(
        deviceMac: 'AA:BB:CC:00:00:01',
        deviceName: 'NAS',
        reason: 'Statistics',
        summary: 'Recent stats',
        rawJson: '{}',
        tsMs: nowMs - const Duration(minutes: 5).inMilliseconds,
      );

      db.pruneOldHistory(retentionDays: 14, nowMs: nowMs);

      final remaining = db.listEvents(limit: 50);
      expect(remaining.any((e) => e.summary == 'Old anomaly still within 30d'), isTrue);
      expect(remaining.any((e) => e.summary == 'Old stats'), isFalse);
      expect(remaining.any((e) => e.summary == 'Recent stats'), isTrue);
    });

    test('muting a device from email alerts suppresses SMTP while keeping anomalies recorded in UI',
        () async {
      final ctx = await createConfiguredService(
        anomalyConfig: const AnomalyConfig(
          emailCooldownMinutes: 120,
          microCutDebounceSeconds: 20,
          flappingWindowMinutes: 30,
          flappingMinTransitions: 6,
        ),
      );
      addTearDown(ctx.service.dispose);
      final svc = ctx.service;

      const ringMac = '54:E0:19:F3:10:8A';
      const t0 = 1796300000000;
      svc.db.upsertDevice(
        ServerDevice(
          mac: ringMac,
          name: 'Ring-f3108a',
          vendor: 'Ring',
          deviceType: 'Camera',
          ipAddress: '192.168.1.18',
          active: true,
          linkType: 'wifi24',
          interfaceName: 'Wi-Fi 2.4 GHz',
          trust: DeviceTrust.known,
          firstSeenMs: t0 - 86400000 * 10,
          lastSeenMs: t0 - 60000,
          lastChangedMs: t0 - 60000,
        ),
        nowMs: t0 - 60000,
      );

      // Mute email alerts for Ring-f3108a (persisted in SQLite)
      final mutedRes = svc.setDeviceEmailMuted(ringMac, true);
      expect(mutedRes['muted'], isTrue);
      expect(
        svc.db.loadAnomalyConfig().normalizedEmailMutedMacs,
        contains(ringMac),
      );

      // Trigger genuine flapping (> 6 transitions with 45s duration each)
      var cursor = t0;
      for (int i = 0; i < 4; i++) {
        await svc.processLiveboxEvent({
          'data': {
            'handler': 'Devices.Device.$ringMac',
            'object': {'reason': 'changed', 'attributes': {'Active': '0'}},
          },
        }, nowMsOverride: cursor);
        cursor += 45000;
        await svc.processLiveboxEvent({
          'data': {
            'handler': 'Devices.Device.$ringMac',
            'object': {'reason': 'changed', 'attributes': {'Active': '1'}},
          },
        }, nowMsOverride: cursor);
        cursor += 45000;
      }

      // Anomaly IS recorded and visible in dashboard, but 0 emails sent!
      final detected = svc.db.listAnomalies(mac: ringMac);
      expect(detected, isNotEmpty);
      expect(detected.first.type, equals(AnomalyType.connectionFlapping));
      expect(detected.first.emailSent, isFalse);
      expect(ctx.sentEmails, isEmpty);

      // Unmute Ring-f3108a and trigger another anomaly (packet errors) -> email resumes!
      final unmutedRes = svc.setDeviceEmailMuted(ringMac, false);
      expect(unmutedRes['muted'], isFalse);
      expect(
        svc.db.loadAnomalyConfig().normalizedEmailMutedMacs,
        isNot(contains(ringMac)),
      );

      await svc.processLiveboxEvent({
        'data': {
          'handler': 'Devices.Device.$ringMac',
          'object': {
            'reason': 'Statistics',
            'attributes': {
              ringMac: {
                'RxBytes': 2000000,
                'TxBytes': 1000000,
                'DeltaRxErrors': 80,
                'DeltaTxErrors': 10,
              },
            },
          },
        },
      }, nowMsOverride: cursor + 60000);

      expect(ctx.sentEmails.length, equals(1));
      expect(ctx.sentEmails.first.subject, contains('Ring-f3108a'));
    });
  });
}
