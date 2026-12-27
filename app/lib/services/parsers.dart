final _httpStatusField = RegExp(
  r'(?:^|\s)status[=:]\s*"?([1-5]\d{2})\b',
  caseSensitive: false,
);
final _httpStatusLine = RegExp(
  r'(?:^|\s)(?:HTTP/\d(?:\.\d)?"?|->)\s+([1-5]\d{2})\b',
  caseSensitive: false,
);
final _httpMethodStatus = RegExp(
  r'\b(?:GET|POST|PUT|DELETE|PATCH|HEAD|OPTIONS)\s+/\S*\s+([1-5]\d{2})\b',
  caseSensitive: false,
);
final _httpOk = RegExp(r'(?:^|\s)200 OK\b', caseSensitive: false);

/// 优先读取明确的状态字段，避免把 URL、端口和耗时中的数字当作状态码。
int? parseHttpAccessStatus(String line) {
  final match =
      _httpStatusField.firstMatch(line) ??
      _httpStatusLine.firstMatch(line) ??
      _httpMethodStatus.firstMatch(line);
  if (match != null) return int.parse(match.group(1)!);
  return _httpOk.hasMatch(line) ? 200 : null;
}

class DockerContainer {
  final String id;
  final String name;
  final Set<int> hostPorts;
  final String status;

  const DockerContainer({
    required this.id,
    required this.name,
    required this.hostPorts,
    required this.status,
  });

  String get label => hostPorts.isEmpty ? name : '$name:${hostPorts.first}';
}

/// 从 `netstat -ano -p tcp` 输出中找出处于 LISTENING 且监听 [port] 的 PID。
int? parseNetstatListeningPid(String output, int port) {
  for (final raw in output.split(RegExp(r'\r?\n'))) {
    final line = raw.trim();
    if (!line.startsWith('TCP')) continue;
    final cols = line.split(RegExp(r'\s+'));
    if (cols.length < 5) continue;
    if (cols[3] != 'LISTENING') continue;
    final local = cols[1];
    final sep = local.lastIndexOf(':');
    if (sep <= 0) continue;
    final localPort = int.tryParse(local.substring(sep + 1));
    if (localPort != port) continue;
    return int.tryParse(cols.last);
  }
  return null;
}

/// 从 `tasklist /FO CSV /NH` 输出中取第一行的进程名（第一个引号字段）。
String? parseTasklistName(String csvOutput) {
  for (final raw in csvOutput.split(RegExp(r'\r?\n'))) {
    final line = raw.trim();
    if (line.isEmpty) continue;
    final m = RegExp(r'^"([^"]+)"').firstMatch(line);
    if (m != null) return m.group(1);
  }
  return null;
}

/// 解析 `docker ps --format "{{.ID}}|{{.Names}}|{{.Ports}}|{{.Status}}"` 输出。
List<DockerContainer> parseDockerPs(String output) {
  final result = <DockerContainer>[];
  for (final raw in output.split(RegExp(r'\r?\n'))) {
    final line = raw.trim();
    if (line.isEmpty) continue;
    final parts = line.split('|');
    if (parts.length < 4) continue;
    final ports = <int>{};
    for (final m in RegExp(r':(\d+)->').allMatches(parts[2])) {
      final p = int.tryParse(m.group(1)!);
      if (p != null) ports.add(p);
    }
    result.add(
      DockerContainer(
        id: parts[0],
        name: parts[1],
        hostPorts: ports,
        status: parts[3],
      ),
    );
  }
  return result;
}

/// 规范化公网域名 / 出口地址（去除协议前缀、路径与首尾空白并转小写）。
String normalizePublicEndpoint(String raw) {
  var value = raw.trim().toLowerCase();
  if (value.isEmpty) return '';
  if (value.startsWith('https://')) {
    value = value.substring('https://'.length);
  } else if (value.startsWith('http://')) {
    value = value.substring('http://'.length);
  }
  final slash = value.indexOf('/');
  if (slash >= 0) {
    value = value.substring(0, slash);
  }
  return value.trim();
}

