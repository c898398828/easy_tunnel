import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'request_executor.dart';

class CloudflareZone {
  final String id;
  final String name;
  final String accountId;

  const CloudflareZone({
    required this.id,
    required this.name,
    required this.accountId,
  });

  factory CloudflareZone.fromJson(Map<String, dynamic> json) {
    final account = (json['account'] as Map<String, dynamic>?) ?? {};
    return CloudflareZone(
      id: json['id'] as String,
      name: json['name'] as String,
      accountId: account['id'] as String? ?? '',
    );
  }
}

class CloudflareTunnelSummary {
  final String id;
  final String name;
  final String status;

  const CloudflareTunnelSummary({
    required this.id,
    required this.name,
    required this.status,
  });

  factory CloudflareTunnelSummary.fromJson(Map<String, dynamic> json) {
    return CloudflareTunnelSummary(
      id: json['id'] as String,
      name: json['name'] as String,
      status: (json['status'] as String?) ?? 'inactive',
    );
  }
}

class CloudflareCreatedTunnel {
  final String id;
  final String name;
  final String token;

  const CloudflareCreatedTunnel({
    required this.id,
    required this.name,
    required this.token,
  });
}

class CloudflareDnsRecord {
  final String id;
  final String type;
  final String name;
  final String content;
  final bool proxied;
  final int ttl;
  final Map<String, dynamic> attributes;

  const CloudflareDnsRecord({
    required this.id,
    required this.type,
    required this.name,
    required this.content,
    required this.proxied,
    this.ttl = 1,
    this.attributes = const {},
  });

  factory CloudflareDnsRecord.fromJson(Map<String, dynamic> json) {
    return CloudflareDnsRecord(
      id: json['id'] as String,
      type: (json['type'] as String?) ?? '',
      name: (json['name'] as String?) ?? '',
      content: (json['content'] as String?) ?? '',
      proxied: (json['proxied'] as bool?) ?? false,
      ttl: (json['ttl'] as num?)?.toInt() ?? 1,
      attributes: {
        for (final key in const [
          'priority',
          'data',
          'settings',
          'comment',
          'tags',
        ])
          if (json.containsKey(key)) key: json[key],
      },
    );
  }

  Map<String, dynamic> toPayload() => {
    ...attributes,
    'type': type,
    'name': name,
    'content': content,
    'proxied': proxied,
    'ttl': ttl,
  };

  Map<String, dynamic> toJson() => {'id': id, ...toPayload()};
}

class CloudflareApiException implements Exception {
  final int statusCode;
  final String message;
  final Uri? uri;

  const CloudflareApiException({
    required this.statusCode,
    required this.message,
    this.uri,
  });

  @override
  String toString() => 'Cloudflare API 响应错误 (HTTP $statusCode): $message';
}

/// 当 Cloudflare Tunnel 已创建，但后续获取 Token 失败且自动回滚删除也失败时抛出，
/// 便于上层记录待清理的云端孤儿资源。
class CloudflareOrphanTunnelException implements Exception {
  final String accountId;
  final String tunnelId;
  final String tunnelName;
  final Object cause;
  final Object cleanupError;

  const CloudflareOrphanTunnelException({
    required this.accountId,
    required this.tunnelId,
    required this.tunnelName,
    required this.cause,
    required this.cleanupError,
  });

  @override
  String toString() => 'Cloudflare Tunnel ($tunnelId) 已创建，运行凭据和回滚结果尚未确认';
}

class CloudflareCreateUnconfirmedException implements Exception {
  final String accountId;
  final String tunnelName;
  final Object cause;

  const CloudflareCreateUnconfirmedException({
    required this.accountId,
    required this.tunnelName,
    required this.cause,
  });

  @override
  String toString() => 'Cloudflare Tunnel 创建结果尚未确认，请核对本次创建操作';
}

class CloudflareDnsConflictException implements Exception {
  final String hostname;
  final String targetContent;
  final List<CloudflareDnsRecord> conflictingRecords;

  const CloudflareDnsConflictException({
    required this.hostname,
    required this.targetContent,
    required this.conflictingRecords,
  });

  String get summary {
    final details = conflictingRecords
        .map((r) => '${r.type} -> ${r.content}')
        .join('；');
    return '域名 $hostname 已被其他解析记录占用 ($details)';
  }

  @override
  String toString() => summary;
}

class CloudflareApiService {
  final String apiToken;
  final RequestExecutor _requests;
  final RequestLimits requestLimits;
  final bool Function()? isCurrent;
  final String baseUrl;
  Future<void> Function(
    Map<String, dynamic> previous,
    Map<String, dynamic> written,
  )?
  beforeTunnelRouteWrite;

  CloudflareApiService({
    required this.apiToken,
    HttpClient? client,
    this.baseUrl = _defaultBaseUrl,
    this.requestLimits = RequestLimits.api,
    this.isCurrent,
    RequestExecutor? requests,
  }) : _requests = requests ?? RequestExecutor(client: client);

  static const String _defaultBaseUrl = 'https://api.cloudflare.com/client/v4';
  static const Set<String> _cnameConflictingTypes = {
    'CNAME',
    'A',
    'AAAA',
    'ALIAS',
    'HTTPS',
    'SRV',
  };

  Future<Map<String, dynamic>> _request(
    String method,
    String path, {
    Map<String, dynamic>? body,
  }) async {
    if (isCurrent?.call() == false) throw const RequestCancelledException();
    final uri = Uri.parse('$baseUrl$path');
    final response = await _requests.execute(
      method,
      uri,
      limits: requestLimits,
      headers: {
        'Authorization': 'Bearer $apiToken',
        'Content-Type': 'application/json; charset=utf-8',
      },
      body: body == null ? null : utf8.encode(jsonEncode(body)),
    );
    if (isCurrent?.call() == false) throw const RequestCancelledException();
    final respText = utf8.decode(response.bytes);

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw CloudflareApiException(
        statusCode: response.statusCode,
        message: 'Cloudflare 请求返回 HTTP ${response.statusCode}',
        uri: uri,
      );
    }

