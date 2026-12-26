import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import 'stored_json.dart';

/// 单个时间桶的累计值。
class UsageBucket {
  int total;
  int success;
  bool precise;

  UsageBucket({this.total = 0, this.success = 0, this.precise = true});

  void _checkAdd(int totalDelta, int successDelta) {
    if (total < 0 ||
        success < 0 ||
        success > total ||
        totalDelta < 0 ||
        successDelta < 0 ||
        successDelta > totalDelta ||
        totalDelta > 9223372036854775807 - total) {
      throw const FormatException('统计增量无效或溢出');
    }
  }

  void add(int totalDelta, int successDelta) {
    _checkAdd(totalDelta, successDelta);
    total += totalDelta;
    success += successDelta;
  }

  List<int> toJson() => [total, success];

  static UsageBucket fromJson(dynamic raw, {String field = '统计桶'}) {
    if (raw is! List || raw.length < 2) {
      throw FormatException('$field 必须包含请求数和成功数');
    }
    final total = raw[0];
    final success = raw[1];
    if (total is! num ||
        !total.isFinite ||
        total % 1 != 0 ||
        success is! num ||
        !success.isFinite ||
        success % 1 != 0) {
      throw FormatException('$field 中的计数必须为有限整数');
    }
    if (total < 0 || success < 0 || success > total) {
      throw FormatException('$field 中的计数必须满足 0 <= success <= total');
    }
    final maximum = BigInt.from(9223372036854775807);
    if (BigInt.from(total) > maximum || BigInt.from(success) > maximum) {
      throw FormatException('$field 中的计数超出整数范围');
    }
    return UsageBucket(total: total.toInt(), success: success.toInt());
  }
}

/// 按分钟 / 小时 / 天三个粒度累计穿透请求量，用于概览页活动图表。
///
/// 三个粒度同时记录，图表按所选时间范围挑选合适粒度聚合，
/// 避免把一整天的流量全部堆进同一根柱子。
class UsageHistory {
  final DateTime? Function(String key, String granularity, bool utc)
  _bucketTime;
  final _loadedFiles = <String, String>{};
  final Map<String, UsageBucket> _minutes = {};
  final Map<String, UsageBucket> _hours = {};
  final Map<String, UsageBucket> _days = {};
  final _history = StoredJson<void>();

  UsageHistory({
    DateTime? Function(String key, String granularity, bool utc)? bucketTime,
  }) : _bucketTime = bucketTime ?? _parseBucketTime;

  static const Duration _minuteRetention = Duration(hours: 5);
  static const Duration _hourRetention = Duration(days: 8);
  static const Duration _dayRetention = Duration(days: 45);

  static String _two(int v) => v.toString().padLeft(2, '0');

  static String minuteKey(DateTime t) =>
      '${t.year}-${_two(t.month)}-${_two(t.day)} ${_two(t.hour)}:${_two(t.minute)}';

  static String hourKey(DateTime t) =>
      '${t.year}-${_two(t.month)}-${_two(t.day)} ${_two(t.hour)}';

  static String dayKey(DateTime t) =>
      '${t.year}-${_two(t.month)}-${_two(t.day)}';

  void add(int count, {int success = 0, DateTime? at}) {
    if (count < 0 || success < 0 || success > count) {
      throw ArgumentError('统计增量必须满足 0 <= success <= count');
    }
    if (count == 0) return;
    final t = at ?? DateTime.now();
    final targets = [
      (_minutes, minuteKey(t)),
      (_hours, hourKey(t)),
      (_days, dayKey(t)),
    ];
    final buckets = <UsageBucket>[];
    for (final (target, key) in targets) {
      final bucket = target[key] ?? UsageBucket();
      bucket._checkAdd(count, success);
      buckets.add(bucket);
    }
    for (var index = 0; index < targets.length; index++) {
      final (target, key) = targets[index];
      buckets[index].add(count, success);
      target[key] = buckets[index];
    }
    _prune(t);
  }

  UsageBucket? minute(DateTime t) => _minutes[minuteKey(t)];
  UsageBucket? hour(DateTime t) => _hours[hourKey(t)];
  UsageBucket? day(DateTime t) => _days[dayKey(t)];

  int minuteCount(DateTime t) => minute(t)?.total ?? 0;
  int hourCount(DateTime t) => hour(t)?.total ?? 0;
  int dayCount(DateTime t) => day(t)?.total ?? 0;

