/// A whole Cairn to put on screen: a real database and real files, with stand-ins
/// for the hardware behind the plugins.
library;

import 'dart:async';
import 'dart:io';

import 'package:cairn/app.dart';
import 'package:cairn/data/database.dart';
import 'package:cairn/media/media_store.dart';
import 'package:cairn/media/save_pipeline.dart';
import 'package:cairn/settings/app_settings.dart';
import 'package:cairn/ui/theme/cairn_theme.dart';
import 'package:cairn/ui/theme/tokens.dart';
import 'package:camera_platform_interface/camera_platform_interface.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:file_picker_platform_interface/file_picker_platform_interface.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:share_plus_platform_interface/share_plus_platform_interface.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

import 'ui_harness.dart';

/// How much is in the library.
enum Shelf { empty, typical, awkward }

class CairnWorld {
  CairnWorld._(this.root, this.db, this.store, this.settings);

  final Directory root;
  final CairnDatabase db;
  final MediaStore store;
  final AppSettings settings;

  /// Entry ids by what is interesting about them.
  final Map<String, int> entries = {};

  final camera = FakeCamera();
  final files = FakeFilePicker();
  final share = FakeShare();

  static Future<CairnWorld> open({
    Shelf shelf = Shelf.typical,
    bool onboarded = true,
  }) async {
    await loadRealFonts(bundled: {
      CairnType.body: [
        for (final weight in [400, 500, 600]) 'assets/fonts/Inter-$weight.ttf',
      ],
      CairnType.display: [
        for (final weight in [500, 600]) 'assets/fonts/Fraunces-$weight.ttf',
      ],
    });
    final root = Directory.systemTemp.createTempSync('cairn-ui');
    final db = CairnDatabase.forTesting(NativeDatabase.memory());
    final store = MediaStore.forTesting(root);
    if (onboarded) await db.setSetting('onboarded', 'true');
    final settings = await AppSettings.load(db);
    final world = CairnWorld._(root, db, store, settings);
    world._installPlugins();
    switch (shelf) {
      case Shelf.empty:
        break;
      case Shelf.typical:
        await world._seedTypical();
      case Shelf.awkward:
        await world._seedAwkward();
    }
    return world;
  }