/// 判断一行日志是否为错误、告警或帮助/文档提示行，防止误将错误信息里的 URL 识别为已上线公网入口。
bool looksLikeErrorOrHelpLine(String line) {
  final l = line.toLowerCase();
  return l.contains('err_ngrok_') ||
      l.contains('lvl=eror') ||
      l.contains('lvl=error') ||
      l.contains('level=error') ||
      RegExp(r'(?:^|\s)err(?:\s|:|$)').hasMatch(l) ||
      l.contains('error:') ||
      l.contains('error="') ||
      l.contains('failed') ||
      l.contains('already online') ||
      l.contains('simultaneous ngrok') ||
      l.contains('provisioning failed') ||
      l.contains('too many requests') ||
      l.contains('status 429') ||
      l.contains('see https://') ||
      l.contains('ngrok.com/docs') ||
      l.contains('dashboard.ngrok.com') ||
      l.contains('usage:');
}

/// 从任意一行子进程输出中提取分配到的公网 URL（忽略错误/帮助行中的链接）。
String? extractPublicUrl(String line) {
  if (looksLikeErrorOrHelpLine(line)) return null;
  final cf = RegExp(r'https://[a-zA-Z0-9-]+\.trycloudflare\.com')
      .firstMatch(line);
  if (cf != null) return cf.group(0);
  final ng = RegExp(r'https://[a-zA-Z0-9.-]+\.ngrok(?:-free)?\.(?:app|dev|io)')
      .firstMatch(line);
  if (ng != null) return ng.group(0);
  return null;
}

/// 按服务商协议严格提取公网入口 URL，避免把帮助链接或报错信息中的地址当成上线信号。
String? extractProviderPublicUrl(
  String provider,
  String line, {
  String? customDomain,
}) {
  if (looksLikeErrorOrHelpLine(line)) return null;

  if (provider == 'cloudflare') {
    final cf = RegExp(r'https://[a-zA-Z0-9-]+\.trycloudflare\.com')
        .firstMatch(line);
    return cf?.group(0);
  }

  if (provider == 'ngrok') {
    final lower = line.toLowerCase();
    final isStartupSignal =
        lower.contains('forwarding') ||
        lower.contains('started tunnel') ||
        RegExp(r'(?:^|\s)url=https://', caseSensitive: false).hasMatch(line);
    if (!isStartupSignal) return null;

    final ng = RegExp(
      r'https://[a-zA-Z0-9.-]+\.ngrok(?:-free)?\.(?:app|dev|io)',
    ).firstMatch(line);
    if (ng != null) return ng.group(0);

    final normalizedCustom = customDomain != null
        ? normalizePublicEndpoint(customDomain)
        : '';
    if (normalizedCustom.isNotEmpty) {
      final escaped = RegExp.escape(normalizedCustom);
      final customMatch = RegExp(
        'https://$escaped(?::\\d+)?',
        caseSensitive: false,
      ).firstMatch(line);
      if (customMatch != null) return customMatch.group(0);
    }

    final urlAttr = RegExp(
      r'(?:^|\s)(?:url=|forwarding\s+)(https://[a-zA-Z0-9.-]+(?::\d+)?)',
      caseSensitive: false,
    ).firstMatch(line);
    if (urlAttr != null) {
      final candidate = urlAttr.group(1)!;
      final host = normalizePublicEndpoint(candidate);
      if (host.isNotEmpty &&
          host != 'localhost' &&
          !host.startsWith('127.') &&
          host != 'ngrok.com' &&
          !host.endsWith('.ngrok.com')) {
        return candidate;
      }
    }
  }

  return null;
}

/// 判断是否为 Cloudflare 隧道连接建立完成信号。
bool isCloudflareConnectionRegistered(String line) {
  if (looksLikeErrorOrHelpLine(line)) return false;
  return line.contains('Registered tunnel connection');
}

