import 'dart:async';
import 'dart:io';

import 'package:cairn/app.dart';
import 'package:cairn/data/database.dart';
import 'package:cairn/media/media_store.dart';
import 'package:cairn/media/save_pipeline.dart';
import 'package:cairn/settings/app_settings.dart';
import 'package:cairn/ui/capture/capture_flow.dart';
import 'package:cairn/ui/capture/capture_screen.dart';
import 'package:cairn/ui/capture/review_screen.dart';
import 'package:cairn/ui/settings/settings_screen.dart';
import 'package:cairn/ui/theme/cairn_theme.dart';
import 'package:cairn/ui/theme/tokens.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Taking a recording and saving it, with a fake recorder behind the plugin
/// channel.
///
/// Every test here is a way a recording used to be lost or handled twice. None
/// of them needs a microphone: they are about what the screens do around one.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const recorder = MethodChannel('com.llfbandit.record/messages');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late Directory root;
  late CairnDatabase db;
  late MediaStore store;
  late AppSettings settings;
  late EntryTypeRow quickNote;
  late List<String> calls;

  /// Holds back the recorder's answer to the permission check, for a test that
  /// needs something to happen while a take is still starting.
  Completer<void>? permissionGate;

  setUp(() async {
    root = Directory.systemTemp.createTempSync('cairn-save');
    db = CairnDatabase.forTesting(NativeDatabase.memory());
    store = MediaStore.forTesting(root);
    settings = await AppSettings.load(db);
    await settings.setPreferredMedium(Medium.audio);
    quickNote = (await db.allTypes()).first;
    calls = [];
    permissionGate = null;

    // The recorder's event stream and the player use channels named after a
    // random id, so they are answered by prefix: an empty success to everything.
    messenger.allMessagesHandler = (channel, handler, message) {
      if (handler != null) return handler(message);
      if (channel.startsWith('com.ryanheise.just_audio') ||
          channel.startsWith('com.llfbandit.record/events')) {
        return Future.value(const StandardMethodCodec()
            .encodeSuccessEnvelope(<Object?, Object?>{}));
      }
      return messenger.delegate.send(channel, message);
    };

    String? path;
    messenger.setMockMethodCallHandler(recorder, (call) async {
      if (call.method != 'getAmplitude') calls.add(call.method);
      switch (call.method) {
        case 'hasPermission':
          await permissionGate?.future;
          return true;
        case 'start':
          path = (call.arguments as Map)['path'] as String;
          File(path!).writeAsBytesSync(List.filled(64, 1));
          return null;
        case 'stop':
          // The real call takes a moment, which is the window a second tap
          // lands in. It also answers null the second time.
          final result = path;
          path = null;
          return result;
        case 'getAmplitude':
          return {'current': -20.0, 'max': -10.0};
      }
      return null;
    });
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(recorder, null);
    messenger.allMessagesHandler = null;
    await db.close();
    if (root.existsSync()) root.deleteSync(recursive: true);
  });

  /// Real time for file and channel work, then frames. Never `pumpAndSettle`:
  /// the record button's ring animates for as long as a take runs.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 4; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)));
      await tester.pump(const Duration(milliseconds: 200));
    }
  }

  Future<void> pump(WidgetTester tester, Widget home) async {
    await tester.pumpWidget(AppScope(
      db: db,
      store: store,
      pipeline: SavePipeline(store),
      settings: settings,
      child: MaterialApp(theme: buildCairnTheme(CairnPalette.dark), home: home),
    ));
    await settle(tester);
  }

  /// Takes the screens down inside the test. Drift ends a watched query on a
  /// zero-length timer, which has to fire before the test's clock goes away or
  /// closing the database waits on it forever.
  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await settle(tester);
  }

  void testScreens(String name, Future<void> Function(WidgetTester) body) {
    testWidgets(name, (tester) async {
      try {
        await body(tester);
      } finally {
        await unmount(tester);
      }
    }, timeout: const Timeout(Duration(seconds: 30)));
  }

  /// A stand-in for the library, with capture opened on top of it.
  Future<void> openCapture(WidgetTester tester) async {
    await pump(
      tester,
      Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            onPressed: () => startCapture(context),
            child: const Text('record'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('record'));
    await settle(tester);
    expect(find.byType(CaptureScreen), findsOneWidget);
  }

  Future<void> startTake(WidgetTester tester) async {
    await tester.tap(find.bySemanticsLabel('Start recording'));
    await settle(tester);
    // The take is timed on a real stopwatch, and under 400ms is a mis-tap.
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 450)));
    await tester.pump();
    expect(find.bySemanticsLabel('Stop recording'), findsOneWidget);
  }

  group('capture', () {
    testScreens('tapping stop twice opens review once', (tester) async {
      await openCapture(tester);
      await startTake(tester);

      final button = tester.getCenter(find.bySemanticsLabel('Stop recording'));
      await tester.tapAt(button);
      await tester.tapAt(button);
      await settle(tester);

      expect(calls.where((c) => c == 'stop'), hasLength(1));
      expect(find.byType(ReviewScreen, skipOffstage: false), findsOneWidget);
    });

    testScreens('tapping record twice starts one take', (tester) async {
      await openCapture(tester);
      final gate = permissionGate = Completer<void>();
      final button = tester.getCenter(find.bySemanticsLabel('Start recording'));
      await tester.tapAt(button);
      await tester.tapAt(button);
      gate.complete();
      await settle(tester);
      expect(calls.where((c) => c == 'start'), hasLength(1));
      expect(calls.where((c) => c == 'hasPermission'), hasLength(1),
          reason: 'the second tap should not reach the recorder at all');
      expect(find.bySemanticsLabel('Stop recording'), findsOneWidget);
    });

    testScreens('the back gesture mid-take keeps the recording',
        (tester) async {
      await openCapture(tester);
      await startTake(tester);

      await tester.binding.handlePopRoute();
      await settle(tester);

      expect(find.byType(ReviewScreen), findsOneWidget,
          reason: 'back stops the take, it does not throw it away');
    });

    testScreens('a second request to capture is ignored while one is open',
        (tester) async {
      await openCapture(tester);
      final context = tester.element(find.byType(CaptureScreen));
      startCapture(context, medium: Medium.audio);
      await settle(tester);
      expect(find.byType(CaptureScreen, skipOffstage: false), findsOneWidget);
    });
  });

  group('saving', () {
    late File source;

    Future<void> pumpReview(WidgetTester tester) async {
      source = File(store.newMediaPath('m4a'))
        ..writeAsBytesSync(List.filled(64, 1));
      await pump(
        tester,
        ReviewScreen(
          sourcePath: source.path,
          medium: Medium.audio,
          type: quickNote,
          durationMs: 5000,
        ),
      );
    }

    int filesInMedia() =>
        Directory(store.resolve(MediaStore.mediaDirName)).listSync().length;

    Future<void> breakSaving() => db.customStatement(
        'CREATE TRIGGER full BEFORE INSERT ON entries '
        "BEGIN SELECT RAISE(ABORT, 'disk full'); END");

    testScreens('a failed save keeps the recording, and retrying works',
        (tester) async {
      // Storing the media consumes the capture file. The old cleanup then
      // deleted the stored copy too, under a message saying it could not save.
      await tester.runAsync(breakSaving);
      await pumpReview(tester);
      await tester.tap(find.text('Save'));
      await settle(tester);

      expect(find.textContaining('Could not save'), findsOneWidget);
      expect(filesInMedia(), 1, reason: 'the only copy must survive');

      await tester.runAsync(() => db.customStatement('DROP TRIGGER full'));
      await tester.tap(find.text('Save'));
      await settle(tester);

      final entries =
          (await tester.runAsync(() => db.allEntriesIncludingTrash()))!;
      expect(entries, hasLength(1));
      expect(store.existsRelative(entries.single.filePath), isTrue);
      expect(filesInMedia(), 1);
    });

    testScreens('discarding after a failed save leaves nothing behind',
        (tester) async {
      await tester.runAsync(breakSaving);
      await pumpReview(tester);
      await tester.tap(find.text('Save'));
      await settle(tester);

      await tester.tap(find.text('Discard'));
      await settle(tester);
      await tester.tap(find.widgetWithText(FilledButton, 'Discard'));
      await settle(tester);

      expect(filesInMedia(), 0);
    });

    testScreens('an entry is dated when it was recorded', (tester) async {
      final before = DateTime.now();
      await pumpReview(tester);
      await tester.tap(find.text('Save'));
      await settle(tester);

      final entry =
          (await tester.runAsync(() => db.allEntriesIncludingTrash()))!.single;
      // A 5 second take reviewed straight away started 5 seconds ago. Checked
      // against 4, because the database keeps whole seconds.
      expect(
        before.difference(entry.recordedAt),
        greaterThanOrEqualTo(const Duration(seconds: 4)),
      );
    });
  });

  testScreens('settings opens without an error on its first frame',
      (tester) async {
    // It threw while the entry types were still loading, which showed as a grey
    // box in a release build.
    await tester.pumpWidget(AppScope(
      db: db,
      store: store,
      pipeline: SavePipeline(store),
      settings: settings,
      child: MaterialApp(
        theme: buildCairnTheme(CairnPalette.light),
        home: const SettingsScreen(),
      ),
    ));
    expect(tester.takeException(), isNull);
    await settle(tester);
    expect(find.text('Default type'), findsOneWidget);
  });
}