  Future<void> close() async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_recorder, null);
    messenger.allMessagesHandler = null;
    await db.close();
    if (root.existsSync()) root.deleteSync(recursive: true);
  }

  /// One screen inside the app's own theme and services.
  Widget wrap(Widget screen) => AppScope(
        db: db,
        store: store,
        pipeline: SavePipeline(store),
        settings: settings,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: buildCairnTheme(CairnPalette.light),
          darkTheme: buildCairnTheme(CairnPalette.dark),
          home: screen,
        ),
      );

  /// The app as `main()` starts it.
  Widget app() => CairnApp(
        db: db,
        store: store,
        settings: settings,
        showOnboarding: !settings.onboarded,
      );

  // ------------------------------------------------------------------ content

  Future<int> add(
    String key, {
    String? title,
    String? note,
    Medium medium = Medium.audio,
    String type = 'Quick Note',
    Duration ago = Duration.zero,
    int durationMs = 41000,
    int size = 215040,
    int? original,
    List<String> tags = const [],
    List<int> markers = const [],
    bool favourite = false,
    bool withFile = true,
    bool withEnvelope = false,
    (double, double)? at,
    bool trashed = false,
  }) async {
    final path = store.newMediaPath(medium == Medium.audio ? 'm4a' : 'mp4');
    if (withFile) File(path).writeAsBytesSync(List.filled(64, 1));
    final types = await db.allTypes();
    final when = DateTime.now().subtract(ago);
    final id = await db.createEntry(
      EntriesCompanion.insert(
        title: Value(title),
        note: Value(note),
        medium: medium,
        typeId: types.firstWhere((t) => t.name == type).id,
        filePath: store.relativize(path),
        durationMs: durationMs,
        fileSizeBytes: size,
        originalSizeBytes: Value(original),
        createdAt: when,
        updatedAt: when,
        recordedAt: when,
        width: Value(medium == Medium.video ? 1080 : null),
        height: Value(medium == Medium.video ? 1920 : null),
        codec: Value(medium == Medium.video ? 'h265' : null),
        bitrateKbps: const Value(3500),
        latitude: Value(at?.$1),
        longitude: Value(at?.$2),
        isFavorite: Value(favourite),
        amplitudeEnvelope: Value(withEnvelope
            ? Uint8List.fromList([for (var i = 0; i < 400; i++) (i * 37) % 256])
            : null),
      ),
      tagIds: [for (final tag in tags) (await db.ensureTag(tag)).id],
      markerOffsetsMs: markers,
    );
    if (trashed) await db.moveToTrash(id);
    return entries[key] = id;
  }

  Future<void> _seedTypical() async {
    await add('audio',
        title: 'Bridge idea before I lose it',
        note: 'The descending line under the chorus. Try it a fourth lower.',
        ago: const Duration(minutes: 20),
        tags: ['songwriting'],
        markers: [4000, 12000, 31000],
        withEnvelope: true);
    await add('video',
        title: 'Travis picking, slow',
        medium: Medium.video,
        type: 'Practice',
        ago: const Duration(days: 1),
        durationMs: 750000,
        size: 43000000,
        original: 398000000,
        tags: ['guitar', 'fingerpicking'],
        markers: [60000, 480000],
        favourite: true);
    await add('untitled',
        type: 'Diary', ago: const Duration(days: 3), tags: ['walking']);
    await add('missing',
        title: 'Shed roof, before the rain',
        medium: Medium.video,
        type: 'Freeform',
        ago: const Duration(days: 30),
        withFile: false);
    await add('trashed', title: 'Reminder about the tax thing', trashed: true);
  }

  /// Everything a real library ends up with sooner or later.
  Future<void> _seedAwkward() async {
    await add('long',
        title: 'The whole second movement played straight through without '
            'stopping, take four, after changing the strings and moving the '
            'microphone closer to the window',
        note: List.filled(60, 'A long note that keeps going.').join(' '),
        medium: Medium.video,
        type: 'Practice',
        durationMs: 3 * 60 * 60 * 1000,
        size: 12 * 1024 * 1024 * 1024,
        original: 480 * 1024 * 1024 * 1024,
        tags: [
          for (var i = 0; i < 14; i++) 'tag number $i',
          'as-long-a-tag-as-the-database-will-take',
        ],
        markers: [for (var i = 0; i < 200; i++) i * 50000],
        favourite: true,
        at: (-33.8567844, 151.2152967));
    await add('unbroken',
        title: 'Donaudampfschifffahrtselektrizitätenhauptbetriebswerkbauunter'
            'beamtengesellschaft_final_FINAL_v2',
        ago: const Duration(hours: 1));
    await add('emoji',
        title: '👨‍👩‍👧‍👦🎸🎶 first song!! 🎉🎉🎉',
        note: 'Line one\n\n\nLine two\ttabbed',
        ago: const Duration(hours: 2),
        tags: ['👶', 'música'],
        withEnvelope: true);
    await add('rtl',
        title: 'تسجيل صوتي طويل جدا عن الرحلة إلى الجبل',
        ago: const Duration(days: 1),
        tags: ['رحلة']);
    await add('zero', title: ' ', durationMs: 0, size: 0, withEnvelope: true);
    await add('future',
        title: 'Clock was wrong', ago: const Duration(days: -400));
    await add('old', title: 'From years ago', ago: const Duration(days: 4000));
    for (var i = 0; i < 40; i++) {
      await add('n$i',
          title: 'Entry $i',
          type: const ['Quick Note', 'Diary', 'Practice', 'Freeform'][i % 4],
          ago: Duration(hours: i * 9),
          tags: i.isEven ? const ['guitar'] : const []);
    }
    for (var i = 0; i < 12; i++) {
      await add('t$i',
          title: 'Thrown away $i with quite a long name to it',
          size: 700000000,
          trashed: true);
    }
  }

  // ------------------------------------------------------------------ plugins

  static const _recorder = MethodChannel('com.llfbandit.record/messages');
  static const _quickCapture = MethodChannel('cairn/quick_capture');

  /// Answers "may I use the microphone?".
  bool microphoneAllowed = true;

  /// What the home-screen widget asked for, handed over once.
  String? pendingQuickCapture;

  void _installPlugins() {
    CameraPlatform.instance = camera;
    VideoPlayerPlatform.instance = FakeVideoPlayer();
    FilePickerPlatform.instance = files;
    SharePlatform.instance = share;
    PathProviderPlatform.instance = FakePaths(root.path);

    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    // The players use channels named after a random id, so they are answered by
    // prefix.
    messenger.allMessagesHandler = (channel, handler, message) {
      if (handler != null) return handler(message);
      if (channel.startsWith('com.ryanheise.just_audio') ||
          channel.startsWith('com.llfbandit.record/events')) {
        return Future.value(const StandardMethodCodec()
            .encodeSuccessEnvelope(<Object?, Object?>{}));
      }
      return messenger.delegate.send(channel, message);
    };
    messenger.setMockMethodCallHandler(_quickCapture, (call) async {
      final pending = pendingQuickCapture;
      pendingQuickCapture = null;
      return pending;
    });
    String? path;
    messenger.setMockMethodCallHandler(_recorder, (call) async {
      switch (call.method) {
        case 'hasPermission':
          return microphoneAllowed;
        case 'start':
          path = (call.arguments as Map)['path'] as String;
          File(path!).writeAsBytesSync(List.filled(64, 1));
          return null;
        case 'stop':
          final result = path;
          path = null;
          return result;
        case 'getAmplitude':
          return {'current': -20.0, 'max': -10.0};
      }
      return null;
    });
  }
}

