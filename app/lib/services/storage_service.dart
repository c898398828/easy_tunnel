import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../models/tunnel_model.dart';
import '../models/pending_tunnel_operation.dart';
import 'stored_json.dart';
import 'usage_history_service.dart';
import 'safe_errors.dart';

import 'package:crypto/crypto.dart';

void _checkFields<T>(
  Map<String, dynamic> json,
  List<String> fields,
  String path, {
  bool required = false,
}) {
  for (final field in fields) {
    final value = json[field];
    if ((required || value != null) && value is! T) {
      throw FormatException('$path.$field 的类型必须为 $T');
    }
  }
}

int? _readCleanupPort(dynamic value, String path) {
  if (value == null) return null;
  if (value is! num ||
      !value.isFinite ||
      value % 1 != 0 ||
      value < 1 ||
      value > 65535) {
    throw FormatException('$path 必须为 1–65535 之间的整数');
  }
  return value.toInt();
}

class PendingCloudCleanup {
  final String id;
  final String resourceType; // 'tunnel' | 'dns' | 'dns_restore'
  final String
  status; // 'cleanup_failed' | 'needs_verification' | 'needs_manual_review'
  final String? accountId;
  final String? tunnelId;
  final String? recordId;
  final String? expectedTunnelName;
  final bool tunnelDeleted;
  // null 表示旧版未记录是否计划写入 DNS。
  final bool? dnsWritePlanned;
  final String? zoneId;
  final String? dnsRecordId;
  final String? hostname;
  final String? previousHostname;
  final String? ownerDeviceId;
  final int? targetPort;
  final String reason;
  final String createdAt;
  final List<Map<String, dynamic>> previousDnsRecords;
  final Map<String, dynamic>? previousTunnelConfiguration;
  final Map<String, dynamic>? writtenTunnelConfiguration;

  bool get requiresManualReview =>
      resourceType == 'dns_restore' ||
      (status != 'cleanup_failed' && status != 'needs_verification');

  bool get requiresRecovery =>
      requiresManualReview || expectedTunnelName != null;

  const PendingCloudCleanup({
    required this.id,
    required this.resourceType,
    this.status = 'cleanup_failed',
    this.accountId,
    this.tunnelId,
    this.recordId,
    this.expectedTunnelName,
    this.tunnelDeleted = false,
    this.dnsWritePlanned,
    this.zoneId,
    this.dnsRecordId,
    this.hostname,
    this.previousHostname,
    this.ownerDeviceId,
    this.targetPort,
    required this.reason,
    required this.createdAt,
    this.previousDnsRecords = const [],
    this.previousTunnelConfiguration,
    this.writtenTunnelConfiguration,
  });

  factory PendingCloudCleanup.fromJson(
    Map<String, dynamic> json, {
    bool strict = false,
    String path = 'settings.pendingCloudCleanups',
  }) {
    _checkFields<String>(json, [
      'id',
      'resourceType',
      'status',
      'accountId',
      'tunnelId',
      'recordId',
      'expectedTunnelName',
      'zoneId',
      'dnsRecordId',
      'hostname',
      'previousHostname',
      'ownerDeviceId',
      'reason',
      'createdAt',
    ], path);
    _checkFields<bool>(json, ['tunnelDeleted', 'dnsWritePlanned'], path);
    _checkFields<Map<String, dynamic>>(json, [
      'previousTunnelConfiguration',
      'writtenTunnelConfiguration',
    ], path);
    if (strict) {
      final cleanupId = json['id'];
      if (cleanupId is! String || cleanupId.trim().isEmpty) {
        throw FormatException('$path.id 必须为非空字符串');
      }
      if (!['tunnel', 'dns', 'dns_restore'].contains(json['resourceType'])) {
        throw FormatException('$path.resourceType 无效');
      }
      if (json['expectedTunnelName'] != null &&
          ((json['expectedTunnelName'] as String).trim().isEmpty ||
              json['recordId'] is! String ||
              (json['recordId'] as String).trim().isEmpty ||
              json['resourceType'] != 'tunnel')) {
        throw FormatException('$path 创建依据无效');
      }
      final records = json['previousDnsRecords'];
      if (json.containsKey('previousDnsRecords')) {
        if (records is! List) {
          throw FormatException('$path.previousDnsRecords 必须为数组');
        }
        for (var index = 0; index < records.length; index++) {
          if (records[index] is! Map<String, dynamic>) {
            throw FormatException('$path.previousDnsRecords[$index] 必须为对象');
          }
        }
      }
    }
    return PendingCloudCleanup(
      id: (json['id'] as String?) ?? '',
      resourceType: (json['resourceType'] as String?) ?? 'tunnel',
      status: (json['status'] as String?) ?? 'needs_manual_review',
      accountId: json['accountId'] as String?,
      tunnelId: json['tunnelId'] as String?,
      recordId: json['recordId'] as String?,
      expectedTunnelName: json['expectedTunnelName'] as String?,
      tunnelDeleted: json['tunnelDeleted'] == true,
      dnsWritePlanned: json['dnsWritePlanned'] as bool?,
      zoneId: json['zoneId'] as String?,
      dnsRecordId: json['dnsRecordId'] as String?,
      hostname: json['hostname'] as String?,
      previousHostname: json['previousHostname'] as String?,
      ownerDeviceId: json['ownerDeviceId'] as String?,
      targetPort: _readCleanupPort(json['targetPort'], '$path.targetPort'),
      reason: (json['reason'] as String?) ?? '',
      createdAt: (json['createdAt'] as String?) ?? '',
      previousDnsRecords: (json['previousDnsRecords'] as List? ?? [])
          .whereType<Map<String, dynamic>>()
          .toList(),
      previousTunnelConfiguration:
          json['previousTunnelConfiguration'] as Map<String, dynamic>?,
      writtenTunnelConfiguration:
          json['writtenTunnelConfiguration'] as Map<String, dynamic>?,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'resourceType': resourceType,
    'status': status,
    'accountId': accountId,
    'tunnelId': tunnelId,
    if (recordId != null) 'recordId': recordId,
    if (expectedTunnelName != null) 'expectedTunnelName': expectedTunnelName,
    if (tunnelDeleted) 'tunnelDeleted': true,
    if (dnsWritePlanned != null) 'dnsWritePlanned': dnsWritePlanned,
    'zoneId': zoneId,
    'dnsRecordId': dnsRecordId,
    'hostname': hostname,
    if (previousHostname != null) 'previousHostname': previousHostname,
    'ownerDeviceId': ownerDeviceId,
    if (targetPort != null) 'targetPort': targetPort,
    'reason': reason,
    'createdAt': createdAt,
    if (previousDnsRecords.isNotEmpty) 'previousDnsRecords': previousDnsRecords,
    if (previousTunnelConfiguration != null)
      'previousTunnelConfiguration': previousTunnelConfiguration,
    if (writtenTunnelConfiguration != null)
      'writtenTunnelConfiguration': writtenTunnelConfiguration,
  };

  PendingCloudCleanup copyWith({
    String? status,
    String? reason,
    String? tunnelId,
    bool? tunnelDeleted,
  }) => PendingCloudCleanup(
    id: id,
    resourceType: resourceType,
    status: status ?? this.status,
    accountId: accountId,
    tunnelId: tunnelId ?? this.tunnelId,
    recordId: recordId,
    expectedTunnelName: expectedTunnelName,
    tunnelDeleted: tunnelDeleted ?? this.tunnelDeleted,
    dnsWritePlanned: dnsWritePlanned,
    zoneId: zoneId,
    dnsRecordId: dnsRecordId,
    hostname: hostname,
    previousHostname: previousHostname,
    ownerDeviceId: ownerDeviceId,
    targetPort: targetPort,
    reason: reason ?? this.reason,
    createdAt: createdAt,
    previousDnsRecords: previousDnsRecords,
    previousTunnelConfiguration: previousTunnelConfiguration,
    writtenTunnelConfiguration: writtenTunnelConfiguration,
  );
}

class AppSettings {
  String cloudflareAuthMode; // 'api' | 'manual'
  String cloudflareToken;
  String cloudflareApiToken;
  String cloudflareAccountId;
  String cloudflareTunnelId;
  String ngrokToken;
  bool detailedLogs;
  bool launchAtStartup;
  bool closeToTray;
  bool autoCheckUpdates;
  String updateChannel; // 'stable' | 'rc' | 'beta'
  int metricsPort;
  int inspectIntervalSeconds;
  String? quickCooldownUntilIso;
  int quickRateLimitStreak;
  bool quickQueuePaused;
  List<PendingCloudCleanup> pendingCloudCleanups;

