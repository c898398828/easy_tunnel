import 'dart:async';
import 'dart:convert';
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
  bool failNextSave = false;

  _FakeStorage({AppConfig? initial})
    : stored = initial ?? AppConfig(),
      super(File('unused.json'));

  @override
  Future<AppConfig> load() async => stored;

  @override
  File get usageHistoryFile => File(
    '${Directory.systemTemp.path}/easy-tunnel-test-usage-$pid-${identityHashCode(this)}.json',
  );

  @override
  Future<void> save(AppConfig config) async {
    if (failNextSave &&
        !config.settings.pendingCloudCleanups.any(
          (item) =>
              item.expectedTunnelName != null ||
              (item.resourceType == 'dns_restore' &&
                  item.status == 'needs_verification' &&
                  item.recordId != null),
        )) {
      failNextSave = false;
      throw const FileSystemException('simulated disk full');
    }
    stored = AppConfig.fromJson(config.toJson());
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

class _BlockedFailingStorage extends _FakeStorage {
  final saving = Completer<void>();
  final release = Completer<void>();
  bool _blocked = false;

  @override
  Future<void> save(AppConfig config) async {
    if (!_blocked &&
        !config.settings.pendingCloudCleanups.any(
          (item) =>
              item.expectedTunnelName != null ||
              (item.resourceType == 'dns_restore' &&
                  item.status == 'needs_verification' &&
                  item.recordId != null),
        )) {
      _blocked = true;
      saving.complete();
      await release.future;
      throw const FileSystemException('first configuration save failed');
    }
    await super.save(config);
  }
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
  final Map<String, void Function(String line)> onLineCallbacks = {};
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
    onLineCallbacks[tunnel.id] = onLine;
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
  final Map<String, Map<String, dynamic>> configurations = {};

  final List<String> callOrder = [];

  bool failOnBindRoute = false;
  bool failOnUpsertDns = false;
  bool failOnDeleteTunnel = false;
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
    configurations[id] = {
      'ingress': [
        {'service': 'http_status:404'},
      ],
    };
    return CloudflareCreatedTunnel(id: id, name: name, token: 'token-for-$id');
  }

  @override
  Future<void> deleteTunnel({
    required String accountId,
    required String tunnelId,
    bool cascade = true,
  }) async {
    callOrder.add('deleteTunnel:$tunnelId');
    if (failOnDeleteTunnel) {
      throw Exception('simulated delete tunnel failure');
    }
    deletedTunnelIds.add(tunnelId);
    remoteTunnels.removeWhere((t) => t.id == tunnelId);
    configurations.remove(tunnelId);
  }

  @override
  Future<List<CloudflareDnsRecord>> listDnsRecords({
    required String zoneId,
    required String hostname,
  }) async {
    final normalized = hostname.trim().toLowerCase();
    return List.of(dnsByHostname[normalized] ?? const []);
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
    final expectedContent =
        expectedTunnelId != null && expectedTunnelId.isNotEmpty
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
    int? expectedLocalPort,
    bool replaceAll = false,
    String? previousHostname,
    bool rejectExistingHostname = false,
    void Function(Map<String, dynamic> previous, Map<String, dynamic> written)?
    onBeforeWrite,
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
    await super.bindTunnelRoute(
      accountId: accountId,
      tunnelId: tunnelId,
      hostname: hostname,
      localPort: localPort,
      expectedLocalPort: expectedLocalPort,
      replaceAll: replaceAll,
      previousHostname: previousHostname,
      rejectExistingHostname: rejectExistingHostname,
      onBeforeWrite: onBeforeWrite,
    );
  }

  @override
  Future<Map<String, dynamic>?> getTunnelConfiguration({
    required String accountId,
    required String tunnelId,
  }) async => configurations[tunnelId];

  @override
  Future<void> setTunnelConfiguration({
    required String accountId,
    required String tunnelId,
    required Map<String, dynamic> configuration,
  }) async {
    configurations[tunnelId] =
        jsonDecode(jsonEncode(configuration)) as Map<String, dynamic>;
  }

  @override
  Future<void> removeTunnelRoute({
    required String accountId,
    required String tunnelId,
    required String hostname,
    int? expectedLocalPort,
  }) async {
    removedRoutes.add({
      'tunnelId': tunnelId,
      'hostname': hostname.toLowerCase(),
    });
    await super.removeTunnelRoute(
      accountId: accountId,
      tunnelId: tunnelId,
      hostname: hostname,
      expectedLocalPort: expectedLocalPort,
    );
  }

  @override
  Future<String> createDnsRecord({
    required String zoneId,
    required String type,
    required String name,
    required String content,
    bool proxied = true,
    int ttl = 1,
    Map<String, dynamic> attributes = const {},
  }) async {
    final id = 'dns-restored-${++_dnsSeq}';
    dnsByHostname
        .putIfAbsent(name, () => [])
        .add(
          CloudflareDnsRecord(
            id: id,
            type: type,
            name: name,
            content: content,
            proxied: proxied,
            ttl: ttl,
            attributes: attributes,
          ),
        );
    return id;
  }

  @override
  Future<String> updateDnsRecord({
    required String zoneId,
    required String recordId,
    required String type,
    required String name,
    required String content,
    bool proxied = true,
    int ttl = 1,
    Map<String, dynamic> attributes = const {},
  }) async {
    dnsByHostname[name] = [
      CloudflareDnsRecord(
        id: recordId,
        type: type,
        name: name,
        content: content,
        proxied: proxied,
        ttl: ttl,
        attributes: attributes,
      ),
    ];
    return recordId;
  }

  @override
  Future<String> upsertDnsCnameRecord({
    required String zoneId,
    required String hostname,
    required String tunnelId,
    String? existingRecordId,
    bool allowOverwrite = false,
    bool createOnly = false,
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
  Future<CloudflareDnsRecord?> getDnsRecord({
    required String zoneId,
    required String recordId,
  }) async {
    for (final list in dnsByHostname.values) {
      for (final r in list) {
        if (r.id == recordId) return r;
      }
    }
    return null;
  }

  @override
  Future<void> deleteDnsRecord({
    required String zoneId,
    required String recordId,
  }) async {
    callOrder.add('deleteDns:$recordId');
    deletedDnsRecordIds.add(recordId);
    for (final list in dnsByHostname.values) {
      list.removeWhere((r) => r.id == recordId);
    }
  }
}

class _Review3CloudflareApi extends _FakeCloudflareApi {
  final Map<String, Map<String, int>> routePorts = {};
  bool loseDnsResponse = false;
  bool failDnsCleanup = false;
  bool failVerificationAfterResponseLoss = false;
  bool _dnsResponseLost = false;
  Completer<void>? bindingGate;
  final bindingEntered = Completer<void>();

  @override
  Future<void> deleteTunnel({
    required String accountId,
    required String tunnelId,
    bool cascade = true,
  }) async {
    await super.deleteTunnel(
      accountId: accountId,
      tunnelId: tunnelId,
      cascade: cascade,
    );
    routePorts.remove(tunnelId);
  }

  @override
  Future<void> bindTunnelRoute({
    required String accountId,
    required String tunnelId,
    required String hostname,
    required int localPort,
    int? expectedLocalPort,
    bool replaceAll = false,
    String? previousHostname,
    bool rejectExistingHostname = false,
    void Function(Map<String, dynamic> previous, Map<String, dynamic> written)?
    onBeforeWrite,
  }) async {
    if (!bindingEntered.isCompleted) bindingEntered.complete();
    await bindingGate?.future;
    await super.bindTunnelRoute(
      accountId: accountId,
      tunnelId: tunnelId,
      hostname: hostname,
      localPort: localPort,
      expectedLocalPort: expectedLocalPort,
      replaceAll: replaceAll,
      previousHostname: previousHostname,
      rejectExistingHostname: rejectExistingHostname,
      onBeforeWrite: onBeforeWrite,
    );
    final routes = routePorts.putIfAbsent(tunnelId, () => {});
    if (replaceAll) routes.clear();
    if (previousHostname != null) routes.remove(previousHostname);
    routes[hostname] = localPort;
  }

  @override
  Future<Map<String, dynamic>?> getTunnelConfiguration({
    required String accountId,
    required String tunnelId,
  }) async => {
    'ingress': [
      for (final route in (routePorts[tunnelId] ?? {}).entries)
        {'hostname': route.key, 'service': 'http://localhost:${route.value}'},
      {'service': 'http_status:404'},
    ],
  };

  @override
  Future<void> setTunnelConfiguration({
    required String accountId,
    required String tunnelId,
    required Map<String, dynamic> configuration,
  }) async {
    await super.setTunnelConfiguration(
      accountId: accountId,
      tunnelId: tunnelId,
      configuration: configuration,
    );
    routePorts[tunnelId] = {
      for (final rule
          in (configuration['ingress'] as List? ?? []).whereType<Map>())
        if (rule['hostname'] != null)
          rule['hostname'] as String: Uri.parse(rule['service'] as String).port,
    };
  }

  @override
  Future<void> removeTunnelRoute({
    required String accountId,
    required String tunnelId,
    required String hostname,
    int? expectedLocalPort,
  }) async {
    await super.removeTunnelRoute(
      accountId: accountId,
      tunnelId: tunnelId,
      hostname: hostname,
      expectedLocalPort: expectedLocalPort,
    );
    routePorts[tunnelId]?.remove(hostname);
  }

  @override
  Future<String> upsertDnsCnameRecord({
    required String zoneId,
    required String hostname,
    required String tunnelId,
    String? existingRecordId,
    bool allowOverwrite = false,
    bool createOnly = false,
  }) async {
    final previous = dnsByHostname[hostname]?.firstOrNull;
    final createdId = await super.upsertDnsCnameRecord(
      zoneId: zoneId,
      hostname: hostname,
      tunnelId: tunnelId,
      existingRecordId: existingRecordId,
      allowOverwrite: allowOverwrite,
      createOnly: createOnly,
    );
    final recordId = !createOnly && previous?.type == 'CNAME'
        ? previous!.id
        : createdId;
    dnsByHostname[hostname] = [
      CloudflareDnsRecord(
        id: recordId,
        type: 'CNAME',
        name: hostname,
        content: '$tunnelId.cfargotunnel.com',
        proxied: true,
      ),
    ];
    if (loseDnsResponse) {
      _dnsResponseLost = true;
      throw const SocketException('response lost after remote DNS write');
    }
    return recordId;
  }

  @override
  Future<List<CloudflareDnsRecord>> listDnsRecords({
    required String zoneId,
    required String hostname,
  }) async {
    if (_dnsResponseLost && failVerificationAfterResponseLoss) {
      throw const SocketException('DNS read-back unavailable');
    }
    return super.listDnsRecords(zoneId: zoneId, hostname: hostname);
  }

  @override
  Future<String> createDnsRecord({
    required String zoneId,
    required String type,
    required String name,
    required String content,
    bool proxied = true,
    int ttl = 1,
    Map<String, dynamic> attributes = const {},
  }) async {
    final recordId = 'restored-${dnsByHostname[name]?.length ?? 0}';
    dnsByHostname
        .putIfAbsent(name, () => [])
        .add(
          CloudflareDnsRecord(
            id: recordId,
            type: type,
            name: name,
            content: content,
            proxied: proxied,
            ttl: ttl,
            attributes: attributes,
          ),
        );
    return recordId;
  }

  @override
  Future<String> updateDnsRecord({
    required String zoneId,
    required String recordId,
    required String type,
    required String name,
    required String content,
    bool proxied = true,
    int ttl = 1,
    Map<String, dynamic> attributes = const {},
  }) async {
    dnsByHostname[name] = [
      CloudflareDnsRecord(
        id: recordId,
        type: type,
        name: name,
        content: content,
        proxied: proxied,
        ttl: ttl,
        attributes: attributes,
      ),
    ];
    return recordId;
  }

  @override
  Future<void> deleteDnsRecord({
    required String zoneId,
    required String recordId,
  }) async {
    if (failDnsCleanup) throw const SocketException('DNS cleanup unavailable');
    await super.deleteDnsRecord(zoneId: zoneId, recordId: recordId);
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
  test(
    'syncCloudflareAccount 不覆盖手动 Token 与 Tunnel ID，手动模式 init 不自动同步',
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
    },
  );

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
    expect(created.bindingMode, 'dedicated');
    expect(created.ownerDeviceId, 'dev12345-6789-abcd');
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

  test('改域名保留原域名的路径规则及 DNS，路径流量继续可路由', () async {
    final api = _FakeCloudflareApi();
    final storage = _FakeStorage();
    final provider = _makeProvider(storage: storage, api: api);
    addTearDown(provider.dispose);
    provider.deviceId = 'dev12345-6789-abcd';
    provider.settings
      ..cloudflareApiToken = 'api-token'
      ..cloudflareAccountId = 'acc1';
    provider.cloudflareZones = api.zones;
    final tunnel = await provider.createCloudflareCustomTunnel(
      name: 'App',
      targetPort: 3000,
      hostname: 'old.example.com',
      zoneId: 'z1',
    );
    final oldDnsId = tunnel.dnsRecordId;
    final pathRule = {
      'hostname': 'old.example.com',
      'path': '^/api/',
      'service': 'http://localhost:7000',
    };
    (api.configurations[tunnel.cloudflareTunnelId]!['ingress'] as List).insert(
      0,
      pathRule,
    );

    await provider.updateTunnelWithCloudSync(
      tunnel.copyWith(customDomain: 'new.example.com', targetPort: 8080),
      zoneId: 'z1',
    );

    final ingress =
        api.configurations[tunnel.cloudflareTunnelId]!['ingress'] as List;
    expect(ingress.first, pathRule);
    expect(api.dnsByHostname['old.example.com']!.single.id, oldDnsId);
    expect(api.deletedDnsRecordIds, isNot(contains(oldDnsId)));
    expect(tunnel.customDomain, 'new.example.com');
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

    await expectLater(
      provider.removeTunnel(external.id, deleteCloudResources: true),
      throwsStateError,
    );
    expect(provider.tunnelById(external.id), same(external));
    await provider.removeTunnel(external.id);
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
      initial: AppConfig(settings: AppSettings(metricsPort: 23456)),
    );
    final provider = _makeProvider(storage: storage, api: api, engine: engine);

    await provider.addTunnel(
      TunnelModel(
        id: 't1',
        name: 'Web1',
        targetPort: 3000,
        provider: 'cloudflare',
        mode: 'custom',
        customDomain: 'a.example.com',
        token: 'tok1',
      ),
    );
    await provider.addTunnel(
      TunnelModel(
        id: 't2',
        name: 'Web2',
        targetPort: 3001,
        provider: 'cloudflare',
        mode: 'custom',
        customDomain: 'b.example.com',
        token: 'tok2',
      ),
    );

    await provider.startTunnel('t1');
    await provider.startTunnel('t2');

    final p1 = engine.capturedMetricsPorts['t1'];
    final p2 = engine.capturedMetricsPorts['t2'];
    expect(p1, isNotNull);
    expect(p2, isNotNull);
    expect(p1, isNot(equals(p2)));
    expect(
      provider.tunnelById('t1')!.metricsUrl,
      'http://127.0.0.1:$p1/metrics',
    );
    expect(
      provider.tunnelById('t2')!.metricsUrl,
      'http://127.0.0.1:$p2/metrics',
    );

    await provider.stopAll();
    provider.dispose();
  });

  test('start 同步触发 onUrl 时保留早到 URL 且不提前上线，收到连接注册后进入 running', () async {
    final api = _FakeCloudflareApi();
    final engine = _MetricsCapturingEngine(emitUrlImmediately: true);
    final storage = _FakeStorage();
    final provider = _makeProvider(storage: storage, api: api, engine: engine);

    await provider.addTunnel(
      TunnelModel(
        id: 'fast',
        name: 'Fast',
        targetPort: 8080,
        provider: 'cloudflare',
        mode: 'quick',
      ),
    );
    await provider.startTunnel('fast');

    final t = provider.tunnelById('fast')!;
    // 仅收到早到 URL 但未注册连接时：URL 不丢失，状态保持 starting
    expect(t.publicUrl, 'https://early-ready.trycloudflare.com');
    expect(t.status, TunnelStatus.starting);

    // 收到连接注册日志后进入 running 且保留原 URL
    engine.onLineCallbacks['fast']!(
      'INF Registered tunnel connection connIndex=0 connection=test',
    );
    expect(t.status, TunnelStatus.running);
    expect(t.publicUrl, 'https://early-ready.trycloudflare.com');

    await provider.stopAll();
    provider.dispose();
  });

  test('removeTunnel 检测到 DNS 已被其他设备覆盖时跳过删除，且先删 Tunnel 再删 DNS', () async {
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

    final t1 = await provider.createCloudflareCustomTunnel(
      name: 'DeviceA',
      targetPort: 3000,
      hostname: 'shared.example.com',
      zoneId: 'z1',
    );
    final t2 = await provider.createCloudflareCustomTunnel(
      name: 'OrderCheck',
      targetPort: 3001,
      hostname: 'own.example.com',
      zoneId: 'z1',
    );

    // 模拟另一台设备覆盖了 shared.example.com，但 Cloudflare 复用了原 recordId (dns-1)
    api.dnsByHostname['shared.example.com'] = [
      const CloudflareDnsRecord(
        id: 'dns-1',
        type: 'CNAME',
        name: 'shared.example.com',
        content: 'device-b-tun.cfargotunnel.com',
        proxied: true,
      ),
    ];

    await provider.removeTunnel(t1.id, deleteCloudResources: true);
    expect(api.deletedTunnelIds, ['created-tun-1']);
    expect(api.deletedDnsRecordIds, isEmpty);
    expect(api.dnsByHostname['shared.example.com']?.single.id, 'dns-1');

    // 正常归属自己的记录：应先删 Tunnel 再删 DNS
    api.callOrder.clear();
    await provider.removeTunnel(t2.id, deleteCloudResources: true);
    expect(api.callOrder, ['deleteTunnel:created-tun-2', 'deleteDns:dns-2']);
    provider.dispose();
  });

  test(
    'updateTunnelWithCloudSync 始终增量写 Ingress，且改域名写 DNS 失败时回滚 Ingress',
    () async {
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
        hostname: 'old.example.com',
        zoneId: 'z1',
      );

      // 修改端口时必须使用 replaceAll: false，避免清空复用该 Tunnel 的其他规则
      await provider.updateTunnelWithCloudSync(
        created.copyWith(targetPort: 3005),
        zoneId: 'z1',
      );
      expect(api.boundRoutes.last['replaceAll'], isFalse);

      // 修改域名但 DNS 写入失败时，应回滚 Ingress 回旧域名与旧端口
      api.failOnUpsertDns = true;
      await expectLater(
        () => provider.updateTunnelWithCloudSync(
          provider
              .tunnelById(created.id)!
              .copyWith(targetPort: 4000, customDomain: 'broken.example.com'),
          zoneId: 'z1',
        ),
        throwsException,
      );
      final restoredIngress =
          api.configurations[created.cloudflareTunnelId]!['ingress'] as List;
      expect(
        restoredIngress
            .whereType<Map>()
            .where((rule) => rule['hostname'] == 'old.example.com')
            .single['service'],
        'http://localhost:3005',
      );
      expect(
        restoredIngress.whereType<Map>().where(
          (rule) => rule['hostname'] == 'broken.example.com',
        ),
        isEmpty,
      );
      expect(provider.tunnelById(created.id)!.customDomain, 'old.example.com');
      provider.dispose();
    },
  );

  test(
    'createCloudflareCustomTunnel 复用已有 Tunnel 且写 DNS 失败时自动回滚新增 Ingress',
    () async {
      final api = _FakeCloudflareApi()..failOnUpsertDns = true;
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
          name: 'ReuseRollback',
          targetPort: 3002,
          hostname: 'reuse.example.com',
          zoneId: 'z1',
          existingTunnelId: 'existing-tun',
        ),
        throwsException,
      );
      expect(api.configurations['existing-tun'], <String, dynamic>{});
      expect(provider.settings.pendingCloudCleanups, isEmpty);
      expect(provider.tunnels, isEmpty);
      provider.dispose();
    },
  );

  test('migrateLegacyCloudflareTunnel 本地保存失败时确认 DNS 已恢复后回收新 Tunnel', () async {
    final api = _FakeCloudflareApi();
    final legacyTunnel = TunnelModel(
      id: 'leg-persist',
      name: 'Legacy Persist',
      targetPort: 3000,
      provider: 'cloudflare',
      mode: 'custom',
      customDomain: 'keep.example.com',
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
    // 等待 init 后台触发的 syncCloudflareAccount 落盘完成，再注入迁移落盘失败
    await provider.syncCloudflareAccount();

    storage.failNextSave = true;
    await expectLater(
      () => provider.migrateLegacyCloudflareTunnel('leg-persist'),
      throwsA(isA<FileSystemException>()),
    );
    expect(api.deletedTunnelIds, ['created-tun-1']);
    expect(api.dnsByHostname['keep.example.com'], isEmpty);
    expect(
      provider.tunnelById('leg-persist')!.isLegacySharedCloudflare,
      isTrue,
    );
    provider.dispose();
  });

  test('syncCloudflareAccount 切换新 API Token 时自动重置旧的 Account ID', () async {
    final api = _FakeCloudflareApi()
      ..zones = [
        const CloudflareZone(
          id: 'z-new',
          name: 'new.org',
          accountId: 'acc-new',
        ),
      ];
    final storage = _FakeStorage(
      initial: AppConfig(
        settings: AppSettings(
          cloudflareAuthMode: 'api',
          cloudflareApiToken: 'old-api-token',
          cloudflareAccountId: 'acc-old',
        ),
      ),
    );
    final provider = _makeProvider(storage: storage, api: api);
    await provider.init();

    final ok = await provider.syncCloudflareAccount(token: 'brand-new-token');
    expect(ok, isTrue);
    expect(provider.settings.cloudflareAccountId, 'acc-new');
    provider.dispose();
  });

  group('2786494 第三轮云端资源回归', () {
    TunnelProvider ready(_FakeStorage storage, _Review3CloudflareApi api) {
      final provider = _makeProvider(storage: storage, api: api);
      provider.deviceId = 'dev12345-6789-abcd';
      provider.settings
        ..cloudflareApiToken = 'api-token'
        ..cloudflareAccountId = 'acc1';
      provider.cloudflareZones = api.zones;
      provider.cloudflareTunnels = List.of(api.remoteTunnels);
      addTearDown(provider.dispose);
      return provider;
    }

    test('删除自动创建记录时保留另一条记录复用的 Tunnel', () async {
      final api = _Review3CloudflareApi();
      final provider = ready(_FakeStorage(), api);
      final first = await provider.createCloudflareCustomTunnel(
        name: 'A',
        targetPort: 3000,
        zoneId: 'z1',
        hostname: 'a.example.com',
      );
      final second = await provider.createCloudflareCustomTunnel(
        name: 'B',
        targetPort: 8080,
        zoneId: 'z1',
        hostname: 'b.example.com',
        existingTunnelId: first.cloudflareTunnelId,
      );

      await expectLater(
        provider.removeTunnel(first.id, deleteCloudResources: true),
        throwsStateError,
      );
      expect(provider.tunnelById(first.id), same(first));

      expect(api.deletedTunnelIds, isEmpty);
      expect(provider.tunnelById(second.id), same(second));
      expect(
        api.dnsByHostname['b.example.com']!.single.content,
        '${second.cloudflareTunnelId}.cfargotunnel.com',
      );
    });

    test('复制自其他设备的受管记录只能移除本地配置', () async {
      final api = _Review3CloudflareApi();
      final provider = ready(_FakeStorage(), api);
      final tunnel = await provider.createCloudflareCustomTunnel(
        name: 'Copied',
        targetPort: 3000,
        zoneId: 'z1',
        hostname: 'copy.example.com',
      );
      tunnel.ownerDeviceId = 'another-device';

      await expectLater(
        provider.removeTunnel(tunnel.id, deleteCloudResources: true),
        throwsStateError,
      );
      expect(provider.tunnelById(tunnel.id), same(tunnel));
      await provider.removeTunnel(tunnel.id);

      expect(api.deletedTunnelIds, isEmpty);
      expect(api.deletedDnsRecordIds, isEmpty);
    });

    test('切换账号后删除旧记录保留原账号的 Tunnel 和 DNS', () async {
      final api = _Review3CloudflareApi();
      final provider = ready(_FakeStorage(), api);
      final tunnel = await provider.createCloudflareCustomTunnel(
        name: 'Old account',
        targetPort: 3000,
        zoneId: 'z1',
        hostname: 'old-account.example.com',
      );
      provider.settings.cloudflareAccountId = 'another-account';

      await expectLater(
        provider.removeTunnel(tunnel.id, deleteCloudResources: true),
        throwsStateError,
      );
      expect(provider.tunnelById(tunnel.id), same(tunnel));

      expect(api.deletedTunnelIds, isEmpty);
      expect(api.deletedDnsRecordIds, isEmpty);
    });

    test('云端 DNS 删除失败后仍有持久化的可重试项', () async {
      final storage = _FakeStorage();
      final api = _Review3CloudflareApi();
      final provider = ready(storage, api);
      final tunnel = await provider.createCloudflareCustomTunnel(
        name: 'Cleanup',
        targetPort: 3000,
        zoneId: 'z1',
        hostname: 'cleanup.example.com',
      );
      api.failDnsCleanup = true;

      await provider.removeTunnel(tunnel.id, deleteCloudResources: true);

      final persisted = await storage.load();
      expect(persisted.pendingOperations, hasLength(1));
      expect(
        persisted.pendingOperations.single.original.dnsRecordId,
        tunnel.dnsRecordId,
      );
    });

    test('复用同名现有路由失败后原 DNS 和 3000 端口仍在', () async {
      final storage = _FakeStorage();
      final api = _Review3CloudflareApi();
      final provider = ready(storage, api);
      api.routePorts['existing-tun'] = {'prod.example.com': 3000};
      api.dnsByHostname['prod.example.com'] = const [
        CloudflareDnsRecord(
          id: 'original-dns',
          type: 'CNAME',
          name: 'prod.example.com',
          content: 'existing-tun.cfargotunnel.com',
          proxied: true,
        ),
      ];
      storage.failNextSave = true;

      await expectLater(
        provider.createCloudflareCustomTunnel(
          name: 'Reuse',
          targetPort: 8080,
          zoneId: 'z1',
          hostname: 'prod.example.com',
          existingTunnelId: 'existing-tun',
        ),
        throwsException,
      );

      expect(api.dnsByHostname['prod.example.com']!.single.id, 'original-dns');
      expect(api.routePorts['existing-tun']!['prod.example.com'], 3000);
    });

    test('复用未改变的 DNS 后保存失败只回收本次新增路由', () async {
      final storage = _FakeStorage();
      final api = _Review3CloudflareApi();
      final provider = ready(storage, api);
      api.dnsByHostname['reuse.example.com'] = const [
        CloudflareDnsRecord(
          id: 'original-dns',
          type: 'CNAME',
          name: 'reuse.example.com',
          content: 'existing-tun.cfargotunnel.com',
          proxied: true,
        ),
      ];
      storage.failNextSave = true;

      await expectLater(
        provider.createCloudflareCustomTunnel(
          name: 'Reuse',
          targetPort: 8080,
          zoneId: 'z1',
          hostname: 'reuse.example.com',
          existingTunnelId: 'existing-tun',
        ),
        throwsA(isA<FileSystemException>()),
      );

      expect(api.dnsByHostname['reuse.example.com']!.single.id, 'original-dns');
      expect(api.deletedDnsRecordIds, isEmpty);
      expect(
        api.routePorts['existing-tun']!.containsKey('reuse.example.com'),
        isFalse,
      );
    });

    test('迁移 DNS 在远端成功但响应丢失时恢复旧目标再清理新 Tunnel', () async {
      final api = _Review3CloudflareApi()..loseDnsResponse = true;
      final provider = ready(_FakeStorage(), api);
      api.dnsByHostname['legacy.example.com'] = const [
        CloudflareDnsRecord(
          id: 'legacy-dns',
          type: 'CNAME',
          name: 'legacy.example.com',
          content: 'old-shared.cfargotunnel.com',
          proxied: true,
        ),
      ];
      await provider.addTunnel(
        TunnelModel(
          id: 'legacy',
          name: 'Legacy',
          targetPort: 3000,
          mode: 'custom',
          customDomain: 'legacy.example.com',
        ),
      );

      await expectLater(
        provider.migrateLegacyCloudflareTunnel(
          'legacy',
          zoneId: 'z1',
          allowOverwriteDns: true,
        ),
        throwsA(isA<SocketException>()),
      );

      final target = api.dnsByHostname['legacy.example.com']!.single.content;
      expect(target, 'old-shared.cfargotunnel.com');
      expect(api.deletedTunnelIds, ['created-tun-1']);
    });

    test('编辑域名 DNS 响应丢失时清理新增 DNS 并恢复旧路由', () async {
      final api = _Review3CloudflareApi();
      final provider = ready(_FakeStorage(), api);
      final tunnel = await provider.createCloudflareCustomTunnel(
        name: 'Edit',
        targetPort: 3000,
        zoneId: 'z1',
        hostname: 'before.example.com',
      );
      api.loseDnsResponse = true;

      await expectLater(
        provider.updateTunnelWithCloudSync(
          tunnel.copyWith(customDomain: 'after.example.com', targetPort: 8080),
          zoneId: 'z1',
        ),
        throwsA(isA<SocketException>()),
      );

      expect(api.dnsByHostname['after.example.com'], isEmpty);
      expect(
        api.routePorts[tunnel.cloudflareTunnelId]!['before.example.com'],
        3000,
      );
      expect(
        provider.tunnelById(tunnel.id)!.customDomain,
        'before.example.com',
      );
    });

    test('绑定尚在进行时删除创建者也保留同一 Tunnel', () async {
      final api = _Review3CloudflareApi();
      final provider = ready(_FakeStorage(), api);
      final first = await provider.createCloudflareCustomTunnel(
        name: 'A',
        targetPort: 3000,
        zoneId: 'z1',
        hostname: 'a.example.com',
      );
      api.bindingGate = Completer<void>();
      final binding = provider.createCloudflareCustomTunnel(
        name: 'B',
        targetPort: 8080,
        zoneId: 'z1',
        hostname: 'b.example.com',
        existingTunnelId: first.cloudflareTunnelId,
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      final deleting = provider.removeTunnel(
        first.id,
        deleteCloudResources: true,
      );
      final protectedDeletion = expectLater(deleting, throwsStateError);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      api.bindingGate!.complete();
      await Future.wait<Object?>([binding, protectedDeletion]);

      expect(api.deletedTunnelIds, isEmpty);
      expect(provider.tunnels.map((record) => record.name), ['A', 'B']);
    });

    test('远端有未知域名路由时保留 Tunnel', () async {
      final api = _Review3CloudflareApi();
      final provider = ready(_FakeStorage(), api);
      final tunnel = await provider.createCloudflareCustomTunnel(
        name: 'Managed',
        targetPort: 3000,
        zoneId: 'z1',
        hostname: 'managed.example.com',
      );
      api.routePorts[tunnel.cloudflareTunnelId]!['external.example.com'] = 8080;

      await expectLater(
        provider.removeTunnel(tunnel.id, deleteCloudResources: true),
        throwsStateError,
      );
      expect(provider.tunnelById(tunnel.id), same(tunnel));

      expect(api.deletedTunnelIds, isEmpty);
      expect(
        api.routePorts[tunnel.cloudflareTunnelId]!['external.example.com'],
        8080,
      );
    });

    test('迁移响应丢失且读回失败时保留新 Tunnel 及持久化原 DNS 快照', () async {
      final storage = _FakeStorage();
      final api = _Review3CloudflareApi()
        ..loseDnsResponse = true
        ..failVerificationAfterResponseLoss = true;
      final provider = ready(storage, api);
      api.dnsByHostname['legacy.example.com'] = const [
        CloudflareDnsRecord(
          id: 'legacy-dns',
          type: 'CNAME',
          name: 'legacy.example.com',
          content: 'old-shared.cfargotunnel.com',
          proxied: false,
          ttl: 120,
        ),
      ];
      await provider.addTunnel(
        TunnelModel(
          id: 'legacy',
          name: 'Legacy',
          targetPort: 3000,
          mode: 'custom',
          customDomain: 'legacy.example.com',
        ),
      );

      await expectLater(
        provider.migrateLegacyCloudflareTunnel(
          'legacy',
          zoneId: 'z1',
          allowOverwriteDns: true,
        ),
        throwsA(isA<SocketException>()),
      );

      expect(api.deletedTunnelIds, isEmpty);
      final pending = (await storage.load()).settings.pendingCloudCleanups
          .singleWhere((item) => item.resourceType == 'dns_restore');
      expect(pending.resourceType, 'dns_restore');
      expect(
        pending.previousDnsRecords.single['content'],
        'old-shared.cfargotunnel.com',
      );
      expect(pending.previousDnsRecords.single['ttl'], 120);
      expect(pending.tunnelId, 'created-tun-1');
    });

    test('DNS 对账保留同域名但缺少 DNS ID 的旧配置', () async {
      final api = _Review3CloudflareApi();
      final provider = ready(_FakeStorage(), api);
      api.dnsByHostname['active.example.com'] = const [
        CloudflareDnsRecord(
          id: 'remote-dns',
          type: 'CNAME',
          name: 'active.example.com',
          content: 'shared-tunnel.cfargotunnel.com',
          proxied: true,
        ),
      ];
      await provider.addTunnel(
        TunnelModel(
          id: 'active',
          name: 'Old record',
          targetPort: 3000,
          mode: 'custom',
          customDomain: 'active.example.com',
          cloudflareTunnelId: 'shared-tunnel',
          zoneId: 'z1',
        ),
      );
      provider.settings.pendingCloudCleanups.add(
        const PendingCloudCleanup(
          id: 'cleanup',
          resourceType: 'dns',
          accountId: 'acc1',
          tunnelId: 'shared-tunnel',
          zoneId: 'z1',
          dnsRecordId: 'remote-dns',
          hostname: 'active.example.com',
          ownerDeviceId: 'dev12345-6789-abcd',
          reason: 'old cleanup',
          createdAt: '2026-01-01T00:00:00Z',
        ),
      );

      expect(await provider.reconcilePendingCloudCleanups(), 0);
      expect(api.deletedDnsRecordIds, isEmpty);
      expect(api.dnsByHostname['active.example.com']!.single.id, 'remote-dns');
    });

    test('Tunnel 对账保留端口已被其他设备修改的同名路由', () async {
      final api = _Review3CloudflareApi();
      final provider = ready(_FakeStorage(), api);
      api.routePorts['pending-tunnel'] = {'pending.example.com': 9000};
      provider.settings.pendingCloudCleanups.add(
        const PendingCloudCleanup(
          id: 'cleanup',
          resourceType: 'tunnel',
          accountId: 'acc1',
          tunnelId: 'pending-tunnel',
          targetPort: 8787,
          hostname: 'pending.example.com',
          ownerDeviceId: 'dev12345-6789-abcd',
          reason: 'failed rollback',
          createdAt: '2026-01-01T00:00:00Z',
        ),
      );

      expect(await provider.reconcilePendingCloudCleanups(), 0);
      expect(api.deletedTunnelIds, isEmpty);
      expect(provider.settings.pendingCloudCleanups, hasLength(1));
    });

    test('Tunnel 对账清理仍匹配写后端口的受管路由', () async {
      final api = _Review3CloudflareApi();
      final provider = ready(_FakeStorage(), api);
      api.routePorts['pending-tunnel'] = {'pending.example.com': 8787};
      api.remoteTunnels.add(
        const CloudflareTunnelSummary(
          id: 'pending-tunnel',
          name: 'Pending',
          status: 'inactive',
        ),
      );
      provider.settings.pendingCloudCleanups.add(
        const PendingCloudCleanup(
          id: 'cleanup',
          resourceType: 'tunnel',
          accountId: 'acc1',
          tunnelId: 'pending-tunnel',
          targetPort: 8787,
          hostname: 'pending.example.com',
          ownerDeviceId: 'dev12345-6789-abcd',
          reason: 'failed rollback',
          createdAt: '2026-01-01T00:00:00Z',
        ),
      );

      expect(await provider.reconcilePendingCloudCleanups(), 1);
      expect(api.deletedTunnelIds, ['pending-tunnel']);
      expect(provider.settings.pendingCloudCleanups, isEmpty);
    });

    test('云端保存失败与普通新增并发时只保存成功的记录', () async {
      final storage = _BlockedFailingStorage();
      final api = _Review3CloudflareApi();
      final provider = ready(storage, api);
      final creation = provider.createCloudflareCustomTunnel(
        name: 'Failed',
        targetPort: 3000,
        zoneId: 'z1',
        hostname: 'failed.example.com',
      );
      final failedCreation = expectLater(
        creation,
        throwsA(isA<FileSystemException>()),
      );
      await storage.saving.future;
      final addition = provider.addTunnel(
        TunnelModel(id: 'quick', name: 'Successful', targetPort: 8080),
      );
      storage.release.complete();
      await failedCreation;
      await addition;

      expect(provider.tunnels.single.id, 'quick');
      expect((await storage.load()).tunnels.single.id, 'quick');
      expect(api.deletedTunnelIds, ['created-tun-1']);
    });

    test('兼容绑定入口 DNS 响应丢失时恢复原 DNS 与 Ingress', () async {
      final api = _Review3CloudflareApi()..loseDnsResponse = true;
      final provider = ready(_FakeStorage(), api);
      api.routePorts['existing-tun'] = {'compat.example.com': 3000};
      api.dnsByHostname['compat.example.com'] = const [
        CloudflareDnsRecord(
          id: 'original',
          type: 'CNAME',
          name: 'compat.example.com',
          content: 'existing-tun.cfargotunnel.com',
          proxied: true,
        ),
      ];

      await expectLater(
        provider.autoBindCloudflareTunnelRoute(
          zoneId: 'z1',
          hostname: 'compat.example.com',
          targetPort: 8080,
          tunnelId: 'existing-tun',
        ),
        throwsA(isA<SocketException>()),
      );

      expect(api.routePorts['existing-tun']!['compat.example.com'], 3000);
      expect(api.dnsByHostname['compat.example.com']!.single.id, 'original');
      expect(api.deletedDnsRecordIds, isEmpty);
    });

    test('旧待办缺少域名时读回 DNS 并保护缺少 DNS ID 的有效绑定', () async {
      final api = _Review3CloudflareApi();
      final provider = ready(_FakeStorage(), api);
      api.dnsByHostname['active.example.com'] = const [
        CloudflareDnsRecord(
          id: 'remote-dns',
          type: 'CNAME',
          name: 'active.example.com',
          content: 'shared-tunnel.cfargotunnel.com',
          proxied: true,
        ),
      ];
      await provider.addTunnel(
        TunnelModel(
          id: 'active',
          name: 'Old record',
          targetPort: 3000,
          mode: 'custom',
          customDomain: 'active.example.com',
          cloudflareTunnelId: 'shared-tunnel',
          zoneId: 'z1',
        ),
      );
      provider.settings.pendingCloudCleanups.add(
        PendingCloudCleanup.fromJson({
          'id': 'cleanup',
          'resourceType': 'dns',
          'accountId': 'acc1',
          'tunnelId': 'shared-tunnel',
          'zoneId': 'z1',
          'dnsRecordId': 'remote-dns',
          'ownerDeviceId': 'dev12345-6789-abcd',
        }),
      );

      expect(await provider.reconcilePendingCloudCleanups(), 0);
      expect(api.deletedDnsRecordIds, isEmpty);
      expect(api.dnsByHostname['active.example.com']!.single.id, 'remote-dns');
      expect(provider.settings.pendingCloudCleanups, hasLength(1));
    });
  });
}
