import 'dart:async';
import 'dart:io';

import 'parsers.dart';
import 'request_executor.dart';

typedef CommandRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments,
);

class PortStatus {
  final int port;
  final bool inUse;
  final int? pid;
  final String? processName;

  const PortStatus({
    required this.port,
    required this.inUse,
    this.pid,
    this.processName,
  });
}

class PortMonitorService {
  final CommandRunner? _runner;
  final Duration timeout;

  PortMonitorService({this._runner, Duration? timeout})
    : timeout = timeout ?? RequestLimits.monitoring.total;

  Future<ProcessResult> _run(
    String executable,
    List<String> arguments, {
    Duration? remaining,
  }) async {
    final limit = remaining ?? timeout;
    if (limit <= Duration.zero) throw TimeoutException('$executable 超时');
    final runner = _runner;
    if (runner != null) return runner(executable, arguments).timeout(limit);

    // 超时既要结束等待，也要终止本次启动的进程，包括超时后才启动完成的情况。
    Process? child;
    var expired = false;
    Future<ProcessResult> run() async {
      final process = await Process.start(executable, arguments);
      child = process;
      if (expired) process.kill();
      final output = await (
        process.exitCode,
        process.stdout.transform(systemEncoding.decoder).join(),
        process.stderr.drain<void>(),
      ).wait;
      return ProcessResult(process.pid, output.$1, output.$2, '');
    }

    return run().timeout(
      limit,
      onTimeout: () {
        expired = true;
        child?.kill();
        throw TimeoutException('$executable 超时', limit);
      },
    );
  }

  Future<PortStatus> inspect(int port) async {
    final elapsed = Stopwatch()..start();
    const args = ['-ano', '-p', 'tcp'];
    final net = await _run('netstat', args);
    if (net.exitCode != 0) {
      throw ProcessException('netstat', args, '端口检测失败', net.exitCode);
    }
    final pid = parseNetstatListeningPid((net.stdout as String?) ?? '', port);
    if (pid == null || pid == 0) {
      return PortStatus(port: port, inUse: false);
    }
    String? name;
    try {
      final tl = await _run('tasklist', [
        '/FI',
        'PID eq $pid',
        '/FO',
        'CSV',
        '/NH',
      ], remaining: timeout - elapsed.elapsed);
      if (tl.exitCode == 0) {
        name = parseTasklistName((tl.stdout as String?) ?? '');
      }
    } catch (_) {}
    return PortStatus(port: port, inUse: true, pid: pid, processName: name);
  }

  Future<bool> killProcessTree(int pid) async {
    try {
      final r = await _run('taskkill', ['/F', '/T', '/PID', '$pid']);
      return r.exitCode == 0;
    } on TimeoutException {
      return false;
    } on ProcessException {
      return false;
    }
  }