  AppSettings({
    this.cloudflareAuthMode = 'api',
    this.cloudflareToken = '',
    this.cloudflareApiToken = '',
    this.cloudflareAccountId = '',
    this.cloudflareTunnelId = '',
    this.ngrokToken = '',
    this.detailedLogs = true,
    this.launchAtStartup = false,
    this.closeToTray = true,
    this.autoCheckUpdates = true,
    this.updateChannel = 'stable',
    this.metricsPort = 20241,
    this.inspectIntervalSeconds = 6,
    this.quickCooldownUntilIso,
    this.quickRateLimitStreak = 0,
    this.quickQueuePaused = false,
    List<PendingCloudCleanup>? pendingCloudCleanups,
  }) : pendingCloudCleanups = pendingCloudCleanups ?? [];

  factory AppSettings.fromJson(
    Map<String, dynamic> json, {
    bool strict = false,
  }) {
    _checkFields<String>(json, [
      'cloudflareAuthMode',
      'cloudflareToken',
      'cloudflareApiToken',
      'cloudflareAccountId',
      'cloudflareTunnelId',
      'ngrokToken',
      'quickCooldownUntilIso',
    ], 'settings');
    _checkFields<bool>(json, [
      'detailedLogs',
      'launchAtStartup',
      'closeToTray',
      'autoCheckUpdates',
      'quickQueuePaused',
    ], 'settings');
    _checkFields<String>(json, ['updateChannel'], 'settings');
    _checkFields<int>(json, [
      'metricsPort',
      'inspectIntervalSeconds',
      'quickRateLimitStreak',
    ], 'settings');
    final cfToken = (json['cloudflareToken'] as String?) ?? '';
    final cfApiToken = (json['cloudflareApiToken'] as String?) ?? '';
    final rawMode = json['cloudflareAuthMode'] as String?;
    final inferredMode = (rawMode == 'api' || rawMode == 'manual')
        ? rawMode!
        : (cfApiToken.isEmpty && cfToken.isNotEmpty ? 'manual' : 'api');

    final cleanups = <PendingCloudCleanup>[];
    final rawCleanups = json['pendingCloudCleanups'];
    if (strict &&
        json.containsKey('pendingCloudCleanups') &&
        rawCleanups is! List) {
      throw const FormatException('settings.pendingCloudCleanups 必须为数组');
    }
    if (rawCleanups is List) {
      final cleanupIds = <String>{};
      for (var index = 0; index < rawCleanups.length; index++) {
        final item = rawCleanups[index];
        if (item is Map<String, dynamic>) {
          if (strict && !cleanupIds.add((item['id'] as String?) ?? '')) {
            throw FormatException(
              'settings.pendingCloudCleanups[$index].id 重复',
            );
          }
          cleanups.add(
            PendingCloudCleanup.fromJson(
              item,
              strict: strict,
              path: 'settings.pendingCloudCleanups[$index]',
            ),
          );
        } else if (strict) {
          throw FormatException('settings.pendingCloudCleanups[$index] 必须为对象');
        }
      }
    }

    final rawUpdateChannel = (json['updateChannel'] as String?) ?? 'stable';
    final updateChannel =
        const ['stable', 'rc', 'beta'].contains(rawUpdateChannel)
        ? rawUpdateChannel
        : 'stable';

    return AppSettings(
      cloudflareAuthMode: inferredMode,
      cloudflareToken: cfToken,
      cloudflareApiToken: cfApiToken,
      cloudflareAccountId: (json['cloudflareAccountId'] as String?) ?? '',
      cloudflareTunnelId: (json['cloudflareTunnelId'] as String?) ?? '',
      ngrokToken: (json['ngrokToken'] as String?) ?? '',
      detailedLogs: (json['detailedLogs'] as bool?) ?? true,
      launchAtStartup: (json['launchAtStartup'] as bool?) ?? false,
      closeToTray: (json['closeToTray'] as bool?) ?? true,
      autoCheckUpdates: (json['autoCheckUpdates'] as bool?) ?? true,
      updateChannel: updateChannel,
      metricsPort: (json['metricsPort'] as int?) ?? 20241,
      inspectIntervalSeconds: (json['inspectIntervalSeconds'] as int?) ?? 6,
      quickCooldownUntilIso: json['quickCooldownUntilIso'] as String?,
      quickRateLimitStreak: (json['quickRateLimitStreak'] as int?) ?? 0,
      quickQueuePaused: (json['quickQueuePaused'] as bool?) ?? false,
      pendingCloudCleanups: cleanups,
    );
  }

