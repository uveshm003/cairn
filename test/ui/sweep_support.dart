import 'package:flutter_test/flutter_test.dart';

import 'cairn_world.dart';
import 'ui_harness.dart';

/// Sweeps [scenes] through every size and text scale in one world.
void sweepScreens(
  String name,
  List<Scene Function(CairnWorld world)> scenes, {
  Shelf shelf = Shelf.typical,
}) {
  testWidgets(name, (tester) async {
    final world = (await tester.runAsync(() => CairnWorld.open(shelf: shelf)))!;
    addTearDown(world.close);
    // Lazily, because making a scene can change the world it is shown in.
    await sweep(tester, scenes.map((scene) => scene(world)), wrap: world.wrap);
  });
}
