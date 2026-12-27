import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:easy_tunnel/services/port_monitor_service.dart';

Future<bool> _simulateReleaseGuard(
  String script,
  List<Map<String, dynamic>> processes,
) async {
  final encoded = jsonEncode(processes).replaceAll("'", "''");
  final harness =
      'function Get-CimInstance { '
      'param([string]\$ClassName); '
      "@((ConvertFrom-Json -InputObject '$encoded')) }; $script";
  final result = await Process.run('powershell', [
    '-NoProfile',
    '-Command',
    harness,
  ]);
  expect(result.exitCode, 0, reason: '${result.stderr}');
  return (result.stdout as String).trim().toLowerCase() == 'true';
}

Future<List<int>> _simulateCleanup(
  String script,
  List<Map<String, dynamic>> processes,
) async {
  final encoded = jsonEncode(processes).replaceAll("'", "''");
  final harness =
      'function Get-CimInstance { '
      'param([string]\$ClassName, [string]\$Filter); '
      "@((ConvertFrom-Json -InputObject '$encoded')) }; "
      '\$script:killed = [System.Collections.Generic.List[int]]::new(); '
      'function Stop-Process { '
      'param([int]\$Id, [switch]\$Force, [string]\$ErrorAction); '
      '[void]\$script:killed.Add(\$Id) }; '
      '$script; '
      'ConvertTo-Json -InputObject @(\$script:killed.ToArray()) -Compress';
  final result = await Process.run('powershell', [
    '-NoProfile',
    '-Command',
    harness,
  ]);
  expect(result.exitCode, 0, reason: '${result.stderr}');
  return (jsonDecode((result.stdout as String).trim()) as List).cast<int>();
}

