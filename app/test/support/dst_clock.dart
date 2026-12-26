class TestTimeZone {
  final Duration initialOffset;
  final List<(DateTime, Duration)> transitions;

  TestTimeZone({required this.initialOffset, required this.transitions});

  static final newYork = TestTimeZone(
    initialOffset: const Duration(hours: -5),
    transitions: [
      (DateTime.utc(2026, 3, 8, 7), const Duration(hours: -4)),
      (DateTime.utc(2026, 11, 1, 6), const Duration(hours: -5)),
    ],
  );

  static final lordHowe = TestTimeZone(
    initialOffset: const Duration(hours: 11),
    transitions: [
      (DateTime.utc(2026, 4, 4, 15), const Duration(hours: 10, minutes: 30)),
      (DateTime.utc(2026, 10, 3, 15, 30), const Duration(hours: 11)),
    ],
  );

  Duration offsetAt(DateTime instant) {
    var offset = initialOffset;
    for (final (transition, nextOffset) in transitions) {
      if (instant.isBefore(transition)) break;
      offset = nextOffset;
    }
    return offset;
  }

  DateTime fromUtc(DateTime instant) => _ZonedDateTime(this, instant.toUtc());

  DateTime? _fromWallClock(DateTime wallClock) {
    final offsets = {initialOffset, ...transitions.map((entry) => entry.$2)};
    final candidates = <DateTime>[];
    for (final offset in offsets) {
      final instant = wallClock.subtract(offset);
      if (instant.add(offsetAt(instant)) == wallClock) {
        candidates.add(fromUtc(instant));
      }
    }
    candidates.sort((left, right) => left.compareTo(right));
    return candidates.isEmpty ? null : candidates.first;
  }

  DateTime local(
    int year,
    int month,
    int day, [
    int hour = 0,
    int minute = 0,
    int second = 0,
  ]) => _fromWallClock(DateTime.utc(year, month, day, hour, minute, second))!;

  DateTime? parseBucket(String key, String granularity, bool utc) {
    final timestamp = switch (granularity) {
      'minute' => '${key.replaceFirst(' ', 'T')}:00Z',
      'hour' => '${key.replaceFirst(' ', 'T')}:00:00Z',
      _ => '${key}T00:00:00Z',
    };
    final wallClock = DateTime.tryParse(timestamp);
    if (wallClock == null || utc) return wallClock;
    return _fromWallClock(wallClock);
  }
}

class _ZonedDateTime implements DateTime {
  final TestTimeZone zone;
  final DateTime instant;

  _ZonedDateTime(this.zone, this.instant);

  DateTime get _wallClock => instant.add(timeZoneOffset);

  @override
  bool get isUtc => false;

  @override
  int get microsecondsSinceEpoch => instant.microsecondsSinceEpoch;

  @override
  int get millisecondsSinceEpoch => instant.millisecondsSinceEpoch;

  @override
  Duration get timeZoneOffset => zone.offsetAt(instant);

  @override
  String get timeZoneName => timeZoneOffset.toString();

  @override
  int get year => _wallClock.year;

  @override
  int get month => _wallClock.month;

  @override
  int get day => _wallClock.day;

  @override
  int get hour => _wallClock.hour;

  @override
  int get minute => _wallClock.minute;

  @override
  int get second => _wallClock.second;

  @override
  int get millisecond => _wallClock.millisecond;

  @override
  int get microsecond => _wallClock.microsecond;

  @override
  int get weekday => _wallClock.weekday;

  @override
  DateTime add(Duration duration) => zone.fromUtc(instant.add(duration));

  @override
  DateTime subtract(Duration duration) =>
      zone.fromUtc(instant.subtract(duration));

  @override
  Duration difference(DateTime other) => Duration(
    microseconds: microsecondsSinceEpoch - other.microsecondsSinceEpoch,
  );

  @override
  bool isBefore(DateTime other) =>
      microsecondsSinceEpoch < other.microsecondsSinceEpoch;

  @override
  bool isAfter(DateTime other) =>
      microsecondsSinceEpoch > other.microsecondsSinceEpoch;

  @override
  bool isAtSameMomentAs(DateTime other) =>
      microsecondsSinceEpoch == other.microsecondsSinceEpoch;

  @override
  int compareTo(DateTime other) =>
      microsecondsSinceEpoch.compareTo(other.microsecondsSinceEpoch);

  @override
  DateTime toUtc() => instant;

  @override
  DateTime toLocal() => this;

  @override
  String toIso8601String() =>
      _wallClock.toIso8601String().replaceFirst('Z', '');

  @override
  String toString() => toIso8601String();

  @override
  bool operator ==(Object other) =>
      other is DateTime && !other.isUtc && isAtSameMomentAs(other);

  @override
  int get hashCode => Object.hash(microsecondsSinceEpoch, isUtc);
}
