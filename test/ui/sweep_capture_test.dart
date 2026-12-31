import 'dart:io';

import 'package:cairn/data/database.dart';
import 'package:cairn/ui/capture/capture_screen.dart';
import 'package:cairn/ui/capture/review_screen.dart';
import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'cairn_world.dart';
import 'sweep_support.dart';
import 'ui_harness.dart';

void main() {
  Future<EntryTypeRow> typeNamed(CairnWorld world, String name) async =>
      (await world.db.allTypes()).firstWhere((t) => t.name == name);

  late EntryTypeRow quickNote;
  late EntryTypeRow howTo;

  setUpAll(() async {
    final world = await CairnWorld.open(shelf: Shelf.empty);
    quickNote = await typeNamed(world, 'Quick Note');
    howTo = await typeNamed(world, 'How-to');
    await world.close();
  });

  Widget capture(Medium medium) =>
      CaptureScreen(initialType: quickNote, initialMedium: medium);

  Future<void> record(WidgetTester tester) async {
    await tester.tap(find.bySemanticsLabel('Start recording'));
    await settle(tester);
    final mark = find.bySemanticsLabel(RegExp('Add marker'));
    await tester.tap(mark);
    await tester.pump();
  }

  sweepScreens('capture', [
    (world) => Scene('capture video', () => capture(Medium.video)),
    (world) => Scene('capture audio', () => capture(Medium.audio)),
    (world) => Scene('capture video running', () => capture(Medium.video),
        arrange: record),
    (world) => Scene('capture audio running', () => capture(Medium.audio),
        arrange: record),
    (world) => Scene('capture type picker', () => capture(Medium.audio),
        arrange: (tester) => tester.tap(find.text('Quick Note'))),
  ]);

  sweepScreens('capture, camera refused', [
    (world) {
      world.camera.failure = CameraException('CameraAccessDenied', 'no');
      return Scene('capture refused', () => capture(Medium.video));
    },
  ]);

  Widget review(CairnWorld world, Medium medium, EntryTypeRow type) {
    final path =
        world.store.newMediaPath(medium == Medium.audio ? 'm4a' : 'mp4');
    File(path).writeAsBytesSync(List.filled(64, 1));
    return ReviewScreen(
      sourcePath: path,
      medium: medium,
      type: type,
      durationMs: 1000 * 60 * 12,
      markerOffsetsMs: [for (var i = 0; i < 30; i++) i * 20000],
    );
  }

  sweepScreens('review', shelf: Shelf.awkward, [
    (world) => Scene('review video', () => review(world, Medium.video, howTo)),
    (world) =>
        Scene('review audio', () => review(world, Medium.audio, quickNote)),
    (world) => Scene(
        'review discard dialog', () => review(world, Medium.audio, quickNote),
        arrange: (tester) => tester.tap(find.text('Discard'))),
    // The encoder is not there in a host test, which is a save that fails.
    (world) => Scene(
        'review failed save', () => review(world, Medium.video, howTo),
        arrange: (tester) => tester.tap(find.text('Save'))),
    (world) => Scene(
          'review with keyboard',
          () => review(world, Medium.audio, quickNote),
          looks: const [
            Look(phone, keyboard: 320),
            Look(compactPhone, keyboard: 260, textScale: 1.3),
            Look(landscape, keyboard: 200),
            Look(smallLandscape, keyboard: 160),
          ],
        ),
  ]);
}
