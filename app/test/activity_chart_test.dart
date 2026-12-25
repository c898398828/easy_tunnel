import 'dart:io';

import 'package:easy_tunnel/providers/tunnel_provider.dart';
import 'package:easy_tunnel/services/dependency_service.dart';
import 'package:easy_tunnel/services/docker_service.dart';
import 'package:easy_tunnel/services/port_monitor_service.dart';
import 'package:easy_tunnel/services/storage_service.dart';
import 'package:easy_tunnel/services/usage_history_service.dart';
import 'package:easy_tunnel/ui/widgets/activity_chart.dart';
import 'package:easy_tunnel/ui/widgets/custom_time_dialog.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

class _ChartStorage extends StorageService {
  _ChartStorage() : super(File('unused-chart.json'));

  @override
  Future<void> save(AppConfig config) async {}
}

class _ChartHistory extends UsageHistory {
  @override
  Future<void> saveTo(File file) async {}
}

class _ChartProvider extends TunnelProvider {
  final _history = _ChartHistory();

  _ChartProvider()
    : super(
        storage: _ChartStorage(),
        deps: DependencyService(Directory.systemTemp),
        portMonitor: PortMonitorService(
          runner: (executable, arguments) async => ProcessResult(0, 0, '', ''),
        ),
        docker: DockerService(
          runner: (executable, arguments) async => ProcessResult(0, 0, '', ''),
        ),
      );

  @override
  UsageHistory get usage => _history;
}

Future<int> _chartTotal(
  WidgetTester tester,
  TunnelProvider provider,
  DateTime start,
  DateTime end, {
  TimeRangeOption option = TimeRangeOption.custom,
}) async {
  tester.view.physicalSize = const Size(800, 500);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    ChangeNotifierProvider<TunnelProvider>.value(
      value: provider,
      child: MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 640,
            height: 240,
            child: ActivityChart(
              timeRange: option,
              customStart: start,
              customEnd: end,
              now: () => end,
            ),
          ),
        ),
      ),
    ),
  );
  final regions = tester
      .widgetList<MouseRegion>(
        find.descendant(
          of: find.byType(ActivityChart),
          matching: find.byType(MouseRegion),
        ),
      )
      .where((region) => region.onEnter != null)
      .toList();
  expect(regions, isNotEmpty);
  var total = 0;
  for (final region in regions) {
    region.onEnter!(const PointerEnterEvent());
    await tester.pump();
    final labels = tester
        .widgetList<Text>(find.byType(Text))
        .map((label) => label.data ?? '')
        .where((label) => RegExp(r'^\d+ 请求$').hasMatch(label))
        .toList();
    expect(labels, hasLength(1));
    total += int.parse(labels.single.split(' ').first);
  }
  expect(tester.takeException(), isNull);
  return total;
}

