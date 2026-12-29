import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../models/tunnel_model.dart';
import '../models/pending_tunnel_operation.dart';
import '../services/cloudflare_api_service.dart';
import '../services/cloudflare_recovery_service.dart';
import '../services/dependency_service.dart';
import '../services/docker_service.dart';
import '../services/parsers.dart';
import '../services/port_monitor_service.dart';
import '../services/storage_service.dart';
import '../services/request_executor.dart';
import '../services/safe_errors.dart';
import '../services/tunnel_engine.dart';
import '../services/update_service.dart';
import '../services/usage_history_service.dart';

abstract final class TunnelErrorCode {
  static const String cfQuick429 = 'CF_QUICK_429';
  static const String ngrok334 = 'ERR_NGROK_334';
  static const String ngrok108 = 'ERR_NGROK_108';
  static const String ngrokLocalOccupied = 'LOCAL_OCCUPIED';
  static const String auth = 'AUTH_ERROR';
  static const String param = 'PARAM_ERROR';
  static const String network = 'NETWORK_ERROR';
  static const String process = 'PROCESS_ERROR';
}

class CloudflareTunnelSwitchException implements Exception {
  final String message;

  const CloudflareTunnelSwitchException(this.message);

  @override
  String toString() => message;
}

class _QuickQueueEntry {
  final String id;
  final bool isRetry;
  final int generation;

  const _QuickQueueEntry({
    required this.id,
    required this.isRetry,
    required this.generation,
  });
}

class _ProvisionedAutoCfResult {
  final TunnelModel model;
  final String accountId;
  final String zoneId;
  final CloudflareTunnelSummary tunnelSummary;
  final PendingCloudCleanup creationIntent;

  const _ProvisionedAutoCfResult({
    required this.model,
    required this.accountId,
    required this.zoneId,
    required this.tunnelSummary,
    required this.creationIntent,
  });
}

class TunnelProvider extends ChangeNotifier {
  final StorageService storage;
  final DependencyService deps;
  final PortMonitorService portMonitor;
  final DockerService docker;
  final TunnelEngine engine;
  final UpdateService updateService;
  final CloudflareApiService Function(String apiToken) _cfApiFactory;
  final void Function(String title, String body) _notify;
  final DateTime Function() _now;
  final Duration Function(int streak, {int? retryAfterSeconds})?
  _quickCooldownDuration;
  final int Function(int maxMs) _jitterMs;
  final String Function()? _autoSubdomainLabelGenerator;
  final Duration _quickProvisioningTimeout;
  final Duration _quickRegistrationTimeout;
  Future<void> _configMutationChain = Future.value();
  Future<void> _localCommitChain = Future.value();
  static final _localCommitKey = Object();
  static final _cloudScopeKey = Object();
  static final _cloudClientsKey = Object();
  Map<String, dynamic>? _savedSettings;
  String? _cloudflareListAccountId;
  String? _cloudflareListToken;
  final RequestExecutor _monitorRequests;
  final RequestLimits monitorRequestLimits;
  final _monitorTasks = <(String, int?, String), RequestCancellation>{};
  final _monitorWaiters = <Completer<bool>>{};
  int _runningMonitors = 0;
  Future<void>? _inspection;
  final _portInspections = <String, Future<void>>{};
  final _activeConfigurations = <String, TunnelModel>{};
  final _configurationRunIds = <String, int>{};
  List<PendingTunnelOperation> pendingOperations = [];
  final _pendingOperationTimers = <String, Timer>{};
  final _pendingOperationRuns = <String, Future<void>>{};
  final _activeCredentialApis = <CloudflareApiService>{};
  final _cloudOperationClients = <Set<CloudflareApiService>>{};
  final Duration pendingOperationTimeout;
  final Duration cloudOperationTimeout;
  final Duration cloudSnapshotRetryDelay;

  static final Random _secureRandom = Random.secure();
  static const String _subdomainAlphabet =
      'abcdefghijklmnopqrstuvwxyz0123456789';

