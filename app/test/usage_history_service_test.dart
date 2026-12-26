import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:easy_tunnel/services/usage_history_service.dart';

import 'support/dst_clock.dart';

class _HeldDirectory implements Directory {
  final Directory directory;
  final List<Completer<void>> entered = [Completer<void>(), Completer<void>()];
  final List<Completer<void>> release = [Completer<void>(), Completer<void>()];
  int createCalls = 0;

  _HeldDirectory(this.directory);

  @override
  Future<Directory> create({bool recursive = false}) async {
    final index = createCalls++;
    if (index < entered.length) {
      entered[index].complete();
      await release[index].future;
    }
    return directory.create(recursive: recursive);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _HeldFile implements File {
  final File file;
  final _HeldDirectory directory;

  _HeldFile(this.file, this.directory);

  @override
  String get path => file.path;

  @override
  Directory get parent => directory;

  @override
  Future<bool> exists() => file.exists();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('夏令时重复统计桶', () {
    final zone = TestTimeZone.newYork;

    test('重复小时的单次范围提示精度不足，完整范围只累计一次', () {
      final first = zone.local(2026, 11, 1, 1);
      final second = first.add(const Duration(hours: 1));
      final end = zone.local(2026, 11, 1, 2);
      final history = UsageHistory(bucketTime: zone.parseBucket)
        ..add(2, success: 1, at: first.add(const Duration(minutes: 10)))
        ..add(3, success: 2, at: second.add(const Duration(minutes: 10)));
      for (final (start, finish) in [(first, second), (second, end)]) {
        final partial = history.range(start, finish, 'hour');
        expect(partial.precise, isFalse);
        expect(partial.total, 0);
      }
      final complete = history.range(first, end, 'hour');
      expect(complete.precise, isTrue);
      expect(complete.total, 5);
      expect(complete.success, 3);
      final day = history.range(
        zone.local(2026, 11, 1),
        zone.local(2026, 11, 2),
        'hour',
      );
      expect(day.precise, isTrue);
      expect(day.total, 5);
    });

    test('分钟桶检查另一次出现后再判定是否处于范围内', () {
      final history = UsageHistory.fromJson({
        'minutes': {
          '2026-11-01 01:10': [5, 3],
        },
      }, bucketTime: zone.parseBucket);
      final first = zone.local(2026, 11, 1, 1, 10);
      final second = first.add(const Duration(hours: 1));
      for (final start in [first, second]) {
        final partial = history.range(
          start,
          start.add(const Duration(minutes: 1)),
          'minute',
        );
        expect(partial.precise, isFalse);
        expect(partial.total, 0);
      }
      final complete = history.range(
        first,
        second.add(const Duration(minutes: 1)),
        'minute',
      );
      expect(complete.precise, isTrue);
      expect(complete.total, 5);
      final unrelated = history.range(
        zone.local(2026, 11, 1, 2),
        zone.local(2026, 11, 1, 3),
        'minute',
      );
      expect(unrelated.precise, isTrue);
      expect(unrelated.total, 0);
    });

    test('本地解析选择较晚的一次出现时仍核对较早时段', () {
      final first = zone.local(2026, 11, 1, 1);
      final second = first.add(const Duration(hours: 1));
      final history = UsageHistory.fromJson(
        {
          'hours': {
            '2026-11-01 01': [7, 4],
          },
        },
        bucketTime: (key, granularity, utc) {
          final parsed = zone.parseBucket(key, granularity, utc);
          return key == '2026-11-01 01' ? second : parsed;
        },
      );
      final partial = history.range(first, second, 'hour');
      expect(partial.precise, isFalse);
      expect(partial.total, 0);
    });

    test('三十分钟回拨保留完整小时和非重复分钟的精度', () {
      final halfHourZone = TestTimeZone.lordHowe;
      final history = UsageHistory(bucketTime: halfHourZone.parseBucket);
      final first = halfHourZone.local(2026, 4, 5, 1, 40);
      history.add(2, at: halfHourZone.local(2026, 4, 5, 1, 10));
      history.add(3, at: first);
      history.add(4, at: first.add(const Duration(minutes: 30)));
      final fullHour = history.range(
        halfHourZone.local(2026, 4, 5, 1),
        halfHourZone.local(2026, 4, 5, 2),
        'hour',
      );
      expect(fullHour.precise, isTrue);
      expect(fullHour.total, 9);
      final minute = history.range(
        halfHourZone.local(2026, 4, 5, 1, 10),
        halfHourZone.local(2026, 4, 5, 1, 11),
        'minute',
      );
      expect(minute.precise, isTrue);
      expect(minute.total, 2);
      final partialHour = history.range(
        halfHourZone.local(2026, 4, 5, 1),
        halfHourZone.local(2026, 4, 5, 1, 30),
        'hour',
      );
      expect(partialHour.precise, isTrue);
      expect(partialHour.total, 2);
    });
  });

  group('统计读取保护', () {
    late File file;
    final time = DateTime(2026, 12, 24);
    const original = '{"days":{"2026-12-24":[5,3]}}';

    setUp(() async {
      final dir = await Directory.systemTemp.createTemp('usage-read-');
      addTearDown(() => dir.delete(recursive: true));
      file = File('${dir.path}/usage_history.json');
    });

    test('有效计数边界和旧版缺少的粒度保持兼容', () async {
      await file.writeAsString(
        '{"days":{"2026-12-24":[0,0],"2026-12-25":[3.0,3.0]}}',
      );
      final history = UsageHistory();
      await history.loadFrom(file);
      history.checkRead();

      expect(history.dayCount(time), 0);
      expect(history.dayCount(DateTime(2026, 12, 25)), 3);
      expect(history.day(DateTime(2026, 12, 25))!.success, 3);
      await history.saveTo(file);
      expect(await File('${file.path}.bak').exists(), isFalse);
    });

    test('计数范围错误指出统计粒度和桶位置', () async {
      await file.writeAsString('{"days":{"2026-12-24":[3,4]}}');
      final history = UsageHistory();
      await history.loadFrom(file);

      expect(
        history.checkRead,
        throwsA(
          isA<FileSystemException>().having(
            (error) => error.message,
            'message',
            contains('days[2026-12-24]'),
          ),
        ),
      );
    });

    for (final invalid in [
      '{broken',
      '[]',
      '{"minutes":[]}',
      '{"hours":null}',
      '{"days":"broken"}',
      '{"minutes":{"2026-12-24 00:00":[9,7]},"days":{"2026-12-24":{}}}',
      '{"hours":{"2026-12-24 00":[3]}}',
      '{"days":{"2026-12-24":[2,null]}}',
      '{"days":{"2026-12-24":[2.5,1]}}',
      '{"days":{"2026-12-24":[1e999,0]}}',
      '{"days":{"2026-12-24":[-1,0]}}',
      '{"days":{"2026-12-24":[3,-1]}}',
      '{"days":{"2026-12-24":[3,4]}}',
    ]) {
      test('备份损坏数据、阻止写入，修复后重读 $invalid', () async {
        await file.writeAsString(invalid);
        final history = UsageHistory()..add(2, at: time);
        await history.loadFrom(file);
        expect(history.checkRead, throwsA(isA<FileSystemException>()));
        expect(history.minuteCount(time), 2);
        expect(await File('${file.path}.bak').readAsString(), invalid);
        await expectLater(
          history.saveTo(file),
          throwsA(isA<FileSystemException>()),
        );
        expect(await file.readAsString(), invalid);
        await file.writeAsString(original);
        await history.loadFrom(file);
        history.checkRead();
        await history.saveTo(file);
        final reopened = UsageHistory();
        await reopened.loadFrom(file);
        expect(reopened.dayCount(time), 7);
        expect(reopened.day(time)!.success, 3);
      });
    }

    test('读取异常和重读期间均禁止写入，恢复后可以保存', () async {
      final occupied = await Directory(file.path).create();
      final history = UsageHistory();
      await expectLater(
        history.loadFrom(file),
        throwsA(isA<FileSystemException>()),
      );
      await occupied.delete();
      await file.writeAsString(original);
      await expectLater(
        history.saveTo(file),
        throwsA(isA<FileSystemException>()),
      );
      expect(await file.readAsString(), original);
      expect(await File('${file.path}.bak').exists(), isFalse);
      final reading = history.loadFrom(file);
      final concurrent = history.loadFrom(file);
      await expectLater(
        history.saveTo(file),
        throwsA(isA<FileSystemException>()),
      );
      await Future.wait([reading, concurrent]);
      expect(history.dayCount(time), 5);
      await history.saveTo(file);
    });
  });

  group('统计精度与溢出保护', () {
    final time = DateTime(2026, 12, 24, 10, 30);

    test('部分分钟边界不把未知计数标成精确的零', () {
      final history = UsageHistory()..add(7, success: 5, at: time);
      final partial = history.range(
        time.add(const Duration(seconds: 30)),
        time.add(const Duration(minutes: 1)),
        'minute',
      );
      expect(partial.precise, isFalse);
      expect(partial.total, 0);
      final whole = history.range(
        time,
        time.add(const Duration(minutes: 1)),
        'minute',
      );
      expect(whole.precise, isTrue);
      expect(whole.total, 7);
    });

    test('细粒度已过期时部分小时标为精度不足，整小时仍可查询', () {
      final history = UsageHistory()
        ..add(7, success: 5, at: time)
        ..add(1, at: DateTime(2026, 12, 24, 20));
      final partial = history.range(DateTime(2026, 12, 24, 10), time, 'hour');
      expect(partial.precise, isFalse);
      final whole = history.range(
        DateTime(2026, 12, 24, 10),
        DateTime(2026, 12, 24, 11),
        'hour',
      );
      expect(whole.precise, isTrue);
      expect(whole.total, 7);
      expect(whole.success, 5);
    });

    test('完整分钟统计可精确裁剪部分小时', () {
      final history = UsageHistory()
        ..add(3, success: 2, at: DateTime(2026, 12, 24, 10, 10))
        ..add(5, success: 3, at: DateTime(2026, 12, 24, 10, 40));
      final partial = history.range(time, DateTime(2026, 12, 24, 11), 'hour');
      expect(partial.precise, isTrue);
      expect(partial.total, 5);
      expect(partial.success, 3);
    });

    test('缺失小时统计的部分日期不会返回精确零', () {
      final history = UsageHistory()
        ..add(7, at: time)
        ..add(1, at: DateTime(2027, 1, 5));
      final partial = history.range(
        DateTime(2026, 12, 24, 12),
        DateTime(2026, 12, 25),
        'day',
      );
      expect(partial.precise, isFalse);
      expect(
        history
            .range(DateTime(2026, 12, 24), DateTime(2026, 12, 25), 'day')
            .total,
        7,
      );
    });

    test('任一粒度相加溢出时整次增量保持原状态', () {
      final history = UsageHistory.fromJson({
        'minutes': {
          UsageHistory.minuteKey(time): [3, 2],
        },
        'hours': {
          UsageHistory.hourKey(time): [9223372036854775807, 2],
        },
        'days': {
          UsageHistory.dayKey(time): [3, 2],
        },
      });
      final before = history.toJson();
      final minute = history.minute(time);
      expect(
        () => history.add(1, success: 1, at: time),
        throwsA(isA<FormatException>()),
      );
      expect(history.toJson(), before);
      expect(identical(history.minute(time), minute), isTrue);
    });

    test('合并后续粒度溢出时保留全部原桶与引用', () {
      final history = UsageHistory.fromJson({
        'minutes': {
          UsageHistory.minuteKey(time): [3, 2],
        },
        'hours': {
          UsageHistory.hourKey(time): [9223372036854775807, 2],
        },
        'days': {
          UsageHistory.dayKey(time): [3, 2],
        },
      });
      final other = UsageHistory()..add(1, success: 1, at: time);
      final before = history.toJson();
      final minute = history.minute(time);
      expect(() => history.absorb(other), throwsA(isA<FormatException>()));
      expect(history.toJson(), before);
      expect(identical(history.minute(time), minute), isTrue);
    });

    test('查询多个最大桶时标为精度不足并保持非负计数', () {
      final history = UsageHistory.fromJson({
        'hours': {
          '2026-12-24 10': [9223372036854775807, 0],
          '2026-12-24 11': [9223372036854775807, 0],
        },
      });
      final result = history.range(
        DateTime(2026, 12, 24, 10),
        DateTime(2026, 12, 24, 12),
        'hour',
      );
      expect(result.precise, isFalse);
      expect(result.total, greaterThanOrEqualTo(0));
    });

    test('校验可变桶后保存，保留已有文件', () async {
      final directory = await Directory.systemTemp.createTemp('usage-invalid-');
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/usage_history.json');
      await file.writeAsString('previous-bytes');
      final history = UsageHistory()..add(2, success: 1, at: time);
      history.hour(time)!.success = 3;
      await expectLater(history.saveTo(file), throwsA(isA<FormatException>()));
      expect(await file.readAsString(), 'previous-bytes');
    });

    test('整数范围与两项持久化格式保持一致', () {
      expect(
        UsageBucket.fromJson([9223372036854775807, 0]).total,
        9223372036854775807,
      );
      expect(
        () => UsageBucket.fromJson([9223372036854775808.0, 0]),
        throwsA(isA<FormatException>()),
      );
      expect(UsageBucket(total: 2, success: 1, precise: false).toJson(), [
        2,
        1,
      ]);
    });

    test('非法增量被拒绝且零增量保持原状态', () {
      final history = UsageHistory();
      expect(() => history.add(-1, at: time), throwsArgumentError);
      expect(() => history.add(0, success: 1, at: time), throwsArgumentError);
      history.add(0, at: time);
      expect(history.minute(time), isNull);
    });
  });

  group('74f74de 统计边界和落盘', () {
    test('小时范围的部分边界只读取区间内分钟', () {
      final history = UsageHistory();
      history.add(9, at: DateTime(2026, 12, 24, 10));
      history.add(5, at: DateTime(2026, 12, 24, 10, 30));
      history.add(7, at: DateTime(2026, 12, 24, 11, 5));
      history.add(8, at: DateTime(2026, 12, 24, 11, 45));
      final result = history.range(
        DateTime(2026, 12, 24, 10, 15),
        DateTime(2026, 12, 24, 11, 30),
        'hour',
      );
      expect(result.total, 12);
    });

    test('相邻非整点范围不能重复计入同一小时', () {
      final history = UsageHistory();
      history.add(4, at: DateTime(2026, 12, 24, 10, 35));
      history.add(7, at: DateTime(2026, 12, 24, 11, 10));
      final first = history.range(
        DateTime(2026, 12, 24, 10, 30),
        DateTime(2026, 12, 24, 11, 30),
        'hour',
      );
      final second = history.range(
        DateTime(2026, 12, 24, 11, 30),
        DateTime(2026, 12, 24, 12, 30),
        'hour',
      );
      expect(first.total + second.total, 11);
    });

    test('日范围使用小时处理不在午夜的边界', () {
      final history = UsageHistory();
      history.add(4, at: DateTime(2026, 12, 23, 9));
      history.add(7, at: DateTime(2026, 12, 23, 13));
      history.add(3, at: DateTime(2026, 12, 24, 11));
      history.add(9, at: DateTime(2026, 12, 24, 13));
      final result = history.range(
        DateTime(2026, 12, 23, 12),
        DateTime(2026, 12, 24, 12),
        'day',
      );
      expect(result.total, 10);
    });

    test('UTC 统计边界保留原始时区', () {
      final history = UsageHistory();
      history.add(5, at: DateTime.utc(2026, 12, 24, 10, 10));
      history.add(2, at: DateTime.utc(2026, 12, 24, 10, 50));
      final result = history.range(
        DateTime.utc(2026, 12, 24, 10, 15),
        DateTime.utc(2026, 12, 24, 11),
        'hour',
      );
      expect(result.total, 2);
    });

    test('并发保存按调用快照串行写入同一文件', () async {
      final directory = await Directory.systemTemp.createTemp('usage-serial-');
      final held = _HeldDirectory(directory);
      final file = File('${directory.path}/usage_history.json');
      final history = UsageHistory();
      final time = DateTime(2026, 12, 24, 10);
      Future<void>? first;
      Future<void>? second;
      try {
        history.add(1, at: time);
        first = history.saveTo(_HeldFile(file, held));
        await held.entered[0].future;
        history.add(2, at: time);
        second = history.saveTo(_HeldFile(file, held));
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(held.createCalls, 1);
        held.release[0].complete();
        await first;
        await held.entered[1].future;
        final original = UsageHistory();
        await original.loadFrom(file);
        expect(original.dayCount(time), 1);
        held.release[1].complete();
        await second;
        final latest = UsageHistory();
        await latest.loadFrom(file);
        expect(latest.dayCount(time), 3);
      } finally {
        for (final gate in held.release) {
          if (!gate.isCompleted) gate.complete();
        }
        await Future.wait([
          if (first != null) first.catchError((_) {}),
          if (second != null) second.catchError((_) {}),
        ]);
        await directory.delete(recursive: true);
      }
    });

    test('保存失败会返回错误且不会阻塞后续保存', () async {
      final directory = await Directory.systemTemp.createTemp('usage-failure-');
      try {
        final occupied = await Directory('${directory.path}/occupied').create();
        final history = UsageHistory();
        final time = DateTime(2026, 12, 24, 10);
        history.add(7, at: time);
        await expectLater(
          history.saveTo(File(occupied.path)),
          throwsA(isA<FileSystemException>()),
        );
        final file = File('${directory.path}/usage_history.json');
        await history.saveTo(file);
        final loaded = UsageHistory();
        await loaded.loadFrom(file);
        expect(loaded.dayCount(time), 7);
        expect(await occupied.exists(), isTrue);
      } finally {
        await directory.delete(recursive: true);
      }
    });
  });

  test('同一分钟内的请求累加到同一个分钟/小时/天桶', () {
    final h = UsageHistory();
    final t = DateTime(2026, 11, 15, 14, 23, 10);
    h.add(2, success: 2, at: t);
    h.add(3, success: 1, at: t.add(const Duration(seconds: 20)));

    expect(h.minuteCount(t), 5);
    expect(h.minute(t)!.success, 3);
    expect(h.hourCount(t), 5);
    expect(h.dayCount(t), 5);
  });

  test('不同时间段的请求落入不同桶，不会堆到一格', () {
    final h = UsageHistory();
    h.add(10, success: 10, at: DateTime(2026, 11, 15, 9, 5));
    h.add(7, success: 7, at: DateTime(2026, 11, 15, 15, 40));
    h.add(5, success: 5, at: DateTime(2026, 11, 15, 21, 10));

    final day = h.range(DateTime(2026, 11, 15), DateTime(2026, 11, 16), 'hour');
    expect(day.total, 22);

    expect(h.hourCount(DateTime(2026, 11, 15, 9)), 10);
    expect(h.hourCount(DateTime(2026, 11, 15, 15)), 7);
    expect(h.hourCount(DateTime(2026, 11, 15, 21)), 5);
    expect(h.hourCount(DateTime(2026, 11, 15, 12)), 0);
  });

  test('按天粒度跨多天统计', () {
    final h = UsageHistory();
    for (var d = 1; d <= 5; d++) {
      h.add(d * 10, success: d * 10, at: DateTime(2026, 11, d, 12));
    }
    final bucket = h.range(DateTime(2026, 11, 1), DateTime(2026, 11, 6), 'day');
    expect(bucket.total, 10 + 20 + 30 + 40 + 50);
  });

  test('区间统计不包含 end 边界', () {
    final h = UsageHistory();
    h.add(3, at: DateTime(2026, 11, 15, 10, 0));
    h.add(4, at: DateTime(2026, 11, 15, 10, 5));
    final bucket = h.range(
      DateTime(2026, 11, 15, 10, 0),
      DateTime(2026, 11, 15, 10, 5),
      'minute',
    );
    expect(bucket.total, 3);
  });

  test('JSON 往返保持分钟/小时/天数据', () async {
    final tmp = await Directory.systemTemp.createTemp('usage_test');
    try {
      final file = File('${tmp.path}/usage_history.json');
      final h = UsageHistory();
      h.add(9, success: 7, at: DateTime(2026, 11, 15, 8, 30));
      await h.saveTo(file);

      final loaded = UsageHistory();
      await loaded.loadFrom(file);
      expect(loaded.minuteCount(DateTime(2026, 11, 15, 8, 30)), 9);
      expect(loaded.minute(DateTime(2026, 11, 15, 8, 30))!.success, 7);
      expect(loaded.dayCount(DateTime(2026, 11, 15)), 9);
    } finally {
      await tmp.delete(recursive: true);
    }
  });

  test('冷启动重新加载后继续累加，不丢失已有统计', () async {
    final tmp = await Directory.systemTemp.createTemp('usage_test');
    try {
      final file = File('${tmp.path}/usage_history.json');
      final first = UsageHistory();
      first.add(20, success: 18, at: DateTime(2026, 11, 15, 10, 1));
      await first.saveTo(file);

      final second = UsageHistory();
      await second.loadFrom(file);
      second.add(5, success: 5, at: DateTime(2026, 11, 15, 22, 59));
      expect(second.dayCount(DateTime(2026, 11, 15)), 25);
    } finally {
      await tmp.delete(recursive: true);
    }
  });
}
