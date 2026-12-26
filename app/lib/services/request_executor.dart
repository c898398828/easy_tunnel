import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

class RequestLimits {
  final Duration connect;
  final Duration headers;
  final Duration idle;
  final Duration total;

  const RequestLimits({
    required this.connect,
    required this.headers,
    required this.idle,
    required this.total,
  });

  static const api = RequestLimits(
    connect: Duration(seconds: 5),
    headers: Duration(seconds: 10),
    idle: Duration(seconds: 10),
    total: Duration(seconds: 20),
  );
  static const monitoring = RequestLimits(
    connect: Duration(seconds: 1),
    headers: Duration(seconds: 2),
    idle: Duration(seconds: 2),
    total: Duration(seconds: 3),
  );
  static const download = RequestLimits(
    connect: Duration(seconds: 10),
    headers: Duration(seconds: 15),
    idle: Duration(seconds: 20),
    total: Duration(seconds: 180),
  );
}

class RequestCancelledException implements Exception {
  const RequestCancelledException();
  @override
  String toString() => '请求已取消';
}

class RequestCancellation {
  bool _cancelled = false;
  final _listeners = <void Function()>{};
  bool get isCancelled => _cancelled;

  void Function() listen(void Function() listener) {
    if (_cancelled) {
      listener();
    } else {
      _listeners.add(listener);
    }
    return () => _listeners.remove(listener);
  }

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    final listeners = List<void Function()>.of(_listeners);
    _listeners.clear();
    for (final listener in listeners) {
      listener();
    }
  }
}

class RequestResponse {
  final int statusCode;
  final HttpHeaders headers;
  final List<int> bytes;
  final int received;

  RequestResponse(this.statusCode, this.headers, this.bytes, this.received);
}

class RequestExecutor {
  final HttpClient Function() _clientFactory;
  final HttpClient? _sharedClient;
  final _active = <RequestCancellation>{};

  RequestExecutor({HttpClient Function()? clientFactory, HttpClient? client})
    : _clientFactory = clientFactory ?? HttpClient.new,
      _sharedClient = client;

  Future<RequestResponse> execute(
    String method,
    Uri uri, {
    RequestLimits limits = RequestLimits.api,
    Map<String, String> headers = const {},
    List<int>? body,
    RequestCancellation? cancellation,
    void Function(HttpClientResponse)? onHeaders,
    void Function(List<int>)? onChunk,
  }) async {
    if (cancellation?.isCancelled == true) {
      throw const RequestCancelledException();
    }
    final client = _sharedClient ?? _clientFactory();
    if (_sharedClient == null) client.connectionTimeout = limits.connect;
    final operation = RequestCancellation();
    _active.add(operation);
    final terminated = Completer<Never>();
    HttpClientRequest? request;
    StreamSubscription<List<int>>? subscription;
    var succeeded = false;

    void terminate(Object error) {
      if (terminated.isCompleted) return;
      request?.abort(error);
      unawaited(
        subscription?.cancel().catchError((_) {}) ?? Future<void>.value(),
      );
      if (_sharedClient == null) client.close(force: true);
      terminated.completeError(error);
    }

    final removeOperation = operation.listen(
      () => terminate(const RequestCancelledException()),
    );
    final removeCaller = cancellation?.listen(operation.cancel);
    final timer = Timer(
      limits.total,
      () => terminate(TimeoutException('请求超过总时限')),
    );

    Future<T> phase<T>(Future<T> future, Duration timeout, String name) =>
        Future.any<T>([
          future.timeout(
            timeout,
            onTimeout: () {
              final error = TimeoutException('$name超时');
              terminate(error);
              throw error;
            },
          ),
          terminated.future,
        ]);

    try {
      final opening = client.openUrl(method, uri);
      unawaited(
        opening.then((opened) {
          if (terminated.isCompleted) {
            opened.abort(const RequestCancelledException());
          }
        }, onError: (Object _, StackTrace _) {}),
      );
      request = await phase(opening, limits.connect, '连接');
      for (final entry in headers.entries) {
        request!.headers.set(entry.key, entry.value);
      }
      if (body != null) request!.add(body);
      final response = await phase(request!.close(), limits.headers, '响应头');
      onHeaders?.call(response);
      final buffer = BytesBuilder(copy: false);
      final finished = Completer<void>();
      var received = 0;
      subscription = response
          .timeout(
            limits.idle,
            onTimeout: (sink) {
              final error = TimeoutException('响应正文停滞');
              terminate(error);
              sink.addError(error);
              sink.close();
            },
          )
          .listen(
            (chunk) {
              received += chunk.length;
              try {
                if (onChunk == null) {
                  buffer.add(chunk);
                } else {
                  onChunk(chunk);
                }
              } catch (error, stack) {
                if (!finished.isCompleted) finished.completeError(error, stack);
              }
            },
            onError: (Object error, StackTrace stack) {
              if (!finished.isCompleted) finished.completeError(error, stack);
            },
            onDone: () {
              if (!finished.isCompleted) finished.complete();
            },
            cancelOnError: true,
          );
      await Future.any<void>([finished.future, terminated.future]);
      succeeded = true;
      return RequestResponse(
        response.statusCode,
        response.headers,
        buffer.takeBytes(),
        received,
      );
    } finally {
      timer.cancel();
      removeOperation();
      removeCaller?.call();
      _active.remove(operation);
      if (!succeeded) request?.abort();
      await subscription?.cancel();
      if (_sharedClient == null) client.close(force: true);
    }
  }

  void close() {
    for (final operation in List<RequestCancellation>.of(_active)) {
      operation.cancel();
    }
  }
}
