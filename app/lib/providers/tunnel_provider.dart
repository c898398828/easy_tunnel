import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../models/tunnel_model.dart';
import '../services/cloudflare_api_service.dart';
import '../services/dependency_service.dart';
import '../services/docker_service.dart';
import '../services/parsers.dart';
import '../services/port_monitor_service.dart';
import '../services/storage_service.dart';
import '../services/tunnel_engine.dart';
import '../services/usage_history_service.dart';

class TunnelProvider extends ChangeNotifier {
  final StorageService storage;
  final DependencyService deps;
  final PortMonitorService portMonitor;
  final DockerService docker;
  final TunnelEngine engine;
  final CloudflareApiService Function(String apiToken) _cfApiFactory;
  final void Function(String title, String body) _notify;

  List<TunnelModel> tunnels = [];
  AppSettings settings = AppSettings();
  String deviceId = '';
  List<DockerContainer> dockerContainers = [];
  Map<String, PortStatus> portStatuses = {};
  int eventsToday = 0;
  final UsageHistory usage = UsageHistory();
  final Map<String, int> _lastSeenCounts = {};
  final Map<String, int> _lastSeenSuccess = {};
  final Set<String> _metricsLive = {};
  final Map<String, int> _allocatedMetricsPorts = {};
  DateTime? _usageSavedAt;

  /// 历史统计写盘节流：最多每 20 秒落盘一次（退出时会强制保存）。
  void _persistUsage() {
    final now = DateTime.now();
    final last = _usageSavedAt;
    if (last != null && now.difference(last) < const Duration(seconds: 20)) {
      return;
    }
    _usageSavedAt = now;
    unawaited(usage.saveTo(storage.usageHistoryFile));
  }

  bool cloudflaredReady = false;
  bool ngrokReady = false;

  /// 今日累计请求量取自持久化的历史统计，进程重启也不会归零。
  int get totalRequestsToday => usage.day(DateTime.now())?.total ?? 0;
  int get successRequestsToday => usage.day(DateTime.now())?.success ?? 0;
  int get errorRequestsToday =>
      (totalRequestsToday - successRequestsToday).clamp(0, totalRequestsToday);

  double get globalAvgLatencyMs {
    final active = tunnels
        .where((t) => t.status == TunnelStatus.running && t.avgLatencyMs > 0);
    if (active.isEmpty) return 0.0;
    final sum = active.fold<double>(0.0, (acc, t) => acc + t.avgLatencyMs);
    return sum / active.length;
  }

  List<CloudflareZone> cloudflareZones = [];
  List<CloudflareTunnelSummary> cloudflareTunnels = [];
  bool isSyncingCloudflare = false;
  bool hasSyncedCloudflareTunnels = false;