class FakePaths extends PathProviderPlatform {
  FakePaths(this.root);

  final String root;

  @override
  Future<String?> getApplicationDocumentsPath() async => root;

  @override
  Future<String?> getApplicationSupportPath() async => root;

  @override
  Future<String?> getTemporaryPath() async => '$root/tmp'..let(_make);

  static void _make(String path) => Directory(path).createSync(recursive: true);
}

extension<T> on T {
  void let(void Function(T) use) => use(this);
}

class FakeShare extends SharePlatform {
  Object? failure;
  ShareParams? last;

  @override
  Future<ShareResult> share(ShareParams params) async {
    last = params;
    if (failure != null) throw failure!;
    return const ShareResult('saved', ShareResultStatus.success);
  }
}

class FakeFilePicker extends FilePickerPlatform {
  Object? failure;

  @override
  Future<PlatformFile?> pickFile({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    if (failure != null) throw failure!;
    return null;
  }
}

class FakeCamera extends CameraPlatform {
  List<CameraDescription> cameras = const [
    CameraDescription(
      name: 'back',
      lensDirection: CameraLensDirection.back,
      sensorOrientation: 90,
    ),
    CameraDescription(
      name: 'front',
      lensDirection: CameraLensDirection.front,
      sensorOrientation: 270,
    ),
  ];

  /// Thrown when the camera is opened, as a refused permission is.
  Object? failure;

  final _ready = StreamController<CameraInitializedEvent>.broadcast();
  int _next = 0;

  /// A live camera's events stop when it does; they do not end by themselves.
  static Stream<T> _never<T>() => StreamController<T>.broadcast().stream;

  @override
  Future<List<CameraDescription>> availableCameras() async => cameras;

  @override
  Future<int> createCameraWithSettings(
    CameraDescription cameraDescription,
    MediaSettings mediaSettings,
  ) async {
    if (failure != null) throw failure!;
    return ++_next;
  }

  @override
  Future<void> initializeCamera(
    int cameraId, {
    ImageFormatGroup imageFormatGroup = ImageFormatGroup.unknown,
  }) async {
    _ready.add(CameraInitializedEvent(
        cameraId, 1920, 1080, ExposureMode.auto, true, FocusMode.auto, true));
  }

  @override
  Stream<CameraInitializedEvent> onCameraInitialized(int cameraId) =>
      _ready.stream.where((event) => event.cameraId == cameraId);

  @override
  Stream<CameraResolutionChangedEvent> onCameraResolutionChanged(int id) =>
      _never();

  @override
  Stream<CameraClosingEvent> onCameraClosing(int cameraId) => _never();

  @override
  Stream<CameraErrorEvent> onCameraError(int cameraId) => _never();

  @override
  Stream<DeviceOrientationChangedEvent> onDeviceOrientationChanged() =>
      _never();

  @override
  Future<void> prepareForVideoRecording() async {}

  @override
  Future<void> startVideoCapturing(VideoCaptureOptions options) async {}

  @override
  Future<XFile> stopVideoRecording(int cameraId) async {
    final file =
        File('${Directory.systemTemp.path}/cairn-ui-take-$cameraId.mp4')
          ..writeAsBytesSync(List.filled(64, 1));
    return XFile(file.path);
  }

  @override
  Future<void> setDescriptionWhileRecording(CameraDescription d) async {}

  @override
  Widget buildPreview(int cameraId) =>
      const ColoredBox(color: Color(0xFF51606B));

  @override
  Future<void> dispose(int cameraId) async {}
}

class FakeVideoPlayer extends VideoPlayerPlatform {
  int _next = 0;

  @override
  Future<void> init() async {}

  @override
  Future<int?> create(DataSource dataSource) async => ++_next;

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) => Stream.value(VideoEvent(
        eventType: VideoEventType.initialized,
        duration: const Duration(minutes: 12, seconds: 30),
        size: const Size(1080, 1920),
      ));

  @override
  Future<void> dispose(int playerId) async {}

  @override
  Future<void> setLooping(int playerId, bool looping) async {}

  @override
  Future<void> play(int playerId) async {}

  @override
  Future<void> pause(int playerId) async {}

  @override
  Future<void> setVolume(int playerId, double volume) async {}

  @override
  Future<void> seekTo(int playerId, Duration position) async {}

  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}

  @override
  Future<Duration> getPosition(int playerId) async =>
      const Duration(seconds: 90);

  @override
  Widget buildView(int playerId) => const ColoredBox(color: Color(0xFF35524A));

  @override
  Future<void> setMixWithOthers(bool mixWithOthers) async {}
}

/// Whether capture is in the middle of a take.
bool takeRunning() =>
    find.bySemanticsLabel('Stop recording').evaluate().isNotEmpty;
