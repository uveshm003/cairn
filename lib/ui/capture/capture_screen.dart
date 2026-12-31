/// Capture (requirements.md §13): live duration against the type's limit,
/// auto-stop at the cap, then straight into review.
///
/// Video and audio share one screen so the medium is a toggle rather than a
/// separate destination — which is what keeps capture inside §5's two-tap budget
/// whichever one the user wants.
///
/// The chrome is dark in both themes. A viewfinder with a paper-white surround
/// fights the image, and every camera the user already knows is dark here.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:record/record.dart';

import '../../app.dart';
import '../../data/database.dart';
import '../../domain/amplitude_envelope.dart';
import '../../domain/camera_choice.dart';
import '../../domain/encoding_profile.dart';
import '../theme/cairn_theme.dart';
import '../theme/tokens.dart';
import '../widgets/cairn_mark.dart';
import '../widgets/formatting.dart';
import 'capture_flow.dart';
import 'review_screen.dart';

/// Fixed chrome colours: this screen does not follow the light/dark palette.
const _chrome = Color(0xFF0B0B0C);
const _chromeText = Color(0xFFF4F2EE);
const _chromeMuted = Color(0xFF9A968F);

/// For anything drawn straight onto the camera picture, which can be any
/// brightness: grey text and a pale backing both vanish against a white wall.
const _overPicture = Color(0xFFDAD6CF);
const _overPictureBacking = Color(0x8C000000);

class CaptureScreen extends StatefulWidget {
  const CaptureScreen({
    super.key,
    required this.initialType,
    this.initialMedium,
  });

  final EntryTypeRow initialType;

  /// Which medium to open on. Null means "use the remembered one", which is
  /// what the in-app path wants; the home-screen widget passes an explicit
  /// medium because its two buttons are the whole point of it.
  final Medium? initialMedium;

  @override
  State<CaptureScreen> createState() => _CaptureScreenState();
}

/// Upper bound on markers per entry.
///
/// Not a product limit anyone will reach deliberately -- it is there so a stuck
/// finger or a pocket tap cannot write thousands of rows against one recording.
const _maxMarkers = 200;