  String get deviceShortId {
    final cleaned =
        deviceId.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '').toLowerCase();
    if (cleaned.isEmpty) return 'local';
    return cleaned.length <= 6 ? cleaned : cleaned.substring(0, 6);
  }

  String buildManagedTunnelName(String recordId) {
    final cleanedRecord =
        recordId.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '').toLowerCase();
    final recShort = cleanedRecord.isEmpty
        ? 'rec'
        : (cleanedRecord.length <= 6
            ? cleanedRecord
            : cleanedRecord.substring(0, 6));
    return 'easy-tunnel-$deviceShortId-$recShort';
  }

  bool get isCloudflareApiMode => settings.cloudflareAuthMode == 'api';

  bool get canManageCloudflareApi =>
      isCloudflareApiMode &&
      settings.cloudflareApiToken.trim().isNotEmpty &&
      settings.cloudflareAccountId.trim().isNotEmpty;

  bool isCloudflareTunnelMissing(TunnelModel t) {
    if (!hasSyncedCloudflareTunnels || !t.hasDedicatedCloudflareTunnel) {
      return false;
    }
    return !cloudflareTunnels.any((ct) => ct.id == t.cloudflareTunnelId);
  }

  CloudflareZone? findZoneForHostname(String hostname) {
    final normalized = hostname.trim().toLowerCase();
    if (normalized.isEmpty) return null;
    CloudflareZone? best;
    for (final z in cloudflareZones) {
      final zoneName = z.name.trim().toLowerCase();
      if (normalized == zoneName || normalized.endsWith('.$zoneName')) {
        if (best == null || zoneName.length > best.name.length) {
          best = z;
        }
      }
    }
    return best;
  }

  int get runningCount =>
      tunnels.where((t) => t.status == TunnelStatus.running).length;

  double get onlineRate =>
      tunnels.isEmpty ? 0.0 : runningCount / tunnels.length;

  int get dockerTunnelCount =>
      tunnels.where((t) => t.dockerContainerName != null).length;

  int get localTunnelCount => tunnels.length - dockerTunnelCount;

  int get listeningPortCount =>
      portStatuses.values.where((p) => p.inUse).length;

  int get idlePortCount {
    final idle = tunnels.length - listeningPortCount;
    return idle > 0 ? idle : 0;
  }

  int _currentTab = 0;
  int get currentTab => _currentTab;
  set currentTab(int v) {
    _currentTab = v;
    notifyListeners();
  }

  String? _selectedLogTunnelId;
  String? get selectedLogTunnelId => _selectedLogTunnelId;
  set selectedLogTunnelId(String? v) {
    _selectedLogTunnelId = v;
    notifyListeners();
  }

  final Map<String, Process> _processes = {};
  final Map<String, Future<void>> _inFlightStarts = {};
  final Set<String> _manualStop = {};
  final Map<String, int> _retryCount = {};
  Timer? _inspectTimer;
  Duration _inspectInterval = const Duration(seconds: 6);
  Duration get inspectInterval => _inspectInterval;
  Timer? _dockerTimer;
  bool _disposed = false;

  Set<int> get _activePids => {
        for (final p in _processes.values) p.pid,
        for (final t in tunnels)
          if (t.processPid != null) t.processPid!,
      };

  String get _managedBinDir => deps.binDir.path;

  TunnelProvider({
    required this.storage,
    required this.deps,
    PortMonitorService? portMonitor,
    DockerService? docker,
    TunnelEngine? engine,
    CloudflareApiService Function(String apiToken)? cloudflareApiFactory,
    void Function(String title, String body)? notify,
  })  : portMonitor = portMonitor ?? PortMonitorService(),
        docker = docker ?? DockerService(),
        engine = engine ?? TunnelEngine(),
        _cfApiFactory = cloudflareApiFactory ?? _defaultCfApiFactory,
        _notify = notify ?? _noop;

  static CloudflareApiService _defaultCfApiFactory(String apiToken) =>
      CloudflareApiService(apiToken: apiToken);

  static void _noop(String a, String b) {}

  static Future<TunnelProvider> bootstrap(
          {void Function(String, String)? notify}) async =>
      TunnelProvider(
        storage: await StorageService.create(),
        deps: await DependencyService.create(),
        notify: notify,
      );

  void _restartInspectTimer() {
    _inspectTimer?.cancel();
    final seconds = settings.inspectIntervalSeconds.clamp(1, 300);
    _inspectInterval = Duration(seconds: seconds);
    _inspectTimer = Timer.periodic(_inspectInterval, (_) => inspectAllPorts());
  }

  Future<void> init() async {
    final config = await storage.load();
    deviceId = await storage.loadOrCreateDeviceId();
    settings = config.settings;
    for (final t in config.tunnels) {
      t.status = TunnelStatus.stopped;
      t.processPid = null;
      t.logs.clear();
      t.requestCount = 0;
      t.successCount = 0;
      t.errorCount = 0;
      t.metricsUrl = null;
    }
    tunnels = config.tunnels;
    await usage.loadFrom(storage.usageHistoryFile);
    _restartInspectTimer();
    _dockerTimer =
        Timer.periodic(const Duration(seconds: 15), (_) => refreshDocker());
    unawaited(_prepareDependencies());
    unawaited(refreshDocker());
    unawaited(portMonitor.killOrphanTunnels(
      managedBinDir: _managedBinDir,
      excludePids: _activePids,
    ));
    if (settings.cloudflareAuthMode == 'api' &&
        settings.cloudflareApiToken.trim().isNotEmpty) {
      unawaited(syncCloudflareAccount().catchError((_) => false));
    }
    await inspectAllPorts();
    notifyListeners();
  }

  /// 使用 Cloudflare API Token 同步账号信息 (托管域名列表、已有 Tunnel 列表)。
  ///
  /// 注意：同步不会自动覆盖全局或单条隧道已绑定的 Tunnel ID 与运行 Token，
  /// 避免多设备或手动模式配置被静默篡改。
  Future<bool> syncCloudflareAccount({String? token}) async {
    final effectiveToken = (token ?? settings.cloudflareApiToken).trim();
    if (effectiveToken.isEmpty) return false;

    isSyncingCloudflare = true;
    notifyListeners();

    final api = _cfApiFactory(effectiveToken);
    try {
      final valid = await api.verifyToken();
      if (!valid) {
        throw Exception('Cloudflare API Token 验证未通过或状态非 active');
      }

      // 1. 获取托管的所有主域名 (Zones)
      final zones = await api.listZones();
      cloudflareZones = zones;

      final tokenChanged =
          effectiveToken != settings.cloudflareApiToken.trim();
      String accountId =
          tokenChanged ? '' : settings.cloudflareAccountId.trim();
      if (zones.isNotEmpty) {
        final accountStillValid = accountId.isNotEmpty &&
            zones.any((z) => z.accountId == accountId);
        if (!accountStillValid) {
          accountId = zones.first.accountId;
          settings.cloudflareAccountId = accountId;
        }
      } else if (tokenChanged) {
        settings.cloudflareAccountId = '';
        cloudflareTunnels = [];
        hasSyncedCloudflareTunnels = false;
      }

      // 2. 获取 Tunnel 列表用于展示、选择与有效性校验，但不覆盖已保存的绑定。
      if (accountId.isNotEmpty) {
        final tunnelsList = await api.listTunnels(accountId);
        cloudflareTunnels = tunnelsList;
        hasSyncedCloudflareTunnels = true;
      }

      settings.cloudflareApiToken = effectiveToken;
      settings.cloudflareAuthMode = 'api';
      await _persist();
      isSyncingCloudflare = false;
      notifyListeners();
      return true;
    } catch (e) {
      isSyncingCloudflare = false;
      notifyListeners();
      rethrow;
    } finally {
      api.close();
    }
  }

  /// 为新穿透记录创建（或绑定已有）Cloudflare Tunnel、配置 Ingress 并写入 DNS CNAME。
  ///
  /// - [existingTunnelId] 为空时自动创建本条记录专属的独立 Tunnel（`managedByApp = true`）。
  /// - 任何冲突（[CloudflareDnsConflictException]）会在创建云端 Tunnel 前抛出；
  /// - 若创建 Tunnel 后在 Ingress/DNS/落盘阶段失败，会自动回滚已创建的云端资源。
  Future<TunnelModel> createCloudflareCustomTunnel({
    String? id,
    required String name,
    required int targetPort,
    String? dockerContainerName,
    required String zoneId,
    required String hostname,
    String? existingTunnelId,
    bool allowOverwriteDns = false,
  }) async {
    final token = settings.cloudflareApiToken.trim();
    final accountId = settings.cloudflareAccountId.trim();
    final normalizedHost = hostname.trim().toLowerCase();
    final trimmedExistingId = existingTunnelId?.trim();
    final useExisting =
        trimmedExistingId != null && trimmedExistingId.isNotEmpty;

    if (token.isEmpty || accountId.isEmpty) {
      throw Exception('缺少 Cloudflare API 凭据或 Account ID，请在系统设置中同步账户。');
    }
    if (normalizedHost.isEmpty || zoneId.trim().isEmpty) {
      throw Exception('请填写有效的自定义域名并选择所属主域名。');
    }
    if (deviceId.isEmpty) {
      deviceId = await storage.loadOrCreateDeviceId();
    }

    final recordId = id ?? newId();
    final api = _cfApiFactory(token);
    String? createdTunnelId;
    String? createdDnsRecordId;
    var boundExistingRoute = false;
    var dnsUpserted = false;
    TunnelModel? addedModel;

    try {
      // 1. 前置 DNS 冲突检测（未确认覆盖前绝不创建新 Tunnel，避免产生孤儿资源）
      if (!allowOverwriteDns) {
        final conflicts = await api.findDnsConflicts(
          zoneId: zoneId,
          hostname: normalizedHost,
          expectedTunnelId: useExisting ? trimmedExistingId : null,
        );
        if (conflicts.isNotEmpty) {
          throw CloudflareDnsConflictException(
            hostname: normalizedHost,
            targetContent: useExisting
                ? '$trimmedExistingId.cfargotunnel.com'
                : '<新独立 Tunnel>.cfargotunnel.com',
            conflictingRecords: conflicts,
          );
        }
      }

      late final String tunnelId;
      late final String tunnelName;
      late final String runToken;
      late final bool managed;

      if (!useExisting) {
        final cfName = buildManagedTunnelName(recordId);
        final created = await api.createTunnel(
          accountId: accountId,
          name: cfName,
        );
        createdTunnelId = created.id;
        tunnelId = created.id;
        tunnelName = created.name;
        runToken = created.token;
        managed = true;

        await api.bindTunnelRoute(
          accountId: accountId,
          tunnelId: tunnelId,
          hostname: normalizedHost,
          localPort: targetPort,
          replaceAll: true,
        );
      } else {
        tunnelId = trimmedExistingId;
        final summary = cloudflareTunnels
            .where((ct) => ct.id == tunnelId)
            .firstOrNull;
        tunnelName = summary?.name ?? tunnelId;
        runToken = await api.getTunnelToken(accountId, tunnelId);
        if (runToken.isEmpty) {
          throw Exception('未能获取所选 Cloudflare Tunnel 的运行 Token');
        }
        managed = false;

        await api.bindTunnelRoute(
          accountId: accountId,
          tunnelId: tunnelId,
          hostname: normalizedHost,
          localPort: targetPort,
          replaceAll: false,
        );
        boundExistingRoute = true;
      }

      final dnsId = await api.upsertDnsCnameRecord(
        zoneId: zoneId,
        hostname: normalizedHost,
        tunnelId: tunnelId,
        allowOverwrite: allowOverwriteDns,
      );
      createdDnsRecordId = dnsId;
      dnsUpserted = true;

      final model = TunnelModel(
        id: recordId,
        name: name,
        targetPort: targetPort,
        dockerContainerName: dockerContainerName,
        provider: 'cloudflare',
        mode: 'custom',
        customDomain: normalizedHost,
        token: runToken,
        cloudflareTunnelId: tunnelId,
        cloudflareTunnelName: tunnelName,
        zoneId: zoneId,
        dnsRecordId: dnsId.isEmpty ? null : dnsId,
        managedByApp: managed,
        bindingMode: managed ? 'dedicated' : 'existing',
        ownerDeviceId: managed ? deviceId : null,
      );

      tunnels.add(model);
      addedModel = model;
      if (createdTunnelId != null &&
          !cloudflareTunnels.any((ct) => ct.id == createdTunnelId)) {
        cloudflareTunnels = [
          ...cloudflareTunnels,
          CloudflareTunnelSummary(
            id: tunnelId,
            name: tunnelName,
            status: 'inactive',
          ),
        ];
      }
      await _persist();
      notifyListeners();
      unawaited(_inspectOne(model));
      return model;
    } catch (_) {
      if (addedModel != null) {
        tunnels.removeWhere((t) => t.id == addedModel!.id);
      }
      if (createdTunnelId != null) {
        cloudflareTunnels.removeWhere((ct) => ct.id == createdTunnelId);
        if (createdDnsRecordId != null &&
            createdDnsRecordId.isNotEmpty &&
            !allowOverwriteDns) {
          try {
            await api.deleteDnsRecordIfTargetsTunnel(
              zoneId: zoneId,
              recordId: createdDnsRecordId,
              expectedTunnelId: createdTunnelId,
              expectedHostname: normalizedHost,
            );
          } catch (_) {}
        }
        try {
          await api.deleteTunnel(
            accountId: accountId,
            tunnelId: createdTunnelId,
            cascade: true,
          );
        } catch (_) {}
      } else if (boundExistingRoute && !dnsUpserted && useExisting) {
        try {
          await api.removeTunnelRoute(
            accountId: accountId,
            tunnelId: trimmedExistingId,
            hostname: normalizedHost,
          );
        } catch (_) {}
      }
      rethrow;
    } finally {
      api.close();
    }
  }

  /// 更新单条穿透记录，并在绑定了 Cloudflare Tunnel 时同步更新 Ingress 与 DNS。
  Future<void> updateTunnelWithCloudSync(
    TunnelModel updated, {
    String? zoneId,
    bool allowOverwriteDns = false,
  }) async {
    final idx = tunnels.indexWhere((x) => x.id == updated.id);
    if (idx < 0) return;
    final existing = tunnels[idx];

    var next = updated;
    final oldDomain = (existing.customDomain ?? '').trim().toLowerCase();
    final newDomain = (next.customDomain ?? '').trim().toLowerCase();
    final domainChanged = oldDomain != newDomain;
    final portChanged = existing.targetPort != next.targetPort;

    final shouldSyncCloudflare = next.provider == 'cloudflare' &&
        next.mode == 'custom' &&
        next.hasDedicatedCloudflareTunnel &&
        canManageCloudflareApi &&
        newDomain.isNotEmpty &&
        (domainChanged || portChanged);

    if (shouldSyncCloudflare) {
      var targetZoneId = (zoneId ??
              next.zoneId ??
              findZoneForHostname(newDomain)?.id ??
              '')
          .trim();
      if (domainChanged && targetZoneId.isEmpty && cloudflareZones.isEmpty) {
        await syncCloudflareAccount();
        targetZoneId = (zoneId ??
                next.zoneId ??
                findZoneForHostname(newDomain)?.id ??
                '')
            .trim();
      }
      if (domainChanged && targetZoneId.isEmpty) {
        throw Exception('未找到与域名 $newDomain 匹配的 Cloudflare 主域名 (Zone)');
      }

      final api = _cfApiFactory(settings.cloudflareApiToken.trim());
      try {
        if (domainChanged && !allowOverwriteDns) {
          final conflicts = await api.findDnsConflicts(
            zoneId: targetZoneId,
            hostname: newDomain,
            expectedTunnelId: next.cloudflareTunnelId,
          );
          if (conflicts.isNotEmpty) {
            throw CloudflareDnsConflictException(
              hostname: newDomain,
              targetContent: '${next.cloudflareTunnelId}.cfargotunnel.com',
              conflictingRecords: conflicts,
            );
          }
        }

        // 始终采用读-改-写（replaceAll: false），避免其他记录复用此 Tunnel 时被误清空规则。
        await api.bindTunnelRoute(
          accountId: settings.cloudflareAccountId.trim(),
          tunnelId: next.cloudflareTunnelId!,
          hostname: newDomain,
          localPort: next.targetPort,
          replaceAll: false,
          previousHostname: domainChanged ? oldDomain : null,
        );

        if (domainChanged) {
          late final String newDnsId;
          try {
            newDnsId = await api.upsertDnsCnameRecord(
              zoneId: targetZoneId,
              hostname: newDomain,
              tunnelId: next.cloudflareTunnelId!,
              allowOverwrite: allowOverwriteDns,
            );
          } catch (_) {
            // DNS 写入失败时尽力回滚刚刚变更的 Ingress，避免远端与本地脱节。
            if (oldDomain.isNotEmpty) {
              try {
                await api.bindTunnelRoute(
                  accountId: settings.cloudflareAccountId.trim(),
                  tunnelId: next.cloudflareTunnelId!,
                  hostname: oldDomain,
                  localPort: existing.targetPort,
                  replaceAll: false,
                  previousHostname: newDomain,
                );
              } catch (_) {}
            }
            rethrow;
          }
          if (existing.managedByApp &&
              existing.zoneId != null &&
              existing.zoneId!.isNotEmpty &&
              existing.dnsRecordId != null &&
              existing.dnsRecordId!.isNotEmpty &&
              existing.cloudflareTunnelId != null &&
              existing.cloudflareTunnelId!.isNotEmpty) {
            try {
              await api.deleteDnsRecordIfTargetsTunnel(
                zoneId: existing.zoneId!,
                recordId: existing.dnsRecordId!,
                expectedTunnelId: existing.cloudflareTunnelId!,
                expectedHostname: oldDomain.isEmpty ? null : oldDomain,
              );
            } catch (_) {}
          }
          next = next.copyWith(
            customDomain: newDomain,
            zoneId: targetZoneId,
            dnsRecordId: newDnsId.isEmpty ? null : newDnsId,
            clearDnsRecordId: newDnsId.isEmpty,
          );
        }
      } finally {
        api.close();
      }
    }

    if (next.status == TunnelStatus.running &&
        domainChanged &&
        newDomain.isNotEmpty) {
      next.publicUrl = 'https://$newDomain';
    }
    tunnels[idx] = next;
    await _persist();
    notifyListeners();
    unawaited(_inspectOne(next));

    // 对依赖本地命令行参数的运行中隧道，端口/域名/Token 变更后自动重启使其立即生效。
    final tokenChanged = (existing.token ?? '') != (next.token ?? '');
    final needsProcessRestart = existing.status == TunnelStatus.running &&
        (tokenChanged ||
            (next.mode == 'quick' && portChanged) ||
            (next.provider == 'ngrok' && (portChanged || domainChanged)));
    if (needsProcessRestart) {
      await stopTunnel(next.id);
      await startTunnel(next.id);
    }
  }

  /// 将旧版共享 Tunnel 穿透记录迁移为专属独立 Cloudflare Tunnel。
  Future<void> migrateLegacyCloudflareTunnel(
    String id, {
    String? zoneId,
    bool allowOverwriteDns = false,
  }) async {
    final t = tunnelById(id);
    if (t == null) {
      throw Exception('未找到指定的穿透记录');
    }
    if (!t.isLegacySharedCloudflare) {
      throw Exception('该隧道已绑定独立 Cloudflare Tunnel，无需迁移');
    }
    if (!canManageCloudflareApi) {
      throw Exception('请先在系统设置中切换到 Cloudflare API 模式并同步账户');
    }

    final hostname = (t.customDomain ?? '').trim().toLowerCase();
    if (hostname.isEmpty) {
      throw Exception('该旧记录未填写自定义域名，无法自动迁移');
    }
    var targetZoneId =
        (zoneId ?? t.zoneId ?? findZoneForHostname(hostname)?.id ?? '').trim();
    if (targetZoneId.isEmpty && cloudflareZones.isEmpty) {
      await syncCloudflareAccount();
      targetZoneId =
          (zoneId ?? t.zoneId ?? findZoneForHostname(hostname)?.id ?? '').trim();
    }
    if (targetZoneId.isEmpty) {
      throw Exception('未找到与域名 $hostname 匹配的 Cloudflare 主域名，请先同步账户');
    }
    if (deviceId.isEmpty) {
      deviceId = await storage.loadOrCreateDeviceId();
    }

    final api = _cfApiFactory(settings.cloudflareApiToken.trim());
    String? createdTunnelId;
    var dnsSwitched = false;

    try {
      // 1. 迁移前先做 DNS 冲突检查（旧域名通常指向旧共享 Tunnel，需用户显式确认切换）
      if (!allowOverwriteDns) {
        final conflicts = await api.findDnsConflicts(
          zoneId: targetZoneId,
          hostname: hostname,
        );
        if (conflicts.isNotEmpty) {
          throw CloudflareDnsConflictException(
            hostname: hostname,
            targetContent: '<新独立 Tunnel>.cfargotunnel.com',
            conflictingRecords: conflicts,
          );
        }
      }

      // 2. 先保持旧隧道运行，完成新独立 Tunnel 创建、Ingress 配置与 DNS 切换，避免服务提前中断。
      final wasRunning = t.status == TunnelStatus.running;
      final cfName = buildManagedTunnelName(t.id);
      final created = await api.createTunnel(
        accountId: settings.cloudflareAccountId.trim(),
        name: cfName,
      );
      createdTunnelId = created.id;

      await api.bindTunnelRoute(
        accountId: settings.cloudflareAccountId.trim(),
        tunnelId: created.id,
        hostname: hostname,
        localPort: t.targetPort,
        replaceAll: true,
      );

      final dnsId = await api.upsertDnsCnameRecord(
        zoneId: targetZoneId,
        hostname: hostname,
        tunnelId: created.id,
        allowOverwrite: allowOverwriteDns,
      );
      dnsSwitched = true;

      t.cloudflareTunnelId = created.id;
      t.cloudflareTunnelName = created.name;
      t.token = created.token;
      t.zoneId = targetZoneId;
      t.dnsRecordId = dnsId.isEmpty ? null : dnsId;
      t.managedByApp = true;
      t.bindingMode = 'dedicated';
      t.ownerDeviceId = deviceId;

      if (!cloudflareTunnels.any((ct) => ct.id == created.id)) {
        cloudflareTunnels = [
          ...cloudflareTunnels,
          CloudflareTunnelSummary(
            id: created.id,
            name: created.name,
            status: 'inactive',
          ),
        ];
      }

      await _persist();
      notifyListeners();

      // 3. 新配置持久化后再平滑切换本地进程。
      if (wasRunning || t.status != TunnelStatus.stopped) {
        await stopTunnel(id);
        if (wasRunning) {
          unawaited(startTunnel(id));
        }
      }
    } catch (_) {
      // 若 DNS 尚未切换，安全回滚删除新建 Tunnel；
      // 若 DNS 已切换成功但仅本地保存失败，绝不删除已被 DNS 指向的新 Tunnel，避免造成公网黑洞。
      if (createdTunnelId != null && !dnsSwitched) {
        cloudflareTunnels.removeWhere((ct) => ct.id == createdTunnelId);
        try {
          await api.deleteTunnel(
            accountId: settings.cloudflareAccountId.trim(),
            tunnelId: createdTunnelId,
            cascade: true,
          );
        } catch (_) {}
      }
      rethrow;
    } finally {
      api.close();
    }
  }

  /// 兼容旧调用：在指定或全局 Tunnel 上写入 DNS 与 Ingress（默认开启冲突检测）。
  Future<void> autoBindCloudflareTunnelRoute({
    required String zoneId,
    required String hostname,
    required int targetPort,
    String? tunnelId,
    bool allowOverwriteDns = false,
  }) async {
    final token = settings.cloudflareApiToken.trim();
    final accountId = settings.cloudflareAccountId.trim();
    final effectiveTunnelId = (tunnelId ?? settings.cloudflareTunnelId).trim();

    if (token.isEmpty || accountId.isEmpty || effectiveTunnelId.isEmpty) {
      throw Exception('缺少 Cloudflare API 凭据或未关联 Tunnel ID，请在配置中同步账户。');
    }

    final api = _cfApiFactory(token);
    try {
      await api.upsertDnsCnameRecord(
        zoneId: zoneId,
        hostname: hostname,
        tunnelId: effectiveTunnelId,
        allowOverwrite: allowOverwriteDns,
      );

      await api.bindTunnelRoute(
        accountId: accountId,
        tunnelId: effectiveTunnelId,
        hostname: hostname,
        localPort: targetPort,
      );
    } finally {
      api.close();
    }
  }

  Future<void> _prepareDependencies() async {
    try {
      await deps.ensureCloudflared();
      cloudflaredReady = true;
    } catch (_) {
      cloudflaredReady = false;
    }
    try {
      await deps.ensureNgrok();
      ngrokReady = true;
    } catch (_) {
      ngrokReady = false;
    }
    notifyListeners();
  }

  TunnelModel? tunnelById(String id) {
    for (final t in tunnels) {
      if (t.id == id) return t;
    }
    return null;
  }

  bool isOrphanOccupied(TunnelModel t) {
    if (t.status != TunnelStatus.stopped) return false;
    final status = portStatuses[t.id];
    if (status?.inUse != true) return false;
    final name = (status?.processName ?? '').toLowerCase();
    return name.contains('cloudflared') || name.contains('ngrok');
  }

  int get conflictCount => tunnels.where(isOrphanOccupied).length;

  Future<void> _persist() =>
      storage.save(AppConfig(tunnels: tunnels, settings: settings));

  Future<void> addTunnel(TunnelModel t) async {
    tunnels.add(t);
    await _persist();
    notifyListeners();
    unawaited(_inspectOne(t));
  }

  Future<void> updateTunnel(TunnelModel t) async {
    final i = tunnels.indexWhere((x) => x.id == t.id);
    if (i >= 0) tunnels[i] = t;
    await _persist();
    notifyListeners();
  }

  /// 删除隧道记录。
  ///
  /// 当 [deleteCloudResources] 为 true 时，仅对本软件自动创建的独立 Tunnel
  /// （`managedByApp == true`）执行云端 DNS 记录与 Tunnel 清理；
  /// 外部手动创建或共享的 Tunnel 绝不自动删除。
  Future<void> removeTunnel(
    String id, {
    bool deleteCloudResources = false,
  }) async {
    final t = tunnelById(id);
    await stopTunnel(id);

    if (deleteCloudResources &&
        t != null &&
        t.managedByApp &&
        t.hasDedicatedCloudflareTunnel) {
      if (!canManageCloudflareApi) {
        throw Exception('当前未处于 Cloudflare API 模式或缺少凭据，无法清理云端资源');
      }
      final api = _cfApiFactory(settings.cloudflareApiToken.trim());
      try {
        // 先删 Tunnel 再校验并删除 DNS：避免删完 DNS 后 Tunnel 删除失败造成状态撕裂，
        // 且删除 DNS 前二次校验记录仍指向当前 Tunnel，绝不误删已被其他设备覆盖的新解析。
        await api.deleteTunnel(
          accountId: settings.cloudflareAccountId.trim(),
          tunnelId: t.cloudflareTunnelId!,
          cascade: true,
        );
        cloudflareTunnels.removeWhere((ct) => ct.id == t.cloudflareTunnelId);
        if (t.zoneId != null &&
            t.zoneId!.isNotEmpty &&
            t.dnsRecordId != null &&
            t.dnsRecordId!.isNotEmpty) {
          try {
            await api.deleteDnsRecordIfTargetsTunnel(
              zoneId: t.zoneId!,
              recordId: t.dnsRecordId!,
              expectedTunnelId: t.cloudflareTunnelId!,
              expectedHostname: t.customDomain,
            );
          } catch (_) {}
        }
      } finally {
        api.close();
      }
    }

    tunnels.removeWhere((item) => item.id == id);
    portStatuses.remove(id);
    _allocatedMetricsPorts.remove(id);
    _lastSeenCounts.remove(id);
    _lastSeenSuccess.remove(id);
    _metricsLive.remove(id);
    if (_selectedLogTunnelId == id) _selectedLogTunnelId = null;
    await _persist();
    notifyListeners();
  }

  Future<PortStatus> inspectPort(int port) => portMonitor.inspect(port);

  Future<void> _inspectOne(TunnelModel t) async {
    try {
      portStatuses[t.id] = await portMonitor.inspect(t.targetPort);
      notifyListeners();
    } catch (_) {}
  }

  Future<void> probeTunnelLatency(TunnelModel t) async {
    if (t.status != TunnelStatus.running) return;
    final sw = Stopwatch()..start();
    try {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 2);
      final req = await client.openUrl(
          'GET', Uri.parse('http://127.0.0.1:${t.targetPort}'));
      req.headers.set('User-Agent', 'EasyTunnel-Probe');
      final resp = await req.close();
      await resp.drain();
      client.close();
      sw.stop();
      final ms = (sw.elapsedMicroseconds / 1000.0).clamp(1.0, 9999.0);
      t.lastLatencyMs = ms;
      t.avgLatencyMs =
          t.avgLatencyMs == 0 ? ms : (t.avgLatencyMs * 0.7 + ms * 0.3);
      t.lastActiveTime = DateTime.now();
      notifyListeners();
    } catch (_) {
      sw.stop();
    }
  }

  Future<void> inspectAllPorts() async {
    for (final t in tunnels) {
      await _inspectOne(t);
      if (t.status == TunnelStatus.running) {
        unawaited(probeTunnelLatency(t));
        unawaited(pollTunnelMetrics(t));
      }
    }
  }

  Future<TunnelStats?> _fetchCloudflareStats(String url) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 1);
    try {
      final req = await client.getUrl(Uri.parse(url));
      final resp = await req.close();
      if (resp.statusCode == HttpStatus.ok) {
        final body = await resp.transform(utf8.decoder).join();
        return parseCloudflarePrometheusMetrics(body);
      }
    } catch (_) {
    } finally {
      client.close();
    }
    return null;
  }

  Future<TunnelStats?> _fetchNgrokStats(
    String baseUrl, {
    String? expectedPublicUrl,
    int? expectedPort,
  }) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 1);
    try {
      final tunnelsReq =
          await client.getUrl(Uri.parse('$baseUrl/api/tunnels'));
      final tunnelsResp = await tunnelsReq.close();
      if (tunnelsResp.statusCode != HttpStatus.ok) {
        return null;
      }
      final tunnelsBody = await tunnelsResp.transform(utf8.decoder).join();
      final tunnelsJson = jsonDecode(tunnelsBody) as Map<String, dynamic>;

      Map<String, dynamic>? requestsJson;
      try {
        final reqsReq =
            await client.getUrl(Uri.parse('$baseUrl/api/requests/http'));
        final reqsResp = await reqsReq.close();
        if (reqsResp.statusCode == HttpStatus.ok) {
          final reqsBody = await reqsResp.transform(utf8.decoder).join();
          requestsJson = jsonDecode(reqsBody) as Map<String, dynamic>;
        }
      } catch (_) {}

      return parseNgrokMetrics(
        tunnelsJson,
        requestsJson,
        expectedPublicUrl,
        expectedPort,
      );
    } catch (_) {
    } finally {
      client.close();
    }
    return null;
  }

  Future<void> pollTunnelMetrics(TunnelModel t) async {
    if (t.status != TunnelStatus.running) return;

    TunnelStats? stats;
    try {
      if (t.provider == 'cloudflare') {
        // 每条 Cloudflare 隧道已分配独立的 --metrics 端口；仅查询其专属地址，避免多条隧道串读统计。
        final endpoints = <String>[
          if (t.metricsUrl != null && t.metricsUrl!.isNotEmpty)
            t.metricsUrl!
          else
            'http://127.0.0.1:${settings.metricsPort}/metrics',
        ];
        for (final url in endpoints) {
          stats = await _fetchCloudflareStats(url);
          if (stats != null) {
            t.metricsUrl = url;
            break;
          }
        }
      } else if (t.provider == 'ngrok') {
        final claimedByOthers = <String>{
          for (final other in tunnels)
            if (other.id != t.id &&
                other.provider == 'ngrok' &&
                other.status == TunnelStatus.running &&
                other.metricsUrl != null &&
                other.metricsUrl!.isNotEmpty)
              other.metricsUrl!,
        };
        final endpoints = <String>[
          if (t.metricsUrl != null && t.metricsUrl!.isNotEmpty) t.metricsUrl!,
          for (final fallback in const [
            'http://127.0.0.1:4040',
            'http://127.0.0.1:4041',
          ])
            if (fallback != t.metricsUrl && !claimedByOthers.contains(fallback))
              fallback,
        ];
        for (final base in endpoints) {
          stats = await _fetchNgrokStats(
            base,
            expectedPublicUrl: t.publicUrl,
            expectedPort: t.targetPort,
          );
          if (stats != null) {
            t.metricsUrl = base;
            break;
          }
        }
      }
    } catch (_) {
      return;
    }
    if (stats == null) return;

    _metricsLive.add(t.id);
    _applyStats(t, stats);
    notifyListeners();
  }

  /// 用一次采集结果更新隧道计数，并把新增的增量记入对应时间段。
  ///
  /// 穿透进程的 metrics 是累计值，进程重启后会归零，因此这里按增量方式
  /// 记入当前分钟/小时/天，避免一整天的流量堆进同一根柱子。
  void _applyStats(TunnelModel t, TunnelStats stats) {
    final lastTotal = _lastSeenCounts[t.id];
    final lastSuccess = _lastSeenSuccess[t.id] ?? 0;
    final total = stats.totalRequests;
    final restarted = lastTotal != null && total < lastTotal;

    final delta = lastTotal == null || restarted ? total : total - lastTotal;
    if (delta > 0) {
      final successDelta = lastTotal == null || restarted
          ? stats.successCount
          : (stats.successCount - lastSuccess).clamp(0, delta);
      usage.add(delta, success: successDelta);
      _persistUsage();
    }
    _lastSeenCounts[t.id] = total;
    _lastSeenSuccess[t.id] = stats.successCount;

    t.requestCount = total;
    t.successCount = stats.successCount;
    t.errorCount = stats.errorCount;

    if (stats.avgLatencyMs != null && stats.avgLatencyMs! > 0) {
      t.lastLatencyMs = stats.avgLatencyMs!;
      t.avgLatencyMs = t.avgLatencyMs == 0
          ? stats.avgLatencyMs!
          : (t.avgLatencyMs * 0.7 + stats.avgLatencyMs! * 0.3);
    }
  }

  /// 供概览柱状图使用的区间统计。
  UsageBucket usageInRange(DateTime start, DateTime end, String granularity) =>
      usage.range(start, end, granularity);

  Future<void> refreshDocker() async {
    dockerContainers = await docker.listContainers();
    notifyListeners();
  }

  String _resolveToken(TunnelModel t) {
    if (t.token != null && t.token!.isNotEmpty) return t.token!;
    return t.provider == 'cloudflare'
        ? settings.cloudflareToken
        : settings.ngrokToken;
  }

  void _appendLog(TunnelModel t, String line) {
    final metricsAddr = extractMetricsAddress(line);
    if (metricsAddr != null) {
      t.metricsUrl = t.provider == 'cloudflare'
          ? 'http://$metricsAddr/metrics'
          : 'http://$metricsAddr';
    }

    final lower = line.toLowerCase();
    final isHttpAccess = (RegExp(
                    r'\b(GET|POST|PUT|DELETE|PATCH|HEAD|OPTIONS)\s+/\S*',
                    caseSensitive: false)
                .hasMatch(line) ||
            lower.contains('status=') ||
            lower.contains('200 ok') ||
            lower.contains('-> 200')) &&
        !lower.contains('settings: map') &&
        !lower.contains('connectivity') &&
        !lower.contains('precheck');

    // 已能从本地 metrics 接口拿到精确累计值时，日志行不再重复计数。
    if (isHttpAccess && !_metricsLive.contains(t.id)) {
      final durationMatch = RegExp(r'\((\d+(?:\.\d+)?)ms\)').firstMatch(line);
      final ms = durationMatch != null
          ? double.tryParse(durationMatch.group(1)!)
          : null;
      if (ms != null && ms > 0) {
        t.lastLatencyMs = ms;
        t.avgLatencyMs =
            t.avgLatencyMs == 0 ? ms : (t.avgLatencyMs * 0.7 + ms * 0.3);
      }

      final isSuccess = lower.contains('200') ||
          lower.contains('201') ||
          lower.contains('204') ||
          lower.contains('304') ||
          lower.contains('301') ||
          lower.contains('302');
      final isError = !isSuccess &&
          (lower.contains('400') ||
              lower.contains('401') ||
              lower.contains('403') ||
              lower.contains('404') ||
              lower.contains('500') ||
              lower.contains('502') ||
              lower.contains('503'));

      t.requestCount++;
      if (isSuccess) t.successCount++;
      if (isError) t.errorCount++;
      usage.add(1, success: isSuccess ? 1 : 0, at: DateTime.now());
      _persistUsage();
      _lastSeenCounts[t.id] = t.requestCount;
      _lastSeenSuccess[t.id] = t.successCount;
    }

    final important = line.contains('ERR') ||
        line.contains('error') ||
        line.contains('failed') ||
        line.contains('Your quick Tunnel') ||
        line.contains('started tunnel') ||
        extractPublicUrl(line) != null;
    if (!settings.detailedLogs && !important) return;
    t.logs.add(line);
    if (t.logs.length > 200) {
      t.logs.removeRange(0, t.logs.length - 200);
    }
  }

  Future<void> startTunnel(String id, {bool isRetry = false}) {
    final inFlight = _inFlightStarts[id];
    if (inFlight != null) {
      return inFlight;
    }
    final current = tunnelById(id);
    if (current == null ||
        current.status == TunnelStatus.running ||
        current.status == TunnelStatus.starting) {
      return Future<void>.value();
    }
    final future = _startTunnel(id, isRetry: isRetry);
    _inFlightStarts[id] = future;
    return future.whenComplete(() {
      if (identical(_inFlightStarts[id], future)) {
        _inFlightStarts.remove(id);
      }
    });
  }

  Future<void> _startTunnel(String id, {required bool isRetry}) async {
    final t = tunnelById(id);
    if (t == null) return;
    if (t.status == TunnelStatus.running ||
        t.status == TunnelStatus.starting) {
      return;
    }
    // 在任何 await 之前立即切换为 starting，防止双击或并发调用拉起重复子进程。
    t.status = TunnelStatus.starting;
    t.publicUrl = null;
    t.lastError = null;
    t.logs.clear();
    t.requestCount = 0;
    t.successCount = 0;
    t.errorCount = 0;
    t.metricsUrl = null;
    _lastSeenCounts.remove(t.id);
    _lastSeenSuccess.remove(t.id);
    _metricsLive.remove(t.id);
    if (!isRetry) {
      _manualStop.remove(id);
      _retryCount[id] = 0;
    }
    notifyListeners();

    if (!isRetry) {
      await portMonitor.killOrphanTunnels(
        port: t.targetPort,
        managedBinDir: _managedBinDir,
        excludePids: _activePids,
      );
      if (_manualStop.contains(id) || tunnelById(id) == null) {
        final current = tunnelById(id);
        if (current != null) {
          current.status = TunnelStatus.stopped;
          current.processPid = null;
        }
        notifyListeners();
        return;
      }
    }

    var resolvedToken = '';
    int? metricsPort;
    var processAttached = false;
    String? earlyReadyUrl;

    void signalReady(String url) {
      if (processAttached) {
        _markRunning(t, url);
      } else {
        earlyReadyUrl = url;
      }
    }

    try {
      resolvedToken = _resolveToken(t);
      if (t.provider == 'cloudflare' &&
          t.mode == 'custom' &&
          resolvedToken.isEmpty) {
        t.status = TunnelStatus.error;
        t.lastError = '专属隧道需要 Cloudflare Token，请先在系统设置中配置';
        notifyListeners();
        return;
      }
      final String exe;
      if (t.provider == 'cloudflare') {
        exe = await deps.resolveCloudflared();
      } else {
        exe = await deps.resolveNgrok();
      }
      if (_manualStop.contains(id) || tunnelById(id) == null) {
        final current = tunnelById(id);
        if (current != null) {
          current.status = TunnelStatus.stopped;
          current.processPid = null;
        }
        notifyListeners();
        return;
      }

      if (t.provider == 'cloudflare') {
        metricsPort = await TunnelEngine.allocateFreeMetricsPort(
          preferredStart: settings.metricsPort,
          reserved: _allocatedMetricsPorts.values.toSet(),
        );
        _allocatedMetricsPorts[id] = metricsPort;
        t.metricsUrl = 'http://127.0.0.1:$metricsPort/metrics';
      }

      final effective =
          t.copyWith(token: resolvedToken.isEmpty ? null : resolvedToken);

      final process = await engine.start(
        effective,
        cloudflaredPath: t.provider == 'cloudflare' ? exe : deps.cloudflaredPath,
        ngrokPath: t.provider == 'ngrok' ? exe : deps.ngrokPath,
        metricsPort: metricsPort,
        onLine: (line) {
          if (_manualStop.contains(id) || tunnelById(id) == null) return;
          _appendLog(t, line);
          final lower = line.toLowerCase();
          if (lower.contains('is already online') ||
              lower.contains('err_ngrok_334')) {
            t.status = TunnelStatus.error;
            t.lastError =
                '该域名端点已被占用在线 (ERR_NGROK_334)，已自动为您清理本地冲突进程，请再次点击【启动】重试。';
            _notify('域名被占用', '${t.name}: 正在清理冲突进程，请重试启动');
            unawaited(portMonitor.killOrphanTunnels(
              port: t.targetPort,
              managedBinDir: _managedBinDir,
              excludePids: _activePids,
            ));
          } else if (lower.contains('limited to 3 simultaneous') ||
              lower.contains('simultaneous ngrok agent sessions') ||
              lower.contains('agent sessions')) {
            t.status = TunnelStatus.error;
            t.lastError =
                'ngrok 在线会话数已超限 (免费版账号限制 3 个并发)，请先关闭其他正在运行的 ngrok 进程或在 ngrok 仪表盘 Agents 中断开旧会话。';
            _notify('ngrok 会话超限', '${t.name}: 免费版限制 3 个在线会话，请先关闭其他 ngrok');
          } else if (looksLikeAuthError(line)) {
            t.status = TunnelStatus.error;
            t.lastError = '认证失败，请检查 Token 配置';
            _notify('认证失败', '${t.name}: 请检查 Token 配置');
          }
          final domain = t.customDomain;
          if (t.mode == 'custom' && domain != null && domain.isNotEmpty) {
            final ready = t.provider == 'cloudflare'
                ? line.contains('Registered tunnel connection')
                : line.contains('Forwarding') && line.contains(domain);
            if (ready) {
              signalReady('https://$domain');
            }
          }
          notifyListeners();
        },
        onUrl: (url) {
          if (_manualStop.contains(id) || tunnelById(id) == null) return;
          signalReady(url);
        },
      );
      if (_manualStop.contains(id) || tunnelById(id) == null) {
        _allocatedMetricsPorts.remove(id);
        await engine.stop(process.pid);
        final current = tunnelById(id);
        if (current != null) {
          current.status = TunnelStatus.stopped;
          current.processPid = null;
        }
        notifyListeners();
        return;
      }
      _processes[id] = process;
      t.processPid = process.pid;
      processAttached = true;
      process.exitCode.then((code) => _onProcessExit(id, process.pid, code));
      if (earlyReadyUrl != null) {
        _markRunning(t, earlyReadyUrl!);
      }
      notifyListeners();
    } catch (e) {
      _allocatedMetricsPorts.remove(id);
      final message = resolvedToken.isEmpty
          ? '$e'
          : '$e'.replaceAll(resolvedToken, '****');
      t.status = TunnelStatus.error;
      t.lastError = message;
      notifyListeners();
      _notify('隧道启动失败', '${t.name}: $message');
    }
  }

  void _markRunning(TunnelModel t, String url) {
    if (_manualStop.contains(t.id) ||
        t.processPid == null ||
        t.status == TunnelStatus.error) {
      return;
    }
    if (t.status == TunnelStatus.running && t.publicUrl == url) return;
    t.status = TunnelStatus.running;
    t.publicUrl = url;
    _retryCount[t.id] = 0;
    eventsToday += 1;
    _notify('隧道已上线', '${t.name}\n$url');
    notifyListeners();
    unawaited(probeTunnelLatency(t));
    unawaited(pollTunnelMetrics(t));
  }

  /// 重连退避：2s/4s/8s（public 以便测试覆写为 Duration.zero）。
  Duration retryDelay(int attempt) => Duration(seconds: 1 << attempt);

  void _onProcessExit(String id, int pid, int code) {
    final t = tunnelById(id);
    if (t == null) {
      if (_processes[id]?.pid == pid) _processes.remove(id);
      _allocatedMetricsPorts.remove(id);
      return;
    }
    if (t.processPid != pid) return;
    _processes.remove(id);
    _allocatedMetricsPorts.remove(id);
    t.processPid = null;
    if (_manualStop.contains(id)) {
      t.status = TunnelStatus.stopped;
      notifyListeners();
      return;
    }
    final attempt = (_retryCount[id] ?? 0) + 1;
    _retryCount[id] = attempt;
    if (attempt > 3) {
      t.status = TunnelStatus.error;
      t.lastError = '进程异常退出 (exit $code)，重试 3 次失败';
      notifyListeners();
      _notify('隧道异常退出', '${t.name}: exit code $code');
      return;
    }
    t.status = TunnelStatus.reconnecting;
    notifyListeners();
    Timer(retryDelay(attempt), () {
      if (_manualStop.contains(id)) return;
      if (tunnelById(id)?.status == TunnelStatus.reconnecting) {
        startTunnel(id, isRetry: true);
      }
    });
  }

  Future<void> stopTunnel(String id) async {
    _manualStop.add(id);
    _retryCount[id] = 0;
    final t = tunnelById(id);
    final pid = t?.processPid;
    if (pid != null) {
      final stopped = await engine.stop(pid);
      if (!stopped) {
        if (t != null) {
          t.status = TunnelStatus.error;
          t.lastError = '无法终止隧道进程 (PID $pid)，请检查权限或手动结束';
        }
        notifyListeners();
        return;
      }
    }
    _processes.remove(id);
    _allocatedMetricsPorts.remove(id);
    if (t != null) {
      t.status = TunnelStatus.stopped;
      t.processPid = null;
      t.publicUrl = null;
      // 仅清理本软件受管目录内、且不属于其他活跃隧道的孤儿进程。
      await portMonitor.killOrphanTunnels(
        port: t.targetPort,
        managedBinDir: _managedBinDir,
        excludePids: _activePids,
      );
    }
    notifyListeners();
  }

  Future<void> killOccupant(String id) async {
    final status = portStatuses[id];
    if (status?.pid == null) return;
    final ok = await portMonitor.killProcessTree(status!.pid!);
    if (ok) {
      eventsToday += 1;
      _notify('端口已释放',
          '已终止 ${status.processName ?? '进程'} (PID ${status.pid})');
    }
    await _inspectOne(tunnelById(id)!);
  }

  Future<void> stopAll() async {
    final pending = _inFlightStarts.values
        .map((f) => f.catchError((_) {}))
        .toList();
    if (pending.isNotEmpty) {
      // Never let a slow dependency download block app exit indefinitely.
      await Future.wait(pending).timeout(
        const Duration(seconds: 5),
        onTimeout: () => const <void>[],
      );
    }
    for (final t in List.of(tunnels)) {
      await stopTunnel(t.id);
    }
    // 退出前兜底清理本软件受管目录内的残留孤儿进程，不误杀外部进程。
    await portMonitor.killOrphanTunnels(
      managedBinDir: _managedBinDir,
      excludePids: _activePids,
    );
  }

  Future<void> saveSettings() async {
    await _persist();
    _restartInspectTimer();
    notifyListeners();
  }

  /// 供 UI 层清空某条隧道日志（notifyListeners 是 @protected，外部不可直接调用）。
  void clearLogs(String id) {
    tunnelById(id)?.logs.clear();
    notifyListeners();
  }

  /// 供设置页重新检测/下载依赖。
  Future<void> recheckDependencies() => _prepareDependencies();

  String newId() => const Uuid().v4();

  @override
  void dispose() {
    _disposed = true;
    _inspectTimer?.cancel();
    _dockerTimer?.cancel();
    _usageSavedAt = null;
    unawaited(usage.saveTo(storage.usageHistoryFile));
    super.dispose();
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }
}
