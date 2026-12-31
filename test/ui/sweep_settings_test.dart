import 'package:cairn/ui/lab/lab_screen.dart';
import 'package:cairn/ui/settings/settings_screen.dart';
import 'package:cairn/ui/settings/storage_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'cairn_world.dart';
import 'sweep_support.dart';
import 'ui_harness.dart';

void main() {
  Future<void> open(WidgetTester tester, String row) async {
    await tester.scrollUntilVisible(find.text(row), 120,
        scrollable: find.byType(Scrollable).first);
    await tester.pump();
    await tester.ensureVisible(find.text(row));
    await tester.pump();
    await tester.tap(find.text(row));
  }

  sweepScreens('settings', [
    (world) => Scene('settings', SettingsScreen.new),
    (world) => Scene('settings end', SettingsScreen.new,
        arrange: (tester) =>
            tester.drag(find.byType(ListView), const Offset(0, -6000))),
  ]);

  sweepScreens('settings, each choice', [
    for (final row in [
      'Default type',
      'Quality',
      'Maximum length',
      'Empty trash after',
      'Import from a backup',
      'Theme',
      'Check for orphaned files',
    ])
      (world) => Scene('settings $row', SettingsScreen.new,
          arrange: (tester) => open(tester, row)),
  ]);

  for (final shelf in Shelf.values) {
    sweepScreens('storage, ${shelf.name}', shelf: shelf, [
      (world) => Scene('storage ${shelf.name}', StorageScreen.new),
    ]);
  }

  sweepScreens('lab', [(world) => Scene('lab', LabScreen.new)]);
}
