/// The A-B loop and the timeline, against real players.
///
/// Host tests stop at the pure rules (`resolveSeek`, `closeLoop`): the players
/// behind them need a platform. This drives the actual controls over a video
/// from the camera and an audio file written here.
///
/// Run with:
///   flutter test integration_test/playback_test.dart -d `device`
///
/// Camera and microphone permissions must already be granted.
library;

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:cairn/data/database.dart';
import 'package:cairn/ui/theme/cairn_theme.dart';
import 'package:cairn/ui/theme/tokens.dart';
import 'package:cairn/ui/widgets/media_preview.dart';
import 'package:cairn/ui/widgets/waveform.dart';
import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:video_player/video_player.dart';

/// Six seconds of a quiet 440 Hz tone, as a WAV.
Uint8List _tone() {
  const rate = 16000, samples = rate * 6;
  final bytes = ByteData(44 + samples * 2);
  void text(int at, String value) {
    for (var i = 0; i < value.length; i++) {
      bytes.setUint8(at + i, value.codeUnitAt(i));
    }
  }

  text(0, 'RIFF');
  bytes.setUint32(4, 36 + samples * 2, Endian.little);
  text(8, 'WAVEfmt ');
  bytes.setUint32(16, 16, Endian.little);
  bytes.setUint16(20, 1, Endian.little); // PCM
  bytes.setUint16(22, 1, Endian.little); // mono
  bytes.setUint32(24, rate, Endian.little);
  bytes.setUint32(28, rate * 2, Endian.little);
  bytes.setUint16(32, 2, Endian.little);
  bytes.setUint16(34, 16, Endian.little);
  text(36, 'data');
  bytes.setUint32(40, samples * 2, Endian.little);
  for (var i = 0; i < samples; i++) {
    bytes.setInt16(44 + i * 2,
        (2000 * math.sin(i * 440 * 2 * math.pi / rate)).round(), Endian.little);
  }
  return bytes.buffer.asUint8List();
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  final files = <File>[];
  tearDown(() {
    for (final file in files) {
      if (file.existsSync()) file.deleteSync();
    }
    files.clear();
  });

  Future<void> show(WidgetTester tester, File file, Medium medium,
      {List<int> markers = const []}) async {
    files.add(file);
    await tester.pumpWidget(MaterialApp(
      theme: buildCairnTheme(CairnPalette.dark),
      home: Scaffold(
        body: SingleChildScrollView(
          child: MediaPreview(
            path: file.path,
            medium: medium,
            durationMs: 6000,
            markerOffsetsMs: markers,
            transport: true,
          ),
        ),
      ),
    ));
  }

  /// Pumps real frames until [done], and fails rather than hanging.
  Future<void> until(WidgetTester tester, bool Function() done,
      {String? reason, Duration limit = const Duration(seconds: 12)}) async {
    final watch = Stopwatch()..start();
    while (!done()) {
      if (watch.elapsed > limit) fail('timed out waiting: $reason');
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> tapText(WidgetTester tester, Pattern text) async {
    final finder = find.textContaining(text);
    await tester.ensureVisible(finder);
    await tester.pump();
    await tester.tap(finder);
    await tester.pump(const Duration(milliseconds: 100));
  }

  testWidgets('video: a loop that runs to the end keeps going', (tester) async {
    final camera = CameraController(
      (await availableCameras()).first,
      ResolutionPreset.medium,
      enableAudio: false,
    );
    await camera.initialize();
    await camera.startVideoRecording();
    await Future<void>.delayed(const Duration(seconds: 5));
    final file = File((await camera.stopVideoRecording()).path);
    await camera.dispose();

    await show(tester, file, Medium.video);
    await until(tester, () => find.byType(VideoPlayer).evaluate().isNotEmpty,
        reason: 'the video to open');
    final player =
        tester.widget<VideoPlayer>(find.byType(VideoPlayer)).controller;
    final length = player.value.duration.inMilliseconds;

    // A two seconds before the end, B at the very end.
    await player.seekTo(Duration(milliseconds: length - 2000));
    await tester.pump(const Duration(milliseconds: 300));
    await tapText(tester, 'Loop from here');
    await player.seekTo(player.value.duration);
    await tester.pump(const Duration(milliseconds: 300));
    await tapText(tester, 'Loop to here');
    await player.play();

    // Three passes. Without the restart it stopped after the first.
    var wraps = 0, last = 0;
    await until(tester, () {
      final now = player.value.position.inMilliseconds;
      if (now < last - 800) wraps++;
      last = now;
      return wraps >= 3;
    }, reason: 'the loop to come round three times (got $wraps)');

    // Dragging back to the start leaves the loop, and stays left.
    final bar = tester.getRect(find.byType(VideoTimeline));
    await tester.timedDragFrom(
      Offset(bar.left + bar.width * 0.8, bar.center.dy),
      Offset(-bar.width * 0.75, 0),
      const Duration(milliseconds: 300),
    );
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.textContaining('Loop from here'), findsOneWidget,
        reason: 'leaving the loop clears it');
    expect(player.value.position.inMilliseconds, lessThan(length - 2000));

    // Played to the end with no loop, the play button comes back.
    await player.play();
    await until(tester, () => player.value.isCompleted, reason: 'the end');
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.bySemanticsLabel('Play'), findsWidgets);
    debugPrint('VIDEO LOOP: $wraps passes over the last 2s of a ${length}ms file');

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('audio: the loop keeps its place on the whole timeline',
      (tester) async {
    final dir = await getTemporaryDirectory();
    final file = File('${dir.path}/loop-test.wav')..writeAsBytesSync(_tone());
    await show(tester, file, Medium.audio, markers: [5000]);

    double value() => tester.widget<Slider>(find.byType(Slider)).value;
    await until(
        tester,
        () =>
            find.byType(Slider).evaluate().isNotEmpty &&
            tester.widget<Slider>(find.byType(Slider)).max >= 5900,
        reason: 'the audio to open');

    await tester.tap(find.byTooltip('Play'));
    await until(tester, () => value() >= 1000, reason: 'one second in');
    await tapText(tester, 'Loop from here');
    final a = value();
    expect(a, greaterThan(900), reason: 'placing A must not restart playback');

    await until(tester, () => value() >= a + 1500, reason: 'B');
    await tapText(tester, 'Loop to here');

    // Two passes, with the playhead always drawn inside the loop and against
    // the length of the whole file rather than of the clip.
    var wraps = 0, last = value(), highest = 0.0, lowest = double.infinity;
    await until(tester, () {
      final now = value();
      if (now < last - 700) wraps++;
      if (wraps > 0) {
        highest = math.max(highest, now);
        lowest = math.min(lowest, now);
      }
      last = now;
      return wraps >= 3;
    }, reason: 'the audio loop to come round');
    expect(tester.widget<Slider>(find.byType(Slider)).max,
        greaterThanOrEqualTo(5900));
    expect(lowest, greaterThan(a - 400));
    expect(highest, lessThan(a + 2400));
    debugPrint('AUDIO LOOP: from $a, playhead stayed in $lowest..$highest');

    // A marker outside the loop leaves it.
    await tapText(tester, '0:05');
    await until(tester, () => value() >= 4900, reason: 'the marker at 0:05');
    expect(find.textContaining('Loop from here'), findsOneWidget);

    // Skip silence is Android only, and had never been switched on a device.
    if (Platform.isAndroid) {
      await tapText(tester, 'Skip silence');
      await tester.pump(const Duration(milliseconds: 500));
      final chip = tester.widget<FilterChip>(
          find.widgetWithText(FilterChip, 'Skip silence'));
      expect(chip.selected, isTrue, reason: 'the platform accepted it');
    }

    await tester.pumpWidget(const SizedBox());
  });
}