  Map<String, dynamic> toJson() => {
    'cloudflareAuthMode': cloudflareAuthMode,
    'cloudflareToken': cloudflareToken,
    'cloudflareApiToken': cloudflareApiToken,
    'cloudflareAccountId': cloudflareAccountId,
    'cloudflareTunnelId': cloudflareTunnelId,
    'ngrokToken': ngrokToken,
    'detailedLogs': detailedLogs,
    'launchAtStartup': launchAtStartup,
    'closeToTray': closeToTray,
    'autoCheckUpdates': autoCheckUpdates,
    'updateChannel': updateChannel,
    'metricsPort': metricsPort,
    'inspectIntervalSeconds': inspectIntervalSeconds,
    if (quickCooldownUntilIso != null && quickCooldownUntilIso!.isNotEmpty)
      'quickCooldownUntilIso': quickCooldownUntilIso,
    if (quickRateLimitStreak > 0) 'quickRateLimitStreak': quickRateLimitStreak,
    if (quickQueuePaused) 'quickQueuePaused': quickQueuePaused,
    if (pendingCloudCleanups.isNotEmpty)
      'pendingCloudCleanups': pendingCloudCleanups
          .map((c) => c.toJson())
          .toList(),
  };
}

class AppConfig {
  List<PendingTunnelOperation> pendingOperations;
  List<TunnelModel> tunnels;
  AppSettings settings;

  AppConfig({
    List<TunnelModel>? tunnels,
    AppSettings? settings,
    List<PendingTunnelOperation>? pendingOperations,
  }) : pendingOperations = pendingOperations ?? [],
       tunnels = tunnels ?? [],
       settings = settings ?? AppSettings();

  factory AppConfig.fromJson(Map<String, dynamic> json, {bool strict = false}) {
    final rawTunnels = json.containsKey('tunnels') ? json['tunnels'] : const [];
    if (rawTunnels is! List) {
      throw const FormatException('配置字段 tunnels 必须为数组');
    }
    final rawSettings = json.containsKey('settings')
        ? json['settings']
        : const <String, dynamic>{};
    if (rawSettings is! Map<String, dynamic>) {
      throw const FormatException('配置字段 settings 必须为对象');
    }

    final tunnels = <TunnelModel>[];
    final tunnelIds = <String>{};
    for (var index = 0; index < rawTunnels.length; index++) {
      final entry = rawTunnels[index];
      try {
        if (strict) {
          if (entry is! Map<String, dynamic>) {
            throw FormatException('tunnels[$index] 必须为对象');
          }
          _checkFields<String>(
            entry,
            ['id', 'name'],
            'tunnels[$index]',
            required: true,
          );
          _checkFields<int>(
            entry,
            ['targetPort'],
            'tunnels[$index]',
            required: true,
          );
          _readCleanupPort(entry['targetPort'], 'tunnels[$index].targetPort');
          final tunnelId = entry['id'] as String;
          if (tunnelId.trim().isEmpty ||
              tunnelId != tunnelId.trim() ||
              !tunnelIds.add(tunnelId)) {
            throw FormatException('tunnels[$index].id 为空或重复');
          }
          _checkFields<String>(entry, [
            'dockerContainerName',
            'provider',
            'mode',
            'customDomain',
            'token',
            'cloudflareTunnelId',
            'cloudflareTunnelName',
            'cloudflareAccountId',
            'zoneId',
            'dnsRecordId',
            'bindingMode',
            'ownerDeviceId',
            'status',
          ], 'tunnels[$index]');
          _checkFields<bool>(entry, [
            'managedByApp',
            'autoGeneratedDomain',
          ], 'tunnels[$index]');
        }
        final tunnel = TunnelModel.fromJson(entry as Map<String, dynamic>);
        if (strict && !tunnel.hasSupportedEngine) {
          throw FormatException('tunnels[$index] 的服务商或运行模式不受支持');
        }
        tunnels.add(tunnel);
      } catch (_) {
        if (strict) rethrow;
        // Skip malformed tunnel entries, keep the rest of the config.
      }
    }
    final operations = <PendingTunnelOperation>[];
    final rawOperations = json['pendingOperations'];
    if (strict &&
        json.containsKey('pendingOperations') &&
        rawOperations is! List) {
      throw const FormatException('pendingOperations 必须为数组');
    }
    if (rawOperations is List) {
      final ids = <String>{};
      final records = <String>{};
      for (var index = 0; index < rawOperations.length; index++) {
        try {
          final operation = PendingTunnelOperation.fromJson(
            rawOperations[index] as Map<String, dynamic>,
            path: 'pendingOperations[$index]',
          );
          if (strict &&
              (!ids.add(operation.id) ||
                  !records.add(operation.recordId) ||
                  tunnels.any((record) => record.id == operation.recordId))) {
            throw FormatException('pendingOperations[$index] 记录重复或仍可启动');
          }
          operations.add(operation);
        } on Object {
          if (strict) rethrow;
        }
      }
    }
    return AppConfig(
      pendingOperations: operations,
      tunnels: tunnels,
      settings: AppSettings.fromJson(rawSettings, strict: strict),
    );
  }

