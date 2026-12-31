import 'package:cairn/data/demo_seed.dart';
import 'package:cairn/ui/settings/settings_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'cairn_world.dart';
import 'ui_harness.dart';

/// What the settings screen does when the thing it was asked for goes wrong.
void main() {
  test('demo entries are only ever added when asked for', () {
    // Committed as `true` once, which filled every debug install with them.
    expect(seedDemoRequested, isFalse);
  });

  Future<CairnWorld> open(WidgetTester tester) async {
    final world = (await tester.runAsync(CairnWorld.open))!;
    addTearDown(world.close);
    addTearDown(() => Look.reset(tester));
    const Look(tablet).apply(tester);
    await tester.pumpWidget(world.wrap(const SettingsScreen()));
    await settle(tester);
    return world;
  }

  Future<void> tapRow(WidgetTester tester, String row) async {
    await tester.scrollUntilVisible(find.text(row), 200,
        scrollable: find.byType(Scrollable).first);
    await tester.pump();
    await tester.tap(find.text(row));
    await settle(tester, rounds: 10);
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await settle(tester);
  }

  testWidgets('a failed job takes the busy card down and says so',
      (tester) async {
    final world = await open(tester);
    await world.db.customStatement('DROP TABLE entry_search');
    await tapRow(tester, 'Rebuild search index');

    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.textContaining('That did not work'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await close(tester);
  });

  testWidgets('a file picker that will not open is reported', (tester) async {
    final world = await open(tester);
    world.files.failure = PlatformException(code: 'denied');
    await tapRow(tester, 'Import from a backup');
    await tester.tap(find.text('Merge'));
    await settle(tester);

    expect(
        find.textContaining('Could not open the file picker'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await close(tester);
  });

  testWidgets('export tells the share sheet where to point', (tester) async {
    // An iPad refuses to show the sheet otherwise.
    final world = await open(tester);
    await tapRow(tester, 'Export everything');
    // Zipping is real work on real files.
    for (var i = 0; i < 50 && world.share.last == null; i++) {
      await settle(tester);
    }

    final origin = world.share.last?.sharePositionOrigin;
    expect(origin, isNotNull);
    expect(origin!.isEmpty, isFalse);
    expect((Offset.zero & tablet.size).contains(origin.center), isTrue);
    await close(tester);
  });
}
