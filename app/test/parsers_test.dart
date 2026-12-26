import 'package:flutter_test/flutter_test.dart';
import 'package:easy_tunnel/services/parsers.dart';

void main() {
  group('parseNetstatListeningPid', () {
    const netstat = '''
活动连接

  协议  本地地址          外部地址        状态           PID
  TCP    0.0.0.0:135            0.0.0.0:0              LISTENING       1234
  TCP    127.0.0.1:3000         0.0.0.0:0              LISTENING       9412
  TCP    127.0.0.1:3000         127.0.0.1:51000        ESTABLISHED     9412
  TCP    [::]:8080              [::]:0                 LISTENING       5678
  TCP    [::1]:3001             [::]:0                 LISTENING       7777
  UDP    0.0.0.0:3002           *:*                                    8888
''';

    test('命中 IPv4 监听端口', () {
      expect(parseNetstatListeningPid(netstat, 3000), 9412);
    });

    test('命中 IPv6 通配监听端口', () {
      expect(parseNetstatListeningPid(netstat, 8080), 5678);
    });

    test('命中 IPv6 回环监听端口', () {
      expect(parseNetstatListeningPid(netstat, 3001), 7777);
    });

    test('忽略 ESTABLISHED 与 UDP 行', () {
      expect(parseNetstatListeningPid(netstat, 51000), isNull);
      expect(parseNetstatListeningPid(netstat, 3002), isNull);
    });

    test('端口未监听返回 null', () {
      expect(parseNetstatListeningPid(netstat, 9999), isNull);
    });
  });

  group('parseTasklistName', () {
    test('解析 CSV 首行进程名', () {
      expect(parseTasklistName('"node.exe","9412","Console","1","45,232 K"\r\n'), 'node.exe');
    });

    test('未找到进程时返回 null', () {
      expect(parseTasklistName('信息: 没有运行的任务匹配指定标准。\r\n'), isNull);
    });
  });

  group('parseDockerPs', () {
    test('解析多容器与多端口映射', () {
      const out = 'abc123|ops-center-web|0.0.0.0:8080->80/tcp, [::]:8080->80/tcp|Up 2 hours\n'
          'def456|ops-center-api|127.0.0.1:4000->4000/tcp|Up 5 minutes\n'
          'ghi789|idle-box||Exited (0) 1 hour ago\n';
      final list = parseDockerPs(out);
      expect(list.length, 3);
      expect(list[0].name, 'ops-center-web');
      expect(list[0].hostPorts, {8080});
      expect(list[1].hostPorts, {4000});
      expect(list[2].hostPorts, isEmpty);
    });

    test('空输出返回空列表', () {
      expect(parseDockerPs(''), isEmpty);
    });
  });

  group('extractPublicUrl', () {
    test('捕获 Cloudflare Quick 域名', () {
      expect(
        extractPublicUrl('|  https://rapid-alpine-tunnel.trycloudflare.com   |'),
        'https://rapid-alpine-tunnel.trycloudflare.com',
      );
    });

    test('捕获 ngrok 域名', () {
      expect(
        extractPublicUrl('Forwarding  https://abcd-1234.ngrok-free.app -> http://127.0.0.1:3000'),
        'https://abcd-1234.ngrok-free.app',
      );
      expect(
        extractPublicUrl('url=https://myapp.ngrok.app'),
        'https://myapp.ngrok.app',
      );
    });

    test('无 URL 行返回 null', () {
      expect(extractPublicUrl('INF no address yet'), isNull);
    });

    test('忽略错误与帮助行中的 URL，防止误上线', () {
      expect(
        extractPublicUrl(
          'ERR_NGROK_334: The endpoint https://demo.ngrok-free.dev is already online. See https://ngrok.com/docs/errors/err_ngrok_334',
        ),
        isNull,
      );
      expect(
        extractPublicUrl(
          'ERR failed to request quick Tunnel on https://bad.trycloudflare.com status 429',
        ),
        isNull,
      );
    });
  });

  group('extractProviderPublicUrl', () {
    test('严格匹配 cloudflare 与 ngrok 启动信号', () {
      expect(
        extractProviderPublicUrl(
          'cloudflare',
          '|  https://fast-fox-123.trycloudflare.com  |',
        ),
        'https://fast-fox-123.trycloudflare.com',
      );
      expect(
        extractProviderPublicUrl(
          'ngrok',
          'lvl=info msg="started tunnel" url=https://abc-1.ngrok-free.dev',
        ),
        'https://abc-1.ngrok-free.dev',
      );
      expect(
        extractProviderPublicUrl(
          'ngrok',
          'Forwarding https://api.mydomain.com -> http://127.0.0.1:8080',
          customDomain: 'api.mydomain.com',
        ),
        'https://api.mydomain.com',
      );
      expect(
        extractProviderPublicUrl(
          'ngrok',
          'lvl=eror msg="failed to start tunnel" err="ERR_NGROK_334: https://abc-1.ngrok-free.dev already online"',
        ),
        isNull,
      );
      expect(
        extractProviderPublicUrl(
          'ngrok',
          'See https://dashboard.ngrok.com/tunnels/agents for details',
        ),
        isNull,
      );
    });
  });

  group('错误分类与限流解析', () {
    test('仅识别 Quick Tunnel 申请阶段 429，不误判运行中业务 429', () {
      expect(
        isCloudflareQuickRateLimit(
          'failed to request quick Tunnel: quick tunnel provisioning failed with status 429 Too Many Requests',
        ),
        isTrue,
      );
      expect(
        isCloudflareQuickRateLimit(
          'Requesting new quick Tunnel on trycloudflare.com... 429',
        ),
        isTrue,
      );
      expect(
        isCloudflareQuickRateLimit(
          'failed to request quick Tunnel: status 429: rate limited',
        ),
        isTrue,
      );
      expect(
        isCloudflareQuickRateLimit(
          'quick tunnel provisioning failed (code=429; retry later)',
        ),
        isTrue,
      );
      expect(
        isCloudflareQuickRateLimit('GET /api/login HTTP/1.1 429 Too Many Requests'),
        isFalse,
      );
      expect(
        extractRetryAfterSeconds('status 429 Retry-After: 120'),
        120,
      );
      expect(
        extractRetryAfterSeconds('status 429 retry_after=45'),
        45,
      );
    });

    test('识别 ngrok ERR_NGROK_334 与 ERR_NGROK_108 并动态提取并发上限', () {
      expect(
        isNgrokEndpointOnlineError(
          'ERROR: failed to start tunnel: The endpoint https://a.ngrok-free.dev is already online (ERR_NGROK_334)',
        ),
        isTrue,
      );
      const err108WithLimit =
          'ERR_NGROK_108: Your account is limited to 1 simultaneous ngrok agent sessions.';
      expect(isNgrokSessionLimitError(err108WithLimit), isTrue);
      expect(extractNgrokSessionLimit(err108WithLimit), 1);

      const err108With3 =
          'ERR_NGROK_108: Your account is limited to 3 simultaneous ngrok agent sessions.';
      expect(extractNgrokSessionLimit(err108With3), 3);

      const err108NoLimit =
          'ERR_NGROK_108: simultaneous ngrok agent session limit reached.';
      expect(isNgrokSessionLimitError(err108NoLimit), isTrue);
      expect(extractNgrokSessionLimit(err108NoLimit), isNull);
    });

    test('识别参数错误与短暂网络抖动错误', () {
      expect(looksLikeParamError('ERR_NGROK_320: domain is not reserved'), isTrue);
      expect(looksLikeParamError('unknown flag: --bad'), isTrue);
      expect(
        looksLikeTransientNetworkError('dial tcp 1.2.3.4:443: i/o timeout'),
        isTrue,
      );
      expect(
        looksLikeTransientNetworkError('failed to connect to edge: EOF'),
        isTrue,
      );
    });
  });

  group('looksLikeAuthError', () {
    test('识别 ngrok 认证失败', () {
      expect(looksLikeAuthError('ERROR: authentication failed'), isTrue);
      expect(looksLikeAuthError('ERR_NGROK_401: failed to authenticate'), isTrue);
    });

    test('识别 cloudflare token 无效', () {
      expect(looksLikeAuthError('failed to parse token: invalid token'), isTrue);
      expect(looksLikeAuthError('Unauthorized'), isTrue);
    });

    test('普通日志不误报', () {
      expect(looksLikeAuthError('Registered tunnel connection'), isFalse);
    });
  });

  group('parseCounterSample', () {
    for (final entry in {
      '1.234567e+06': 1234567,
      '1.200e1': 12,
      '1200e-2': 12,
      '.5e1': 5,
      '1.00': 1,
      '+0001': 1,
      '-0.000e+50': 0,
      '9007199254740993': 9007199254740993,
      '9223372036854775807': 9223372036854775807,
      '9.223372036854775807e18': 9223372036854775807,
    }.entries) {
      test('精确解析整数样本 ${entry.key}', () {
        expect(parseCounterSample(entry.key), entry.value);
      });
    }

    for (final sample in [
      '-1',
      '0.2',
      '1e-1',
      '1.0000000000000001e0',
      '9223372036854775808',
      '9.223372036854775808e18',
      '1e1000000000000000000000',
      'NaN',
      'Infinity',
      '1e',
      '1x',
      '',
    ]) {
      test('拒绝无效或超范围样本 $sample', () {
        expect(parseCounterSample(sample), isNull);
      });
    }
  });

  group('parseCloudflarePrometheusMetrics', () {
    test('解析请求总数与错误数', () {
      const metricsText = '''
# HELP cloudflared_tunnel_request_errors Count of error proxying to origin
# TYPE cloudflared_tunnel_request_errors counter
cloudflared_tunnel_request_errors 2
# HELP cloudflared_tunnel_total_requests Amount of requests proxied through all the tunnels
# TYPE cloudflared_tunnel_total_requests counter
cloudflared_tunnel_total_requests 100
''';
      final stats = parseCloudflarePrometheusMetrics(metricsText);
      expect(stats, isNotNull);
      expect(stats!.totalRequests, 100);
      expect(stats.errorCount, 2);
      expect(stats.successCount, 98);
    });

    test('无匹配时返回 null', () {
      expect(parseCloudflarePrometheusMetrics('some other text'), isNull);
    });

    test('按完整样本求和并接受带括号和转义引号的标签', () {
      const metrics = r'''
cloudflared_tunnel_total_requests{route="a{b}",edge="a\"b"} 1.234567e+06
cloudflared_tunnel_total_requests{route="other"} 2e0
cloudflared_tunnel_request_errors{route="a{b}"} 1.0
cloudflared_tunnel_request_errors{route="other"} 2.0
''';
      final stats = parseCloudflarePrometheusMetrics(metrics)!;
      expect(stats.totalRequests, 1234569);
      expect(stats.errorCount, 3);
      expect(stats.successCount, 1234566);
    });

    test('允许最大计数，拒绝累加溢出与错误数超过总数', () {
      expect(
        parseCloudflarePrometheusMetrics(
          'cloudflared_tunnel_total_requests 9223372036854775807',
        )!.totalRequests,
        9223372036854775807,
      );
      expect(
        parseCloudflarePrometheusMetrics(
          'cloudflared_tunnel_total_requests 9223372036854775807\n'
          'cloudflared_tunnel_total_requests 1',
        ),
        isNull,
      );
      expect(
        parseCloudflarePrometheusMetrics(
          'cloudflared_tunnel_total_requests 1\n'
          'cloudflared_tunnel_request_errors 2',
        ),
        isNull,
      );
    });

    test('同一指标中的异常行使整次采样失效', () {
      for (final invalid in [
        'cloudflared_tunnel_total_requests NaN',
        'cloudflared_tunnel_total_requests 1.0000000000000001e0',
        'cloudflared_tunnel_total_requests{route="broken" 2',
        'cloudflared_tunnel_request_errors -1',
      ]) {
        expect(
          parseCloudflarePrometheusMetrics(
            'cloudflared_tunnel_total_requests 5\n$invalid',
          ),
          isNull,
          reason: invalid,
        );
      }
    });
  });

  group('parseNgrokMetrics', () {
    test('解析 ngrok 隧道指标与请求列表', () {
      final tunnels = {
        'tunnels': [
          {
            'name': 'command_line',
            'metrics': {
              'http': {'count': 50}
            }
          }
        ]
      };
      final reqs = {
        'requests': [
          {'response': {'status_code': 200}, 'duration': 10000000}, // 10ms
          {'response': {'status_code': 200}, 'duration': 20000000}, // 20ms
          {'response': {'status_code': 500}, 'duration': 30000000}, // 30ms
        ]
      };
      final stats = parseNgrokMetrics(tunnels, reqs);
      expect(stats, isNotNull);
      expect(stats!.totalRequests, 50);
      expect(stats.avgLatencyMs, closeTo(20.0, 0.1));
      // 1/3 错误率，50 * (1/3) ~ 17 错误, 33 成功
      expect(stats.errorCount, 17);
      expect(stats.successCount, 33);
    });

    test('按 expectedPublicUrl 与 expectedPort 过滤，避免多条 ngrok 统计串读', () {
      final tunnels = {
        'tunnels': [
          {
            'name': 'tun-a',
            'public_url': 'https://a.ngrok-free.app',
            'config': {'addr': 'http://localhost:3000'},
            'metrics': {
              'http': {'count': 10}
            }
          },
          {
            'name': 'tun-b',
            'public_url': 'https://b.ngrok-free.app',
            'config': {'addr': 'http://localhost:4000'},
            'metrics': {
              'http': {'count': 90}
            }
          },
        ]
      };
      final reqs = {
        'requests': [
          {
            'tunnel_name': 'tun-a',
            'response': {'status_code': 200},
            'duration': 10000000,
          },
          {
            'tunnel_name': 'tun-b',
            'response': {'status_code': 500},
            'duration': 90000000,
          },
        ]
      };

      final statsA = parseNgrokMetrics(
        tunnels,
        reqs,
        'https://a.ngrok-free.app',
        3000,
      );
      expect(statsA, isNotNull);
      expect(statsA!.totalRequests, 10);
      expect(statsA.errorCount, 0);
      expect(statsA.successCount, 10);
      expect(statsA.avgLatencyMs, closeTo(10.0, 0.1));

      final statsByPort = parseNgrokMetrics(tunnels, reqs, null, 4000);
      expect(statsByPort, isNotNull);
      expect(statsByPort!.totalRequests, 90);
      expect(statsByPort.errorCount, 90);

      final unmatched = parseNgrokMetrics(
        tunnels,
        reqs,
        'https://c.ngrok-free.app',
        5000,
      );
      expect(unmatched, isNull);
    });
  });

  group('extractMetricsAddress', () {
    test('提取 cloudflared metrics 地址', () {
      expect(
        extractMetricsAddress('2026-11-14T05:27:19Z INF Starting metrics server on 127.0.0.1:20242/metrics'),
        '127.0.0.1:20242',
      );
    });

    test('提取 ngrok web 地址', () {
      expect(
        extractMetricsAddress('t=2026-11-14T13:27:56+0800 lvl=info msg="starting web service" obj=web addr=127.0.0.1:4041 allow_hosts=[]'),
        '127.0.0.1:4041',
      );
    });

    test('无关日志返回 null', () {
      expect(extractMetricsAddress('just an ordinary log'), isNull);
    });
  });
}