  Map<String, dynamic> toJson() => {
    if (pendingOperations.isNotEmpty)
      'pendingOperations': pendingOperations
          .map((operation) => operation.toJson())
          .toList(),
    'tunnels': tunnels.map((t) => t.toJson()).toList(),
    'settings': settings.toJson(),
  };
}

Directory getPreferredBaseDir({
  String? executablePath,
  String? appDataPath,
  void Function(Directory)? writeProbe,
}) => _InstallationData(
  executablePath ?? Platform.resolvedExecutable,
  appDataPath ?? Platform.environment['APPDATA'] ?? '.',
).preferredBase(writeProbe);

class _InstallationData {
  final Directory portable;
  final Directory appDataRoot;
  final Directory shared;
  final String id;
  late final Directory fallback = Directory(
    p.join(shared.path, 'installations', id),
  );
  late final File location = File(p.join(fallback.path, 'active-data'));
  late final String? recorded = _readLocation();
  late final Directory? previous = _previousBase();

  _InstallationData(String executablePath, String appDataPath)
    : portable = Directory(
        p.normalize(File(executablePath).absolute.parent.path),
      ),
      appDataRoot = Directory(p.normalize(p.absolute(appDataPath))),
      shared = Directory(p.join(appDataPath, 'EasyTunnel')),
      id = _installationId(executablePath);

  String _resolvedPath(String value) {
    var existing = p.normalize(p.absolute(value));
    final suffix = <String>[];
    while (FileSystemEntity.typeSync(existing) ==
        FileSystemEntityType.notFound) {
      final parent = p.dirname(existing);
      if (parent == existing) break;
      suffix.insert(0, p.basename(existing));
      existing = parent;
    }
    return p.normalize(
      p.joinAll([Directory(existing).resolveSymbolicLinksSync(), ...suffix]),
    );
  }

  void _checkPathWithin(String root, String target) {
    final resolved = _resolvedPath(target);
    if (!p.equals(root, resolved) && !p.isWithin(root, resolved)) {
      throw FileSystemException('自动数据目录指向安装范围之外，请修复后重试', target);
    }
  }

  void validatePaths() {
    final portableRoot = _resolvedPath(portable.path);
    final sharedRoot = p.join(_resolvedPath(appDataRoot.path), 'EasyTunnel');
    final fallbackRoot = p.join(sharedRoot, 'installations', id);
    _checkPathWithin(sharedRoot, shared.path);
    _checkPathWithin(fallbackRoot, fallback.path);
    for (final base in [portable, fallback]) {
      final root = base == portable ? portableRoot : fallbackRoot;
      for (final name in [
        'data',
        'data/config.json',
        'data/usage_history.json',
        'data/config.json.present',
        'data/usage_history.json.present',
      ]) {
        _checkPathWithin(root, p.join(base.path, name));
      }
    }
    for (final name in ['active-data', 'data-migration', 'active-data.lock']) {
      _checkPathWithin(fallbackRoot, p.join(fallback.path, name));
    }
  }

  File configIn(Directory base) =>
      File(p.join(base.path, 'data', 'config.json'));

  String? _readLocation() {
    final String value;
    try {
      value = location.readAsStringSync().trim();
    } on PathNotFoundException {
      return null;
    } on FormatException {
      throw FileSystemException('数据目录标记编码错误，请修复后重试', location.path);
    }
    if (!['portable', 'appdata'].contains(value)) {
      throw FileSystemException('数据目录标记无效，请修复后重试', location.path);
    }
    return value;
  }

  Directory? _previousBase() {
    if (recorded == 'appdata') return fallback;
    if (recorded == 'portable') return portable;
    final local = configIn(portable);
    final roaming = configIn(fallback);
    bool evidence(File config) {
      final presence = storedJsonPresenceFile(config);
      if (FileSystemEntity.typeSync(presence.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        if (!config.existsSync()) {
          throw FileSystemException('已有数据存在记录，但配置文件已丢失，请恢复原件后重试', config.path);
        }
        return true;
      }
      return config.existsSync();
    }

    final hasLocal = evidence(local);
    final hasRoaming = evidence(roaming);
    if (!hasRoaming) return hasLocal ? portable : null;
    if (hasLocal &&
        local.lastModifiedSync().isAfter(roaming.lastModifiedSync())) {
      return portable;
    }
    return fallback;
  }

  Directory preferredBase(void Function(Directory)? writeProbe) {
    validatePaths();
    if (previous == fallback) return fallback;
    try {
      (writeProbe ?? _probeWritableDirectory)(portable);
      return portable;
    } catch (_) {
      return fallback;
    }
  }

  Future<void> remember(Directory base) async {
    final name = base == fallback ? 'appdata' : 'portable';
    if (recorded != name) {
      await _replaceFile(location, utf8.encode(name));
    }
  }
}

void _probeWritableDirectory(Directory directory) {
  final data = Directory(p.join(directory.path, 'data'));
  for (final target in [directory, if (data.existsSync()) data]) {
    target.createTempSync('.easy_tunnel_write_test_').deleteSync();
  }
}

String _installationId(String executablePath) {
  final directory = File(executablePath).absolute.parent;
  var installationPath = p.normalize(directory.path);
  try {
    installationPath = p.normalize(directory.resolveSymbolicLinksSync());
  } catch (_) {}
  if (Platform.isWindows) installationPath = installationPath.toLowerCase();
  return const Uuid().v5(Namespace.url.value, installationPath);
}

Future<void> _replaceFile(File destination, List<int> bytes) async {
  await destination.parent.create(recursive: true);
  final temporary = File('${destination.path}.${const Uuid().v4()}.tmp');
  try {
    await temporary.writeAsBytes(bytes, flush: true);
    await temporary.rename(destination.path);
  } on FileSystemException {
    try {
      await temporary.delete();
    } catch (_) {}
    rethrow;
  }
}

Future<List<int>?> _readOptionalBytes(File file) async {
  try {
    return await file.readAsBytes();
  } on PathNotFoundException {
    return null;
  }
}

Future<void> _deleteFileIfPresent(File file) async {
  try {
    await file.delete();
  } on PathNotFoundException {
    // The destination did not exist before this migration.
  }
}

/// Keeps the old files until the configuration, history and directory marker commit.
class _DataMigration {
  final _InstallationData installation;
  late final Directory directory = Directory(
    p.join(installation.fallback.path, 'data-migration'),
  );
  late final File journal = File(p.join(directory.path, 'state.json'));
  _DataMigration(this.installation);

