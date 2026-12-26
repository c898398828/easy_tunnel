import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

enum UpdateCheckStatus { upToDate, updateAvailable, failed }

class UpdateCheckResult {
  final UpdateCheckStatus status;
  final String currentVersion;
  final String latestVersion;
  final String channel;
  final String channelLabel;
  final String? publishedAt;
  final String? releaseNotesUrl;
  final String? releaseNotesText;
  final String? downloadUrl;
  final String? downloadPageUrl;
  final String? fileName;
  final int? fileSize;
  final String? sha256;
  final List<String> mirrors;
  final String sourceLabel;
  final String? errorMessage;

  const UpdateCheckResult({
    required this.status,
    required this.currentVersion,
    required this.latestVersion,
    required this.channel,
    required this.channelLabel,
    this.publishedAt,
    this.releaseNotesUrl,
    this.releaseNotesText,
    this.downloadUrl,
    this.downloadPageUrl,
    this.fileName,
    this.fileSize,
    this.sha256,
    this.mirrors = const [],
    required this.sourceLabel,
    this.errorMessage,
  });

  bool get hasUpdate => status == UpdateCheckStatus.updateAvailable;
  bool get isUpToDate => status == UpdateCheckStatus.upToDate;
  bool get isFailed => status == UpdateCheckStatus.failed;

  String get currentVersionDisplay => currentVersion.startsWith('v')
      ? currentVersion
      : 'v$currentVersion';

  String get latestVersionDisplay =>
      latestVersion.startsWith('v') ? latestVersion : 'v$latestVersion';

  String get fileSizeDisplay {
    final size = fileSize;
    if (size == null || size <= 0) return '';
    if (size >= 1024 * 1024) {
      return '${(size / (1024 * 1024)).toStringAsFixed(2)} MB';
    }
    if (size >= 1024) {
      return '${(size / 1024).toStringAsFixed(1)} KB';
    }
    return '$size B';
  }

  String get primaryMirror => mirrors.isNotEmpty ? mirrors.first : '';
}

class UpdateService {
  static const appVersion = String.fromEnvironment(
    'EASY_TUNNEL_VERSION',
    defaultValue: '1.2.1-rc.1',
  );
  static const appBuildNumber = String.fromEnvironment(
    'EASY_TUNNEL_BUILD',
    defaultValue: '5',
  );
  static const String appVersionDisplay = 'v$appVersion';
  static const String mirrorBaseUrl = 'https://tunnel.0uu0.xyz';
  static const String downloadPageUrl = '$mirrorBaseUrl/index.html';
  static const String githubRepoUrl =
      'https://github.com/c898398828/easy_tunnel';
  static const String githubReleasesPageUrl = '$githubRepoUrl/releases';
  static const String defaultGithubApiUrl =
      'https://api.github.com/repos/c898398828/easy_tunnel/releases/latest';

  final HttpClient Function() _httpClientFactory;
  final String currentVersion;
  final String baseUrl;
  final String _githubApiUrl;
  final String _downloadPageUrl;
  final String _githubReleasesPageUrl;
  final Duration timeout;

  UpdateService({
    HttpClient Function()? httpClientFactory,
    this.currentVersion = appVersion,
    this.baseUrl = mirrorBaseUrl,
    String? githubApiUrl,
    String? downloadPageUrl,
    String? githubReleasesPageUrl,
    this.timeout = const Duration(seconds: 8),
  }) : _httpClientFactory = httpClientFactory ?? (() => HttpClient()),
       _githubApiUrl = githubApiUrl ?? defaultGithubApiUrl,
       _downloadPageUrl = downloadPageUrl ?? '$baseUrl/index.html',
       _githubReleasesPageUrl =
           githubReleasesPageUrl ?? UpdateService.githubReleasesPageUrl;

  static String normalizeChannel(String channel) {
    final value = channel.trim().toLowerCase();
    if (value == 'stable' || value == 'rc' || value == 'beta') return value;
    return 'stable';
  }

