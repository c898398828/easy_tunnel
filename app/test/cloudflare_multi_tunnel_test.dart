import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:easy_tunnel/models/tunnel_model.dart';
import 'package:easy_tunnel/providers/tunnel_provider.dart';
import 'package:easy_tunnel/services/cloudflare_api_service.dart';
import 'package:easy_tunnel/services/dependency_service.dart';
import 'package:easy_tunnel/services/docker_service.dart';
import 'package:easy_tunnel/services/port_monitor_service.dart';
import 'package:easy_tunnel/services/storage_service.dart';
import 'package:easy_tunnel/services/tunnel_engine.dart';

class _FakeStorage extends StorageService {
  AppConfig stored;
  final String _deviceId = 'dev12345-6789-abcd';

  _FakeStorage({AppConfig? initial})
      : stored = initial ?? AppConfig(),
        super(File('unused.json'));

  @override
  Future<AppConfig> load() async => stored;

  @override
  Future<void> save(AppConfig config) async {
    stored = config;
  }

  @override
  Future<String> loadOrCreateDeviceId() async => _deviceId;
}

class _FakeDeps extends DependencyService {
  _FakeDeps() : super(Directory.systemTemp);

  @override
  Future<String> resolveCloudflared() async => 'cmd';

  @override
  Future<String> resolveNgrok() async => 'cmd';
}

class _PortMonitorStub extends PortMonitorService {
  _PortMonitorStub()
      : super(runner: (e, a) async => ProcessResult(0, 0, '', ''));
}

class _DockerStub extends DockerService {
  _DockerStub() : super(runner: (e, a) async => ProcessResult(0, 0, '', ''));
}

class _MetricsCapturingEngine extends TunnelEngine {
  final Map<String, int?> capturedMetricsPorts = {};
  final bool emitUrlImmediately;

  _MetricsCapturingEngine({this.emitUrlImmediately = false});

  @override
  Future<Process> start(
    TunnelModel tunnel, {
    required String cloudflaredPath,
    required String ngrokPath,
    required void Function(String line) onLine,
    required void Function(String url) onUrl,
    int? metricsPort,
  }) async {
    capturedMetricsPorts[tunnel.id] = metricsPort;
    if (emitUrlImmediately) {
      onUrl('https://early-ready.trycloudflare.com');
    }
    return Process.start('cmd', ['/c', 'ping', '-n', '20', '127.0.0.1']);
  }
}

class _FakeCloudflareApi extends CloudflareApiService {
  List<CloudflareZone> zones = [
    const CloudflareZone(id: 'z1', name: 'example.com', accountId: 'acc1'),
  ];
  List<CloudflareTunnelSummary> remoteTunnels = [
    const CloudflareTunnelSummary(
      id: 'existing-tun',
      name: 'shared-legacy',
      status: 'healthy',
    ),
  ];
  final Map<String, List<CloudflareDnsRecord>> dnsByHostname = {};
  final List<String> createdTunnelNames = [];
  final List<String> deletedTunnelIds = [];
  final List<String> deletedDnsRecordIds = [];
  final List<Map<String, dynamic>> boundRoutes = [];
  final List<Map<String, dynamic>> removedRoutes = [];

  bool failOnBindRoute = false;
  bool failOnUpsertDns = false;
  int _tunSeq = 0;
  int _dnsSeq = 0;

  _FakeCloudflareApi() : super(apiToken: 'fake-api-token');

  @override
  Future<bool> verifyToken() async => true;

  @override
  Future<List<CloudflareZone>> listZones() async => List.of(zones);

  @override
  Future<List<CloudflareTunnelSummary>> listTunnels(String accountId) async =>
      List.of(remoteTunnels);

  @override
  Future<String> getTunnelToken(String accountId, String tunnelId) async =>
      'token-for-$tunnelId';