  Map<String, File> _targets(String base) {
    final destination = base == 'appdata'
        ? installation.fallback
        : installation.portable;
    final config = installation.configIn(destination);
    return {
      'history': File(p.join(config.parent.path, 'usage_history.json')),
      'config': config,
      'history_presence': storedJsonPresenceFile(
        File(p.join(config.parent.path, 'usage_history.json')),
      ),
      'config_presence': storedJsonPresenceFile(config),
      'location': installation.location,
    };
  }

  File _snapshot(String key, String suffix) =>
      File(p.join(directory.path, '$key.$suffix'));
  String _hash(List<int> bytes) => sha256.convert(bytes).toString();
  Never _invalid(String reason) =>
      throw FileSystemException('$reason，恢复材料已保留', journal.path);

  Future<void> _writeState(Map<String, dynamic> state) async {
    final pending = File(p.join(directory.path, 'state.next.json'));
    await pending.writeAsBytes(utf8.encode(jsonEncode(state)), flush: true);
    await pending.rename(journal.path);
  }

  void _validate(Map<String, dynamic> state) {
    if (!['portable', 'appdata'].contains(state['base']) ||
        state['committed'] is! bool ||
        state['files'] is! Map<String, dynamic> ||
        state['metadata'] is! Map<String, dynamic>) {
      _invalid('数据迁移记录格式错误');
    }
    final files = state['files'] as Map<String, dynamic>;
    if (!files.containsKey('location') ||
        files.keys.any(
          (key) => !_targets(state['base'] as String).containsKey(key),
        ) ||
        files.values.any((value) => value is! bool)) {
      _invalid('数据迁移文件范围无效');
    }
    if (state['version'] == 2) {
      if (state['id'] is! String ||
          !RegExp(
            r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
          ).hasMatch(state['id'] as String) ||
          ![
            'preparing',
            'prepared',
            'committed',
            'rolled_back',
          ].contains(state['phase']) ||
          (state['committed'] == true) != (state['phase'] == 'committed')) {
        _invalid('数据迁移阶段或身份无效');
      }
      final metadata = state['metadata'] as Map<String, dynamic>;
      if (metadata.length != files.length) _invalid('数据迁移元数据不完整');
      for (final entry in files.entries) {
        final info = metadata[entry.key];
        if (info is! Map<String, dynamic> ||
            info.keys.any(
              (key) =>
                  !['length', 'modified', 'sha256', 'newSha256'].contains(key),
            ) ||
            !info.containsKey('sha256') ||
            !info.containsKey('newSha256') ||
            !info.containsKey('modified') ||
            info['length'] is! int ||
            (info['length'] as int) < 0 ||
            ((entry.value as bool) &&
                (info['modified'] is! int || !_validHash(info['sha256']))) ||
            (!(entry.value as bool) &&
                (info['sha256'] != null ||
                    info['length'] != 0 ||
                    info['modified'] != null)) ||
            (info['newSha256'] != null && !_validHash(info['newSha256']))) {
          _invalid('数据迁移摘要或存在标志无效');
        }
        if (entry.key == 'location' && info['newSha256'] == null) {
          _invalid('目录标记缺少新内容摘要');
        }
        if (entry.value as bool) _modified(info);
      }
    } else if (state['version'] != null && state['version'] != 1) {
      _invalid('不支持的数据迁移版本');
    }
  }

  bool _validHash(dynamic value) =>
      value is String && RegExp(r'^[a-f0-9]{64}$').hasMatch(value);

  DateTime _modified(Map<String, dynamic> info) {
    if (info['modified'] is! int) _invalid('数据迁移时间无效');
    try {
      return DateTime.fromMicrosecondsSinceEpoch(info['modified'] as int);
    } on RangeError {
      _invalid('数据迁移时间超出范围');
    }
  }

  Future<void> _validateDirectory(Map<String, dynamic> state) async {
    final files = state['files'] as Map<String, dynamic>;
    final allowed = {'state.json', 'state.next.json'};
    for (final key in files.keys) {
      allowed.add('$key.old');
      allowed.add('$key.new');
    }
    await for (final entry in directory.list(followLinks: false)) {
      if (entry is! File || !allowed.contains(p.basename(entry.path))) {
        _invalid('数据迁移目录包含未知恢复材料');
      }
    }
    final pendingBytes = await _readOptionalBytes(
      File(p.join(directory.path, 'state.next.json')),
    );
    if (pendingBytes == null) return;
    final Map<String, dynamic> pending;
    try {
      pending = jsonDecode(utf8.decode(pendingBytes)) as Map<String, dynamic>;
    } on FormatException {
      _invalid('迁移准备日志无效');
    } on TypeError {
      _invalid('迁移准备日志结构无效');
    }
    _validate(pending);
    if (state['version'] != 2 ||
        pending['version'] != 2 ||
        state['id'] != pending['id'] ||
        state['base'] != pending['base'] ||
        (pending['files'] as Map).length != files.length) {
      _invalid('迁移准备日志属于其他事务');
    }
    for (final key in files.keys) {
      if (pending['files'][key] != files[key]) _invalid('迁移准备日志的文件标志冲突');
      for (final field in ['length', 'modified', 'sha256', 'newSha256']) {
        if (pending['metadata'][key][field] != state['metadata'][key][field]) {
          _invalid('迁移准备日志的元数据冲突');
        }
      }
    }
    final allowedPhases = switch (state['phase']) {
      'preparing' => {'preparing', 'prepared', 'rolled_back'},
      'prepared' => {'prepared', 'committed', 'rolled_back'},
      _ => {state['phase']},
    };
    if (!allowedPhases.contains(pending['phase'])) _invalid('迁移准备日志阶段冲突');
  }

