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
    if (exists)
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
    return exists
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
  String? createdName;
  void Function()? beforeCreate;
  bool bound = false;

  @override
  Future<CloudflareCreatedTunnel> createTunnel({
    required String accountId,
    required String name,
  }) async {
    beforeCreate?.call();
    creations++;
    createdName = name;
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
    if (tunnelId == 'new-remote') return {'ingress': <Map<String, dynamic>>[]};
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
  }) async => jsonDecode(jsonEncode(configuration)) as Map<String, dynamic>;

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
    bool createOnly = false,
  }) async {
    dnsWrites++;
    return 'new-dns';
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
  });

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
}