    final Map<String, dynamic> json;
    try {
      json = jsonDecode(respText) as Map<String, dynamic>;
    } on FormatException {
      throw const FormatException('Cloudflare 返回的数据格式错误');
    } on TypeError {
      throw const FormatException('Cloudflare 返回的数据结构错误');
    }
    if (json['success'] != true) {
      throw Exception('Cloudflare API 请求未成功');
    }

    return json;
  }

  /// 生成 32 字节安全随机隧道密钥（Base64）
  static String generateTunnelSecret() {
    final rng = Random.secure();
    final bytes = List<int>.generate(32, (_) => rng.nextInt(256));
    return base64Encode(bytes);
  }

  /// 验证 API Token 是否有效 (兼容 User API Token 与 Account API Token cfat_*)
  Future<bool> verifyToken() async {
    // 1. 优先尝试直接访问 Zones 列表 (Account Token 与拥有 Zone 权限的 Token 均能验证)
    try {
      final res = await _request('GET', '/zones?status=active&per_page=1');
      if (res['success'] == true) return true;
    } catch (_) {}

    // 2. 回退验证 User Token
    try {
      final res = await _request('GET', '/user/tokens/verify');
      final result = (res['result'] as Map<String, dynamic>?) ?? {};
      return result['status'] == 'active';
    } catch (_) {
      return false;
    }
  }

  /// 获取当前账号下所有激活的托管主域名 (Zones)，自动翻页拉取全部结果
  Future<List<CloudflareZone>> listZones() async {
    final records = await _listResults('/zones', {'status': 'active'});
    return records.map(CloudflareZone.fromJson).toList();
  }

  /// 获取指定账户下的 Tunnel 列表，自动翻页拉取全部结果
  Future<List<CloudflareTunnelSummary>> listTunnels(String accountId) async {
    final records = await _listResults('/accounts/$accountId/cfd_tunnel', {
      'is_deleted': 'false',
    });
    return records.map(CloudflareTunnelSummary.fromJson).toList();
  }

  Future<List<Map<String, dynamic>>> _listResults(
    String path,
    Map<String, String> parameters,
  ) async {
    const perPage = 50;
    const maxPages = 50;
    final results = <Map<String, dynamic>>[];
    final ids = <String>{};
    int? expectedPages;
    int? expectedCount;
    for (var page = 1; page <= maxPages; page++) {
      final query = Uri(
        queryParameters: {
          ...parameters,
          'per_page': '$perPage',
          'page': '$page',
        },
      ).query;
      final res = await _request('GET', '$path?$query');
      final list = res['result'];
      if (list is! List) throw const FormatException('Cloudflare 列表结构无效');
      for (final record in list) {
        if (record is! Map<String, dynamic> ||
            record['id'] is! String ||
            (record['id'] as String).trim().isEmpty ||
            record['id'] != (record['id'] as String).trim() ||
            !ids.add(record['id'] as String)) {
          throw const FormatException('Cloudflare 列表身份缺失或重复');
        }
        results.add(record);
      }
      final resultInfo = res['result_info'];
      if (resultInfo != null && resultInfo is! Map<String, dynamic>) {
        throw const FormatException('Cloudflare 分页结构无效');
      }
      int? count(String field) {
        final info = resultInfo as Map<String, dynamic>?;
        if (info == null || !info.containsKey(field)) return null;
        final value = info[field];
        if (value is! num || !value.isFinite || value < 0 || value % 1 != 0) {
          throw const FormatException('Cloudflare 分页计数无效');
        }
        return value.toInt();
      }

      final totalPages = count('total_pages');
      final totalCount = count('total_count');
      if ((expectedPages != null && expectedPages != totalPages) ||
          (expectedCount != null && expectedCount != totalCount) ||
          (totalPages != null &&
              (totalPages > maxPages ||
                  (totalPages < page &&
                      !(totalPages == 0 && results.isEmpty))))) {
        throw const FormatException('Cloudflare 列表分页不完整或已变化');
      }
      expectedPages = totalPages;
      expectedCount = totalCount;
      if (totalPages != null) {
        if (page < totalPages) continue;
      } else if (list.length >= perPage) {
        continue;
      }
      if (expectedCount != null && expectedCount != results.length) {
        throw const FormatException('Cloudflare 列表条目不完整');
      }
      return results;
    }
    throw const FormatException('Cloudflare 列表超出完整同步范围');
  }

  /// 创建独立 Tunnel。响应丢失时按本次唯一名称核对同账号的完整列表。
  /// 已确认创建后取 Token 失败时，仅清理确认仍为空白配置的资源。
  Future<CloudflareCreatedTunnel> createTunnel({
    required String accountId,
    required String name,
  }) async {
    final Map<String, dynamic> response;
    try {
      response = await _request(
        'POST',
        '/accounts/$accountId/cfd_tunnel',
        body: {
          'name': name,
          'tunnel_secret': generateTunnelSecret(),
          'config_src': 'cloudflare',
        },
      );
    } catch (error) {
      if (error is CloudflareApiException &&
          error.statusCode >= 400 &&
          error.statusCode < 500 &&
          error.statusCode != 408) {
        rethrow;
      }
      return _resolveUnconfirmedCreation(
        accountId: accountId,
        tunnelName: name,
        cause: error,
      );
    }
    final result = response['result'];
    final rawId = result is Map<String, dynamic> ? result['id'] : null;
    final rawName = result is Map<String, dynamic> ? result['name'] : null;
    if (rawId is! String ||
        rawId.isEmpty ||
        rawId != rawId.trim() ||
        (rawName != null && rawName != name)) {
      return _resolveUnconfirmedCreation(
        accountId: accountId,
        tunnelName: name,
        cause: const FormatException('Cloudflare 创建响应身份无效'),
      );
    }
    final id = rawId;
    final createdName = rawName as String? ?? name;
    try {
      final rawToken = (result as Map<String, dynamic>)['token'];
      var token = rawToken is String ? rawToken.trim() : '';
      if (token.isEmpty) {
        token = await getTunnelToken(accountId, id);
      }
      if (token.isEmpty) {
        throw Exception('Cloudflare 创建 Tunnel 成功但未能获取运行 Token');
      }
      return CloudflareCreatedTunnel(id: id, name: createdName, token: token);
    } catch (e) {
      try {
        final configuration = await getTunnelConfiguration(
          accountId: accountId,
          tunnelId: id,
        );
        final ingress = configuration?['ingress'];
        if (ingress is! List) {
          throw StateError('新 Tunnel 配置尚未确认，保留资源供核对');
        }
        if (ingress.any(
          (rule) =>
              rule is! Map ||
              (rule['hostname'] as String? ?? '').isNotEmpty ||
              (rule['path'] as String? ?? '').isNotEmpty ||
              rule['service'] != 'http_status:404',
        )) {
          throw Exception('新 Tunnel 已配置其他路由，保留资源供人工核对');
        }
        await deleteTunnel(accountId: accountId, tunnelId: id, cascade: true);
      } catch (cleanupErr) {
        throw CloudflareOrphanTunnelException(
          accountId: accountId,
          tunnelId: id,
          tunnelName: createdName,
          cause: e,
          cleanupError: cleanupErr,
        );
      }
      rethrow;
    }
  }

  Future<CloudflareCreatedTunnel> _resolveUnconfirmedCreation({
    required String accountId,
    required String tunnelName,
    required Object cause,
  }) async {
    try {
      final matches = (await listTunnels(accountId))
          .where((tunnel) => tunnel.name == tunnelName)
          .toList();
      if (matches.length == 1) {
        final match = matches.single;
        final token = await getTunnelToken(accountId, match.id);
        if (token.trim().isNotEmpty) {
          return CloudflareCreatedTunnel(
            id: match.id,
            name: match.name,
            token: token,
          );
        }
      }
    } catch (_) {
      // 创建依据由调用方持久化，核对失败交由后续恢复。
    }
    throw CloudflareCreateUnconfirmedException(
      accountId: accountId,
      tunnelName: tunnelName,
      cause: cause,
    );
  }

  /// 删除指定的 Cloudflare Tunnel（cascade=true 会一并清理残留连接）
  Future<void> deleteTunnel({
    required String accountId,
    required String tunnelId,
    bool cascade = true,
  }) async {
    final suffix = cascade ? '?cascade=true' : '';
    try {
      await _request(
        'DELETE',
        '/accounts/$accountId/cfd_tunnel/$tunnelId$suffix',
      );
    } on CloudflareApiException catch (e) {
      if (e.statusCode == 404) return;
      rethrow;
    }
  }

  /// 获取隧道的运行长 Token (可直接用于拉起 cloudflared)
  Future<String> getTunnelToken(String accountId, String tunnelId) async {
    final res = await _request(
      'GET',
      '/accounts/$accountId/cfd_tunnel/$tunnelId/token',
    );
    return (res['result'] as String?) ?? '';
  }

  /// 查询某主域名下指定完整主机名的所有 DNS 记录（含 CNAME / A / AAAA 等）
  Future<List<CloudflareDnsRecord>> listDnsRecords({
    required String zoneId,
    required String hostname,
  }) async {
    final list = await _listResults('/zones/$zoneId/dns_records', {
      'name': hostname.trim().toLowerCase(),
    });
    return list.map(CloudflareDnsRecord.fromJson).toList();
  }

  /// 检查指定主机名是否与目标隧道存在 DNS 占用冲突
  Future<List<CloudflareDnsRecord>> findDnsConflicts({
    required String zoneId,
    required String hostname,
    String? expectedTunnelId,
    String? allowedRecordId,
  }) async {
    final records = await listDnsRecords(zoneId: zoneId, hostname: hostname);
    final expectedTarget = expectedTunnelId == null || expectedTunnelId.isEmpty
        ? null
        : '$expectedTunnelId.cfargotunnel.com'.toLowerCase();

    return records.where((r) {
      if (allowedRecordId != null &&
          allowedRecordId.isNotEmpty &&
          r.id == allowedRecordId) {
        return false;
      }
      final upperType = r.type.toUpperCase();
      if (!_cnameConflictingTypes.contains(upperType)) {
        return false;
      }
      if (upperType == 'CNAME' &&
          expectedTarget != null &&
          r.content.trim().toLowerCase() == expectedTarget) {
        return false;
      }
      return true;
    }).toList();
  }

  /// 自动在 Cloudflare Tunnel 中配置或更新 Ingress 路由映射
  ///
  /// - [replaceAll] 为 true 时仅适用于刚创建的全新空白 Tunnel，直接写入专属路由 + 兜底 404。
  /// - [replaceAll] 为 false 时会先严格读取现有配置；若读取异常（非 404）直接抛出，
  ///   保留不属于当前记录的所有其他路由、原有规则的 `originRequest` 以及自定义 catch-all 规则。
  /// - 默认规则原位更新，并通过 [expectedLocalPort] 核对旧服务地址，同域名路径规则保留原配置。
  Future<void> bindTunnelRoute({
    required String accountId,
    required String tunnelId,
    required String hostname,
    required int localPort,
    bool replaceAll = false,
    String? previousHostname,
    bool rejectExistingHostname = false,
    int? expectedLocalPort,
    void Function(Map<String, dynamic> previous, Map<String, dynamic> written)?
    onBeforeWrite,
  }) async {
    final normalizedHost = hostname.trim().toLowerCase();
    final normalizedPrev = previousHostname?.trim().toLowerCase();
    final sourceHost = normalizedPrev?.isNotEmpty == true
        ? normalizedPrev!
        : normalizedHost;
    final renaming = sourceHost != normalizedHost;
    Map<String, dynamic> configBody = {};
    final List<dynamic> ingressList = [];
    Map<String, dynamic> previousConfiguration = {};

    if (!replaceAll) {
      final existingConfig = await getTunnelConfiguration(
        accountId: accountId,
        tunnelId: tunnelId,
      );

      if (existingConfig != null) {
        previousConfiguration = Map<String, dynamic>.from(existingConfig);
        configBody = Map<String, dynamic>.from(existingConfig);
        final ingress = existingConfig['ingress'];
        if (ingress != null && ingress is! List) {
          throw Exception('远端 Ingress 配置格式无效，请人工核对');
        }
        ingressList.addAll(ingress as List? ?? []);
      }
    }

    final defaultRuleIndices = <int>[];
    var hasSourceRules = false;
    for (var index = 0; index < ingressList.length; index++) {
      final rule = ingressList[index];
      if (rule is! Map ||
          (rule['hostname'] != null && rule['hostname'] is! String) ||
          (rule['path'] != null && rule['path'] is! String)) {
        throw Exception('远端存在未识别的 Ingress 规则，请人工核对');
      }
      final ruleHost = (rule['hostname'] as String? ?? '').trim().toLowerCase();
      if (ruleHost == normalizedHost &&
          (renaming ||
              (rejectExistingHostname && normalizedPrev != normalizedHost))) {
        throw Exception('域名 $normalizedHost 已存在 Ingress 路由，请通过原绑定修改配置');
      }
      if (ruleHost == sourceHost) {
        hasSourceRules = true;
        if ((rule['path'] as String? ?? '').isEmpty) {
          defaultRuleIndices.add(index);
        }
      }
    }

    if (defaultRuleIndices.length > 1 ||
        (defaultRuleIndices.isEmpty &&
            (hasSourceRules || renaming || expectedLocalPort != null))) {
      throw Exception('域名 $sourceHost 未能确认唯一的默认 Ingress 路由，请人工核对');
    }

    late int defaultRuleIndex;
    if (defaultRuleIndices.isNotEmpty) {
      final index = defaultRuleIndices.single;
      final previousRule = Map<String, dynamic>.from(ingressList[index] as Map);
      if (expectedLocalPort != null &&
          previousRule['service'] != 'http://localhost:$expectedLocalPort') {
        throw Exception('域名 $sourceHost 的默认 Ingress 服务已被修改，请人工核对');
      }
      ingressList[index] = {
        ...previousRule,
        'hostname': normalizedHost,
        'service': 'http://localhost:$localPort',
      };
      defaultRuleIndex = index;
    } else {
      final catchAllIndex = ingressList.indexWhere(
        (rule) => _isCatchAllIngressRule(rule as Map),
      );
      defaultRuleIndex = catchAllIndex < 0 ? ingressList.length : catchAllIndex;
      ingressList.insert(defaultRuleIndex, {
        'hostname': normalizedHost,
        'service': 'http://localhost:$localPort',
      });
    }

    var shadowingRuleIndex = -1;
    for (var index = 0; index < defaultRuleIndex; index++) {
      final rule = ingressList[index] as Map;
      final ruleHost = (rule['hostname'] as String? ?? '').trim().toLowerCase();
      if ((rule['path'] as String? ?? '').isEmpty &&
          ruleHost != normalizedHost &&
          _matchesIngressHostname(ruleHost, normalizedHost)) {
        shadowingRuleIndex = index;
        break;
      }
    }
    if (shadowingRuleIndex >= 0) {
      final crossesPathRule = ingressList
          .sublist(shadowingRuleIndex, defaultRuleIndex)
          .any((rule) {
            final ruleHost = (rule['hostname'] as String? ?? '')
                .trim()
                .toLowerCase();
            return (rule['path'] as String? ?? '').isNotEmpty &&
                (_matchesIngressHostname(ruleHost, normalizedHost) ||
                    _matchesIngressHostname(normalizedHost, ruleHost));
          });
      if (crossesPathRule) {
        throw Exception('域名 $normalizedHost 被前置通配符遮蔽，调整优先级会覆盖现有路径规则，请人工核对');
      }
      final defaultRule = ingressList.removeAt(defaultRuleIndex);
      ingressList.insert(shadowingRuleIndex, defaultRule);
    }

    if (!ingressList.any((rule) => _isCatchAllIngressRule(rule as Map))) {
      ingressList.add({'service': 'http_status:404'});
    }

    configBody['ingress'] = ingressList;

    final previousSnapshot =
        jsonDecode(jsonEncode(previousConfiguration)) as Map<String, dynamic>;
    final writtenSnapshot =
        jsonDecode(jsonEncode(configBody)) as Map<String, dynamic>;
    await beforeTunnelRouteWrite?.call(previousSnapshot, writtenSnapshot);
    onBeforeWrite?.call(previousSnapshot, writtenSnapshot);

    await setTunnelConfiguration(
      accountId: accountId,
      tunnelId: tunnelId,
      configuration: configBody,
    );
  }

  static bool _isCatchAllIngressRule(Map rule) {
    final hostname = (rule['hostname'] as String? ?? '').trim();
    return (hostname.isEmpty || hostname == '*') &&
        (rule['path'] as String? ?? '').isEmpty;
  }

  static bool _matchesIngressHostname(String ruleHostname, String hostname) =>
      ruleHostname.isEmpty ||
      ruleHostname == '*' ||
      ruleHostname == hostname ||
      (ruleHostname.startsWith('*.') &&
          hostname.endsWith(ruleHostname.substring(1)));

  Future<Map<String, dynamic>?> getTunnelConfiguration({
    required String accountId,
    required String tunnelId,
  }) async {
    try {
      final response = await _request(
        'GET',
        '/accounts/$accountId/cfd_tunnel/$tunnelId/configurations',
      );
      return (response['result'] as Map<String, dynamic>?)?['config']
          as Map<String, dynamic>?;
    } on CloudflareApiException catch (error) {
      if (error.statusCode == 404) return null;
      rethrow;
    }
  }

  Future<void> setTunnelConfiguration({
    required String accountId,
    required String tunnelId,
    required Map<String, dynamic> configuration,
  }) async {
    await _request(
      'PUT',
      '/accounts/$accountId/cfd_tunnel/$tunnelId/configurations',
      body: {'config': configuration},
    );
  }

  static bool _sameJson(Object? left, Object? right) {
    if (left is Map && right is Map) {
      return left.length == right.length &&
          left.keys.every(
            (key) => right.containsKey(key) && _sameJson(left[key], right[key]),
          );
    }
    if (left is List && right is List) {
      return left.length == right.length &&
          List.generate(
            left.length,
            (index) => index,
          ).every((index) => _sameJson(left[index], right[index]));
    }
    return left == right;
  }

  /// 恢复本次修改的规则及原优先级，并保留并发添加的其他主机名。
  Future<bool> restoreTunnelRouteChange({
    required String accountId,
    required String tunnelId,
    required Set<String> hostnames,
    required Map<String, dynamic> previousConfiguration,
    required Map<String, dynamic> writtenConfiguration,
  }) async {
    final current = await getTunnelConfiguration(
      accountId: accountId,
      tunnelId: tunnelId,
    );
    final currentConfig = current ?? <String, dynamic>{};
    final currentRawIngress = currentConfig['ingress'];
    final previousRawIngress = previousConfiguration['ingress'];
    final writtenRawIngress = writtenConfiguration['ingress'];
    if ((currentRawIngress != null && currentRawIngress is! List) ||
        (previousRawIngress != null && previousRawIngress is! List) ||
        (writtenRawIngress != null && writtenRawIngress is! List)) {
      return false;
    }
    final currentIngress = List<dynamic>.from(currentRawIngress as List? ?? []);
    final previousIngress = List<dynamic>.from(
      previousRawIngress as List? ?? [],
    );
    final writtenIngress = List<dynamic>.from(writtenRawIngress as List? ?? []);
    if ([
      ...currentIngress,
      ...previousIngress,
      ...writtenIngress,
    ].any((rule) => rule is! Map)) {
      return false;
    }
    final normalizedHosts = hostnames
        .map((host) => host.trim().toLowerCase())
        .toSet();
    final addedCatchAllRules =
        previousIngress.any((rule) => _isCatchAllIngressRule(rule as Map))
        ? const <dynamic>[]
        : writtenIngress
              .where((rule) => _isCatchAllIngressRule(rule as Map))
              .toList();
    if (addedCatchAllRules.isNotEmpty &&
        (addedCatchAllRules.length != 1 ||
            currentIngress.any(
              (rule) =>
                  !normalizedHosts.contains(
                    (rule['hostname'] as String?)?.trim().toLowerCase(),
                  ) &&
                  !previousIngress.any(
                    (original) => _sameJson(original, rule),
                  ) &&
                  !_sameJson(addedCatchAllRules.single, rule),
            ))) {
      return false;
    }
    bool affected(dynamic rule) =>
        rule is Map &&
        (normalizedHosts.contains(
              (rule['hostname'] as String?)?.trim().toLowerCase(),
            ) ||
            addedCatchAllRules.any((catchAll) => _sameJson(catchAll, rule)));
    final previousRules = previousIngress.where(affected).toList();
    final writtenRules = writtenIngress.where(affected).toList();
    final currentRules = currentIngress.where(affected).toList();
    if (!_sameJson(currentRules, previousRules) &&
        !_sameJson(currentRules, writtenRules)) {
      return false;
    }

    // 未修改的规则作为位置锚点，同域名路径规则也参与核对原顺序。
    final anchors = <dynamic>[
      for (var index = 0; index < previousIngress.length; index++)
        if (!affected(previousIngress[index]) ||
            (index < writtenIngress.length &&
                _sameJson(previousIngress[index], writtenIngress[index])))
          previousIngress[index],
    ];
    bool isAnchor(dynamic rule) =>
        anchors.any((anchor) => _sameJson(anchor, rule));
    bool needsRestore(dynamic rule) => affected(rule) && !isAnchor(rule);
    final previousRestoredRules = previousIngress.where(needsRestore).toList();
    final currentRestoredRules = currentIngress.where(needsRestore).toList();
    var previousAnchorIndex = -1;
    for (final anchor in anchors) {
      final matches = <int>[
        for (var index = 0; index < currentIngress.length; index++)
          if (!needsRestore(currentIngress[index]) &&
              _sameJson(currentIngress[index], anchor))
            index,
      ];
      if (matches.length != 1 || matches.single <= previousAnchorIndex) {
        return false;
      }
      previousAnchorIndex = matches.single;
    }

    var mergedIngress = List<dynamic>.from(currentIngress);
    var restoredInPlace = false;
    if (previousRestoredRules.length == currentRestoredRules.length) {
      var restoredIndex = 0;
      for (var index = 0; index < mergedIngress.length; index++) {
        if (needsRestore(mergedIngress[index])) {
          mergedIngress[index] = previousRestoredRules[restoredIndex++];
        }
      }
      final originalRuleOrder = mergedIngress
          .where(
            (rule) =>
                previousIngress.any((original) => _sameJson(original, rule)),
          )
          .toList();
      restoredInPlace = _sameJson(originalRuleOrder, previousIngress);
    }
    if (!restoredInPlace) {
      if (anchors.isEmpty && previousRestoredRules.isNotEmpty) return false;
      mergedIngress = List<dynamic>.from(currentIngress);
      mergedIngress.removeWhere(needsRestore);
      var insertionIndex = mergedIngress.length;
      for (final rule in previousIngress.reversed) {
        if (needsRestore(rule)) {
          mergedIngress.insert(insertionIndex, rule);
        } else {
          insertionIndex = mergedIngress.indexWhere(
            (currentRule) => _sameJson(currentRule, rule),
          );
        }
      }
    }

    // 恢复旧优先级时，当前新增规则与恢复规则之间的相对顺序也须保持。
    if (previousRestoredRules.length == currentRestoredRules.length) {
      final currentPriority = <dynamic>[];
      var restoredIndex = 0;
      for (final rule in currentIngress) {
        if (isAnchor(rule)) continue;
        currentPriority.add(
          needsRestore(rule) ? previousRestoredRules[restoredIndex++] : rule,
        );
      }
      final restoredPriority = mergedIngress
          .where((rule) => !isAnchor(rule))
          .toList();
      if (!_sameJson(currentPriority, restoredPriority)) {
        return false;
      }
    } else if (previousRestoredRules.isNotEmpty &&
        currentIngress.any((rule) => !isAnchor(rule) && !needsRestore(rule))) {
      return false;
    }
    if (_sameJson(mergedIngress, currentIngress)) return true;
    final restoredConfiguration = {...currentConfig, 'ingress': mergedIngress};
    if (mergedIngress.isEmpty &&
        !previousConfiguration.containsKey('ingress')) {
      restoredConfiguration.remove('ingress');
    }
    await setTunnelConfiguration(
      accountId: accountId,
      tunnelId: tunnelId,
      configuration: restoredConfiguration,
    );
    return true;
  }

  /// 从共享 Tunnel 中移除单条指定主机名的 Ingress 路由，保留其他规则
  Future<void> removeTunnelRoute({
    required String accountId,
    required String tunnelId,
    required String hostname,
    int? expectedLocalPort,
  }) async {
    final normalizedHost = hostname.trim().toLowerCase();
    final existingConfig = await getTunnelConfiguration(
      accountId: accountId,
      tunnelId: tunnelId,
    );

    if (existingConfig == null || existingConfig['ingress'] is! List) return;
    final configBody = Map<String, dynamic>.from(existingConfig);
    final ingressList = List<dynamic>.from(existingConfig['ingress'] as List);
    if (expectedLocalPort != null &&
        ingressList.any(
          (item) =>
              item is Map &&
              (item['hostname'] as String?)?.trim().toLowerCase() ==
                  normalizedHost &&
              item['service'] != 'http://localhost:$expectedLocalPort',
        )) {
      throw Exception('域名 $normalizedHost 的 Ingress 已被修改，请人工核对');
    }
    final beforeLen = ingressList.length;
    ingressList.removeWhere((item) {
      if (item is Map) {
        final itemHost = (item['hostname'] as String?)?.trim().toLowerCase();
        if (itemHost == normalizedHost) return true;
      }
      return false;
    });
    if (ingressList.length == beforeLen) return;

    final hasCatchAll = ingressList.any((item) {
      if (item is Map) {
        final itemHost = (item['hostname'] as String?)?.trim();
        return itemHost == null || itemHost.isEmpty;
      }
      return false;
    });
    if (!hasCatchAll) {
      ingressList.add({'service': 'http_status:404'});
    }

    configBody['ingress'] = ingressList;
    await setTunnelConfiguration(
      accountId: accountId,
      tunnelId: tunnelId,
      configuration: configBody,
    );
  }

  /// 判断 Cloudflare API 异常是否为明确的 DNS 记录冲突/重复错误（而非权限、限流或超时）。
  static bool isDnsDuplicateApiError(CloudflareApiException error) {
    if (error.statusCode == 401 ||
        error.statusCode == 403 ||
        error.statusCode == 429 ||
        error.statusCode >= 500) {
      return false;
    }
    final msg = error.message.toLowerCase();
    return error.statusCode == 409 ||
        msg.contains('already exists') ||
        msg.contains('record with that host') ||
        msg.contains('duplicate') ||
        msg.contains('81053') ||
        msg.contains('81057') ||
        msg.contains('81058');
  }

  /// 自动在 Cloudflare 域名的 DNS 解析记录中添加或更新 CNAME 记录。
  ///
  /// 默认开启冲突保护（[allowOverwrite] == false）：若发现该域名已被指向其他目标的
  /// CNAME / A / AAAA 记录占用，抛出 [CloudflareDnsConflictException] 交由用户确认。
  /// 当 [createOnly] == true（用于自动生成专属子域名）时，严格禁止覆盖、复用或删除任何已有记录，
  /// 遇到预检查冲突或并发写入冲突均直接抛出 [CloudflareDnsConflictException]。
  /// 返回最终创建或更新的 DNS Record ID。
  Future<String> upsertDnsCnameRecord({
    required String zoneId,
    required String hostname,
    required String tunnelId,
    String? existingRecordId,
    bool allowOverwrite = false,
    bool createOnly = false,
  }) async {
    final normalizedHost = hostname.trim().toLowerCase();
    final cnameTarget = '$tunnelId.cfargotunnel.com';
    final effectiveAllowOverwrite = createOnly ? false : allowOverwrite;
    final records = await listDnsRecords(
      zoneId: zoneId,
      hostname: normalizedHost,
    );

    CloudflareDnsRecord? reusableRecord;
    final conflicting = <CloudflareDnsRecord>[];

    for (final r in records) {
      final upperType = r.type.toUpperCase();
      if (!createOnly &&
          existingRecordId != null &&
          existingRecordId.isNotEmpty &&
          r.id == existingRecordId) {
        reusableRecord = r;
        continue;
      }
      if (!_cnameConflictingTypes.contains(upperType)) {
        continue;
      }
      if (!createOnly &&
          upperType == 'CNAME' &&
          r.content.trim().toLowerCase() == cnameTarget.toLowerCase()) {
        reusableRecord ??= r;
        continue;
      }
      conflicting.add(r);
    }

    if (conflicting.isNotEmpty && !effectiveAllowOverwrite) {
      throw CloudflareDnsConflictException(
        hostname: normalizedHost,
        targetContent: cnameTarget,
        conflictingRecords: conflicting,
      );
    }

    // 确认覆盖时：若有可复用的 CNAME 冲突记录则更新它并清理其余冲突记录；
    // 若只有 A/AAAA 等非 CNAME 冲突，先删除再创建 CNAME；若中途失败则尽力恢复已删记录。
    final deletedSnapshots = <CloudflareDnsRecord>[];

    Future<void> restoreDeletedSnapshots() async {
      for (final snap in deletedSnapshots) {
        try {
          await createDnsRecord(
            zoneId: zoneId,
            type: snap.type,
            name: snap.name,
            content: snap.content,
            proxied: snap.proxied,
            ttl: snap.ttl,
            attributes: snap.attributes,
          );
        } catch (_) {}
      }
    }

    if (conflicting.isNotEmpty && effectiveAllowOverwrite) {
      if (reusableRecord == null) {
        for (final r in conflicting) {
          if (r.type.toUpperCase() == 'CNAME') {
            reusableRecord = r;
            break;
          }
        }
      }
      try {
        for (final r in conflicting) {
          if (reusableRecord != null && r.id == reusableRecord.id) continue;
          await deleteDnsRecord(zoneId: zoneId, recordId: r.id);
          deletedSnapshots.add(r);
        }
      } catch (_) {
        await restoreDeletedSnapshots();
        rethrow;
      }
    }

    final payload = {
      'type': 'CNAME',
      'name': normalizedHost,
      'content': cnameTarget,
      'proxied': true, // 开启 Cloudflare 代理以自动提供免费 SSL 证书
      'ttl': 1, // 1 = Auto TTL
    };

    if (!createOnly &&
        reusableRecord != null &&
        reusableRecord.type.toUpperCase() == 'CNAME') {
      try {
        final res = await _request(
          'PUT',
          '/zones/$zoneId/dns_records/${reusableRecord.id}',
          body: payload,
        );
        final updatedId =
            (res['result'] as Map<String, dynamic>?)?['id'] as String?;
        return updatedId ?? reusableRecord.id;
      } catch (_) {
        await restoreDeletedSnapshots();
        rethrow;
      }
    }

    if (!createOnly && reusableRecord != null) {
      try {
        await deleteDnsRecord(zoneId: zoneId, recordId: reusableRecord.id);
        deletedSnapshots.add(reusableRecord);
      } catch (_) {
        await restoreDeletedSnapshots();
        rethrow;
      }
    }

    try {
      final res = await _request(
        'POST',
        '/zones/$zoneId/dns_records',
        body: payload,
      );
      final createdId =
          (res['result'] as Map<String, dynamic>?)?['id'] as String?;
      return createdId ?? '';
    } on CloudflareApiException catch (e) {
      await restoreDeletedSnapshots();
      if (createOnly && isDnsDuplicateApiError(e)) {
        List<CloudflareDnsRecord> latest = const [];
        try {
          latest = await listDnsRecords(
            zoneId: zoneId,
            hostname: normalizedHost,
          );
        } catch (_) {}
        throw CloudflareDnsConflictException(
          hostname: normalizedHost,
          targetContent: cnameTarget,
          conflictingRecords: latest,
        );
      }
      rethrow;
    } catch (_) {
      await restoreDeletedSnapshots();
      rethrow;
    }
  }

  /// 查询单条 DNS 解析记录详情（404 返回 null）
  Future<CloudflareDnsRecord?> getDnsRecord({
    required String zoneId,
    required String recordId,
  }) async {
    try {
      final res = await _request('GET', '/zones/$zoneId/dns_records/$recordId');
      final result = res['result'] as Map<String, dynamic>?;
      if (result == null) return null;
      return CloudflareDnsRecord.fromJson(result);
    } on CloudflareApiException catch (e) {
      if (e.statusCode == 404) return null;
      rethrow;
    }
  }

  /// 仅当 DNS 记录当前仍然是指向 [expectedTunnelId] 的 CNAME 时才执行删除。
  ///
  /// 防止多设备覆盖同名域名（Cloudflare PUT 复用相同 recordId）后，
  /// 旧设备删除记录时误删新设备正在使用的 DNS。
  /// 返回 true 表示已确认归属并执行删除，false 表示记录不存在或已归属其他目标而安全跳过。
  Future<bool> deleteDnsRecordIfTargetsTunnel({
    required String zoneId,
    required String recordId,
    required String expectedTunnelId,
    String? expectedHostname,
  }) async {
    final record = await getDnsRecord(zoneId: zoneId, recordId: recordId);
    if (record == null) return false;
    final expectedTarget = '$expectedTunnelId.cfargotunnel.com'.toLowerCase();
    final sameType = record.type.trim().toUpperCase() == 'CNAME';
    final sameTarget = record.content.trim().toLowerCase() == expectedTarget;
    final sameHost =
        expectedHostname == null ||
        expectedHostname.trim().isEmpty ||
        record.name.trim().toLowerCase() ==
            expectedHostname.trim().toLowerCase();
    if (!sameType || !sameTarget || !sameHost) {
      return false;
    }
    await deleteDnsRecord(zoneId: zoneId, recordId: recordId);
    return true;
  }

  /// 当 DNS 写入结果未知（如 POST 超时/断流未拿到 recordId）时，按域名查询所有记录，
  /// 仅删除明确属于 [expectedTunnelId] 的 CNAME 记录，绝不触碰其他记录。
  /// 返回实际删除的记录条数。
  Future<int> deleteDnsRecordsIfTargetsTunnelByHost({
    required String zoneId,
    required String hostname,
    required String expectedTunnelId,
  }) async {
    final normalizedHost = hostname.trim().toLowerCase();
    final expectedTarget = '$expectedTunnelId.cfargotunnel.com'.toLowerCase();
    final records = await listDnsRecords(
      zoneId: zoneId,
      hostname: normalizedHost,
    );
    var deleted = 0;
    for (final r in records) {
      if (r.type.trim().toUpperCase() != 'CNAME') continue;
      if (r.name.trim().toLowerCase() != normalizedHost) continue;
      if (r.content.trim().toLowerCase() != expectedTarget) continue;
      await deleteDnsRecord(zoneId: zoneId, recordId: r.id);
      deleted += 1;
    }
    return deleted;
  }

  /// 创建单条 DNS 记录，返回新记录 ID。
  Future<String> createDnsRecord({
    required String zoneId,
    required String type,
    required String name,
    required String content,
    bool proxied = false,
    int ttl = 1,
    Map<String, dynamic> attributes = const {},
  }) async {
    final res = await _request(
      'POST',
      '/zones/$zoneId/dns_records',
      body: {
        ...attributes,
        'type': type,
        'name': name,
        'content': content,
        'proxied': proxied,
        'ttl': ttl,
      },
    );
    final createdId =
        (res['result'] as Map<String, dynamic>?)?['id'] as String?;
    return createdId ?? '';
  }

  /// 更新单条 DNS 记录，返回记录 ID。
  Future<String> updateDnsRecord({
    required String zoneId,
    required String recordId,
    required String type,
    required String name,
    required String content,
    bool proxied = false,
    int ttl = 1,
    Map<String, dynamic> attributes = const {},
  }) async {
    final res = await _request(
      'PUT',
      '/zones/$zoneId/dns_records/$recordId',
      body: {
        ...attributes,
        'type': type,
        'name': name,
        'content': content,
        'proxied': proxied,
        'ttl': ttl,
      },
    );
    final updatedId =
        (res['result'] as Map<String, dynamic>?)?['id'] as String?;
    return updatedId ?? recordId;
  }

  /// 回滚被本次覆盖写入的 DNS 记录，尽量恢复到 [previousRecords] 快照。
  ///
  /// - 仅在当前 DNS 仍指向 [expectedTunnelId] 时才覆盖或删除，避免误伤并发写入；
  /// - 若原本为复用更新的 CNAME 记录，则通过 PUT 恢复原目标与 proxied；
  /// - 若原本为 A/AAAA 等已删除记录，则先删掉新建的 CNAME 再重建原记录；
  /// - 仅当全部恢复步骤均成功时返回 true，调用方才可安全删除新建 Tunnel。
  Future<bool> restoreOverwrittenDnsRecords({
    required String zoneId,
    required String hostname,
    required String expectedTunnelId,
    String? writtenRecordId,
    required List<CloudflareDnsRecord> previousRecords,
  }) async {
    final normalizedHost = hostname.trim().toLowerCase();
    final originalRecords = previousRecords
        .where(
          (r) =>
              r.name.trim().toLowerCase() == normalizedHost &&
              _cnameConflictingTypes.contains(r.type.trim().toUpperCase()),
        )
        .toList();
    final currentRecords =
        (await listDnsRecords(zoneId: zoneId, hostname: normalizedHost))
            .where(
              (record) => _cnameConflictingTypes.contains(
                record.type.trim().toUpperCase(),
              ),
            )
            .toList();
    bool sameRecord(CloudflareDnsRecord left, CloudflareDnsRecord right) =>
        _sameJson(left.toPayload(), right.toPayload());
    final expectedTarget = '$expectedTunnelId.cfargotunnel.com'.toLowerCase();
    final trimmedRecordId = writtenRecordId?.trim() ?? '';

    // 先检查全部记录，再进行任何恢复写入。原值相同的记录保持原样。
    for (final current in currentRecords) {
      if (originalRecords.any((original) => sameRecord(original, current))) {
        continue;
      }
      if (current.type.toUpperCase() != 'CNAME' ||
          current.content.trim().toLowerCase() != expectedTarget ||
          !current.proxied ||
          current.ttl != 1 ||
          (trimmedRecordId.isNotEmpty && current.id != trimmedRecordId)) {
        return false;
      }
    }

    final restoredOriginalIds = <String>{};
    for (final current in currentRecords) {
      final unchanged = originalRecords.where(
        (original) => sameRecord(original, current),
      );
      if (unchanged.isNotEmpty) {
        restoredOriginalIds.add(unchanged.first.id);
        continue;
      }
      final verified = await getDnsRecord(zoneId: zoneId, recordId: current.id);
      if (verified == null || !sameRecord(verified, current)) return false;
      final original = originalRecords
          .where((record) => record.id == current.id)
          .firstOrNull;
      if (original != null && original.type.toUpperCase() == 'CNAME') {
        await updateDnsRecord(
          zoneId: zoneId,
          recordId: current.id,
          type: original.type,
          name: original.name,
          content: original.content,
          proxied: original.proxied,
          ttl: original.ttl,
          attributes: original.attributes,
        );
        restoredOriginalIds.add(original.id);
      } else {
        final deleted = await deleteDnsRecordIfTargetsTunnel(
          zoneId: zoneId,
          recordId: current.id,
          expectedTunnelId: expectedTunnelId,
          expectedHostname: normalizedHost,
        );
        if (!deleted) return false;
      }
    }

    for (final original in originalRecords) {
      if (restoredOriginalIds.contains(original.id)) continue;
      await createDnsRecord(
        zoneId: zoneId,
        type: original.type,
        name: original.name,
        content: original.content,
        proxied: original.proxied,
        ttl: original.ttl,
        attributes: original.attributes,
      );
    }
    return true;
  }

  /// 删除指定的 DNS 解析记录（404 视为已清理）
  Future<void> deleteDnsRecord({
    required String zoneId,
    required String recordId,
  }) async {
    try {
      await _request('DELETE', '/zones/$zoneId/dns_records/$recordId');
    } on CloudflareApiException catch (e) {
      if (e.statusCode == 404) return;
      rethrow;
    }
  }

  void close() {
    _requests.close();
  }
}
