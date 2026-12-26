import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../models/tunnel_model.dart';
import 'stored_json.dart';
import 'usage_history_service.dart';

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
  final String? zoneId;
  final String? dnsRecordId;
  final String? hostname;
  final String? ownerDeviceId;
  final int? targetPort;
  final String reason;
  final String createdAt;
  final List<Map<String, dynamic>> previousDnsRecords;
  final Map<String, dynamic>? previousTunnelConfiguration;
  final Map<String, dynamic>? writtenTunnelConfiguration;

  const PendingCloudCleanup({
    required this.id,
    required this.resourceType,
    this.status = 'cleanup_failed',
    this.accountId,
    this.tunnelId,
    this.zoneId,
    this.dnsRecordId,
    this.hostname,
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
      'zoneId',
      'dnsRecordId',
      'hostname',
      'ownerDeviceId',
      'reason',
      'createdAt',
    ], path);
    _checkFields<Map<String, dynamic>>(json, [
      'previousTunnelConfiguration',
      'writtenTunnelConfiguration',
    ], path);
    if (strict) {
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
      status: (json['status'] as String?) ?? 'cleanup_failed',
      accountId: json['accountId'] as String?,
      tunnelId: json['tunnelId'] as String?,
      zoneId: json['zoneId'] as String?,
      dnsRecordId: json['dnsRecordId'] as String?,
      hostname: json['hostname'] as String?,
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
    'zoneId': zoneId,
    'dnsRecordId': dnsRecordId,
    'hostname': hostname,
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

  PendingCloudCleanup copyWith({String? status, String? reason}) =>
      PendingCloudCleanup(
        id: id,
        resourceType: resourceType,
        status: status ?? this.status,
        accountId: accountId,
        tunnelId: tunnelId,
        zoneId: zoneId,
        dnsRecordId: dnsRecordId,
        hostname: hostname,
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
      'quickQueuePaused',
    ], 'settings');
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
      for (var index = 0; index < rawCleanups.length; index++) {
        final item = rawCleanups[index];
        if (item is Map<String, dynamic>) {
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
        'metricsPort': metricsPort,
        'inspectIntervalSeconds': inspectIntervalSeconds,
        if (quickCooldownUntilIso != null && quickCooldownUntilIso!.isNotEmpty)
          'quickCooldownUntilIso': quickCooldownUntilIso,
        if (quickRateLimitStreak > 0)
          'quickRateLimitStreak': quickRateLimitStreak,
        if (quickQueuePaused) 'quickQueuePaused': quickQueuePaused,
        if (pendingCloudCleanups.isNotEmpty)
          'pendingCloudCleanups':
              pendingCloudCleanups.map((c) => c.toJson()).toList(),
      };
}

class AppConfig {
  List<TunnelModel> tunnels;
  AppSettings settings;