  static String channelLabel(String channel) {
    return switch (normalizeChannel(channel)) {
      'rc' => '候选版',
      'beta' => '测试版',
      _ => '稳定版',
    };
  }

  String manifestUrlForChannel(String channel) {
    final normalized = normalizeChannel(channel);
    if (normalized == 'stable') return '$baseUrl/latest.json';
    return '$baseUrl/channels/$normalized/latest.json';
  }

  String pageUrlForChannel(String channel) {
    final normalized = normalizeChannel(channel);
    if (normalized == 'stable') return _downloadPageUrl;
    return '$baseUrl/channels/$normalized/index.html';
  }

  static String normalizeVersion(String raw) {
    var value = raw.trim();
    if (value.startsWith('v') || value.startsWith('V')) {
      value = value.substring(1);
    }
    final plus = value.indexOf('+');
    if (plus >= 0) value = value.substring(0, plus);
    return value.trim();
  }

  static bool isNewerVersion(String candidate, String current) =>
      compareVersions(candidate, current) > 0;

  static int compareVersions(String a, String b) {
    final aParts = _splitVersion(normalizeVersion(a));
    final bParts = _splitVersion(normalizeVersion(b));
    final aCore = aParts.$1;
    final bCore = bParts.$1;
    final maxLen = aCore.length > bCore.length ? aCore.length : bCore.length;
    for (var i = 0; i < maxLen; i++) {
      final ai = i < aCore.length ? aCore[i] : 0;
      final bi = i < bCore.length ? bCore[i] : 0;
      if (ai != bi) return ai.compareTo(bi);
    }

    final aPre = aParts.$2;
    final bPre = bParts.$2;
    if (aPre.isEmpty && bPre.isEmpty) return 0;
    if (aPre.isEmpty) return 1;
    if (bPre.isEmpty) return -1;

    final preLen = aPre.length > bPre.length ? aPre.length : bPre.length;
    for (var i = 0; i < preLen; i++) {
      if (i >= aPre.length) return -1;
      if (i >= bPre.length) return 1;
      final ai = aPre[i];
      final bi = bPre[i];
      if (ai is int && bi is int) {
        final cmp = ai.compareTo(bi);
        if (cmp != 0) return cmp;
      } else if (ai is int) {
        return -1;
      } else if (bi is int) {
        return 1;
      } else {
        final cmp = ai.toString().compareTo(bi.toString());
        if (cmp != 0) return cmp;
      }
    }
    return 0;
  }

  static (List<int>, List<Object>) _splitVersion(String version) {
    final dash = version.indexOf('-');
    final corePart = dash >= 0 ? version.substring(0, dash) : version;
    final prePart = dash >= 0 ? version.substring(dash + 1) : '';
    final core = corePart
        .split('.')
        .map((part) => int.tryParse(part.trim()) ?? 0)
        .toList(growable: false);
    final pre = prePart.isEmpty
        ? const <Object>[]
        : prePart
              .split('.')
              .map<Object>((part) {
                final n = int.tryParse(part);
                return n ?? part;
              })
              .toList(growable: false);
    return (core, pre);
  }

  Future<UpdateCheckResult> checkForUpdate({
    String channel = 'stable',
    bool allowGitHubFallback = true,
  }) async {
    final normalizedChannel = normalizeChannel(channel);
    final errors = <String>[];

    try {
      final uri = Uri.parse(manifestUrlForChannel(normalizedChannel));
      final json = await _getJson(uri);
      return _resultFromManifest(json, normalizedChannel);
    } catch (error) {
      errors.add('主源 R2：$error');
    }

    // GitHub's latest endpoint only returns stable releases.
    if (allowGitHubFallback &&
        normalizedChannel == 'stable' &&
        _githubApiUrl.trim().isNotEmpty) {
      try {
        final json = await _getJson(Uri.parse(_githubApiUrl));
        return _resultFromGitHub(json, normalizedChannel);
      } catch (error) {
        errors.add('备用源 GitHub：$error');
      }
    }

    return UpdateCheckResult(
      status: UpdateCheckStatus.failed,
      currentVersion: currentVersion,
      latestVersion: currentVersion,
      channel: normalizedChannel,
      channelLabel: channelLabel(normalizedChannel),
      sourceLabel: '自动检测',
      errorMessage: errors.join('；'),
    );
  }

