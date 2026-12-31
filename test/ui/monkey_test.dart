import 'package:cairn/data/database.dart';
import 'package:cairn/ui/settings/settings_screen.dart';
import 'package:flutter_test/flutter_test.dart';

import 'cairn_world.dart';
import 'ui_harness.dart';

/// Random use of the whole app. See [monkey].
///
/// To go looking for trouble rather than guard against it, run more:
///
///     MONKEY_RUNS=100 flutter test test/ui/monkey_test.dart
void main() {
  for (var seed = 0; seed < monkeyRuns(6); seed++) {
    testWidgets('random use, seed $seed', (tester) async {
      final world = (await tester.runAsync(() => CairnWorld.open(
            shelf: Shelf.values[seed % Shelf.values.length],
            onboarded: seed.isOdd,
          )))!;
      addTearDown(world.close);
      if (seed % 3 == 1) {
        await world.settings.setPreferredMedium(Medium.audio);
      }
      await monkey(
        tester,
        seed: seed,
        steps: 250,
        app: world.app(),
        lingerWhile: takeRunning,
      );
    });
  }

  // Settings is a menu deep, and random use rarely stays there.
  for (var seed = 0; seed < monkeyRuns(3); seed++) {
    testWidgets('random use of settings, seed $seed', (tester) async {
      final world = (await tester.runAsync(CairnWorld.open))!;
      addTearDown(world.close);
      await monkey(
        tester,
        seed: 2000 + seed,
        steps: 200,
        app: world.wrap(const SettingsScreen()),
      );
    });
  }
}