class _CaptureScreenState extends State<CaptureScreen>
    with WidgetsBindingObserver {
  late EntryTypeRow _type = widget.initialType;

  /// Resolved in `didChangeDependencies`, which is the first legal moment to
  /// read the remembered medium out of AppScope -- the same constraint that
  /// keeps `_prepare()` out of `initState`.
  Medium _medium = Medium.video;

  CameraController? _camera;

  /// Cached so the flip button can be shown or hidden without re-enumerating,
  /// and so the flip itself does not have to await `availableCameras()` again.
  List<CameraDescription> _cameras = const [];
  CameraLensDirection? _lens;

  /// Created on first audio use, not up front.
  ///
  /// The constructor starts a platform call, so building one for a video
  /// capture that never records audio is both wasteful and a failure point on
  /// platforms where the plugin is absent.
  AudioRecorder? _recorder;

  AudioRecorder get _audio => _recorder ??= AudioRecorder();

  bool _recording = false;

  /// True while a take is starting or finishing. Both are platform calls that
  /// take long enough for a second tap to land: two stops opened the review
  /// screen twice for one file, and two starts failed the second and hid the
  /// viewfinder while the first was still recording.
  bool _busy = false;

  /// Counts calls to [_prepare]. A camera takes a moment to open, and one that
  /// finishes opening after the user has moved on to audio has to be let go
  /// rather than left running behind the meter.
  int _prepareRun = 0;

  bool _initialising = true;
  String? _error;

  Stopwatch? _stopwatch;
  Timer? _ticker;
  Duration _elapsed = Duration.zero;
  double _level = 0;
  StreamSubscription<Amplitude>? _amplitudeSub;

  String? _pendingPath;

  /// Marker offsets in milliseconds, timed off [_stopwatch] while recording.
  ///
  /// Held here rather than written straight through, because the offsets are
  /// only safe once the *stored* file's duration is known -- see
  /// `normalizeMarkers`.
  final List<int> _markers = [];

  /// Collects the amplitude envelope for waveform scrubbing. Audio only: the
  /// camera plugin reports no levels, so a video entry has no envelope.
  EnvelopeRecorder? _envelope;

  int get _maxMs {
    // The type's cap, never above the global ceiling (§6).
    final hardCap = AppScope.of(context).settings.hardCapMs.value;
    return _type.maxDurationMs < hardCap ? _type.maxDurationMs : hardCap;
  }

  double get _progress =>
      (_elapsed.inMilliseconds / _maxMs).clamp(0.0, 1.0).toDouble();

  bool get _nearLimit => _elapsed.inMilliseconds > _maxMs - 10000;

  /// The overlay style to put back on the way out.
  ///
  /// Captured from the theme while the context is still valid, because dispose()
  /// must not read inherited widgets — and because a hardcoded value is wrong
  /// half the time. The library screen uses a custom header rather than an
  /// AppBar, so Material's automatic overlay handling does not restore this.
  SystemUiOverlayStyle? _restoreOverlayStyle;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Light *glyphs*, because this screen's chrome is dark in either theme.
    SystemChrome.setSystemUIOverlayStyle(SystemUiOverlayStyle.light);
    // NB: _prepare() is deliberately *not* called here, and neither is the
    // remembered-medium read. Both touch AppScope, and reading an inherited
    // widget before initState returns throws.
  }

  bool _prepared = false;

  /// Which medium to open on, in priority order: an explicit request from the
  /// home-screen widget, then the type's own constraint, then the remembered
  /// choice.
  ///
  /// The type outranks the remembered medium because a video-only type simply
  /// cannot honour it (S6), and it outranks nothing else -- a widget tap on
  /// "Audio" against a video-only type still has to land somewhere legal.
  Medium _resolveInitialMedium() {
    final requested = widget.initialMedium ??
        AppScope.of(context).settings.preferredMedium.value;
    return switch (_type.allowedMedium) {
      AllowedMedium.audioOnly => Medium.audio,
      AllowedMedium.videoOnly => Medium.video,
      AllowedMedium.both => requested,
    };
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Dark canvas wants light glyphs, and vice versa.
    _restoreOverlayStyle = context.palette.isDark
        ? SystemUiOverlayStyle.light
        : SystemUiOverlayStyle.dark;

    // First legal moment to read inherited widgets, so this is where capture
    // actually starts up.
    if (!_prepared) {
      _prepared = true;
      _medium = _resolveInitialMedium();
      _prepare();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    SystemChrome.setSystemUIOverlayStyle(
      _restoreOverlayStyle ?? SystemUiOverlayStyle.dark,
    );
    _ticker?.cancel();
    _amplitudeSub?.cancel();
    // Nothing is left to tell if letting go of the hardware fails.
    _camera?.dispose().ignore();
    _recorder?.dispose().ignore();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // §14: survive a mid-record interruption without corrupting anything. A call
    // or task switch releases the camera, so stop cleanly and keep what was
    // captured rather than losing the file.
    if (state == AppLifecycleState.inactive && _recording) _stop();
  }

  Future<void> _prepare() async {
    final run = ++_prepareRun;
    // Dropped in the same frame, so nothing builds a preview of a controller
    // that is on its way out.
    final previous = _camera;
    setState(() {
      _camera = null;
      _initialising = true;
      _error = null;
    });
    await _release(previous);
    if (!mounted || run != _prepareRun) return;

    if (_medium == Medium.video) {
      await _prepareCamera(run);
    } else {
      setState(() => _initialising = false);
    }
  }

  static Future<void> _release(CameraController? controller) async {
    try {
      await controller?.dispose();
    } catch (_) {
      // Already gone, which is what was wanted.
    }
  }

  Future<void> _prepareCamera(int run) async {
    bool stale() => !mounted || run != _prepareRun;

    // Read the remembered lens before awaiting: reaching for an inherited
    // widget after an async gap is exactly how a disposed context gets used.
    final remembered = AppScope.of(context).settings.preferredLens.value;
    try {
      _cameras = await availableCameras();
      if (stale()) return;
      if (_cameras.isEmpty) {
        setState(() {
          _error = 'No camera on this device.';
          _initialising = false;
        });
        return;
      }

      // Opens with the remembered lens: a diary user should not have to flip to
      // the front camera on every capture.
      final wanted = _lens ?? remembered;
      final description = pickCamera(_cameras, preferred: wanted);
      if (description == null) {
        setState(() {
          _error = 'No usable camera on this device.';
          _initialising = false;
        });
        return;
      }
      _lens = description.lensDirection;

      final controller = CameraController(
        description,
        // 1080p. Note that ResolutionPreset.high is ~720p, not 1080p — with
        // that, the Balanced and High profiles' 1080p caps never engaged and
        // the pipeline was compressing 720p into 720p. §8 says to capture near
        // the phone's normal quality and let the profile do the shrinking, so
        // the source has to be at least as large as the largest rung.
        ResolutionPreset.veryHigh,
        enableAudio: true,
      );
      try {
        await controller.initialize();
      } catch (_) {
        await _release(controller);
        rethrow;
      }
      if (stale()) {
        await _release(controller);
        return;
      }
      setState(() {
        _camera = controller;
        _initialising = false;
      });
    } on CameraException catch (e) {
      if (stale()) return;
      setState(() {
        _error = e.code == 'CameraAccessDenied'
            ? 'Cairn needs the camera to record video entries. You can allow '
                'it in Settings.'
            : 'Camera unavailable (${e.code}).';
        _initialising = false;
      });
    } catch (e) {
      // Anything else the platform throws -- a missing plugin, a vendor
      // surprise. An unreachable camera must land the user on the retry state,
      // never on a spinner that never resolves.
      if (stale()) return;
      setState(() {
        _error = 'The camera could not be opened on this device.';
        _initialising = false;
      });
    }
  }

  /// Flips to the next lens the device actually has.
  ///
  /// Uses `setDescription` rather than rebuilding the controller: it disposes
  /// and re-initialises internally, which is fewer moving parts than managing
  /// two controllers.
  Future<void> _flipCamera() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await _flipTo();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _flipTo() async {
    final controller = _camera;
    final current = _lens;
    if (controller == null || current == null) return;

    final next = nextLens(_cameras, current: current);
    if (next == null) return;
    final description = pickCamera(_cameras, preferred: next);
    if (description == null) return;

    setState(() => _lens = description.lensDirection);
    try {
      await controller.setDescription(description);
      // Remembered only on success, so a lens that fails to open does not
      // become the setting the app keeps retrying.
      if (mounted) {
        await AppScope.of(context).settings.setPreferredLens(
              description.lensDirection,
            );
      }
    } catch (e) {
      if (!mounted) return;
      final reason = e is CameraException ? e.code : '$e';
      // Deliberately not `_error`: that replaces the viewfinder with the retry
      // panel, and the original camera is still open and working. `_error` only
      // clears on a full re-prepare, so one transient flip failure would strand
      // the screen. A snackbar says what happened and leaves capture usable.
      setState(() => _lens = current);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not switch camera ($reason).')),
      );
    }
  }

  Future<void> _switchMedium(Medium medium) async {
    if (_recording || _busy || medium == _medium) return;
    setState(() => _medium = medium);

    // Remembered, so the next capture -- and the quick-settings tile -- opens
    // where the user left off. Fire-and-forget, like every other setting write.
    AppScope.of(context).settings.setPreferredMedium(medium);

    // A video-only type cannot hold an audio entry, so move to one that can
    // rather than recording something that will fail validation.
    if (!typeAllowsMedium(_type, medium)) {
      final types = await AppScope.of(context).db.allTypes();
      final fallback = types.firstWhere(
        (t) => typeAllowsMedium(t, medium),
        orElse: () => _type,
      );
      if (mounted) setState(() => _type = fallback);
    }
    await _prepare();
  }

  Future<void> _start() async {
    if (_recording || _busy) return;
    setState(() => _busy = true);
    try {
      await _startTake();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    // The app went to the background while the recorder was still starting, so
    // the lifecycle callback saw nothing to stop. `inactive` is left out: that is
    // also the state just after the permission prompt closes.
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle == AppLifecycleState.hidden ||
        lifecycle == AppLifecycleState.paused) {
      await _stop();
    }
  }

  Future<void> _startTake() async {
    final scope = AppScope.of(context);

    // Cleared unconditionally, before the medium branch. Two paths out of
    // `_stop()` return early without clearing it -- the "too short" mis-tap and
    // a failure to finalize -- so an abandoned audio take could otherwise hand
    // its samples to the *next* recording, including a video one.
    _envelope = null;

    try {
      if (_medium == Medium.video) {
        final camera = _camera;
        if (camera == null) return;
        await camera.startVideoRecording();
      } else {
        // §10.4: the OS prompt appears here, at first record, rather than on an
        // up-front permissions screen.
        if (!await _audio.hasPermission()) {
          if (mounted) {
            setState(() =>
                _error = 'Cairn needs the microphone to record audio entries.');
          }
          return;
        }
        final profile = _profile(scope);
        final path = scope.store.newMediaPath('m4a');
        _pendingPath = path;
        // Audio bitrate is set HERE, not in post: flutter_compress exposes
        // audioBitrateKbps on iOS only, so capture time is the only place §8's
        // audio ladder can be applied on both platforms.
        await _audio.start(profile.audioConfig, path: path);
        if (!mounted) return;
        _envelope = EnvelopeRecorder();
        _amplitudeSub = _audio
            .onAmplitudeChanged(const Duration(milliseconds: 90))
            .listen((amp) {
          if (!mounted) return;
          // dBFS, roughly -60..0, mapped to 0..1 for the meter.
          final level = ((amp.current + 50) / 50).clamp(0.0, 1.0);
          // The same sample feeds the meter and the stored envelope, so what
          // the user watched while recording is what they scrub later.
          _envelope?.add(level);
          setState(() => _level = level);
        });
      }
    } catch (e) {
      if (mounted) setState(() => _error = 'Could not start recording: $e');
      return;
    }

    if (!mounted) return;
    HapticFeedback.mediumImpact();
    _stopwatch = Stopwatch()..start();
    // Cleared here rather than after a save, so a discarded take cannot leave
    // its markers on the next one.
    _markers.clear();
    setState(() => _recording = true);

    _ticker = Timer.periodic(const Duration(milliseconds: 100), (_) {
      if (!mounted || !_recording) return;
      setState(() => _elapsed = _stopwatch?.elapsed ?? Duration.zero);
      // §6: auto-stop at the limit rather than letting it run over.
      if (_elapsed.inMilliseconds >= _maxMs) _stop();
    });
  }

  /// Drops a marker at the current position. One tap, no typing -- naming one
  /// would mean a keyboard over the viewfinder mid-take, which is the opposite
  /// of what this is for.
  void _mark() {
    if (!_recording) return;
    final at = _stopwatch?.elapsed;
    if (at == null) return;

    // Capped so a stuck finger cannot write thousands of rows for one entry.
    if (_markers.length >= _maxMarkers) return;

    // Selection-level feedback: distinct from the heavier impact that starting
    // and stopping use, so the hand can tell them apart without looking.
    HapticFeedback.selectionClick();
    setState(() => _markers.add(at.inMilliseconds));
  }

  EncodingProfile _profile(AppScope scope) {
    // The type decides, unless the user set an explicit override (§8).
    final override = scope.settings.profileOverride.value;
    return EncodingProfile.of(override ?? _type.encodingProfile);
  }

  Future<void> _stop() async {
    if (!_recording || _busy) return;
    // Both flags flip before the first await. The tap, the length limit and the
    // app losing focus can all ask for this within the same moment.
    setState(() {
      _recording = false;
      _busy = true;
    });
    try {
      await _finishTake();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _finishTake() async {
    _ticker?.cancel();
    _stopwatch?.stop();
    final duration = _stopwatch?.elapsed ?? Duration.zero;
    HapticFeedback.lightImpact();
    await _amplitudeSub?.cancel();
    _amplitudeSub = null;

    String? path;
    try {
      if (_medium == Medium.video) {
        final file = await _camera?.stopVideoRecording();
        path = file?.path;
      } else {
        path = await _audio.stop() ?? _pendingPath;
      }
    } catch (e) {
      if (mounted) setState(() => _error = 'Could not finish recording: $e');
      return;
    }

    if (path == null || !mounted) return;

    // A recording too short to hold anything is a mis-tap, not an entry.
    if (duration.inMilliseconds < 400) {
      await File(path).delete().catchError((_) => File(path!));
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Too short — hold on a moment longer.')),
        );
        setState(() => _elapsed = Duration.zero);
      }
      return;
    }

    // The camera is let go for as long as the review screen is up. Left open it
    // kept the system's camera indicator lit over a screen that is not filming,
    // and competed with the encoder for the same hardware.
    final camera = _camera;
    if (camera != null) {
      setState(() {
        _camera = null;
        _initialising = true;
      });
      await _release(camera);
      if (!mounted) return;
    }

    final saved = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => ReviewScreen(
          sourcePath: path!,
          medium: _medium,
          type: _type,
          durationMs: duration.inMilliseconds,
          markerOffsetsMs: List.of(_markers),
          amplitudeEnvelope: _envelope?.build(),
        ),
      ),
    );

    if (!mounted) return;
    if (saved == true) {
      Navigator.of(context).pop();
    } else {
      setState(() {
        _elapsed = Duration.zero;
        _pendingPath = null;
        _envelope = null;
      });
      await _prepare();
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // The close button is off during a take, but the system back gesture went
      // straight past it and threw the recording away. Back now means "stop",
      // which lands on review with everything recorded so far.
      canPop: !_recording && !_busy,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _stop();
      },
      child: Scaffold(
        backgroundColor: _chrome,
        body: Stack(
          fit: StackFit.expand,
          children: [
            _buildPreview(),
            // Gradient scrims top and bottom so the chrome stays legible over any
            // frame, without a solid bar cropping the picture.
            const _Scrim(alignment: Alignment.topCenter),
            const _Scrim(alignment: Alignment.bottomCenter),
            SafeArea(
              child: Column(
                children: [
                  _buildTopBar(),
                  Expanded(child: LayoutBuilder(builder: _buildStage)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// The controls, and whatever stands in for a picture when there is none.
  ///
  /// Those get space of their own. Centred on the whole screen, the message about
  /// a refused camera was under the timer on any phone held sideways, along with
  /// the button for trying again.
  Widget _buildStage(BuildContext context, BoxConstraints space) {
    // Scrolls only when it has to, which is a small screen with large text.
    // Reversed, so the record button is what stays in view.
    final controls = SingleChildScrollView(
      reverse: true,
      child: _buildControls(),
    );
    if (space.maxWidth > space.maxHeight) {
      return Row(
        children: [
          Expanded(child: _buildStandIn()),
          SizedBox(
            width: math.min(340, space.maxWidth / 2),
            child: Center(child: controls),
          ),
        ],
      );
    }
    return Column(
      children: [
        Expanded(child: _buildStandIn()),
        ConstrainedBox(
          constraints: BoxConstraints(maxHeight: space.maxHeight * 0.7),
          child: controls,
        ),
      ],
    );
  }

  Widget _buildStandIn() {
    if (_error != null) {
      return Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(
            horizontal: Space.xxl,
            vertical: Space.sm,
          ),
          child: Column(
            children: [
              Icon(Icons.videocam_off_outlined, size: 34, color: _chromeMuted),
              const SizedBox(height: Space.lg),
              Text(
                _error!,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontFamily: CairnType.body,
                  color: _chromeText,
                  fontSize: 14.5,
                  height: 1.45,
                ),
              ),
              const SizedBox(height: Space.xl),
              OutlinedButton(
                onPressed: _prepare,
                style: OutlinedButton.styleFrom(
                  foregroundColor: _chromeText,
                  side: const BorderSide(color: Color(0xFF3A3A3C)),
                ),
                child: const Text('Try again'),
              ),
            ],
          ),
        ),
      );
    }

    if (_initialising) {
      return const Center(
        child: SizedBox(
          width: 22,
          height: 22,
          child: CircularProgressIndicator(strokeWidth: 2, color: _chromeMuted),
        ),
      );
    }

    if (_medium == Medium.audio) {
      return _AudioStage(level: _level, recording: _recording);
    }

    return const SizedBox.shrink();
  }

  Widget _buildPreview() {
    final camera = _camera;
    if (camera == null || _error != null || _medium == Medium.audio) {
      return const SizedBox.shrink();
    }
    // Cover rather than contain: a letterboxed preview inside a dark screen
    // looks like a bug, and the crop matches what a camera app would show.
    return FittedBox(
      fit: BoxFit.cover,
      clipBehavior: Clip.hardEdge,
      child: SizedBox(
        width: camera.value.previewSize?.height ?? 1080,
        height: camera.value.previewSize?.width ?? 1920,
        child: CameraPreview(camera),
      ),
    );
  }

  Widget _buildTopBar() {
    final accent = context.palette.typeColor(_type.colorKey);
    return Padding(
      padding: const EdgeInsets.fromLTRB(Space.sm, Space.xs, Space.sm, 0),
      child: Row(
        children: [
          IconButton(
            icon: Icon(
              Icons.close,
              color: _recording ? _chromeMuted : _chromeText,
            ),
            tooltip: 'Cancel',
            onPressed:
                _recording || _busy ? null : () => Navigator.of(context).pop(),
          ),
          // Type is the one thing worth changing mid-flow, so it sits front and
          // centre as a tappable pill rather than buried in a menu.
          Expanded(
            child: Center(
              child: _TypePill(
                label: _type.name,
                accent: accent,
                enabled: !_recording && !_busy,
                onTap: () async {
                  final picked = await showTypePicker(
                    context,
                    current: _type,
                    forMedium: _medium,
                  );
                  if (picked != null && mounted) {
                    setState(() => _type = picked);
                  }
                },
              ),
            ),
          ),
          // Occupies the close button's mirror position, so the type pill stays
          // centred whether or not the device can flip.
          SizedBox(
            width: 48,
            child: _medium == Medium.video && canFlipCamera(_cameras)
                ? IconButton(
                    icon: Icon(
                      Icons.cameraswitch_outlined,
                      color: _recording ? _chromeMuted : _chromeText,
                    ),
                    tooltip: 'Switch to '
                        '${(nextLens(_cameras, current: _lens ?? CameraLensDirection.back) ?? CameraLensDirection.front).label}',
                    // Disabled mid-take, like every other control here (close,
                    // type pill, medium toggle).
                    //
                    // Not for fear of losing the recording: camera 0.12's
                    // `startVideoRecording` defaults `enablePersistentRecording`
                    // to true, and a persistent recording explicitly ignores
                    // `setDescription` calls made while it runs. The reason is
                    // simpler — a take that changes lens halfway is a feature
                    // nobody asked for, and the mid-record path is untested.
                    onPressed: _recording || _busy ? null : _flipCamera,
                  )
                : null,
          ),
        ],
      ),
    );
  }

  Widget _buildControls() {
    final remaining = _maxMs - _elapsed.inMilliseconds;
    final canRecord = _error == null && !_initialising && !_busy;

    return Padding(
      padding:
          const EdgeInsets.fromLTRB(Space.gutter, 0, Space.gutter, Space.xl),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Medium toggle, hidden while recording — switching mid-take is not a
          // thing, and removing it keeps the running screen quiet.
          _FadeSlot(
            visible: !_recording,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: _MediumToggle(
                medium: _medium,
                onChanged: _switchMedium,
              ),
            ),
          ),
          const SizedBox(height: Space.lg),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: _TimeReadout(
              elapsedMs: _elapsed.inMilliseconds,
              maxMs: _maxMs,
              progress: _progress,
              recording: _recording,
              nearLimit: _nearLimit,
              remainingMs: remaining,
            ),
          ),
          const SizedBox(height: Space.lg),
          // The mark button sits beside the record button rather than above it,
          // so the thumb reaches both without moving -- markers are dropped
          // one-handed, mid-take, while watching the subject and not the phone.
          Row(
            children: [
              Expanded(
                child: Align(
                  alignment: Alignment.centerRight,
                  child: _FadeSlot(
                    visible: _recording,
                    child: _MarkButton(
                      count: _markers.length,
                      enabled: _markers.length < _maxMarkers,
                      onTap: _mark,
                    ),
                  ),
                ),
              ),
              RecordButton(
                recording: _recording,
                enabled: canRecord,
                onTap: _recording ? _stop : _start,
              ),
              // Balances the row so the record button stays centred whether or
              // not the mark button is showing.
              const Expanded(child: SizedBox.shrink()),
            ],
          ),
        ],
      ),
    );
  }
}