  static String buildReleaseGuardScript({
    required int processId,
    required String managedBinDir,
    Set<int> protectedPids = const {},
  }) {
    final directory = managedBinDir.trim();
    if (processId <= 0 || directory.isEmpty) return r'$false';
    final escaped = directory.replaceAll("'", "''");
    final prefix = escaped.endsWith(r'\') ? escaped : '$escaped\\';
    final guarded = protectedPids.join(',');
    return '\$candidateId = [uint32]$processId; \$protectedIds = @($guarded); '
        r'$processes = @(Get-CimInstance Win32_Process); $byId = @{}; '
        r'foreach ($process in $processes) { $byId[[uint32]$process.ProcessId] = $process }; '
        r'$protectedIds += @($processes | Where-Object { $_.Name -eq "easy_tunnel.exe" -or ($_.Name -in @("cloudflared.exe", "ngrok.exe") -and $byId.ContainsKey([uint32]$_.ParentProcessId)) } | ForEach-Object { [uint32]$_.ProcessId }); '
        r'$protectedAncestors = [System.Collections.Generic.HashSet[uint32]]::new(); '
        r'foreach ($protectedId in $protectedIds) { '
        r'$cursor = [uint32]$protectedId; $seen = [System.Collections.Generic.HashSet[uint32]]::new(); '
        r'while ($cursor -gt 0 -and $seen.Add($cursor)) { '
        r'[void]$protectedAncestors.Add($cursor); '
        r'if (-not $byId.ContainsKey($cursor)) { break }; '
        r'$cursor = [uint32]$byId[$cursor].ParentProcessId } }; '
        r'if ($protectedAncestors.Contains($candidateId) -or -not $byId.ContainsKey($candidateId)) { return $false }; '
        r'$candidate = $byId[$candidateId]; '
        r'if (-not $candidate.ExecutablePath -or $candidate.Name -eq "easy_tunnel.exe") { return $false }; '
        r'if ($candidate.Name -in @("cloudflared.exe", "ngrok.exe")) { '
        "if (-not \$candidate.ExecutablePath.StartsWith('$prefix', [System.StringComparison]::OrdinalIgnoreCase)) { return \$false }; "
        r'if ($candidate.ParentProcessId -le 0 -or $byId.ContainsKey([uint32]$candidate.ParentProcessId)) { return $false } }; '
        r'$true';
  }

  Future<bool> canReleaseProcess(
    int processId, {
    required String managedBinDir,
    Set<int> protectedPids = const {},
  }) async {
    if (!Platform.isWindows) return false;
    final script = buildReleaseGuardScript(
      processId: processId,
      managedBinDir: managedBinDir,
      protectedPids: protectedPids,
    );
    try {
      final result = await _run('powershell', [
        '-NoProfile',
        '-Command',
        script,
      ]);
      return result.exitCode == 0 &&
          result.stdout.toString().trim().toLowerCase() == 'true';
    } catch (_) {
      return false;
    }
  }

  /// 生成受控的孤儿进程清理 PowerShell 过滤语句：
  /// 1. 仅限位于 Easy Tunnel 自身 bin 目录下的进程（若提供了 [managedBinDir]），防止误杀用户自行运行的隧道；
  /// 2. 排除当前应用正在托管的 [excludePids]；
  /// 3. 按精确端口边界匹配（避免 `:80` 误匹配 `:8080`）。
  static String? buildOrphanKillScript({
    int? port,
    String? managedBinDir,
    Set<int> excludePids = const {},
  }) {
    final normalizedDir = managedBinDir?.trim();
    if (normalizedDir == null ||
        normalizedDir.isEmpty ||
        (port != null && (port < 1 || port > 65535))) {
      return null;
    }

    final escapedDir = normalizedDir.replaceAll("'", "''");
    final prefix = escapedDir.endsWith(r'\') ? escapedDir : '$escapedDir\\';
    final conditions = <String>[
      "\$_.ExecutablePath -and \$_.ExecutablePath.StartsWith('$prefix', [System.StringComparison]::OrdinalIgnoreCase)",
      r'$_.ParentProcessId -gt 0 -and (-not $livePids.Contains([uint32]$_.ParentProcessId))',
    ];

    if (excludePids.isNotEmpty) {
      final pidList = excludePids.join(',');
      conditions.add("\$_.ProcessId -notin @($pidList)");
    }

    if (port != null) {
      const host = r'(?:127\.0\.0\.1|localhost|\[::1\])';
      const boundary = r'''(?=[\s"'/]|$)''';
      const cloudflarePrefix = r'''(?:^|\s)--url\s+["']?https?://''';
      const ngrokPrefix = r'''(?:^|\s)http\s+["']?(?:(?:https?://)?''';
      final cloudflarePattern = '$cloudflarePrefix$host:$port$boundary';
      final ngrokPattern = '$ngrokPrefix$host:)?$port$boundary';
      final escapedCloudflare = cloudflarePattern.replaceAll("'", "''");
      final escapedNgrok = ngrokPattern.replaceAll("'", "''");
      conditions.add(
        "\$_.CommandLine -and ((\$_.Name -eq 'cloudflared.exe' -and \$_.CommandLine -match '$escapedCloudflare') -or (\$_.Name -eq 'ngrok.exe' -and \$_.CommandLine -match '$escapedNgrok'))",
      );
    }

    final whereClause = conditions.join(' -and ');
    return r'$processes = @(Get-CimInstance Win32_Process); '
        r'$livePids = [System.Collections.Generic.HashSet[uint32]]::new(); '
        r'foreach ($process in $processes) { [void]$livePids.Add([uint32]$process.ProcessId) }; '
        r'$processes | Where-Object { ($_.Name -eq "cloudflared.exe" -or $_.Name -eq "ngrok.exe") -and '
        '$whereClause } '
        '| ForEach-Object { Stop-Process -Id \$_.ProcessId -Force -ErrorAction SilentlyContinue }';
  }

  /// 清理属于本软件托管目录的残留 cloudflared.exe / ngrok.exe 孤儿进程
  Future<void> killOrphanTunnels({
    int? port,
    String? managedBinDir,
    Set<int> excludePids = const {},
  }) async {
    if (!Platform.isWindows) return;
    final script = buildOrphanKillScript(
      port: port,
      managedBinDir: managedBinDir,
      excludePids: excludePids,
    );
    if (script == null) return;
    try {
      await _run('powershell', ['-NoProfile', '-Command', script]);
    } catch (_) {}
  }
}