/// 判断是否为 Cloudflare Quick Tunnel 申请阶段 429 限流（不误伤运行中业务请求返回的 429，
/// 也不误伤随机子域名包含 429 如 `https://demo-429.trycloudflare.com` 的正常上线日志）。
bool isCloudflareQuickRateLimit(String line) {
  final l = line.toLowerCase();
  final hasQuickContext =
      l.contains('quick tunnel') ||
      l.contains('trycloudflare.com') ||
      l.contains('provisioning failed');
  if (!hasQuickContext) return false;

  // 先剥离 URL 与 trycloudflare 域名片段，避免把子域名里的 "429" 误判为 HTTP 429 状态码。
  final stripped = l
      .replaceAll(RegExp(r'https?://\S+'), ' ')
      .replaceAll(RegExp(r'[a-z0-9-]+\.trycloudflare\.com'), ' ');

  final has429Token =
      stripped.contains('too many requests') ||
      RegExp(r'(?:^|[\s:,=(\[])429(?:$|[\s:,;)\].!])').hasMatch(stripped);
  if (!has429Token) return false;

  return stripped.contains('too many requests') ||
      stripped.contains('status') ||
      stripped.contains('failed') ||
      stripped.contains('error') ||
      stripped.contains('err') ||
      stripped.contains('rate limit') ||
      stripped.contains('requesting') ||
      stripped.contains('unable to') ||
      stripped.contains('provisioning');
}

/// 从限流日志中提取 `Retry-After` 秒数（如有）。
int? extractRetryAfterSeconds(String line) {
  final m = RegExp(
    r'retry[-_\s]?after\s*[:=]\s*(\d+)',
    caseSensitive: false,
  ).firstMatch(line);
  if (m == null) return null;
  final seconds = int.tryParse(m.group(1)!);
  if (seconds == null || seconds <= 0) return null;
  return seconds.clamp(1, 3600);
}

/// 判断是否为 ngrok 公网出口已被占用错误（ERR_NGROK_334）。
bool isNgrokEndpointOnlineError(String line) {
  final l = line.toLowerCase();
  return l.contains('err_ngrok_334') ||
      (l.contains('already online') &&
          (l.contains('endpoint') || l.contains('ngrok')));
}

/// 判断是否为 ngrok 账号同时在线代理会话超限错误（ERR_NGROK_108）。
bool isNgrokSessionLimitError(String line) {
  final l = line.toLowerCase();
  return l.contains('err_ngrok_108') ||
      l.contains('simultaneous ngrok agent session') ||
      (l.contains('agent session') && l.contains('limited to'));
}

/// 若 ERR_NGROK_108 日志中明确给出了并发会话上限数字则提取，否则返回 null（不硬编码猜测）。
int? extractNgrokSessionLimit(String line) {
  final patterns = [
    RegExp(r'limited to\s+(\d+)\s+simultaneous', caseSensitive: false),
    RegExp(
      r'limit(?:ed)? to\s+(\d+)\s+(?:concurrent\s+)?(?:ngrok\s+)?agent',
      caseSensitive: false,
    ),
    RegExp(r'maximum of\s+(\d+)\s+simultaneous', caseSensitive: false),
    RegExp(
      r'(\d+)\s+simultaneous\s+ngrok\s+agent\s+session',
      caseSensitive: false,
    ),
  ];
  for (final re in patterns) {
    final m = re.firstMatch(line);
    if (m != null) {
      final parsed = int.tryParse(m.group(1)!);
      if (parsed != null && parsed > 0) return parsed;
    }
  }
  return null;
}

/// 判断一行日志是否为认证/Token 错误。
bool looksLikeAuthError(String line) {
  final l = line.toLowerCase();
  return l.contains('authentication failed') ||
      l.contains('invalid token') ||
      l.contains('invalid authtoken') ||
      l.contains('err_ngrok_105') ||
      l.contains('err_ngrok_107') ||
      l.contains('err_ngrok_401') ||
      l.contains('unauthorized');
}

/// 判断一行日志是否为参数/域名配置错误（不可自动重试）。
bool looksLikeParamError(String line) {
  final l = line.toLowerCase();
  return l.contains('err_ngrok_302') ||
      l.contains('err_ngrok_313') ||
      l.contains('err_ngrok_314') ||
      l.contains('err_ngrok_315') ||
      l.contains('err_ngrok_320') ||
      l.contains('invalid domain') ||
      l.contains('invalid hostname') ||
      l.contains('unknown flag') ||
      l.contains('flag provided but not defined') ||
      l.contains('domain is not reserved') ||
      l.contains('not allowed to bind');
}