  static DateTime? _parseBucketTime(String key, String granularity, bool utc) {
    final timestamp = switch (granularity) {
      'minute' => '${key.replaceFirst(' ', 'T')}:00',
      'hour' => '${key.replaceFirst(' ', 'T')}:00:00',
      _ => '${key}T00:00:00',
    };
    final parsed = DateTime.tryParse(utc ? '${timestamp}Z' : timestamp);
    if (parsed == null) return null;
    final normalized = switch (granularity) {
      'minute' => minuteKey(parsed),
      'hour' => hourKey(parsed),
      _ => dayKey(parsed),
    };
    return normalized == key ? parsed : null;
  }

  List<DateTime> _bucketOccurrences(DateTime cursor, String granularity) {
    final occurrences = [cursor];
    if (cursor.isUtc || granularity == 'day') return occurrences;
    final key = granularity == 'hour' ? hourKey : minuteKey;
    for (final nearby in [
      cursor.subtract(const Duration(days: 1)),
      cursor.add(const Duration(days: 1)),
    ]) {
      final shift = cursor.timeZoneOffset - nearby.timeZoneOffset;
      if (shift == Duration.zero) continue;
      final alternate = cursor.add(shift);
      if (key(alternate) == key(cursor) &&
          !occurrences.any(alternate.isAtSameMomentAs)) {
        occurrences.add(alternate);
      }
    }
    return occurrences;
  }

  DateTime _bucketEnd(DateTime cursor, String granularity) {
    if (granularity == 'day') {
      final nextDay = DateTime.utc(cursor.year, cursor.month, cursor.day + 1);
      return _bucketTime(dayKey(nextDay), 'day', cursor.isUtc) ?? nextDay;
    }
    final next = cursor.add(
      granularity == 'hour'
          ? const Duration(hours: 1)
          : const Duration(minutes: 1),
    );
    if (granularity == 'hour' && !cursor.isUtc) {
      final nextHour = DateTime.utc(
        cursor.year,
        cursor.month,
        cursor.day,
        cursor.hour + 1,
      );
      final boundary = _bucketTime(hourKey(nextHour), 'hour', false);
      if (boundary != null &&
          boundary.isAfter(cursor) &&
          boundary.isBefore(next)) {
        return boundary;
      }
    }
    return next;
  }

  String granularityForRange(DateTime start, DateTime end) {
    var granularity = 'minute';
    Map<String, UsageBucket> available = _minutes;
    if (available.isEmpty && _hours.isNotEmpty) {
      granularity = 'hour';
      available = _hours;
    } else if (available.isEmpty && _days.isNotEmpty) {
      granularity = 'day';
      available = _days;
    }
    var latest = end;
    for (final key in available.keys) {
      final timestamp = _bucketTime(key, granularity, start.isUtc);
      if (timestamp != null && timestamp.isAfter(latest)) latest = timestamp;
    }
    final age = latest.difference(start);
    if (age > _hourRetention) return 'day';
    if (age > _minuteRetention && granularity == 'minute') return 'hour';
    return granularity;
  }

  /// 统计 [start, end) 区间内的请求量与成功量。
  UsageBucket range(DateTime start, DateTime end, String granularity) {
    final result = UsageBucket();
    void accumulate(UsageBucket value) {
      if (value.total > 9223372036854775807 - result.total) {
        result.precise = false;
        return;
      }
      result.add(value.total, value.success);
      result.precise = result.precise && value.precise;
    }

    if (!end.isAfter(start)) return result;
    final buckets = switch (granularity) {
      'minute' => _minutes,
      'hour' => _hours,
      'day' => _days,
      _ => null,
    };
    if (buckets == null) return result;
    for (final entry in buckets.entries) {
      final cursor = _bucketTime(entry.key, granularity, start.isUtc);
      if (cursor == null) continue;
      final occurrences = _bucketOccurrences(cursor, granularity);
      if (occurrences.length > 1) {
        final intervals = [
          for (final occurrence in occurrences)
            (occurrence, _bucketEnd(occurrence, granularity)),
        ];
        if (!intervals.any(
          (interval) => interval.$1.isBefore(end) && interval.$2.isAfter(start),
        )) {
          continue;
        }
        if (intervals.every(
          (interval) =>
              !interval.$1.isBefore(start) && !interval.$2.isAfter(end),
        )) {
          accumulate(entry.value);
        } else if (entry.value.total > 0) {
          if (granularity == 'hour') {
            final first = intervals
                .map((interval) => interval.$1)
                .reduce((left, right) => left.isBefore(right) ? left : right);
            final last = intervals
                .map((interval) => interval.$2)
                .reduce((left, right) => left.isAfter(right) ? left : right);
            final complete = range(first, last, 'minute');
            if (complete.precise &&
                complete.total == entry.value.total &&
                complete.success == entry.value.success) {
              accumulate(
                range(
                  first.isBefore(start) ? start : first,
                  last.isAfter(end) ? end : last,
                  'minute',
                ),
              );
            } else {
              result.precise = false;
            }
          } else {
            // 旧键没有时区偏移，不能把重复时段的合计分配给单次出现。
            result.precise = false;
          }
        }
        continue;
      }
      if (!cursor.isBefore(end)) continue;
      final next = _bucketEnd(cursor, granularity);
      if (!next.isAfter(start)) continue;
      if (!cursor.isBefore(start) && !next.isAfter(end)) {
        accumulate(entry.value);
      } else if (granularity == 'minute') {
        if (entry.value.total > 0) result.precise = false;
      } else {
        final finer = granularity == 'day' ? 'hour' : 'minute';
        final complete = range(cursor, next, finer);
        final partial = range(
          cursor.isBefore(start) ? start : cursor,
          next.isAfter(end) ? end : next,
          finer,
        );
        if (!complete.precise ||
            complete.total != entry.value.total ||
            complete.success != entry.value.success) {
          result.precise = false;
        }
        accumulate(partial);
      }
    }
    return result;
  }

