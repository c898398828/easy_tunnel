import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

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

  const _ProvisionedAutoCfResult({
    required this.model,
    required this.accountId,
    required this.zoneId,
    required this.tunnelSummary,
  });
}

class TunnelProvider extends ChangeNotifier {
  final StorageService storage;
  final DependencyService deps;
  final PortMonitorService portMonitor;
  final DockerService docker;
  final TunnelEngine engine;
  final CloudflareApiService Function(String apiToken) _cfApiFactory;
  final void Function(String title, String body) _notify;
  final DateTime Function() _now;
  final Duration Function(int streak, {int? retryAfterSeconds})?
      _quickCooldownDuration;
  final int Function(int maxMs) _jitterMs;
  final String Function()? _autoSubdomainLabelGenerator;
  final Duration _quickProvisioningTimeout;

  static final Random _secureRandom = Random.secure();
  static const String _subdomainAlphabet =
      'abcdefghijklmnopqrstuvwxyz0123456789';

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
    final matchedZone =
        cloudflareZones.where((z) => z.id == trimmedZoneId).firstOrNull;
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
  final Set<String> _manualStop = {};
  final Set<String> _mutatingTunnelIds = {};
  final Map<String, int> _retryCount = {};
  final Map<String, int> _activeRunId = {};
  final Map<String, Timer> _retryTimers = {};
  int _runSeq = 0;
  bool _stoppingAll = false;

