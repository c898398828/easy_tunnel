import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:easy_tunnel/models/tunnel_model.dart';
import 'package:easy_tunnel/providers/tunnel_provider.dart';
import 'package:easy_tunnel/services/cloudflare_api_service.dart';
import 'package:easy_tunnel/services/dependency_service.dart';
import 'package:easy_tunnel/services/docker_service.dart';
import 'package:easy_tunnel/services/port_monitor_service.dart';
import 'package:easy_tunnel/services/storage_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:easy_tunnel/ui/tunnels_page.dart';

const _device = '11111111-1111-4111-8111-111111111111';

class _FaultStorage extends StorageService {
  int saves = 0;
  final failures = <int>{};
  Completer<void>? gate;
  final entered = Completer<void>();
  void Function(AppConfig)? captureSave;

  _FaultStorage(super.file, {required super.deviceFile});

  @override
  Future<void> save(AppConfig config) async {
    final held = gate;
    gate = null;
    if (held != null) {
      if (!entered.isCompleted) entered.complete();
      await held.future;
    }
    if (failures.contains(++saves)) {
      throw FileSystemException('injected write failure', file.path);
    }
    if (captureSave != null) {
      captureSave!(AppConfig.fromJson(config.toJson(), strict: true));
      return;
    }
    await super.save(config);
  }
}

class _Dependencies extends DependencyService {
  _Dependencies(super.binDir);

  @override
  Future<void> ensureCloudflared({void Function(double)? onProgress}) async {}
  @override
  Future<void> ensureNgrok({void Function(double)? onProgress}) async {}
}

class _CloudApi extends CloudflareApiService {
  bool exists = true;
  bool omitFromList = false;
  bool staleConfiguration = false;
  bool loseDeleteResponse = false;
  bool zoneVisible = true;
  int tunnelDeletes = 0;
  int dnsDeletes = 0;
  int verifications = 0;
  Future<void> Function()? beforeConfiguration;
  void Function()? beforeDelete;
  CloudflareDnsRecord? dns = const CloudflareDnsRecord(
    id: 'dns',
    type: 'CNAME',
    name: 'app.example.test',
    content: 'remote.cfargotunnel.com',
    proxied: true,
  );

  _CloudApi() : super(apiToken: 'fixture-api');

  @override
  Future<bool> verifyToken() async {
    verifications++;
    return true;
  }

  @override
  Future<List<CloudflareTunnelSummary>> listTunnels(String accountId) async => [
    if (exists && !omitFromList)
      const CloudflareTunnelSummary(
        id: 'remote',
        name: 'managed',
        status: 'inactive',
      ),
  ];

  @override
  Future<Map<String, dynamic>?> getTunnelConfiguration({
    required String accountId,
    required String tunnelId,
  }) async {
    await beforeConfiguration?.call();
    return exists || staleConfiguration
        ? {
            'ingress': [
              {
                'hostname': 'app.example.test',
                'service': 'http://localhost:8787',
              },
              {'service': 'http_status:404'},
            ],
          }
        : null;
  }

  @override
  Future<void> deleteTunnel({
    required String accountId,
    required String tunnelId,
    bool cascade = true,
  }) async {
    beforeDelete?.call();
    tunnelDeletes++;
    exists = false;
    if (loseDeleteResponse) {
      loseDeleteResponse = false;
      throw TimeoutException('injected response loss');
    }
  }

  @override
  Future<List<CloudflareZone>> listZones() async => [
    if (zoneVisible)
      const CloudflareZone(
        id: 'zone',
        name: 'example.test',
        accountId: 'account',
      ),
  ];

  @override
  Future<List<CloudflareDnsRecord>> listDnsRecords({
    required String zoneId,
    required String hostname,
  }) async => [?dns];

  @override
  Future<CloudflareDnsRecord?> getDnsRecord({
    required String zoneId,
    required String recordId,
  }) async => dns;

  @override
  Future<bool> deleteDnsRecordIfTargetsTunnel({
    required String zoneId,
    required String recordId,
    required String expectedTunnelId,
    String? expectedHostname,
  }) async {
    if (dns?.content != '$expectedTunnelId.cfargotunnel.com') return false;
    dnsDeletes++;
    dns = null;
    return true;
  }
}

class _CreatingCloudApi extends _CloudApi {
  int creations = 0;
  bool unconfirmed = false;
  bool orphan = false;
  String? createdName;
  void Function()? beforeCreate;
  bool bound = false;
  bool visibleCreation = false;

  @override
  Future<List<CloudflareTunnelSummary>> listTunnels(String accountId) async => [
    ...await super.listTunnels(accountId),
    if (visibleCreation && createdName != null)
      CloudflareTunnelSummary(
        id: 'new-remote',
        name: createdName!,
        status: 'inactive',
      ),
  ];

  @override
  Future<void> deleteTunnel({
    required String accountId,
    required String tunnelId,
    bool cascade = true,
  }) async {
    if (tunnelId != 'new-remote') throw StateError('unexpected Tunnel');
    tunnelDeletes++;
    visibleCreation = false;
  }

  @override
  Future<CloudflareCreatedTunnel> createTunnel({
    required String accountId,
    required String name,
  }) async {
    beforeCreate?.call();
    creations++;
    createdName = name;
    if (orphan) {
      throw CloudflareOrphanTunnelException(
        accountId: accountId,
        tunnelId: 'new-remote',
        tunnelName: name,
        cause: StateError('missing token'),
        cleanupError: TimeoutException('delete timeout'),
      );
    }
    if (unconfirmed) {
      throw CloudflareCreateUnconfirmedException(
        accountId: accountId,
        tunnelName: name,
        cause: TimeoutException('fixture response loss'),
      );
    }
    return CloudflareCreatedTunnel(
      id: 'new-remote',
      name: name,
      token: 'fixture-new-runtime',
    );
  }

  @override
  Future<Map<String, dynamic>?> getTunnelConfiguration({
    required String accountId,
    required String tunnelId,
  }) async {
    if (tunnelId == 'new-remote') {
      return tunnelDeletes == 0 ? {'ingress': <Map<String, dynamic>>[]} : null;
    }
    return super.getTunnelConfiguration(
      accountId: accountId,
      tunnelId: tunnelId,
    );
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
    void Function(Map<String, dynamic>, Map<String, dynamic>)? onBeforeWrite,
  }) async {
    bound = true;
  }

  @override
  Future<String> upsertDnsCnameRecord({
    required String zoneId,
    required String hostname,
    required String tunnelId,
    String? existingRecordId,
    bool allowOverwrite = false,
    List<CloudflareDnsRecord>? expectedRecords,
    bool createOnly = false,
  }) async => 'new-dns';

  @override
  Future<List<CloudflareDnsRecord>> listDnsRecords({
    required String zoneId,
    required String hostname,
  }) async => (await super.listDnsRecords(
    zoneId: zoneId,
    hostname: hostname,
  )).where((record) => record.name == hostname).toList();
}

class _RouteCloudApi extends _CloudApi {
  int routeWrites = 0;
  int dnsWrites = 0;
  bool failRestoration = false;
  String resultDnsId = 'new-dns';
  Future<void> Function(Map<String, dynamic>)? beforeRouteWrite;
  void Function()? beforeDnsDelete;
  Map<String, dynamic> configuration = {
    'ingress': [
      {'hostname': 'app.example.test', 'service': 'http://localhost:8787'},
      {'service': 'http_status:404'},
    ],
  };

  @override
  Future<String> getTunnelToken(String accountId, String tunnelId) async =>
      'fixture-runtime';

  @override
  Future<Map<String, dynamic>?> getTunnelConfiguration({
    required String accountId,
    required String tunnelId,
  }) async => exists
      ? jsonDecode(jsonEncode(configuration)) as Map<String, dynamic>
      : null;