  UpdateCheckResult _resultFromManifest(
    Map<String, dynamic> json,
    String requestedChannel,
  ) {
    final versionRaw = (json['version'] as String?)?.trim() ?? '';
    if (versionRaw.isEmpty) {
      throw const FormatException('版本清单缺少 version 字段');
    }
    final channel = json['channel'];
    if (channel is! String || channel != requestedChannel) {
      throw const FormatException('更新清单与所选频道不一致');
    }
    final version = normalizeVersion(versionRaw);
    final pattern = RegExp(r'^\d+\.\d+\.\d+(?:-(rc|beta)\.[1-9]\d*)?$');
    final match = pattern.firstMatch(version);
    final legacyRc = version == '1.2.0' && channel == 'rc';
    if (match == null ||
        (!legacyRc && (match.group(1) ?? 'stable') != channel)) {
      throw const FormatException('版本号与所选频道不一致');
    }
    final downloads = json['downloads'];
    Map<String, dynamic>? windowsDownload;
    if (downloads is Map<String, dynamic>) {
      final raw = downloads['windows-x64'];
      if (raw is Map<String, dynamic>) {
        windowsDownload = raw;
      }
    }

    final fileName = (windowsDownload?['fileName'] as String?)?.trim();
    final downloadUrl = (windowsDownload?['url'] as String?)?.trim();
    final fileSize = (windowsDownload?['size'] as num?)?.toInt();
    final sha256 = (windowsDownload?['sha256'] as String?)?.trim();
    final mirrorsRaw = json['mirrors'];
    final mirrors = mirrorsRaw is List
        ? mirrorsRaw
              .whereType<String>()
              .map((item) => item.trim())
              .where((item) => item.isNotEmpty)
              .toList(growable: false)
        : const <String>[];

    final latestVersion = normalizeVersion(versionRaw);
    final hasUpdate = isNewerVersion(latestVersion, currentVersion);

    return UpdateCheckResult(
      status: hasUpdate
          ? UpdateCheckStatus.updateAvailable
          : UpdateCheckStatus.upToDate,
      currentVersion: currentVersion,
      latestVersion: latestVersion,
      channel: channel,
      channelLabel: channelLabel(channel),
      publishedAt: (json['publishedAt'] as String?)?.trim(),
      releaseNotesUrl: (json['releaseNotesUrl'] as String?)?.trim(),
      downloadUrl: (downloadUrl != null && downloadUrl.isNotEmpty)
          ? downloadUrl
          : null,
      downloadPageUrl: pageUrlForChannel(channel),
      fileName: (fileName != null && fileName.isNotEmpty) ? fileName : null,
      fileSize: fileSize,
      sha256: (sha256 != null && sha256.isNotEmpty) ? sha256 : null,
      mirrors: mirrors,
      sourceLabel: 'Cloudflare R2 主源',
    );
  }