void main() {
  for (final option in [TimeRangeOption.oneHour, TimeRangeOption.fourHours]) {
    testWidgets('近期区间立即显示当前分钟且裁剪前后边界 option=$option', (tester) async {
      final provider = _ChartProvider();
      addTearDown(provider.dispose);
      final now = DateTime(2026, 12, 25, 2, 30);
      final minutes = option == TimeRangeOption.oneHour ? 60 : 240;
      final oldest = now.subtract(Duration(minutes: minutes - 1));
      provider.usage.add(5, at: now.subtract(Duration(minutes: minutes)));
      provider.usage.add(7, at: oldest);
      provider.usage.add(3, at: now);
      provider.usage.add(11, at: now.add(const Duration(minutes: 1)));
      final total = await _chartTotal(
        tester,
        provider,
        oldest,
        now,
        option: option,
      );
      expect(total, 10);
    });
  }

  testWidgets('自定义分钟区间不计入截止时间后的流量', (tester) async {
    final provider = _ChartProvider();
    addTearDown(provider.dispose);
    provider.usage.add(3, at: DateTime(2026, 12, 24, 10, 5));
    provider.usage.add(11, at: DateTime(2026, 12, 24, 10, 31));
    final total = await _chartTotal(
      tester,
      provider,
      DateTime(2026, 12, 24, 10),
      DateTime(2026, 12, 24, 10, 31),
    );
    expect(total, 3);
  });

  testWidgets('自定义小时区间同时裁剪起始和截止边界', (tester) async {
    final provider = _ChartProvider();
    addTearDown(provider.dispose);
    provider.usage.add(5, at: DateTime(2026, 12, 23, 10));
    provider.usage.add(7, at: DateTime(2026, 12, 23, 11));
    provider.usage.add(3, at: DateTime(2026, 12, 24, 12, 10));
    provider.usage.add(11, at: DateTime(2026, 12, 24, 13));
    final total = await _chartTotal(
      tester,
      provider,
      DateTime(2026, 12, 23, 10, 15),
      DateTime(2026, 12, 24, 12, 15),
    );
    expect(total, 10);
  });

  testWidgets('超过分钟保留期的区间使用已保存的小时统计', (tester) async {
    final provider = _ChartProvider();
    addTearDown(provider.dispose);
    provider.usage.add(2, at: DateTime(2026, 12, 24, 11));
    provider.usage.add(3, at: DateTime(2026, 12, 24, 18));
    provider.usage.add(99, at: DateTime(2026, 12, 24, 20));
    final total = await _chartTotal(
      tester,
      provider,
      DateTime(2026, 12, 24, 10),
      DateTime(2026, 12, 24, 19),
    );
    expect(total, 5);
  });

  testWidgets('较早的短区间也使用未过期的小时统计', (tester) async {
    final provider = _ChartProvider();
    addTearDown(provider.dispose);
    provider.usage.add(7, at: DateTime(2026, 12, 24, 10, 30));
    provider.usage.add(99, at: DateTime(2026, 12, 24, 20));
    final total = await _chartTotal(
      tester,
      provider,
      DateTime(2026, 12, 24, 10),
      DateTime(2026, 12, 24, 11),
    );
    expect(total, 7);
  });

  testWidgets('超过小时保留期的区间回退到日统计', (tester) async {
    final provider = _ChartProvider();
    addTearDown(provider.dispose);
    provider.usage.add(3, at: DateTime(2026, 12, 2, 12));
    provider.usage.add(5, at: DateTime(2026, 12, 9, 12));
    provider.usage.add(99, at: DateTime(2026, 12, 12, 12));
    final total = await _chartTotal(
      tester,
      provider,
      DateTime(2026, 12, 1),
      DateTime(2026, 12, 10),
    );
    expect(total, 8);
  });

  testWidgets('自然月视图覆盖最近三十一天并包含今天', (tester) async {
    final provider = _ChartProvider();
    addTearDown(provider.dispose);
    final now = DateTime.now();
    final start = DateTime(now.year, now.month, now.day - 30);
    for (var index = 0; index < 31; index++) {
      provider.usage.add(
        1,
        at: DateTime(start.year, start.month, start.day + index, 12),
      );
    }
    final total = await _chartTotal(
      tester,
      provider,
      start,
      now,
      option: TimeRangeOption.oneMonth,
    );
    expect(total, 31);
  });

  testWidgets('自然周视图覆盖周一至周日且不重复日桶', (tester) async {
    final provider = _ChartProvider();
    addTearDown(provider.dispose);
    final now = DateTime.now();
    final monday = DateTime(now.year, now.month, now.day - (now.weekday - 1));
    for (var index = 0; index < 7; index++) {
      provider.usage.add(
        1,
        at: DateTime(monday.year, monday.month, monday.day + index, 12),
      );
    }
    final total = await _chartTotal(
      tester,
      provider,
      monday,
      now,
      option: TimeRangeOption.oneWeek,
    );
    expect(total, 7);
  });

  testWidgets('自然日区间包含截止日期的分钟尾部', (tester) async {
    final provider = _ChartProvider();
    addTearDown(provider.dispose);
    provider.usage.add(5, at: DateTime(2026, 3, 2, 12));
    provider.usage.add(7, at: DateTime(2026, 3, 31, 0, 10));
    provider.usage.add(11, at: DateTime(2026, 3, 31, 0, 30));
    final total = await _chartTotal(
      tester,
      provider,
      DateTime(2026, 3, 1),
      DateTime(2026, 3, 31, 0, 30),
    );
    expect(total, 12);
  });

  testWidgets('长自定义区间完整覆盖截止日期且不重复日桶', (tester) async {
    final provider = _ChartProvider();
    addTearDown(provider.dispose);
    provider.usage.add(5, at: DateTime(2026, 12, 1, 8));
    provider.usage.add(3, at: DateTime(2026, 12, 2, 12));
    provider.usage.add(11, at: DateTime(2026, 12, 17, 12));
    provider.usage.add(13, at: DateTime(2026, 12, 18, 10));
    provider.usage.add(17, at: DateTime(2026, 12, 18, 15));
    final total = await _chartTotal(
      tester,
      provider,
      DateTime(2026, 12, 1, 12),
      DateTime(2026, 12, 18, 12),
    );
    expect(total, 27);
  });
}
