import 'package:cairn/ui/detail/entry_detail_screen.dart';
import 'package:cairn/ui/library/library_screen.dart';
import 'package:cairn/ui/onboarding/onboarding_screen.dart';
import 'package:cairn/ui/trash/trash_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'cairn_world.dart';
import 'sweep_support.dart';
import 'ui_harness.dart';

void main() {
  for (final shelf in Shelf.values) {
    sweepScreens('library, ${shelf.name}', shelf: shelf, [
      (world) => Scene('library ${shelf.name}', LibraryScreen.new),
    ]);
  }

  sweepScreens('library, awkward, as a grid', shelf: Shelf.awkward, [
    (world) => Scene('library grid', LibraryScreen.new,
        arrange: (tester) => world.settings.setGridView(true)),
  ]);

  sweepScreens('library, searching for nothing', [
    (world) =>
        Scene('library no match', LibraryScreen.new, arrange: (tester) async {
          await tester.enterText(find.byType(TextField), 'zzz');
          await tester.pump(const Duration(milliseconds: 300));
        }),
  ]);

  sweepScreens('library, filter sheet', shelf: Shelf.awkward, [
    (world) =>
        Scene('filter sheet', LibraryScreen.new, arrange: (tester) async {
          await tester.tap(find.byTooltip('Filter'));
        }),
    (world) => Scene('filtered', LibraryScreen.new, arrange: (tester) async {
          await tester.tap(find.byTooltip('Filter'));
          await settle(tester);
          await tester.tap(find.text('This month'));
          await tester.pump();
          await tester.tap(find.textContaining('Apply'));
        }),
  ]);

  for (final key in ['audio', 'video', 'untitled', 'missing']) {
    sweepScreens('entry, $key', [
      (world) => Scene(
          'entry $key', () => EntryDetailScreen(entryId: world.entries[key]!)),
    ]);
  }

  for (final key in ['long', 'unbroken', 'emoji', 'rtl', 'zero']) {
    sweepScreens('entry, $key', shelf: Shelf.awkward, [
      (world) => Scene(
          'entry $key', () => EntryDetailScreen(entryId: world.entries[key]!)),
    ]);
  }

  sweepScreens('entry, editing', shelf: Shelf.awkward, [
    (world) => Scene(
          'entry editing',
          () => EntryDetailScreen(entryId: world.entries['long']!),
          arrange: (tester) => tester.tap(find.byTooltip('Edit')),
        ),
  ]);

  sweepScreens('entry, moving to trash', [
    (world) => Scene(
          'entry delete dialog',
          () => EntryDetailScreen(entryId: world.entries['audio']!),
          arrange: (tester) => tester.tap(find.byTooltip('Move to trash')),
        ),
  ]);

  sweepScreens('trash, empty', shelf: Shelf.empty, [
    (world) => Scene('trash empty', TrashScreen.new),
  ]);
  sweepScreens('trash, full', shelf: Shelf.awkward, [
    (world) => Scene('trash full', TrashScreen.new),
    (world) => Scene('trash dialog', TrashScreen.new,
        arrange: (tester) => tester.tap(find.text('Empty'))),
  ]);

  sweepScreens('onboarding', shelf: Shelf.empty, [
    for (var page = 0; page < 3; page++)
      (world) => Scene('onboarding ${page + 1}', OnboardingScreen.new,
              arrange: (tester) async {
            for (var i = 0; i < page; i++) {
              await tester.tap(find.byType(FilledButton));
              await settle(tester);
            }
          }),
  ]);
}