  AppConfig({List<TunnelModel>? tunnels, AppSettings? settings})
    : tunnels = tunnels ?? [],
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
        tunnels.add(TunnelModel.fromJson(entry as Map<String, dynamic>));
      } catch (_) {
        if (strict) rethrow;
        // Skip malformed tunnel entries, keep the rest of the config.
      }
    }
    return AppConfig(
      tunnels: tunnels,
      settings: AppSettings.fromJson(rawSettings, strict: strict),
    );
  }

  Map<String, dynamic> toJson() => {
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
  final Directory shared;
  final String id;
  late final Directory fallback = Directory(
    p.join(shared.path, 'installations', id),
  );
  late final File location = File(p.join(fallback.path, 'active-data'));
  late final String? recorded = location.existsSync()
      ? location.readAsStringSync().trim()
      : null;
  late final Directory? previous = _previousBase();

  _InstallationData(String executablePath, String appDataPath)
    : portable = Directory(
        p.normalize(File(executablePath).absolute.parent.path),
      ),
      shared = Directory(p.join(appDataPath, 'EasyTunnel')),
      id = _installationId(executablePath);

  File configIn(Directory base) =>
      File(p.join(base.path, 'data', 'config.json'));

  Directory? _previousBase() {
    if (recorded == 'appdata') return fallback;
    if (recorded == 'portable') return portable;
    final local = configIn(portable);
    final roaming = configIn(fallback);
    if (!roaming.existsSync()) return local.existsSync() ? portable : null;
    if (local.existsSync() &&
        local.lastModifiedSync().isAfter(roaming.lastModifiedSync())) {
      return portable;
    }
    return fallback;
  }

  Directory preferredBase(void Function(Directory)? writeProbe) {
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
      'config': config,
      'history': File(p.join(config.parent.path, 'usage_history.json')),
      'location': installation.location,
    };
  }

  Future<void> recover() async {
    final bytes = await _readOptionalBytes(journal);
    if (bytes != null) {
      final dynamic state;
      try {
        state = jsonDecode(utf8.decode(bytes));
      } on FormatException {
        throw FileSystemException('无法读取数据迁移记录，请保留恢复副本后重试', journal.path);
      }
      if (state is! Map<String, dynamic> ||
          !['portable', 'appdata'].contains(state['base']) ||
          state['committed'] is! bool ||
          state['files'] is! Map<String, dynamic> ||
          state['metadata'] is! Map<String, dynamic>) {
        throw FileSystemException('数据迁移记录格式错误，请保留恢复副本后重试', journal.path);
      }
      final targets = _targets(state['base'] as String);
      final files = state['files'] as Map<String, dynamic>;
      final metadata = state['metadata'] as Map<String, dynamic>;
      if (!files.containsKey('location') ||
          files.keys.any((key) => !targets.containsKey(key)) ||
          files.values.any((value) => value is! bool)) {
        throw FileSystemException('数据迁移记录包含未知文件，请保留恢复副本后重试', journal.path);
      }
      if (!(state['committed'] as bool)) {
        // Validate every recovery copy before restoring any destination.
        final originals = <String, (List<int>?, DateTime?)>{};
        for (final key in ['history', 'config', 'location']) {
          if (!files.containsKey(key)) continue;
          if (files[key] as bool) {
            final info = metadata[key];
            if (info is! Map<String, dynamic> ||
                info['length'] is! int ||
                info['modified'] is! int) {
              throw FileSystemException('数据迁移原件记录不完整，请保留恢复副本后重试', journal.path);
            }
            final original = await File(p.join(directory.path, '$key.old'))
                .readAsBytes();
            if (original.length != info['length']) {
              throw FileSystemException('数据迁移原件大小不符，请保留恢复副本后重试', journal.path);
            }
            final DateTime modified;
            try {
              modified = DateTime.fromMicrosecondsSinceEpoch(
                info['modified'] as int,
              );
            } on RangeError {
              throw FileSystemException('数据迁移原件时间无效，请保留恢复副本后重试', journal.path);
            }
            originals[key] = (original, modified);
          } else {
            originals[key] = (null, null);
          }
        }
        for (final entry in originals.entries) {
          final target = targets[entry.key]!;
          final (original, modified) = entry.value;
          if (original == null) {
            await _deleteFileIfPresent(target);
          } else {
            await _replaceFile(target, original);
            await target.setLastModified(modified!);
          }
        }
      }
      // Retire the recovery record before deleting snapshots so cleanup can resume.
      await journal.delete();
    }
    if (await directory.exists()) await directory.delete(recursive: true);
  }

  Future<void> commit(
    Directory base,
    Map<String, List<int>?> replacements,
  ) async {
    final name = base == installation.fallback ? 'appdata' : 'portable';
    final targets = _targets(name);
    final existed = <String, bool>{};
    final metadata = <String, Map<String, int>>{};
    try {
      await directory.create(recursive: true);
      for (final entry in replacements.entries) {
        final original = await _readOptionalBytes(targets[entry.key]!);
        existed[entry.key] = original != null;
        if (original != null) {
          metadata[entry.key] = {
            'length': original.length,
            'modified': (await targets[entry.key]!.lastModified())
                .microsecondsSinceEpoch,
          };
          await File(p.join(directory.path, '${entry.key}.old'))
              .writeAsBytes(original, flush: true);
        }
        if (entry.value != null) {
          await File(p.join(directory.path, '${entry.key}.new'))
              .writeAsBytes(entry.value!, flush: true);
        }
      }
      final state = {
        'base': name,
        'files': existed,
        'metadata': metadata,
        'committed': false,
      };
      await _replaceFile(journal, utf8.encode(jsonEncode(state)));
      for (final entry in replacements.entries) {
        final replacement = entry.value;
        if (replacement == null) {
          await _deleteFileIfPresent(targets[entry.key]!);
        } else {
          final prepared = await File(
            p.join(directory.path, '${entry.key}.new'),
          ).readAsBytes();
          await _replaceFile(targets[entry.key]!, prepared);
        }
      }
      state['committed'] = true;
      await _replaceFile(journal, utf8.encode(jsonEncode(state)));
    } catch (_) {
      await recover();
      rethrow;
    }
    await recover();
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
        return false;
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
      throw FileSystemException('$error。原始数据已备份到 ${backup.path}', source.path);
    } on TypeError catch (error) {
      final backup = await backupStoredJson(source, bytes);
      throw FileSystemException('$error。原始数据已备份到 ${backup.path}', source.path);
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
    }
    if (config != null) replacements['config'] = config;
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
    } on PathNotFoundException {
      return null;
    } on FormatException {
      return null;
    }
    return null;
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
      ) ??
      AppConfig();

  void checkRead() => _config.checkRead();

  Future<void> save(AppConfig config) {
    final snapshot = const JsonEncoder.withIndent('  ')
        .convert(config.toJson());
    return _config.write(() => _replaceFile(file, utf8.encode(snapshot)));
  }
}