  // ngrok 本机出口占用预约表：key -> tunnelId
  // key 形如 'default:<tokenFingerprint>' 或 'custom:<normalizedDomain>'
  final Map<String, String> _ngrokReservations = {};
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
          _subdomainAlphabet[_secureRandom.nextInt(_subdomainAlphabet.length)]);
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
    final effectiveToken =
        (token != null && token.trim().isNotEmpty) ? token.trim() : settings.ngrokToken;
    final key = (mode == 'custom' &&
            customDomain != null &&
            customDomain.trim().isNotEmpty)
        ? 'custom:${normalizePublicEndpoint(customDomain)}'
        : 'default:${_ngrokTokenFingerprint(effectiveToken)}';

    final reservedId = _ngrokReservations[key];
    if (reservedId != null && reservedId != excludeTunnelId) {
      final holder = tunnelById(reservedId);
      if (holder != null) return holder;
    }

    for (final other in tunnels) {
      if (other.id == excludeTunnelId) continue;
      if (other.provider != 'ngrok') continue;
      final isActive = other.status == TunnelStatus.starting ||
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

  void _releaseNgrokReservation(String tunnelId) {
    _ngrokReservations.removeWhere((_, ownerId) => ownerId == tunnelId);
    _activeNgrokKeyByTunnel.remove(tunnelId);
  }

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
    DateTime Function()? now,
    Duration Function(int streak, {int? retryAfterSeconds})?
        quickCooldownDuration,
    int Function(int maxMs)? jitterMs,
    String Function()? autoSubdomainLabelGenerator,
    Duration quickProvisioningTimeout = const Duration(seconds: 25),
  })  : portMonitor = portMonitor ?? PortMonitorService(),
        docker = docker ?? DockerService(),
        engine = engine ?? TunnelEngine(),
        _cfApiFactory = cloudflareApiFactory ?? _defaultCfApiFactory,
        _notify = notify ?? _noop,
        _now = now ?? DateTime.now,
        // ignore: prefer_initializing_formals
        _quickCooldownDuration = quickCooldownDuration,
        _jitterMs = jitterMs ?? _defaultJitterMs,
        // ignore: prefer_initializing_formals
        _autoSubdomainLabelGenerator = autoSubdomainLabelGenerator,
        // ignore: prefer_initializing_formals
        _quickProvisioningTimeout = quickProvisioningTimeout;

  static CloudflareApiService _defaultCfApiFactory(String apiToken) =>
      CloudflareApiService(apiToken: apiToken);

  static int _defaultJitterMs(int maxMs) =>
      maxMs <= 0 ? 0 : _secureRandom.nextInt(maxMs) + 1;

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
    settings.quickCooldownUntilIso = _quickCooldownUntil?.toIso8601String();
    settings.quickRateLimitStreak = _quickRateLimitStreak;
    settings.quickQueuePaused = _quickQueuePaused;
    unawaited(_persist().catchError((_) {}));
  }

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
      return _quickCooldownDuration(streak,
          retryAfterSeconds: retryAfterSeconds);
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
        qt.lastError =
            'Cloudflare 临时隧道连续触发 429 限流，自动排队已暂停。请稍后手动恢复或一键改用专属子域名。';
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
    final changed = _quickCooldownUntil != null ||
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
    await startTunnel(id, isRetry: false);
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

  Future<void> _handleQuickProvisioningTimeout(String id, int runId) async {
    if (_disposed) return;
    if (_quickActiveProvisioningId != id ||
        _quickActiveProvisioningRunId != runId) {
      return;
    }
    // 立即使该次超时运行失效，防止后续延迟回调覆盖状态或清除后续冷却
    if (_activeRunId[id] == runId) {
      _activeRunId[id] = ++_runSeq;
    }
    _releaseQuickProvisioningSlot(id, runId, triggerDrain: false);

    final t = tunnelById(id);
    final proc = _processes[id];
    final pid = proc?.pid ?? t?.processPid;
    var stopOk = true;
    if (pid != null) {
      stopOk = await engine.stop(pid);
    }
    if (_disposed) return;
    if (stopOk) {
      if (_processes[id]?.pid == pid) {
        _processes.remove(id);
      }
      _allocatedMetricsPorts.remove(id);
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
    } else if (t != null) {
      t.status = TunnelStatus.error;
      t.lastErrorCode = TunnelErrorCode.process;
      t.lastErrorStage = 'stop';
      t.lastError = '临时隧道申请超时且无法终止进程 (PID $pid)，请手动结束该进程';
    }
    notifyListeners();
    if (!_stoppingAll) {
      _drainQuickQueue();
    }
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
      final isPausedOrCooldownQueued = next.status == TunnelStatus.error &&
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
      unawaited(startTunnel(entry.id, isRetry: entry.isRetry));
      return;
    }
  }

  Future<void> init() async {
    final config = await storage.load();
    deviceId = await storage.loadOrCreateDeviceId();
    settings = config.settings;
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

      dnsWriteAttempted = true;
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
    } on CloudflareOrphanTunnelException catch (e) {
      await _recordOrphanTunnelCleanup(
        accountId: e.accountId,
        tunnelId: e.tunnelId,
        zoneId: zoneId,
        hostname: normalizedHost,
        reason: '创建 Tunnel 后获取 Token 且自动删除均失败: ${e.cause}',
      );
      rethrow;
    } catch (err) {
      if (addedModel != null) {
        tunnels.removeWhere((t) => t.id == addedModel!.id);
      }
      final definitiveReject = err is CloudflareApiException &&
          err.statusCode >= 400 &&
          err.statusCode < 500 &&
          err.statusCode != 408;
      if (createdTunnelId != null) {
        await _rollbackAutoCreatedResources(
          api: api,
          accountId: accountId,
          zoneId: zoneId,
          hostname: normalizedHost,
          tunnelId: createdTunnelId,
          dnsRecordId: (!allowOverwriteDns &&
                  createdDnsRecordId != null &&
                  createdDnsRecordId.isNotEmpty)
              ? createdDnsRecordId
              : null,
          verifyUnknownDnsByHost: !allowOverwriteDns &&
              dnsWriteAttempted &&
              !definitiveReject &&
              (createdDnsRecordId == null || createdDnsRecordId.isEmpty),
          reason: '自定义域名隧道创建失败回滚',
        );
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
        final cfName = attempt == 0
            ? buildManagedTunnelName(recordId)
            : '${buildManagedTunnelName(recordId)}-$attempt';

        try {
          final created = await api.createTunnel(
            accountId: accountId,
            name: cfName,
          );
          createdTunnelId = created.id;

          await api.bindTunnelRoute(
            accountId: accountId,
            tunnelId: created.id,
            hostname: candidateHost,
            localPort: targetPort,
            replaceAll: true,
          );

          // 3. 严格只新建 DNS CNAME（allowOverwrite: false, createOnly: true）
          dnsWriteAttempted = true;
          final dnsId = await api.upsertDnsCnameRecord(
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
              verifyUnknownDnsByHost: false,
              reason: '自动生成子域名并发冲突回滚',
            );
          }
          if (attempt + 1 < maxCandidates) {
            continue;
          }
          rethrow;
        } on CloudflareOrphanTunnelException catch (e) {
          await _recordOrphanTunnelCleanup(
            accountId: e.accountId,
            tunnelId: e.tunnelId,
            zoneId: trimmedZoneId,
            hostname: candidateHost,
            reason: '自动生成专属域名创建 Tunnel 后获取 Token 且自动删除均失败: ${e.cause}',
          );
          rethrow;
        } catch (err) {
          // 绝不盲目更换候选域名重试，仅安全回滚本次新建且归属匹配的云端资源。
          final definitiveReject = err is CloudflareApiException &&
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
              verifyUnknownDnsByHost: dnsWriteAttempted &&
                  !definitiveReject &&
                  (createdDnsRecordId == null || createdDnsRecordId.isEmpty),
              reason: '自动生成专属域名异常回滚: $err',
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
    tunnels.add(model);
    final hadSummary =
        cloudflareTunnels.any((ct) => ct.id == provisioned.tunnelSummary.id);
    if (!hadSummary) {
      cloudflareTunnels = [...cloudflareTunnels, provisioned.tunnelSummary];
    }
    try {
      await _persist();
    } catch (err) {
      tunnels.removeWhere((t) => t.id == model.id);
      if (!hadSummary) {
        cloudflareTunnels
            .removeWhere((ct) => ct.id == provisioned.tunnelSummary.id);
      }
      final api = _cfApiFactory(settings.cloudflareApiToken.trim());
      try {
        await _rollbackAutoCreatedResources(
          api: api,
          accountId: provisioned.accountId,
          zoneId: provisioned.zoneId,
          hostname: model.customDomain ?? '',
          tunnelId: model.cloudflareTunnelId!,
          dnsRecordId: model.dnsRecordId,
          verifyUnknownDnsByHost: model.dnsRecordId == null,
          reason: '自动生成专属域名本地写盘失败回滚: $err',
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

  Future<void> _rollbackAutoCreatedResources({
    required CloudflareApiService api,
    required String accountId,
    required String zoneId,
    required String hostname,
    required String tunnelId,
    required String? dnsRecordId,
    bool verifyUnknownDnsByHost = false,
    required String reason,
  }) async {
    cloudflareTunnels.removeWhere((ct) => ct.id == tunnelId);
    var dirty = false;

    if (dnsRecordId != null && dnsRecordId.isNotEmpty) {
      try {
        await api.deleteDnsRecordIfTargetsTunnel(
          zoneId: zoneId,
          recordId: dnsRecordId,
          expectedTunnelId: tunnelId,
          expectedHostname: hostname,
        );
      } catch (_) {
        settings.pendingCloudCleanups.add(PendingCloudCleanup(
          id: newId(),
          resourceType: 'dns',
          accountId: accountId,
          tunnelId: tunnelId,
          zoneId: zoneId,
          dnsRecordId: dnsRecordId,
          hostname: hostname,
          ownerDeviceId: deviceId,
          reason: reason,
          createdAt: _now().toIso8601String(),
        ));
        dirty = true;
      }
    } else if (verifyUnknownDnsByHost &&
        zoneId.isNotEmpty &&
        hostname.isNotEmpty) {
      // DNS 写入响应丢失/断线时，按目标 Tunnel 归属二次核对并清理，绝不按域名盲删他人记录。
      try {
        await api.deleteDnsRecordsIfTargetsTunnelByHost(
          zoneId: zoneId,
          hostname: hostname,
          expectedTunnelId: tunnelId,
        );
      } catch (_) {
        settings.pendingCloudCleanups.add(PendingCloudCleanup(
          id: newId(),
          resourceType: 'dns',
          status: 'needs_verification',
          accountId: accountId,
          tunnelId: tunnelId,
          zoneId: zoneId,
          dnsRecordId: null,
          hostname: hostname,
          ownerDeviceId: deviceId,
          reason: '$reason（DNS 写入结果未知，待核对）',
          createdAt: _now().toIso8601String(),
        ));
        dirty = true;
      }
    }

    try {
      await api.deleteTunnel(
        accountId: accountId,
        tunnelId: tunnelId,
        cascade: true,
      );
    } catch (_) {
      settings.pendingCloudCleanups.add(PendingCloudCleanup(
        id: newId(),
        resourceType: 'tunnel',
        accountId: accountId,
        tunnelId: tunnelId,
        zoneId: zoneId,
        hostname: hostname,
        ownerDeviceId: deviceId,
        reason: reason,
        createdAt: _now().toIso8601String(),
      ));
      dirty = true;
    }

    if (dirty) {
      try {
        await _persist();
      } catch (_) {}
      notifyListeners();
    }
  }

  Future<void> _recordOrphanTunnelCleanup({
    required String accountId,
    required String tunnelId,
    String? zoneId,
    String? hostname,
    required String reason,
  }) async {
    settings.pendingCloudCleanups.add(PendingCloudCleanup(
      id: newId(),
      resourceType: 'tunnel',
      status: 'cleanup_failed',
      accountId: accountId,
      tunnelId: tunnelId,
      zoneId: zoneId,
      hostname: hostname,
      ownerDeviceId: deviceId,
      reason: reason,
      createdAt: _now().toIso8601String(),
    ));
    try {
      await _persist();
    } catch (_) {}
    notifyListeners();
  }

  /// 对账并清理此前异常回滚失败遗留的云端资源，返回本次成功清理的条目数。
  Future<int> reconcilePendingCloudCleanups() async {
    if (isReconcilingCloudCleanups ||
        !canManageCloudflareApi ||
        settings.pendingCloudCleanups.isEmpty) {
      return 0;
    }
    isReconcilingCloudCleanups = true;
    notifyListeners();

    final api = _cfApiFactory(settings.cloudflareApiToken.trim());
    var cleaned = 0;
    final remaining = <PendingCloudCleanup>[];
    try {
      for (final item in List<PendingCloudCleanup>.from(
        settings.pendingCloudCleanups,
      )) {
        try {
          if (item.resourceType == 'dns') {
            final zoneId = item.zoneId?.trim() ?? '';
            final expectedTunnelId = item.tunnelId?.trim() ?? '';
            if (zoneId.isEmpty || expectedTunnelId.isEmpty) {
              remaining.add(item);
              continue;
            }
            if (item.dnsRecordId != null && item.dnsRecordId!.isNotEmpty) {
              await api.deleteDnsRecordIfTargetsTunnel(
                zoneId: zoneId,
                recordId: item.dnsRecordId!,
                expectedTunnelId: expectedTunnelId,
                expectedHostname: item.hostname,
              );
              cleaned++;
            } else if (item.hostname != null && item.hostname!.isNotEmpty) {
              await api.deleteDnsRecordsIfTargetsTunnelByHost(
                zoneId: zoneId,
                hostname: item.hostname!,
                expectedTunnelId: expectedTunnelId,
              );
              cleaned++;
            } else {
              remaining.add(item);
            }
          } else if (item.resourceType == 'tunnel') {
            final accountId = item.accountId?.trim() ?? '';
            final tunnelId = item.tunnelId?.trim() ?? '';
            if (accountId.isEmpty || tunnelId.isEmpty) {
              remaining.add(item);
              continue;
            }
            await api.deleteTunnel(
              accountId: accountId,
              tunnelId: tunnelId,
              cascade: true,
            );
            cleaned++;
          } else {
            remaining.add(item);
          }
        } catch (_) {
          remaining.add(item);
        }
      }
      settings.pendingCloudCleanups = remaining;
      await _persist();
      return cleaned;
    } finally {
      api.close();
      isReconcilingCloudCleanups = false;
      notifyListeners();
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
      if (domainChanged) {
        _validateZoneForCurrentAccount(
          zoneId: targetZoneId,
          accountId: settings.cloudflareAccountId.trim(),
          hostname: newDomain,
        );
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
      final stopped = await stopTunnel(next.id);
      if (stopped) {
        await startTunnel(next.id);
      }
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
    _validateZoneForCurrentAccount(
      zoneId: targetZoneId,
      accountId: settings.cloudflareAccountId.trim(),
      hostname: hostname,
    );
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
        final stopped = await stopTunnel(id);
        if (wasRunning && stopped) {
          unawaited(startTunnel(id));
        }
      }
    } on CloudflareOrphanTunnelException catch (e) {
      await _recordOrphanTunnelCleanup(
        accountId: e.accountId,
        tunnelId: e.tunnelId,
        zoneId: targetZoneId,
        hostname: hostname,
        reason: '迁移旧隧道创建新 Tunnel 后获取 Token 且自动删除均失败: ${e.cause}',
      );
      rethrow;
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

    _mutatingTunnelIds.add(id);
    try {
      final stopped = await stopTunnel(id);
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
            verifyUnknownDnsByHost: replaced.dnsRecordId == null,
            reason: reason,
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

      final snapshot = tunnels[oldIdx];
      final hadSummary = cloudflareTunnels
          .any((ct) => ct.id == provisioned.tunnelSummary.id);
      tunnels[oldIdx] = replaced;
      if (!hadSummary) {
        cloudflareTunnels = [...cloudflareTunnels, provisioned.tunnelSummary];
      }

      try {
        await _persist();
      } catch (err) {
        tunnels[oldIdx] = snapshot;
        if (!hadSummary) {
          cloudflareTunnels
              .removeWhere((ct) => ct.id == provisioned.tunnelSummary.id);
        }
        notifyListeners();
        await rollbackProvisioned('升级专属隧道本地写盘失败回滚: $err');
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
      notifyListeners();
      unawaited(_inspectOne(replaced));

      if (autoStart) {
        unawaited(startTunnel(replaced.id));
      }
      return replaced;
    } finally {
      _mutatingTunnelIds.remove(id);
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
    _validateZoneForCurrentAccount(
      zoneId: zoneId,
      accountId: accountId,
      hostname: hostname,
    );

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
    if (_mutatingTunnelIds.contains(id)) {
      throw Exception('该隧道正在执行其他变更操作，请稍候再试');
    }
    final t = tunnelById(id);
    _mutatingTunnelIds.add(id);
    try {
      final stopped = await stopTunnel(id);
      if (!stopped || t?.processPid != null) {
        throw Exception(
          '无法终止隧道进程${t?.processPid != null ? " (PID ${t!.processPid})" : ""}，已取消删除以防产生不受控的后台进程',
        );
      }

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
    } finally {
      _mutatingTunnelIds.remove(id);
    }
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
      t.lastActiveTime = _now();
      t.lastProbeAt = _now();
      t.lastProbeOk = true;
      notifyListeners();
    } catch (_) {
      sw.stop();
      t.lastProbeAt = _now();
      t.lastProbeOk = false;
      notifyListeners();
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
    if (_stoppingAll || _mutatingTunnelIds.contains(id)) {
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
    });
  }

  Future<void> _startTunnel(String id, {required bool isRetry}) async {
    if (_stoppingAll || _mutatingTunnelIds.contains(id)) return;
    final t = tunnelById(id);
    if (t == null) return;
    if (t.status == TunnelStatus.running ||
        t.status == TunnelStatus.starting ||
        t.processPid != null) {
      return;
    }

    _retryTimers.remove(id)?.cancel();
    final runId = ++_runSeq;
    _activeRunId[id] = runId;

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
    t.metricsUrl = null;
    _lastSeenCounts.remove(t.id);
    _lastSeenSuccess.remove(t.id);
    _metricsLive.remove(t.id);
    if (!isRetry) {
      _manualStop.remove(id);
      _retryCount[id] = 0;
    }

    final isCfQuick = t.provider == 'cloudflare' && t.mode == 'quick';
    final cooldownGenerationAtStart = _quickCooldownGeneration;
    var acquiredQuickSlot = false;
    String? acquiredNgrokKey;

    void releasePreStartLocks() {
      if (acquiredNgrokKey != null) {
        _releaseNgrokReservation(id);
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
        t.lastError =
            'Cloudflare 临时隧道连续触发 429 限流，自动排队已暂停。请稍后手动恢复或一键改用专属子域名。';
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
        final endpointDesc = (t.mode == 'custom' &&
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
      _ngrokReservations[ngrokKey] = id;
      _activeNgrokKeyByTunnel[id] = ngrokKey;
    }

    notifyListeners();

    bool isRunStale() =>
        _disposed ||
        _stoppingAll ||
        _mutatingTunnelIds.contains(id) ||
        _activeRunId[id] != runId ||
        _manualStop.contains(id) ||
        tunnelById(id) == null;

    if (!isRetry) {
      await portMonitor.killOrphanTunnels(
        port: t.targetPort,
        managedBinDir: _managedBinDir,
        excludePids: _activePids,
      );
      if (isRunStale()) {
        releasePreStartLocks();
        final current = tunnelById(id);
        if (current != null && _activeRunId[id] == runId) {
          current.status = TunnelStatus.stopped;
          current.processPid = null;
          current.publicUrl = null;
          current.isQueued = false;
        }
        notifyListeners();
        return;
      }
    }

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
      final firstDetection = detectedErrorCode == null;
      detectedErrorCode = code;
      detectedErrorStage = stage;
      detectedErrorMessage = message;
      earlyReadyUrl = null;
      t.status = TunnelStatus.error;
      t.publicUrl = null;
      t.lastErrorCode = code;
      t.lastErrorStage = stage;
      t.lastError = message;
      if (firstDetection && notifyTitle != null && notifyBody != null) {
        _notify(notifyTitle, notifyBody);
      }
    }

    void signalReady(String url) {
      if (isRunStale() ||
          detectedErrorCode != null ||
          t.status == TunnelStatus.error) {
        return;
      }
      final trimmed = url.trim();
      if (trimmed.isEmpty) return;
      if (processAttached) {
        _markRunning(
          t,
          trimmed,
          runId,
          cooldownGenerationAtStart: cooldownGenerationAtStart,
        );
      } else {
        earlyReadyUrl = trimmed;
      }
    }

    void recordQuickUrl(String url) {
      if (isRunStale() ||
          detectedErrorCode != null ||
          t.status == TunnelStatus.error) {
        return;
      }
      final trimmed = url.trim();
      if (trimmed.isEmpty) return;
      detectedQuickUrl = trimmed;
      t.publicUrl = trimmed;
      // Quick Tunnel 拿到临时公网地址即代表远端申请完成，可释放申请槽位给队内下一条；
      // 但需等待 Registered tunnel connection 确认数据通道建立后才标记为 running。
      if (isCfQuick && acquiredQuickSlot) {
        acquiredQuickSlot = false;
        _releaseQuickProvisioningSlot(id, runId, triggerDrain: true);
      }
      if (quickConnectionRegistered) {
        signalReady(trimmed);
      } else {
        notifyListeners();
      }
    }

    try {
      final String exe;
      if (t.provider == 'cloudflare') {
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
        if (current != null && _activeRunId[id] == runId) {
          current.status = TunnelStatus.stopped;
          current.processPid = null;
          current.publicUrl = null;
          current.isQueued = false;
        }
        notifyListeners();
        return;
      }

      if (t.provider == 'cloudflare') {
        metricsPort = await TunnelEngine.allocateFreeMetricsPort(
          preferredStart: settings.metricsPort,
          reserved: _allocatedMetricsPorts.values.toSet(),
        );
        if (isRunStale() ||
            (isCfQuick &&
                (_quickActiveProvisioningId != id ||
                    _quickActiveProvisioningRunId != runId ||
                    isQuickCooldownActive ||
                    _quickQueuePaused))) {
          releasePreStartLocks();
          final current = tunnelById(id);
          if (current != null && _activeRunId[id] == runId) {
            current.status = TunnelStatus.stopped;
            current.processPid = null;
            current.isQueued = false;
          }
          notifyListeners();
          return;
        }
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
          if (isRunStale()) return;
          _appendLog(t, line);

          if (isCfQuick &&
              t.status != TunnelStatus.running &&
              isCloudflareQuickRateLimit(line)) {
            detectedRetryAfter =
                extractRetryAfterSeconds(line) ?? detectedRetryAfter;
            recordTerminalError(
              code: TunnelErrorCode.cfQuick429,
              stage: 'provisioning',
              message:
                  'Cloudflare 临时隧道申请触发 429 限流，已进入共享冷却队列，请稍后重试或一键改用专属子域名。',
            );
          } else if (t.provider == 'ngrok' &&
              isNgrokEndpointOnlineError(line)) {
            recordTerminalError(
              code: TunnelErrorCode.ngrok334,
              stage: 'provisioning',
              message:
                  '该 ngrok 公网地址已在其他进程或设备上线 (ERR_NGROK_334)，已停止自动重试。请关闭占用该地址的其他 ngrok 会话，或指定独立域名 / 改用 Cloudflare 专属子域名。',
              notifyTitle: 'ngrok 出口已被占用',
              notifyBody: '${t.name}: ERR_NGROK_334，已停止重试',
            );
          } else if (t.provider == 'ngrok' && isNgrokSessionLimitError(line)) {
            final limit = extractNgrokSessionLimit(line);
            final limitText = limit != null
                ? 'ngrok 账号并发代理会话数已达上限 (限制 $limit 个并发会话，ERR_NGROK_108)，已停止自动重试。请先关闭其他 ngrok 进程或在 ngrok 仪表盘断开旧会话。'
                : '已达到当前 ngrok 账号的并发代理会话上限 (ERR_NGROK_108)，已停止自动重试。请先关闭其他 ngrok 进程或在 ngrok 仪表盘断开旧会话。';
            recordTerminalError(
              code: TunnelErrorCode.ngrok108,
              stage: 'provisioning',
              message: limitText,
              notifyTitle: 'ngrok 会话超限',
              notifyBody: '${t.name}: ERR_NGROK_108，请先关闭其他 ngrok 会话',
            );
          } else if (looksLikeAuthError(line)) {
            recordTerminalError(
              code: TunnelErrorCode.auth,
              stage: 'auth',
              message: '认证失败，请检查 Token 配置是否正确或已过期',
              notifyTitle: '认证失败',
              notifyBody: '${t.name}: 请检查 Token 配置',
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

          if (detectedErrorCode == null && t.status != TunnelStatus.error) {
            final domain = t.customDomain;
            if (isCfQuick) {
              if (isCloudflareConnectionRegistered(line)) {
                quickConnectionRegistered = true;
                if (detectedQuickUrl != null) {
                  signalReady(detectedQuickUrl!);
                }
              }
              final extracted = extractProviderPublicUrl(
                t.provider,
                line,
                customDomain: domain,
              );
              if (extracted != null) {
                recordQuickUrl(extracted);
              }
            } else if (t.provider == 'cloudflare' &&
                t.mode == 'custom' &&
                domain != null &&
                domain.trim().isNotEmpty) {
              if (isCloudflareConnectionRegistered(line)) {
                signalReady('https://${normalizePublicEndpoint(domain)}');
              }
            } else {
              final extracted = extractProviderPublicUrl(
                t.provider,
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

      if (isRunStale()) {
        _allocatedMetricsPorts.remove(id);
        releasePreStartLocks();
        await engine.stop(process.pid);
        final current = tunnelById(id);
        if (current != null && _activeRunId[id] == runId) {
          current.status = TunnelStatus.stopped;
          current.processPid = null;
          current.publicUrl = null;
          current.isQueued = false;
        }
        notifyListeners();
        return;
      }

      _processes[id] = process;
      t.processPid = process.pid;
      processAttached = true;

      unawaited(process.exitCode.then((code) => _onProcessExit(
            id: id,
            process: process,
            runId: runId,
            code: code,
            getErrorCode: () => detectedErrorCode,
            getErrorStage: () => detectedErrorStage,
            getErrorMessage: () => detectedErrorMessage,
            getRetryAfter: () => detectedRetryAfter,
            sawTransientNetwork: () => sawTransientNetwork,
          )));

      if (earlyReadyUrl != null &&
          detectedErrorCode == null &&
          t.status != TunnelStatus.error) {
        _markRunning(
          t,
          earlyReadyUrl!,
          runId,
          cooldownGenerationAtStart: cooldownGenerationAtStart,
        );
      }
      notifyListeners();
    } catch (e) {
      _allocatedMetricsPorts.remove(id);
      releasePreStartLocks();
      final message = resolvedToken.isEmpty
          ? '$e'
          : '$e'.replaceAll(resolvedToken, '****');
      t.status = TunnelStatus.error;
      t.publicUrl = null;
      t.lastErrorCode = TunnelErrorCode.process;
      t.lastErrorStage = 'launch';
      t.lastError = message;
      notifyListeners();
      _notify('隧道启动失败', '${t.name}: $message');
    }
  }

  void _markRunning(
    TunnelModel t,
    String url,
    int runId, {
    int? cooldownGenerationAtStart,
  }) {
    if (_disposed ||
        _activeRunId[t.id] != runId ||
        _manualStop.contains(t.id) ||
        t.processPid == null ||
        t.status == TunnelStatus.error ||
        t.lastErrorCode != null) {
      return;
    }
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

    if (t.provider == 'cloudflare' && t.mode == 'quick') {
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

  Future<void> _onProcessExit({
    required String id,
    required Process process,
    required int runId,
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
    if (_processes[id]?.pid == process.pid) {
      _processes.remove(id);
    }
    if (_activeRunId[id] != runId) {
      _releaseQuickProvisioningSlot(id, runId, triggerDrain: true);
      return;
    }

    _allocatedMetricsPorts.remove(id);
    _releaseNgrokReservation(id);
    _releaseQuickProvisioningSlot(id, runId, triggerDrain: false);

    if (t == null) {
      _drainQuickQueue();
      return;
    }
    if (t.processPid != null && t.processPid != process.pid) {
      return;
    }
    t.processPid = null;

    if (_manualStop.contains(id)) {
      t.status = TunnelStatus.stopped;
      t.publicUrl = null;
      t.isQueued = false;
      t.nextRetryAt = null;
      notifyListeners();
      _drainQuickQueue();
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
      t.lastErrorStage =
          _quickQueuePaused ? 'cooldown' : (getErrorStage() ?? 'provisioning');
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
    final isNonRetryable = errCode == TunnelErrorCode.ngrok334 ||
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
      if (_disposed || _manualStop.contains(id) || _activeRunId[id] != runId) {
        return;
      }
      if (tunnelById(id)?.status == TunnelStatus.reconnecting) {
        startTunnel(id, isRetry: true);
      }
    });
  }

  Future<bool> stopTunnel(String id) async {
    _manualStop.add(id);
    _retryTimers.remove(id)?.cancel();
    _retryCount[id] = 0;

    final t = tunnelById(id);
    final proc = _processes[id];
    final pid = proc?.pid ?? t?.processPid;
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

    _activeRunId[id] = ++_runSeq;
    _removeFromQuickQueue(id);
    _releaseQuickProvisioningSlot(id, null, triggerDrain: !_stoppingAll);
    _releaseNgrokReservation(id);
    _processes.remove(id);
    _allocatedMetricsPorts.remove(id);
    if (t != null) {
      t.status = TunnelStatus.stopped;
      t.processPid = null;
      t.publicUrl = null;
      t.isQueued = false;
      t.nextRetryAt = null;
      t.occupiedByTunnelName = null;
      // 仅清理本软件受管目录内、且不属于其他活跃隧道的孤儿进程。
      await portMonitor.killOrphanTunnels(
        port: t.targetPort,
        managedBinDir: _managedBinDir,
        excludePids: _activePids,
      );
    }
    notifyListeners();
    return true;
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
    _stoppingAll = true;
    try {
      for (final t in tunnels) {
        _manualStop.add(t.id);
        _retryTimers.remove(t.id)?.cancel();
      }
      _quickQueue.clear();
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
    } finally {
      _stoppingAll = false;
    }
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
    _cancelQuickCooldownTimers();
    _quickProvisioningTimer?.cancel();
    _quickProvisioningTimer = null;
    for (final timer in _retryTimers.values) {
      timer.cancel();
    }
    _retryTimers.clear();
    _quickQueue.clear();
    _ngrokReservations.clear();
    _usageSavedAt = null;
    unawaited(usage.saveTo(storage.usageHistoryFile));
    super.dispose();
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }
}