  @override
  Future<void> setTunnelConfiguration({
    required String accountId,
    required String tunnelId,
    required Map<String, dynamic> configuration,
  }) async {
    await beforeRouteWrite?.call(configuration);
    routeWrites++;
    if (failRestoration && routeWrites > 1) {
      throw TimeoutException('fixture restoration failure');
    }
    this.configuration =
        jsonDecode(jsonEncode(configuration)) as Map<String, dynamic>;
  }

  @override
  Future<List<CloudflareDnsRecord>> listDnsRecords({
    required String zoneId,
    required String hostname,
  }) async => [if (dns?.name == hostname) dns!];

  @override
  Future<String> upsertDnsCnameRecord({
    required String zoneId,
    required String hostname,
    required String tunnelId,
    String? existingRecordId,
    bool allowOverwrite = false,
    List<CloudflareDnsRecord>? expectedRecords,
    bool createOnly = false,
  }) async {
    dnsWrites++;
    return resultDnsId;
  }

  @override
  Future<bool> deleteDnsRecordIfTargetsTunnel({
    required String zoneId,
    required String recordId,
    required String expectedTunnelId,
    String? expectedHostname,
  }) {
    beforeDnsDelete?.call();
    return super.deleteDnsRecordIfTargetsTunnel(
      zoneId: zoneId,
      recordId: recordId,
      expectedTunnelId: expectedTunnelId,
      expectedHostname: expectedHostname,
    );
  }
}

class _RepurposedTunnel extends _CreatingCloudApi {
  @override
  Future<String> upsertDnsCnameRecord({
    required String zoneId,
    required String hostname,
    required String tunnelId,
    String? existingRecordId,
    bool allowOverwrite = false,
    List<CloudflareDnsRecord>? expectedRecords,
    bool createOnly = false,
  }) async {
    dns = CloudflareDnsRecord(
      id: 'reassigned',
      name: hostname,
      type: 'CNAME',
      content: '$tunnelId.cfargotunnel.com',
      proxied: true,
    );
    throw TimeoutException('write response lost');
  }

  @override
  Future<Map<String, dynamic>?> getTunnelConfiguration({
    required String accountId,
    required String tunnelId,
  }) async {
    if (tunnelId == 'new-remote' && (visibleCreation || bound)) {
      return {
        'ingress': [
          {
            'hostname': 'legacy.example.test',
            'service': 'http://localhost:9001',
          },
          {'service': 'http_status:404'},
        ],
      };
    }
    return super.getTunnelConfiguration(
      accountId: accountId,
      tunnelId: tunnelId,
    );
  }

  @override
  Future<void> deleteDnsRecord({
    required String zoneId,
    required String recordId,
  }) async {
    expect(recordId, dns?.id);
    dnsDeletes++;
    dns = null;
  }
}

class _RealisticDns extends _RouteCloudApi {
  final records = <String, CloudflareDnsRecord>{};
  void Function(String id)? afterWrite;
  _RealisticDns() {
    records[dns!.id] = dns!;
  }
  @override
  Future<List<CloudflareZone>> listZones() async => [
    ...await super.listZones(),
    const CloudflareZone(id: 'wrong', name: 'old.test', accountId: 'account'),
  ];
  @override
  Future<List<CloudflareDnsRecord>> listDnsRecords({
    required String zoneId,
    required String hostname,
  }) async => [
    for (final r in records.values)
      if (zoneId == 'zone' && r.name == hostname) r,
  ];
  @override
  Future<CloudflareDnsRecord?> getDnsRecord({
    required String zoneId,
    required String recordId,
  }) async => zoneId == 'zone' ? records[recordId] : null;
  @override
  Future<String> upsertDnsCnameRecord({
    required String zoneId,
    required String hostname,
    required String tunnelId,
    String? existingRecordId,
    bool allowOverwrite = false,
    List<CloudflareDnsRecord>? expectedRecords,
    bool createOnly = false,
  }) async {
    final id = 'id-${++dnsWrites}';
    records[id] = CloudflareDnsRecord(
      id: id,
      type: 'CNAME',
      name: hostname,
      content: '$tunnelId.cfargotunnel.com',
      proxied: true,
    );
    afterWrite?.call(id);
    return dnsWrites == 1 ? '' : id;
  }

  @override
  Future<bool> deleteDnsRecordIfTargetsTunnel({
    required String zoneId,
    required String recordId,
    required String expectedTunnelId,
    String? expectedHostname,
  }) async {
    final r = await getDnsRecord(zoneId: zoneId, recordId: recordId);
    if (r == null ||
        (expectedHostname != null && r.name != expectedHostname) ||
        r.content != '$expectedTunnelId.cfargotunnel.com') {
      return false;
    }
    records.remove(recordId);
    dnsDeletes++;
    return true;
  }
}

class _VisibleNewTunnel extends _RouteCloudApi {
  final String remoteName;
  _VisibleNewTunnel(this.remoteName);
  @override
  Future<List<CloudflareTunnelSummary>> listTunnels(String accountId) async => [
    ...await super.listTunnels(accountId),
    CloudflareTunnelSummary(
      id: 'new-remote',
      name: remoteName,
      status: 'inactive',
    ),
  ];
}