  Future<Map<String, List<int>?>> _current(Map<String, dynamic> state) async {
    final result = <String, List<int>?>{};
    final targets = _targets(state['base'] as String);
    final metadata = state['metadata'] as Map<String, dynamic>;
    for (final key in (state['files'] as Map).keys.cast<String>()) {
      final current = await _readOptionalBytes(targets[key]!);
      final digest = current == null ? null : _hash(current);
      final info = metadata[key] as Map<String, dynamic>;
      final expected = state['phase'] == 'committed'
          ? [info['newSha256']]
          : state['phase'] == 'prepared'
          ? [info['sha256'], info['newSha256']]
          : [info['sha256']];
      if (!expected.contains(digest)) _invalid('目标文件已被外部修改');
      result[key] = current;
    }
    return result;
  }

  Future<void> _finish(Map<String, dynamic> state) async {
    await _validateDirectory(state);
    if (state['version'] == 2) {
      await _current(state);
      for (final entry in (state['files'] as Map<String, dynamic>).entries) {
        final info =
            (state['metadata'] as Map)[entry.key] as Map<String, dynamic>;
        final original = await _readOptionalBytes(_snapshot(entry.key, 'old'));
        final prepared = await _readOptionalBytes(_snapshot(entry.key, 'new'));
        if (original != null &&
            (!(entry.value as bool) ||
                original.length != info['length'] ||
                _hash(original) != info['sha256'])) {
          _invalid('残留原件与迁移记录不符');
        }
        if (prepared != null &&
            (info['newSha256'] == null ||
                _hash(prepared) != info['newSha256'])) {
          _invalid('残留准备文件与迁移记录不符');
        }
      }
    }
    await for (final entry in directory.list(followLinks: false)) {
      if (!p.equals(entry.path, journal.path)) await entry.delete();
    }
    await journal.delete();
    await directory.delete();
  }

  Future<void> _recoverLegacy(Map<String, dynamic> state) async {
    final files = state['files'] as Map<String, dynamic>;
    final metadata = state['metadata'] as Map<String, dynamic>;
    final targets = _targets(state['base'] as String);
    await _validateDirectory(state);
    for (final entry in files.entries) {
      if (!(entry.value as bool) &&
          await _snapshot(entry.key, 'old').exists()) {
        _invalid('旧版原件存在标志与恢复材料冲突');
      }
      final original = await _readOptionalBytes(_snapshot(entry.key, 'old'));
      if (original != null) {
        final info = metadata[entry.key];
        if (info is! Map<String, dynamic> ||
            info['length'] is! int ||
            original.length != info['length']) {
          _invalid('旧版残留原件长度不符');
        }
        _modified(info);
      }
      final current = await _readOptionalBytes(targets[entry.key]!);
      final snapshot = state['committed'] as bool
          ? await _readOptionalBytes(_snapshot(entry.key, 'new'))
          : entry.value as bool
          ? await _readOptionalBytes(_snapshot(entry.key, 'old'))
          : null;
      if ((entry.value as bool) && state['committed'] != true) {
        final info = metadata[entry.key];
        if (info is! Map<String, dynamic> ||
            snapshot == null ||
            snapshot.length != info['length']) {
          _invalid('旧版恢复原件不完整，需要人工核对');
        }
        final modified = _modified(info);
        if (current == null ||
            !(await targets[entry.key]!.lastModified()).isAtSameMomentAs(
              modified,
            )) {
          _invalid('旧版目标文件时间已变化，需要人工核对');
        }
      }
      if ((state['committed'] == true && snapshot == null) ||
          (snapshot == null
              ? current != null
              : current == null || _hash(snapshot) != _hash(current))) {
        _invalid('旧版迁移日志缺少可确认的摘要，需要人工核对');
      }
    }
    await _finish(state);
  }

  Future<void> recover() async {
    installation.validatePaths();
    var bytes = await _readOptionalBytes(journal);
    if (bytes == null) {
      if (await directory.exists()) {
        final next = File(p.join(directory.path, 'state.next.json'));
        bytes = await _readOptionalBytes(next);
        if (bytes == null) {
          if (!await directory.list().isEmpty) _invalid('迁移记录缺失，需要人工核对');
          await directory.delete();
        }
      }
      if (bytes == null) return;
    }
    final Map<String, dynamic> state;
    try {
      state = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
    } on FormatException {
      _invalid('数据迁移记录编码或语法错误');
    } on TypeError {
      _invalid('数据迁移记录结构错误');
    }
    _validate(state);
    if (!await journal.exists()) {
      if (state['version'] != 2 || state['phase'] != 'preparing') {
        _invalid('缺失主日志的事务阶段无法确认');
      }
      await _validateDirectory(state);
      await _current(state);
      await File(p.join(directory.path, 'state.next.json'))
          .rename(journal.path);
    }
    if (state['version'] != 2) {
      await _recoverLegacy(state);
      return;
    }
    await _validateDirectory(state);
    final current = await _current(state);
    if (['committed', 'rolled_back'].contains(state['phase'])) {
      await _finish(state);
      return;
    }
    final files = state['files'] as Map<String, dynamic>;
    final metadata = state['metadata'] as Map<String, dynamic>;
    final originals = <String, List<int>?>{};
    for (final entry in files.entries) {
      final info = metadata[entry.key] as Map<String, dynamic>;
      final original = await _readOptionalBytes(_snapshot(entry.key, 'old'));
      final prepared = await _readOptionalBytes(_snapshot(entry.key, 'new'));
      if (!(entry.value as bool) && original != null) _invalid('原件存在标志与恢复材料冲突');
      if (original != null &&
          (original.length != info['length'] ||
              _hash(original) != info['sha256'])) {
        _invalid('恢复原件摘要不符');
      }
      if (prepared != null && _hash(prepared) != info['newSha256']) {
        _invalid('新文件摘要不符');
      }
      if (state['phase'] == 'prepared' &&
          (((entry.value as bool) && original == null) ||
              (info['newSha256'] != null && prepared == null))) {
        _invalid('恢复材料不完整');
      }
      originals[entry.key] = state['phase'] == 'preparing'
          ? current[entry.key]
          : original;
    }
    final targets = _targets(state['base'] as String);
    for (final key in [
      'history',
      'config',
      'history_presence',
      'config_presence',
      'location',
    ]) {
      if (!files.containsKey(key)) continue;
      final original = originals[key];
      final existing = current[key];
      if (original == null) {
        if (existing != null) await _deleteFileIfPresent(targets[key]!);
      } else {
        if (existing == null || _hash(existing) != _hash(original)) {
          await _replaceFile(targets[key]!, original);
        }
        final modified = _modified(metadata[key] as Map<String, dynamic>);
        if (!(await targets[key]!.lastModified()).isAtSameMomentAs(modified)) {
          await targets[key]!.setLastModified(modified);
        }
      }
    }
    state['phase'] = 'rolled_back';
    await _writeState(state);
    await _finish(state);
  }

