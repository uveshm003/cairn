import 'package:cairn/data/database.dart';
import 'package:cairn/ui/settings/settings_screen.dart';
import 'package:camera/camera.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'cairn_world.dart';
import 'ui_harness.dart';

/// Random use on a phone where nothing works: permissions refused, the camera
/// held by another app, no file picker, nothing to share to.
void main() {
  for (var seed = 0; seed < monkeyRuns(6); seed++) {
    testWidgets('random use while every plugin fails, seed $seed',
        (tester) async {
      final world = (await tester.runAsync(CairnWorld.open))!;
      addTearDown(world.close);
      world
        ..camera.failure = CameraException('cameraNotReadable', 'in use')
        ..files.failure =
            PlatformException(code: 'read_external_storage_denied')
        ..share.failure = PlatformException(code: 'error', message: 'no target')
        ..microphoneAllowed = false;
      if (seed.isOdd) await world.settings.setPreferredMedium(Medium.audio);
      await monkey(
        tester,
        seed: 1000 + seed,
        steps: 200,
        app: seed % 3 == 2 ? world.wrap(const SettingsScreen()) : world.app(),
      );
    });
  }
}