  List<TunnelModel> tunnels = [];
  AppSettings settings = AppSettings();
  String deviceId = '';
  List<DockerContainer> dockerContainers = [];
  UpdateCheckResult? updateResult;
  bool isCheckingUpdate = false;
  bool isDownloadingUpdate = false;
  double updateDownloadProgress = 0;
  int updateDownloadReceived = 0;
  int updateDownloadTotal = 0;
  String? downloadedUpdatePath;
  String? updateDownloadError;
  bool isApplyingUpdate = false;
  Future<void> Function()? beforeExitCleanup;
  Duration beforeExitCleanupTimeout = const Duration(seconds: 8);
  Duration applyStopTimeout = const Duration(seconds: 30);
  DateTime? lastUpdateCheckAt;
  int _updateCheckGeneration = 0;
  Future<UpdateCheckResult>? _inFlightUpdateCheck;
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
    if (_dataReadIncomplete) return;
    final now = DateTime.now();
    final last = _usageSavedAt;
    if (last != null && now.difference(last) < const Duration(seconds: 20)) {
      return;
    }
    _usageSavedAt = now;
    unawaited(
      usage.saveTo(storage.usageHistoryFile).catchError((Object error) {
        _usageSavedAt = null;
        _notify('请求统计保存失败', describeError(error));
      }),
    );
  }

  Future<void> flushUsageHistory() async {
    if (_dataReadIncomplete) {
      throw FileSystemException('启动数据尚未成功读取', storage.usageHistoryFile.path);
    }
    try {
      await usage.saveTo(storage.usageHistoryFile);
      _usageSavedAt = _now();
    } catch (error) {
      _usageSavedAt = null;
      _notify('请求统计保存失败', describeError(error));
      rethrow;
    }
  }

  bool cloudflaredReady = false;
  bool ngrokReady = false;

  /// 今日累计请求量取自持久化的历史统计，进程重启也不会归零。
  int get totalRequestsToday => usage.day(DateTime.now())?.total ?? 0;
  int get successRequestsToday => usage.day(DateTime.now())?.success ?? 0;
  int get errorRequestsToday =>
      (totalRequestsToday - successRequestsToday).clamp(0, totalRequestsToday);

  double get globalAvgLatencyMs {
    final active = tunnels.where(
      (t) => t.status == TunnelStatus.running && t.avgLatencyMs > 0,
    );
    if (active.isEmpty) return 0.0;
    final sum = active.fold<double>(0.0, (acc, t) => acc + t.avgLatencyMs);
    return sum / active.length;
  }

  List<CloudflareZone> cloudflareZones = [];
  List<CloudflareTunnelSummary> cloudflareTunnels = [];
  bool isSyncingCloudflare = false;
  int _cloudflareSyncGeneration = 0;
  bool hasSyncedCloudflareTunnels = false;
  bool isReconcilingCloudCleanups = false;

  /// 当前已选 Cloudflare 账号下的主域名列表（防止多账号 Token 产生跨账号路由）。
  List<CloudflareZone> get activeAccountCloudflareZones {
    final acc = settings.cloudflareAccountId.trim();
    if (acc.isEmpty) return List.unmodifiable(cloudflareZones);
    return cloudflareZones
        .where((z) => z.accountId.trim().isEmpty || z.accountId.trim() == acc)
        .toList(growable: false);
  }

  String get deviceShortId {
    final cleaned = deviceId
        .replaceAll(RegExp(r'[^a-zA-Z0-9]'), '')
        .toLowerCase();
    if (cleaned.isEmpty) return 'local';
    return cleaned.length <= 6 ? cleaned : cleaned.substring(0, 6);
  }

  String buildManagedTunnelName(String recordId) {
    final cleanedRecord = recordId
        .replaceAll(RegExp(r'[^a-zA-Z0-9]'), '')
        .toLowerCase();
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

  bool canEditCloudflareRoute(TunnelModel tunnel) {
    if (tunnel.provider != 'cloudflare' || tunnel.mode != 'custom') return true;
    if (!tunnel.hasDedicatedCloudflareTunnel) return false;
    final recordedAccount = _cloudflareRecordAccount(tunnel);
    return canManageCloudflareApi &&
        (recordedAccount.isEmpty ||
            recordedAccount == settings.cloudflareAccountId.trim());
  }

  bool isCloudflareTunnelMissing(TunnelModel t) {
    if (!hasCurrentCloudflareSnapshot ||
        !t.hasDedicatedCloudflareTunnel ||
        (_cloudflareRecordAccount(t).isNotEmpty &&
            _cloudflareRecordAccount(t) !=
                settings.cloudflareAccountId.trim())) {
      return false;
    }
    return !cloudflareTunnels.any((ct) => ct.id == t.cloudflareTunnelId);
  }

  bool get hasCurrentCloudflareSnapshot =>
      hasSyncedCloudflareTunnels &&
      !isSyncingCloudflare &&
      _cloudflareListAccountId == settings.cloudflareAccountId.trim() &&
      _cloudflareListToken == settings.cloudflareApiToken.trim();

  int activeTargetPort(TunnelModel tunnel) =>
      _activeConfigurations[tunnel.id]?.targetPort ?? tunnel.targetPort;

  bool hasPendingTunnelConfiguration(TunnelModel tunnel) {
    final active = _activeConfigurations[tunnel.id];
    if (active == null) return false;
    return active.targetPort != tunnel.targetPort ||
        active.provider != tunnel.provider ||
        active.mode != tunnel.mode ||
        active.customDomain != tunnel.customDomain ||
        active.token != _resolveToken(tunnel) ||
        active.cloudflareTunnelId != tunnel.cloudflareTunnelId;
  }

  void _releaseActiveConfiguration(String id, int? runId) {
    if (_configurationRunIds[id] != runId) return;
    _configurationRunIds.remove(id);
    _activeConfigurations.remove(id);
    _allocatedMetricsPorts.remove(id);
  }

  // 远程管理的 Ingress 在云端切换。保留启动快照的对象身份，让本次
  // 进程后续的注册回调、探测与地址复制都使用已经提交的路由。
  void _publishCloudflareRoute(TunnelModel tunnel) {
    final active = _activeConfigurations[tunnel.id];
    if (active != null) {
      if (_configurationRunIds[tunnel.id] != _activeRunId[tunnel.id] ||
          active.cloudflareTunnelId != tunnel.cloudflareTunnelId) {
        return;
      }
      active
        ..targetPort = tunnel.targetPort
        ..customDomain = tunnel.customDomain
        ..cloudflareAccountId = tunnel.cloudflareAccountId
        ..zoneId = tunnel.zoneId
        ..dnsRecordId = tunnel.dnsRecordId;
    }
    if (tunnel.status == TunnelStatus.running) {
      tunnel.publicUrl =
          'https://${normalizePublicEndpoint(tunnel.customDomain!)}';
    }
    if (portStatuses[tunnel.id]?.port != tunnel.targetPort) {
      portStatuses.remove(tunnel.id);
      tunnel
        ..lastProbeAt = null
        ..lastProbeOk = null
        ..lastLatencyMs = 0
        ..avgLatencyMs = 0;
    }
  }

  bool isQuickTunnelQueued(String id) =>
      _quickQueue.any((entry) => entry.id == id);

  CloudflareZone? findZoneForHostname(String hostname) {
    final normalized = hostname.trim().toLowerCase();
    if (normalized.isEmpty) return null;
    CloudflareZone? best;
    for (final z in activeAccountCloudflareZones) {
      final zoneName = z.name.trim().toLowerCase();
      if (normalized == zoneName || normalized.endsWith('.$zoneName')) {
        if (best == null || zoneName.length > best.name.length) {
          best = z;
        }
      }
    }
    return best;
  }

  void _validateZoneForCurrentAccount({
    required String zoneId,
    required String accountId,
    String? expectedZoneName,
    String? hostname,
  }) {
    final trimmedZoneId = zoneId.trim();
    final trimmedAccountId = accountId.trim();
    final matchedZone = cloudflareZones
        .where((z) => z.id == trimmedZoneId)
        .firstOrNull;
    if (matchedZone != null) {
      final zoneAccount = matchedZone.accountId.trim();
      if (zoneAccount.isNotEmpty &&
          trimmedAccountId.isNotEmpty &&
          zoneAccount != trimmedAccountId) {
        throw Exception(
          '所选主域名 ${matchedZone.name} 属于其他 Cloudflare 账号（$zoneAccount），与当前账号（$trimmedAccountId）不匹配，已拒绝创建跨账号路由。',
        );
      }
      if (expectedZoneName != null &&
          expectedZoneName.trim().isNotEmpty &&
          matchedZone.name.trim().toLowerCase() !=
              expectedZoneName.trim().toLowerCase()) {
        throw Exception(
          '所选主域名 ${expectedZoneName.trim()} 与 Zone ID ($trimmedZoneId) 不匹配。',
        );
      }
      if (hostname != null && hostname.trim().isNotEmpty) {
        final normHost = hostname.trim().toLowerCase();
        final normZone = matchedZone.name.trim().toLowerCase();
        if (normHost != normZone && !normHost.endsWith('.$normZone')) {
          throw Exception('域名 $normHost 不属于所选主域名 $normZone。');
        }
      }
    }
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
  final Map<String, Future<bool>> _inFlightStops = {};
  Future<void>? _initializationFuture;
  bool _dataReadIncomplete = false;
  Future<List<int>>? _inFlightStopAll;
  final Set<Future<void>> _inFlightMutations = {};
  int get pendingMutationCount => _inFlightMutations.length;
  final Set<String> _manualStop = {};
  final Map<String, int> _userActionVersions = {};
  final Set<String> _mutatingTunnelIds = {};
  final Map<String, int> _retryCount = {};
  final Map<String, int> _activeRunId = {};
  final Set<int> _timedOutRunIds = {};
  final Map<String, Timer> _retryTimers = {};
  final Map<String, Timer> _quickRegistrationTimers = {};
  int _runSeq = 0;
  int _stopAllGeneration = 0;
  bool _stoppingAll = false;
  List<int> lastStopAllFailedPids = const [];
  List<String> lastStopAllPendingStartIds = const [];

  // ngrok 本机出口占用预约表：key -> tunnelId
  // key 形如 'default:<tokenFingerprint>' 或 'custom:<normalizedDomain>'
  final Map<String, ({String tunnelId, int runId})> _ngrokReservations = {};
  // 每个运行中/启动中 ngrok 隧道在启动瞬间锁定的预约键快照，切换全局 Token 后不会误改旧进程归属
  final Map<String, String> _activeNgrokKeyByTunnel = {};

  // Cloudflare Quick Tunnel 串行申请队列与共享 429 冷却状态
  final List<_QuickQueueEntry> _quickQueue = [];
  String? _quickActiveProvisioningId;
  int? _quickActiveProvisioningRunId;
  Timer? _quickProvisioningTimer;
  DateTime? _quickCooldownUntil;
  int _quickCooldownGeneration = 0;
  int _quickRateLimitStreak = 0;
  bool _quickQueuePaused = false;
  Timer? _quickCooldownTimer;
  Timer? _quickCountdownTicker;

  Timer? _inspectTimer;
  Duration _inspectInterval = const Duration(seconds: 6);
  Duration get inspectInterval => _inspectInterval;
  Timer? _dockerTimer;
  bool _disposed = false;

  DateTime? get quickCooldownUntil => _quickCooldownUntil;
  int get quickRateLimitStreak => _quickRateLimitStreak;
  bool get quickQueuePaused => _quickQueuePaused;
  String? get quickActiveProvisioningId => _quickActiveProvisioningId;
  List<String> get quickQueuedIds =>
      List.unmodifiable(_quickQueue.map((e) => e.id));

  bool get isQuickCooldownActive {
    final until = _quickCooldownUntil;
    if (until == null) return false;
    return _now().isBefore(until);
  }

  int get quickCooldownRemainingSeconds {
    final until = _quickCooldownUntil;
    if (until == null) return 0;
    final diff = until.difference(_now());
    if (diff <= Duration.zero) return 0;
    return (diff.inMilliseconds / 1000.0).ceil();
  }

  /// 生成自动专属子域名的单级标签，格式 `et-<10位随机小写字母数字>`。
  String generateAutoSubdomainLabel() {
    if (_autoSubdomainLabelGenerator != null) {
      return _autoSubdomainLabelGenerator();
    }
    final buf = StringBuffer('et-');
    for (var i = 0; i < 10; i++) {
      buf.write(
        _subdomainAlphabet[_secureRandom.nextInt(_subdomainAlphabet.length)],
      );
    }
    return buf.toString();
  }

  /// 计算 ngrok 账号/Token 维度的本机占用键（使用稳定指纹避免在内存键里暴露明文 Token）。
  static String _ngrokTokenFingerprint(String token) {
    final trimmed = token.trim();
    if (trimmed.isEmpty) return 'anonymous';
    var hash = 0xcbf29ce484222325;
    for (final unit in trimmed.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x100000001b3) & 0x7fffffffffffffff;
    }
    return hash.toRadixString(16);
  }

  String _ngrokReservationKey(TunnelModel t, String resolvedToken) {
    if (t.mode == 'custom' &&
        t.customDomain != null &&
        t.customDomain!.trim().isNotEmpty) {
      return 'custom:${normalizePublicEndpoint(t.customDomain!)}';
    }
    return 'default:${_ngrokTokenFingerprint(resolvedToken)}';
  }

  /// 查找当前本机已占用同一 ngrok 出口的活跃记录（用于新建弹窗预提示和启动前预检）。
  TunnelModel? findLocalNgrokOccupant({
    required String mode,
    String? customDomain,
    String? token,
    String? excludeTunnelId,
  }) {
    final effectiveToken = (token != null && token.trim().isNotEmpty)
        ? token.trim()
        : settings.ngrokToken;
    final key =
        (mode == 'custom' &&
            customDomain != null &&
            customDomain.trim().isNotEmpty)
        ? 'custom:${normalizePublicEndpoint(customDomain)}'
        : 'default:${_ngrokTokenFingerprint(effectiveToken)}';

    final reservedId = _ngrokReservations[key]?.tunnelId;
    if (reservedId != null && reservedId != excludeTunnelId) {
      final holder = tunnelById(reservedId);
      if (holder != null) return holder;
    }

    for (final other in tunnels) {
      if (other.id == excludeTunnelId) continue;
      if (other.provider != 'ngrok') continue;
      final isActive =
          other.status == TunnelStatus.starting ||
          other.status == TunnelStatus.running ||
          other.processPid != null;
      if (!isActive) continue;
      final snapshotKey = _activeNgrokKeyByTunnel[other.id];
      if (snapshotKey != null) {
        if (snapshotKey == key) return other;
      } else if (other.mode == 'custom' ||
          (other.token != null && other.token!.trim().isNotEmpty)) {
        final otherKey = _ngrokReservationKey(other, _resolveToken(other));
        if (otherKey == key) return other;
      }
      if (mode == 'custom' &&
          customDomain != null &&
          customDomain.trim().isNotEmpty &&
          other.publicUrl != null &&
          normalizePublicEndpoint(other.publicUrl!) ==
              normalizePublicEndpoint(customDomain)) {
        return other;
      }
    }
    return null;
  }

  void _releaseNgrokReservation(String tunnelId, int? runId) {
    _ngrokReservations.removeWhere(
      (_, owner) => owner.tunnelId == tunnelId && owner.runId == runId,
    );
    if (!_ngrokReservations.values.any((owner) => owner.tunnelId == tunnelId)) {
      _activeNgrokKeyByTunnel.remove(tunnelId);
    }
  }

  Set<int> get _activePids => {
    for (final p in _processes.values) p.pid,
    for (final t in tunnels)
      if (t.processPid != null) t.processPid!,
  };

  String get _managedBinDir => deps.binDir.path;
  int get _applicationPid => pid;

  TunnelProvider({
    required this.storage,
    required this.deps,
    PortMonitorService? portMonitor,
    DockerService? docker,
    TunnelEngine? engine,
    UpdateService? updateService,
    CloudflareApiService Function(String apiToken)? cloudflareApiFactory,
    void Function(String title, String body)? notify,
    DateTime Function()? now,
    Duration Function(int streak, {int? retryAfterSeconds})?
    quickCooldownDuration,
    int Function(int maxMs)? jitterMs,
    String Function()? autoSubdomainLabelGenerator,
    Duration quickProvisioningTimeout = const Duration(seconds: 25),
    Duration quickRegistrationTimeout = const Duration(seconds: 30),
    this.pendingOperationTimeout = const Duration(seconds: 60),
    this.cloudOperationTimeout = const Duration(seconds: 90),
    this.cloudSnapshotRetryDelay = const Duration(seconds: 10),
    RequestExecutor? monitorRequests,
    this.monitorRequestLimits = RequestLimits.monitoring,
  }) : portMonitor =
           portMonitor ??
           PortMonitorService(timeout: monitorRequestLimits.total),
       docker = docker ?? DockerService(),
       engine = engine ?? TunnelEngine(),
       updateService = updateService ?? UpdateService(),
       _monitorRequests = monitorRequests ?? RequestExecutor(),
       _cfApiFactory = _managedCfApiFactory(
         cloudflareApiFactory ?? _defaultCfApiFactory,
       ),
       _notify = notify ?? _noop,
       _now = now ?? DateTime.now,
       // ignore: prefer_initializing_formals
       _quickCooldownDuration = quickCooldownDuration,
       _jitterMs = jitterMs ?? _defaultJitterMs,
       // ignore: prefer_initializing_formals
       _autoSubdomainLabelGenerator = autoSubdomainLabelGenerator,
       // ignore: prefer_initializing_formals
       _quickProvisioningTimeout = quickProvisioningTimeout,
       // ignore: prefer_initializing_formals
       _quickRegistrationTimeout = quickRegistrationTimeout;

  Future<T> _trackMutation<T>(Future<T> Function() action) {
    final future = action();
    final tracked = future.then<void>((_) {}, onError: (_) {});
    _inFlightMutations.add(tracked);
    tracked.whenComplete(() {
      _inFlightMutations.remove(tracked);
      notifyListeners();
    });
    return future;
  }

  Future<T> _trackConfigMutation<T>(Future<T> Function() action) {
    final generation = _cloudflareSyncGeneration;
    final token = settings.cloudflareApiToken;
    final account = settings.cloudflareAccountId;
    return _trackMutation(() {
      final operation = _configMutationChain.then((_) async {
        storage.checkRead();
        AppConfig.fromJson(
          AppConfig(
            tunnels: tunnels,
            settings: settings,
            pendingOperations: pendingOperations,
          ).toJson(),
          strict: true,
        );
        if (_dataReadIncomplete) {
          throw FileSystemException('数据读取尚未完成', storage.file.path);
        }
        var active = true;
        bool current() =>
            active &&
            !_disposed &&
            _cloudflareSyncGeneration == generation &&
            settings.cloudflareApiToken == token &&
            (account.isEmpty || settings.cloudflareAccountId == account);
        if (!current()) throw StateError('排队操作的账号已变化，请重新操作');
        final clients = <CloudflareApiService>{};
        _cloudOperationClients.add(clients);
        try {
          return await runZoned(
            action,
            zoneValues: {_cloudScopeKey: current, _cloudClientsKey: clients},
          ).timeout(
            cloudOperationTimeout,
            onTimeout: () {
              active = false;
              for (final client in clients) {
                client.close();
              }
              throw TimeoutException('云端操作超过总时限');
            },
          );
        } finally {
          active = false;
          for (final client in clients) {
            client.close();
          }
          _cloudOperationClients.remove(clients);
        }
      });
      _configMutationChain = operation.then<void>(
        (_) {},
        onError: (Object _) {},
      );
      return operation;
    });
  }

  void _ensureCloudScope() {
    final current = Zone.current[_cloudScopeKey] as bool Function()?;
    if (current?.call() == false) throw StateError('云端操作的账号或运行状态已变化');
  }

  static CloudflareApiService Function(String) _managedCfApiFactory(
    CloudflareApiService Function(String) factory,
  ) => (token) {
    final client = factory(token);
    (Zone.current[_cloudClientsKey] as Set<CloudflareApiService>?)?.add(client);
    return client;
  };

  Future<T> _trackLocalCommit<T>(Future<T> Function() action) {
    if (identical(Zone.current[_localCommitKey], this)) return action();
    return _trackMutation(() {
      final operation = _localCommitChain.then((_) {
        storage.checkRead();
        if (_dataReadIncomplete) {
          throw FileSystemException('启动数据尚未成功读取', storage.file.path);
        }
        return runZoned(action, zoneValues: {_localCommitKey: this});
      });
      _localCommitChain = operation.then<void>((_) {}, onError: (Object _) {});
      return operation;
    });
  }

  String describeError(Object error) => safeUserError(
    error,
    secrets: [
      settings.cloudflareApiToken,
      settings.cloudflareToken,
      settings.ngrokToken,
      ...tunnels.map((tunnel) => tunnel.token ?? ''),
      ...pendingOperations.map((operation) => operation.original.token ?? ''),
    ],
  );

  static CloudflareApiService _defaultCfApiFactory(String apiToken) =>
      CloudflareApiService(
        apiToken: apiToken,
        isCurrent: Zone.current[_cloudScopeKey] as bool Function()?,
      );

  static int _defaultJitterMs(int maxMs) =>
      maxMs <= 0 ? 0 : _secureRandom.nextInt(maxMs) + 1;

  static void _noop(String a, String b) {}

  static Future<TunnelProvider> bootstrap({
    void Function(String, String)? notify,
  }) async => TunnelProvider(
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

  // ── Cloudflare Quick Tunnel 共享冷却与串行队列 ──────────────────────────────

  void _restoreQuickCooldownState() {
    _cancelQuickCooldownTimers();
    _quickRateLimitStreak = settings.quickRateLimitStreak.clamp(0, 100);
    _quickQueuePaused = settings.quickQueuePaused;
    final iso = settings.quickCooldownUntilIso;
    if (iso != null && iso.trim().isNotEmpty) {
      final parsed = DateTime.tryParse(iso.trim());
      if (parsed != null && _now().isBefore(parsed)) {
        _quickCooldownUntil = parsed;
        _armQuickCooldownTimers();
        return;
      }
    }
    _quickCooldownUntil = null;
    if (settings.quickCooldownUntilIso != null) {
      settings.quickCooldownUntilIso = null;
    }
  }

  void _persistQuickCooldownState() {
    unawaited(
      _trackLocalCommit(
        () => updateSettings({
          'quickCooldownUntilIso': _quickCooldownUntil?.toIso8601String(),
          'quickRateLimitStreak': _quickRateLimitStreak,
          'quickQueuePaused': _quickQueuePaused,
        }),
      ).catchError((Object error) {
        _notify('Cloudflare 冷却状态保存失败', describeError(error));
      }),
    );
  }

  bool _canAutoStart(String id, int stopGeneration, int userActionVersion) =>
      !_stoppingAll &&
      _stopAllGeneration == stopGeneration &&
      (_userActionVersions[id] ?? 0) == userActionVersion;

  void _cancelQuickCooldownTimers() {
    _quickCooldownTimer?.cancel();
    _quickCooldownTimer = null;
    _quickCountdownTicker?.cancel();
    _quickCountdownTicker = null;
  }

  void _armQuickCooldownTimers() {
    _cancelQuickCooldownTimers();
    final until = _quickCooldownUntil;
    if (until == null || _disposed) return;
    final remaining = until.difference(_now());
    if (remaining <= Duration.zero) {
      _onQuickCooldownExpired();
      return;
    }
    _quickCooldownTimer = Timer(remaining, _onQuickCooldownExpired);
    _quickCountdownTicker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_disposed) {
        _cancelQuickCooldownTimers();
        return;
      }
      if (!isQuickCooldownActive) {
        _onQuickCooldownExpired();
      } else {
        notifyListeners();
      }
    });
  }

  void _onQuickCooldownExpired() {
    _cancelQuickCooldownTimers();
    if (_quickCooldownUntil != null) {
      _quickCooldownUntil = null;
      _persistQuickCooldownState();
    }
    for (final t in tunnels) {
      if (t.provider == 'cloudflare' && t.mode == 'quick') {
        if (t.nextRetryAt != null && !_now().isBefore(t.nextRetryAt!)) {
          t.nextRetryAt = null;
        }
      }
    }
    notifyListeners();
    if (!_quickQueuePaused) {
      _drainQuickQueue();
    }
  }

  Duration _computeQuickCooldownDuration(int streak, {int? retryAfterSeconds}) {
    if (_quickCooldownDuration != null) {
      return _quickCooldownDuration(
        streak,
        retryAfterSeconds: retryAfterSeconds,
      );
    }
    final baseSeconds = switch (streak) {
      <= 1 => 60,
      2 => 180,
      _ => 600,
    };
    final effectiveSeconds =
        (retryAfterSeconds != null && retryAfterSeconds > baseSeconds)
        ? retryAfterSeconds
        : baseSeconds;
    final jitter = _jitterMs(5000);
    return Duration(milliseconds: effectiveSeconds * 1000 + jitter);
  }

  void _enterQuickCooldown({int? retryAfterSeconds}) {
    _quickCooldownGeneration += 1;
    _quickRateLimitStreak += 1;
    final duration = _computeQuickCooldownDuration(
      _quickRateLimitStreak,
      retryAfterSeconds: retryAfterSeconds,
    );
    final candidateUntil = _now().add(duration);
    if (_quickCooldownUntil == null ||
        candidateUntil.isAfter(_quickCooldownUntil!)) {
      _quickCooldownUntil = candidateUntil;
    }
    if (_quickRateLimitStreak >= 3) {
      _quickQueuePaused = true;
    }
    _armQuickCooldownTimers();
    _persistQuickCooldownState();

    // 同步更新仍在排队中的 Quick 隧道状态（保留队列以便冷却结束或手动恢复时按序唤醒）
    if (_quickQueuePaused) {
      for (final entry in _quickQueue) {
        final qt = tunnelById(entry.id);
        if (qt == null) continue;
        qt.isQueued = false;
        qt.status = TunnelStatus.error;
        qt.publicUrl = null;
        qt.lastErrorCode = TunnelErrorCode.cfQuick429;
        qt.lastErrorStage = 'cooldown';
        qt.nextRetryAt = _quickCooldownUntil;
        qt.lastError = 'Cloudflare 临时隧道连续触发 429 限流，自动排队已暂停。请稍后手动恢复或一键改用专属子域名。';
      }
    } else {
      for (final entry in _quickQueue) {
        final qt = tunnelById(entry.id);
        if (qt == null) continue;
        qt.isQueued = true;
        qt.nextRetryAt = _quickCooldownUntil;
        qt.lastErrorCode = TunnelErrorCode.cfQuick429;
        qt.lastErrorStage = 'cooldown';
        qt.lastError = 'Cloudflare 临时隧道冷却中，将在冷却结束后自动排队申请';
      }
    }
    notifyListeners();
  }

  void _clearQuickCooldown({
    bool resetStreak = true,
    bool persist = true,
    int? expectedGeneration,
  }) {
    if (expectedGeneration != null &&
        expectedGeneration != _quickCooldownGeneration) {
      return;
    }
    final changed =
        _quickCooldownUntil != null ||
        _quickQueuePaused ||
        (resetStreak && _quickRateLimitStreak != 0);
    _cancelQuickCooldownTimers();
    _quickCooldownUntil = null;
    _quickQueuePaused = false;
    if (resetStreak) {
      _quickRateLimitStreak = 0;
    }
    if (changed && persist) {
      _persistQuickCooldownState();
    }
  }

  /// 用户手动恢复被 429 暂停的 Cloudflare Quick 自动申请队列。
  ///
  /// 严格遵守远端 Retry-After / 冷却截止时间：任何手动操作均不得提前清除活跃冷却或伪重置连续限流计数。
  /// [clearActiveCooldown] 参数保留签名兼容，活跃冷却期间将被忽略。
  void resumeQuickQueue({bool clearActiveCooldown = false}) {
    _quickQueuePaused = false;
    if (!isQuickCooldownActive) {
      if (_quickCooldownUntil != null) {
        _quickCooldownUntil = null;
        _cancelQuickCooldownTimers();
      }
    } else {
      for (final entry in _quickQueue) {
        final qt = tunnelById(entry.id);
        if (qt == null) continue;
        qt.isQueued = true;
        qt.nextRetryAt = _quickCooldownUntil;
        qt.lastErrorCode = TunnelErrorCode.cfQuick429;
        qt.lastErrorStage = 'cooldown';
        qt.lastError = 'Cloudflare 临时隧道冷却中，将在冷却结束后自动排队申请';
      }
    }
    _persistQuickCooldownState();
    notifyListeners();
    if (!isQuickCooldownActive && !_stoppingAll) {
      _drainQuickQueue();
    }
  }

  /// 用户手动请求重试某条 Quick 隧道：
  /// - 冷却中不得跳过冷却窗口，改为优先插入队首，等待冷却到期后自动按序拉起；
  /// - 冷却已结束且无其他申请占位时立即启动，连续 429 计数仅在真实上线后归零。
  Future<void> retryQuickTunnelNow(String id) async {
    final t = tunnelById(id);
    if (t == null || t.provider != 'cloudflare' || t.mode != 'quick') return;
    if (t.processPid != null || _mutatingTunnelIds.contains(id)) return;
    _userActionVersions[id] = (_userActionVersions[id] ?? 0) + 1;

    _manualStop.remove(id);
    if (_quickQueuePaused) {
      _quickQueuePaused = false;
      _persistQuickCooldownState();
    }

    if (isQuickCooldownActive) {
      _enqueueQuickTunnel(id, isRetry: false, front: true);
      t.isQueued = true;
      t.nextRetryAt = _quickCooldownUntil;
      t.lastErrorCode = TunnelErrorCode.cfQuick429;
      t.lastErrorStage = 'cooldown';
      t.lastError = 'Cloudflare 临时隧道冷却中，已优先加入队首，冷却结束后自动申请';
      notifyListeners();
      return;
    }

    if (_quickCooldownUntil != null) {
      _quickCooldownUntil = null;
      _cancelQuickCooldownTimers();
      _persistQuickCooldownState();
    }

    if (_quickActiveProvisioningId != null &&
        _quickActiveProvisioningId != id) {
      _enqueueQuickTunnel(id, isRetry: false, front: true);
      t.status = TunnelStatus.starting;
      t.isQueued = true;
      t.nextRetryAt = null;
      t.lastError = null;
      t.lastErrorCode = null;
      t.lastErrorStage = null;
      notifyListeners();
      return;
    }

    _removeFromQuickQueue(id);
    if (t.status == TunnelStatus.starting && t.processPid == null) {
      t.status = TunnelStatus.stopped;
    }
    notifyListeners();
    await _requestTunnelStart(id, isRetry: false);
  }

  void _enqueueQuickTunnel(
    String id, {
    bool isRetry = false,
    bool front = false,
  }) {
    final existingIdx = _quickQueue.indexWhere((e) => e.id == id);
    final entry = _QuickQueueEntry(
      id: id,
      isRetry: isRetry,
      generation: _quickCooldownGeneration,
    );
    if (existingIdx >= 0) {
      if (front) {
        _quickQueue.removeAt(existingIdx);
        _quickQueue.insert(0, entry);
      } else if (!isRetry && _quickQueue[existingIdx].isRetry) {
        _quickQueue[existingIdx] = entry;
      }
      return;
    }
    if (front) {
      _quickQueue.insert(0, entry);
    } else {
      _quickQueue.add(entry);
    }
  }

  void _removeFromQuickQueue(String id) {
    _quickQueue.removeWhere((e) => e.id == id);
    final t = tunnelById(id);
    if (t != null) {
      t.isQueued = false;
    }
  }

  void _startQuickProvisioningTimeout(String id, int runId) {
    _quickProvisioningTimer?.cancel();
    _quickProvisioningTimer = Timer(_quickProvisioningTimeout, () {
      if (_disposed) return;
      unawaited(_handleQuickProvisioningTimeout(id, runId));
    });
  }

  void _cancelQuickRegistrationTimer(String id) {
    _quickRegistrationTimers.remove(id)?.cancel();
  }

  void _startQuickRegistrationTimeout(String id, int runId) {
    _cancelQuickRegistrationTimer(id);
    _quickRegistrationTimers[id] = Timer(_quickRegistrationTimeout, () {
      _quickRegistrationTimers.remove(id);
      if (_disposed) return;
      unawaited(_handleQuickRegistrationTimeout(id, runId));
    });
  }

  Future<void> _handleQuickProvisioningTimeout(String id, int runId) async {
    if (_disposed) return;
    if (_quickActiveProvisioningId != id ||
        _quickActiveProvisioningRunId != runId) {
      return;
    }
    _timedOutRunIds.add(runId);
    _releaseQuickProvisioningSlot(id, runId, triggerDrain: false);
    _cancelQuickRegistrationTimer(id);

    final tBefore = tunnelById(id);
    if (tBefore != null && _activeRunId[id] == runId) {
      tBefore.status = TunnelStatus.error;
      tBefore.publicUrl = null;
      tBefore.isQueued = false;
      tBefore.nextRetryAt = null;
      tBefore.lastErrorCode = TunnelErrorCode.network;
      tBefore.lastErrorStage = 'provisioning';
      tBefore.lastError = 'Cloudflare 临时隧道申请超时，正在终止本次请求...';
    }

    final proc = _processes[id];
    final pid = proc?.pid ?? tBefore?.processPid;
    var stopOk = true;
    if (pid != null) {
      stopOk = await engine.stop(pid);
    }
    if (_disposed || _activeRunId[id] != runId) return;
    final t = tunnelById(id);
    if (stopOk) {
      _timedOutRunIds.remove(runId);
      if (_activeRunId[id] == runId) {
        _activeRunId[id] = ++_runSeq;
      }
      if (_processes[id]?.pid == pid) {
        _processes.remove(id);
      }
      _allocatedMetricsPorts.remove(id);
      _releaseActiveConfiguration(id, runId);
      _cancelMonitoring(id);
      if (t != null && (t.processPid == null || t.processPid == pid)) {
        t.processPid = null;
        t.status = TunnelStatus.error;
        t.publicUrl = null;
        t.isQueued = false;
        t.nextRetryAt = null;
        t.lastErrorCode = TunnelErrorCode.network;
        t.lastErrorStage = 'provisioning';
        t.lastError = 'Cloudflare 临时隧道申请超时，已终止本次请求。请稍后重试或改用专属子域名。';
      }
    } else if (t != null && _activeRunId[id] == runId) {
      // 终止失败时保留 _activeRunId[id] == runId 与 processPid，
      // 确保旧进程后续真正退出时 _onProcessExit 仍能回收 processPid 与句柄，不会永久卡死。
      t.status = TunnelStatus.error;
      t.publicUrl = null;
      t.isQueued = false;
      t.nextRetryAt = null;
      t.lastErrorCode = TunnelErrorCode.process;
      t.lastErrorStage = 'stop';
      t.lastError = '临时隧道申请超时且无法终止进程 (PID $pid)，请手动结束该进程';
    }
    notifyListeners();
    if (!_stoppingAll) {
      _drainQuickQueue();
    }
  }

  Future<void> _handleQuickRegistrationTimeout(String id, int runId) async {
    if (_disposed) return;
    if (_activeRunId[id] != runId) return;
    final tBefore = tunnelById(id);
    if (tBefore == null || tBefore.status != TunnelStatus.starting) return;

    _timedOutRunIds.add(runId);
    tBefore.status = TunnelStatus.error;
    tBefore.publicUrl = null;
    tBefore.isQueued = false;
    tBefore.nextRetryAt = null;
    tBefore.lastErrorCode = TunnelErrorCode.network;
    tBefore.lastErrorStage = 'registration';
    tBefore.lastError = 'Cloudflare 临时隧道获取地址后连接注册超时，正在终止本次启动...';

    final proc = _processes[id];
    final pid = proc?.pid ?? tBefore.processPid;
    var stopOk = true;
    if (pid != null) {
      stopOk = await engine.stop(pid);
    }
    if (_disposed || _activeRunId[id] != runId) return;
    final t = tunnelById(id);
    if (stopOk) {
      _timedOutRunIds.remove(runId);
      if (_activeRunId[id] == runId) {
        _activeRunId[id] = ++_runSeq;
      }
      if (_processes[id]?.pid == pid) {
        _processes.remove(id);
      }
      _allocatedMetricsPorts.remove(id);
      _releaseActiveConfiguration(id, runId);
      _cancelMonitoring(id);
      if (t != null && (t.processPid == null || t.processPid == pid)) {
        t.processPid = null;
        t.status = TunnelStatus.error;
        t.publicUrl = null;
        t.isQueued = false;
        t.nextRetryAt = null;
        t.lastErrorCode = TunnelErrorCode.network;
        t.lastErrorStage = 'registration';
        t.lastError = 'Cloudflare 临时隧道获取地址后连接注册超时，已终止本次启动。请重试或改用专属子域名。';
      }
    } else if (t != null && _activeRunId[id] == runId) {
      t.status = TunnelStatus.error;
      t.publicUrl = null;
      t.isQueued = false;
      t.nextRetryAt = null;
      t.lastErrorCode = TunnelErrorCode.process;
      t.lastErrorStage = 'stop';
      t.lastError = '临时隧道连接注册超时且无法终止进程 (PID $pid)，请手动结束该进程';
    }
    notifyListeners();
  }

  void _releaseQuickProvisioningSlot(
    String id,
    int? runId, {
    bool triggerDrain = true,
  }) {
    if (_quickActiveProvisioningId != id) return;
    if (runId != null &&
        _quickActiveProvisioningRunId != null &&
        _quickActiveProvisioningRunId != runId) {
      return;
    }
    _quickActiveProvisioningId = null;
    _quickActiveProvisioningRunId = null;
    _quickProvisioningTimer?.cancel();
    _quickProvisioningTimer = null;
    if (triggerDrain && !_disposed && !_stoppingAll) {
      _drainQuickQueue();
    }
  }

  void _drainQuickQueue() {
    if (_disposed ||
        _stoppingAll ||
        _quickQueuePaused ||
        isQuickCooldownActive ||
        _quickActiveProvisioningId != null) {
      return;
    }
    while (_quickQueue.isNotEmpty) {
      final entry = _quickQueue.removeAt(0);
      final next = tunnelById(entry.id);
      if (next == null ||
          next.provider != 'cloudflare' ||
          next.mode != 'quick' ||
          next.processPid != null ||
          _mutatingTunnelIds.contains(entry.id) ||
          _manualStop.contains(entry.id)) {
        continue;
      }
      final isPausedOrCooldownQueued =
          next.status == TunnelStatus.error &&
          next.lastErrorCode == TunnelErrorCode.cfQuick429 &&
          (next.lastErrorStage == 'cooldown' ||
              next.lastErrorStage == 'provisioning');
      if (!next.isQueued &&
          next.status != TunnelStatus.starting &&
          !isPausedOrCooldownQueued) {
        continue;
      }
      next.isQueued = false;
      next.nextRetryAt = null;
      next.status = TunnelStatus.stopped;
      unawaited(_requestTunnelStart(entry.id, isRetry: entry.isRetry));
      return;
    }
  }

  Future<void> init() {
    final future = _initialize();
    _initializationFuture = future;
    return future;
  }

  Future<void> _initialize() async {
    _dataReadIncomplete = true;
    final config = await storage.load();
    storage.checkRead();
    await usage.loadFrom(storage.usageHistoryFile);
    usage.checkRead();
    try {
      deviceId = await storage.loadOrCreateDeviceId();
    } on FileSystemException {
      deviceId = '';
      _notify('设备标识暂不可用', '请检查设备文件的读写权限，管理云端资源时会重试。');
    }
    settings = config.settings;
    pendingOperations = config.pendingOperations;
    _savedSettings =
        jsonDecode(jsonEncode(settings.toJson())) as Map<String, dynamic>;
    _restoreQuickCooldownState();
    for (final t in config.tunnels) {
      t.status = TunnelStatus.stopped;
      t.processPid = null;
      t.publicUrl = null;
      t.isQueued = false;
      t.nextRetryAt = null;
      t.occupiedByTunnelName = null;
      t.logs.clear();
      t.requestCount = 0;
      t.successCount = 0;
      t.errorCount = 0;
      t.avgLatencyMs = 0;
      t.lastLatencyMs = 0;
      t.lastActiveTime = null;
      t.lastProbeAt = null;
      t.lastProbeOk = null;
      t.metricsUrl = null;
    }
    tunnels = config.tunnels;
    _dataReadIncomplete = false;
    _restartInspectTimer();
    _dockerTimer = Timer.periodic(
      const Duration(seconds: 15),
      (_) => refreshDocker(),
    );
    unawaited(_prepareDependencies());
    unawaited(refreshDocker());
    await portMonitor.killOrphanTunnels(
      managedBinDir: _managedBinDir,
      excludePids: _activePids,
    );
    unawaited(_resumeCloudInitialization());
    // 初次巡检只更新界面，不能让慢命令阻塞 runApp 或隧道启动。
    unawaited(inspectAllPorts());
    notifyListeners();
  }

  /// 使用 Cloudflare API Token 同步账号信息 (托管域名列表、已有 Tunnel 列表)。
  ///
  /// 注意：同步不会自动覆盖全局或单条隧道已绑定的 Tunnel ID 与运行 Token，
  /// 避免多设备或手动模式配置被静默篡改。
  Future<bool> syncCloudflareAccount({String? token}) =>
      _syncCloudflareAccountImpl(token: token);

  Future<bool> _syncCloudflareAccountImpl({
    String? token,
    String? runtimeToken,
    bool serializeCommit = true,
  }) async {
    // 内部事务的域名刷新不取代用户已发起的凭据同步。
    final generation = serializeCommit
        ? ++_cloudflareSyncGeneration
        : _cloudflareSyncGeneration;
    bool isCurrent() => !_disposed && generation == _cloudflareSyncGeneration;
    final effectiveToken = (token ?? settings.cloudflareApiToken).trim();
    if (effectiveToken.isEmpty) {
      if (serializeCommit) {
        isSyncingCloudflare = false;
        notifyListeners();
      }
      return false;
    }
    if (serializeCommit) {
      isSyncingCloudflare = true;
      notifyListeners();
    }

    CloudflareApiService? api;
    try {
      api = _cfApiFactory(effectiveToken);
      _activeCredentialApis.add(api);
      final valid = await api.verifyToken();
      if (!isCurrent()) return false;
      if (!valid) {
        throw Exception('Cloudflare API Token 验证未通过或状态非 active');
      }

      final nextZones = await api.listZones();
      if (!isCurrent()) return false;
      final tokenChanged = effectiveToken != settings.cloudflareApiToken.trim();
      var nextAccountId = tokenChanged
          ? ''
          : settings.cloudflareAccountId.trim();
      var nextTunnels = tokenChanged
          ? <CloudflareTunnelSummary>[]
          : List<CloudflareTunnelSummary>.from(cloudflareTunnels);
      var nextHasSynced = !tokenChanged && hasSyncedCloudflareTunnels;

      if (nextZones.isNotEmpty) {
        final accountStillValid =
            nextAccountId.isNotEmpty &&
            nextZones.any((z) => z.accountId == nextAccountId);
        if (!accountStillValid) {
          nextAccountId = nextZones.first.accountId;
        }
      } else if (tokenChanged) {
        nextAccountId = '';
        nextTunnels = [];
        nextHasSynced = false;
      }

      if (nextAccountId.isNotEmpty) {
        nextTunnels = await api.listTunnels(nextAccountId);
        nextHasSynced = true;
      }
      if (!isCurrent()) return false;
      return await _commitCloudflareCredentials(
        generation: generation,
        authMode: 'api',
        runtimeToken: runtimeToken,
        apiToken: effectiveToken,
        accountId: nextAccountId,
        zones: nextZones,
        tunnelSummaries: nextTunnels,
        hasSynced: nextHasSynced,
        serializeCommit: serializeCommit,
      );
    } catch (_) {
      if (!isCurrent()) return false;
      rethrow;
    } finally {
      api?.close();
      _activeCredentialApis.remove(api);
      if (serializeCommit && isCurrent()) {
        isSyncingCloudflare = false;
        notifyListeners();
      }
    }
  }

  Future<bool> saveCloudflareCredentials({
    required String authMode,
    required String runtimeToken,
    required String apiToken,
  }) async {
    final nextMode = authMode == 'manual' ? 'manual' : 'api';
    final nextApiToken = apiToken.trim();
    final nextRuntimeToken = runtimeToken.trim();
    if (nextMode == 'api' &&
        nextApiToken.isNotEmpty &&
        (nextApiToken != settings.cloudflareApiToken.trim() ||
            !isCloudflareApiMode ||
            settings.cloudflareAccountId.trim().isEmpty ||
            !hasSyncedCloudflareTunnels)) {
      return _syncCloudflareAccountImpl(
        token: nextApiToken,
        runtimeToken: nextRuntimeToken,
      );
    }

    final generation = ++_cloudflareSyncGeneration;
    isSyncingCloudflare = false;
    notifyListeners();
    final clearAccount = nextMode == 'manual' || nextApiToken.isEmpty;
    final saved = await _commitCloudflareCredentials(
      generation: generation,
      authMode: nextMode,
      runtimeToken: nextRuntimeToken,
      apiToken: nextApiToken,
      accountId: clearAccount ? '' : null,
      zones: clearAccount ? [] : null,
      tunnelSummaries: clearAccount ? [] : null,
      hasSynced: clearAccount ? false : null,
      expectedCurrentApiToken: clearAccount ? null : nextApiToken,
    );
    if (!saved &&
        !_disposed &&
        generation == _cloudflareSyncGeneration &&
        !clearAccount) {
      return _syncCloudflareAccountImpl(
        token: nextApiToken,
        runtimeToken: nextRuntimeToken,
      );
    }
    return saved;
  }

  Future<bool> _commitCloudflareCredentials({
    required int generation,
    required String authMode,
    required String apiToken,
    String? runtimeToken,
    String? accountId,
    List<CloudflareZone>? zones,
    List<CloudflareTunnelSummary>? tunnelSummaries,
    bool? hasSynced,
    String? expectedCurrentApiToken,
    bool serializeCommit = true,
  }) {
    Future<bool> commit() async {
      if (_disposed || generation != _cloudflareSyncGeneration) return false;
      if (expectedCurrentApiToken != null &&
          (settings.cloudflareApiToken.trim() != expectedCurrentApiToken ||
              !isCloudflareApiMode ||
              settings.cloudflareAccountId.trim().isEmpty ||
              !hasSyncedCloudflareTunnels)) {
        return false;
      }
      final previousApiToken = settings.cloudflareApiToken;
      final previousRuntimeToken = settings.cloudflareToken;
      final previousMode = settings.cloudflareAuthMode;
      final previousAccountId = settings.cloudflareAccountId;
      final previousZones = cloudflareZones;
      final previousTunnels = cloudflareTunnels;
      final previousHasSynced = hasSyncedCloudflareTunnels;
      final previousListAccount = _cloudflareListAccountId;
      final previousListToken = _cloudflareListToken;

      settings.cloudflareApiToken = apiToken;
      settings.cloudflareToken = runtimeToken ?? previousRuntimeToken;
      settings.cloudflareAuthMode = authMode;
      settings.cloudflareAccountId = accountId ?? previousAccountId;
      cloudflareZones = zones ?? previousZones;
      cloudflareTunnels = tunnelSummaries ?? previousTunnels;
      hasSyncedCloudflareTunnels = hasSynced ?? previousHasSynced;
      if (tunnelSummaries != null && hasSynced == true) {
        _cloudflareListAccountId = settings.cloudflareAccountId.trim();
        _cloudflareListToken = apiToken.trim();
      } else if (!hasSyncedCloudflareTunnels ||
          previousApiToken != apiToken ||
          previousAccountId != settings.cloudflareAccountId) {
        _cloudflareListAccountId = null;
        _cloudflareListToken = null;
      }
      try {
        await _persist();
      } catch (_) {
        settings.cloudflareApiToken = previousApiToken;
        settings.cloudflareToken = previousRuntimeToken;
        settings.cloudflareAuthMode = previousMode;
        settings.cloudflareAccountId = previousAccountId;
        cloudflareZones = previousZones;
        cloudflareTunnels = previousTunnels;
        hasSyncedCloudflareTunnels = previousHasSynced;
        _cloudflareListAccountId = previousListAccount;
        _cloudflareListToken = previousListToken;
        notifyListeners();
        if (_disposed || generation != _cloudflareSyncGeneration) return false;
        rethrow;
      }
      notifyListeners();
      return !_disposed && generation == _cloudflareSyncGeneration;
    }

    return _trackLocalCommit(commit);
  }

  /// 为新穿透记录创建（或绑定已有）Cloudflare Tunnel、配置 Ingress 并写入 DNS CNAME。
  ///
  /// - [existingTunnelId] 为空时自动创建本条记录专属的独立 Tunnel（`managedByApp = true`）。
  /// - 已有的 DNS 冲突在创建前拦截，写入期间新出现的冲突只回滚本次创建的资源。
  /// - 若创建 Tunnel 后在 Ingress/DNS/落盘阶段失败，会自动回滚已创建的云端资源。
  Future<TunnelModel> createCloudflareCustomTunnel({
    String? id,
    required String name,
    required int targetPort,
    String? dockerContainerName,
    required String zoneId,
    required String hostname,
    String? existingTunnelId,
    CloudflareDnsConflictException? confirmedDns,
  }) => _trackConfigMutation(
    () => _createCloudflareCustomTunnelImpl(
      id: id,
      name: name,
      targetPort: targetPort,
      dockerContainerName: dockerContainerName,
      zoneId: zoneId,
      hostname: hostname,
      existingTunnelId: existingTunnelId,
      confirmedDns: confirmedDns,
    ),
  );

  Future<TunnelModel> _createCloudflareCustomTunnelImpl({
    String? id,
    required String name,
    required int targetPort,
    String? dockerContainerName,
    required String zoneId,
    required String hostname,
    String? existingTunnelId,
    CloudflareDnsConflictException? confirmedDns,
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
    _validateZoneForCurrentAccount(
      zoneId: zoneId,
      accountId: accountId,
      hostname: normalizedHost,
    );
    if (deviceId.isEmpty) {
      deviceId = await storage.loadOrCreateDeviceId();
    }

    final recordId = id ?? newId();
    final api = _cfApiFactory(token);
    String? createdTunnelId;
    String? createdDnsRecordId;
    var boundExistingRoute = false;
    var dnsWriteAttempted = false;
    Map<String, dynamic>? previousRouteConfiguration;
    Map<String, dynamic>? writtenRouteConfiguration;
    var previousDnsRecords = const <CloudflareDnsRecord>[];
    var addedTunnelSummary = false;
    TunnelModel? addedModel;
    PendingCloudCleanup? creationIntent;
    PendingCloudCleanup? routeIntent;

    try {
      previousDnsRecords = await api.prepareTunnelDns(
        accountId: accountId,
        zoneId: zoneId,
        hostname: normalizedHost,
        expectedTunnelId: useExisting ? trimmedExistingId : null,
        confirmed: confirmedDns,
      );

      late final String tunnelId;
      late final String tunnelName;
      late final String runToken;
      late final bool managed;

      if (!useExisting) {
        creationIntent = await _beginCloudflareCreation(
          recordId: recordId,
          accountId: accountId,
          zoneId: zoneId,
          hostname: normalizedHost,
          targetPort: targetPort,
          previousDnsRecords: previousDnsRecords,
        );
        final created = await _createWithIntent(api, creationIntent);
        createdTunnelId = created.id;
        await _attachCloudflareCreation(creationIntent, created.id);
        await _verifyNewCloudflareTunnel(api, accountId, created.id);
        tunnelId = created.id;
        tunnelName = created.name;
        runToken = created.token;
        managed = true;

        _ensureCloudScope();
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

        api.beforeTunnelRouteWrite = (previous, written) async {
          routeIntent = await _beginCloudflareRouteChange(
            recordId: recordId,
            accountId: accountId,
            tunnelId: tunnelId,
            zoneId: zoneId,
            hostname: normalizedHost,
            targetPort: targetPort,
            previousDnsRecords: previousDnsRecords,
            previousConfiguration: previous,
            writtenConfiguration: written,
          );
        };
        _ensureCloudScope();
        await api.bindTunnelRoute(
          accountId: accountId,
          tunnelId: tunnelId,
          hostname: normalizedHost,
          localPort: targetPort,
          replaceAll: false,
          rejectExistingHostname: true,
          onBeforeWrite: (previous, written) {
            previousRouteConfiguration = previous;
            writtenRouteConfiguration = written;
            boundExistingRoute = true;
          },
        );
        boundExistingRoute = true;
      }

      dnsWriteAttempted = true;
      _ensureCloudScope();
      final dnsId = await api.writeTunnelDns(
        zoneId: zoneId,
        hostname: normalizedHost,
        tunnelId: tunnelId,
        allowOverwrite: false,
        expectedRecords: previousDnsRecords,
      );
      createdDnsRecordId = dnsId;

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
        cloudflareAccountId: accountId,
        zoneId: zoneId,
        dnsRecordId: dnsId.isEmpty ? null : dnsId,
        managedByApp: managed,
        bindingMode: managed ? 'dedicated' : 'existing',
        ownerDeviceId: managed ? deviceId : null,
      );

      await _trackLocalCommit(() async {
        _ensureCloudScope();
        if (tunnelById(recordId) != null ||
            pendingOperations.any((op) => op.recordId == recordId)) {
          throw StateError('穿透记录 ID 已被使用');
        }
        final removedIntent = _takeCreationIntent(creationIntent);
        final removedRouteIntent = _takeCreationIntent(routeIntent);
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
          addedTunnelSummary = true;
        }
        try {
          await _persist();
        } catch (_) {
          tunnels.remove(model);
          if (removedIntent != null) {
            settings.pendingCloudCleanups.add(removedIntent);
          }
          if (removedRouteIntent != null) {
            settings.pendingCloudCleanups.add(removedRouteIntent);
          }
          addedModel = null;
          if (addedTunnelSummary) {
            cloudflareTunnels.removeWhere(
              (summary) => summary.id == createdTunnelId,
            );
            addedTunnelSummary = false;
          }
          rethrow;
        }
      });
      notifyListeners();
      unawaited(_inspectOne(model));
      return model;
    } catch (err) {
      if (addedModel != null) tunnels.remove(addedModel);
      final affectedTunnelId = createdTunnelId ?? trimmedExistingId;
      var dnsRestored = true;
      var routeRestored = !boundExistingRoute;
      if (dnsWriteAttempted &&
          err is! CloudflareDnsChangedException &&
          err is! CloudflareDnsConflictException &&
          affectedTunnelId != null) {
        dnsRestored = await _restoreCloudflareDns(
          api: api,
          accountId: accountId,
          tunnelId: affectedTunnelId,
          zoneId: zoneId,
          hostname: normalizedHost,
          writtenRecordId: createdDnsRecordId,
          previousRecords: previousDnsRecords,
          creationIntent: creationIntent,
          previousTunnelConfiguration: previousRouteConfiguration,
          writtenTunnelConfiguration: writtenRouteConfiguration,
          recoveryIntent: routeIntent,
          reason: '创建绑定失败，DNS 尚未确认恢复，已保留 Tunnel 和路由: ${describeError(err)}',
        );
      }

      if (createdTunnelId != null && creationIntent != null && dnsRestored) {
        if (addedTunnelSummary) {
          cloudflareTunnels.removeWhere(
            (tunnel) => tunnel.id == createdTunnelId,
          );
        }
        await _rollbackAutoCreatedResources(
          api: api,
          accountId: accountId,
          zoneId: zoneId,
          hostname: normalizedHost,
          tunnelId: createdTunnelId,
          dnsRecordId: null,
          targetPort: targetPort,
          reason: '创建绑定失败，DNS 已恢复: ${describeError(err)}',
          creationIntent: creationIntent,
        );
      } else if (useExisting &&
          boundExistingRoute &&
          dnsRestored &&
          previousRouteConfiguration != null &&
          writtenRouteConfiguration != null) {
        routeRestored = await _restoreCloudflareRoute(
          api: api,
          accountId: accountId,
          tunnelId: trimmedExistingId,
          zoneId: zoneId,
          hostname: normalizedHost,
          previousConfiguration: previousRouteConfiguration!,
          writtenConfiguration: writtenRouteConfiguration!,
          previousDnsRecords: previousDnsRecords,
          recoveryIntent: routeIntent,
          reason: '复用绑定失败，Ingress 尚未确认恢复: ${describeError(err)}',
        );
      }
      if (routeIntent != null && dnsRestored && routeRestored) {
        await _clearCreationIntent(routeIntent!);
      }
      notifyListeners();
      rethrow;
    } finally {
      api.close();
    }
  }

  Future<_ProvisionedAutoCfResult> _provisionAutoCloudflareCustomTunnel({
    String? id,
    required String name,
    required int targetPort,
    String? dockerContainerName,
    required String zoneId,
    required String zoneName,
    String? preferredLabel,
  }) async {
    final token = settings.cloudflareApiToken.trim();
    final accountId = settings.cloudflareAccountId.trim();
    final normalizedZone = zoneName.trim().toLowerCase();
    final trimmedZoneId = zoneId.trim();

    if (token.isEmpty || accountId.isEmpty) {
      throw Exception('缺少 Cloudflare API 凭据或 Account ID，请在系统设置中同步账户。');
    }
    if (trimmedZoneId.isEmpty || normalizedZone.isEmpty) {
      throw Exception('请先选择用于生成专属子域名的 Cloudflare 主域名。');
    }
    _validateZoneForCurrentAccount(
      zoneId: trimmedZoneId,
      accountId: accountId,
      expectedZoneName: normalizedZone,
    );
    if (deviceId.isEmpty) {
      deviceId = await storage.loadOrCreateDeviceId();
    }

    final recordId = id ?? newId();
    final api = _cfApiFactory(token);
    const maxCandidates = 3;
    final triedHosts = <String>{};

    try {
      for (var attempt = 0; attempt < maxCandidates; attempt++) {
        String label;
        if (attempt == 0 &&
            preferredLabel != null &&
            preferredLabel.trim().isNotEmpty) {
          label = preferredLabel.trim().toLowerCase();
        } else {
          label = generateAutoSubdomainLabel().trim().toLowerCase();
        }
        // 避免同次调用内重复抽取完全相同的候选名
        var dedupGuard = 0;
        while (triedHosts.contains('$label.$normalizedZone') &&
            dedupGuard < 5) {
          label = generateAutoSubdomainLabel().trim().toLowerCase();
          dedupGuard++;
        }
        final candidateHost = '$label.$normalizedZone';
        triedHosts.add(candidateHost);

        // 1. 预检查：若已有冲突 DNS 记录，直接换下一个候选名（绝不覆盖/删除已有记录）
        final preConflicts = await api.findDnsConflicts(
          zoneId: trimmedZoneId,
          hostname: candidateHost,
        );
        if (preConflicts.isNotEmpty) {
          if (attempt + 1 < maxCandidates) {
            continue;
          }
          throw CloudflareDnsConflictException(
            hostname: candidateHost,
            targetContent: '<自动专属 Tunnel>.cfargotunnel.com',
            conflictingRecords: preConflicts,
          );
        }

        // 2. 创建本次尝试专属的新 Tunnel（为候选次序附加区分，避免命名撞车）
        String? createdTunnelId;
        String? createdDnsRecordId;
        var dnsWriteAttempted = false;
        final creationIntent = await _beginCloudflareCreation(
          recordId: recordId,
          accountId: accountId,
          zoneId: trimmedZoneId,
          hostname: candidateHost,
          targetPort: targetPort,
        );

        try {
          final created = await _createWithIntent(api, creationIntent);
          createdTunnelId = created.id;
          await _attachCloudflareCreation(creationIntent, created.id);
          await _verifyNewCloudflareTunnel(api, accountId, created.id);

          _ensureCloudScope();
          await api.bindTunnelRoute(
            accountId: accountId,
            tunnelId: created.id,
            hostname: candidateHost,
            localPort: targetPort,
            replaceAll: true,
          );

          // 3. 严格只新建 DNS CNAME（allowOverwrite: false, createOnly: true）
          dnsWriteAttempted = true;
          _ensureCloudScope();
          final dnsId = await api.writeTunnelDns(
            zoneId: trimmedZoneId,
            hostname: candidateHost,
            tunnelId: created.id,
            allowOverwrite: false,
            createOnly: true,
          );
          createdDnsRecordId = dnsId;

          final model = TunnelModel(
            id: recordId,
            name: name,
            targetPort: targetPort,
            dockerContainerName: dockerContainerName,
            provider: 'cloudflare',
            mode: 'custom',
            customDomain: candidateHost,
            token: created.token,
            cloudflareTunnelId: created.id,
            cloudflareTunnelName: created.name,
            cloudflareAccountId: accountId,
            zoneId: trimmedZoneId,
            dnsRecordId: dnsId.isEmpty ? null : dnsId,
            managedByApp: true,
            bindingMode: 'dedicated',
            ownerDeviceId: deviceId,
            autoGeneratedDomain: true,
          );

          return _ProvisionedAutoCfResult(
            model: model,
            accountId: accountId,
            zoneId: trimmedZoneId,
            creationIntent: creationIntent,
            tunnelSummary: CloudflareTunnelSummary(
              id: created.id,
              name: created.name,
              status: 'inactive',
            ),
          );
        } on CloudflareDnsConflictException {
          // 明确并发 DNS 冲突：已有记录绝对不动，仅回滚本次新建的 Tunnel 并尝试下一个候选名
          if (createdTunnelId != null) {
            await _rollbackAutoCreatedResources(
              api: api,
              accountId: accountId,
              zoneId: trimmedZoneId,
              hostname: candidateHost,
              tunnelId: createdTunnelId,
              dnsRecordId: null,
              targetPort: targetPort,
              verifyUnknownDnsByHost: false,
              reason: '自动生成子域名并发冲突回滚',
              creationIntent: creationIntent,
            );
          }
          if (attempt + 1 < maxCandidates) {
            continue;
          }
          rethrow;
        } catch (err) {
          // 绝不盲目更换候选域名重试，仅安全回滚本次新建且归属匹配的云端资源。
          final definitiveReject =
              err is CloudflareApiException &&
              err.statusCode >= 400 &&
              err.statusCode < 500 &&
              err.statusCode != 408;
          if (createdTunnelId != null) {
            await _rollbackAutoCreatedResources(
              api: api,
              accountId: accountId,
              zoneId: trimmedZoneId,
              hostname: candidateHost,
              tunnelId: createdTunnelId,
              dnsRecordId: createdDnsRecordId,
              targetPort: targetPort,
              verifyUnknownDnsByHost:
                  dnsWriteAttempted &&
                  !definitiveReject &&
                  (createdDnsRecordId == null || createdDnsRecordId.isEmpty),
              reason: '自动生成专属域名异常回滚: ${describeError(err)}',
              creationIntent: creationIntent,
            );
          }
          rethrow;
        }
      }

      throw Exception('连续 $maxCandidates 次自动生成专属子域名均遇到 DNS 冲突，请稍后重试或改用手动指定域名。');
    } finally {
      api.close();
    }
  }

  /// 为新穿透记录自动生成单级专属子域名（`et-<10位随机>.<zone>`），创建独立 Cloudflare Tunnel、
  /// 配置 Ingress 并仅以「只新建、绝不覆盖」模式写入 DNS CNAME。
  ///
  /// - 仅在遇到明确的 DNS 冲突/重复时才更换候选子域名重试，最多尝试 3 个候选名；
  /// - 遇到权限（401/403）、限流（429）或超时等非冲突异常时立即停止重试，不反复生成新子域名；
  /// - 失败时仅回滚本次尝试新建且归属匹配的云端资源；若清理失败则写入 `pendingCloudCleanups` 记录待对账。
  Future<TunnelModel> createAutoCloudflareCustomTunnel({
    String? id,
    required String name,
    required int targetPort,
    String? dockerContainerName,
    required String zoneId,
    required String zoneName,
    String? preferredLabel,
  }) => _trackConfigMutation(
    () => _createAutoCloudflareCustomTunnelImpl(
      id: id,
      name: name,
      targetPort: targetPort,
      dockerContainerName: dockerContainerName,
      zoneId: zoneId,
      zoneName: zoneName,
      preferredLabel: preferredLabel,
    ),
  );

  Future<TunnelModel> _createAutoCloudflareCustomTunnelImpl({
    String? id,
    required String name,
    required int targetPort,
    String? dockerContainerName,
    required String zoneId,
    required String zoneName,
    String? preferredLabel,
  }) async {
    final provisioned = await _provisionAutoCloudflareCustomTunnel(
      id: id,
      name: name,
      targetPort: targetPort,
      dockerContainerName: dockerContainerName,
      zoneId: zoneId,
      zoneName: zoneName,
      preferredLabel: preferredLabel,
    );
    final model = provisioned.model;
    try {
      await _trackLocalCommit(() async {
        _ensureCloudScope();
        if (tunnelById(model.id) != null ||
            pendingOperations.any((op) => op.recordId == model.id)) {
          throw StateError('穿透记录 ID 已被使用');
        }
        final hadSummary = cloudflareTunnels.any(
          (ct) => ct.id == provisioned.tunnelSummary.id,
        );
        final removedIntent = _takeCreationIntent(provisioned.creationIntent);
        tunnels.add(model);
        if (!hadSummary) {
          cloudflareTunnels = [...cloudflareTunnels, provisioned.tunnelSummary];
        }
        try {
          await _persist();
        } catch (_) {
          tunnels.remove(model);
          if (removedIntent != null) {
            settings.pendingCloudCleanups.add(removedIntent);
          }
          if (!hadSummary) {
            cloudflareTunnels.removeWhere(
              (ct) => ct.id == provisioned.tunnelSummary.id,
            );
          }
          rethrow;
        }
      });
    } catch (err) {
      final api = _cfApiFactory(settings.cloudflareApiToken.trim());
      try {
        await _rollbackAutoCreatedResources(
          api: api,
          accountId: provisioned.accountId,
          zoneId: provisioned.zoneId,
          hostname: model.customDomain ?? '',
          tunnelId: model.cloudflareTunnelId!,
          dnsRecordId: model.dnsRecordId,
          targetPort: model.targetPort,
          verifyUnknownDnsByHost: model.dnsRecordId == null,
          reason: '自动生成专属域名本地写盘失败回滚: ${describeError(err)}',
          creationIntent: provisioned.creationIntent,
        );
      } finally {
        api.close();
      }
      rethrow;
    }
    notifyListeners();
    unawaited(_inspectOne(model));
    return model;
  }

  /// 即时回滚也要防止其他设备已接管正在创建的 Tunnel。
  /// 不确定时保留已落盘的创建依据，后续可再次核对。
  Future<bool> _canRestoreCreationDns(
    CloudflareApiService api,
    PendingCloudCleanup intent,
    String tunnelId,
  ) async {
    final current = settings.pendingCloudCleanups
        .where(
          (item) =>
              item.id == intent.id &&
              item.tunnelId == tunnelId &&
              item.expectedTunnelName == intent.expectedTunnelName,
        )
        .firstOrNull;
    if (current == null ||
        !_ownsCleanup(current) ||
        current.requiresManualReview ||
        _cleanupHasLocalReference(current)) {
      return false;
    }
    try {
      _ensureCloudScope();
      final blocked = await _cloudDeletionBlockReason(
        api: api,
        accountId: current.accountId!,
        tunnelId: tunnelId,
        ownerDeviceId: current.ownerDeviceId!,
        allowedHostname: current.hostname,
        expectedPort: current.targetPort,
        excludedRecordId: current.recordId,
        verifiedCleanup: current,
      );
      _ensureCloudScope();
      if (blocked != null) {
        await _markCleanupForReview(current, blocked);
        return false;
      }
      return _ownsCleanup(current) &&
          settings.pendingCloudCleanups.contains(current) &&
          !_cleanupHasLocalReference(current);
    } catch (_) {
      return false;
    }
  }

  Future<void> _rollbackAutoCreatedResources({
    required CloudflareApiService api,
    required String accountId,
    required String zoneId,
    required String hostname,
    required String tunnelId,
    required String? dnsRecordId,
    int? targetPort,
    bool verifyUnknownDnsByHost = false,
    required String reason,
    required PendingCloudCleanup creationIntent,
  }) async {
    Future<void> deferTunnelCleanup() => _recordPendingCleanup(
      resourceType: 'tunnel',
      accountId: accountId,
      tunnelId: tunnelId,
      targetPort: targetPort,
      zoneId: zoneId,
      hostname: hostname,
      reason: reason,
    );

    final knownRecord = dnsRecordId != null && dnsRecordId.isNotEmpty;
    if (knownRecord || verifyUnknownDnsByHost) {
      if (!await _canRestoreCreationDns(api, creationIntent, tunnelId)) return;
      var recordChanged = false;
      bool remaining;
      try {
        _ensureCloudScope();
        if (knownRecord) {
          recordChanged = !await api.deleteDnsRecordIfTargetsTunnel(
            zoneId: zoneId,
            recordId: dnsRecordId,
            expectedTunnelId: tunnelId,
            expectedHostname: hostname,
          );
        } else {
          await api.deleteDnsRecordsIfTargetsTunnelByHost(
            zoneId: zoneId,
            hostname: hostname,
            expectedTunnelId: tunnelId,
          );
        }
        // 旧 ID 不存在或已删除，都不能证明同名解析已消失。
        _ensureCloudScope();
        remaining = await api.hasTunnelDns(
          zoneId: zoneId,
          hostname: hostname,
          tunnelId: tunnelId,
        );
      } catch (_) {
        if (!knownRecord) {
          await _recordPendingCleanup(
            resourceType: 'dns',
            status: 'needs_verification',
            accountId: accountId,
            tunnelId: tunnelId,
            zoneId: zoneId,
            hostname: hostname,
            reason: reason,
          );
          await deferTunnelCleanup();
          return;
        }
        remaining = true;
      }
      if (remaining) {
        // 已知 ID 时不能在后续重试中退化为按域名删除，避免误删重建的记录。
        await _markCleanupForReview(
          creationIntent,
          recordChanged
              ? '原 DNS 记录已变化，请核对解析目标和记录 ID'
              : '无法确认 DNS 已清理，已保留 Tunnel 供核对',
        );
        return;
      }
    }

    try {
      _ensureCloudScope();
      final blocked = await _cloudDeletionBlockReason(
        api: api,
        accountId: accountId,
        tunnelId: tunnelId,
        ownerDeviceId: deviceId,
        allowedHostname: hostname,
        expectedPort: targetPort,
        excludedRecordId: creationIntent.recordId,
        verifiedCleanup: settings.pendingCloudCleanups
            .where(
              (item) =>
                  item.id == creationIntent.id &&
                  item.tunnelId == tunnelId &&
                  item.expectedTunnelName == creationIntent.expectedTunnelName,
            )
            .firstOrNull,
      );
      if (blocked != null) throw Exception(blocked);
      _ensureCloudScope();
      await api.deleteTunnel(
        accountId: accountId,
        tunnelId: tunnelId,
        cascade: true,
      );
      final removed = await api.confirmTunnelAbsent(
        accountId: accountId,
        tunnelId: tunnelId,
      );
      _ensureCloudScope();
      if (!removed) {
        throw StateError('回滚删除结果尚未确认');
      }
      await _clearCreationIntent(creationIntent);
    } catch (_) {
      await deferTunnelCleanup();
    }
  }

  Future<void> _recordPendingCleanup({
    required String resourceType,
    String status = 'cleanup_failed',
    required String accountId,
    String? tunnelId,
    String? zoneId,
    String? dnsRecordId,
    String? hostname,
    int? targetPort,
    List<CloudflareDnsRecord> previousDnsRecords = const [],
    Map<String, dynamic>? previousTunnelConfiguration,
    Map<String, dynamic>? writtenTunnelConfiguration,
    required String reason,
  }) async {
    if (deviceId.isEmpty) {
      try {
        deviceId = await storage.loadOrCreateDeviceId();
      } catch (_) {}
    }
    await _trackLocalCommit(() async {
      final existingIndex = resourceType == 'tunnel'
          ? settings.pendingCloudCleanups.indexWhere(
              (item) =>
                  item.expectedTunnelName != null &&
                  item.tunnelId == tunnelId &&
                  item.ownerDeviceId == deviceId &&
                  item.accountId == accountId,
            )
          : -1;
      final safeReason = safeUserError(
        reason,
        secrets: [
          settings.cloudflareApiToken,
          settings.cloudflareToken,
          settings.ngrokToken,
          ...tunnels.map((t) => t.token ?? ''),
        ],
      );
      if (existingIndex >= 0) {
        final prior = settings.pendingCloudCleanups[existingIndex];
        settings.pendingCloudCleanups[existingIndex] = prior.copyWith(
          status: prior.requiresManualReview ? prior.status : status,
          reason: safeReason,
        );
      } else {
        settings.pendingCloudCleanups.add(
          PendingCloudCleanup(
            id: newId(),
            resourceType: resourceType,
            status: status,
            accountId: accountId,
            tunnelId: tunnelId,
            zoneId: zoneId,
            dnsRecordId: dnsRecordId,
            hostname: hostname,
            targetPort: targetPort,
            ownerDeviceId: deviceId,
            reason: safeReason,
            createdAt: _now().toIso8601String(),
            previousDnsRecords: previousDnsRecords
                .map((record) => record.toJson())
                .toList(),
            previousTunnelConfiguration: previousTunnelConfiguration,
            writtenTunnelConfiguration: writtenTunnelConfiguration,
          ),
        );
      }
      try {
        await _persist();
      } catch (error) {
        _notify('待核对任务保存失败', describeError(error));
      }
      notifyListeners();
    });
  }

  Future<bool> _restoreCloudflareDns({
    required CloudflareApiService api,
    required String accountId,
    required String tunnelId,
    required String zoneId,
    required String hostname,
    String? writtenRecordId,
    required List<CloudflareDnsRecord> previousRecords,
    Map<String, dynamic>? previousTunnelConfiguration,
    Map<String, dynamic>? writtenTunnelConfiguration,
    PendingCloudCleanup? recoveryIntent,
    PendingCloudCleanup? creationIntent,
    required String reason,
  }) async {
    if (creationIntent != null &&
        !await _canRestoreCreationDns(api, creationIntent, tunnelId)) {
      return false;
    }
    var restored = false;
    try {
      _ensureCloudScope();
      // 编辑、复用和自动绑定都先确认本次写入的路由仍生效。
      // 即使 CNAME 目标没变化，另一台设备也可能已接管该路由。
      if (writtenTunnelConfiguration != null || recoveryIntent != null) {
        final current = await api.getTunnelConfiguration(
          accountId: accountId,
          tunnelId: tunnelId,
        );
        _ensureCloudScope();
        final written =
            recoveryIntent?.writtenTunnelConfiguration ??
            writtenTunnelConfiguration;
        if (current == null ||
            written == null ||
            (recoveryIntent != null && !_isCurrentCleanup(recoveryIntent)) ||
            !CloudflareApiService.matchesIngressSnapshot(current, written, {
              hostname,
              ?recoveryIntent?.previousHostname,
            })) {
          throw StateError('待回滚的域名路由已变化');
        }
      }
      restored = await api.restoreOverwrittenDnsRecords(
        zoneId: zoneId,
        hostname: hostname,
        expectedTunnelId: tunnelId,
        writtenRecordId: writtenRecordId,
        previousRecords: previousRecords,
      );
      // 改名时目标原本为空，现已由其他 CNAME 接管。保留对方的解析，
      // 仅恢复本次改动的 Ingress，避免原域名有 DNS 却无路由。
      if (!restored &&
          recoveryIntent?.previousHostname != null &&
          previousRecords.isEmpty &&
          writtenRecordId == null) {
        _ensureCloudScope();
        final records = await api.listDnsRecords(
          zoneId: zoneId,
          hostname: hostname,
        );
        _ensureCloudScope();
        if (records.length == 1) {
          final record = records.single;
          restored =
              record.name.trim().toLowerCase() == hostname &&
              record.type.toUpperCase() == 'CNAME' &&
              record.content.trim().isNotEmpty &&
              !record.pointsToTunnel(tunnelId);
        }
      }
    } catch (_) {}
    if (!restored) {
      if (recoveryIntent != null) {
        await _markCleanupForReview(recoveryIntent, reason);
      } else {
        await _recordPendingCleanup(
          resourceType: 'dns_restore',
          status: 'needs_manual_review',
          accountId: accountId,
          tunnelId: tunnelId,
          zoneId: zoneId,
          dnsRecordId: writtenRecordId,
          hostname: hostname,
          previousDnsRecords: previousRecords,
          previousTunnelConfiguration: previousTunnelConfiguration,
          writtenTunnelConfiguration: writtenTunnelConfiguration,
          reason: reason,
        );
      }
    }
    return restored;
  }

  Future<bool> _restoreCloudflareRoute({
    required CloudflareApiService api,
    required String accountId,
    required String tunnelId,
    required String zoneId,
    required String hostname,
    String? previousHostname,
    required Map<String, dynamic> previousConfiguration,
    required Map<String, dynamic> writtenConfiguration,
    required List<CloudflareDnsRecord> previousDnsRecords,
    PendingCloudCleanup? recoveryIntent,
    required String reason,
  }) async {
    var restored = false;
    try {
      _ensureCloudScope();
      restored = await api.restoreTunnelRouteChange(
        accountId: accountId,
        tunnelId: tunnelId,
        hostnames: {hostname, ?previousHostname},
        previousConfiguration: previousConfiguration,
        writtenConfiguration: writtenConfiguration,
      );
    } catch (_) {}
    if (!restored) {
      if (recoveryIntent != null) {
        await _markCleanupForReview(recoveryIntent, reason);
      } else {
        await _recordPendingCleanup(
          resourceType: 'dns_restore',
          status: 'needs_manual_review',
          accountId: accountId,
          tunnelId: tunnelId,
          zoneId: zoneId,
          hostname: hostname,
          previousDnsRecords: previousDnsRecords,
          previousTunnelConfiguration: previousConfiguration,
          writtenTunnelConfiguration: writtenConfiguration,
          reason: reason,
        );
      }
    }
    return restored;
  }

  /// 对账并清理此前异常回滚失败遗留的云端资源，返回本次成功清理的条目数。
  ///
  /// 强约束：
  /// 1. 仅自动清理归属当前选中 Cloudflare 账号且归属当前设备的记录；无法确认归属的记录保留人工核对。
  /// 2. 若本地有效配置已重新绑定该 Tunnel 或 DNS 记录，绝不误删。
  /// 3. 清理结束时按已清理 ID 差量移除，不整体覆盖队列，避免丢失清理期间并发新增的条目。
  bool _isBlockingReviewCleanup(PendingCloudCleanup item) {
    if (item.resourceType == 'dns_restore') return true;
    if (!item.requiresManualReview) return false;
    // 历史上因“配置未确认”误判进入人工核对的隧道待办不算真实人工核对阻塞，会重走完整校验。
    return !(item.resourceType == 'tunnel' &&
        _configUnconfirmedReviewReasons.contains(item.reason));
  }

  bool canAutoCleanPendingCleanup(PendingCloudCleanup item) =>
      _ownsCleanup(item) && !_isBlockingReviewCleanup(item);

  static const Set<String> _configUnconfirmedReviewReasons = {
    '远端 Tunnel 存在，但配置尚未确认',
    '远端 Ingress 配置尚未确认',
  };

  Future<int> reconcilePendingCloudCleanups() =>
      _trackConfigMutation(_reconcilePendingCloudCleanupsImpl);

  /// 预览与确认都重新读回云端。仅确认步骤移除已核对的本地待办。
  Future<void> verifyCloudRecovery(
    PendingCloudCleanup task, {
    bool confirm = false,
  }) => _trackConfigMutation(() async {
    if (!task.requiresRecovery) throw StateError('该任务无需人工确认');
    if (deviceId.isEmpty) deviceId = await storage.loadOrCreateDeviceId();
    final expected = jsonEncode(task.toJson());
    TunnelModel? findLocal() {
      if (task.resourceType == 'tunnel' && task.expectedTunnelName != null) {
        return tunnels
            .where(
              (record) =>
                  record.hasDedicatedCloudflareTunnel &&
                  record.effectiveBindingMode == 'existing' &&
                  ((task.tunnelId ?? '').isNotEmpty
                      ? record.cloudflareTunnelId == task.tunnelId
                      : record.cloudflareTunnelName ==
                            task.expectedTunnelName) &&
                  record.cloudflareAccountId == task.accountId,
            )
            .firstOrNull;
      }
      return task.recordId == null ? null : tunnelById(task.recordId!);
    }

    final local = findLocal();
    final revision = local?.revision;
    void checkCurrent() {
      _ensureCloudScope();
      if (!_ownsCleanup(task)) throw StateError('请使用创建此任务的账号和设备核对');
      final current = settings.pendingCloudCleanups
          .where((item) => item.id == task.id)
          .firstOrNull;
      if (current == null ||
          jsonEncode(current.toJson()) != expected ||
          !identical(findLocal(), local) ||
          revision != local?.revision) {
        throw StateError('待办或绑定已变化，请重新打开待办核对');
      }
    }

    checkCurrent();
    final api = _cfApiFactory(settings.cloudflareApiToken.trim());
    try {
      await CloudflareRecoveryService(api).verify(
        task,
        accountId: settings.cloudflareAccountId.trim(),
        local: local,
      );
      checkCurrent();
      if (confirm) {
        await _trackLocalCommit(() async {
          checkCurrent();
          await _clearCreationIntent(task);
          notifyListeners();
        });
      }
    } finally {
      api.close();
    }
  });

  Future<bool> _hasCloudflareHostnameRoute({
    required CloudflareApiService api,
    required String accountId,
    required String tunnelId,
    required String hostname,
  }) async {
    final configuration = await api.getTunnelConfiguration(
      accountId: accountId,
      tunnelId: tunnelId,
    );
    _ensureCloudScope();
    if (configuration == null) {
      return false;
    }
    final ingress = configuration['ingress'];
    if (ingress == null) return false;
    if (ingress is! List || ingress.any((rule) => rule is! Map)) {
      throw Exception('远端 Ingress 配置尚未确认，保留 DNS 供人工核对');
    }
    final normalizedHost = hostname.trim().toLowerCase();
    return ingress.any((rule) {
      final host = (rule['hostname'] as String? ?? '').trim().toLowerCase();
      if (host == normalizedHost) return true;
      if (host.isEmpty || host == '*') {
        return rule['service'] != 'http_status:404';
      }
      return host.startsWith('*.') &&
          normalizedHost.endsWith(host.substring(1));
    });
  }

  bool _cleanupHasLocalReference(PendingCloudCleanup item) =>
      pendingOperations.any(
        (operation) => operation.tunnelId == item.tunnelId,
      ) ||
      tunnels.any((record) {
        if (item.resourceType == 'tunnel') {
          return (item.tunnelId?.trim().isNotEmpty ?? false) &&
              record.cloudflareTunnelId?.trim() == item.tunnelId!.trim();
        }
        return ((item.dnsRecordId ?? '').isNotEmpty &&
                record.dnsRecordId == item.dnsRecordId) ||
            ((item.hostname ?? '').isNotEmpty &&
                (record.customDomain ?? '').trim().toLowerCase() ==
                    item.hostname!.trim().toLowerCase() &&
                ((record.zoneId ?? '').isEmpty ||
                    record.zoneId == item.zoneId)) ||
            (record.cloudflareTunnelId == item.tunnelId &&
                (record.customDomain ?? '').isEmpty);
      });

  // 保存无关设置会重建待办对象，回滚时按任务身份及完整内容核实。
  bool _isCurrentCleanup(PendingCloudCleanup task) {
    if (!_ownsCleanup(task)) return false;
    final current = settings.pendingCloudCleanups
        .where((item) => item.id == task.id)
        .firstOrNull;
    return current != null &&
        jsonEncode(current.toJson()) == jsonEncode(task.toJson());
  }

  bool _ownsCleanup(PendingCloudCleanup item) =>
      canManageCloudflareApi &&
      deviceId.trim().isNotEmpty &&
      item.ownerDeviceId?.trim() == deviceId.trim() &&
      item.accountId?.trim() == settings.cloudflareAccountId.trim();

  Future<void> _markCleanupForReview(PendingCloudCleanup item, String reason) =>
      _trackLocalCommit(() async {
        if (!_ownsCleanup(item)) return;
        final index = settings.pendingCloudCleanups.indexWhere(
          (current) => current.id == item.id && _ownsCleanup(current),
        );
        if (index < 0) return;
        final previous = settings.pendingCloudCleanups[index];
        settings.pendingCloudCleanups[index] = previous.copyWith(
          status: 'needs_manual_review',
          reason: reason,
        );
        try {
          await _persist();
        } catch (_) {
          settings.pendingCloudCleanups[index] = previous;
          rethrow;
        }
        notifyListeners();
      });

  /// 改名后的即时清理与重启后的重试必须用同一套归属校验。
  Future<bool> _cleanupPendingDns(
    CloudflareApiService api,
    PendingCloudCleanup item,
    List<CloudflareZone> zones,
  ) async {
    final zoneId = item.zoneId?.trim() ?? '';
    final tunnelId = item.tunnelId?.trim() ?? '';
    final accountId = item.accountId!.trim();
    final recordId = item.dnsRecordId?.trim() ?? '';
    var host = item.hostname?.trim().toLowerCase() ?? '';
    bool stillOwned() {
      _ensureCloudScope();
      return _ownsCleanup(item) &&
          settings.pendingCloudCleanups.contains(item) &&
          !_cleanupHasLocalReference(item) &&
          !settings.pendingCloudCleanups.any(
            (other) =>
                other.resourceType == 'tunnel' &&
                other.tunnelId == tunnelId &&
                !other.tunnelDeleted,
          );
    }

    if (tunnelId.isEmpty || !stillOwned()) return false;
    if (host.isEmpty &&
        recordId.isNotEmpty &&
        zones.any((z) => z.id == zoneId && z.accountId == accountId)) {
      final record = await api.getDnsRecord(zoneId: zoneId, recordId: recordId);
      host = record?.name.trim().toLowerCase() ?? '';
      if (record == null && stillOwned()) return true;
    }
    if (host.isEmpty ||
        zoneId.isEmpty ||
        CloudflareZone.forHostname(zones, accountId, host)?.id != zoneId) {
      await _markCleanupForReview(item, '旧域名所属 Zone 尚未确认');
      return false;
    }
    if (tunnels.any((t) => t.customDomain?.trim().toLowerCase() == host)) {
      return false;
    }
    if (await _hasCloudflareHostnameRoute(
      api: api,
      accountId: accountId,
      tunnelId: tunnelId,
      hostname: host,
    )) {
      // 通配路由保护仍在使用的记录，但不能让已经人工移除的 DNS 永久挂起。
      if (!stillOwned()) return false;
      if (recordId.isNotEmpty) {
        final record = await api.getDnsRecord(
          zoneId: zoneId,
          recordId: recordId,
        );
        if (!stillOwned() || record?.pointsToTunnel(tunnelId) == true) {
          return false;
        }
      }
      final inUse = await api.hasTunnelDns(
        zoneId: zoneId,
        hostname: host,
        tunnelId: tunnelId,
      );
      return stillOwned() && !inUse;
    }
    if (!stillOwned()) return false;
    if (recordId.isNotEmpty) {
      await api.deleteDnsRecordIfTargetsTunnel(
        zoneId: zoneId,
        recordId: recordId,
        expectedTunnelId: tunnelId,
        expectedHostname: host,
      );
    } else if (item.recordId == null) {
      // 仅创建请求丢失响应的回滚允许按目标清理。改名任务缺 ID 时不猜测。
      await api.deleteDnsRecordsIfTargetsTunnelByHost(
        zoneId: zoneId,
        hostname: host,
        expectedTunnelId: tunnelId,
      );
    }
    if (!stillOwned()) return false;
    final remaining = await api.hasTunnelDns(
      zoneId: zoneId,
      hostname: host,
      tunnelId: tunnelId,
    );
    if (!stillOwned()) return false;
    if (remaining) {
      await _markCleanupForReview(item, '域名仍然指向该 Tunnel，请核对 DNS 记录 ID');
      return false;
    }
    return true;
  }

  Future<int> _reconcilePendingCloudCleanupsImpl() async {
    if (isReconcilingCloudCleanups ||
        !canManageCloudflareApi ||
        settings.pendingCloudCleanups.isEmpty) {
      return 0;
    }
    if (deviceId.isEmpty) {
      deviceId = await storage.loadOrCreateDeviceId();
    }
    final currentAccountId = settings.cloudflareAccountId.trim();
    final currentDeviceId = deviceId.trim();
    if (currentAccountId.isEmpty || currentDeviceId.isEmpty) {
      return 0;
    }

    final snapshot =
        settings.pendingCloudCleanups
            .where((item) => _ownsCleanup(item) && !_isBlockingReviewCleanup(item))
            .toList()
          ..sort(
            (left, right) => (left.resourceType == 'tunnel' ? 0 : 1).compareTo(
              right.resourceType == 'tunnel' ? 0 : 1,
            ),
          );
    if (snapshot.isEmpty) return 0;
    final api = _cfApiFactory(settings.cloudflareApiToken.trim());
    isReconcilingCloudCleanups = true;
    notifyListeners();
    var cleaned = 0;
    final removedIds = <String>{};
    try {
      _ensureCloudScope();
      if (!await api.verifyToken()) return 0;
      final visibleTunnels = await api.listTunnels(currentAccountId);
      final visibleZones =
          snapshot.any(
            (item) =>
                item.resourceType == 'dns' || item.expectedTunnelName != null,
          )
          ? await api.listZones()
          : const <CloudflareZone>[];
      _ensureCloudScope();
      for (var item in snapshot) {
        try {
          _ensureCloudScope();
          if (!_ownsCleanup(item) ||
              !settings.pendingCloudCleanups.contains(item) ||
              _cleanupHasLocalReference(item)) {
            continue;
          }
          if ((item.tunnelId ?? '').isEmpty &&
              item.expectedTunnelName != null) {
            final matches = visibleTunnels
                .where((remote) => remote.name == item.expectedTunnelName)
                .toList();
            if (matches.length != 1) {
              await _markCleanupForReview(item, '创建结果无法唯一确认，请按记录中的名称人工核对');
              continue;
            }
            await _attachCloudflareCreation(item, matches.single.id);
            item = settings.pendingCloudCleanups.singleWhere(
              (entry) => entry.id == item.id,
            );
            _ensureCloudScope();
            if (!_ownsCleanup(item) || _cleanupHasLocalReference(item)) {
              continue;
            }
          }

          final itemAccountId = currentAccountId;
          final itemZoneId = item.zoneId?.trim() ?? '';
          if (itemZoneId.isNotEmpty) {
            final matchedZone = cloudflareZones
                .where((z) => z.id == itemZoneId)
                .firstOrNull;
            if (matchedZone != null &&
                matchedZone.accountId.trim().isNotEmpty &&
                matchedZone.accountId.trim() != currentAccountId) {
              continue;
            }
          }

          final itemDeviceId = currentDeviceId;
          // 实时校验是否已被本地有效配置重新绑定
          final itemTunnelId = item.tunnelId?.trim() ?? '';
          if (item.resourceType == 'tunnel' &&
              itemTunnelId.isNotEmpty &&
              tunnels.any(
                (t) => (t.cloudflareTunnelId ?? '').trim() == itemTunnelId,
              )) {
            continue;
          }

          if (item.resourceType == 'dns') {
            if (await _cleanupPendingDns(api, item, visibleZones)) {
              cleaned++;
              removedIds.add(item.id);
            }
          } else if (item.resourceType == 'tunnel') {
            if (itemTunnelId.isEmpty) {
              continue;
            }
            // 若该 Tunnel 仍存在未恢复的 dns_restore 记录，禁止级联删除以防造成黑洞
            final hasBlockingDnsRestore = settings.pendingCloudCleanups.any(
              (other) =>
                  other.id != item.id &&
                  !removedIds.contains(other.id) &&
                  other.resourceType == 'dns_restore' &&
                  (other.tunnelId ?? '').trim() == itemTunnelId,
            );
            if (hasBlockingDnsRestore) {
              continue;
            }
            final remote = visibleTunnels
                .where((t) => t.id == itemTunnelId)
                .firstOrNull;
            if (item.expectedTunnelName != null) {
              if (itemZoneId.isEmpty ||
                  (item.hostname ?? '').isEmpty ||
                  CloudflareZone.forHostname(
                        visibleZones,
                        currentAccountId,
                        item.hostname!,
                      )?.id !=
                      itemZoneId) {
                await _markCleanupForReview(item, '创建恢复所需的 Zone 与域名尚未确认');
                continue;
              }
              if (remote != null &&
                  (item.tunnelDeleted ||
                      remote.name != item.expectedTunnelName)) {
                await _markCleanupForReview(item, '远端 Tunnel 身份已变化，请人工核对');
                continue;
              }
              // 先确认 DNS 可以安全恢复，处理后再次核对再删除 Tunnel。
              final reason = await _cloudDeletionBlockReason(
                api: api,
                accountId: currentAccountId,
                tunnelId: itemTunnelId,
                ownerDeviceId: itemDeviceId,
                allowedHostname: item.hostname,
                expectedPort: item.targetPort,
                verifiedCleanup: item,
                excludedRecordId: item.recordId,
                expectAbsent: remote == null,
              );
              _ensureCloudScope();
              if (!_ownsCleanup(item) ||
                  !settings.pendingCloudCleanups.contains(item) ||
                  _cleanupHasLocalReference(item)) {
                continue;
              }
              if (reason != null) {
                await _markCleanupForReview(item, reason);
                continue;
              }
              final bool restored;
              if (item.previousDnsRecords.isEmpty) {
                await api.deleteDnsRecordsIfTargetsTunnelByHost(
                  zoneId: itemZoneId,
                  hostname: item.hostname!,
                  expectedTunnelId: itemTunnelId,
                );
                restored = !await api.hasTunnelDns(
                  zoneId: itemZoneId,
                  hostname: item.hostname!,
                  tunnelId: itemTunnelId,
                );
              } else {
                restored = await api.restoreOverwrittenDnsRecords(
                  zoneId: itemZoneId,
                  hostname: item.hostname!,
                  expectedTunnelId: itemTunnelId,
                  writtenRecordId: item.dnsRecordId,
                  previousRecords: item.previousDnsRecords
                      .map(CloudflareDnsRecord.fromJson)
                      .toList(),
                );
              }
              if (!restored) {
                await _markCleanupForReview(item, '创建期间 DNS 已有其他变更，请人工核对');
                continue;
              }
            }
            final blocked = await _cloudDeletionBlockReason(
              api: api,
              accountId: itemAccountId,
              tunnelId: itemTunnelId,
              ownerDeviceId: itemDeviceId,
              allowedHostname: item.hostname,
              expectedPort: item.targetPort,
              verifiedCleanup: item,
              expectAbsent: remote == null,
              excludedRecordId: item.expectedTunnelName == null
                  ? null
                  : item.recordId,
            );
            if (blocked != null) {
              await _markCleanupForReview(item, blocked);
              continue;
            }
            _ensureCloudScope();
            if (_cleanupHasLocalReference(item) ||
                !settings.pendingCloudCleanups.contains(item)) {
              continue;
            }
            if (remote != null) {
              if (item.tunnelDeleted) {
                await _markCleanupForReview(item, '已确认删除的 Tunnel 再次出现，请人工核对');
                continue;
              }
              _ensureCloudScope();
              await api.deleteTunnel(
                accountId: itemAccountId,
                tunnelId: itemTunnelId,
                cascade: true,
              );
              final absent = await api.confirmTunnelAbsent(
                accountId: itemAccountId,
                tunnelId: itemTunnelId,
              );
              _ensureCloudScope();
              if (!absent) {
                continue;
              }
            }
            await _trackLocalCommit(() async {
              _ensureCloudScope();
              final index = settings.pendingCloudCleanups.indexOf(item);
              if (index < 0) throw StateError('清理依据已变化');
              final previous = settings.pendingCloudCleanups[index];
              settings.pendingCloudCleanups[index] = previous.copyWith(
                tunnelDeleted: true,
              );
              try {
                await _persist();
              } catch (_) {
                settings.pendingCloudCleanups[index] = previous;
                rethrow;
              }
            });
            cleaned++;
            removedIds.add(item.id);
          }
        } catch (_) {
          // 单条失败时保留原记录，继续处理下一条
        }
      }
      if (removedIds.isNotEmpty) {
        await _trackLocalCommit(() async {
          _ensureCloudScope();
          final removedItems = settings.pendingCloudCleanups
              .where((item) => removedIds.contains(item.id))
              .toList();
          settings.pendingCloudCleanups.removeWhere(
            (item) => removedIds.contains(item.id),
          );
          try {
            await _persist();
          } catch (_) {
            settings.pendingCloudCleanups.addAll(
              removedItems.where(
                (item) => !settings.pendingCloudCleanups.any(
                  (current) => current.id == item.id,
                ),
              ),
            );
            rethrow;
          }
        });
      }
      return cleaned;
    } finally {
      api.close();
      isReconcilingCloudCleanups = false;
      notifyListeners();
    }
  }

  void _applyConfigFields(TunnelModel target, TunnelModel source) {
    target.revision = source.revision;
    target.name = source.name;
    target.targetPort = source.targetPort;
    target.dockerContainerName = source.dockerContainerName;
    target.provider = source.provider;
    target.mode = source.mode;
    target.customDomain = source.customDomain;
    target.token = source.token;
    target.cloudflareTunnelId = source.cloudflareTunnelId;
    target.cloudflareTunnelName = source.cloudflareTunnelName;
    target.cloudflareAccountId = source.cloudflareAccountId;
    target.zoneId = source.zoneId;
    target.dnsRecordId = source.dnsRecordId;
    target.managedByApp = source.managedByApp;
    target.bindingMode = source.bindingMode;
    target.ownerDeviceId = source.ownerDeviceId;
    target.autoGeneratedDomain = source.autoGeneratedDomain;
  }

  TunnelModel _mergeTunnelEdit(
    TunnelModel current,
    TunnelModel original,
    TunnelModel updated,
  ) {
    const editableFields = {
      'name': '显示名称',
      'targetPort': '目标端口',
      'dockerContainerName': 'Docker 关联',
      'provider': '穿透引擎',
      'mode': '域名模式',
      'customDomain': '自定义域名',
      'token': 'Tunnel Token',
      'bindingMode': '绑定模式',
    };
    final currentConfig = current.toJson();
    final originalConfig = original.toJson();
    final updatedConfig = updated.toJson();
    final mergedConfig = Map<String, dynamic>.from(currentConfig);
    for (final field in editableFields.entries) {
      final previousValue = originalConfig[field.key];
      final editedValue = updatedConfig[field.key];
      if (previousValue == editedValue) continue;
      final currentValue = currentConfig[field.key];
      if (currentValue != previousValue && currentValue != editedValue) {
        throw StateError('${field.value}已被其他操作修改，请重新打开编辑窗口');
      }
      if (current.hasDedicatedCloudflareTunnel &&
          const {
            'provider',
            'mode',
            'token',
            'bindingMode',
          }.contains(field.key) &&
          currentValue != editedValue) {
        throw StateError('该记录已绑定独立 Cloudflare Tunnel，请重新打开编辑窗口');
      }
      mergedConfig[field.key] = editedValue;
    }
    return TunnelModel.fromJson(mergedConfig);
  }

  void _validateCloudflareRouteEdit(
    TunnelModel current,
    TunnelModel updated, {
    required bool syncCloudflareRoute,
  }) {
    if (current.provider != 'cloudflare' ||
        current.mode != 'custom' ||
        (current.targetPort == updated.targetPort &&
            (current.customDomain ?? '').trim().toLowerCase() ==
                (updated.customDomain ?? '').trim().toLowerCase())) {
      return;
    }
    if (!current.hasDedicatedCloudflareTunnel) {
      throw StateError(
        '手动 Token 或旧版共享隧道的路由需在 Cloudflare 控制台配置，请先关联或迁移为独立 Tunnel 后再编辑端口和域名',
      );
    }
    if (_hasPendingCloudflareRecovery(
      recordId: current.id,
      accountId: _cloudflareRecordAccount(current),
      tunnelId: current.cloudflareTunnelId,
      hostname: current.customDomain,
    )) {
      throw StateError('该隧道有待核对的云端修改，请先核对恢复任务');
    }
    if (!canEditCloudflareRoute(current)) {
      throw StateError('修改已绑定的端口或域名需要 Cloudflare API 管理权限，请切换到资源所属账号并同步账户');
    }
    if ((updated.customDomain ?? '').trim().isEmpty) {
      throw StateError('已绑定 Cloudflare Tunnel 的自定义域名不能为空');
    }
    if (!syncCloudflareRoute) {
      throw StateError('已绑定 Cloudflare Tunnel 的端口或域名必须通过云端同步更新');
    }
  }

  bool _requiresProcessRestart(TunnelModel before, TunnelModel after) =>
      before.provider != after.provider ||
      before.mode != after.mode ||
      (before.token ?? '') != (after.token ?? '') ||
      ((after.provider == 'ngrok' || after.mode == 'quick') &&
          before.targetPort != after.targetPort) ||
      (after.provider == 'ngrok' && before.customDomain != after.customDomain);

  Future<void> _restartAfterConfigEdit(
    TunnelModel tunnel,
    TunnelModel previous, {
    required int stopGeneration,
    required int userActionVersion,
    bool restartRunning = true,
  }) async {
    final pendingStart = _inFlightStarts[tunnel.id];
    final needsRestart =
        _requiresProcessRestart(previous, tunnel) &&
        (pendingStart != null ||
            tunnel.status == TunnelStatus.starting ||
            (restartRunning && tunnel.status == TunnelStatus.running));
    if (!needsRestart ||
        _manualStop.contains(tunnel.id) ||
        !_canAutoStart(tunnel.id, stopGeneration, userActionVersion)) {
      return;
    }
    final stopped = await _stopTunnel(tunnel.id);
    if (pendingStart != null) {
      await pendingStart;
      if (identical(_inFlightStarts[tunnel.id], pendingStart)) {
        _inFlightStarts.remove(tunnel.id);
      }
      if (tunnel.processPid != null) return;
    } else if (!stopped) {
      return;
    }
    if (_canAutoStart(tunnel.id, stopGeneration, userActionVersion)) {
      await _requestTunnelStart(tunnel.id, isRetry: false);
    }
  }

  /// 更新单条穿透记录，并在绑定了 Cloudflare Tunnel 时同步更新 Ingress 与 DNS。
  Future<void> updateTunnelWithCloudSync(
    TunnelModel updated, {
    TunnelModel? original,
    String? zoneId,
    CloudflareDnsConflictException? confirmedDns,
  }) {
    final submitted = updated.copyWith();
    final originalSnapshot =
        original?.copyWith() ?? tunnelById(updated.id)?.copyWith();
    final stopGeneration = _stopAllGeneration;
    final userActionVersion = _userActionVersions[updated.id] ?? 0;
    return _trackConfigMutation(
      () => _updateTunnelWithCloudSyncImpl(
        submitted,
        original: originalSnapshot,
        zoneId: zoneId,
        confirmedDns: confirmedDns,
        stopGeneration: stopGeneration,
        userActionVersion: userActionVersion,
      ),
    );
  }

  Future<void> _updateTunnelWithCloudSyncImpl(
    TunnelModel updated, {
    TunnelModel? original,
    String? zoneId,
    CloudflareDnsConflictException? confirmedDns,
    required int stopGeneration,
    required int userActionVersion,
  }) async {
    final existing = tunnelById(updated.id);
    if (existing == null) return;
    final snapshot = existing.copyWith();
    updated = _mergeTunnelEdit(existing, original ?? snapshot, updated);
    _validateCloudflareRouteEdit(existing, updated, syncCloudflareRoute: true);
    final oldDomain = (existing.customDomain ?? '').trim().toLowerCase();
    final newDomain = (updated.customDomain ?? '').trim().toLowerCase();
    final domainChanged = oldDomain != newDomain;
    final portChanged = existing.targetPort != updated.targetPort;
    final shouldSync =
        updated.provider == 'cloudflare' &&
        updated.mode == 'custom' &&
        updated.hasDedicatedCloudflareTunnel &&
        canManageCloudflareApi &&
        newDomain.isNotEmpty &&
        (domainChanged || portChanged);

    var next = updated;
    var accountId = settings.cloudflareAccountId.trim();
    var targetZoneId = '';
    String? writtenDnsId;
    var dnsWriteAttempted = false;
    var previousDnsRecords = const <CloudflareDnsRecord>[];
    Map<String, dynamic>? previousRouteConfiguration;
    Map<String, dynamic>? writtenRouteConfiguration;
    CloudflareApiService? api;
    PendingCloudCleanup? routeIntent;
    PendingCloudCleanup? oldDnsCleanupIntent;

    try {
      if (shouldSync) {
        if (domainChanged && zoneId == null && cloudflareZones.isEmpty) {
          await _syncCloudflareAccountImpl(serializeCommit: false);
        }
        targetZoneId = domainChanged
            ? (zoneId ?? findZoneForHostname(newDomain)?.id ?? '').trim()
            : (snapshot.zoneId ?? '').trim();
        accountId = settings.cloudflareAccountId.trim();
        final recordedAccount = _cloudflareRecordAccount(existing);
        if (recordedAccount.isNotEmpty && recordedAccount != accountId) {
          throw Exception('该 Tunnel 属于其他 Cloudflare 账号，请切换到资源所属账号');
        }
        if (domainChanged && targetZoneId.isEmpty) {
          throw Exception('未找到与域名 $newDomain 匹配的 Cloudflare 主域名');
        }
        if (domainChanged) {
          _validateZoneForCurrentAccount(
            zoneId: targetZoneId,
            accountId: accountId,
            hostname: newDomain,
          );
        }
        api = _cfApiFactory(settings.cloudflareApiToken.trim());
        if (domainChanged) {
          previousDnsRecords = await api.prepareTunnelDns(
            accountId: accountId,
            zoneId: targetZoneId,
            hostname: newDomain,
            expectedTunnelId: updated.cloudflareTunnelId,
            confirmed: confirmedDns,
          );
        }

        api.beforeTunnelRouteWrite = (previous, written) async {
          routeIntent = await _beginCloudflareRouteChange(
            recordId: existing.id,
            accountId: accountId,
            tunnelId: updated.cloudflareTunnelId!,
            zoneId: targetZoneId,
            hostname: newDomain,
            previousHostname: domainChanged ? oldDomain : null,
            dnsWritePlanned: domainChanged,
            targetPort: updated.targetPort,
            previousDnsRecords: previousDnsRecords,
            previousConfiguration: previous,
            writtenConfiguration: written,
          );
        };
        _ensureCloudScope();
        await api.bindTunnelRoute(
          accountId: accountId,
          tunnelId: updated.cloudflareTunnelId!,
          hostname: newDomain,
          localPort: updated.targetPort,
          expectedLocalPort: snapshot.targetPort,
          replaceAll: false,
          previousHostname: domainChanged ? oldDomain : null,
          rejectExistingHostname: domainChanged,
          onBeforeWrite: (previous, written) {
            previousRouteConfiguration = previous;
            writtenRouteConfiguration = written;
          },
        );
        if (domainChanged) {
          dnsWriteAttempted = true;
          _ensureCloudScope();
          writtenDnsId = await api.writeTunnelDns(
            zoneId: targetZoneId,
            hostname: newDomain,
            tunnelId: updated.cloudflareTunnelId!,
            allowOverwrite: false,
            expectedRecords: previousDnsRecords,
          );
          next = next.copyWith(customDomain: newDomain);
        }
      }

      await _trackLocalCommit(() async {
        _ensureCloudScope();
        if (!identical(tunnelById(existing.id), existing) ||
            existing.cloudflareTunnelId != snapshot.cloudflareTunnelId ||
            existing.cloudflareAccountId != snapshot.cloudflareAccountId) {
          throw StateError('穿透记录已变化，请重新核对云端路由');
        }
        var merged = _mergeTunnelEdit(
          existing,
          snapshot,
          next,
        ).copyWith(revision: existing.revision + 1);
        // 只接受本次 API 写入确认的身份，不能从编辑表单合并这些字段。
        if (shouldSync) {
          merged = merged.copyWith(
            cloudflareAccountId: accountId,
            zoneId: domainChanged ? targetZoneId : null,
            dnsRecordId: writtenDnsId,
            clearDnsRecordId: domainChanged && (writtenDnsId ?? '').isEmpty,
          );
        }
        final previousLocal = existing.copyWith();
        final removedIntent = _takeCreationIntent(routeIntent);
        if (shouldSync &&
            domainChanged &&
            snapshot.managedByApp &&
            oldDomain.isNotEmpty) {
          oldDnsCleanupIntent = PendingCloudCleanup(
            id: newId(),
            resourceType: 'dns',
            status: 'needs_verification',
            recordId: existing.id,
            accountId: accountId,
            tunnelId: snapshot.cloudflareTunnelId,
            zoneId: snapshot.zoneId,
            dnsRecordId: snapshot.dnsRecordId,
            hostname: oldDomain,
            ownerDeviceId: deviceId,
            reason: '新域名已保存，旧 DNS 清理尚未确认',
            createdAt: _now().toIso8601String(),
          );
          settings.pendingCloudCleanups.add(oldDnsCleanupIntent!);
        }
        _applyConfigFields(existing, merged);
        try {
          await _persist();
        } catch (_) {
          _applyConfigFields(existing, previousLocal);
          settings.pendingCloudCleanups.remove(oldDnsCleanupIntent);
          oldDnsCleanupIntent = null;
          if (removedIntent != null) {
            settings.pendingCloudCleanups.add(removedIntent);
          }
          rethrow;
        }
        if (shouldSync) {
          _publishCloudflareRoute(existing);
          notifyListeners();
        }
      });
    } catch (error) {
      if (api != null) {
        var dnsRestored = true;
        var routeRestored = previousRouteConfiguration == null;
        if (dnsWriteAttempted &&
            error is! CloudflareDnsChangedException &&
            error is! CloudflareDnsConflictException) {
          dnsRestored = await _restoreCloudflareDns(
            api: api,
            accountId: accountId,
            tunnelId: updated.cloudflareTunnelId!,
            zoneId: targetZoneId,
            hostname: newDomain,
            writtenRecordId: writtenDnsId,
            previousRecords: previousDnsRecords,
            previousTunnelConfiguration: previousRouteConfiguration,
            writtenTunnelConfiguration: writtenRouteConfiguration,
            recoveryIntent: routeIntent,
            reason: '编辑绑定失败，DNS 尚未确认恢复，已保留路由: ${describeError(error)}',
          );
        }
        if (dnsRestored &&
            previousRouteConfiguration != null &&
            writtenRouteConfiguration != null) {
          routeRestored = await _restoreCloudflareRoute(
            api: api,
            accountId: accountId,
            tunnelId: updated.cloudflareTunnelId!,
            zoneId: targetZoneId,
            hostname: newDomain,
            previousHostname: domainChanged ? oldDomain : null,
            previousConfiguration: previousRouteConfiguration!,
            writtenConfiguration: writtenRouteConfiguration!,
            previousDnsRecords: previousDnsRecords,
            recoveryIntent: routeIntent,
            reason: '编辑绑定失败，Ingress 尚未确认恢复: ${describeError(error)}',
          );
        }
        if (routeIntent != null && dnsRestored && routeRestored) {
          await _clearCreationIntent(routeIntent!);
        }
      }
      notifyListeners();
      rethrow;
    } finally {
      api?.close();
    }

    if (oldDnsCleanupIntent != null) {
      final cleanupApi = _cfApiFactory(settings.cloudflareApiToken.trim());
      try {
        final zones = await cleanupApi.listZones();
        if (await _cleanupPendingDns(cleanupApi, oldDnsCleanupIntent!, zones)) {
          await _clearCreationIntent(oldDnsCleanupIntent!);
        }
      } catch (error) {
        _notify('旧 DNS 清理待核对', describeError(error));
      } finally {
        cleanupApi.close();
      }
    }

    notifyListeners();
    unawaited(_inspectOne(existing));
    await _restartAfterConfigEdit(
      existing,
      snapshot,
      stopGeneration: stopGeneration,
      userActionVersion: userActionVersion,
    );
  }

  /// 将旧版共享 Tunnel 穿透记录迁移为专属独立 Cloudflare Tunnel。
  Future<void> migrateLegacyCloudflareTunnel(
    String id, {
    String? zoneId,
    CloudflareDnsConflictException? confirmedDns,
  }) {
    final stopGeneration = _stopAllGeneration;
    final userActionVersion = _userActionVersions[id] ?? 0;
    return _trackConfigMutation(
      () => _migrateLegacyCloudflareTunnelImpl(
        id,
        zoneId: zoneId,
        confirmedDns: confirmedDns,
        stopGeneration: stopGeneration,
        userActionVersion: userActionVersion,
      ),
    );
  }

  Future<void> _migrateLegacyCloudflareTunnelImpl(
    String id, {
    String? zoneId,
    CloudflareDnsConflictException? confirmedDns,
    required int stopGeneration,
    required int userActionVersion,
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
      await _syncCloudflareAccountImpl(serializeCommit: false);
      targetZoneId =
          (zoneId ?? t.zoneId ?? findZoneForHostname(hostname)?.id ?? '')
              .trim();
    }
    if (targetZoneId.isEmpty) {
      throw Exception('未找到与域名 $hostname 匹配的 Cloudflare 主域名，请先同步账户');
    }
    final accountId = settings.cloudflareAccountId.trim();
    _validateZoneForCurrentAccount(
      zoneId: targetZoneId,
      accountId: accountId,
      hostname: hostname,
    );
    if (deviceId.isEmpty) {
      deviceId = await storage.loadOrCreateDeviceId();
    }

    final api = _cfApiFactory(settings.cloudflareApiToken.trim());
    String? createdTunnelId;
    String? createdDnsRecordId;
    var dnsWriteAttempted = false;
    var previousDnsRecords = const <CloudflareDnsRecord>[];
    final snapshot = t.copyWith();
    var addedSummary = false;
    var configurationCommitted = false;
    PendingCloudCleanup? creationIntent;

    try {
      previousDnsRecords = await api.prepareTunnelDns(
        accountId: accountId,
        zoneId: targetZoneId,
        hostname: hostname,
        confirmed: confirmedDns,
      );
      final wasRunning = t.status == TunnelStatus.running;
      creationIntent = await _beginCloudflareCreation(
        recordId: t.id,
        accountId: accountId,
        zoneId: targetZoneId,
        hostname: hostname,
        targetPort: t.targetPort,
        allowExistingRecord: true,
        previousDnsRecords: previousDnsRecords,
      );
      final created = await _createWithIntent(api, creationIntent);
      createdTunnelId = created.id;
      await _attachCloudflareCreation(creationIntent, created.id);
      await _verifyNewCloudflareTunnel(api, accountId, created.id);

      _ensureCloudScope();
      await api.bindTunnelRoute(
        accountId: accountId,
        tunnelId: created.id,
        hostname: hostname,
        localPort: t.targetPort,
        replaceAll: true,
      );

      dnsWriteAttempted = true;
      _ensureCloudScope();
      final dnsId = await api.writeTunnelDns(
        zoneId: targetZoneId,
        hostname: hostname,
        tunnelId: created.id,
        allowOverwrite: false,
        expectedRecords: previousDnsRecords,
      );
      createdDnsRecordId = dnsId;

      _mutatingTunnelIds.add(id);
      await _trackLocalCommit(() async {
        _ensureCloudScope();
        if (!identical(tunnelById(id), t) ||
            t.targetPort != snapshot.targetPort ||
            t.customDomain != snapshot.customDomain ||
            t.cloudflareTunnelId != snapshot.cloudflareTunnelId ||
            t.token != snapshot.token) {
          throw StateError('原记录已变化，请重新核对迁移结果');
        }
        final removedIntent = _takeCreationIntent(creationIntent);
        _applyConfigFields(
          t,
          t.copyWith(
            revision: t.revision + 1,
            cloudflareTunnelId: created.id,
            cloudflareTunnelName: created.name,
            cloudflareAccountId: accountId,
            token: created.token,
            zoneId: targetZoneId,
            dnsRecordId: dnsId,
            clearDnsRecordId: dnsId.isEmpty,
            managedByApp: true,
            bindingMode: 'dedicated',
            ownerDeviceId: deviceId,
          ),
        );
        if (!cloudflareTunnels.any((ct) => ct.id == created.id)) {
          cloudflareTunnels = [
            ...cloudflareTunnels,
            CloudflareTunnelSummary(
              id: created.id,
              name: created.name,
              status: 'inactive',
            ),
          ];
          addedSummary = true;
        }
        try {
          await _persist();
        } catch (_) {
          _applyConfigFields(t, snapshot);
          if (removedIntent != null) {
            settings.pendingCloudCleanups.add(removedIntent);
          }
          if (addedSummary) {
            cloudflareTunnels.removeWhere((ct) => ct.id == created.id);
            addedSummary = false;
          }
          rethrow;
        }
      });
      configurationCommitted = true;
      _mutatingTunnelIds.remove(id);
      notifyListeners();

      // 3. 新配置持久化后再平滑切换本地进程（若期间触发了全部停止则不再重启）。
      if (wasRunning || t.status != TunnelStatus.stopped) {
        final stopped = await _stopTunnel(id);
        if (!stopped) {
          final message =
              '独立 Tunnel 配置和 DNS 已保存，但旧代理进程未能停止，新代理尚未启动。请停止残留进程后手动启动隧道。';
          t.lastError = message;
          notifyListeners();
          throw CloudflareTunnelSwitchException(message);
        }
        if (wasRunning &&
            _canAutoStart(id, stopGeneration, userActionVersion)) {
          await _requestTunnelStart(id, isRetry: false);
          if (t.status == TunnelStatus.error &&
              _canAutoStart(id, stopGeneration, userActionVersion)) {
            throw CloudflareTunnelSwitchException(
              '独立 Tunnel 配置和 DNS 已保存，但新代理启动失败：${t.lastError ?? '请检查日志后手动重试'}',
            );
          }
        }
      }
    } catch (err) {
      if (configurationCommitted) {
        notifyListeners();
        rethrow;
      }
      if (createdTunnelId != null && creationIntent != null) {
        var dnsRestored = true;
        if (dnsWriteAttempted &&
            err is! CloudflareDnsChangedException &&
            err is! CloudflareDnsConflictException) {
          dnsRestored = await _restoreCloudflareDns(
            api: api,
            accountId: accountId,
            tunnelId: createdTunnelId,
            zoneId: targetZoneId,
            hostname: hostname,
            writtenRecordId: createdDnsRecordId,
            previousRecords: previousDnsRecords,
            creationIntent: creationIntent,
            reason: '迁移失败，DNS 尚未确认恢复，已保留新 Tunnel: ${describeError(err)}',
          );
        }
        if (dnsRestored) {
          if (addedSummary) {
            cloudflareTunnels.removeWhere((item) => item.id == createdTunnelId);
          }
          await _rollbackAutoCreatedResources(
            api: api,
            accountId: accountId,
            zoneId: targetZoneId,
            hostname: hostname,
            tunnelId: createdTunnelId,
            dnsRecordId: null,
            targetPort: snapshot.targetPort,
            reason: '迁移失败，DNS 已恢复: ${describeError(err)}',
            creationIntent: creationIntent,
          );
        }
      }
      notifyListeners();
      rethrow;
    } finally {
      _mutatingTunnelIds.remove(id);
      api.close();
    }
  }

  /// 一键将当前临时隧道（或报错的 ngrok 隧道）切换升级为 Cloudflare 自动专属子域名隧道。
  /// 原记录保留名称、本地端口与 Docker 关联，切换完成后直接启动新隧道。
  ///
  /// - 互斥保护：同一条记录在切换期间禁止并发启动、重复切换或删除；
  /// - 先确认旧进程已彻底停止，停止失败时立即中止且不创建任何云端资源；
  /// - 先在临时结果准备云端资源，再通过一次原子落盘替换原记录；若落盘失败或原记录已消失，自动回滚云端资源。
  Future<TunnelModel> upgradeTunnelToAutoCloudflareCustom(
    String id, {
    required String zoneId,
    required String zoneName,
    bool autoStart = true,
  }) {
    final stopGeneration = _stopAllGeneration;
    final userActionVersion = _userActionVersions[id] ?? 0;
    return _trackConfigMutation(
      () => _upgradeTunnelToAutoCloudflareCustomImpl(
        id,
        zoneId: zoneId,
        zoneName: zoneName,
        autoStart: autoStart,
        stopGeneration: stopGeneration,
        userActionVersion: userActionVersion,
      ),
    );
  }

  Future<TunnelModel> _upgradeTunnelToAutoCloudflareCustomImpl(
    String id, {
    required String zoneId,
    required String zoneName,
    bool autoStart = true,
    required int stopGeneration,
    required int userActionVersion,
  }) async {
    final existing = tunnelById(id);
    if (existing == null) {
      throw Exception('未找到指定的穿透记录');
    }
    if (_mutatingTunnelIds.contains(id)) {
      throw Exception('该隧道正在执行变更操作，请稍候再试');
    }
    _validateZoneForCurrentAccount(
      zoneId: zoneId,
      accountId: settings.cloudflareAccountId.trim(),
      expectedZoneName: zoneName,
    );

    String? replacementId;
    _mutatingTunnelIds.add(id);
    try {
      final stopped = await _stopTunnel(id);
      if (!stopped || existing.processPid != null) {
        throw Exception(
          '无法停止原隧道进程${existing.processPid != null ? " (PID ${existing.processPid})" : ""}，已中止升级且未创建云端资源',
        );
      }

      final provisioned = await _provisionAutoCloudflareCustomTunnel(
        name: existing.name,
        targetPort: existing.targetPort,
        dockerContainerName: existing.dockerContainerName,
        zoneId: zoneId,
        zoneName: zoneName,
      );
      final replaced = provisioned.model;
      replacementId = replaced.id;
      _mutatingTunnelIds.add(replaced.id);
      final replacementActionVersion = _userActionVersions[id] ?? 0;
      _userActionVersions[replaced.id] = replacementActionVersion;

      Future<void> rollbackProvisioned(String reason) async {
        final api = _cfApiFactory(settings.cloudflareApiToken.trim());
        try {
          await _rollbackAutoCreatedResources(
            api: api,
            accountId: provisioned.accountId,
            zoneId: provisioned.zoneId,
            hostname: replaced.customDomain ?? '',
            tunnelId: replaced.cloudflareTunnelId!,
            dnsRecordId: replaced.dnsRecordId,
            targetPort: replaced.targetPort,
            verifyUnknownDnsByHost: replaced.dnsRecordId == null,
            reason: reason,
            creationIntent: provisioned.creationIntent,
          );
        } finally {
          api.close();
        }
      }

      final oldIdx = tunnels.indexWhere((t) => t.id == id);
      if (oldIdx < 0) {
        await rollbackProvisioned('升级期间原记录已被删除，回滚新建专属隧道');
        throw Exception('原穿透记录已不存在，已自动回滚新建的云端资源');
      }

      try {
        await _trackLocalCommit(() async {
          _ensureCloudScope();
          final currentIdx = tunnels.indexWhere((t) => t.id == id);
          if (currentIdx < 0 || !identical(tunnels[currentIdx], existing)) {
            throw StateError('原记录已变化，请核对新建资源');
          }
          final snapshot = tunnels[currentIdx];
          final hadSummary = cloudflareTunnels.any(
            (ct) => ct.id == provisioned.tunnelSummary.id,
          );
          final removedIntent = _takeCreationIntent(provisioned.creationIntent);
          tunnels[currentIdx] = replaced;
          if (!hadSummary) {
            cloudflareTunnels = [
              ...cloudflareTunnels,
              provisioned.tunnelSummary,
            ];
          }
          try {
            await _persist();
          } catch (_) {
            tunnels[currentIdx] = snapshot;
            if (removedIntent != null) {
              settings.pendingCloudCleanups.add(removedIntent);
            }
            if (!hadSummary) {
              cloudflareTunnels.removeWhere(
                (ct) => ct.id == provisioned.tunnelSummary.id,
              );
            }
            rethrow;
          }
        });
      } catch (err) {
        notifyListeners();
        await rollbackProvisioned('升级专属隧道本地写盘失败回滚: ${describeError(err)}');
        rethrow;
      }

      portStatuses.remove(id);
      _allocatedMetricsPorts.remove(id);
      _lastSeenCounts.remove(id);
      _lastSeenSuccess.remove(id);
      _metricsLive.remove(id);
      if (_selectedLogTunnelId == id) {
        _selectedLogTunnelId = replaced.id;
      }
      _mutatingTunnelIds.remove(replaced.id);
      notifyListeners();
      unawaited(_inspectOne(replaced));

      // 若升级期间用户触发了全部停止，仅保留已保存的专属隧道配置，绝不自动重新拉起公网入口。
      if (autoStart &&
          _canAutoStart(id, stopGeneration, userActionVersion) &&
          (_userActionVersions[replaced.id] ?? 0) == replacementActionVersion) {
        unawaited(_requestTunnelStart(replaced.id, isRetry: false));
      }
      return replaced;
    } finally {
      _mutatingTunnelIds.remove(id);
      if (replacementId != null) _mutatingTunnelIds.remove(replacementId);
    }
  }

  /// 兼容旧调用：在指定或全局 Tunnel 上写入 DNS 与 Ingress（默认开启冲突检测）。
  Future<void> autoBindCloudflareTunnelRoute({
    required String zoneId,
    required String hostname,
    required int targetPort,
    String? tunnelId,
    CloudflareDnsConflictException? confirmedDns,
  }) => _trackConfigMutation(() async {
    final accountId = settings.cloudflareAccountId.trim();
    final effectiveTunnelId = (tunnelId ?? settings.cloudflareTunnelId).trim();
    if (settings.cloudflareApiToken.trim().isEmpty ||
        accountId.isEmpty ||
        effectiveTunnelId.isEmpty) {
      throw Exception('缺少 Cloudflare API 凭据或未关联 Tunnel ID');
    }
    final normalizedHost = hostname.trim().toLowerCase();
    _validateZoneForCurrentAccount(
      zoneId: zoneId,
      accountId: accountId,
      hostname: normalizedHost,
    );
    final api = _cfApiFactory(settings.cloudflareApiToken.trim());
    var previousDnsRecords = const <CloudflareDnsRecord>[];
    Map<String, dynamic>? previousConfiguration;
    Map<String, dynamic>? writtenConfiguration;
    var dnsWriteAttempted = false;
    String? dnsRecordId;
    PendingCloudCleanup? routeIntent;
    try {
      previousDnsRecords = await api.prepareTunnelDns(
        accountId: accountId,
        zoneId: zoneId,
        hostname: normalizedHost,
        expectedTunnelId: effectiveTunnelId,
        confirmed: confirmedDns,
      );
      api.beforeTunnelRouteWrite = (previous, written) async {
        routeIntent = await _beginCloudflareRouteChange(
          accountId: accountId,
          tunnelId: effectiveTunnelId,
          zoneId: zoneId,
          hostname: normalizedHost,
          targetPort: targetPort,
          previousDnsRecords: previousDnsRecords,
          previousConfiguration: previous,
          writtenConfiguration: written,
        );
      };
      _ensureCloudScope();
      await api.bindTunnelRoute(
        accountId: accountId,
        tunnelId: effectiveTunnelId,
        hostname: normalizedHost,
        localPort: targetPort,
        onBeforeWrite: (previous, written) {
          previousConfiguration = previous;
          writtenConfiguration = written;
        },
      );
      dnsWriteAttempted = true;
      _ensureCloudScope();
      dnsRecordId = await api.writeTunnelDns(
        zoneId: zoneId,
        hostname: normalizedHost,
        tunnelId: effectiveTunnelId,
        allowOverwrite: false,
        expectedRecords: previousDnsRecords,
      );
      if (routeIntent != null) await _clearCreationIntent(routeIntent!);
    } catch (error) {
      var dnsRestored = true;
      var routeRestored = previousConfiguration == null;
      if (dnsWriteAttempted &&
          error is! CloudflareDnsChangedException &&
          error is! CloudflareDnsConflictException) {
        dnsRestored = await _restoreCloudflareDns(
          api: api,
          accountId: accountId,
          tunnelId: effectiveTunnelId,
          zoneId: zoneId,
          hostname: normalizedHost,
          writtenRecordId: dnsRecordId,
          previousRecords: previousDnsRecords,
          previousTunnelConfiguration: previousConfiguration,
          writtenTunnelConfiguration: writtenConfiguration,
          recoveryIntent: routeIntent,
          reason: '绑定路由失败，DNS 尚未确认恢复: ${describeError(error)}',
        );
      }
      if (dnsRestored &&
          previousConfiguration != null &&
          writtenConfiguration != null) {
        routeRestored = await _restoreCloudflareRoute(
          api: api,
          accountId: accountId,
          tunnelId: effectiveTunnelId,
          zoneId: zoneId,
          hostname: normalizedHost,
          previousConfiguration: previousConfiguration!,
          writtenConfiguration: writtenConfiguration!,
          previousDnsRecords: previousDnsRecords,
          recoveryIntent: routeIntent,
          reason: '绑定路由失败，Ingress 尚未确认恢复: ${describeError(error)}',
        );
      }
      if (routeIntent != null && dnsRestored && routeRestored) {
        await _clearCreationIntent(routeIntent!);
      }
      rethrow;
    } finally {
      api.close();
    }
  });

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

  Future<void> _persist() {
    if (_dataReadIncomplete) {
      return Future.error(FileSystemException('启动数据尚未成功读取', storage.file.path));
    }
    if (!identical(Zone.current[_localCommitKey], this)) {
      return _trackLocalCommit(_persist);
    }
    return storage
        .save(
          AppConfig(
            tunnels: tunnels,
            settings: settings,
            pendingOperations: pendingOperations,
          ),
        )
        .then((_) {
          _savedSettings =
              jsonDecode(jsonEncode(settings.toJson())) as Map<String, dynamic>;
        });
  }

  Future<void> addTunnel(TunnelModel t) => _trackLocalCommit(() async {
    tunnels.add(t);
    try {
      await _persist();
    } catch (_) {
      tunnels.remove(t);
      notifyListeners();
      rethrow;
    }
    notifyListeners();
    unawaited(_inspectOne(t));
  });

  Future<void> updateTunnel(TunnelModel tunnel, {TunnelModel? original}) async {
    final stopGeneration = _stopAllGeneration;
    final userActionVersion = _userActionVersions[tunnel.id] ?? 0;
    final submitted = tunnel.copyWith();
    final originalSnapshot =
        original?.copyWith() ?? tunnelById(tunnel.id)?.copyWith();
    TunnelModel? committed;
    TunnelModel? previous;
    await _trackLocalCommit(() async {
      final existing = tunnelById(submitted.id);
      if (existing == null) return;
      if (_mutatingTunnelIds.contains(existing.id)) {
        throw StateError('该隧道正在变更，请稍后重试');
      }
      final snapshot = existing.copyWith();
      final merged = _mergeTunnelEdit(
        existing,
        originalSnapshot ?? snapshot,
        submitted,
      );
      _validateCloudflareRouteEdit(
        existing,
        merged,
        syncCloudflareRoute: false,
      );
      _applyConfigFields(
        existing,
        merged.copyWith(revision: existing.revision + 1),
      );
      try {
        await _persist();
      } catch (_) {
        _applyConfigFields(existing, snapshot);
        notifyListeners();
        rethrow;
      }
      notifyListeners();
      committed = existing;
      previous = snapshot;
    });
    if (committed != null && previous != null) {
      await _restartAfterConfigEdit(
        committed!,
        previous!,
        stopGeneration: stopGeneration,
        userActionVersion: userActionVersion,
        restartRunning: false,
      );
    }
  }

  /// 删除隧道记录。
  ///
  /// 当 [deleteCloudResources] 为 true 时，仅对本软件自动创建的独立 Tunnel
  /// （`managedByApp == true`）执行云端 DNS 记录与 Tunnel 清理；
  /// 外部手动创建或共享的 Tunnel 绝不自动删除。
  Future<void> removeTunnel(String id, {bool deleteCloudResources = false}) =>
      deleteCloudResources
      ? _trackConfigMutation(
          () => _removeTunnelImpl(id, deleteCloudResources: true),
        )
      : _trackMutation(() => _removeTunnelImpl(id));

  String _cloudflareRecordAccount(TunnelModel tunnel) {
    final recorded = tunnel.cloudflareAccountId?.trim() ?? '';
    if (recorded.isNotEmpty) return recorded;
    return cloudflareZones
            .where((zone) => zone.id == tunnel.zoneId)
            .firstOrNull
            ?.accountId
            .trim() ??
        '';
  }

  // 只在创建调用明确被拒绝时撤销意图。后续配置、DNS 请求的 4xx
  // 不能证明 Tunnel 未创建，超时或响应丢失也必须保留唯一名称供核对。
  Future<CloudflareCreatedTunnel> _createWithIntent(
    CloudflareApiService api,
    PendingCloudCleanup intent,
  ) async {
    _ensureCloudScope();
    try {
      return await api.createTunnel(
        accountId: intent.accountId!,
        name: intent.expectedTunnelName!,
      );
    } on CloudflareOrphanTunnelException catch (error) {
      // 已有唯一名称和 DNS 快照，补全同一条待办，避免两个任务重复清理。
      if (error.accountId == intent.accountId &&
          error.tunnelName == intent.expectedTunnelName &&
          error.tunnelId.trim().isNotEmpty) {
        await _attachCloudflareCreation(intent, error.tunnelId, orphan: true);
      }
      rethrow;
    } on CloudflareApiException catch (error) {
      if (error.statusCode >= 400 &&
          error.statusCode < 500 &&
          error.statusCode != 408) {
        await _clearCreationIntent(intent);
      }
      rethrow;
    }
  }

  Future<PendingCloudCleanup> _beginCloudflareCreation({
    required String recordId,
    required String accountId,
    required String zoneId,
    required String hostname,
    required int targetPort,
    bool allowExistingRecord = false,
    List<CloudflareDnsRecord> previousDnsRecords = const [],
  }) => _trackLocalCommit(() async {
    _ensureCloudScope();
    if (deviceId.trim().isEmpty) throw StateError('设备身份尚未确认');
    if (recordId.trim().isEmpty ||
        recordId != recordId.trim() ||
        targetPort < 1 ||
        targetPort > 65535 ||
        (!allowExistingRecord && tunnelById(recordId) != null) ||
        pendingOperations.any((operation) => operation.recordId == recordId)) {
      throw StateError('穿透记录身份或端口无效');
    }
    if (settings.pendingCloudCleanups.any(
      (item) =>
          item.expectedTunnelName != null &&
          item.accountId == accountId &&
          (item.recordId == recordId ||
              (item.zoneId == zoneId && item.hostname == hostname)),
    )) {
      throw StateError('该记录或域名有待核对的创建操作，请先核对云端结果');
    }
    if (_hasPendingCloudflareRecovery(
      recordId: recordId,
      accountId: accountId,
      hostname: hostname,
    )) {
      throw StateError('该记录或域名有待核对的云端修改，请先核对恢复任务');
    }
    final operationId = newId();
    final intent = PendingCloudCleanup(
      id: operationId,
      resourceType: 'tunnel',
      status: 'needs_verification',
      recordId: recordId,
      expectedTunnelName:
          '${buildManagedTunnelName(recordId)}-${operationId.replaceAll('-', '')}',
      accountId: accountId,
      zoneId: zoneId,
      hostname: hostname,
      targetPort: targetPort,
      ownerDeviceId: deviceId,
      reason: '云端创建结果尚未确认',
      createdAt: _now().toIso8601String(),
      previousDnsRecords: previousDnsRecords
          .map((record) => record.toJson())
          .toList(),
    );
    settings.pendingCloudCleanups.add(intent);
    try {
      await _persist();
    } catch (_) {
      settings.pendingCloudCleanups.remove(intent);
      rethrow;
    }
    notifyListeners();
    return intent;
  });

  bool _hasPendingCloudflareRecovery({
    String? recordId,
    String? accountId,
    String? tunnelId,
    String? hostname,
    String? previousHostname,
  }) {
    final hosts = {
      if (hostname?.trim().isNotEmpty == true) hostname!.trim().toLowerCase(),
      if (previousHostname?.trim().isNotEmpty == true)
        previousHostname!.trim().toLowerCase(),
    };
    return settings.pendingCloudCleanups.any((item) {
      if (!item.requiresRecovery) return false;
      if (accountId?.trim().isNotEmpty == true &&
          item.accountId?.trim().isNotEmpty == true &&
          item.accountId!.trim() != accountId!.trim()) {
        return false;
      }
      return (recordId?.isNotEmpty == true && item.recordId == recordId) ||
          (tunnelId?.isNotEmpty == true && item.tunnelId == tunnelId) ||
          hosts.contains(item.hostname?.trim().toLowerCase()) ||
          hosts.contains(item.previousHostname?.trim().toLowerCase());
    });
  }

  Future<PendingCloudCleanup> _beginCloudflareRouteChange({
    bool dnsWritePlanned = true,
    String? recordId,
    required String accountId,
    required String tunnelId,
    required String zoneId,
    required String hostname,
    String? previousHostname,
    required int targetPort,
    required List<CloudflareDnsRecord> previousDnsRecords,
    required Map<String, dynamic> previousConfiguration,
    required Map<String, dynamic> writtenConfiguration,
  }) async {
    if (deviceId.trim().isEmpty) {
      deviceId = await storage.loadOrCreateDeviceId();
    }
    return _trackLocalCommit(() async {
      _ensureCloudScope();
      if (deviceId.trim().isEmpty ||
          accountId.trim().isEmpty ||
          tunnelId.trim().isEmpty ||
          hostname.trim().isEmpty ||
          targetPort < 1 ||
          targetPort > 65535) {
        throw StateError('云端修改的身份和路由尚未确认');
      }
      if (_hasPendingCloudflareRecovery(
        recordId: recordId,
        accountId: accountId,
        tunnelId: tunnelId,
        hostname: hostname,
        previousHostname: previousHostname,
      )) {
        throw StateError('该隧道或域名有待核对的云端修改，请先核对恢复任务');
      }
      Map<String, dynamic> snapshot(Map<String, dynamic> source) =>
          jsonDecode(jsonEncode(source)) as Map<String, dynamic>;
      final intent = PendingCloudCleanup(
        id: newId(),
        resourceType: 'dns_restore',
        status: 'needs_verification',
        dnsWritePlanned: dnsWritePlanned,
        recordId: recordId,
        accountId: accountId,
        tunnelId: tunnelId,
        zoneId: zoneId.isEmpty ? null : zoneId,
        hostname: hostname,
        previousHostname: previousHostname,
        targetPort: targetPort,
        ownerDeviceId: deviceId,
        reason: '云端路由和 DNS 修改尚未确认，请核对保存的修改前后配置',
        createdAt: _now().toIso8601String(),
        previousDnsRecords: previousDnsRecords
            .map((record) => record.toJson())
            .toList(),
        previousTunnelConfiguration: snapshot(previousConfiguration),
        writtenTunnelConfiguration: snapshot(writtenConfiguration),
      );
      settings.pendingCloudCleanups.add(intent);
      try {
        await _persist();
      } catch (_) {
        settings.pendingCloudCleanups.remove(intent);
        rethrow;
      }
      notifyListeners();
      return intent;
    });
  }

  Future<void> _verifyNewCloudflareTunnel(
    CloudflareApiService api,
    String accountId,
    String tunnelId,
  ) async {
    _ensureCloudScope();
    final configuration = await api.getTunnelConfiguration(
      accountId: accountId,
      tunnelId: tunnelId,
    );
    _ensureCloudScope();
    if (!CloudflareApiService.isBlankTunnelConfiguration(configuration)) {
      throw StateError('新建 Tunnel 的空白配置尚未确认，已保留资源供核对');
    }
  }

  Future<void> _attachCloudflareCreation(
    PendingCloudCleanup intent,
    String tunnelId, {
    bool orphan = false,
  }) => _trackLocalCommit(() async {
    _ensureCloudScope();
    final index = settings.pendingCloudCleanups.indexWhere(
      (item) =>
          item.id == intent.id &&
          item.expectedTunnelName == intent.expectedTunnelName &&
          item.accountId == intent.accountId &&
          item.ownerDeviceId == intent.ownerDeviceId &&
          (item.tunnelId ?? '').isEmpty &&
          !item.requiresManualReview &&
          _ownsCleanup(item),
    );
    if (index < 0) throw StateError('创建依据已变化，请核对云端结果');
    final previous = settings.pendingCloudCleanups[index];
    settings.pendingCloudCleanups[index] = previous.copyWith(
      tunnelId: tunnelId,
      status: orphan ? 'cleanup_failed' : null,
      reason: orphan ? '创建成功，运行凭据获取和自动回滚失败' : null,
    );
    try {
      await _persist();
    } catch (_) {
      settings.pendingCloudCleanups[index] = previous;
      rethrow;
    }
  });

  PendingCloudCleanup? _takeCreationIntent(PendingCloudCleanup? intent) {
    if (intent == null) return null;
    final index = settings.pendingCloudCleanups.indexWhere(
      (item) =>
          item.id == intent.id &&
          item.expectedTunnelName == intent.expectedTunnelName &&
          item.accountId == intent.accountId &&
          item.ownerDeviceId == intent.ownerDeviceId,
    );
    if (index < 0) throw StateError('创建依据已变化，请核对云端结果');
    return settings.pendingCloudCleanups.removeAt(index);
  }

  Future<void> _clearCreationIntent(PendingCloudCleanup intent) =>
      _trackLocalCommit(() async {
        _ensureCloudScope();
        final removed = _takeCreationIntent(intent);
        try {
          await _persist();
        } catch (_) {
          if (removed != null) settings.pendingCloudCleanups.add(removed);
          rethrow;
        }
      });

  Future<String?> _cloudDeletionBlockReason({
    required CloudflareApiService api,
    required String accountId,
    required String tunnelId,
    required String ownerDeviceId,
    String? excludedRecordId,
    String? allowedHostname,
    int? expectedPort,
    PendingCloudCleanup? verifiedCleanup,
    String? excludedOperationId,
    bool expectAbsent = false,
  }) async {
    if (!canManageCloudflareApi ||
        accountId.isEmpty ||
        accountId != settings.cloudflareAccountId.trim()) {
      return '资源所属账号与当前账号未确认匹配';
    }
    if (ownerDeviceId.isEmpty || ownerDeviceId != deviceId.trim()) {
      return '资源所属设备与当前设备未确认匹配';
    }
    final referenced = tunnels.any(
      (record) =>
          record.id != excludedRecordId &&
          record.cloudflareTunnelId == tunnelId &&
          ((record.cloudflareAccountId?.trim() ?? '').isEmpty ||
              record.cloudflareAccountId!.trim() == accountId),
    );
    if (referenced) return '其他穿透记录仍在使用该 Tunnel';
    if (pendingOperations.any(
      (operation) =>
          operation.id != excludedOperationId && operation.tunnelId == tunnelId,
    )) {
      return '该 Tunnel 仍有待完成的云端操作';
    }
    if (settings.pendingCloudCleanups.any(
      (item) =>
          !identical(item, verifiedCleanup) &&
          item.tunnelId == tunnelId &&
          _isBlockingReviewCleanup(item) &&
          ((item.accountId?.trim() ?? '').isEmpty ||
              item.accountId == accountId),
    )) {
      return '该 Tunnel 仍有待恢复或待人工核对的资源';
    }
    final normalizedHost = allowedHostname?.trim().toLowerCase() ?? '';
    if (normalizedHost.isNotEmpty &&
        tunnels.any(
          (record) =>
              record.id != excludedRecordId &&
              record.provider == 'cloudflare' &&
              record.mode == 'custom' &&
              (record.customDomain ?? '').trim().toLowerCase() ==
                  normalizedHost,
        )) {
      return '其他本地记录仍引用该域名';
    }
    if (normalizedHost.isNotEmpty &&
        settings.pendingCloudCleanups.any(
          (cleanup) =>
              !identical(cleanup, verifiedCleanup) &&
              _isBlockingReviewCleanup(cleanup) &&
              cleanup.hostname?.trim().toLowerCase() == normalizedHost &&
              ((cleanup.accountId ?? '').isEmpty ||
                  cleanup.accountId == accountId),
        )) {
      return '该域名仍有待恢复事项';
    }

    final configuration = await api.getTunnelConfiguration(
      accountId: accountId,
      tunnelId: tunnelId,
    );
    if (configuration == null) {
      return null;
    }
    if (expectAbsent) {
      return '列表中未找到该 Tunnel，但仍可读取配置，请核对远端资源';
    }
    final ingress = configuration['ingress'];
    if (ingress == null) {
      return null;
    }
    if (ingress is! List) {
      return '远端 Ingress 配置尚未确认';
    }
    final hostname = allowedHostname?.trim().toLowerCase() ?? '';
    for (final rule in ingress) {
      if (rule is! Map) return '远端存在未识别的 Ingress 规则';
      if ((rule['path'] as String? ?? '').isNotEmpty) {
        return '远端存在其他路径规则';
      }
      final ruleHost = (rule['hostname'] as String? ?? '').trim().toLowerCase();
      if (ruleHost.isEmpty) {
        if (rule['service'] != 'http_status:404') {
          return '远端存在其他有效的默认路由';
        }
      } else if (ruleHost != hostname ||
          expectedPort == null ||
          rule['service'] != 'http://localhost:$expectedPort') {
        return '远端存在其他有效的域名路由';
      }
    }
    return null;
  }

  Timer? _cloudSnapshotRetryTimer;
  Completer<void>? _cloudSnapshotRetryCompleter;

  Future<void> _waitBeforeCloudSnapshotRetry() {
    final completer = Completer<void>();
    _cloudSnapshotRetryTimer?.cancel();
    if (_cloudSnapshotRetryCompleter?.isCompleted == false) {
      _cloudSnapshotRetryCompleter!.complete();
    }
    _cloudSnapshotRetryCompleter = completer;
    _cloudSnapshotRetryTimer = Timer(cloudSnapshotRetryDelay, () {
      _cloudSnapshotRetryTimer = null;
      _cloudSnapshotRetryCompleter = null;
      if (!completer.isCompleted) completer.complete();
    });
    return completer.future;
  }

  Future<void> _resumeCloudInitialization() async {
    final token = settings.cloudflareApiToken;
    final account = settings.cloudflareAccountId;
    final generation = _cloudflareSyncGeneration;
    // 没有恢复任务时立即登记本轮同步，避免 init 返回后才使用户刚提交的操作失效。
    if (pendingOperations.isNotEmpty) await resumePendingOperations();
    if (!_disposed &&
        generation == _cloudflareSyncGeneration &&
        token == settings.cloudflareApiToken &&
        account == settings.cloudflareAccountId &&
        settings.cloudflareAuthMode == 'api' &&
        token.trim().isNotEmpty) {
      var synced = await syncCloudflareAccount().catchError((_) => false);
      // 启动阶段网络或 Cloudflare 接口短暂失败时做有限补偿重试，避免卡片长期停留在“待核对”。
      for (var attempt = 0; attempt < 2 && !synced; attempt++) {
        await _waitBeforeCloudSnapshotRetry();
        if (_disposed ||
            hasCurrentCloudflareSnapshot ||
            settings.cloudflareAuthMode != 'api' ||
            token != settings.cloudflareApiToken ||
            account != settings.cloudflareAccountId ||
            settings.cloudflareApiToken.trim().isEmpty) {
          return;
        }
        synced = await syncCloudflareAccount().catchError((_) => false);
      }
    }
  }

  Future<void> resumePendingOperations() async {
    for (final operation in List<PendingTunnelOperation>.of(
      pendingOperations,
    )) {
      if (_disposed) return;
      if (operation.phase == 'needs_manual_review') continue;
      if (operation.nextRetryAt?.isAfter(_now()) == true) {
        _schedulePendingOperation(operation);
      } else {
        await retryPendingOperation(operation.id);
      }
    }
  }

  Future<void> retryPendingOperation(String id, {bool manual = false}) {
    final running = _pendingOperationRuns[id];
    if (running != null) return running;
    final operation = _trackConfigMutation(
      () => _processPendingOperation(id, manual: manual),
    );
    _pendingOperationRuns[id] = operation;
    return operation.whenComplete(() {
      if (identical(_pendingOperationRuns[id], operation)) {
        _pendingOperationRuns.remove(id);
      }
    });
  }

  bool isPendingOperationRunning(String id) =>
      _pendingOperationRuns.containsKey(id) ||
      pendingOperations.any(
        (operation) =>
            operation.id == id &&
            _mutatingTunnelIds.contains(operation.recordId),
      );

  void _schedulePendingOperation(PendingTunnelOperation operation) {
    _pendingOperationTimers.remove(operation.id)?.cancel();
    if (_disposed ||
        operation.phase == 'needs_manual_review' ||
        operation.attempts >= 3) {
      return;
    }
    final delay =
        (operation.nextRetryAt ?? _now().add(const Duration(seconds: 10)))
            .difference(_now());
    _pendingOperationTimers[operation.id] = Timer(
      delay.isNegative ? Duration.zero : delay,
      () {
        _pendingOperationTimers.remove(operation.id);
        unawaited(retryPendingOperation(operation.id).catchError((_) {}));
      },
    );
  }

  Future<PendingTunnelOperation?> _changePendingOperation(
    String id,
    PendingTunnelOperation? Function(PendingTunnelOperation) change,
  ) => _trackLocalCommit(() async {
    final index = pendingOperations.indexWhere(
      (operation) => operation.id == id,
    );
    if (index < 0) return null;
    final previous = List<PendingTunnelOperation>.of(pendingOperations);
    final updated = change(pendingOperations[index]);
    if (updated == null) {
      pendingOperations.removeAt(index);
    } else {
      pendingOperations[index] = updated;
    }
    try {
      await _persist();
    } catch (_) {
      pendingOperations = previous;
      rethrow;
    }
    notifyListeners();
    return updated;
  });

  String? _localDeletionBlock(
    PendingTunnelOperation operation, {
    String? excludedRecordId,
  }) {
    if (!canManageCloudflareApi ||
        settings.cloudflareAccountId.trim() != operation.accountId ||
        deviceId.trim() != operation.deviceId) {
      return '账号或设备归属尚未匹配';
    }
    if (tunnels.any(
      (record) =>
          record.id != excludedRecordId &&
          record.cloudflareTunnelId == operation.tunnelId &&
          ((record.cloudflareAccountId?.trim() ?? '').isEmpty ||
              record.cloudflareAccountId == operation.accountId),
    )) {
      return '其他本地记录仍引用该 Tunnel';
    }
    final original = operation.original;
    final hostname = (original.customDomain ?? '').trim().toLowerCase();
    bool sameDns(TunnelModel record) =>
        ((original.dnsRecordId ?? '').isNotEmpty &&
            record.dnsRecordId == original.dnsRecordId) ||
        (hostname.isNotEmpty &&
            record.provider == 'cloudflare' &&
            record.mode == 'custom' &&
            (record.customDomain ?? '').trim().toLowerCase() == hostname &&
            ((record.zoneId ?? '').isEmpty ||
                record.zoneId == original.zoneId));
    if (tunnels.any(
          (record) => record.id != excludedRecordId && sameDns(record),
        ) ||
        pendingOperations.any(
          (other) => other.id != operation.id && sameDns(other.original),
        )) {
      return '其他本地记录或操作仍引用该 DNS';
    }
    if (settings.pendingCloudCleanups.any(
      (cleanup) =>
          cleanup.requiresManualReview &&
          (((original.dnsRecordId ?? '').isNotEmpty &&
                  cleanup.dnsRecordId == original.dnsRecordId) ||
              (hostname.isNotEmpty &&
                  cleanup.hostname?.trim().toLowerCase() == hostname &&
                  ((cleanup.zoneId ?? '').isEmpty ||
                      cleanup.zoneId == original.zoneId))),
    )) {
      return '该 DNS 仍有待恢复事项';
    }
    if (settings.pendingCloudCleanups.any(
      (cleanup) =>
          cleanup.expectedTunnelName != null &&
          cleanup.accountId == operation.accountId &&
          cleanup.hostname?.trim().toLowerCase() == hostname,
    )) {
      return '该域名仍有待核对的创建操作';
    }
    if (pendingOperations.any(
      (other) =>
          other.id != operation.id && other.tunnelId == operation.tunnelId,
    )) {
      return '其他待处理操作仍引用该 Tunnel';
    }
    if (settings.pendingCloudCleanups.any(
      (cleanup) =>
          cleanup.tunnelId == operation.tunnelId &&
          cleanup.requiresManualReview,
    )) {
      return '该 Tunnel 仍有待恢复资源';
    }
    return null;
  }

  Future<void> _processPendingOperation(
    String id, {
    bool manual = false,
    bool restoreProtected = false,
    TunnelModel? originalRecord,
  }) async {
    var operation = pendingOperations
        .where((item) => item.id == id)
        .firstOrNull;
    if (operation == null || _disposed) return;
    if (!manual &&
        (operation.phase == 'needs_manual_review' || operation.attempts >= 3)) {
      return;
    }
    _pendingOperationTimers.remove(id)?.cancel();
    if (deviceId.isEmpty) deviceId = await storage.loadOrCreateDeviceId();
    if (operation.accountId != settings.cloudflareAccountId.trim() ||
        operation.deviceId != deviceId.trim()) {
      await _changePendingOperation(
        id,
        (current) => current.copyWith(
          phase: 'needs_manual_review',
          reasonCode: 'account_mismatch',
          updatedAt: _now(),
          clearRetry: true,
        ),
      );
      return;
    }
    operation = await _changePendingOperation(
      id,
      (current) => current.copyWith(
        attempts: manual ? 1 : current.attempts + 1,
        updatedAt: _now(),
        clearRetry: true,
      ),
    );
    if (operation == null) return;
    final task = operation;
    final generation = _cloudflareSyncGeneration;
    final token = settings.cloudflareApiToken;
    final expectedRecord = jsonEncode(task.original.toJson());
    var active = true;
    bool currentScope() =>
        active &&
        !_disposed &&
        generation == _cloudflareSyncGeneration &&
        settings.cloudflareApiToken == token &&
        settings.cloudflareAccountId.trim() == task.accountId &&
        deviceId.trim() == task.deviceId &&
        pendingOperations.any(
          (current) =>
              current.id == id &&
              current.accountId == task.accountId &&
              current.deviceId == task.deviceId &&
              current.tunnelId == task.tunnelId &&
              jsonEncode(current.original.toJson()) == expectedRecord,
        );
    final api = _cfApiFactory(token.trim());
    var remoteWriteAttempted = false;
    var verifiedPresent = false;

    void ensureCurrentScope() {
      _ensureCloudScope();
      if (!currentScope()) throw StateError('删除任务的账号或记录已变化');
    }

    Future<void> protected(String reason) async {
      ensureCurrentScope();
      if (restoreProtected &&
          verifiedPresent &&
          !remoteWriteAttempted &&
          !task.tunnelDeleted &&
          task.attempts == 1 &&
          task.phase == 'intent' &&
          !pendingOperations.any((op) => op.id == id && op.tunnelDeleted)) {
        await _trackLocalCommit(() async {
          if (!currentScope()) return;
          final prior = List<PendingTunnelOperation>.of(pendingOperations);
          pendingOperations.removeWhere((operation) => operation.id == id);
          final restored = originalRecord ?? task.original.copyWith();
          tunnels.add(restored);
          try {
            await _persist();
          } catch (_) {
            tunnels.remove(restored);
            pendingOperations = prior;
            rethrow;
          }
          notifyListeners();
        });
        throw StateError(reason);
      }
      await _changePendingOperation(
        id,
        (current) => current.copyWith(
          phase: 'needs_manual_review',
          reasonCode: 'protected_resource',
          updatedAt: _now(),
          clearRetry: true,
        ),
      );
      _notify('删除任务待核对', reason);
    }

    Future<void> execute() async {
      ensureCurrentScope();
      if (!await api.verifyToken()) throw StateError('账号权限未确认');
      ensureCurrentScope();
      final initial = await api.listTunnels(task.accountId);
      ensureCurrentScope();
      final exists = initial.any((remote) => remote.id == task.tunnelId);
      verifiedPresent = exists;
      final localBlock = _localDeletionBlock(task);
      if (localBlock != null) {
        await protected(localBlock);
        return;
      }
      if (exists) {
        if (task.tunnelDeleted) {
          await protected('已确认删除的 Tunnel 再次出现，需要人工核对');
          return;
        }
        final blocked = await _cloudDeletionBlockReason(
          api: api,
          accountId: task.accountId,
          tunnelId: task.tunnelId,
          ownerDeviceId: task.deviceId,
          allowedHostname: task.original.customDomain,
          expectedPort: task.original.targetPort,
          excludedOperationId: id,
        );
        ensureCurrentScope();
        if (blocked != null) {
          await protected(blocked);
          return;
        }
        final changedBlock = _localDeletionBlock(task);
        if (changedBlock != null) {
          await protected(changedBlock);
          return;
        }
        remoteWriteAttempted = true;
        _ensureCloudScope();
        await api.deleteTunnel(
          accountId: task.accountId,
          tunnelId: task.tunnelId,
          cascade: true,
        );
        ensureCurrentScope();
      }
      final absent = await api.confirmTunnelAbsent(
        accountId: task.accountId,
        tunnelId: task.tunnelId,
        listed: exists ? null : initial,
      );
      ensureCurrentScope();
      if (!absent) throw StateError('远端删除结果尚未确认');
      await _changePendingOperation(id, (current) {
        ensureCurrentScope();
        return current.copyWith(
          phase: 'tunnel_deleted',
          updatedAt: _now(),
          clearRetry: true,
        );
      });
      ensureCurrentScope();
      final savedZoneId = task.original.zoneId?.trim() ?? '';
      final hostname = task.original.customDomain?.trim() ?? '';
      if (savedZoneId.isEmpty || hostname.isEmpty) {
        await protected('DNS 恢复信息不完整，请核对原域名与记录');
        return;
      }
      final zones = await api.listZones();
      ensureCurrentScope();
      final zone = CloudflareZone.forHostname(zones, task.accountId, hostname);
      if (zone == null) {
        await protected('DNS 所属主域名尚未确认');
        return;
      }
      final zoneId = zone.id;
      final records = await api.listDnsRecords(
        zoneId: zoneId,
        hostname: hostname,
      );
      ensureCurrentScope();
      final recordId = task.original.dnsRecordId?.trim() ?? '';
      bool pointsToDeletedTunnel(CloudflareDnsRecord record) =>
          record.pointsToTunnel(task.tunnelId, hostname: hostname);
      // 不能把旧 Zone 或旧 ID 的 404 当作已清理，也不能删除用户重建的 CNAME。
      final matching = records.where(pointsToDeletedTunnel).toList();
      if (matching.isNotEmpty &&
          (zoneId != savedZoneId ||
              (recordId.isNotEmpty && matching.any((r) => r.id != recordId)))) {
        await protected('域名仍指向已删除的 Tunnel，Zone 或记录 ID 已变化，请人工核对 DNS');
        return;
      }
      if (zoneId == savedZoneId) {
        final candidates = recordId.isEmpty
            ? matching
            : [?await api.getDnsRecord(zoneId: zoneId, recordId: recordId)];
        for (final record in candidates) {
          ensureCurrentScope();
          final blocked = _localDeletionBlock(task);
          if (blocked != null) {
            await protected(blocked);
            return;
          }
          if (!pointsToDeletedTunnel(record)) {
            _notify('已保留变更后的 DNS', '该 DNS 记录已不再指向待删除 Tunnel');
            continue;
          }
          remoteWriteAttempted = true;
          _ensureCloudScope();
          final removed = await api.deleteDnsRecordIfTargetsTunnel(
            zoneId: zoneId,
            recordId: record.id,
            expectedTunnelId: task.tunnelId,
            expectedHostname: hostname,
          );
          ensureCurrentScope();
          if (!removed) {
            final remaining = await api.getDnsRecord(
              zoneId: zoneId,
              recordId: record.id,
            );
            ensureCurrentScope();
            if (remaining != null && pointsToDeletedTunnel(remaining)) {
              throw StateError('DNS 删除结果尚未确认');
            }
          }
        }
        if (matching.isNotEmpty) {
          final remaining = await api.listDnsRecords(
            zoneId: zoneId,
            hostname: hostname,
          );
          ensureCurrentScope();
          if (remaining.any(pointsToDeletedTunnel)) {
            await protected('域名解析仍然指向已删除的 Tunnel，请人工核对 DNS');
            return;
          }
        }
      }
      ensureCurrentScope();
      await _changePendingOperation(id, (_) {
        ensureCurrentScope();
        return null;
      });
      cloudflareTunnels.removeWhere((remote) => remote.id == task.tunnelId);
      notifyListeners();
    }

    try {
      await execute().timeout(
        pendingOperationTimeout,
        onTimeout: () {
          active = false;
          api.close();
          throw TimeoutException('云端删除核对超过总时限');
        },
      );
    } catch (error) {
      if (!pendingOperations.any((operation) => operation.id == id)) rethrow;
      if (_disposed) return;
      final accountChanged =
          generation != _cloudflareSyncGeneration ||
          token != settings.cloudflareApiToken ||
          settings.cloudflareAccountId.trim() != task.accountId ||
          deviceId.trim() != task.deviceId;
      final retry = task.attempts >= 3 || accountChanged;
      final updated = await _changePendingOperation(
        id,
        (current) => current.copyWith(
          phase: retry ? 'needs_manual_review' : 'needs_verification',
          reasonCode: accountChanged
              ? 'account_mismatch'
              : retry
              ? 'manual_review'
              : error is FileSystemException
              ? 'write_failed'
              : 'network_unconfirmed',
          updatedAt: _now(),
          nextRetryAt: _now().add(Duration(seconds: 10 * task.attempts)),
        ),
      );
      if (updated != null) _schedulePendingOperation(updated);
      _notify('删除任务待核对', '已保存删除意图，请修复权限或网络后重试');
      if (error is FileSystemException) rethrow;
    } finally {
      active = false;
      api.close();
    }
  }

  Future<void> _removeTunnelImpl(
    String id, {
    bool deleteCloudResources = false,
  }) async {
    if (_mutatingTunnelIds.contains(id)) throw StateError('该隧道正在执行其他变更操作');
    final tunnel = tunnelById(id);
    if (tunnel == null) {
      final pending = pendingOperations
          .where((operation) => operation.recordId == id)
          .firstOrNull;
      if (pending != null && deleteCloudResources) {
        await _processPendingOperation(pending.id, manual: true);
      }
      return;
    }
    _mutatingTunnelIds.add(id);
    try {
      if (!await stopTunnel(id) || tunnel.processPid != null) {
        throw StateError('无法终止隧道进程，已取消删除');
      }
      if (deleteCloudResources) {
        if (!tunnel.managedByApp ||
            tunnel.effectiveBindingMode != 'dedicated' ||
            !tunnel.hasDedicatedCloudflareTunnel) {
          throw StateError('该记录未确认独立托管归属，请选择仅移除本地');
        }
        if (deviceId.isEmpty) deviceId = await storage.loadOrCreateDeviceId();
        final account = _cloudflareRecordAccount(tunnel);
        if (account.isEmpty ||
            account != settings.cloudflareAccountId.trim() ||
            tunnel.ownerDeviceId != deviceId) {
          throw StateError('账号或设备归属尚未匹配，请先核对');
        }
        if ((tunnel.zoneId ?? '').trim().isEmpty ||
            (tunnel.customDomain ?? '').trim().isEmpty) {
          throw StateError('DNS 恢复信息不完整，请先核对原域名与记录');
        }
        final operation = PendingTunnelOperation(
          id: newId(),
          accountId: account,
          deviceId: deviceId,
          tunnelId: tunnel.cloudflareTunnelId!,
          original: tunnel.copyWith(),
          createdAt: _now(),
          updatedAt: _now(),
        );
        final block = _localDeletionBlock(operation, excludedRecordId: id);
        if (block != null) throw StateError(block);
        await _trackLocalCommit(() async {
          _ensureCloudScope();
          AppConfig.fromJson(
            AppConfig(
              tunnels: tunnels,
              settings: settings,
              pendingOperations: pendingOperations,
            ).toJson(),
            strict: true,
          );
          final index = tunnels.indexOf(tunnel);
          if (index < 0) throw StateError('原记录已变化');
          tunnels.removeAt(index);
          pendingOperations.add(operation);
          try {
            await _persist();
          } catch (_) {
            pendingOperations.remove(operation);
            tunnels.insert(index, tunnel);
            rethrow;
          }
        });
        await _processPendingOperation(
          operation.id,
          restoreProtected: true,
          originalRecord: tunnel,
        );
      } else {
        await _trackLocalCommit(() async {
          final index = tunnels.indexOf(tunnel);
          if (index < 0) return;
          tunnels.removeAt(index);
          try {
            await _persist();
          } catch (_) {
            tunnels.insert(index, tunnel);
            rethrow;
          }
        });
      }
      portStatuses.remove(id);
      _allocatedMetricsPorts.remove(id);
      _lastSeenCounts.remove(id);
      _lastSeenSuccess.remove(id);
      _metricsLive.remove(id);
      if (_selectedLogTunnelId == id) _selectedLogTunnelId = null;
      notifyListeners();
    } finally {
      _mutatingTunnelIds.remove(id);
    }
  }

  Future<PortStatus> inspectPort(int port) =>
      portMonitor.inspect(port).timeout(monitorRequestLimits.total);

  Future<void> _runMonitorTask(
    TunnelModel tunnel,
    int? runId,
    String kind,
    Future<void> Function(RequestCancellation) action,
  ) async {
    final key = (tunnel.id, runId, kind);
    if (_disposed || _monitorTasks.containsKey(key)) return;
    final cancellation = RequestCancellation();
    _monitorTasks[key] = cancellation;
    // 同一轮次的同类任务去重。名额用完后按到达顺序交接，避免后面的隧道一直被略过。
    if (_runningMonitors >= 4) {
      final waiter = Completer<bool>();
      _monitorWaiters.add(waiter);
      final detach = cancellation.listen(() {
        if (_monitorWaiters.remove(waiter)) waiter.complete(false);
      });
      final acquired = await waiter.future;
      detach();
      if (!acquired) {
        _monitorTasks.remove(key);
        return;
      }
    } else {
      _runningMonitors++;
    }
    Timer? timer;
    try {
      if (cancellation.isCancelled ||
          _disposed ||
          !identical(tunnelById(tunnel.id), tunnel) ||
          _activeRunId[tunnel.id] != runId) {
        return;
      }
      timer = Timer(monitorRequestLimits.total, cancellation.cancel);
      await action(cancellation);
    } finally {
      timer?.cancel();
      _monitorTasks.remove(key);
      if (_monitorWaiters.isEmpty) {
        _runningMonitors--;
      } else {
        final next = _monitorWaiters.first;
        _monitorWaiters.remove(next);
        next.complete(true);
      }
    }
  }

  void _cancelMonitoring(String id) {
    for (final entry in _monitorTasks.entries) {
      if (entry.key.$1 == id) entry.value.cancel();
    }
  }

  Future<void> _inspectOne(TunnelModel t) {
    final pending = _portInspections[t.id];
    if (pending != null) {
      return pending.then((_) async {
        if (!_disposed &&
            identical(tunnelById(t.id), t) &&
            portStatuses[t.id]?.port != activeTargetPort(t)) {
          await _inspectOne(t);
        }
      });
    }
    final runId = _activeRunId[t.id];
    late final Future<void> inspection;
    inspection =
        _runMonitorTask(t, runId, 'port', (cancellation) async {
          final port = activeTargetPort(t);
          // 即使底层命令没有响应，取消后也要立即归还巡检名额。
          final cancelled = Completer<PortStatus?>();
          final detach = cancellation.listen(() => cancelled.complete(null));
          PortStatus? status;
          try {
            status = await Future.any([
              portMonitor.inspect(port),
              cancelled.future,
            ]);
          } catch (_) {
            // 无法确认监听状态时，不能继续展示旧 PID 或允许释放旧进程。
          } finally {
            detach();
          }
          if (_disposed ||
              !identical(tunnelById(t.id), t) ||
              _activeRunId[t.id] != runId ||
              activeTargetPort(t) != port) {
            return;
          }
          if (cancellation.isCancelled || status == null) {
            if (portStatuses.remove(t.id) == null) return;
          } else {
            portStatuses[t.id] = status;
          }
          notifyListeners();
        }).whenComplete(() {
          if (identical(_portInspections[t.id], inspection)) {
            _portInspections.remove(t.id);
          }
        });
    _portInspections[t.id] = inspection;
    return inspection;
  }

  bool _isMonitoringRunCurrent(TunnelModel tunnel, int? runId, int port) =>
      !_disposed &&
      identical(tunnelById(tunnel.id), tunnel) &&
      tunnel.status == TunnelStatus.running &&
      _activeRunId[tunnel.id] == runId &&
      activeTargetPort(tunnel) == port;

  Future<void> probeTunnelLatency(TunnelModel t) async {
    if (t.status != TunnelStatus.running) return;
    final runId = _activeRunId[t.id];
    final port = activeTargetPort(t);
    if (!_isMonitoringRunCurrent(t, runId, port)) return;
    await _runMonitorTask(t, runId, 'latency', (cancellation) async {
      bool isCurrent() =>
          !cancellation.isCancelled && _isMonitoringRunCurrent(t, runId, port);
      final sw = Stopwatch()..start();
      try {
        await _monitorRequests.execute(
          'GET',
          Uri.parse('http://127.0.0.1:$port'),
          limits: monitorRequestLimits,
          headers: const {'User-Agent': 'EasyTunnel-Probe'},
          cancellation: cancellation,
          onChunk: (_) {},
        );
        sw.stop();
        if (!isCurrent()) return;
        final ms = (sw.elapsedMicroseconds / 1000.0).clamp(1.0, 9999.0);
        t.lastLatencyMs = ms;
        t.avgLatencyMs = t.avgLatencyMs == 0
            ? ms
            : (t.avgLatencyMs * 0.7 + ms * 0.3);
        t.lastActiveTime = _now();
        t.lastProbeAt = _now();
        t.lastProbeOk = true;
        notifyListeners();
      } catch (_) {
        if (!isCurrent()) return;
        t.lastProbeAt = _now();
        t.lastProbeOk = false;
        notifyListeners();
      }
    });
  }

  Future<void> inspectAllPorts() {
    final pending = _inspection;
    if (pending != null) return pending;
    final inspection = _inspectAllPorts();
    _inspection = inspection;
    return inspection.whenComplete(() {
      if (identical(_inspection, inspection)) _inspection = null;
    });
  }

  Future<void> _inspectAllPorts() async {
    // _runMonitorTask 统一限制并发，单个慢端口不应拦住后面的所有端口。
    await Future.wait(
      List<TunnelModel>.of(tunnels).map((t) async {
        if (_disposed) return;
        await _inspectOne(t);
        if (!_disposed &&
            identical(tunnelById(t.id), t) &&
            t.status == TunnelStatus.running) {
          unawaited(probeTunnelLatency(t));
          unawaited(pollTunnelMetrics(t));
        }
      }),
    );
  }

  Future<TunnelStats?> _fetchCloudflareStats(
    String url,
    RequestCancellation cancellation,
  ) async {
    try {
      final response = await _monitorRequests.execute(
        'GET',
        Uri.parse(url),
        limits: monitorRequestLimits,
        cancellation: cancellation,
      );
      if (response.statusCode == HttpStatus.ok) {
        return parseCloudflarePrometheusMetrics(utf8.decode(response.bytes));
      }
    } catch (_) {}
    return null;
  }

  Future<TunnelStats?> _fetchNgrokStats(
    String baseUrl, {
    String? expectedPublicUrl,
    int? expectedPort,
    required RequestCancellation cancellation,
  }) async {
    try {
      final tunnelsResp = await _monitorRequests.execute(
        'GET',
        Uri.parse('$baseUrl/api/tunnels'),
        limits: monitorRequestLimits,
        cancellation: cancellation,
      );
      if (tunnelsResp.statusCode != HttpStatus.ok) {
        return null;
      }
      final tunnelsBody = utf8.decode(tunnelsResp.bytes);
      final tunnelsJson = jsonDecode(tunnelsBody) as Map<String, dynamic>;

      Map<String, dynamic>? requestsJson;
      try {
        final reqsResp = await _monitorRequests.execute(
          'GET',
          Uri.parse('$baseUrl/api/requests/http'),
          limits: monitorRequestLimits,
          cancellation: cancellation,
        );
        if (reqsResp.statusCode == HttpStatus.ok) {
          final reqsBody = utf8.decode(reqsResp.bytes);
          requestsJson = jsonDecode(reqsBody) as Map<String, dynamic>;
        }
      } catch (_) {}

      return parseNgrokMetrics(
        tunnelsJson,
        requestsJson,
        expectedPublicUrl,
        expectedPort,
      );
    } catch (_) {}
    return null;
  }

  Future<void> pollTunnelMetrics(TunnelModel t) async {
    if (t.status != TunnelStatus.running) return;
    final runId = _activeRunId[t.id];
    final port = activeTargetPort(t);
    final metricsUrl = t.metricsUrl;
    final publicUrl = t.publicUrl;
    final providerName = _activeConfigurations[t.id]?.provider ?? t.provider;
    if (!_isMonitoringRunCurrent(t, runId, port)) return;
    await _runMonitorTask(t, runId, 'metrics', (cancellation) async {
      bool isCurrent() =>
          !cancellation.isCancelled &&
          _isMonitoringRunCurrent(t, runId, port) &&
          t.publicUrl == publicUrl;
      if (!isCurrent()) return;

      TunnelStats? stats;
      try {
        if (providerName == 'cloudflare') {
          // 每条 Cloudflare 隧道已分配独立的 --metrics 端口；仅查询其专属地址，避免多条隧道串读统计。
          final endpoints = <String>[
            if (t.metricsUrl != null && t.metricsUrl!.isNotEmpty)
              t.metricsUrl!
            else
              'http://127.0.0.1:${settings.metricsPort}/metrics',
          ];
          for (final url in endpoints) {
            stats = await _fetchCloudflareStats(url, cancellation);
            if (!isCurrent() || t.metricsUrl != metricsUrl) return;
            if (stats != null) {
              t.metricsUrl = url;
              break;
            }
          }
        } else if (providerName == 'ngrok') {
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
              if (fallback != t.metricsUrl &&
                  !claimedByOthers.contains(fallback))
                fallback,
          ];
          for (final base in endpoints) {
            stats = await _fetchNgrokStats(
              base,
              expectedPublicUrl: publicUrl,
              expectedPort: port,
              cancellation: cancellation,
            );
            if (!isCurrent() || t.metricsUrl != metricsUrl) return;
            if (stats != null) {
              t.metricsUrl = base;
              break;
            }
          }
        }
      } catch (_) {
        return;
      }
      if (stats == null || !isCurrent()) return;

      try {
        _applyStats(t, stats);
      } on FormatException {
        return;
      }
      _metricsLive.add(t.id);
      notifyListeners();
    });
  }

  /// 用一次采集结果更新隧道计数，并把新增的增量记入对应时间段。
  ///
  /// 穿透进程的 metrics 是累计值，进程重启后会归零，因此这里按增量方式
  /// 记入当前分钟/小时/天，避免一整天的流量堆进同一根柱子。
  void _applyStats(TunnelModel t, TunnelStats stats) {
    if (stats.totalRequests < 0 ||
        stats.successCount < 0 ||
        stats.successCount > stats.totalRequests ||
        stats.errorCount < 0 ||
        (stats.avgLatencyMs != null && !stats.avgLatencyMs!.isFinite)) {
      throw const FormatException('指标计数无效');
    }
    final lastTotal = _lastSeenCounts[t.id];
    final lastSuccess = _lastSeenSuccess[t.id] ?? 0;
    final total = stats.totalRequests;
    final restarted = lastTotal != null && total < lastTotal;

    final delta = lastTotal == null || restarted ? total : total - lastTotal;
    if (delta > 0) {
      final successDelta = lastTotal == null || restarted
          ? stats.successCount
          : (stats.successCount - lastSuccess).clamp(0, delta);
      usage.add(delta, success: successDelta, at: _now());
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

  int _dockerGeneration = 0;

  Future<void> refreshDocker() async {
    if (_disposed) return;
    final generation = ++_dockerGeneration;
    final containers = await docker.listContainers();
    if (_disposed || generation != _dockerGeneration) return;
    dockerContainers = containers;
    notifyListeners();
  }

  String _resolveToken(TunnelModel t) {
    if (t.token != null && t.token!.isNotEmpty) return t.token!;
    return t.provider == 'cloudflare'
        ? settings.cloudflareToken
        : settings.ngrokToken;
  }

  void _appendLog(TunnelModel t, String line) {
    line = safeUserError(
      line,
      secrets: [
        settings.cloudflareApiToken,
        settings.cloudflareToken,
        settings.ngrokToken,
        t.token ?? '',
        _activeConfigurations[t.id]?.token ?? '',
      ],
    );
    final metricsAddr = extractMetricsAddress(line);
    if (metricsAddr != null) {
      t.metricsUrl =
          (_activeConfigurations[t.id]?.provider ?? t.provider) == 'cloudflare'
          ? 'http://$metricsAddr/metrics'
          : 'http://$metricsAddr';
    }

    final lower = line.toLowerCase();
    final status = parseHttpAccessStatus(line);
    final isHttpAccess =
        (RegExp(
              r'\b(GET|POST|PUT|DELETE|PATCH|HEAD|OPTIONS)\s+/\S*',
              caseSensitive: false,
            ).hasMatch(line) ||
            status != null) &&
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
        t.avgLatencyMs = t.avgLatencyMs == 0
            ? ms
            : (t.avgLatencyMs * 0.7 + ms * 0.3);
      }

      final isSuccess = status != null && status >= 200 && status < 400;
      final isError = status != null && status >= 400;

      t.requestCount++;
      if (isSuccess) t.successCount++;
      if (isError) t.errorCount++;
      usage.add(1, success: isSuccess ? 1 : 0, at: DateTime.now());
      _persistUsage();
      _lastSeenCounts[t.id] = t.requestCount;
      _lastSeenSuccess[t.id] = t.successCount;
    }

    final important =
        line.contains('ERR') ||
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
    if (!isRetry) {
      _userActionVersions[id] = (_userActionVersions[id] ?? 0) + 1;
    }
    return _requestTunnelStart(id, isRetry: isRetry);
  }

  Future<void> _requestTunnelStart(String id, {required bool isRetry}) {
    if (_stoppingAll ||
        _mutatingTunnelIds.contains(id) ||
        _inFlightStops.containsKey(id)) {
      return Future<void>.value();
    }
    final inFlight = _inFlightStarts[id];
    if (inFlight != null) {
      return inFlight;
    }
    final current = tunnelById(id);
    if (current == null ||
        current.status == TunnelStatus.running ||
        current.status == TunnelStatus.starting ||
        current.processPid != null) {
      return Future<void>.value();
    }
    final future = _startTunnel(id, isRetry: isRetry);
    _inFlightStarts[id] = future;
    return future.whenComplete(() {
      if (identical(_inFlightStarts[id], future)) {
        _inFlightStarts.remove(id);
      }
      final current = tunnelById(id);
      if (_manualStop.contains(id) &&
          current != null &&
          current.processPid == null &&
          current.lastErrorStage == 'stop') {
        current.status = TunnelStatus.stopped;
        current.lastError = null;
        current.lastErrorCode = null;
        current.lastErrorStage = null;
        notifyListeners();
      }
      if (lastStopAllPendingStartIds.contains(id)) {
        lastStopAllPendingStartIds = List.unmodifiable(
          lastStopAllPendingStartIds.where(_inFlightStarts.containsKey),
        );
        final pid = _processes[id]?.pid ?? tunnelById(id)?.processPid;
        if (pid != null && !lastStopAllFailedPids.contains(pid)) {
          lastStopAllFailedPids = List.unmodifiable([
            ...lastStopAllFailedPids,
            pid,
          ]);
        }
        notifyListeners();
      }
    });
  }

  Future<void> _startTunnel(String id, {required bool isRetry}) async {
    if (_disposed ||
        _stoppingAll ||
        _mutatingTunnelIds.contains(id) ||
        settings.pendingCloudCleanups.any(
          (item) => item.expectedTunnelName != null && item.recordId == id,
        ) ||
        _inFlightStops.containsKey(id)) {
      return;
    }
    final t = tunnelById(id);
    if (t == null) return;
    if (t.provider == 'cloudflare' &&
        t.mode == 'custom' &&
        _hasPendingCloudflareRecovery(
          recordId: id,
          accountId: _cloudflareRecordAccount(t),
          tunnelId: t.cloudflareTunnelId,
          hostname: t.customDomain,
        )) {
      t.status = TunnelStatus.error;
      t.lastError = '该隧道有待核对的云端修改，请先核对恢复任务';
      t.lastErrorCode = 'cloud_operation_pending';
      t.lastErrorStage = 'start';
      notifyListeners();
      return;
    }
    if (t.status == TunnelStatus.running ||
        t.status == TunnelStatus.starting ||
        t.processPid != null) {
      return;
    }

    if (!t.hasSupportedEngine) {
      t.status = TunnelStatus.error;
      t.lastError = '不支持的隧道服务商或运行模式，请核对配置';
      t.lastErrorCode = 'unsupported_engine';
      t.lastErrorStage = 'start';
      notifyListeners();
      return;
    }
    _retryTimers.remove(id)?.cancel();
    _cancelMonitoring(id);
    final runId = ++_runSeq;
    _activeRunId[id] = runId;
    final stopGenAtStart = _stopAllGeneration;
    _cancelQuickRegistrationTimer(id);

    // 在任何 await 之前立即切换为 starting，防止双击或并发调用拉起重复子进程。
    t.status = TunnelStatus.starting;
    t.publicUrl = null;
    t.lastError = null;
    t.lastErrorCode = null;
    t.lastErrorStage = null;
    t.nextRetryAt = null;
    t.occupiedByTunnelName = null;
    t.isQueued = false;
    t.lastProbeAt = null;
    t.lastProbeOk = null;
    t.logs.clear();
    t.requestCount = 0;
    t.successCount = 0;
    t.errorCount = 0;
    t.avgLatencyMs = 0;
    t.lastLatencyMs = 0;
    t.lastActiveTime = null;
    t.metricsUrl = null;
    _lastSeenCounts.remove(t.id);
    _lastSeenSuccess.remove(t.id);
    _metricsLive.remove(t.id);
    if (!isRetry) {
      _manualStop.remove(id);
      _retryCount[id] = 0;
    }

    bool isRunStale() =>
        _disposed ||
        _stoppingAll ||
        _stopAllGeneration != stopGenAtStart ||
        _mutatingTunnelIds.contains(id) ||
        _activeRunId[id] != runId ||
        _timedOutRunIds.contains(runId) ||
        _manualStop.contains(id) ||
        tunnelById(id) == null;

    final initialization = _initializationFuture;
    if (initialization != null) {
      notifyListeners();
      try {
        await initialization;
      } catch (error) {
        if (!isRunStale()) {
          t.status = TunnelStatus.error;
          t.lastErrorCode = TunnelErrorCode.process;
          t.lastErrorStage = 'initialization';
          t.lastError = '应用初始化失败，${describeError(error)}';
          notifyListeners();
        }
        return;
      }
      if (isRunStale()) return;
    }

    final isCfQuick = t.provider == 'cloudflare' && t.mode == 'quick';
    final cooldownGenerationAtStart = _quickCooldownGeneration;
    var acquiredQuickSlot = false;
    String? acquiredNgrokKey;

    void releasePreStartLocks() {
      if (!_processes.containsKey(id) && tunnelById(id)?.processPid == null) {
        _releaseActiveConfiguration(id, runId);
      }
      if (acquiredNgrokKey != null) {
        _releaseNgrokReservation(id, runId);
        acquiredNgrokKey = null;
      }
      if (acquiredQuickSlot) {
        acquiredQuickSlot = false;
        _releaseQuickProvisioningSlot(id, runId, triggerDrain: true);
      }
    }

    // 1. Cloudflare Quick Tunnel 串行排队与共享 429 冷却门控
    if (isCfQuick) {
      if (_quickQueuePaused) {
        t.status = TunnelStatus.error;
        t.lastErrorCode = TunnelErrorCode.cfQuick429;
        t.lastErrorStage = 'cooldown';
        t.nextRetryAt = _quickCooldownUntil;
        t.lastError = 'Cloudflare 临时隧道连续触发 429 限流，自动排队已暂停。请稍后手动恢复或一键改用专属子域名。';
        notifyListeners();
        return;
      }
      if (isQuickCooldownActive || _quickActiveProvisioningId != null) {
        t.isQueued = true;
        if (isQuickCooldownActive) {
          t.nextRetryAt = _quickCooldownUntil;
          t.lastErrorCode = TunnelErrorCode.cfQuick429;
          t.lastErrorStage = 'cooldown';
          t.lastError = 'Cloudflare 临时隧道冷却中，将在冷却结束后自动排队申请';
        }
        _enqueueQuickTunnel(id, isRetry: isRetry);
        notifyListeners();
        return;
      }
      _quickActiveProvisioningId = id;
      _quickActiveProvisioningRunId = runId;
      acquiredQuickSlot = true;
      _startQuickProvisioningTimeout(id, runId);
    }

    // 2. 启动前凭据与 ngrok 本机出口冲突预检
    final resolvedToken = _resolveToken(t);
    if (t.provider == 'cloudflare' &&
        t.mode == 'custom' &&
        resolvedToken.isEmpty) {
      releasePreStartLocks();
      t.status = TunnelStatus.error;
      t.lastErrorCode = TunnelErrorCode.auth;
      t.lastErrorStage = 'precheck';
      t.lastError = '专属隧道需要 Cloudflare Token，请先在系统设置中配置';
      notifyListeners();
      return;
    }

    if (t.provider == 'ngrok') {
      final occupant = findLocalNgrokOccupant(
        mode: t.mode,
        customDomain: t.customDomain,
        token: resolvedToken,
        excludeTunnelId: id,
      );
      if (occupant != null) {
        t.status = TunnelStatus.error;
        t.lastErrorCode = TunnelErrorCode.ngrokLocalOccupied;
        t.lastErrorStage = 'precheck';
        t.occupiedByTunnelName = occupant.name;
        final endpointDesc =
            (t.mode == 'custom' &&
                t.customDomain != null &&
                t.customDomain!.trim().isNotEmpty)
            ? '域名 ${normalizePublicEndpoint(t.customDomain!)}'
            : '当前 ngrok 账号默认出口';
        t.lastError =
            '本机隧道「${occupant.name}」正在占用$endpointDesc。请先停止「${occupant.name}」，或指定独立 ngrok 域名 / 改用 Cloudflare 专属子域名。';
        notifyListeners();
        _notify('ngrok 出口被本机占用', '${t.name}: 与「${occupant.name}」冲突');
        return;
      }
      final ngrokKey = _ngrokReservationKey(t, resolvedToken);
      acquiredNgrokKey = ngrokKey;
      _ngrokReservations[ngrokKey] = (tunnelId: id, runId: runId);
      _activeNgrokKeyByTunnel[id] = ngrokKey;
    }

    final startConfiguration = t.copyWith(token: resolvedToken);
    _activeConfigurations[id] = startConfiguration;
    _configurationRunIds[id] = runId;

    notifyListeners();

    int? metricsPort;
    var processAttached = false;
    String? earlyReadyUrl;
    String? detectedQuickUrl;
    var quickConnectionRegistered = false;
    String? detectedErrorCode;
    String? detectedErrorStage;
    String? detectedErrorMessage;
    int? detectedRetryAfter;
    var sawTransientNetwork = false;

    void recordTerminalError({
      required String code,
      required String stage,
      required String message,
      String? notifyTitle,
      String? notifyBody,
    }) {
      final current = tunnelById(id);
      if (current == null) return;
      final firstDetection = detectedErrorCode == null;
      detectedErrorCode = code;
      detectedErrorStage = stage;
      detectedErrorMessage = message;
      earlyReadyUrl = null;
      _cancelQuickRegistrationTimer(id);
      current.status = TunnelStatus.error;
      current.publicUrl = null;
      current.lastErrorCode = code;
      current.lastErrorStage = stage;
      current.lastError = message;
      if (firstDetection && notifyTitle != null && notifyBody != null) {
        _notify(notifyTitle, notifyBody);
      }
    }

    void signalReady(String url) {
      final current = tunnelById(id);
      if (current == null ||
          isRunStale() ||
          detectedErrorCode != null ||
          current.status == TunnelStatus.error) {
        return;
      }
      final trimmed = url.trim();
      if (trimmed.isEmpty) return;
      if (processAttached) {
        _markRunning(
          current,
          trimmed,
          runId,
          cooldownGenerationAtStart: cooldownGenerationAtStart,
          stopGenAtStart: stopGenAtStart,
        );
      } else {
        earlyReadyUrl = trimmed;
      }
    }

    void recordQuickUrl(String url) {
      final current = tunnelById(id);
      if (current == null ||
          isRunStale() ||
          detectedErrorCode != null ||
          current.status == TunnelStatus.error) {
        return;
      }
      final trimmed = url.trim();
      if (trimmed.isEmpty) return;
      detectedQuickUrl = trimmed;
      current.publicUrl = trimmed;
      // Quick Tunnel 拿到临时公网地址即代表远端申请完成，可释放申请槽位给队内下一条；
      // 但需等待 Registered tunnel connection 确认数据通道建立后才标记为 running，
      // 同时启动独立的连接注册超时保护，避免永远停留在 starting。
      if (isCfQuick && acquiredQuickSlot) {
        acquiredQuickSlot = false;
        _releaseQuickProvisioningSlot(id, runId, triggerDrain: true);
      }
      if (quickConnectionRegistered) {
        signalReady(trimmed);
      } else {
        if (isCfQuick && !_quickRegistrationTimers.containsKey(id)) {
          _startQuickRegistrationTimeout(id, runId);
        }
        notifyListeners();
      }
    }

    try {
      final String exe;
      if (startConfiguration.provider == 'cloudflare') {
        exe = await deps.resolveCloudflared();
      } else {
        exe = await deps.resolveNgrok();
      }
      if (isRunStale() ||
          (isCfQuick &&
              (_quickActiveProvisioningId != id ||
                  _quickActiveProvisioningRunId != runId ||
                  isQuickCooldownActive ||
                  _quickQueuePaused))) {
        releasePreStartLocks();
        final current = tunnelById(id);
        if (current != null &&
            _activeRunId[id] == runId &&
            !_timedOutRunIds.contains(runId)) {
          current.status = TunnelStatus.stopped;
          current.processPid = null;
          current.publicUrl = null;
          current.isQueued = false;
          current.lastError = null;
          current.lastErrorCode = null;
          current.lastErrorStage = null;
        }
        notifyListeners();
        return;
      }

      if (startConfiguration.provider == 'cloudflare') {
        Set<int> reservedPorts() => {
          ..._allocatedMetricsPorts.values,
          startConfiguration.targetPort,
          for (final t in tunnels) t.targetPort,
          for (final active in _activeConfigurations.values) active.targetPort,
        };
        // 等待操作系统探测时可能有其他隧道启动，登记前再检查一次。
        do {
          metricsPort = await TunnelEngine.allocateFreeMetricsPort(
            preferredStart: settings.metricsPort,
            reserved: reservedPorts(),
          );
        } while (!isRunStale() && reservedPorts().contains(metricsPort));
        if (isRunStale() ||
            (isCfQuick &&
                (_quickActiveProvisioningId != id ||
                    _quickActiveProvisioningRunId != runId ||
                    isQuickCooldownActive ||
                    _quickQueuePaused))) {
          releasePreStartLocks();
          final current = tunnelById(id);
          if (current != null &&
              _activeRunId[id] == runId &&
              !_timedOutRunIds.contains(runId)) {
            current.status = TunnelStatus.stopped;
            current.processPid = null;
            current.isQueued = false;
            current.lastError = null;
            current.lastErrorCode = null;
            current.lastErrorStage = null;
          }
          notifyListeners();
          return;
        }
        _allocatedMetricsPorts[id] = metricsPort;
        final currentForMetrics = tunnelById(id);
        if (currentForMetrics != null) {
          currentForMetrics.metricsUrl =
              'http://127.0.0.1:$metricsPort/metrics';
        }
      }

      final liveBeforeLaunch = tunnelById(id);
      if (liveBeforeLaunch == null || isRunStale()) {
        if (_activeRunId[id] == runId) {
          _allocatedMetricsPorts.remove(id);
          _releaseActiveConfiguration(id, runId);
        }
        releasePreStartLocks();
        notifyListeners();
        return;
      }
      final effective = startConfiguration;

      final process = await engine.start(
        effective,
        cloudflaredPath: effective.provider == 'cloudflare'
            ? exe
            : deps.cloudflaredPath,
        ngrokPath: effective.provider == 'ngrok' ? exe : deps.ngrokPath,
        metricsPort: metricsPort,
        onLine: (line) {
          if (isRunStale()) return;
          final current = tunnelById(id);
          if (current == null) return;
          _appendLog(current, line);

          if (isCfQuick &&
              current.status != TunnelStatus.running &&
              isCloudflareQuickRateLimit(line)) {
            detectedRetryAfter =
                extractRetryAfterSeconds(line) ?? detectedRetryAfter;
            recordTerminalError(
              code: TunnelErrorCode.cfQuick429,
              stage: 'provisioning',
              message: 'Cloudflare 临时隧道申请触发 429 限流，已进入共享冷却队列，请稍后重试或一键改用专属子域名。',
            );
          } else if (effective.provider == 'ngrok' &&
              isNgrokEndpointOnlineError(line)) {
            recordTerminalError(
              code: TunnelErrorCode.ngrok334,
              stage: 'provisioning',
              message: '该 ngrok 公网地址已在其他进程或设备上线 (ERR_NGROK_334)，已停止自动重试。请关闭占用该地址的其他 ngrok 会话，或指定独立域名 / 改用 Cloudflare 专属子域名。',
              notifyTitle: 'ngrok 出口已被占用',
              notifyBody: '${current.name}: ERR_NGROK_334，已停止重试',
            );
          } else if (effective.provider == 'ngrok' &&
              isNgrokSessionLimitError(line)) {
            final limit = extractNgrokSessionLimit(line);
            final limitText = limit != null
                ? 'ngrok 账号并发代理会话数已达上限 (限制 $limit 个并发会话，ERR_NGROK_108)，已停止自动重试。请先关闭其他 ngrok 进程或在 ngrok 仪表盘断开旧会话。'
                : '已达到当前 ngrok 账号的并发代理会话上限 (ERR_NGROK_108)，已停止自动重试。请先关闭其他 ngrok 进程或在 ngrok 仪表盘断开旧会话。';
            recordTerminalError(
              code: TunnelErrorCode.ngrok108,
              stage: 'provisioning',
              message: limitText,
              notifyTitle: 'ngrok 会话超限',
              notifyBody: '${current.name}: ERR_NGROK_108，请先关闭其他 ngrok 会话',
            );
          } else if (looksLikeAuthError(line)) {
            recordTerminalError(
              code: TunnelErrorCode.auth,
              stage: 'auth',
              message: '认证失败，请检查 Token 配置是否正确或已过期',
              notifyTitle: '认证失败',
              notifyBody: '${current.name}: 请检查 Token 配置',
            );
          } else if (looksLikeParamError(line)) {
            recordTerminalError(
              code: TunnelErrorCode.param,
              stage: 'config',
              message: '隧道启动参数或域名配置无效，请检查自定义域名、端口与账号权限后重试',
            );
          } else if (looksLikeTransientNetworkError(line)) {
            sawTransientNetwork = true;
          }

          if (detectedErrorCode == null &&
              current.status != TunnelStatus.error) {
            final domain = effective.customDomain;
            if (isCfQuick) {
              if (isCloudflareConnectionRegistered(line)) {
                quickConnectionRegistered = true;
                if (detectedQuickUrl != null) {
                  signalReady(detectedQuickUrl!);
                }
              }
              final extracted = extractProviderPublicUrl(
                effective.provider,
                line,
                customDomain: domain,
              );
              if (extracted != null) {
                recordQuickUrl(extracted);
              }
            } else if (effective.provider == 'cloudflare' &&
                effective.mode == 'custom' &&
                domain != null &&
                domain.trim().isNotEmpty) {
              if (isCloudflareConnectionRegistered(line)) {
                signalReady('https://${normalizePublicEndpoint(domain)}');
              }
            } else {
              final extracted = extractProviderPublicUrl(
                effective.provider,
                line,
                customDomain: domain,
              );
              if (extracted != null) {
                signalReady(extracted);
              }
            }
          }
          notifyListeners();
        },
        onUrl: (url) {
          if (isRunStale()) return;
          if (isCfQuick) {
            recordQuickUrl(url);
          } else {
            signalReady(url);
          }
        },
      );

      // 即使本次上线已取消，已创建的进程仍须受管直至确认退出。
      _processes[id] = process;
      final liveAfterLaunch = tunnelById(id);
      if (liveAfterLaunch != null) {
        liveAfterLaunch.processPid = process.pid;
      }
      processAttached = true;
      unawaited(
        process.exitCode.then(
          (code) => _onProcessExit(
            id: id,
            process: process,
            runId: runId,
            stopGenAtStart: stopGenAtStart,
            code: code,
            getErrorCode: () => detectedErrorCode,
            getErrorStage: () => detectedErrorStage,
            getErrorMessage: () => detectedErrorMessage,
            getRetryAfter: () => detectedRetryAfter,
            sawTransientNetwork: () => sawTransientNetwork,
          ),
        ),
      );

      if (isRunStale() || liveAfterLaunch == null) {
        _cancelQuickRegistrationTimer(id);
        final stopped = await engine.stop(process.pid);
        final current = tunnelById(id);
        if (stopped) {
          if (identical(_processes[id], process)) {
            _processes.remove(id);
            if (identical(_activeConfigurations[id], startConfiguration)) {
              _releaseActiveConfiguration(id, runId);
              _allocatedMetricsPorts.remove(id);
            }
            releasePreStartLocks();
            _clearReportedStoppedPid(process.pid);
          }
          if (current != null && current.processPid == process.pid) {
            current.processPid = null;
            current.publicUrl = null;
            current.isQueued = false;
            current.nextRetryAt = null;
            if (!_timedOutRunIds.contains(runId) &&
                current.lastErrorStage != 'provisioning' &&
                current.lastErrorStage != 'registration') {
              current.status = TunnelStatus.stopped;
              current.lastError = null;
              current.lastErrorCode = null;
              current.lastErrorStage = null;
            }
          }
        } else if (identical(_processes[id], process) && current != null) {
          current.status = TunnelStatus.error;
          current.lastErrorCode = TunnelErrorCode.process;
          current.lastErrorStage = 'stop';
          current.lastError = '启动取消后无法终止进程 (PID ${process.pid})，请手动结束该进程';
        }
        notifyListeners();
        return;
      }

      if (earlyReadyUrl != null &&
          detectedErrorCode == null &&
          liveAfterLaunch.status != TunnelStatus.error) {
        _markRunning(
          liveAfterLaunch,
          earlyReadyUrl!,
          runId,
          cooldownGenerationAtStart: cooldownGenerationAtStart,
          stopGenAtStart: stopGenAtStart,
        );
      }
      notifyListeners();
    } catch (e) {
      releasePreStartLocks();
      if (_activeRunId[id] != runId || isRunStale()) return;
      _allocatedMetricsPorts.remove(id);
      _releaseActiveConfiguration(id, runId);
      _cancelQuickRegistrationTimer(id);
      final message = safeUserError(e, secrets: [resolvedToken]);
      final current = tunnelById(id);
      if (current != null) {
        current.status = TunnelStatus.error;
        current.publicUrl = null;
        current.lastErrorCode = TunnelErrorCode.process;
        current.lastErrorStage = 'launch';
        current.lastError = message;
        _notify('隧道启动失败', '${current.name}: $message');
      }
      notifyListeners();
    }
  }

  void _markRunning(
    TunnelModel t,
    String url,
    int runId, {
    int? cooldownGenerationAtStart,
    int? stopGenAtStart,
  }) {
    if (_disposed ||
        _stoppingAll ||
        (stopGenAtStart != null && _stopAllGeneration != stopGenAtStart) ||
        _timedOutRunIds.contains(runId) ||
        _activeRunId[t.id] != runId ||
        _manualStop.contains(t.id) ||
        t.processPid == null ||
        t.status == TunnelStatus.error ||
        t.lastErrorCode != null) {
      return;
    }
    final activeConfiguration = _activeConfigurations[t.id] ?? t;
    if (activeConfiguration.hasDedicatedCloudflareTunnel &&
        (activeConfiguration.customDomain ?? '').trim().isNotEmpty) {
      url =
          'https://${normalizePublicEndpoint(activeConfiguration.customDomain!)}';
    }
    _cancelQuickRegistrationTimer(t.id);
    if (t.status == TunnelStatus.running && t.publicUrl == url) return;
    t.status = TunnelStatus.running;
    t.publicUrl = url;
    t.isQueued = false;
    t.nextRetryAt = null;
    t.lastError = null;
    t.lastErrorCode = null;
    t.lastErrorStage = null;
    t.occupiedByTunnelName = null;
    _retryCount[t.id] = 0;
    eventsToday += 1;

    if (activeConfiguration.provider == 'cloudflare' &&
        activeConfiguration.mode == 'quick') {
      _clearQuickCooldown(
        resetStreak: true,
        persist: true,
        expectedGeneration: cooldownGenerationAtStart,
      );
      _releaseQuickProvisioningSlot(t.id, runId, triggerDrain: true);
    }

    _notify('隧道已上线', '${t.name}\n$url');
    notifyListeners();
    unawaited(probeTunnelLatency(t));
    unawaited(pollTunnelMetrics(t));
  }

  /// 重连退避：2s/4s/8s（public 以便测试覆写为 Duration.zero）。
  Duration retryDelay(int attempt) => Duration(seconds: 1 << attempt);

  void _clearReportedStoppedPid(int pid) {
    if (lastStopAllFailedPids.contains(pid)) {
      lastStopAllFailedPids = List.unmodifiable(
        lastStopAllFailedPids.where((value) => value != pid),
      );
    }
  }

  Future<void> _onProcessExit({
    required String id,
    required Process process,
    required int runId,
    required int stopGenAtStart,
    required int code,
    required String? Function() getErrorCode,
    required String? Function() getErrorStage,
    required String? Function() getErrorMessage,
    required int? Function() getRetryAfter,
    required bool Function() sawTransientNetwork,
  }) async {
    // 关键：在判定退出原因前先排空子进程 stdout/stderr，避免末尾 429 / 334 / 108 报错行丢失。
    await engine.waitForOutputDrain(process);
    if (_disposed) return;

    final t = tunnelById(id);
    final ownsProcess = identical(_processes[id], process);
    if (ownsProcess) {
      _processes.remove(id);
      _clearReportedStoppedPid(process.pid);
    }
    final wasTimedOut = _timedOutRunIds.remove(runId);
    if (_activeRunId[id] != runId) {
      if (ownsProcess) {
        _cancelQuickRegistrationTimer(id);
        _allocatedMetricsPorts.remove(id);
        _releaseNgrokReservation(id, runId);
        _releaseActiveConfiguration(id, runId);
        _cancelMonitoring(id);
        if (t != null && t.processPid == process.pid) {
          t.processPid = null;
          t.publicUrl = null;
          t.isQueued = false;
          t.nextRetryAt = null;
          if (!wasTimedOut) {
            t.status = TunnelStatus.stopped;
            t.lastError = null;
            t.lastErrorCode = null;
            t.lastErrorStage = null;
          }
        }
        notifyListeners();
      }
      _releaseQuickProvisioningSlot(id, runId, triggerDrain: true);
      return;
    }

    _cancelQuickRegistrationTimer(id);
    _allocatedMetricsPorts.remove(id);
    _releaseNgrokReservation(id, runId);
    _releaseActiveConfiguration(id, runId);
    _cancelMonitoring(id);
    _releaseQuickProvisioningSlot(id, runId, triggerDrain: false);

    if (t == null) {
      if (!_stoppingAll && _stopAllGeneration == stopGenAtStart) {
        _drainQuickQueue();
      }
      return;
    }
    if (t.processPid != null && t.processPid != process.pid) {
      return;
    }
    t.processPid = null;

    if (wasTimedOut) {
      // 超时终止失败后进程稍后自然退出：回收 PID，保持超时报错状态且不再触发自动重试。
      _activeRunId[id] = ++_runSeq;
      t.isQueued = false;
      t.nextRetryAt = null;
      t.publicUrl = null;
      notifyListeners();
      if (!_stoppingAll && _stopAllGeneration == stopGenAtStart) {
        _drainQuickQueue();
      }
      return;
    }

    if (_manualStop.contains(id) ||
        _stoppingAll ||
        _stopAllGeneration != stopGenAtStart) {
      t.status = TunnelStatus.stopped;
      t.publicUrl = null;
      t.isQueued = false;
      t.nextRetryAt = null;
      notifyListeners();
      if (!_stoppingAll && _stopAllGeneration == stopGenAtStart) {
        _drainQuickQueue();
      }
      return;
    }

    final errCode = getErrorCode() ?? t.lastErrorCode;

    // 1. Cloudflare Quick 429：进入共享指数冷却，并按 ID 去重放回队尾等待冷却到期自动恢复
    if (errCode == TunnelErrorCode.cfQuick429) {
      _enqueueQuickTunnel(id, isRetry: false);
      _enterQuickCooldown(retryAfterSeconds: getRetryAfter());
      t.status = TunnelStatus.error;
      t.publicUrl = null;
      t.isQueued = !_quickQueuePaused;
      t.lastErrorCode = TunnelErrorCode.cfQuick429;
      t.lastErrorStage = _quickQueuePaused
          ? 'cooldown'
          : (getErrorStage() ?? 'provisioning');
      t.nextRetryAt = _quickCooldownUntil;
      t.lastError = _quickQueuePaused
          ? 'Cloudflare 临时隧道连续触发 429 限流，自动排队已暂停。请稍后手动恢复或一键改用专属子域名。'
          : (getErrorMessage() ??
                'Cloudflare 临时隧道申请触发 429 限流，冷却期结束后将自动按序重试，或一键改用专属子域名。');
      notifyListeners();
      _notify('Cloudflare 临时隧道限流', '${t.name}: 触发 429，已进入冷却');
      return;
    }

    // 2. 确定性不可自动重试错误（334 / 108 / 本机占用 / 认证 / 参数）
    final isNonRetryable =
        errCode == TunnelErrorCode.ngrok334 ||
        errCode == TunnelErrorCode.ngrok108 ||
        errCode == TunnelErrorCode.ngrokLocalOccupied ||
        errCode == TunnelErrorCode.auth ||
        errCode == TunnelErrorCode.param;
    if (isNonRetryable) {
      t.status = TunnelStatus.error;
      t.publicUrl = null;
      t.isQueued = false;
      t.nextRetryAt = null;
      t.lastErrorCode = errCode;
      t.lastErrorStage = getErrorStage() ?? t.lastErrorStage ?? 'runtime';
      final msg = getErrorMessage();
      if (msg != null && msg.isNotEmpty) {
        t.lastError = msg;
      }
      notifyListeners();
      _drainQuickQueue();
      return;
    }

    // 3. 瞬时网络波动或意外进程退出：允许受限指数退避重试（最多 3 次）
    _drainQuickQueue();
    final attempt = (_retryCount[id] ?? 0) + 1;
    _retryCount[id] = attempt;
    if (attempt > 3) {
      t.status = TunnelStatus.error;
      t.publicUrl = null;
      t.nextRetryAt = null;
      t.lastErrorCode = sawTransientNetwork()
          ? TunnelErrorCode.network
          : TunnelErrorCode.process;
      t.lastErrorStage = 'runtime';
      t.lastError = '进程异常退出 (exit $code)，重试 3 次失败';
      notifyListeners();
      _notify('隧道异常退出', '${t.name}: exit code $code');
      return;
    }

    final delay = retryDelay(attempt);
    t.status = TunnelStatus.reconnecting;
    t.publicUrl = null;
    t.nextRetryAt = delay > Duration.zero ? _now().add(delay) : null;
    t.lastErrorCode = sawTransientNetwork()
        ? TunnelErrorCode.network
        : TunnelErrorCode.process;
    t.lastErrorStage = 'runtime';
    notifyListeners();
    _retryTimers[id]?.cancel();
    _retryTimers[id] = Timer(delay, () {
      _retryTimers.remove(id);
      if (_disposed ||
          _stoppingAll ||
          _stopAllGeneration != stopGenAtStart ||
          _manualStop.contains(id) ||
          _activeRunId[id] != runId) {
        return;
      }
      if (tunnelById(id)?.status == TunnelStatus.reconnecting) {
        _requestTunnelStart(id, isRetry: true);
      }
    });
  }

  Future<bool> stopTunnel(String id) {
    _userActionVersions[id] = (_userActionVersions[id] ?? 0) + 1;
    return _stopTunnel(id);
  }

  Future<bool> _stopTunnel(String id) {
    final pending = _inFlightStops[id];
    if (pending != null) return pending;
    final stopping = _performStopTunnel(id);
    _inFlightStops[id] = stopping;
    return stopping.whenComplete(() {
      if (identical(_inFlightStops[id], stopping)) {
        _inFlightStops.remove(id);
      }
    });
  }

  Future<bool> _performStopTunnel(String id) async {
    _manualStop.add(id);
    _cancelMonitoring(id);
    _retryTimers.remove(id)?.cancel();
    _cancelQuickRegistrationTimer(id);
    _retryCount[id] = 0;

    final t = tunnelById(id);
    final runAtStop = _activeRunId[id];
    final proc = _processes[id];
    final pid = proc?.pid ?? t?.processPid;
    if (pid == null && _inFlightStarts.containsKey(id)) {
      _activeRunId[id] = ++_runSeq;
      _removeFromQuickQueue(id);
      if (t != null) {
        t.publicUrl = null;
        t.nextRetryAt = null;
        t.lastErrorCode = TunnelErrorCode.process;
        t.lastErrorStage = 'stop';
        t.lastError = '启动已取消，正在等待进程启动任务结束';
      }
      notifyListeners();
      return false;
    }
    if (pid != null) {
      final stopped = await engine.stop(pid);
      if (!stopped) {
        // 停止失败时保留 PID、运行编号、进程句柄与本机出口预约，
        // 以便旧进程稍后自行退出时仍能正常收尾，且阻止重复启动/升级/删除。
        if (t != null) {
          t.status = TunnelStatus.error;
          t.lastErrorCode = TunnelErrorCode.process;
          t.lastErrorStage = 'stop';
          t.lastError = '无法终止隧道进程 (PID $pid)，请检查权限或手动结束';
        }
        notifyListeners();
        return false;
      }
    }

    if ((_processes[id] != null && !identical(_processes[id], proc)) ||
        (t != null && t.processPid != null && t.processPid != pid)) {
      if (t != null) {
        t.status = TunnelStatus.error;
        t.lastErrorCode = TunnelErrorCode.process;
        t.lastErrorStage = 'stop';
        t.lastError = '停止期间发现新的代理进程，已保留其 PID，请重新停止';
      }
      notifyListeners();
      return false;
    }
    final prevRunId = _activeRunId[id];
    if (prevRunId != null) {
      _timedOutRunIds.remove(prevRunId);
    }
    _activeRunId[id] = ++_runSeq;
    _removeFromQuickQueue(id);
    _releaseQuickProvisioningSlot(id, null, triggerDrain: !_stoppingAll);
    _releaseNgrokReservation(id, runAtStop);
    _releaseActiveConfiguration(id, runAtStop);
    _processes.remove(id);
    _allocatedMetricsPorts.remove(id);
    if (pid != null) _clearReportedStoppedPid(pid);
    if (t != null) {
      t.status = TunnelStatus.stopped;
      t.processPid = null;
      t.publicUrl = null;
      t.isQueued = false;
      t.nextRetryAt = null;
      t.occupiedByTunnelName = null;
      if (t.lastErrorStage == 'stop') {
        t.lastError = null;
        t.lastErrorCode = null;
        t.lastErrorStage = null;
      }
    }
    notifyListeners();
    return true;
  }

  Future<bool> releasePort(PortStatus expected) async {
    final pid = expected.pid;
    if (pid == null) return false;
    if (pid == _applicationPid || _activePids.contains(pid)) {
      _notify('端口仍由受管隧道使用', '请先停止对应隧道，再释放端口 ${expected.port}');
      return false;
    }
    Future<bool> stillOwned() async {
      try {
        final current = await inspectPort(expected.port);
        return current.inUse &&
            current.pid == pid &&
            !_activePids.contains(pid);
      } catch (_) {
        return false;
      }
    }

    if (!await stillOwned()) return false;
    final allowed = await portMonitor.canReleaseProcess(
      pid,
      managedBinDir: _managedBinDir,
      protectedPids: {_applicationPid, ..._activePids},
    );
    if (!allowed || _activePids.contains(pid)) return false;
    if (!await stillOwned()) return false;
    return portMonitor.killProcessTree(pid);
  }

  Future<void> killOccupant(String id) async {
    final tunnel = tunnelById(id);
    final status = portStatuses[id];
    if (tunnel == null || status == null || status.pid == null) return;
    if (status.port != activeTargetPort(tunnel)) {
      await _inspectOne(tunnel);
      return;
    }
    final ok = await releasePort(status);
    if (ok) {
      eventsToday += 1;
      _notify('端口已释放', '已终止 ${status.processName ?? '进程'} (PID ${status.pid})');
    }
    await _inspectOne(tunnel);
  }

  /// 停止所有隧道，返回最终残留 PID，并通过 lastStopAllPendingStartIds 报告未完成的启动。
  Future<List<int>> stopAll() {
    final inFlight = _inFlightStopAll;
    if (inFlight != null) return inFlight;
    final future = _stopAll();
    _inFlightStopAll = future;
    return future.whenComplete(() {
      if (identical(_inFlightStopAll, future)) _inFlightStopAll = null;
    });
  }

  Future<List<int>> _stopAll() async {
    _stopAllGeneration += 1;
    _stoppingAll = true;
    try {
      for (final t in tunnels) {
        _manualStop.add(t.id);
        _retryTimers.remove(t.id)?.cancel();
        _cancelQuickRegistrationTimer(t.id);
        t.isQueued = false;
        t.nextRetryAt = null;
      }
      for (final timer in _retryTimers.values) {
        timer.cancel();
      }
      _retryTimers.clear();
      for (final timer in _quickRegistrationTimers.values) {
        timer.cancel();
      }
      _quickRegistrationTimers.clear();
      _quickProvisioningTimer?.cancel();
      _quickProvisioningTimer = null;
      _quickQueue.clear();

      // 等待正在进行的启动任务和云端升级/迁移/编辑任务收尾，避免完成后反向自动启动。
      final pending = <Future<void>>[
        for (final f in _inFlightStarts.values) f.catchError((_) {}),
        for (final f in _inFlightMutations) f.catchError((_) {}),
      ];
      if (pending.isNotEmpty) {
        // Never let a slow dependency download or cloud API call block app exit indefinitely.
        await Future.wait(
          pending,
        ).timeout(const Duration(seconds: 5), onTimeout: () => const <void>[]);
      }

      // 升级/迁移可能替换了隧道 ID，等待后重新遍历当前 tunnels 列表并全部标记 manualStop。
      for (final t in List.of(tunnels)) {
        _manualStop.add(t.id);
        await _stopTunnel(t.id);
      }

      // 兜底检查已脱离 tunnels 列表但仍在 _processes 中的进程句柄。
      for (final entry in List.of(_processes.entries)) {
        await _stopTunnel(entry.key);
      }

      // 退出前兜底清理本软件受管目录内的残留孤儿进程，不误杀外部进程。
      await portMonitor.killOrphanTunnels(
        managedBinDir: _managedBinDir,
        excludePids: _activePids,
      );

      lastStopAllFailedPids = List.unmodifiable(_activePids);
      lastStopAllPendingStartIds = List.unmodifiable(_inFlightStarts.keys);
      if (lastStopAllFailedPids.isNotEmpty) {
        _notify(
          '部分隧道进程未能停止',
          '以下 PID 仍在运行，请检查权限或手动结束\n${lastStopAllFailedPids.join(', ')}',
        );
      }
      if (lastStopAllPendingStartIds.isNotEmpty) {
        _notify(
          '隧道启动取消尚未完成',
          '以下启动任务仍未结束\n${lastStopAllPendingStartIds.join(', ')}',
        );
      }
      notifyListeners();
      return lastStopAllFailedPids;
    } finally {
      _stoppingAll = false;
    }
  }

  Future<void> updateSettings(Map<String, dynamic> changes) =>
      _trackLocalCommit(() async {
        final candidate = AppSettings.fromJson({
          ...settings.toJson(),
          ...changes,
        }, strict: true);
        await storage.save(
          AppConfig(
            tunnels: tunnels,
            settings: candidate,
            pendingOperations: pendingOperations,
          ),
        );
        if (settings.cloudflareApiToken != candidate.cloudflareApiToken ||
            settings.cloudflareAccountId != candidate.cloudflareAccountId ||
            settings.cloudflareAuthMode != candidate.cloudflareAuthMode) {
          _cloudflareSyncGeneration++;
          _cloudflareListAccountId = null;
          _cloudflareListToken = null;
        }
        if (settings.updateChannel != candidate.updateChannel) {
          _updateCheckGeneration++;
          _inFlightUpdateCheck = null;
          isCheckingUpdate = false;
          updateResult = null;
          lastUpdateCheckAt = null;
        }
        settings = candidate;
        _savedSettings =
            jsonDecode(jsonEncode(candidate.toJson())) as Map<String, dynamic>;
        _restartInspectTimer();
        notifyListeners();
      });

  Future<void> saveSettings() {
    final submitted =
        jsonDecode(jsonEncode(settings.toJson())) as Map<String, dynamic>;
    final saved = _savedSettings;
    final changes = <String, dynamic>{};
    for (final entry in submitted.entries) {
      if (saved == null ||
          jsonEncode(saved[entry.key]) != jsonEncode(entry.value)) {
        changes[entry.key] = entry.value;
      }
    }
    if (saved != null) settings = AppSettings.fromJson(saved);
    return updateSettings(changes);
  }

  bool get hasUpdateAvailable => updateResult?.hasUpdate ?? false;
  String get currentVersion => updateService.currentVersion;
  String get currentVersionDisplay => UpdateService.appVersionDisplay;

  Future<UpdateCheckResult> checkForUpdates({bool manual = false}) async {
    final inFlight = _inFlightUpdateCheck;
    if (inFlight != null) return inFlight;
    final future = _checkForUpdatesImpl(manual: manual);
    _inFlightUpdateCheck = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlightUpdateCheck, future)) {
        _inFlightUpdateCheck = null;
      }
    }
  }

  Future<UpdateCheckResult> _checkForUpdatesImpl({required bool manual}) async {
    if (_disposed) {
      return UpdateCheckResult(
        status: UpdateCheckStatus.failed,
        currentVersion: currentVersion,
        latestVersion: currentVersion,
        channel: UpdateService.normalizeChannel(settings.updateChannel),
        channelLabel: UpdateService.channelLabel(settings.updateChannel),
        sourceLabel: '自动检测',
        errorMessage: '应用已退出',
      );
    }
    final generation = ++_updateCheckGeneration;
    final channel = UpdateService.normalizeChannel(settings.updateChannel);
    isCheckingUpdate = true;
    notifyListeners();
    UpdateCheckResult result;
    try {
      result = await updateService.checkForUpdate(channel: channel);
    } catch (error) {
      result = UpdateCheckResult(
        status: UpdateCheckStatus.failed,
        currentVersion: currentVersion,
        latestVersion: currentVersion,
        channel: channel,
        channelLabel: UpdateService.channelLabel(channel),
        sourceLabel: '自动检测',
        errorMessage: describeError(error),
      );
    }
    if (_disposed || generation != _updateCheckGeneration) {
      return result;
    }
    final previousResult = updateResult;
    if (previousResult != null &&
        (previousResult.latestVersion != result.latestVersion ||
            previousResult.downloadUrl != result.downloadUrl)) {
      downloadedUpdatePath = null;
      updateDownloadError = null;
      updateDownloadProgress = 0;
    }
    updateResult = result;
    lastUpdateCheckAt = _now();
    isCheckingUpdate = false;
    notifyListeners();
    if (manual && result.isFailed) {
      _notify('检查更新失败', result.errorMessage ?? '请检查网络连接后重试');
    }
    return result;
  }

  RequestCancellation? _updateDownloadCancellation;
  int _updateDownloadGeneration = 0;

  /// 在应用内下载更新安装包并校验 SHA256，结果通过 downloadedUpdatePath / updateDownloadError 反映。
  Future<String?> downloadUpdateInstaller() async {
    if (isDownloadingUpdate || isApplyingUpdate) return downloadedUpdatePath;
    final result = updateResult;
    if (result == null || !result.hasUpdate) {
      updateDownloadError = '当前没有可下载的新版本';
      notifyListeners();
      return null;
    }
    final generation = ++_updateDownloadGeneration;
    final cancellation = RequestCancellation();
    _updateDownloadCancellation?.cancel();
    _updateDownloadCancellation = cancellation;
    isDownloadingUpdate = true;
    updateDownloadError = null;
    downloadedUpdatePath = null;
    updateDownloadReceived = 0;
    updateDownloadTotal = result.fileSize ?? 0;
    updateDownloadProgress = 0;
    notifyListeners();

    var lastNotify = DateTime.fromMillisecondsSinceEpoch(0);
    try {
      final file = await updateService.downloadUpdatePackage(
        result,
        cancellation: cancellation,
        onProgress: (received, total) {
          updateDownloadReceived = received;
          if (total > 0) updateDownloadTotal = total;
          updateDownloadProgress = updateDownloadTotal > 0
              ? (received / updateDownloadTotal).clamp(0.0, 1.0)
              : 0;
          final now = DateTime.now();
          if (now.difference(lastNotify).inMilliseconds >= 90) {
            lastNotify = now;
            notifyListeners();
          }
        },
      );
      if (_disposed || generation != _updateDownloadGeneration || cancellation.isCancelled) {
        return null;
      }
      downloadedUpdatePath = file.path;
      updateDownloadProgress = 1.0;
      updateDownloadReceived = updateDownloadTotal;
      updateDownloadError = null;
      return file.path;
    } catch (error) {
      if (_disposed || generation != _updateDownloadGeneration) return null;
      downloadedUpdatePath = null;
      if (!cancellation.isCancelled) updateDownloadError = describeError(error);
      return null;
    } finally {
      if (generation == _updateDownloadGeneration) {
        isDownloadingUpdate = false;
        if (identical(_updateDownloadCancellation, cancellation)) {
          _updateDownloadCancellation = null;
        }
      }
      notifyListeners();
    }
  }

  void cancelUpdateDownload() {
    _updateDownloadGeneration++;
    _updateDownloadCancellation?.cancel();
    _updateDownloadCancellation = null;
    isDownloadingUpdate = false;
    updateDownloadProgress = 0;
    updateDownloadError = null;
    downloadedUpdatePath = null;
    notifyListeners();
  }

  /// 二次核验已下载安装包，停止隧道、保存统计后静默拉起安装器并退出当前进程以便替换。
  Future<void> applyDownloadedUpdateAndRestart({
    String? installDirectory,
    Future<void> Function(String path, List<String> args)? launcher,
    void Function()? onExit,
  }) async {
    if (isApplyingUpdate) return;
    final path = downloadedUpdatePath;
    final result = updateResult;
    final sha = result?.sha256;
    final size = result?.fileSize;
    if (path == null || sha == null || size == null) {
      throw StateError('请先下载并确认更新安装包');
    }
    await UpdateService.verifyInstallerPackage(
      path,
      expectedSha256: sha,
      expectedSize: size,
    );
    isApplyingUpdate = true;
    notifyListeners();
    try {
      final failedPids = await stopAll().timeout(applyStopTimeout);
      if (failedPids.isNotEmpty) {
        throw StateError(
          '仍有 ${failedPids.length} 个隧道进程未能停止（PID ${failedPids.join(', ')}），已取消自动更新，请重试',
        );
      }
      await flushUsageHistory();
      // 释放托盘、菜单和窗口原生句柄后再拉起安装器并退出，避免裸 exit(0)
      // 让 cnativeapi 静态单例析构顺序颠倒而触发访问冲突。
      final cleanup = beforeExitCleanup;
      if (cleanup != null) {
        try {
          await cleanup().timeout(
            beforeExitCleanupTimeout,
            onTimeout: () {},
          );
        } catch (_) {}
      }
      final target = installDirectory ?? File(Platform.resolvedExecutable).parent.path;
      final args = <String>['--silent', '--restart', '--target=$target'];
      final run = launcher ?? _launchDetachedInstaller;
      await run(path, args);
      final quit = onExit ?? _exitCurrentProcess;
      quit();
    } catch (_) {
      isApplyingUpdate = false;
      notifyListeners();
      rethrow;
    }
  }

  static Future<void> _launchDetachedInstaller(String path, List<String> args) async {
    await Process.start(path, args, mode: ProcessStartMode.detached);
  }

  static void _exitCurrentProcess() {
    exit(0);
  }

  Future<void> setUpdateChannel(String channel) async {
    final normalized = UpdateService.normalizeChannel(channel);
    if (settings.updateChannel == normalized) return;
    await updateSettings({'updateChannel': normalized});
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
    for (final timer in _pendingOperationTimers.values) {
      timer.cancel();
    }
    _pendingOperationTimers.clear();
    _updateCheckGeneration += 1;
    _updateDownloadCancellation?.cancel();
    _updateDownloadCancellation = null;
    _inFlightUpdateCheck = null;
    isCheckingUpdate = false;
    _inspectTimer?.cancel();
    _monitorRequests.close();
    updateService.close();
    if (!_dataReadIncomplete) deps.close();
    for (final api in _activeCredentialApis) {
      api.close();
    }
    for (final clients in _cloudOperationClients) {
      for (final api in clients) {
        api.close();
      }
    }
    for (final cancellation in _monitorTasks.values) {
      cancellation.cancel();
    }
    _dockerTimer?.cancel();
    _cloudSnapshotRetryTimer?.cancel();
    _cloudSnapshotRetryTimer = null;
    if (_cloudSnapshotRetryCompleter?.isCompleted == false) {
      _cloudSnapshotRetryCompleter!.complete();
    }
    _cloudSnapshotRetryCompleter = null;
    _cancelQuickCooldownTimers();
    _quickProvisioningTimer?.cancel();
    _quickProvisioningTimer = null;
    for (final timer in _retryTimers.values) {
      timer.cancel();
    }
    _retryTimers.clear();
    for (final timer in _quickRegistrationTimers.values) {
      timer.cancel();
    }
    _quickRegistrationTimers.clear();
    _timedOutRunIds.clear();
    _quickQueue.clear();
    _ngrokReservations.clear();
    _usageSavedAt = null;
    if (!_dataReadIncomplete) {
      unawaited(
        usage.saveTo(storage.usageHistoryFile).catchError((Object error) {
          _notify('请求统计保存失败', describeError(error));
        }),
      );
    }
    super.dispose();
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }
}