  Future<void> commit(
    Directory base,
    Map<String, List<int>?> replacements,
  ) async {
    final name = base == installation.fallback ? 'appdata' : 'portable';
    final targets = _targets(name);
    final files = <String, bool>{};
    final metadata = <String, Map<String, dynamic>>{};
    final originals = <String, List<int>?>{};
    for (final entry in replacements.entries) {
      final original = await _readOptionalBytes(targets[entry.key]!);
      originals[entry.key] = original;
      files[entry.key] = original != null;
      metadata[entry.key] = {
        'length': original?.length ?? 0,
        'modified': original == null
            ? null
            : (await targets[entry.key]!.lastModified()).microsecondsSinceEpoch,
        'sha256': original == null ? null : _hash(original),
        'newSha256': entry.value == null ? null : _hash(entry.value!),
      };
    }
    final state = <String, dynamic>{
      'version': 2,
      'id': const Uuid().v4(),
      'phase': 'preparing',
      'base': name,
      'files': files,
      'metadata': metadata,
      'committed': false,
    };
    try {
      await directory.create(recursive: true);
      await _writeState(state);
      for (final entry in replacements.entries) {
        final original = originals[entry.key];
        if (original != null) {
          await _snapshot(entry.key, 'old').writeAsBytes(original, flush: true);
          if (_hash(await _snapshot(entry.key, 'old').readAsBytes()) !=
              metadata[entry.key]!['sha256']) {
            _invalid('恢复副本写入校验失败');
          }
        }
        if (entry.value != null) {
          await _snapshot(
            entry.key,
            'new',
          ).writeAsBytes(entry.value!, flush: true);
          if (_hash(await _snapshot(entry.key, 'new').readAsBytes()) !=
              metadata[entry.key]!['newSha256']) {
            _invalid('准备文件写入校验失败');
          }
        }
      }
      state['phase'] = 'prepared';
      await _writeState(state);
      for (final entry in replacements.entries) {
        await _current(state);
        if (entry.value == null) {
          await _deleteFileIfPresent(targets[entry.key]!);
        } else {
          await _replaceFile(
            targets[entry.key]!,
            await _snapshot(entry.key, 'new').readAsBytes(),
          );
        }
      }
      state['committed'] = true;
      state['phase'] = 'committed';
      await _current(state);
      await _writeState(state);
    } catch (_) {
      await recover();
      rethrow;
    }
    await _finish(state);
  }
}

class StorageService {
  static final _deviceInitializations = <String, Future<String>>{};
  static final _installationInitializations = <String, Future<void>>{};
  final File file;
  final File _deviceFile;
  final _config = StoredJson<AppConfig>();

  StorageService(this.file, {File? deviceFile})
    : _deviceFile = deviceFile ?? File(p.join(file.parent.path, 'device.json'));

  /// 使用历史统计文件与配置同目录存放，随配置目录一起迁移。
  File get usageHistoryFile =>
      File(p.join(file.parent.path, 'usage_history.json'));

  /// 本机设备唯一标识文件（与便携配置分离，避免拷贝便携目录到另一台电脑后冲突）。
  File get deviceIdentityFile => _deviceFile;

  static File _defaultMachineDeviceFile(Directory fallbackDir) {
    final localAppData = Platform.environment['LOCALAPPDATA'];
    if (localAppData != null && localAppData.trim().isNotEmpty) {
      return File(p.join(localAppData, 'EasyTunnel', 'device.json'));
    }
    return File(p.join(fallbackDir.path, 'device.json'));
  }

  static Future<StorageService> create([String? customConfigPath]) async {
    if (customConfigPath != null && customConfigPath.isNotEmpty) {
      final f = File(customConfigPath);
      await f.parent.create(recursive: true);
      return StorageService(f);
    }

    return createForInstallation(
      executablePath: Platform.resolvedExecutable,
      appDataPath: Platform.environment['APPDATA'] ?? '.',
    );
  }