  UpdateCheckResult _resultFromGitHub(
    Map<String, dynamic> json,
    String requestedChannel,
  ) {
    final tag = (json['tag_name'] as String?)?.trim() ?? '';
    final latestVersion = normalizeVersion(tag);
    if (json['prerelease'] == true ||
        json['draft'] == true ||
        !RegExp(r'^\d+\.\d+\.\d+$').hasMatch(latestVersion)) {
      throw const FormatException('GitHub 未返回稳定版');
    }

    String? fileName;
    String? downloadUrl;
    int? fileSize;
    final assets = json['assets'];
    if (assets is List) {
      for (final item in assets) {
        if (item is! Map<String, dynamic>) continue;
        final name = (item['name'] as String?)?.trim() ?? '';
        final url = (item['browser_download_url'] as String?)?.trim() ?? '';
        if (name.toLowerCase().endsWith('.exe') && url.isNotEmpty) {
          fileName = name;
          downloadUrl = url;
          fileSize = (item['size'] as num?)?.toInt();
          break;
        }
      }
    }

    final htmlUrl = (json['html_url'] as String?)?.trim();
    final effectivePageUrl = (htmlUrl != null && htmlUrl.isNotEmpty)
        ? htmlUrl
        : _githubReleasesPageUrl;
    final hasUpdate = isNewerVersion(latestVersion, currentVersion);

    return UpdateCheckResult(
      status: hasUpdate
          ? UpdateCheckStatus.updateAvailable
          : UpdateCheckStatus.upToDate,
      currentVersion: currentVersion,
      latestVersion: latestVersion,
      channel: requestedChannel,
      channelLabel: channelLabel(requestedChannel),
      publishedAt: (json['published_at'] as String?)?.trim(),
      releaseNotesUrl: (htmlUrl != null && htmlUrl.isNotEmpty) ? htmlUrl : null,
      releaseNotesText: (json['body'] as String?)?.trim(),
      downloadUrl: downloadUrl ?? effectivePageUrl,
      downloadPageUrl: effectivePageUrl,
      fileName: fileName,
      fileSize: fileSize,
      sha256: null,
      mirrors: [_githubReleasesPageUrl],
      sourceLabel: 'GitHub Releases 备用源',
    );
  }

  Future<String?> fetchReleaseNotes(
    String? url, {
    int maxChars = 12000,
  }) async {
    if (url == null || url.trim().isEmpty) return null;
    try {
      final text = await _getText(
        Uri.parse(url.trim()),
        maxBytes: maxChars * 4,
      );
      if (text.length > maxChars) {
        return '${text.substring(0, maxChars)}\n...';
      }
      return text;
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, dynamic>> _getJson(Uri uri) async {
    final bytes = await _getBytes(uri);
    final decoded = jsonDecode(utf8.decode(bytes));
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('响应不是有效的 JSON 对象');
    }
    return decoded;
  }

  Future<String> _getText(Uri uri, {int maxBytes = 512 * 1024}) async {
    final bytes = await _getBytes(uri, maxBytes: maxBytes);
    return utf8.decode(bytes, allowMalformed: true);
  }

  Future<List<int>> _getBytes(
    Uri uri, {
    int maxBytes = 512 * 1024,
  }) async {
    final client = _httpClientFactory();
    client.connectionTimeout = timeout;
    try {
      final req = await client.getUrl(uri).timeout(timeout);
      req.headers.set(HttpHeaders.userAgentHeader, 'EasyTunnel/$currentVersion');
      req.headers.set(HttpHeaders.acceptHeader, 'application/json, text/plain, */*');
      final resp = await req.close().timeout(timeout);
      if (resp.statusCode != HttpStatus.ok) {
        throw HttpException('HTTP ${resp.statusCode}');
      }
      final builder = BytesBuilder(copy: false);
      await for (final chunk in resp.timeout(timeout)) {
        if (builder.length + chunk.length > maxBytes) {
          throw const FormatException('响应内容超过大小限制');
        }
        builder.add(chunk);
      }
      return builder.takeBytes();
    } finally {
      client.close(force: true);
    }
  }

  static Future<bool> openExternalUrl(String url) async {
    final uri = Uri.tryParse(url.trim());
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      return false;
    }
    try {
      if (Platform.isWindows) {
        await Process.run('explorer.exe', [uri.toString()]);
        return true;
      }
      return false;
    } catch (_) {
      return false;
    }
  }
}
