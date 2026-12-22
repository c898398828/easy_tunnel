import 'dart:io';

import 'parsers.dart';

typedef CommandRunner = Future<ProcessResult> Function(
    String executable, List<String> arguments);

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
  final CommandRunner _run;

  PortMonitorService({CommandRunner? runner}) : _run = runner ?? Process.run;

  Future<PortStatus> inspect(int port) async {
    final net = await _run('netstat', ['-ano', '-p', 'tcp']);
    final pid = parseNetstatListeningPid((net.stdout as String?) ?? '', port);
    if (pid == null || pid == 0) {
      return PortStatus(port: port, inUse: false);
    }
    String? name;
    try {
      final tl = await _run(
          'tasklist', ['/FI', 'PID eq $pid', '/FO', 'CSV', '/NH']);
      name = parseTasklistName((tl.stdout as String?) ?? '');
    } catch (_) {}
    return PortStatus(port: port, inUse: true, pid: pid, processName: name);
  }

  Future<bool> killProcessTree(int pid) async {
    final r = await _run('taskkill', ['/F', '/T', '/PID', '$pid']);
    return r.exitCode == 0;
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
    // 既未限定软件目录又未指定端口时，绝不执行全局强杀，避免误杀外部进程。
    if ((normalizedDir == null || normalizedDir.isEmpty) && port == null) {
      return null;
    }

    final conditions = <String>[];

    if (normalizedDir != null && normalizedDir.isNotEmpty) {
      final escapedDir = normalizedDir.replaceAll("'", "''");
      final prefix =
          escapedDir.endsWith(r'\') ? escapedDir : '$escapedDir\\';
      conditions.add(
        "\$_.ExecutablePath -and \$_.ExecutablePath.StartsWith('$prefix', [System.StringComparison]::OrdinalIgnoreCase)",
      );
    }

    if (excludePids.isNotEmpty) {
      final pidList = excludePids.join(',');
      conditions.add("\$_.ProcessId -notin @($pidList)");
    }

    if (port != null) {
      // 精确匹配 :port 后紧跟空白、引号、斜杠或行尾，防止 :80 误命中 :8080
      conditions.add(
        "\$_.CommandLine -and \$_.CommandLine -match ':$port(?:[\\s\"''/]|\\\$)'",
      );
    }

    final whereClause = conditions.join(' -and ');
    return 'Get-CimInstance Win32_Process -Filter "Name = \'cloudflared.exe\' or Name = \'ngrok.exe\'" '
        '| Where-Object { $whereClause } '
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