  void _prune(DateTime now) {
    final minuteFloor = minuteKey(now.subtract(_minuteRetention));
    _minutes.removeWhere((k, _) => k.compareTo(minuteFloor) < 0);
    final hourFloor = hourKey(now.subtract(_hourRetention));
    _hours.removeWhere((k, _) => k.compareTo(hourFloor) < 0);
    final dayFloor = dayKey(now.subtract(_dayRetention));
    _days.removeWhere((k, _) => k.compareTo(dayFloor) < 0);
  }

  Map<String, dynamic> toJson() => {
    'minutes': _minutes.map((k, v) => MapEntry(k, v.toJson())),
    'hours': _hours.map((k, v) => MapEntry(k, v.toJson())),
    'days': _days.map((k, v) => MapEntry(k, v.toJson())),
  };

  static UsageHistory fromJson(
    Map<String, dynamic> json, {
    DateTime? Function(String key, String granularity, bool utc)? bucketTime,
  }) {
    void fill(String field, Map<String, UsageBucket> target) {
      if (!json.containsKey(field)) return;
      final raw = json[field];
      if (raw is! Map<String, dynamic>) {
        throw FormatException('统计字段 $field 必须为对象');
      }
      raw.forEach((key, value) {
        target[key] = UsageBucket.fromJson(value, field: '$field[$key]');
      });
    }

    final result = UsageHistory(bucketTime: bucketTime);
    fill('minutes', result._minutes);
    fill('hours', result._hours);
    fill('days', result._days);
    return result;
  }

  void absorb(UsageHistory other) {
    final candidate = fromJson(toJson());
    for (final (target, source) in [
      (candidate._minutes, other._minutes),
      (candidate._hours, other._hours),
      (candidate._days, other._days),
    ]) {
      source.forEach(
        (k, v) =>
            target.putIfAbsent(k, UsageBucket.new).add(v.total, v.success),
      );
    }
    for (final (target, source) in [
      (_minutes, candidate._minutes),
      (_hours, candidate._hours),
      (_days, candidate._days),
    ]) {
      source.forEach((key, value) {
        final bucket = target.putIfAbsent(key, UsageBucket.new);
        bucket.total = value.total;
        bucket.success = value.success;
      });
    }
  }

  Future<void> loadFrom(File file) => _history.read(file, (json) {
    final loaded = fromJson(json);
    final snapshot = jsonEncode(loaded.toJson());
    final key = p.canonicalize(file.path);
    if (_loadedFiles[key] != snapshot) absorb(loaded);
    _loadedFiles[key] = snapshot;
  }, protectMissing: true);

  void checkRead() => _history.checkRead();

  Future<void> saveTo(File file) async {
    final data = toJson();
    fromJson(data);
    final snapshot = jsonEncode(data);
    await _history.write(
      () => _writeSnapshot(file, snapshot),
      protectedFile: file,
    );
    _loadedFiles[p.canonicalize(file.path)] = snapshot;
  }

  Future<void> _writeSnapshot(File file, String snapshot) async {
    final tmp = File('${file.path}.${const Uuid().v4()}.tmp');
    try {
      await file.parent.create(recursive: true);
      await tmp.writeAsString(snapshot, flush: true);
      await tmp.rename(file.path);
    } catch (_) {
      try {
        await tmp.delete();
      } catch (_) {}
      rethrow;
    }
  }
}