void main() {
  const netstatOut = '  TCP    127.0.0.1:3000    0.0.0.0:0    LISTENING    9412\r\n';

  test('inspect 返回占用进程名与 PID', () async {
    final calls = <String>[];
    final svc = PortMonitorService(runner: (exe, args) async {
      calls.add('$exe ${args.join(' ')}');
      if (exe == 'netstat') return ProcessResult(0, 0, netstatOut, '');
      if (exe == 'tasklist') {
        return ProcessResult(0, 0, '"node.exe","9412","Console","1","45,232 K"\r\n', '');
      }
      return ProcessResult(0, 1, '', '');
    });
    final s = await svc.inspect(3000);
    expect(s.inUse, isTrue);
    expect(s.pid, 9412);
    expect(s.processName, 'node.exe');
    expect(calls.first, 'netstat -ano -p tcp');
    expect(calls[1], 'tasklist /FI PID eq 9412 /FO CSV /NH');
  });

  test('inspect 端口空闲', () async {
    final svc = PortMonitorService(runner: (exe, args) async {
      return ProcessResult(0, 0, '', '');
    });
    final s = await svc.inspect(3000);
    expect(s.inUse, isFalse);
    expect(s.pid, isNull);
  });

  test('netstat 超时或失败不会被报告为端口空闲，下一次巡检仍能成功', () async {
    final stalled = Completer<ProcessResult>();
    var calls = 0;
    final svc = PortMonitorService(
      timeout: const Duration(milliseconds: 50),
      runner: (exe, args) async {
        if (++calls == 1) return stalled.future;
        return ProcessResult(0, calls == 2 ? 1 : 0, '', '');
      },
    );
    await expectLater(svc.inspect(3000), throwsA(isA<TimeoutException>()));
    await expectLater(svc.inspect(3000), throwsA(isA<ProcessException>()));
    expect((await svc.inspect(3000)).inUse, isFalse);
    stalled.complete(ProcessResult(0, 0, netstatOut, ''));
    await Future<void>.delayed(Duration.zero);
    expect(calls, 3);
  });

  test('tasklist 超时仍保留已查到的 PID，不能把端口判为空闲', () async {
    final svc = PortMonitorService(
      timeout: const Duration(milliseconds: 50),
      runner: (exe, args) async => exe == 'netstat'
          ? ProcessResult(0, 0, netstatOut, '')
          : Completer<ProcessResult>().future,
    );
    final status = await svc.inspect(3000).timeout(const Duration(seconds: 1));
    expect(status.inUse, isTrue);
    expect(status.pid, 9412);
    expect(status.processName, isNull);
  });

  test('killProcessTree 成功时返回 true', () async {
    List<String>? captured;
    final svc = PortMonitorService(runner: (exe, args) async {
      captured = [exe, ...args];
      return ProcessResult(0, 0, '', '');
    });
    expect(await svc.killProcessTree(9412), isTrue);
    expect(captured, ['taskkill', '/F', '/T', '/PID', '9412']);
  });

  test('buildOrphanKillScript 限定托管目录、排除存活 PID 并拒绝无条件强杀', () {
    expect(PortMonitorService.buildOrphanKillScript(), isNull);

    final script = PortMonitorService.buildOrphanKillScript(
      port: 80,
      managedBinDir: r'D:\EasyTunnel\bin',
      excludePids: {1001, 2002},
    );
    expect(script, isNotNull);
    expect(script, contains(r"StartsWith('D:\EasyTunnel\bin\'"));
    expect(script, contains('-notin @(1001,2002)'));
    expect(script, contains(':80'));
  });

  group('74f74de 孤儿进程归属', () {
    Map<String, dynamic> process(
      int pid,
      String name,
      String path,
      int parentPid,
      String command,
    ) => {
      'ProcessId': pid,
      'Name': name,
      'ExecutablePath': path,
      'ParentProcessId': parentPid,
      'CommandLine': command,
    };

    test('仅提供端口不能执行全局孤儿清理', () async {
      final commands = <String>[];
      final monitor = PortMonitorService(
        runner: (executable, arguments) async {
          commands.add(executable);
          return ProcessResult(0, 0, '', '');
        },
      );
      await monitor.killOrphanTunnels(port: 80);
      expect(commands, isEmpty);
    });

    test('只回收目标端口的受管孤儿，保留其他客户端和 metrics 端口', () async {
      final script = PortMonitorService.buildOrphanKillScript(
        port: 80,
        managedBinDir: r'D:\App\bin',
        excludePids: {109},
      )!;
      final killed = await _simulateCleanup(script, [
        process(100, 'easy_tunnel.exe', r'D:\App\easy_tunnel.exe', 99, ''),
        process(
          101,
          'cloudflared.exe',
          r'D:\App\bin\cloudflared.exe',
          100,
          'cloudflared tunnel --url http://127.0.0.1:80 --metrics 127.0.0.1:20241',
        ),
        process(
          102,
          'cloudflared.exe',
          r'D:\App\bin\cloudflared.exe',
          999,
          'cloudflared tunnel --url http://127.0.0.1:80',
        ),
        process(
          103,
          'cloudflared.exe',
          r'D:\External\cloudflared.exe',
          999,
          'cloudflared tunnel --url http://127.0.0.1:80 --no-autoupdate',
        ),
        process(
          104,
          'cloudflared.exe',
          r'D:\App\bin2\cloudflared.exe',
          999,
          'cloudflared tunnel --url http://127.0.0.1:80 --no-autoupdate',
        ),
        process(
          105,
          'ngrok.exe',
          r'D:\App\bin\ngrok.exe',
          999,
          'ngrok http 127.0.0.1:3000 --web-addr 127.0.0.1:80 --log stdout',
        ),
        process(
          106,
          'cloudflared.exe',
          r'D:\App\bin\cloudflared.exe',
          999,
          'cloudflared tunnel --url http://127.0.0.1:8080 --no-autoupdate',
        ),
        process(107, 'cmd.exe', r'C:\Windows\System32\cmd.exe', 99, ''),
        process(
          108,
          'cloudflared.exe',
          r'D:\App\bin\cloudflared.exe',
          107,
          'cloudflared tunnel --url http://127.0.0.1:80 --no-autoupdate',
        ),
        process(
          109,
          'cloudflared.exe',
          r'D:\App\bin\cloudflared.exe',
          999,
          'cloudflared tunnel --url http://127.0.0.1:80 --no-autoupdate',
        ),
        process(
          110,
          'ngrok.exe',
          r'D:\App\bin\ngrok.exe',
          999,
          'ngrok http 127.0.0.1:80 --log stdout',
        ),
      ]);
      expect(killed, [102, 110]);
    });

    test('初始化清理保留所有有存活父进程的受管代理', () async {
      final script = PortMonitorService.buildOrphanKillScript(
        managedBinDir: r'D:\App\bin',
      )!;
      final killed = await _simulateCleanup(script, [
        process(200, 'easy_tunnel.exe', r'D:\App\easy_tunnel.exe', 199, ''),
        process(
          201,
          'cloudflared.exe',
          r'D:\App\bin\cloudflared.exe',
          200,
          'cloudflared tunnel run --token demo',
        ),
        process(
          202,
          'ngrok.exe',
          r'D:\App\bin\ngrok.exe',
          999,
          'ngrok http 8787',
        ),
        process(
          203,
          'ngrok.exe',
          r'D:\App\bin\ngrok.exe',
          0,
          'ngrok http 8787',
        ),
      ]);
      expect(killed, [202]);
    });

    test('释放检查保留其他活客户端及外部代理，只允许受管孤儿', () async {
      final processes = [
        process(500, 'easy_tunnel.exe', r'D:\App\easy_tunnel.exe', 0, ''),
        process(501, 'cloudflared.exe', r'D:\App\bin\cloudflared.exe', 500, ''),
        process(502, 'ngrok.exe', r'D:\App\bin\ngrok.exe', 999, ''),
        process(503, 'cloudflared.exe', r'D:\Other\cloudflared.exe', 999, ''),
      ];
      for (final expectation in {
        500: false,
        501: false,
        502: true,
        503: false,
      }.entries) {
        final script = PortMonitorService.buildReleaseGuardScript(
          processId: expectation.key,
          managedBinDir: r'D:\App\bin',
        );
        expect(
          await _simulateReleaseGuard(script, processes),
          expectation.value,
        );
      }
    });

    test('释放检查保护当前进程及其祖先，但允许普通服务', () async {
      final processes = [
        process(600, 'cmd.exe', r'C:\Windows\System32\cmd.exe', 0, ''),
        process(601, 'node.exe', r'C:\Node\node.exe', 600, ''),
        process(602, 'easy_tunnel.exe', r'D:\App\easy_tunnel.exe', 601, ''),
        process(603, 'node.exe', r'C:\Node\node.exe', 600, ''),
      ];
      for (final expectation in {
        600: false,
        601: false,
        602: false,
        603: true,
      }.entries) {
        final script = PortMonitorService.buildReleaseGuardScript(
          processId: expectation.key,
          managedBinDir: r'D:\App\bin',
          protectedPids: {602},
        );
        expect(
          await _simulateReleaseGuard(script, processes),
          expectation.value,
        );
      }
    });

    test('释放普通服务也不能终止另一客户端或活代理的父进程', () async {
      final script = PortMonitorService.buildReleaseGuardScript(
        processId: 801,
        managedBinDir: r'D:\App\bin',
        protectedPids: {804},
      );
      expect(
        await _simulateReleaseGuard(script, [
          process(801, 'node.exe', r'C:\Node\node.exe', 0, ''),
          process(802, 'easy_tunnel.exe', r'D:\Other\easy_tunnel.exe', 801, ''),
          process(
            803,
            'cloudflared.exe',
            r'D:\Other\bin\cloudflared.exe',
            802,
            '',
          ),
          process(804, 'easy_tunnel.exe', r'D:\App\easy_tunnel.exe', 0, ''),
        ]),
        isFalse,
      );
      expect(
        await _simulateReleaseGuard(script, [
          process(801, 'node.exe', r'C:\Node\node.exe', 0, ''),
          process(803, 'ngrok.exe', r'D:\Other\ngrok.exe', 801, ''),
          process(804, 'easy_tunnel.exe', r'D:\App\easy_tunnel.exe', 0, ''),
        ]),
        isFalse,
      );
    });

    test('无法确认进程身份或父进程时拒绝释放', () async {
      final script = PortMonitorService.buildReleaseGuardScript(
        processId: 700,
        managedBinDir: r'D:\App\bin',
      );
      expect(await _simulateReleaseGuard(script, []), isFalse);
      expect(
        await _simulateReleaseGuard(script, [
          process(700, 'ngrok.exe', r'D:\App\bin\ngrok.exe', 0, ''),
        ]),
        isFalse,
      );
    });

    test('目标参数支持引号、IPv6 和 ngrok 裸端口', () async {
      final script = PortMonitorService.buildOrphanKillScript(
        port: 80,
        managedBinDir: r'D:\App\bin',
      )!;
      final killed = await _simulateCleanup(script, [
        process(
          301,
          'cloudflared.exe',
          r'D:\App\bin\cloudflared.exe',
          999,
          'cloudflared tunnel --url "http://[::1]:80/path"',
        ),
        process(
          302,
          'ngrok.exe',
          r'D:\App\bin\ngrok.exe',
          999,
          'ngrok http 80',
        ),
        process(
          303,
          'ngrok.exe',
          r'D:\App\bin\ngrok.exe',
          999,
          'ngrok http 8080',
        ),
      ]);
      expect(killed, [301, 302]);
    });
  });
}
