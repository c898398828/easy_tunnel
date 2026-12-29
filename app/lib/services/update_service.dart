import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

import 'request_executor.dart';
import 'safe_errors.dart';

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

  String get currentVersionDisplay =>
      currentVersion.startsWith('v') ? currentVersion : 'v$currentVersion';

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
  static const String appVersion = String.fromEnvironment(
    'EASY_TUNNEL_VERSION',
    defaultValue: '1.2.1-rc.1',
  );
  static const String appBuildNumber = String.fromEnvironment(
    'EASY_TUNNEL_BUILD_NUMBER',
    defaultValue: String.fromEnvironment(
      'EASY_TUNNEL_BUILD',
      defaultValue: '5',
    ),
  );
  static const String appChannel = String.fromEnvironment(
    'EASY_TUNNEL_CHANNEL',
    defaultValue: 'rc',
  );
  static const String appVersionDisplay = 'v$appVersion';
  static const String mirrorBaseUrl = 'https://tunnel.0uu0.xyz';
  static const String downloadPageUrl = appChannel == 'stable'
      ? '$mirrorBaseUrl/index.html'
      : '$mirrorBaseUrl/channels/$appChannel/index.html';
  static const String githubRepoUrl =
      'https://github.com/c898398828/easy_tunnel';
  static const String githubReleasesPageUrl = '$githubRepoUrl/releases';
  static const String defaultGithubApiUrl =
      'https://api.github.com/repos/c898398828/easy_tunnel/releases/latest';
  static const String defaultGithubListApiUrl =
      'https://api.github.com/repos/c898398828/easy_tunnel/releases';
  static final _releaseVersion = RegExp(
    r'^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-(rc|beta)\.(0|[1-9]\d*))?$',
  );
  static final _digest = RegExp(r'^[a-fA-F0-9]{64}$');
  static const _legacyRcSha256 =
      '795587cbaf35bbf43637804ac3b2d69031d8735293338fed5f694f19d17b8676';

  final RequestExecutor _requests;
  final String currentVersion;
  final String baseUrl;
  final String _githubApiUrl;
  final String? _downloadPageUrl;
  final String _githubReleasesPageUrl;
  final Duration timeout;
  bool _closed = false;

  UpdateService({
    HttpClient Function()? httpClientFactory,
    this.currentVersion = appVersion,
    this.baseUrl = mirrorBaseUrl,
    String? githubApiUrl,
    String? downloadPageUrl,
    String? githubReleasesPageUrl,
    this.timeout = const Duration(seconds: 8),
  }) : _requests = RequestExecutor(clientFactory: httpClientFactory),
       _githubApiUrl = githubApiUrl ?? defaultGithubApiUrl,
       // ignore: prefer_initializing_formals
       _downloadPageUrl = downloadPageUrl,
       _githubReleasesPageUrl =
           githubReleasesPageUrl ?? UpdateService.githubReleasesPageUrl;

  static String normalizeChannel(String channel) {
    final value = channel.trim().toLowerCase();
    if (value == 'stable' || value == 'rc' || value == 'beta') return value;
    throw const FormatException('更新频道无效');
  }

  static String channelLabel(String channel) {
    return switch (channel.trim().toLowerCase()) {
      'rc' => '候选版',
      'beta' => '测试版',
      'stable' => '稳定版',
      _ => '未知频道',
    };
  }

  String manifestUrlForChannel(String channel) {
    final normalized = normalizeChannel(channel);
    final base = baseUrl.replaceFirst(RegExp(r'/+$'), '');
    if (normalized == 'stable') return '$base/latest.json';
    return '$base/channels/$normalized/latest.json';
  }

  String pageUrlForChannel(String channel) =>
      _pageForChannel(normalizeChannel(channel));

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
      final ai = i < aCore.length ? aCore[i] : BigInt.zero;
      final bi = i < bCore.length ? bCore[i] : BigInt.zero;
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
      if (ai is BigInt && bi is BigInt) {
        final cmp = ai.compareTo(bi);
        if (cmp != 0) return cmp;
      } else if (ai is BigInt) {
        return -1;
      } else if (bi is BigInt) {
        return 1;
      } else {
        final cmp = ai.toString().compareTo(bi.toString());
        if (cmp != 0) return cmp;
      }
    }
    return 0;
  }

  static (List<BigInt>, List<Object>) _splitVersion(String version) {
    final dash = version.indexOf('-');
    final corePart = dash >= 0 ? version.substring(0, dash) : version;
    final prePart = dash >= 0 ? version.substring(dash + 1) : '';
    final core = corePart
        .split('.')
        .map((part) => BigInt.tryParse(part.trim()) ?? BigInt.zero)
        .toList(growable: false);
    final pre = prePart.isEmpty
        ? const <Object>[]
        : prePart
              .split('.')
              .map<Object>((part) {
                final n = BigInt.tryParse(part);
                return n ?? part;
              })
              .toList(growable: false);
    return (core, pre);
  }

  static String _versionChannel(String version) {
    final match = _releaseVersion.firstMatch(version);
    if (match == null || match.end != version.length) {
      throw const FormatException('发布版本格式无效');
    }
    return match.group(4) ?? 'stable';
  }

  static int _fileSize(dynamic value) {
    if (value is! num ||
        !value.isFinite ||
        value <= 0 ||
        value % 1 != 0 ||
        BigInt.from(value) > BigInt.from(9223372036854775807)) {
      throw const FormatException('安装包大小必须为有效的正整数');
    }
    return value.toInt();
  }

  static String _sha256(dynamic value) {
    if (value is! String || !_digest.hasMatch(value) || value.length != 64) {
      throw const FormatException('安装包 SHA256 无效');
    }
    return value.toLowerCase();
  }

  static String _httpUrl(dynamic value) {
    if (value is! String ||
        value.trim().isEmpty ||
        RegExp(r'[\x00-\x20\x7f]').hasMatch(value.trim())) {
      throw const FormatException('发布下载地址无效');
    }
    final uri = Uri.tryParse(value.trim());
    if (uri == null ||
        !uri.hasAuthority ||
        uri.host.isEmpty ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.port <= 0 ||
        uri.port > 65535) {
      throw const FormatException('发布下载地址必须为有效的 HTTP 地址');
    }
    return uri.toString();
  }

  static String? _optionalUrl(dynamic value) =>
      value == null || value == '' ? null : _httpUrl(value);

  String _pageForChannel(String channel) =>
      _downloadPageUrl ??
      (channel == 'stable'
          ? '${baseUrl.replaceFirst(RegExp(r'/+$'), '')}/index.html'
          : '${baseUrl.replaceFirst(RegExp(r'/+$'), '')}/channels/$channel/index.html');

  String get _rootIndexPageUrl =>
      '${baseUrl.replaceFirst(RegExp(r'/+$'), '')}/index.html';

  UpdateCheckResult _failed(String channel, String error) => UpdateCheckResult(
    status: UpdateCheckStatus.failed,
    currentVersion: currentVersion,
    latestVersion: currentVersion,
    channel: channel,
    channelLabel: channelLabel(channel),
    downloadPageUrl: const {'stable', 'rc', 'beta'}.contains(channel)
        ? (_downloadPageUrl ?? _rootIndexPageUrl)
        : null,
    sourceLabel: '自动检测',
    errorMessage: error,
  );

  Future<UpdateCheckResult> checkForUpdate({
    String channel = 'stable',
    bool allowGitHubFallback = true,
  }) async {
    final String normalizedChannel;
    try {
      normalizedChannel = normalizeChannel(channel);
    } on FormatException {
      return _failed(channel.trim().toLowerCase(), '更新频道无效');
    }
    if (_closed) return _failed(normalizedChannel, '应用已退出');
    final cancellation = RequestCancellation();
    final timer = Timer(timeout * 2, cancellation.cancel);
    final errors = <String>[];
    try {
      try {
        final uri = Uri.parse(manifestUrlForChannel(normalizedChannel));
        final json = await _getJson(uri, cancellation: cancellation);
        return _resultFromManifest(json, normalizedChannel);
      } catch (error) {
        // rc 子目录清单在 R2 上尚不存在（404）时，兼容仍托管在根目录的候选版清单。
        if (normalizedChannel == 'rc' &&
            error is HttpException &&
            error.message.contains('404') &&
            !cancellation.isCancelled) {
          try {
            final rootJson = await _getJson(
              Uri.parse(manifestUrlForChannel('stable')),
              cancellation: cancellation,
            );
            return _resultFromManifest(
              rootJson,
              normalizedChannel,
              pageUrlOverride: _rootIndexPageUrl,
            );
          } catch (_) {
            // 根清单同样不适用时保留原主源错误，继续备用源检查。
          }
        }
        errors.add(
          error is HttpException
              ? '主源 R2 返回 ${error.message}'
              : '主源 R2 ${safeUserError(error)}',
        );
      }
      if (_closed) return _failed(normalizedChannel, '应用已退出');
      if (cancellation.isCancelled) {
        return _failed(normalizedChannel, '更新检查超过总时限');
      }
      if (allowGitHubFallback && _githubApiUrl.trim().isNotEmpty) {
        try {
          return await _githubResult(normalizedChannel, cancellation);
        } catch (error) {
          errors.add('备用源 GitHub ${safeUserError(error)}');
        }
      }
      if (_closed) return _failed(normalizedChannel, '应用已退出');
      if (cancellation.isCancelled) {
        return _failed(normalizedChannel, '更新检查超过总时限');
      }
      return _failed(normalizedChannel, errors.join('；'));
    } finally {
      timer.cancel();
    }
  }

  UpdateCheckResult _resultFromManifest(
    Map<String, dynamic> json,
    String requestedChannel, {
    String? pageUrlOverride,
  }) {
    final versionRaw = json['version'];
    if (versionRaw is! String || versionRaw.isEmpty) {
      throw const FormatException('版本清单缺少 version 字段');
    }
    final legacyRc = versionRaw == '1.2.0' && requestedChannel == 'rc';
    final channel = legacyRc ? 'rc' : _versionChannel(versionRaw);
    if (channel != requestedChannel || json['channel'] != requestedChannel) {
      throw FormatException(
        '版本清单当前为${channelLabel(json['channel'] is String ? json['channel'] as String : '')}，非${channelLabel(requestedChannel)}',
      );
    }
    if (json.containsKey('tag') && json['tag'] != 'v$versionRaw') {
      throw const FormatException('版本清单标签与版本不一致');
    }
    final downloads = json['downloads'];
    Map<String, dynamic>? windowsDownload;
    if (downloads is Map<String, dynamic>) {
      final raw = downloads['windows-x64'];
      if (raw is Map<String, dynamic>) {
        windowsDownload = raw;
      }
    }

    if (windowsDownload == null ||
        windowsDownload['fileName'] != 'EasyTunnel-Setup-v$versionRaw.exe') {
      throw const FormatException('版本清单安装包名称与版本不一致');
    }
    final fileName = windowsDownload['fileName'] as String;
    final downloadUrl = _httpUrl(windowsDownload['url']);
    final fileSize = _fileSize(windowsDownload['size']);
    final sha256 = _sha256(windowsDownload['sha256']);
    if (legacyRc && sha256 != _legacyRcSha256) {
      throw const FormatException('历史候选版安装包摘要不一致');
    }
    final mirrorsRaw = json['mirrors'];
    if (mirrorsRaw != null && mirrorsRaw is! List) {
      throw const FormatException('版本清单镜像列表无效');
    }
    final mirrors = mirrorsRaw is List
        ? mirrorsRaw.map(_httpUrl).toList(growable: false)
        : const <String>[];

    final latestVersion = versionRaw;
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
      releaseNotesUrl: _optionalUrl(json['releaseNotesUrl']),
      downloadUrl: downloadUrl,
      downloadPageUrl: pageUrlOverride ?? _pageForChannel(channel),
      fileName: fileName,
      fileSize: fileSize,
      sha256: sha256,
      mirrors: mirrors,
      sourceLabel: 'Cloudflare R2 主源',
    );
  }

  UpdateCheckResult _resultFromGitHub(
    Map<String, dynamic> json,
    String requestedChannel,
  ) {
    final rawTag = json['tag_name'];
    if (rawTag is! String || rawTag.isEmpty || rawTag != rawTag.trim()) {
      throw const FormatException('GitHub Release 缺少 tag_name');
    }
    final latestVersion = rawTag.startsWith('v') || rawTag.startsWith('V')
        ? rawTag.substring(1)
        : rawTag;
    final isLegacyRc = latestVersion == '1.2.0' && requestedChannel == 'rc';
    if ((!isLegacyRc && _versionChannel(latestVersion) != requestedChannel) ||
        json['draft'] == true ||
        (json.containsKey('draft') && json['draft'] is! bool) ||
        (json.containsKey('prerelease') && json['prerelease'] is! bool) ||
        (!isLegacyRc &&
            (requestedChannel == 'stable'
                ? json['prerelease'] == true
                : json['prerelease'] != true)) ||
        (isLegacyRc && json['prerelease'] != true)) {
      throw const FormatException('GitHub Release 频道或发布状态不匹配');
    }
    final fileName = 'EasyTunnel-Setup-v$latestVersion.exe';
    final assets = json['assets'];
    if (assets is! List) throw const FormatException('GitHub Release 缺少安装包资产');
    final matching = assets
        .whereType<Map<String, dynamic>>()
        .where((asset) => asset['name'] == fileName)
        .toList();
    if (matching.length != 1 ||
        (matching.single['state'] != null &&
            matching.single['state'] != 'uploaded')) {
      throw const FormatException('GitHub Release 未提供唯一可用安装包');
    }
    final asset = matching.single;
    final downloadUrl = _httpUrl(asset['browser_download_url']);
    final fileSize = _fileSize(asset['size']);
    final rawDigest = asset['digest'];
    String? sha256;
    if (rawDigest != null) {
      if (rawDigest is! String || !rawDigest.startsWith('sha256:')) {
        throw const FormatException('GitHub 安装包摘要格式无效');
      }
      sha256 = _sha256(rawDigest.substring('sha256:'.length));
    }
    if (isLegacyRc && sha256 != _legacyRcSha256) {
      throw const FormatException('历史候选版安装包摘要不一致');
    }

    final htmlUrl = _optionalUrl(json['html_url']);
    final effectivePageUrl = htmlUrl ?? _githubReleasesPageUrl;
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
      releaseNotesUrl: htmlUrl,
      releaseNotesText: (json['body'] as String?)?.trim(),
      downloadUrl: downloadUrl,
      downloadPageUrl: effectivePageUrl,
      fileName: fileName,
      fileSize: fileSize,
      sha256: sha256,
      mirrors: [_githubReleasesPageUrl],
      sourceLabel: 'GitHub Releases 备用源',
    );
  }

  UpdateCheckResult _latestGitHub(List<dynamic> releases, String channel) {
    UpdateCheckResult? latest;
    for (final release in releases) {
      if (release is! Map<String, dynamic>) continue;
      final UpdateCheckResult candidate;
      try {
        candidate = _resultFromGitHub(release, channel);
      } on FormatException {
        continue;
      } on TypeError {
        continue;
      }
      if (latest == null ||
          compareVersions(candidate.latestVersion, latest.latestVersion) > 0) {
        latest = candidate;
      }
    }
    if (latest == null) {
      throw FormatException('当前没有已发布的${channelLabel(channel)}安装包');
    }
    return latest;
  }

  Future<UpdateCheckResult> _githubListResult(
    String channel,
    RequestCancellation cancellation, {
    required String listApiUrl,
  }) async {
    const perPage = 20;
    const maxPages = 50;
    final releases = <dynamic>[];
    for (var page = 1; page <= maxPages; page++) {
      final uri = Uri.parse(listApiUrl)
          .replace(queryParameters: {'per_page': '$perPage', 'page': '$page'});
      final decoded = await _getDecodedJson(uri, cancellation: cancellation);
      if (decoded is! List) throw const FormatException('GitHub 返回的发布列表无效');
      releases.addAll(decoded);
      if (decoded.length < perPage) return _latestGitHub(releases, channel);
    }
    throw const FormatException('GitHub 发布列表超过完整核对范围');
  }

  Future<UpdateCheckResult> _githubResult(
    String channel,
    RequestCancellation cancellation,
  ) async {
    if (_githubApiUrl != defaultGithubApiUrl || channel == 'stable') {
      try {
        final decoded = await _getDecodedJson(
          Uri.parse(_githubApiUrl),
          cancellation: cancellation,
        );
        if (decoded is Map<String, dynamic>) {
          return _resultFromGitHub(decoded, channel);
        }
        if (decoded is List) return _latestGitHub(decoded, channel);
        throw const FormatException('GitHub 返回的发布结构无效');
      } on HttpException catch (error) {
        // /releases/latest 仅返回非预发布版；尚无正式版时返回 404，改查发布列表确认。
        if (channel == 'stable' &&
            error.message.contains('404') &&
            _githubApiUrl.endsWith('/releases/latest')) {
          return _githubListResult(
            channel,
            cancellation,
            listApiUrl: _githubApiUrl.substring(
              0,
              _githubApiUrl.length - '/latest'.length,
            ),
          );
        }
        rethrow;
      }
    }
    return _githubListResult(
      channel,
      cancellation,
      listApiUrl: defaultGithubListApiUrl,
    );
  }

  Future<String?> fetchReleaseNotes(String? url, {int maxChars = 12000}) async {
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

  Future<Map<String, dynamic>> _getJson(
    Uri uri, {
    RequestCancellation? cancellation,
  }) async {
    final decoded = await _getDecodedJson(uri, cancellation: cancellation);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('响应不是有效的 JSON 对象');
    }
    return decoded;
  }

  Future<Object?> _getDecodedJson(
    Uri uri, {
    RequestCancellation? cancellation,
  }) async {
    final bytes = await _getBytes(uri, cancellation: cancellation);
    return jsonDecode(utf8.decode(bytes));
  }

  Future<String> _getText(Uri uri, {int maxBytes = 512 * 1024}) async {
    final bytes = await _getBytes(uri, maxBytes: maxBytes);
    return utf8.decode(bytes, allowMalformed: true);
  }

  Future<List<int>> _getBytes(
    Uri uri, {
    int maxBytes = 512 * 1024,
    RequestCancellation? cancellation,
  }) async {
    if (_closed) throw StateError('应用已退出');
    final builder = BytesBuilder(copy: false);
    await _requests.execute(
      'GET',
      uri,
      cancellation: cancellation,
      limits: RequestLimits(
        connect: timeout,
        headers: timeout,
        idle: timeout,
        total: timeout,
      ),
      headers: {
        HttpHeaders.userAgentHeader: 'EasyTunnel/$currentVersion',
        HttpHeaders.acceptHeader: 'application/json, text/plain, */*',
      },
      onHeaders: (response) {
        if (response.statusCode != HttpStatus.ok) {
          throw HttpException('HTTP ${response.statusCode}');
        }
      },
      onChunk: (chunk) {
        if (builder.length + chunk.length > maxBytes) {
          throw const FormatException('响应内容超过大小限制');
        }
        builder.add(chunk);
      },
    );
    if (_closed) throw StateError('应用已退出');
    if (cancellation?.isCancelled == true) throw TimeoutException('更新检查超过总时限');
    return builder.takeBytes();
  }

  void close() {
    _closed = true;
    _requests.close();
  }

  /// 下载更新安装包到临时目录，校验字节数、SHA256 与 PE 文件头后原子改名为最终 exe。
  Future<File> downloadUpdatePackage(
    UpdateCheckResult result, {
    void Function(int received, int total)? onProgress,
    RequestCancellation? cancellation,
    String? targetDirectory,
  }) async {
    final rawSha = result.sha256;
    if (rawSha == null || rawSha.length != 64 || !_digest.hasMatch(rawSha)) {
      throw const FormatException('安装包清单缺少有效的 SHA256 摘要，请前往下载页手动下载');
    }
    final expectedSha = rawSha.toLowerCase();
    final expectedSize = result.fileSize;
    if (expectedSize == null || expectedSize <= 0) {
      throw const FormatException('安装包清单缺少有效的文件大小');
    }
    var currentUrl = _httpUrl(result.downloadUrl);
    final rawName = result.fileName ?? 'EasyTunnel-Setup-v${result.latestVersion}.exe';
    final fileName =
        RegExp(r'^[A-Za-z0-9._-]+\.exe$').hasMatch(rawName)
            ? rawName
            : 'EasyTunnel-Setup-v${result.latestVersion}.exe';

    final sep = Platform.pathSeparator;
    final dir = Directory(
      targetDirectory ?? '${Directory.systemTemp.path}${sep}EasyTunnel-Updates',
    );
    await dir.create(recursive: true);
    final partFile = File('${dir.path}$sep$fileName.part');
    final finalFile = File('${dir.path}$sep$fileName');

    IOSink? sink;
    try {
      for (var hop = 0; hop < 5; hop++) {
        String? redirectTo;
        var received = 0;
        await _requests.execute(
          'GET',
          Uri.parse(currentUrl),
          limits: RequestLimits(
            connect: timeout,
            headers: timeout,
            idle: const Duration(seconds: 25),
            total: const Duration(minutes: 10),
          ),
          cancellation: cancellation,
          headers: {HttpHeaders.userAgentHeader: 'EasyTunnel/$currentVersion'},
          onHeaders: (res) {
            final code = res.statusCode;
            if (code >= 300 && code < 400) {
              redirectTo = res.headers.value(HttpHeaders.locationHeader);
              if (redirectTo == null || redirectTo!.trim().isEmpty) {
                throw const FormatException('下载重定向缺少目标地址');
              }
              throw _PackageRedirectException(redirectTo!);
            }
            if (code != HttpStatus.ok) throw HttpException('HTTP $code');
            sink?.close();
            sink = partFile.openWrite(mode: FileMode.writeOnly);
          },
          onChunk: (chunk) {
            final active = sink;
            if (active != null) active.add(chunk);
            received += chunk.length;
            onProgress?.call(received, expectedSize);
          },
        );

        if (redirectTo != null) {
          final next = Uri.parse(currentUrl).resolve(redirectTo!).toString();
          currentUrl = _httpUrl(next);
          continue;
        }
        break;
      }

      final active = sink;
      sink = null;
      if (active == null) throw StateError('安装包下载流未建立');
      await active.flush();
      await active.close();
      if (cancellation?.isCancelled == true) throw const RequestCancelledException();

      await _verifyPackageFile(partFile, expectedSha, expectedSize);
      if (await finalFile.exists()) await finalFile.delete();
      return await partFile.rename(finalFile.path);
    } catch (_) {
      final openSink = sink;
      sink = null;
      if (openSink != null) {
        try {
          await openSink.close();
        } catch (_) {}
      }
      try {
        if (await partFile.exists()) await partFile.delete();
      } catch (_) {}
      rethrow;
    }
  }

  /// 启动安装器前的二次核验：大小、SHA256 与 Windows PE (MZ) 文件头。
  static Future<void> verifyInstallerPackage(
    String filePath, {
    required String expectedSha256,
    required int expectedSize,
  }) =>
      _verifyPackageFile(File(filePath), expectedSha256, expectedSize);

  static Future<void> _verifyPackageFile(
    File file,
    String expectedSha256,
    int expectedSize,
  ) async {
    if (expectedSha256.length != 64 || !_digest.hasMatch(expectedSha256)) {
      throw const FormatException('预期 SHA256 摘要格式无效');
    }
    if (!await file.exists()) {
      throw FileSystemException('安装包文件不存在', file.path);
    }
    final actualSize = await file.length();
    if (actualSize != expectedSize) {
      throw FormatException('安装包大小与清单不符（预期 $expectedSize，实际 $actualSize）');
    }
    final handle = await file.open(mode: FileMode.read);
    try {
      final header = await handle.read(2);
      if (header.length < 2 || header[0] != 0x4D || header[1] != 0x5A) {
        throw const FormatException('安装包不是有效的 Windows 可执行程序（文件头无效）');
      }
    } finally {
      await handle.close();
    }
    final digest = await crypto.sha256.bind(file.openRead()).first;
    if (digest.toString().toLowerCase() != expectedSha256.toLowerCase()) {
      throw const FormatException('安装包 SHA256 校验不一致，已阻止运行');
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

class _PackageRedirectException implements Exception {
  final String location;
  const _PackageRedirectException(this.location);
}
