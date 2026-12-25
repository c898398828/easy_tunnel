import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../models/tunnel_model.dart';

class PendingCloudCleanup {
  final String id;
  final String resourceType; // 'tunnel' | 'dns' | 'dns_restore'
  final String status; // 'cleanup_failed' | 'needs_verification' | 'needs_manual_review'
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

  factory PendingCloudCleanup.fromJson(Map<String, dynamic> json) =>
      PendingCloudCleanup(
        id: (json['id'] as String?) ?? '',
        resourceType: (json['resourceType'] as String?) ?? 'tunnel',
        status: (json['status'] as String?) ?? 'cleanup_failed',
        accountId: json['accountId'] as String?,
        tunnelId: json['tunnelId'] as String?,
        zoneId: json['zoneId'] as String?,
        dnsRecordId: json['dnsRecordId'] as String?,
        hostname: json['hostname'] as String?,
        ownerDeviceId: json['ownerDeviceId'] as String?,
        targetPort: (json['targetPort'] as num?)?.toInt(),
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

  factory AppSettings.fromJson(Map<String, dynamic> json) {
    final cfToken = (json['cloudflareToken'] as String?) ?? '';
    final cfApiToken = (json['cloudflareApiToken'] as String?) ?? '';
    final rawMode = json['cloudflareAuthMode'] as String?;
    final inferredMode = (rawMode == 'api' || rawMode == 'manual')
        ? rawMode!
        : (cfApiToken.isEmpty && cfToken.isNotEmpty ? 'manual' : 'api');

    final cleanups = <PendingCloudCleanup>[];
    final rawCleanups = json['pendingCloudCleanups'];
    if (rawCleanups is List) {
      for (final item in rawCleanups) {
        if (item is Map<String, dynamic>) {
          cleanups.add(PendingCloudCleanup.fromJson(item));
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

  factory AppConfig.fromJson(Map<String, dynamic> json) {
    final tunnels = <TunnelModel>[];
    final rawTunnels = json['tunnels'];
    if (rawTunnels is List) {
      for (final entry in rawTunnels) {
        try {
          tunnels.add(TunnelModel.fromJson(entry as Map<String, dynamic>));
        } catch (_) {
          // Skip malformed tunnel entries, keep the rest of the config.
        }
      }
    }
    final rawSettings = json['settings'];
    return AppConfig(
      tunnels: tunnels,
      settings: AppSettings.fromJson(
          rawSettings is Map<String, dynamic> ? rawSettings : {}),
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
}) {
  final exeFile = File(executablePath ?? Platform.resolvedExecutable);
  final exeDir = Directory(p.normalize(exeFile.absolute.parent.path));
  try {
    (writeProbe ?? _probeWritableDirectory)(exeDir);
    return exeDir;
  } catch (_) {
    return Directory(p.join(
      appDataPath ?? Platform.environment['APPDATA'] ?? '.',
      'EasyTunnel',
      'installations',
      _installationId(exeFile.path),
    ));
  }
}

void _probeWritableDirectory(Directory directory) {
  final testDir = directory.createTempSync('.easy_tunnel_write_test_');
  testDir.deleteSync();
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

class StorageService {
  final File file;
  final File _deviceFile;
  Future<void> _writeChain = Future.value();

  StorageService(this.file, {File? deviceFile})
      : _deviceFile = deviceFile ?? File(p.join(file.parent.path, 'device.json'));

  /// 使用历史统计文件与配置同目录存放，随配置目录一起迁移。
  File get usageHistoryFile => File(p.join(file.parent.path, 'usage_history.json'));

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
  }) async {
    final baseDir = getPreferredBaseDir(
      executablePath: executablePath,
      appDataPath: appDataPath,
      writeProbe: writeProbe,
    );
    final dataDir = Directory(p.join(baseDir.path, 'data'));
    await dataDir.create(recursive: true);
    final targetFile = File(p.join(dataDir.path, 'config.json'));

    if (!await targetFile.exists()) {
      try {
        final legacyRoot = Directory(p.join(appDataPath, 'EasyTunnel'));
        var oldFile = File(p.join(legacyRoot.path, 'data', 'config.json'));
        if (!await oldFile.exists()) {
          final oldSupport = await (legacyDirectoryProvider ??
              getApplicationSupportDirectory)();
          oldFile = File(p.join(oldSupport.path, 'config.json'));
        }
        if (await oldFile.exists()) {
          final ownerFile = File(p.join(legacyRoot.path, 'legacy-config-owner'));
          final installationId = _installationId(executablePath);
          if (await _claimLegacyConfiguration(ownerFile, installationId)) {
            await oldFile.copy(targetFile.path);
            final oldUsageFile = File(
              p.join(oldFile.parent.path, 'usage_history.json'),
            );
            final usageFile = File(p.join(dataDir.path, 'usage_history.json'));
            if (await oldUsageFile.exists() && !await usageFile.exists()) {
              await oldUsageFile.copy(usageFile.path);
            }
          }
        }
      } catch (_) {}
    }

    return StorageService(
      targetFile,
      deviceFile: deviceFile ?? _defaultMachineDeviceFile(dataDir),
    );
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
  Future<String> loadOrCreateDeviceId() async {
    try {
      if (await _deviceFile.exists()) {
        final text = await _deviceFile.readAsString();
        final json = jsonDecode(text) as Map<String, dynamic>;
        final existing = (json['deviceId'] as String?)?.trim() ?? '';
        if (existing.isNotEmpty) return existing;
      }
    } catch (_) {}

    final generated = const Uuid().v4();
    try {
      await _deviceFile.parent.create(recursive: true);
      final tmp = File('${_deviceFile.path}.tmp');
      await tmp.writeAsString(const JsonEncoder.withIndent('  ').convert({
        'deviceId': generated,
        'hostname': Platform.localHostname,
        'createdAt': DateTime.now().toIso8601String(),
      }));
      await tmp.rename(_deviceFile.path);
    } catch (_) {}
    return generated;
  }

  Future<AppConfig> load() async {
    try {
      if (!await file.exists()) return AppConfig();
      final text = await file.readAsString();
      final json = jsonDecode(text) as Map<String, dynamic>;
      return AppConfig.fromJson(json);
    } catch (_) {
      try {
        await file.copy('${file.path}.bak');
      } catch (_) {}
      return AppConfig();
    }
  }

  Future<void> save(AppConfig config) {
    final snapshot = const JsonEncoder.withIndent('  ')
        .convert(config.toJson());
    final write = _writeChain.then((_) => _writeAtomically(snapshot));
    // Keep the chain alive after a failure so later saves still run.
    _writeChain = write.catchError((_) {});
    return write;
  }

  Future<void> _writeAtomically(String snapshot) async {
    await file.parent.create(recursive: true);
    final tmp = File('${file.path}.tmp');
    final sink = tmp.openWrite();
    try {
      sink.write(snapshot);
      await sink.flush();
      await sink.close();
    } catch (_) {
      try {
        await sink.close();
      } catch (_) {}
      try {
        await tmp.delete();
      } catch (_) {}
      rethrow;
    }
    await tmp.rename(file.path);
  }
}