/// 判断一行日志是否为短暂网络抖动/连接中断错误（允许短退避重试）。
bool looksLikeTransientNetworkError(String line) {
  final l = line.toLowerCase();
  return l.contains('i/o timeout') ||
      l.contains('connection reset') ||
      l.contains('connection refused') ||
      l.contains('no such host') ||
      l.contains('dial tcp') ||
      l.contains('network is unreachable') ||
      l.contains('failed to dial') ||
      l.contains('tls handshake timeout') ||
      l.contains('context deadline exceeded') ||
      l.contains('temporary failure in name resolution') ||
      l.contains('broken pipe') ||
      l.contains('failed to connect to edge') ||
      RegExp(r'\beof\b').hasMatch(l);
}

class TunnelStats {
  final int totalRequests;
  final int successCount;
  final int errorCount;
  final double? avgLatencyMs;

  const TunnelStats({
    required this.totalRequests,
    required this.successCount,
    required this.errorCount,
    this.avgLatencyMs,
  });
}

/// 解析 Cloudflare Prometheus metrics 文本输出
int? parseCounterSample(String value) {
  final sample = RegExp(r'^([+-]?)(\d+(?:\.\d*)?|\.\d+)(?:[eE]([+-]?\d+))?$')
      .firstMatch(value);
  if (sample == null) return null;
  final mantissa = sample.group(2)!;
  final point = mantissa.indexOf('.');
  final fractionalLength = point < 0 ? 0 : mantissa.length - point - 1;
  var digits = mantissa.replaceAll('.', '').replaceFirst(RegExp(r'^0+'), '');
  if (digits.isEmpty) return 0;
  if (sample.group(1) == '-') return null;
  final exponent = int.tryParse(sample.group(3) ?? '0');
  if (exponent == null ||
      exponent > fractionalLength + 19 ||
      exponent < -digits.length) {
    return null;
  }
  final shift = exponent - fractionalLength;
  if (shift < 0) {
    final places = -shift;
    if (places >= digits.length ||
        !RegExp(r'^0+$').hasMatch(digits.substring(digits.length - places))) {
      return null;
    }
    digits = digits.substring(0, digits.length - places);
  } else if (shift > 0) {
    if (digits.length + shift > 19) return null;
    digits += List.filled(shift, '0').join();
  }
  return int.tryParse(digits);
}

TunnelStats? parseCloudflarePrometheusMetrics(String body) {
  int? samples(String name, {bool required = false}) {
    final prefix = RegExp(
      '^${RegExp.escape(name)}'
      r'(?=[{\s]|$)',
    );
    final samplePattern = RegExp(
      '^${RegExp.escape(name)}'
      r'(?:\{(?:[^"{}]|"(?:\\.|[^"\\])*")*\})?\s+([^\s]+)',
    );
    final lines = body.split('\n').where(prefix.hasMatch).toList();
    if (lines.isEmpty) return required ? null : 0;
    var sum = 0;
    for (final line in lines) {
      final match = samplePattern.firstMatch(line);
      if (match == null) return null;
      final count = parseCounterSample(match.group(1)!);
      if (count == null || count > 9223372036854775807 - sum) return null;
      sum += count;
    }
    return sum;
  }

  final total = samples('cloudflared_tunnel_total_requests', required: true);
  final errors = samples('cloudflared_tunnel_request_errors');
  if (total == null || errors == null || errors > total) return null;
  return TunnelStats(
    totalRequests: total,
    successCount: total - errors,
    errorCount: errors,
  );
}