  @override
  Future<CloudflareCreatedTunnel> createTunnel({
    required String accountId,
    required String name,
  }) async {
    _tunSeq += 1;
    final id = 'created-tun-$_tunSeq';
    createdTunnelNames.add(name);
    remoteTunnels.add(
      CloudflareTunnelSummary(id: id, name: name, status: 'inactive'),
    );
    return CloudflareCreatedTunnel(
      id: id,
      name: name,
      token: 'token-for-$id',
    );
  }

  @override
  Future<void> deleteTunnel({
    required String accountId,
    required String tunnelId,
    bool cascade = true,
  }) async {
    deletedTunnelIds.add(tunnelId);
    remoteTunnels.removeWhere((t) => t.id == tunnelId);
  }

  @override
  Future<List<CloudflareDnsRecord>> findDnsConflicts({
    required String zoneId,
    required String hostname,
    String? expectedTunnelId,
    String? allowedRecordId,
  }) async {
    final normalized = hostname.trim().toLowerCase();
    final existing = dnsByHostname[normalized] ?? const [];
    final expectedContent = expectedTunnelId != null && expectedTunnelId.isNotEmpty
        ? '$expectedTunnelId.cfargotunnel.com'.toLowerCase()
        : null;
    return existing.where((r) {
      if (allowedRecordId != null && r.id == allowedRecordId) return false;
      if (expectedContent != null &&
          r.type.toUpperCase() == 'CNAME' &&
          r.content.trim().toLowerCase() == expectedContent) {
        return false;
      }
      return true;
    }).toList();
  }

  @override
  Future<void> bindTunnelRoute({
    required String accountId,
    required String tunnelId,
    required String hostname,
    required int localPort,
    bool replaceAll = false,
    String? previousHostname,
  }) async {
    if (failOnBindRoute) {
      throw Exception('simulated bind route failure');
    }
    boundRoutes.add({
      'tunnelId': tunnelId,
      'hostname': hostname.toLowerCase(),
      'previousHostname': previousHostname?.toLowerCase(),
      'localPort': localPort,
      'replaceAll': replaceAll,
    });
  }

  @override
  Future<void> removeTunnelRoute({
    required String accountId,
    required String tunnelId,
    required String hostname,
  }) async {
    removedRoutes.add({
      'tunnelId': tunnelId,
      'hostname': hostname.toLowerCase(),
    });
  }

  @override
  Future<String> upsertDnsCnameRecord({
    required String zoneId,
    required String hostname,
    required String tunnelId,
    String? existingRecordId,
    bool allowOverwrite = false,
  }) async {
    if (failOnUpsertDns) {
      throw Exception('simulated upsert dns failure');
    }
    final normalized = hostname.trim().toLowerCase();
    final target = '$tunnelId.cfargotunnel.com';
    final conflicts = await findDnsConflicts(
      zoneId: zoneId,
      hostname: normalized,
      expectedTunnelId: tunnelId,
      allowedRecordId: existingRecordId,
    );
    if (conflicts.isNotEmpty && !allowOverwrite) {
      throw CloudflareDnsConflictException(
        hostname: normalized,
        targetContent: target,
        conflictingRecords: conflicts,
      );
    }
    _dnsSeq += 1;
    final recId = 'dns-$_dnsSeq';
    dnsByHostname[normalized] = [
      CloudflareDnsRecord(
        id: recId,
        type: 'CNAME',
        name: normalized,
        content: target,
        proxied: true,
      ),
    ];
    return recId;
  }

  @override
  Future<void> deleteDnsRecord({
    required String zoneId,
    required String recordId,
  }) async {
    deletedDnsRecordIds.add(recordId);
    for (final list in dnsByHostname.values) {
      list.removeWhere((r) => r.id == recordId);
    }
  }
}

TunnelProvider _makeProvider({
  required _FakeStorage storage,
  required _FakeCloudflareApi api,
  TunnelEngine? engine,
}) {
  return TunnelProvider(
    storage: storage,
    deps: _FakeDeps(),
    engine: engine,
    portMonitor: _PortMonitorStub(),
    docker: _DockerStub(),
    cloudflareApiFactory: (_) => api,
  );
}