void main() {
  late Directory directory;
  late _FaultStorage storage;
  late _CloudApi api;
  late TunnelProvider provider;
  final providers = <TunnelProvider>[];

  Future<ProcessResult> emptyCommand(
    String executable,
    List<String> arguments,
  ) async => ProcessResult(0, 0, '', '');

  TunnelProvider makeProvider(
    StorageService store, {
    DateTime? now,
    Duration cloudOperationTimeout = const Duration(seconds: 90),
  }) {
    final result = TunnelProvider(
      storage: store,
      deps: _Dependencies(Directory('${directory.path}/bin')),
      portMonitor: PortMonitorService(runner: emptyCommand),
      docker: DockerService(runner: emptyCommand),
      cloudflareApiFactory: (_) => api,
      now: () => now ?? DateTime.utc(2026, 12, 26, 12),
      cloudOperationTimeout: cloudOperationTimeout,
    );
    providers.add(result);
    return result;
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('pending-tunnel-');
    final deviceFile = File('${directory.path}/device.json');
    await deviceFile.writeAsString(jsonEncode({'deviceId': _device}));
    storage = _FaultStorage(
      File('${directory.path}/config.json'),
      deviceFile: deviceFile,
    );
    await storage.load();
    api = _CloudApi();
    provider = makeProvider(storage)
      ..deviceId = _device
      ..settings = AppSettings(
        cloudflareApiToken: 'fixture-api',
        cloudflareAccountId: 'account',
      )
      ..cloudflareZones = [
        const CloudflareZone(
          id: 'zone',
          name: 'example.test',
          accountId: 'account',
        ),
      ];
    await provider.addTunnel(
      TunnelModel(
        id: 'record',
        name: 'Managed',
        targetPort: 8787,
        mode: 'custom',
        customDomain: 'app.example.test',
        token: 'fixture-runtime',
        cloudflareTunnelId: 'remote',
        cloudflareAccountId: 'account',
        zoneId: 'zone',
        dnsRecordId: 'dns',
        ownerDeviceId: _device,
        managedByApp: true,
        bindingMode: 'dedicated',
      ),
    );
  });

  tearDown(() async {
    for (final current in providers) {
      current.dispose();
      await current.usage.loadFrom(current.storage.usageHistoryFile);
    }
    providers.clear();
    await directory.delete(recursive: true);
  });

  Future<TunnelProvider> restart() async {
    final reopened = makeProvider(
      StorageService(storage.file, deviceFile: storage.deviceIdentityFile),
      now: DateTime.utc(2026, 12, 26, 12, 1),
    );
    await reopened.init();
    await reopened.resumePendingOperations();
    return reopened;
  }

  test('编辑路由首次保存失败时远端写入数为零', () async {
    final routing = _RouteCloudApi();
    api = routing;
    storage.failures.add(storage.saves + 1);
    final original = provider.tunnelById('record')!.copyWith();
    await expectLater(
      provider.updateTunnelWithCloudSync(
        original.copyWith(targetPort: 9090),
        original: original,
      ),
      throwsA(isA<FileSystemException>()),
    );
    expect(routing.routeWrites, 0);
    expect(routing.dnsWrites, 0);
    expect(provider.settings.pendingCloudCleanups, isEmpty);
    expect(provider.tunnelById('record')!.targetPort, 8787);
    expect((await storage.load()).tunnels.single.targetPort, 8787);
  });

  test('编辑路由写前保存快照，成功后与新配置原子收尾', () async {
    final routing = _RouteCloudApi();
    api = routing;
    routing.beforeRouteWrite = (written) async {
      final saved = await storage.load();
      final intent = saved.settings.pendingCloudCleanups.single;
      expect(saved.tunnels.single.targetPort, 8787);
      expect(intent.recordId, 'record');
      expect(intent.ownerDeviceId, _device);
      expect(
        intent.previousTunnelConfiguration!['ingress'][0]['service'],
        'http://localhost:8787',
      );
      expect(intent.writtenTunnelConfiguration, written);
    };
    final original = provider.tunnelById('record')!.copyWith();
    await provider.updateTunnelWithCloudSync(
      original.copyWith(targetPort: 9090),
      original: original,
    );
    expect(routing.routeWrites, 1);
    expect(provider.settings.pendingCloudCleanups, isEmpty);
    final saved = await storage.load();
    expect(saved.settings.pendingCloudCleanups, isEmpty);
    expect(saved.tunnels.single.targetPort, 9090);
  });

  test('编辑最后保存与回滚失败后重启保留快照并阻止旧绑定启动', () async {
    final routing = _RouteCloudApi()..failRestoration = true;
    api = routing;
    storage.failures.add(storage.saves + 2);
    final original = provider.tunnelById('record')!.copyWith();
    await expectLater(
      provider.updateTunnelWithCloudSync(
        original.copyWith(targetPort: 9090),
        original: original,
      ),
      throwsA(isA<FileSystemException>()),
    );
    final saved = await storage.load();
    expect(saved.tunnels.single.targetPort, 8787);
    expect(
      saved.settings.pendingCloudCleanups.single.status,
      'needs_manual_review',
    );
    expect(
      saved.settings.pendingCloudCleanups.single.writtenTunnelConfiguration,
      routing.configuration,
    );
    final reopened = await restart();
    await reopened.startTunnel('record');
    expect(reopened.tunnelById('record')!.processPid, isNull);
    expect(
      reopened.tunnelById('record')!.lastErrorCode,
      'cloud_operation_pending',
    );
    expect(reopened.settings.pendingCloudCleanups, hasLength(1));
    expect(routing.dnsWrites, 0);
    expect(routing.tunnelDeletes, 0);
  });

  for (final failFirstSave in [false, true]) {
    test('复用 Tunnel 的路由修改保存依据 fail=$failFirstSave', () async {
      final routing = _RouteCloudApi();
      api = routing;
      if (failFirstSave) storage.failures.add(storage.saves + 1);
      final operation = provider.createCloudflareCustomTunnel(
        id: 'bound-record',
        name: 'Existing',
        targetPort: 9090,
        zoneId: 'zone',
        hostname: 'bound.example.test',
        existingTunnelId: 'remote',
      );
      if (failFirstSave) {
        await expectLater(operation, throwsA(isA<FileSystemException>()));
        expect(routing.routeWrites, 0);
        expect(routing.dnsWrites, 0);
        expect(provider.tunnelById('bound-record'), isNull);
      } else {
        await operation;
        expect(routing.routeWrites, 1);
        expect(routing.dnsWrites, 1);
        expect((await storage.load()).tunnels, hasLength(2));
      }
      expect(provider.settings.pendingCloudCleanups, isEmpty);
      expect(routing.tunnelDeletes, 0);
    });
  }

  test('域名编辑在旧 DNS 删除前已保存独立清理任务', () async {
    final routing = _RouteCloudApi();
    api = routing;
    routing.beforeDnsDelete = () {
      final saved = AppConfig.fromJson(
        jsonDecode(storage.file.readAsStringSync()) as Map<String, dynamic>,
        strict: true,
      );
      expect(saved.tunnels.single.customDomain, 'next.example.test');
      expect(saved.tunnels.single.dnsRecordId, 'new-dns');
      final intent = saved.settings.pendingCloudCleanups.single;
      expect(intent.resourceType, 'dns');
      expect(intent.hostname, 'app.example.test');
      expect(intent.dnsRecordId, 'dns');
    };
    final original = provider.tunnelById('record')!.copyWith();
    await provider.updateTunnelWithCloudSync(
      original.copyWith(customDomain: 'next.example.test'),
      original: original,
    );
    expect(routing.dnsDeletes, 1);
    expect(provider.settings.pendingCloudCleanups, isEmpty);
    expect((await storage.load()).tunnels.single.dnsRecordId, 'new-dns');
  });

  for (final dnsId in ['zone-two-dns', '']) {
    test('跨 Zone 改域名仅在能确认新 DNS 时提交，返回 ID 为 "$dnsId"', () async {
      final routing = _RouteCloudApi()..resultDnsId = dnsId;
      api = routing;
      provider.cloudflareZones.add(
        const CloudflareZone(
          id: 'second',
          name: 'other.test',
          accountId: 'account',
        ),
      );
      final original = provider.tunnels.single..cloudflareAccountId = null;
      final change = provider.updateTunnelWithCloudSync(
        original.copyWith(
          customDomain: 'next.other.test',
          zoneId: 'untrusted-zone',
          dnsRecordId: 'untrusted-dns',
          cloudflareAccountId: 'untrusted-account',
        ),
        zoneId: dnsId.isEmpty ? null : 'second',
      );
      if (dnsId.isEmpty) {
        // 写入响应与回查均无记录，不能移除正常工作的原解析。
        await expectLater(change, throwsStateError);
        final saved = (await storage.load()).tunnels.single;
        expect(saved.zoneId, 'zone');
        expect(saved.customDomain, 'app.example.test');
        expect(saved.dnsRecordId, 'dns');
        expect(routing.dnsDeletes, 0);
        expect(provider.settings.pendingCloudCleanups, isEmpty);
        return;
      }
      await change;
      final saved = (await storage.load()).tunnels.single;
      expect(saved.zoneId, 'second');
      expect(saved.cloudflareAccountId, 'account');
      expect(saved.dnsRecordId, dnsId);
      expect(saved.customDomain, 'next.other.test');
      expect(routing.dnsDeletes, 1);
    });
  }

  test('删除意图首次写失败保留记录且云端调用数为零', () async {
    storage.failures.add(storage.saves + 1);
    await expectLater(
      provider.removeTunnel('record', deleteCloudResources: true),
      throwsA(isA<FileSystemException>()),
    );
    expect(provider.tunnelById('record'), isNotNull);
    expect(provider.pendingOperations, isEmpty);
    expect(api.tunnelDeletes, 0);
    expect(api.dnsDeletes, 0);
    expect(api.verifications, 0);
    expect((await storage.load()).tunnels.single.id, 'record');
  });

  test('首次云端写入之前已原子保存删除意图并隔离原记录', () async {
    api.beforeDelete = () {
      final saved =
          jsonDecode(storage.file.readAsStringSync()) as Map<String, dynamic>;
      expect(saved['tunnels'], isEmpty);
      expect((saved['pendingOperations'] as List).single['recordId'], 'record');
      expect(provider.tunnelById('record'), isNull);
    };
    await provider.removeTunnel('record', deleteCloudResources: true);
    expect(api.tunnelDeletes, 1);
    expect(api.dnsDeletes, 1);
    expect(provider.pendingOperations, isEmpty);
    expect((await storage.load()).pendingOperations, isEmpty);
  });

  for (final missingBeforeDelete in [true, false]) {
    test('普通删除时列表与配置矛盾，保留 DNS 待重试，删除前已漏项=$missingBeforeDelete', () async {
      api.omitFromList = missingBeforeDelete;
      api.staleConfiguration = true;
      await provider.removeTunnel('record', deleteCloudResources: true);
      expect(api.tunnelDeletes, missingBeforeDelete ? 0 : 1);
      expect(api.dnsDeletes, 0);
      final pending = (await storage.load()).pendingOperations.single;
      expect(pending.tunnelDeleted, isFalse);
      api.staleConfiguration = false;
      api.omitFromList = false;
      await provider.retryPendingOperation(pending.id, manual: true);
      expect(api.tunnelDeletes, 1);
      expect(api.dnsDeletes, 1);
      expect((await storage.load()).pendingOperations, isEmpty);
    });
  }

  test('Tunnel 删除响应丢失后重启先核对且不会再次删除', () async {
    api.loseDeleteResponse = true;
    await provider.removeTunnel('record', deleteCloudResources: true);
    expect(provider.pendingOperations.single.phase, 'needs_verification');
    expect(provider.tunnelById('record'), isNull);
    expect(api.dnsDeletes, 0);
    final reopened = await restart();
    expect(reopened.pendingOperations, isEmpty);
    expect(reopened.tunnelById('record'), isNull);
    expect(api.tunnelDeletes, 1);
    expect(api.dnsDeletes, 1);
  });

  test('切换更新频道时完整保存未完成的删除任务', () async {
    api.loseDeleteResponse = true;
    await provider.removeTunnel('record', deleteCloudResources: true);
    final operation = provider.pendingOperations.single;
    await provider.setUpdateChannel('rc');
    final saved = await storage.load();
    expect(saved.settings.updateChannel, 'rc');
    expect(saved.pendingOperations.single.toJson(), operation.toJson());
    expect(saved.tunnels, isEmpty);
    expect(api.tunnelDeletes, 1);
    expect(api.dnsDeletes, 0);
  });

  for (final finalSave in [false, true]) {
    test('确认阶段或最后保存失败后可跨重启收尾 final=$finalSave', () async {
      storage.failures.add(storage.saves + (finalSave ? 4 : 3));
      await expectLater(
        provider.removeTunnel('record', deleteCloudResources: true),
        throwsA(isA<FileSystemException>()),
      );
      expect(provider.pendingOperations, hasLength(1));
      expect(provider.tunnelById('record'), isNull);
      expect(api.tunnelDeletes, 1);
      expect(api.dnsDeletes, finalSave ? 1 : 0);
      final reopened = await restart();
      expect(reopened.pendingOperations, isEmpty);
      expect(api.tunnelDeletes, 1);
      expect(api.dnsDeletes, 1);
    });
  }

  test('DNS 已改指其他目标时保留新记录并完成本地任务', () async {
    api.dns = const CloudflareDnsRecord(
      id: 'dns',
      type: 'CNAME',
      name: 'app.example.test',
      content: 'other.example.test',
      proxied: true,
    );
    await provider.removeTunnel('record', deleteCloudResources: true);
    expect(api.dnsDeletes, 0);
    expect(api.dns?.content, 'other.example.test');
    expect(provider.pendingOperations, isEmpty);
  });

  test('旧版保存了过期 DNS ID，发现同名新记录时保留待办且不误删', () async {
    provider.tunnels.single.dnsRecordId = 'obsolete';
    await provider.removeTunnel('record', deleteCloudResources: true);
    expect(api.tunnelDeletes, 1);
    expect(api.dnsDeletes, 0);
    final operation = provider.pendingOperations.single;
    expect(operation.phase, 'needs_manual_review');
    expect(operation.tunnelDeleted, isTrue);
    api.dns = null;
    await provider.retryPendingOperation(operation.id, manual: true);
    expect(provider.pendingOperations, isEmpty);
    expect(api.tunnelDeletes, 1);
  });

  test('Tunnel 已删除后 DNS 权限不明不会恢复可启动旧记录', () async {
    api.zoneVisible = false;
    await provider.removeTunnel('record', deleteCloudResources: true);
    expect(api.tunnelDeletes, 1);
    expect(api.dnsDeletes, 0);
    expect(provider.tunnelById('record'), isNull);
    expect(provider.pendingOperations.single.tunnelDeleted, isTrue);
    expect(provider.pendingOperations.single.phase, 'needs_manual_review');
    expect((await storage.load()).tunnels, isEmpty);
  });

  test('删除核对期间切换账号后保留任务且不会跨账号写入', () async {
    api.beforeConfiguration = () async {
      api.beforeConfiguration = null;
      await provider.updateSettings({'cloudflareAccountId': 'other-account'});
    };
    await provider.removeTunnel('record', deleteCloudResources: true);
    expect(api.tunnelDeletes, 0);
    expect(api.dnsDeletes, 0);
    expect(provider.pendingOperations.single.reasonCode, 'account_mismatch');
    expect(provider.pendingOperations.single.phase, 'needs_manual_review');
  });

  test('同 Tunnel 的 DNS 恢复事项阻止级联删除', () async {
    provider.settings.pendingCloudCleanups.add(
      const PendingCloudCleanup(
        id: 'restore',
        resourceType: 'dns_restore',
        accountId: 'account',
        tunnelId: 'remote',
        ownerDeviceId: _device,
        reason: 'manual recovery',
        createdAt: '2026-12-26T12:00:00Z',
      ),
    );
    await expectLater(
      provider.removeTunnel('record', deleteCloudResources: true),
      throwsA(isA<StateError>()),
    );
    expect(api.tunnelDeletes, 0);
    expect(provider.tunnelById('record'), isNotNull);
  });

  test('仅移除本地记录的云端 API 调用数为零', () async {
    await provider.removeTunnel('record');
    expect(provider.tunnels, isEmpty);
    expect(provider.pendingOperations, isEmpty);
    expect(api.verifications, 0);
    expect(api.tunnelDeletes, 0);
    expect(api.dnsDeletes, 0);
  });

  test('删除恢复信息被破坏时严格读取保护保留完整原件', () async {
    api.loseDeleteResponse = true;
    await provider.removeTunnel('record', deleteCloudResources: true);
    final saved =
        jsonDecode(await storage.file.readAsString()) as Map<String, dynamic>;
    saved['pendingOperations'][0]['tunnelId'] = 'changed-resource';
    final bytes = jsonEncode(saved);
    await storage.file.writeAsString(bytes);
    final reopened = StorageService(storage.file);
    await reopened.load();
    expect(reopened.checkRead, throwsA(isA<FileSystemException>()));
    expect(await File('${storage.file.path}.bak').readAsString(), bytes);
    expect(await storage.file.readAsString(), bytes);
  });

  test('同域名手动 Token 记录阻止 Tunnel 与 DNS 级联删除', () async {
    await provider.addTunnel(
      TunnelModel(
        id: 'manual',
        name: 'Manual',
        targetPort: 8787,
        mode: 'custom',
        customDomain: 'app.example.test',
        token: 'fixture-manual',
        bindingMode: 'manual',
        zoneId: 'zone',
      ),
    );
    await expectLater(
      provider.removeTunnel('record', deleteCloudResources: true),
      throwsStateError,
    );
    expect(provider.tunnelById('record'), isNotNull);
    expect(api.tunnelDeletes, 0);
    expect(api.dnsDeletes, 0);
  });

  for (final mode in ['existing', 'manual']) {
    test('持久化任务的矛盾绑定策略会阻止恢复执行 $mode', () async {
      api.loseDeleteResponse = true;
      await provider.removeTunnel('record', deleteCloudResources: true);
      final saved =
          jsonDecode(await storage.file.readAsString()) as Map<String, dynamic>;
      saved['pendingOperations'][0]['original']['bindingMode'] = mode;
      await storage.file.writeAsString(jsonEncode(saved));
      final reopened = makeProvider(
        StorageService(storage.file, deviceFile: storage.deviceIdentityFile),
      );
      await expectLater(reopened.init(), throwsA(isA<FileSystemException>()));
      expect(api.tunnelDeletes, 1);
      expect(api.dnsDeletes, 0);
    });
  }

  test('排队的删除意图在操作超时之后不会落盘或自动续删', () async {
    final current = provider;
    provider =
        makeProvider(
            storage,
            cloudOperationTimeout: const Duration(milliseconds: 80),
          )
          ..deviceId = current.deviceId
          ..settings = current.settings
          ..tunnels = current.tunnels
          ..cloudflareZones = current.cloudflareZones;
    final gate = Completer<void>();
    storage.gate = gate;
    final local = provider.updateSettings({'detailedLogs': false});
    await storage.entered.future;
    await expectLater(
      provider.removeTunnel('record', deleteCloudResources: true),
      throwsA(isA<TimeoutException>()),
    );
    gate.complete();
    await local;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(provider.tunnelById('record'), isNotNull);
    expect(provider.pendingOperations, isEmpty);
    expect(api.tunnelDeletes, 0);
    expect(api.verifications, 0);
    expect((await storage.load()).pendingOperations, isEmpty);
  });

  Future<TunnelModel> createNew() => provider.createCloudflareCustomTunnel(
    id: 'new-record',
    name: 'New',
    targetPort: 9090,
    zoneId: 'zone',
    hostname: 'new.example.test',
  );

  test('创建意图先落盘，成功绑定与新记录同时原子收尾', () async {
    final creating = _CreatingCloudApi();
    api = creating;
    creating.beforeCreate = () {
      final saved =
          jsonDecode(storage.file.readAsStringSync()) as Map<String, dynamic>;
      final pending = saved['settings']['pendingCloudCleanups'] as List;
      expect(pending.single['recordId'], 'new-record');
      expect(pending.single['expectedTunnelName'], contains('easy-tunnel-'));
    };
    final created = await createNew();
    expect(created.cloudflareTunnelId, 'new-remote');
    expect(creating.bound, isTrue);
    expect(provider.settings.pendingCloudCleanups, isEmpty);
    expect((await storage.load()).tunnels, hasLength(2));
  });

  test('创建意图首次写失败时不会发送 POST', () async {
    final creating = _CreatingCloudApi();
    api = creating;
    storage.failures.add(storage.saves + 1);
    await expectLater(createNew(), throwsA(isA<FileSystemException>()));
    expect(creating.creations, 0);
    expect(provider.settings.pendingCloudCleanups, isEmpty);
  });

  test('创建响应丢失时保留唯一名称与记录依据，重复提交不会重发 POST', () async {
    final creating = _CreatingCloudApi()..unconfirmed = true;
    api = creating;
    await expectLater(
      createNew(),
      throwsA(isA<CloudflareCreateUnconfirmedException>()),
    );
    final intent = provider.settings.pendingCloudCleanups.single;
    expect(intent.recordId, 'new-record');
    expect(intent.expectedTunnelName, creating.createdName);
    expect(intent.accountId, 'account');
    expect(
      (await storage.load())
          .settings
          .pendingCloudCleanups
          .single
          .expectedTunnelName,
      creating.createdName,
    );
    await expectLater(createNew(), throwsStateError);
    expect(creating.creations, 1);
    expect(provider.tunnelById('new-record'), isNull);
  });

  Future<TunnelModel> addLegacy() async {
    final legacy = TunnelModel(
      name: 'Legacy',
      id: 'legacy',
      targetPort: 8888,
      mode: 'custom',
      customDomain: 'legacy.example.test',
      zoneId: 'zone',
    );
    await provider.addTunnel(legacy);
    return legacy;
  }

  test('DNS 写入丢失响应且远端端口已变化，即时回滚也不能误删', () async {
    final cf = _RepurposedTunnel();
    api = cf;
    final legacy = await addLegacy();
    await expectLater(
      provider.migrateLegacyCloudflareTunnel(legacy.id),
      throwsA(isA<TimeoutException>()),
    );
    expect(cf.dns?.id, 'reassigned');
    expect(cf.dnsDeletes + cf.tunnelDeletes, 0);
    expect(
      (await storage.load())
          .settings
          .pendingCloudCleanups
          .single
          .requiresManualReview,
      isTrue,
    );
  });

  test('迁移响应丢失后远端端口被修改，不能先删除 DNS', () async {
    final cf = _RepurposedTunnel()..unconfirmed = true;
    api = cf;
    final legacy = await addLegacy();
    await expectLater(
      provider.migrateLegacyCloudflareTunnel(legacy.id),
      throwsA(isA<CloudflareCreateUnconfirmedException>()),
    );
    cf.visibleCreation = true;
    cf.dns = const CloudflareDnsRecord(
      id: 'user-record',
      name: 'legacy.example.test',
      type: 'CNAME',
      content: 'new-remote.cfargotunnel.com',
      proxied: true,
    );
    expect(await provider.reconcilePendingCloudCleanups(), 0);
    expect(
      provider.settings.pendingCloudCleanups.single.requiresManualReview,
      isTrue,
    );
    expect(cf.tunnelDeletes, 0);
    expect(cf.dnsDeletes, 0, reason: '远端端口已被修改');
  });

  for (final takenOver in [false, true]) {
    test('编辑写盘失败时先核对新路由再回滚 DNS，端口已被接管=$takenOver', () async {
      final cf = _RealisticDns()..dnsWrites = 1;
      api = cf;
      const host = 'changed.example.test';
      if (takenOver) {
        cf.afterWrite = (_) {
          (cf.configuration['ingress'] as List).first['service'] =
              'http://localhost:9123';
        };
      }
      storage.failures.add(storage.saves + 2);
      await expectLater(
        provider.updateTunnelWithCloudSync(
          provider.tunnels.single.copyWith(customDomain: host),
        ),
        throwsA(isA<FileSystemException>()),
      );
      final saved = await storage.load();
      expect(saved.tunnels.single.customDomain, 'app.example.test');
      expect(cf.records.containsKey('dns'), isTrue);
      if (takenOver) {
        expect(
          (cf.configuration['ingress'] as List).first['service'],
          'http://localhost:9123',
        );
        expect(cf.records['id-2']?.name, host);
        expect(cf.dnsDeletes, 0);
        expect(
          saved.settings.pendingCloudCleanups.single.requiresManualReview,
          isTrue,
        );
      } else {
        expect(
          (cf.configuration['ingress'] as List).first['hostname'],
          'app.example.test',
        );
        expect(cf.records.containsKey('id-2'), isFalse);
        expect(saved.settings.pendingCloudCleanups, isEmpty);
      }
    });
  }

  test('DNS 回查指向其他目标时保留原绑定和对方的记录', () async {
    final cf = _RealisticDns();
    api = cf;
    cf.afterWrite = (id) {
      cf.records[id] = CloudflareDnsRecord.fromJson({
        ...cf.records[id]!.toJson(),
        'content': 'elsewhere.example.net',
      });
    };
    await expectLater(
      provider.updateTunnelWithCloudSync(
        provider.tunnels.single.copyWith(customDomain: 'changed.example.test'),
      ),
      throwsStateError,
    );
    final saved = await storage.load();
    expect(saved.tunnels.single.customDomain, 'app.example.test');
    expect(cf.records['id-1']?.content, 'elsewhere.example.net');
    expect(cf.records.containsKey('dns'), isTrue);
    expect(cf.dnsDeletes, 0);
    expect(
      (cf.configuration['ingress'] as List).first['hostname'],
      'app.example.test',
    );
    expect(saved.settings.pendingCloudCleanups, isEmpty);
  });

  test('写入缺 ID 且回查多条匹配，拒绝提交或批量回滚不明记录', () async {
    final cf = _RealisticDns();
    api = cf;
    cf.afterWrite = (id) {
      cf.records['other'] = CloudflareDnsRecord.fromJson({
        ...cf.records[id]!.toJson(),
        'id': 'other',
      });
    };
    await expectLater(
      provider.updateTunnelWithCloudSync(
        provider.tunnels.single.copyWith(customDomain: 'changed.example.test'),
      ),
      throwsStateError,
    );
    final saved = await storage.load();
    expect(saved.tunnels.single.customDomain, 'app.example.test');
    expect(cf.dnsDeletes, 0);
    expect(cf.records.keys, containsAll(['dns', 'id-1', 'other']));
    expect(
      saved.settings.pendingCloudCleanups.single.requiresManualReview,
      isTrue,
    );
  });

  test('通配路由仍存在时保护旧解析，手动清除后重启可完成待办', () async {
    final cf = _RealisticDns();
    api = cf;
    (cf.configuration['ingress'] as List).insert(1, {
      'hostname': '*.example.test',
      'service': 'http://localhost:9800',
    });
    await provider.updateTunnelWithCloudSync(
      provider.tunnels.single.copyWith(customDomain: 'renamed.example.test'),
    );
    expect(provider.settings.pendingCloudCleanups.single.resourceType, 'dns');
    expect(await provider.reconcilePendingCloudCleanups(), 0);
    expect(cf.records.remove('dns'), isNotNull);
    final reopened = await restart();
    await reopened.reconcilePendingCloudCleanups();
    expect(reopened.settings.pendingCloudCleanups, isEmpty);
    expect((await storage.load()).settings.pendingCloudCleanups, isEmpty);
    expect(cf.dnsDeletes, 0);
    expect(cf.records.values.single.name, 'renamed.example.test');
  });

  test('写入响应缺少 ID 时读回唯一记录，连续改名不遗留旧域名', () async {
    final cf = _RealisticDns();
    api = cf;
    final t = provider.tunnels.single;
    await provider.updateTunnelWithCloudSync(
      t.copyWith(customDomain: 'middle.example.test'),
    );
    expect((await storage.load()).tunnels.single.dnsRecordId, 'id-1');
    await provider.updateTunnelWithCloudSync(
      t.copyWith(customDomain: 'end.example.test'),
    );
    expect(provider.settings.pendingCloudCleanups, isEmpty);
    expect(cf.records.values.map((r) => r.name).toList(), ['end.example.test']);
  });

  test('Zone 取最长完整后缀，同名冲突或更具体域名属其他账号时不回退', () {
    const parent = CloudflareZone(
      id: 'parent',
      name: 'example.test',
      accountId: 'account',
    );
    const child = CloudflareZone(
      id: 'child',
      name: 'sub.example.test',
      accountId: 'account',
    );
    const foreign = CloudflareZone(
      id: 'foreign',
      name: 'sub.example.test',
      accountId: 'other',
    );
    CloudflareZone? resolve(List<CloudflareZone> zones) =>
        CloudflareZone.forHostname(zones, 'account', 'App.Sub.Example.Test');
    expect(resolve([child, parent]), child);
    expect(resolve([parent, foreign]), isNull);
    expect(resolve([parent, child, foreign]), isNull);
    expect(
      CloudflareZone.forHostname([parent], 'account', 'badexample.test'),
      isNull,
    );
  });

  test('历史 Zone ID 错误时按域名重新查询，实际 DNS 仍存在不能结束任务', () async {
    final cf = _RealisticDns();
    api = cf;
    provider.tunnels.single
      ..zoneId = 'wrong'
      ..dnsRecordId = 'outdated';
    await provider.removeTunnel('record', deleteCloudResources: true);
    expect(cf.records.keys, contains('dns'));
    expect(cf.tunnelDeletes, 1);
    final pending = provider.pendingOperations.single;
    expect(pending.phase, 'needs_manual_review');
    cf.records.clear();
    await provider.retryPendingOperation(pending.id, manual: true);
    expect(provider.pendingOperations, isEmpty);
    expect(cf.tunnelDeletes, 1);
  });

  test('端口回滚失败后仅移除本地记录不影响人工确认', () async {
    final routing = _RouteCloudApi()..failRestoration = true;
    api = routing;
    storage.failures.add(storage.saves + 2);
    await expectLater(
      provider.updateTunnelWithCloudSync(
        provider.tunnels.single.copyWith(targetPort: 9898),
      ),
      throwsA(isA<FileSystemException>()),
    );
    final task = provider.settings.pendingCloudCleanups.single;
    routing.configuration = task.previousTunnelConfiguration!;
    await provider.verifyCloudRecovery(task);
    await provider.removeTunnel('record', deleteCloudResources: false);
    expect(provider.tunnels, isEmpty);
    expect(api.dns!.id, 'dns');
    final saved = (await storage.load()).settings.pendingCloudCleanups.single;
    expect(saved.dnsWritePlanned, isFalse);
    final legacyTask = PendingCloudCleanup.fromJson(
      saved.toJson()..remove('dnsWritePlanned'),
      strict: true,
    );
    provider.settings.pendingCloudCleanups[0] = legacyTask;
    await provider.verifyCloudRecovery(legacyTask);
    provider.settings.pendingCloudCleanups[0] = saved;
    await provider.verifyCloudRecovery(saved, confirm: true);
    expect(provider.settings.pendingCloudCleanups, isEmpty);
  });

  test('创建响应丢失后重新绑定成功，验证现有路由可保留远端并解除阻塞', () async {
    final cf = _CreatingCloudApi()..unconfirmed = true;
    api = cf;
    await expectLater(
      createNew(),
      throwsA(isA<CloudflareCreateUnconfirmedException>()),
    );
    cf.visibleCreation = true;
    final visible = _VisibleNewTunnel(cf.createdName!);
    api = visible;
    expect(await provider.syncCloudflareAccount(), true);
    expect(provider.cloudflareTunnels.any((t) => t.id == 'new-remote'), true);
    final reused = await provider.createCloudflareCustomTunnel(
      id: 'other-binding',
      name: 'Reused',
      targetPort: 8061,
      zoneId: 'zone',
      hostname: 'other.example.test',
      existingTunnelId: 'new-remote',
    );
    expect(reused.cloudflareTunnelId, 'new-remote');
    expect(visible.routeWrites, 1);
    expect(visible.dnsWrites, 1);
    expect(await provider.reconcilePendingCloudCleanups(), 0);
    final task = provider.settings.pendingCloudCleanups.single;
    expect(task.tunnelId, 'new-remote');
    await provider.startTunnel(reused.id);
    expect(reused.lastErrorCode, 'cloud_operation_pending');
    final previous = visible.configuration;
    visible.configuration = {
      'ingress': [
        {'service': 'http_status:404'},
      ],
    };
    await expectLater(
      provider.verifyCloudRecovery(task, confirm: true),
      throwsStateError,
    );
    visible.configuration = previous;
    await provider.verifyCloudRecovery(task);
    await provider.verifyCloudRecovery(task, confirm: true);
    expect((await storage.load()).settings.pendingCloudCleanups, isEmpty);
    expect(visible.tunnelDeletes + visible.dnsDeletes, 0);
    expect(visible.routeWrites, 1);
    expect(visible.dnsWrites, 1);
    await provider.updateTunnelWithCloudSync(reused.copyWith(targetPort: 8062));
    expect(reused.targetPort, 8062);
  });
  test('改名前 DNS 被重建，旧 ID 查不到不能当作已清理', () async {
    final cf = _RealisticDns();
    api = cf;
    final original = cf.records.remove('dns')!;
    cf.records['recreated'] = CloudflareDnsRecord.fromJson({
      ...original.toJson(),
      'id': 'recreated',
    });
    cf.dnsWrites = 2;
    final t = provider.tunnels.single;
    await provider.updateTunnelWithCloudSync(
      t.copyWith(customDomain: 'after.example.test'),
    );
    expect(cf.records.keys, contains('recreated'));
    final task = provider.settings.pendingCloudCleanups.single;
    expect(task.requiresManualReview, isTrue);
    await expectLater(
      provider.verifyCloudRecovery(task, confirm: true),
      throwsStateError,
    );
    cf.records.remove('recreated');
    await provider.verifyCloudRecovery(task, confirm: true);
    expect(provider.settings.pendingCloudCleanups, isEmpty);
  });

  test('迁移被明确拒绝时撤销意图，保留旧绑定并允许重试', () async {
    final creating = _CreatingCloudApi();
    api = creating;
    final legacy = await addLegacy();
    creating.beforeCreate = () => throw const CloudflareApiException(
      statusCode: 403,
      message: 'fixture permission',
    );
    await expectLater(
      provider.migrateLegacyCloudflareTunnel(legacy.id),
      throwsA(isA<CloudflareApiException>()),
    );
    expect(provider.settings.pendingCloudCleanups, isEmpty);
    final saved = await storage.load();
    expect(saved.settings.pendingCloudCleanups, isEmpty);
    expect(saved.tunnels.last.isLegacySharedCloudflare, isTrue);
    expect(creating.tunnelDeletes, 0);
    creating.beforeCreate = null;
    await provider.migrateLegacyCloudflareTunnel(legacy.id);
    expect(legacy.cloudflareTunnelId, 'new-remote');
    expect((await storage.load()).settings.pendingCloudCleanups, isEmpty);
  });

  test('列表遗漏但配置仍可读取的 Tunnel 不得自动或人工确认清理', () async {
    final cf = _CreatingCloudApi()..orphan = true;
    api = cf;
    await expectLater(
      createNew(),
      throwsA(isA<CloudflareOrphanTunnelException>()),
    );
    expect(await provider.reconcilePendingCloudCleanups(), 0);
    final task = provider.settings.pendingCloudCleanups.single;
    expect(task.tunnelId, 'new-remote');
    expect(task.tunnelDeleted, isFalse);
    await expectLater(
      provider.verifyCloudRecovery(task, confirm: true),
      throwsStateError,
    );
    expect((await storage.load()).settings.pendingCloudCleanups, hasLength(1));
    expect(cf.tunnelDeletes + cf.dnsDeletes, 0);
  });

  test('创建后取凭据和回滚都失败时，原待办只补全 ID，重试只清理一次', () async {
    final creating = _CreatingCloudApi()
      ..orphan = true
      ..visibleCreation = true;
    api = creating;
    await expectLater(
      createNew(),
      throwsA(isA<CloudflareOrphanTunnelException>()),
    );
    final task = (await storage.load()).settings.pendingCloudCleanups.single;
    expect(task.tunnelId, 'new-remote');
    expect(task.expectedTunnelName, creating.createdName);
    expect(task.status, 'cleanup_failed');
    expect(await provider.reconcilePendingCloudCleanups(), 1);
    expect(creating.tunnelDeletes, 1);
    expect((await storage.load()).settings.pendingCloudCleanups, isEmpty);
  });

  test('迁移响应丢失且本地含空 Tunnel ID，仍按唯一名称完成核对', () async {
    final creating = _CreatingCloudApi()..unconfirmed = true;
    api = creating;
    final legacy = await addLegacy();
    await expectLater(
      provider.migrateLegacyCloudflareTunnel(legacy.id),
      throwsA(isA<CloudflareCreateUnconfirmedException>()),
    );
    expect(provider.settings.pendingCloudCleanups.single.tunnelId, isNull);
    creating.visibleCreation = true;
    expect(await provider.reconcilePendingCloudCleanups(), 1);
    expect(creating.tunnelDeletes, 1);
    expect(creating.creations, 1);
    expect(legacy.isLegacySharedCloudflare, isTrue);
    expect((await storage.load()).settings.pendingCloudCleanups, isEmpty);
  });

  test('名称核对得到的是本地已绑定的 Tunnel 时保留远端和待办', () async {
    final creating = _CreatingCloudApi()..unconfirmed = true;
    api = creating;
    await expectLater(
      createNew(),
      throwsA(isA<CloudflareCreateUnconfirmedException>()),
    );
    creating.visibleCreation = true;
    provider.tunnels.single.cloudflareTunnelId = 'new-remote';
    expect(await provider.reconcilePendingCloudCleanups(), 0);
    expect(creating.tunnelDeletes, 0);
    expect(creating.dnsDeletes, 0);
    expect(
      provider.settings.pendingCloudCleanups.single.tunnelId,
      'new-remote',
    );
  });

  for (final foreignAccount in [true, false]) {
    test('跨账号或设备绝不按当前列表修改创建待办 account=$foreignAccount', () async {
      final creating = _CreatingCloudApi()..unconfirmed = true;
      api = creating;
      await expectLater(
        createNew(),
        throwsA(isA<CloudflareCreateUnconfirmedException>()),
      );
      final task = provider.settings.pendingCloudCleanups.single;
      final before = jsonEncode(task.toJson());
      if (foreignAccount) {
        provider.settings.cloudflareAccountId = 'other';
      } else {
        provider.deviceId = 'other-device';
      }
      expect(await provider.reconcilePendingCloudCleanups(), 0);
      await expectLater(
        provider.verifyCloudRecovery(task, confirm: true),
        throwsStateError,
      );
      expect(creating.verifications, 0);
      expect(
        jsonEncode(provider.settings.pendingCloudCleanups.single.toJson()),
        before,
      );
      expect(
        jsonEncode(
          (await storage.load()).settings.pendingCloudCleanups.single.toJson(),
        ),
        before,
      );
    });
  }

  test('人工核对缺失的创建结果后允许重新提交，确认时再次检查远端', () async {
    final creating = _CreatingCloudApi()..unconfirmed = true;
    api = creating;
    await expectLater(
      createNew(),
      throwsA(isA<CloudflareCreateUnconfirmedException>()),
    );
    expect(await provider.reconcilePendingCloudCleanups(), 0);
    final task = provider.settings.pendingCloudCleanups.single;
    expect(task.requiresManualReview, isTrue);
    await provider.verifyCloudRecovery(task);
    expect(provider.settings.pendingCloudCleanups, hasLength(1));
    creating.visibleCreation = true;
    await expectLater(
      provider.verifyCloudRecovery(task, confirm: true),
      throwsStateError,
    );
    expect(provider.settings.pendingCloudCleanups, hasLength(1));
    creating.visibleCreation = false;
    await provider.verifyCloudRecovery(task, confirm: true);
    expect((await storage.load()).settings.pendingCloudCleanups, isEmpty);
    expect(creating.tunnelDeletes, 0);
    creating.unconfirmed = false;
    await createNew();
    expect(creating.creations, 2);
  });

  test('端口编辑失败后只读核对 Ingress，确认落盘失败保留待办，恢复后解锁', () async {
    final routing = _RouteCloudApi()..failRestoration = true;
    api = routing;
    storage.failures.add(storage.saves + 2);
    await expectLater(
      provider.updateTunnelWithCloudSync(
        provider.tunnels.single.copyWith(targetPort: 9898),
      ),
      throwsA(isA<FileSystemException>()),
    );
    final task = provider.settings.pendingCloudCleanups.single;
    expect(await provider.reconcilePendingCloudCleanups(), 0);
    await expectLater(
      provider.verifyCloudRecovery(task, confirm: true),
      throwsStateError,
    );
    expect(provider.settings.pendingCloudCleanups, hasLength(1));
    routing.configuration = task.previousTunnelConfiguration!;
    final writes = routing.routeWrites;
    await provider.verifyCloudRecovery(task);
    storage.failures.add(storage.saves + 1);
    await expectLater(
      provider.verifyCloudRecovery(task, confirm: true),
      throwsA(isA<FileSystemException>()),
    );
    expect(provider.settings.pendingCloudCleanups.single.id, task.id);
    expect(
      (await storage.load()).settings.pendingCloudCleanups.single.id,
      task.id,
    );
    await provider.verifyCloudRecovery(task, confirm: true);
    expect((await storage.load()).settings.pendingCloudCleanups, isEmpty);
    expect(routing.routeWrites, writes);
    expect(routing.dnsDeletes + routing.dnsWrites + routing.tunnelDeletes, 0);
    routing.failRestoration = false;
    await provider.updateTunnelWithCloudSync(
      provider.tunnels.single.copyWith(targetPort: 9898),
    );
    expect(provider.tunnels.single.targetPort, 9898);
  });

  test('空白 Tunnel 恢复时拒绝通配路由或缺失的 Tunnel，允许默认 404', () async {
    const task = PendingCloudCleanup(
      id: 'empty-ingress',
      resourceType: 'dns_restore',
      accountId: 'account',
      ownerDeviceId: _device,
      tunnelId: 'remote',
      zoneId: 'zone',
      hostname: 'app.example.test',
      reason: 'fixture',
      createdAt: '2026-12-26',
      previousTunnelConfiguration: {},
    );
    provider.settings.pendingCloudCleanups.add(task);
    api.exists = false;
    await expectLater(
      provider.verifyCloudRecovery(task, confirm: true),
      throwsStateError,
    );
    final routing = _RouteCloudApi()..dns = null;
    api = routing;
    routing.configuration = {
      'ingress': [
        {'hostname': '*.example.test', 'service': 'http://localhost:9000'},
        {'service': 'http_status:404'},
      ],
    };
    await expectLater(
      provider.verifyCloudRecovery(task, confirm: true),
      throwsStateError,
    );
    (routing.configuration['ingress'] as List).removeAt(0);
    await provider.verifyCloudRecovery(task, confirm: true);
    expect((await storage.load()).settings.pendingCloudCleanups, isEmpty);
    expect(routing.routeWrites + routing.dnsWrites, 0);
  });

  test('人工核对 DNS 要求原始目标与代理设置恢复，允许记录 ID 变化', () async {
    final task = PendingCloudCleanup(
      id: 'restore',
      resourceType: 'dns_restore',
      status: 'needs_manual_review',
      accountId: 'account',
      ownerDeviceId: _device,
      tunnelId: 'remote',
      zoneId: 'zone',
      hostname: 'app.example.test',
      reason: 'fixture',
      createdAt: '2026-12-26',
      previousDnsRecords: [api.dns!.toJson()],
    );
    provider.settings.pendingCloudCleanups.add(task);
    api.dns = const CloudflareDnsRecord(
      id: 'changed',
      type: 'CNAME',
      name: 'app.example.test',
      content: 'remote.cfargotunnel.com',
      proxied: false,
    );
    await expectLater(
      provider.verifyCloudRecovery(task, confirm: true),
      throwsStateError,
    );
    api.dns = CloudflareDnsRecord.fromJson({
      ...task.previousDnsRecords.single,
      'id': 'new',
    });
    await provider.verifyCloudRecovery(task, confirm: true);
    expect((await storage.load()).settings.pendingCloudCleanups, isEmpty);
    expect(api.dnsDeletes + api.tunnelDeletes, 0);
  });

  testWidgets('人工核对先显示冲突，恢复后需要再次点击确认才移除待办', (tester) async {
    AppConfig? saved;
    storage.captureSave = (config) => saved = config;
    provider.settings.pendingCloudCleanups.add(
      const PendingCloudCleanup(
        id: 'manual',
        resourceType: 'dns',
        status: 'needs_manual_review',
        accountId: 'account',
        ownerDeviceId: _device,
        hostname: 'app.example.test',
        zoneId: 'zone',
        tunnelId: 'remote',
        reason: 'fixture',
        createdAt: '2026-12-26T12:00:00Z',
      ),
    );
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: provider,
        child: const MaterialApp(home: Scaffold(body: TunnelsPage())),
      ),
    );
    Future<void> tap(String label) async {
      await tester.ensureVisible(find.text(label));
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
      // setUp 在真实异步环境创建了 Provider 的操作队列。
      for (var i = 0; i < 5 && find.text('核对中…').evaluate().isNotEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pumpAndSettle();
      }
    }

    await tap('查看待办');
    await tap('重新验证');
    expect(find.text('域名仍然指向待清理的 Tunnel'), findsOneWidget);
    expect(find.text('确认已人工处理'), findsNothing);
    api.dns = null;
    await tap('重新验证');
    expect(provider.settings.pendingCloudCleanups, hasLength(1));
    expect(saved, isNull);
    await tap('确认已人工处理');
    expect(api.verifications, 3);
    expect(api.dnsDeletes + api.tunnelDeletes, 0);
    expect(find.text('所有待办均已处理'), findsOneWidget);
    expect(saved!.settings.pendingCloudCleanups, isEmpty);
  });

  testWidgets('待办展示创建名称和账号并隐藏旧错误原文', (tester) async {
    tester.view.physicalSize = const Size(948, 622);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const name = 'easy-tunnel-fixture-unique-operation';
    const secret = 'historical-error-secret';
    provider.settings.pendingCloudCleanups.add(
      const PendingCloudCleanup(
        id: 'fixture-operation',
        resourceType: 'tunnel',
        status: 'needs_verification',
        recordId: 'pending-record',
        expectedTunnelName: name,
        accountId: 'account',
        ownerDeviceId: _device,
        reason: secret,
        createdAt: '2026-12-26T12:00:00Z',
      ),
    );
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: provider,
        child: const MaterialApp(home: Scaffold(body: TunnelsPage())),
      ),
    );
    await tester.tap(find.text('查看待办'));
    await tester.pumpAndSettle();
    expect(find.text('创建名称 $name'), findsOneWidget);
    expect(find.text('账号 account'), findsOneWidget);
    expect(find.text(secret), findsNothing);
    expect(tester.takeException(), isNull);
  });

  test('改域名期间保存日志设置，最终写盘失败仍可回滚', () async {
    final cf = _RealisticDns()..dnsWrites = 1;
    api = cf;
    cf.beforeRouteWrite = (config) async {
      if (cf.routeWrites != 0) return;
      await provider.updateSettings({'detailedLogs': false});
      storage.failures.add(storage.saves + 1);
    };
    await expectLater(
      provider.updateTunnelWithCloudSync(
        provider.tunnels.single.copyWith(customDomain: 'rename.example.test'),
      ),
      throwsA(isA<FileSystemException>()),
    );
    final saved = await storage.load();
    expect(saved.tunnels.single.customDomain, 'app.example.test');
    expect(
      (cf.configuration['ingress'] as List).first['hostname'],
      'app.example.test',
    );
    expect(cf.records.keys, ['dns']);
    expect(saved.settings.pendingCloudCleanups, isEmpty);
  });
  test('未知清理状态转人工核对，禁止自动删除', () async {
    final cf = _CreatingCloudApi()
      ..orphan = true
      ..visibleCreation = true;
    api = cf;
    await expectLater(
      createNew(),
      throwsA(isA<CloudflareOrphanTunnelException>()),
    );
    final task = provider.settings.pendingCloudCleanups.single;
    final legacy = task.toJson()..remove('status');
    expect(
      PendingCloudCleanup.fromJson(legacy, strict: true).requiresManualReview,
      isTrue,
    );
    provider.settings.pendingCloudCleanups[0] = PendingCloudCleanup.fromJson({
      ...task.toJson(),
      'status': 'needs_manual_review_v2',
    }, strict: true);
    final count = await provider.reconcilePendingCloudCleanups();
    expect(count, 0);
    expect(
      provider.settings.pendingCloudCleanups.single.requiresManualReview,
      isTrue,
    );
    expect(cf.tunnelDeletes, 0);
  });
}