/// 解析 ngrok /api/tunnels 和 /api/requests/http 输出。
///
/// 当提供 [expectedPublicUrl] 或 [expectedPort] 时，仅匹配对应的隧道条目，
/// 避免多条 ngrok 隧道并发运行时错误串读其他进程的 4040/4041 统计。
TunnelStats? parseNgrokMetrics(
  Map<String, dynamic> tunnelsJson, [
  Map<String, dynamic>? requestsJson,
  String? expectedPublicUrl,
  int? expectedPort,
]) {
  final tunnels = tunnelsJson['tunnels'] as List?;
  if (tunnels == null || tunnels.isEmpty) return null;

  final normalizedExpectedUrl = expectedPublicUrl?.trim().toLowerCase();
  final hasFilter =
      (normalizedExpectedUrl != null && normalizedExpectedUrl.isNotEmpty) ||
      expectedPort != null;

  bool matchesTunnel(Map<String, dynamic> t) {
    if (!hasFilter) return true;
    final pub = (t['public_url'] as String?)?.trim().toLowerCase() ?? '';
    if (normalizedExpectedUrl != null && normalizedExpectedUrl.isNotEmpty) {
      if (pub == normalizedExpectedUrl) return true;
      // 如果明确知道当前隧道公网 URL，但该节点完全是另一个公网 URL，直接排除
      if (pub.isNotEmpty && pub != normalizedExpectedUrl) return false;
    }
    if (expectedPort != null) {
      final config = t['config'] as Map<String, dynamic>?;
      final addr = (config?['addr'] as String?)?.trim() ?? '';
      final portMatch = RegExp(r':(\d+)$').firstMatch(addr);
      if (portMatch != null &&
          int.tryParse(portMatch.group(1)!) == expectedPort) {
        return true;
      }
      if (addr == '$expectedPort') return true;
    }
    return false;
  }

  final matchedNames = <String>{};
  var matchedCount = 0;
  var total = 0;
  for (final t in tunnels) {
    if (t is Map<String, dynamic>) {
      if (!matchesTunnel(t)) continue;
      matchedCount++;
      final name = t['name'] as String?;
      if (name != null && name.isNotEmpty) matchedNames.add(name);
      final metrics = t['metrics'] as Map<String, dynamic>?;
      final http = metrics?['http'] as Map<String, dynamic>?;
      final rawCount = http?['count'];
      final count = rawCount == null ? 0 : parseCounterSample('$rawCount');
      if (count == null || count > 9223372036854775807 - total) return null;
      total += count;
    }
  }
  if (hasFilter && matchedCount == 0) return null;

  var successes = total;
  var errors = 0;
  double? avgLatencyMs;

  if (requestsJson != null) {
    final requests = requestsJson['requests'] as List?;
    if (requests != null && requests.isNotEmpty) {
      var reqSuccess = 0;
      var reqError = 0;
      var totalDurationNs = 0.0;
      var durationCount = 0;

      for (final r in requests) {
        if (r is Map<String, dynamic>) {
          if (hasFilter && matchedNames.isNotEmpty) {
            final tunnelName = r['tunnel_name'] as String?;
            if (tunnelName != null &&
                tunnelName.isNotEmpty &&
                !matchedNames.contains(tunnelName)) {
              continue;
            }
          }
          final resp = r['response'] as Map<String, dynamic>?;
          final code = resp?['status_code'] as int? ?? 0;
          if (code > 0) {
            if (code < 400) {
              reqSuccess++;
            } else {
              reqError++;
            }
          }
          final dur = (r['duration'] as num?)?.toDouble();
          if (dur != null && dur.isFinite && dur > 0) {
            totalDurationNs += dur;
            durationCount++;
          }
        }
      }

      final sampledTotal = reqSuccess + reqError;
      if (sampledTotal > 0) {
        final errorRatio = reqError / sampledTotal;
        errors = (total * errorRatio).round();
        successes = (total - errors).clamp(0, total);
      }
      if (durationCount > 0) {
        avgLatencyMs = (totalDurationNs / durationCount) / 1000000.0;
      }
    }
  }

  return TunnelStats(
    totalRequests: total,
    successCount: successes,
    errorCount: errors,
    avgLatencyMs: avgLatencyMs,
  );
}

/// 从输出行中提取 metrics / web service 监听端口地址
String? extractMetricsAddress(String line) {
  final cf = RegExp(r'Starting metrics server on ([^\s/]+)').firstMatch(line);
  if (cf != null) return cf.group(1);

  final ng = RegExp(r'obj=web\s+addr=([^\s]+)').firstMatch(line);
  if (ng != null) return ng.group(1);

  return null;
}
