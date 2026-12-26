import 'dart:async';
import 'dart:io';

import 'package:easy_tunnel/services/request_executor.dart';
import 'package:flutter_test/flutter_test.dart';

const limits = RequestLimits(
  connect: Duration(seconds: 1),
  headers: Duration(milliseconds: 120),
  idle: Duration(milliseconds: 120),
  total: Duration(milliseconds: 300),
);

void main() {
  for (final stage in ['headers', 'body', 'slow']) {
    test('请求在 $stage 阶段超时后服务端观察到连接关闭', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final closed = Completer<void>();
      final sockets = <Socket>[];
      Timer? drip;
      server.listen((incoming) async {
        final socket = await incoming.response.detachSocket(
          writeHeaders: false,
        );
        sockets.add(socket);
        socket.listen(
          (_) {},
          onDone: () {
            drip?.cancel();
            if (!closed.isCompleted) closed.complete();
          },
          onError: (Object _) {
            drip?.cancel();
            if (!closed.isCompleted) closed.complete();
          },
        );
        if (stage == 'body') {
          socket.write('HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\nx');
          await socket.flush();
        }
        if (stage == 'slow') {
          socket.write('HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n');
          await socket.flush();
          drip = Timer.periodic(const Duration(milliseconds: 30), (_) {
            socket.write('1\r\nx\r\n');
          });
        }
      });
      try {
        await expectLater(
          RequestExecutor().execute(
            'GET',
            Uri.parse('http://127.0.0.1:${server.port}/'),
            limits: limits,
          ),
          throwsA(isA<TimeoutException>()),
        );
        await closed.future.timeout(const Duration(seconds: 3));
      } finally {
        drip?.cancel();
        for (final socket in sockets) {
          socket.destroy();
        }
        await server.close(force: true);
      }
    });
  }

  test('主动取消会收回等待响应头的连接', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final connected = Completer<void>();
    final closed = Completer<void>();
    Socket? socket;
    server.listen((incoming) async {
      socket = await incoming.response.detachSocket(writeHeaders: false);
      socket!.listen(
        (_) {},
        onDone: closed.complete,
        onError: (Object _) {
          if (!closed.isCompleted) closed.complete();
        },
      );
      connected.complete();
    });
    final cancellation = RequestCancellation();
    final executor = RequestExecutor();
    try {
      final operation = executor.execute(
        'GET',
        Uri.parse('http://127.0.0.1:${server.port}'),
        cancellation: cancellation,
      );
      final rejection = expectLater(
        operation,
        throwsA(isA<RequestCancelledException>()),
      );
      await connected.future;
      cancellation.cancel();
      await rejection;
      await closed.future.timeout(const Duration(seconds: 3));
    } finally {
      executor.close();
      socket?.destroy();
      await server.close(force: true);
    }
  });

  test('同一客户端中一条请求超时不会结束另一条请求', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    Socket? stalled;
    server.listen((incoming) async {
      if (incoming.uri.path == '/stalled') {
        stalled = await incoming.response.detachSocket(writeHeaders: false);
        stalled!.listen((_) {}, onError: (Object _) {});
      } else {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        incoming.response.write('ok');
        await incoming.response.close();
      }
    });
    final shared = HttpClient();
    final executor = RequestExecutor(client: shared);
    try {
      final stalledRequest = expectLater(
        executor.execute(
          'GET',
          Uri.parse('http://127.0.0.1:${server.port}/stalled'),
          limits: limits,
        ),
        throwsA(isA<TimeoutException>()),
      );
      final unaffected = await executor.execute(
        'GET',
        Uri.parse('http://127.0.0.1:${server.port}/ok'),
      );
      await stalledRequest;
      expect(String.fromCharCodes(unaffected.bytes), 'ok');
    } finally {
      executor.close();
      shared.close(force: true);
      stalled?.destroy();
      await server.close(force: true);
    }
  });
}