/// Fades a control in and out without shifting layout, so the record button
/// never moves as the toggle disappears. Named to avoid shadowing Flutter's
/// AnimatedSwitcher, which does something different.
class _FadeSlot extends StatelessWidget {
  const _FadeSlot({required this.visible, required this.child});

  final bool visible;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return AnimatedOpacity(
      opacity: visible ? 1 : 0,
      duration: Motion.fast,
      child: IgnorePointer(ignoring: !visible, child: child),
    );
  }
}

class _Scrim extends StatelessWidget {
  const _Scrim({required this.alignment});

  final Alignment alignment;

  @override
  Widget build(BuildContext context) {
    final top = alignment == Alignment.topCenter;
    return Align(
      alignment: alignment,
      child: IgnorePointer(
        child: Container(
          height: top ? 140 : 260,
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: top ? Alignment.topCenter : Alignment.bottomCenter,
              end: top ? Alignment.bottomCenter : Alignment.topCenter,
              colors: [
                Colors.black.withValues(alpha: top ? 0.55 : 0.75),
                Colors.black.withValues(alpha: 0),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _TypePill extends StatelessWidget {
  const _TypePill({
    required this.label,
    required this.accent,
    required this.enabled,
    required this.onTap,
  });

  final String label;
  final Color accent;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Opacity(
      opacity: enabled ? 1 : 0.7,
      child: Material(
        color: _overPictureBacking,
        borderRadius: BorderRadius.circular(Radii.pill),
        child: InkWell(
          borderRadius: BorderRadius.circular(Radii.pill),
          onTap: enabled ? onTap : null,
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: Space.md + 2,
              vertical: Space.md,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 7,
                  height: 7,
                  decoration:
                      BoxDecoration(color: accent, shape: BoxShape.circle),
                ),
                const SizedBox(width: Space.sm),
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontFamily: CairnType.body,
                      color: _chromeText,
                      fontSize: 13.5,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
                const SizedBox(width: Space.xs),
                const Icon(Icons.expand_more, size: 16, color: _chromeMuted),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The in-recording marker button.
///
/// Styled as viewfinder chrome (translucent white over the scrim) rather than
/// as an accented action, because it competes with the record button for
/// attention and must lose that competition.
class _MarkButton extends StatelessWidget {
  const _MarkButton({
    required this.count,
    required this.enabled,
    required this.onTap,
  });

  final int count;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      enabled: enabled,
      // S14 asks for labels on the recording controls. The count is spoken too,
      // because it is the only confirmation a screen-reader user gets that the
      // tap landed.
      label: count == 0 ? 'Add marker' : 'Add marker, $count so far',
      // Excluded like _SpeedButton's: the count is already in the label above,
      // and without this the inner Text contributes a second node so the number
      // is read out twice.
      excludeSemantics: true,
      child: GestureDetector(
        onTap: enabled ? onTap : null,
        behavior: HitTestBehavior.opaque,
        child: Padding(
          // Padding rather than a larger box: keeps the visible pill small
          // while giving the thumb a target it can hit without aiming.
          padding: const EdgeInsets.all(Space.sm),
          child: AnimatedContainer(
            duration: Motion.fast,
            padding: const EdgeInsets.symmetric(
              horizontal: Space.md,
              vertical: Space.sm,
            ),
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: enabled ? 0.14 : 0.06),
              borderRadius: BorderRadius.circular(Radii.pill),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.bookmark_add_outlined,
                  size: 17,
                  color: enabled ? _chromeText : _chromeMuted,
                ),
                // The count appears only once there is one, so the button stays
                // quiet on a take with no markers.
                if (count > 0) ...[
                  const SizedBox(width: Space.xs + 2),
                  Text(
                    '$count',
                    style: TextStyle(
                      color: enabled ? _chromeText : _chromeMuted,
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _MediumToggle extends StatelessWidget {
  const _MediumToggle({required this.medium, required this.onChanged});

  final Medium medium;
  final ValueChanged<Medium> onChanged;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: _overPictureBacking,
        borderRadius: BorderRadius.circular(Radii.pill),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final option in Medium.values)
            _ToggleSegment(
              label: option == Medium.audio ? 'Audio' : 'Video',
              icon: iconForMedium(option),
              selected: option == medium,
              onTap: () => onChanged(option),
            ),
        ],
      ),
    );
  }
}

class _ToggleSegment extends StatelessWidget {
  const _ToggleSegment({
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      selected: selected,
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: Motion.fast,
          padding: const EdgeInsets.symmetric(
            horizontal: Space.md + 2,
            vertical: Space.md,
          ),
          decoration: BoxDecoration(
            color: selected ? _chromeText : Colors.transparent,
            borderRadius: BorderRadius.circular(Radii.pill),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 15, color: selected ? _chrome : _overPicture),
              const SizedBox(width: Space.xs + 2),
              Text(
                label,
                style: TextStyle(
                  fontFamily: CairnType.body,
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                  color: selected ? _chrome : _overPicture,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Elapsed time, the limit, and a hairline that fills toward it.
class _TimeReadout extends StatelessWidget {
  const _TimeReadout({
    required this.elapsedMs,
    required this.maxMs,
    required this.progress,
    required this.recording,
    required this.nearLimit,
    required this.remainingMs,
  });

  final int elapsedMs;
  final int maxMs;
  final double progress;
  final bool recording;
  final bool nearLimit;
  final int remainingMs;

  @override
  Widget build(BuildContext context) {
    final warn = recording && nearLimit;
    final record = context.palette.record;

    return Column(
      children: [
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Outside the row below: that one lines up by baseline, and a plain box
            // has none, so the dot hung level with the top of the digits.
            if (recording) ...[
              Container(
                width: 7,
                height: 7,
                decoration:
                    BoxDecoration(color: record, shape: BoxShape.circle),
              ),
              const SizedBox(width: Space.sm),
            ],
            Row(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                Text(
                  formatClock(elapsedMs),
                  style: TextStyle(
                    fontFamily: CairnType.body,
                    fontSize: 32,
                    height: 1.1,
                    fontWeight: FontWeight.w500,
                    letterSpacing: 0.5,
                    color: warn ? record : _chromeText,
                    // Tabular, so the readout does not jitter as digits change.
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                Text(
                  ' / ${formatClock(maxMs)}',
                  style: const TextStyle(
                    fontFamily: CairnType.body,
                    fontSize: 14,
                    fontWeight: FontWeight.w400,
                    color: _overPicture,
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: Space.md),
        // The limit made visible, so auto-stop is never a surprise (§6).
        ClipRRect(
          borderRadius: BorderRadius.circular(Radii.pill),
          child: SizedBox(
            width: 190,
            height: 3,
            child: LinearProgressIndicator(
              value: progress,
              backgroundColor: Colors.white.withValues(alpha: 0.18),
              valueColor: AlwaysStoppedAnimation(warn ? record : _chromeText),
            ),
          ),
        ),
        // §6 asks for a warning near the limit, not just a silent cut.
        //
        // Always laid out and merely faded, so the record button never shifts
        // when it appears — but *not* inside a fixed-height box, which would
        // clip the warning at a large text scale and hide it from exactly the
        // users who most need it.
        Padding(
          padding: const EdgeInsets.only(top: Space.sm),
          child: AnimatedOpacity(
            opacity: warn ? 1 : 0,
            duration: Motion.fast,
            child: Text(
              // Always the real string: it is invisible at zero opacity, and a
              // single line is the same height whatever it says, so the button
              // below never moves.
              'Stopping in ${(remainingMs / 1000).clamp(0, 9999).ceil()}s',
              style: TextStyle(
                fontFamily: CairnType.body,
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: record,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Audio has no picture, so it gets a level meter — enough to confirm the mic is
/// actually hearing something, which is the one thing that fails silently.
class _AudioStage extends StatelessWidget {
  const _AudioStage({required this.level, required this.recording});

  final double level;
  final bool recording;

  /// A fixed envelope, scaled by the live level, so the meter reads as one
  /// waveform rather than 15 unrelated bars.
  static const _envelope = [
    0.22,
    0.34,
    0.46,
    0.58,
    0.72,
    0.86,
    0.95,
    1.0,
    0.95,
    0.86,
    0.72,
    0.58,
    0.46,
    0.34,
    0.22,
  ];

  @override
  Widget build(BuildContext context) {
    final accent = context.palette.accent;
    return Center(
      // Shrinks rather than runs into the controls when there is little height.
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              height: 120,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  for (final weight in _envelope)
                    AnimatedContainer(
                      duration: const Duration(milliseconds: 110),
                      curve: Curves.easeOut,
                      width: 5,
                      height: recording ? 6 + 108 * level * weight : 6,
                      margin: const EdgeInsets.symmetric(horizontal: 3),
                      decoration: BoxDecoration(
                        color: recording
                            ? accent
                            : _chromeMuted.withValues(alpha: 0.5),
                        borderRadius: BorderRadius.circular(3),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: Space.xxl),
            Text(
              recording ? 'Listening' : 'Ready when you are',
              style: const TextStyle(
                fontFamily: CairnType.body,
                fontSize: 14,
                color: _chromeMuted,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