void main() {
  test('syncCloudflareAccount 不覆盖手动 Token 与 Tunnel ID，手动模式 init 不自动同步',
      () async {
    final api = _FakeCloudflareApi();
    final storage = _FakeStorage(
      initial: AppConfig(
        settings: AppSettings(
          cloudflareAuthMode: 'manual',
          cloudflareToken: 'manual-secret-token',
          cloudflareApiToken: 'api-token',
          cloudflareTunnelId: 'user-pinned-tun',
        ),
      ),
    );
    final provider = _makeProvider(storage: storage, api: api);
    await provider.init();

    // manual 模式下 init 不会触发同步
    expect(provider.cloudflareZones, isEmpty);
    expect(provider.settings.cloudflareToken, 'manual-secret-token');
    expect(provider.settings.cloudflareTunnelId, 'user-pinned-tun');

    // 显式调用 syncCloudflareAccount 时也不覆盖用户既有 Token 和 Tunnel ID
    final ok = await provider.syncCloudflareAccount();
    expect(ok, isTrue);
    expect(provider.cloudflareZones.length, 1);
    expect(provider.settings.cloudflareToken, 'manual-secret-token');
    expect(provider.settings.cloudflareTunnelId, 'user-pinned-tun');
    provider.dispose();
  });

  test('createCloudflareCustomTunnel 默认创建每条记录专属独立 Tunnel 并写入元数据', () async {
    final api = _FakeCloudflareApi();
    final storage = _FakeStorage(
      initial: AppConfig(
        settings: AppSettings(
          cloudflareAuthMode: 'api',
          cloudflareApiToken: 'api-token',
          cloudflareAccountId: 'acc1',
        ),
      ),
    );
    final provider = _makeProvider(storage: storage, api: api);
    await provider.init();

    final created = await provider.createCloudflareCustomTunnel(
      name: 'Web API',
      targetPort: 3000,
      hostname: 'api.example.com',
      zoneId: 'z1',
    );

    expect(created.managedByApp, isTrue);
    expect(created.cloudflareTunnelId, 'created-tun-1');
    expect(created.cloudflareTunnelName, startsWith('easy-tunnel-dev123-'));
    expect(created.token, 'token-for-created-tun-1');
    expect(created.zoneId, 'z1');
    expect(created.dnsRecordId, 'dns-1');
    expect(api.boundRoutes.single['replaceAll'], isTrue);
    provider.dispose();
  });

  test('createCloudflareCustomTunnel 检测到 DNS 冲突时在创建远端 Tunnel 前即中止', () async {
    final api = _FakeCloudflareApi();
    api.dnsByHostname['taken.example.com'] = [
      const CloudflareDnsRecord(
        id: 'other-rec',
        type: 'CNAME',
        name: 'taken.example.com',
        content: 'other-device.cfargotunnel.com',
        proxied: true,
      ),
    ];
    final storage = _FakeStorage(
      initial: AppConfig(
        settings: AppSettings(
          cloudflareAuthMode: 'api',
          cloudflareApiToken: 'api-token',
          cloudflareAccountId: 'acc1',
        ),
      ),
    );
    final provider = _makeProvider(storage: storage, api: api);
    await provider.init();

    await expectLater(
      () => provider.createCloudflareCustomTunnel(
        name: 'Taken',
        targetPort: 8080,
        hostname: 'taken.example.com',
        zoneId: 'z1',
        allowOverwriteDns: false,
      ),
      throwsA(isA<CloudflareDnsConflictException>()),
    );
    expect(api.createdTunnelNames, isEmpty);
    expect(provider.tunnels, isEmpty);
    provider.dispose();
  });

  test('createCloudflareCustomTunnel 在写路由失败时自动回滚删除新建的远端 Tunnel', () async {
    final api = _FakeCloudflareApi()..failOnBindRoute = true;
    final storage = _FakeStorage(
      initial: AppConfig(
        settings: AppSettings(
          cloudflareAuthMode: 'api',
          cloudflareApiToken: 'api-token',
          cloudflareAccountId: 'acc1',
        ),
      ),
    );
    final provider = _makeProvider(storage: storage, api: api);
    await provider.init();

    await expectLater(
      () => provider.createCloudflareCustomTunnel(
        name: 'Rollback',
        targetPort: 8080,
        hostname: 'rb.example.com',
        zoneId: 'z1',
      ),
      throwsException,
    );
    expect(api.createdTunnelNames.length, 1);
    expect(api.deletedTunnelIds, ['created-tun-1']);
    expect(provider.tunnels, isEmpty);
    provider.dispose();
  });

  test('updateTunnelWithCloudSync 同步端口和域名变更并清理旧托管 DNS', () async {
    final api = _FakeCloudflareApi();
    final storage = _FakeStorage(
      initial: AppConfig(
        settings: AppSettings(
          cloudflareAuthMode: 'api',
          cloudflareApiToken: 'api-token',
          cloudflareAccountId: 'acc1',
        ),
      ),
    );
    final provider = _makeProvider(storage: storage, api: api);
    await provider.init();

    final created = await provider.createCloudflareCustomTunnel(
      name: 'App',
      targetPort: 3000,
      hostname: 'v1.example.com',
      zoneId: 'z1',
    );

    await provider.updateTunnelWithCloudSync(
      created.copyWith(
        name: 'App V2',
        targetPort: 4000,
        customDomain: 'v2.example.com',
      ),
      zoneId: 'z1',
    );

    final updated = provider.tunnelById(created.id)!;
    expect(updated.name, 'App V2');
    expect(updated.targetPort, 4000);
    expect(updated.customDomain, 'v2.example.com');
    expect(api.boundRoutes.last['localPort'], 4000);
    expect(api.boundRoutes.last['hostname'], 'v2.example.com');
    expect(api.deletedDnsRecordIds, ['dns-1']);
    provider.dispose();
  });

  test('migrateLegacyCloudflareTunnel 将旧版共享记录迁移为独立 Tunnel', () async {
    final api = _FakeCloudflareApi();
    api.dnsByHostname['legacy.example.com'] = [
      const CloudflareDnsRecord(
        id: 'legacy-dns',
        type: 'CNAME',
        name: 'legacy.example.com',
        content: 'existing-tun.cfargotunnel.com',
        proxied: true,
      ),
    ];
    final legacyTunnel = TunnelModel(
      id: 'leg1',
      name: 'Legacy Web',
      targetPort: 3000,
      provider: 'cloudflare',
      mode: 'custom',
      customDomain: 'legacy.example.com',
    );
    final storage = _FakeStorage(
      initial: AppConfig(
        tunnels: [legacyTunnel],
        settings: AppSettings(
          cloudflareAuthMode: 'api',
          cloudflareApiToken: 'api-token',
          cloudflareAccountId: 'acc1',
        ),
      ),
    );
    final provider = _makeProvider(storage: storage, api: api);
    await provider.init();

    expect(provider.tunnelById('leg1')!.isLegacySharedCloudflare, isTrue);

    // 首次不确认覆盖时抛冲突，且不提前创建远端 Tunnel
    await expectLater(
      () => provider.migrateLegacyCloudflareTunnel('leg1'),
      throwsA(isA<CloudflareDnsConflictException>()),
    );
    expect(api.createdTunnelNames, isEmpty);

    // 确认覆盖后完成迁移
    await provider.migrateLegacyCloudflareTunnel(
      'leg1',
      allowOverwriteDns: true,
    );
    final migrated = provider.tunnelById('leg1')!;
    expect(migrated.managedByApp, isTrue);
    expect(migrated.hasDedicatedCloudflareTunnel, isTrue);
    expect(migrated.isLegacySharedCloudflare, isFalse);
    expect(migrated.cloudflareTunnelId, 'created-tun-1');
    expect(migrated.token, 'token-for-created-tun-1');
    provider.dispose();
  });

  test('removeTunnel 仅对 managedByApp 隧道执行云端资源删除，外部绑定绝不误删', () async {
    final api = _FakeCloudflareApi();
    final storage = _FakeStorage(
      initial: AppConfig(
        settings: AppSettings(
          cloudflareAuthMode: 'api',
          cloudflareApiToken: 'api-token',
          cloudflareAccountId: 'acc1',
        ),
      ),
    );
    final provider = _makeProvider(storage: storage, api: api);
    await provider.init();

    final managed = await provider.createCloudflareCustomTunnel(
      name: 'Managed',
      targetPort: 3000,
      hostname: 'm.example.com',
      zoneId: 'z1',
    );

    final external = await provider.createCloudflareCustomTunnel(
      name: 'External',
      targetPort: 3001,
      hostname: 'e.example.com',
      zoneId: 'z1',
      existingTunnelId: 'existing-tun',
    );

    await provider.removeTunnel(external.id, deleteCloudResources: true);
    expect(api.deletedTunnelIds, isEmpty);

    await provider.removeTunnel(managed.id, deleteCloudResources: true);
    expect(api.deletedTunnelIds, ['created-tun-1']);
    expect(api.deletedDnsRecordIds, ['dns-1']);
    provider.dispose();
  });

  test('多条 Cloudflare 隧道并发启动分配互不冲突的独立 metrics 端口', () async {
    final api = _FakeCloudflareApi();
    final engine = _MetricsCapturingEngine();
    final storage = _FakeStorage(
      initial: AppConfig(
        settings: AppSettings(metricsPort: 23456),
      ),
    );
    final provider = _makeProvider(storage: storage, api: api, engine: engine);

    await provider.addTunnel(TunnelModel(
      id: 't1',
      name: 'Web1',
      targetPort: 3000,
      provider: 'cloudflare',
      mode: 'custom',
      customDomain: 'a.example.com',
      token: 'tok1',
    ));
    await provider.addTunnel(TunnelModel(
      id: 't2',
      name: 'Web2',
      targetPort: 3001,
      provider: 'cloudflare',
      mode: 'custom',
      customDomain: 'b.example.com',
      token: 'tok2',
    ));

    await provider.startTunnel('t1');
    await provider.startTunnel('t2');

    final p1 = engine.capturedMetricsPorts['t1'];
    final p2 = engine.capturedMetricsPorts['t2'];
    expect(p1, isNotNull);
    expect(p2, isNotNull);
    expect(p1, isNot(equals(p2)));
    expect(provider.tunnelById('t1')!.metricsUrl, 'http://127.0.0.1:$p1/metrics');
    expect(provider.tunnelById('t2')!.metricsUrl, 'http://127.0.0.1:$p2/metrics');

    await provider.stopAll();
    provider.dispose();
  });

  test('start 同步触发 onUrl 时竞态修复后仍正确进入 running 状态', () async {
    final api = _FakeCloudflareApi();
    final engine = _MetricsCapturingEngine(emitUrlImmediately: true);
    final storage = _FakeStorage();
    final provider = _makeProvider(storage: storage, api: api, engine: engine);

    await provider.addTunnel(TunnelModel(
      id: 'fast',
      name: 'Fast',
      targetPort: 8080,
      provider: 'cloudflare',
      mode: 'quick',
    ));
    await provider.startTunnel('fast');

    final t = provider.tunnelById('fast')!;
    expect(t.status, TunnelStatus.running);
    expect(t.publicUrl, 'https://early-ready.trycloudflare.com');

    await provider.stopAll();
    provider.dispose();
  });
}