  static Future<StorageService> createForInstallation({
    required String executablePath,
    required String appDataPath,
    Future<Directory> Function()? legacyDirectoryProvider,
    File? deviceFile,
    void Function(Directory)? writeProbe,
  }) {
    final installation = _InstallationData(executablePath, appDataPath);
    final key = p.canonicalize(installation.fallback.path);
    final previousInitialization =
        _installationInitializations[key] ?? Future.value();
    final initializing = previousInitialization.then((_) async {
      installation.validatePaths();
      final pendingInstall = p.join(
        File(executablePath).absolute.parent.path,
        '.easy_tunnel_upgrade',
        'state.xml',
      );
      if (await FileSystemEntity.type(pendingInstall, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw FileSystemException('安装升级尚未完成，请重新运行对应版本安装器恢复', pendingInstall);
      }
      final lock = File('${installation.location.path}.lock');
      await lock.parent.create(recursive: true);
      final handle = await lock.open(mode: FileMode.append);
      try {
        await handle.lock(FileLock.blockingExclusive);
        final migration = _DataMigration(installation);
        await migration.recover();
        final baseDir = installation.preferredBase(writeProbe);
        final targetFile = installation.configIn(baseDir);
        await targetFile.parent.create(recursive: true);
        final storage = StorageService(
          targetFile,
          deviceFile:
              deviceFile ?? _defaultMachineDeviceFile(targetFile.parent),
        );
        final previous = installation.previous;
        var imported = false;
        if (previous != null && previous != baseDir) {
          imported = await storage._importData(
            installation.configIn(previous),
            migration,
            baseDir,
          );
        } else if (previous == null && installation.recorded == null) {
          imported = await storage._importLegacy(
            installation,
            legacyDirectoryProvider,
            migration,
            baseDir,
          );
        }
        if (!imported) await installation.remember(baseDir);
        return storage;
      } finally {
        await handle.close();
      }
    });
    final completed = initializing.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    _installationInitializations[key] = completed;
    return initializing.whenComplete(() {
      if (identical(_installationInitializations[key], completed)) {
        _installationInitializations.remove(key);
      }
    });
  }

  Future<bool> _importLegacy(
    _InstallationData installation,
    Future<Directory> Function()? legacyDirectoryProvider,
    _DataMigration migration,
    Directory baseDir,
  ) async {
    var source = installation.configIn(installation.shared);
    if (!await source.exists()) {
      try {
        final support =
            await (legacyDirectoryProvider ?? getApplicationSupportDirectory)();
        source = File(p.join(support.path, 'config.json'));
      } on Exception {
        throw FileSystemException('无法查询旧数据目录，请重试', installation.shared.path);
      }
    }
    if (!await source.exists()) return false;
    final owner = File(p.join(installation.shared.path, 'legacy-config-owner'));
    if (await _claimLegacyConfiguration(owner, installation.id)) {
      return _importData(source, migration, baseDir, legacy: true);
    }
    return false;
  }

  Future<List<int>?> _validatedBytes(
    File source,
    void Function(Map<String, dynamic>) decode,
  ) async {
    await checkStoredJsonPresence(source);
    final bytes = await _readOptionalBytes(source);
    if (bytes == null) return null;
    try {
      final json = jsonDecode(utf8.decode(bytes));
      if (json is! Map<String, dynamic>) {
        throw const FormatException('数据根节点必须为对象');
      }
      decode(json);
    } on FormatException catch (error) {
      final backup = await backupStoredJson(source, bytes);
      throw FileSystemException(
        '${storageParseReason(error)}。原始数据已备份到 ${backup.path}',
        source.path,
      );
    } on TypeError catch (error) {
      final backup = await backupStoredJson(source, bytes);
      throw FileSystemException(
        '${storageParseReason(error)}。原始数据已备份到 ${backup.path}',
        source.path,
      );
    }
    return bytes;
  }

  Future<bool> _importData(
    File source,
    _DataMigration migration,
    Directory baseDir, {
    bool legacy = false,
  }) async {
    final config = await _validatedBytes(
      source,
      (json) => AppConfig.fromJson(json, strict: true),
    );
    if (config == null && await file.exists()) {
      throw FileSystemException('上次使用的配置已丢失，已暂停切换到旧副本', source.path);
    }
    final sourceHistory = File(
      p.join(source.parent.path, 'usage_history.json'),
    );
    final history = await _validatedBytes(sourceHistory, UsageHistory.fromJson);
    final replacements = <String, List<int>?>{};
    if (!legacy || (history != null && !await usageHistoryFile.exists())) {
      replacements['history'] = history;
      replacements['history_presence'] = history == null
          ? null
          : utf8.encode(storedJsonPresence);
    }
    if (config != null) {
      replacements['config'] = config;
      replacements['config_presence'] = utf8.encode(storedJsonPresence);
    }
    final location = baseDir == migration.installation.fallback
        ? 'appdata'
        : 'portable';
    replacements['location'] = utf8.encode(location);
    await migration.commit(baseDir, replacements);
    return true;
  }

  static Future<bool> _claimLegacyConfiguration(
    File ownerFile,
    String installationId,
  ) async {
    await ownerFile.parent.create(recursive: true);
    try {
      await ownerFile.create(exclusive: true);
    } on FileSystemException {
      if (!await ownerFile.exists()) rethrow;
      return (await ownerFile.readAsString()).trim() == installationId;
    }
    await ownerFile.writeAsString(installationId, flush: true);
    return true;
  }

  /// 读取或生成当前设备的持久化 UUID，主机名仅作辅助记录。
  Future<String> loadOrCreateDeviceId() {
    final key = p.canonicalize(_deviceFile.path);
    return _deviceInitializations.putIfAbsent(key, () {
      return _initializeDeviceId().whenComplete(() {
        _deviceInitializations.remove(key);
      });
    });
  }

  Future<String?> _readDeviceId() async {
    try {
      final data = jsonDecode(await _deviceFile.readAsString());
      if (data is Map<String, dynamic>) {
        final id = data['deviceId'];
        if (id is String && id.trim().isNotEmpty) return id.trim();
      }
      throw const FormatException('deviceId 无效');
    } on PathNotFoundException {
      return null;
    } on FormatException catch (error) {
      throw FileSystemException(storageParseReason(error), _deviceFile.path);
    }
  }

  Future<String> _initializeDeviceId() async {
    final existing = await _readDeviceId();
    if (existing != null) return existing;
    await _deviceFile.parent.create(recursive: true);
    final lockFile = File('${_deviceFile.path}.lock');
    final handle = await lockFile.open(mode: FileMode.append);
    try {
      await handle.lock(FileLock.blockingExclusive);
      final persisted = await _readDeviceId();
      if (persisted != null) return persisted;
      final identity = const JsonEncoder.withIndent('  ').convert({
        'deviceId': const Uuid().v4(),
        'hostname': Platform.localHostname,
        'createdAt': DateTime.now().toIso8601String(),
      });
      await _replaceFile(_deviceFile, utf8.encode(identity));
      final confirmed = await _readDeviceId();
      if (confirmed == null) {
        throw FileSystemException('无法确认已保存的设备标识', _deviceFile.path);
      }
      return confirmed;
    } finally {
      await handle.close();
    }
  }

  Future<AppConfig> load() async =>
      await _config.read(
        file,
        AppConfig.fromJson,
        validate: (json) => AppConfig.fromJson(json, strict: true),
        protectMissing: true,
      ) ??
      AppConfig();

  void checkRead() => _config.checkRead();

  Future<void> save(AppConfig config) {
    AppConfig.fromJson(config.toJson(), strict: true);
    final snapshot = const JsonEncoder.withIndent('  ')
        .convert(config.toJson());
    return _config.write(
      () => _replaceFile(file, utf8.encode(snapshot)),
      protectedFile: file,
    );
  }
}
