import 'dart:async';
import 'dart:collection';
import 'dart:math';
import 'dart:ui';

import 'package:flutter/material.dart' hide Route;
import 'package:flutter/scheduler.dart';
// Flame re-exports its own frame-scoped `Timer` from the components barrel;
// hide it so `Timer` unambiguously means the `dart:async` one used to drive
// the fixed-timestep loop below.
import 'package:flame/components.dart' hide Timer;
import 'package:flame/events.dart';
import 'package:flame/extensions.dart';
import 'package:flame/game.dart';

import './binding.dart';
import './frame_rate_mode.dart';
import './fps_meter.dart';
import './pause_reason.dart';
import './scene.dart';
import '../math/math.dart';
import '../utils/device.dart';
import '../utils/services.dart';
import '../utils/services/message_service.dart';

/// The root [FlameGame] for a Sizzle title.
///
/// `SizzleGame` adds three things on top of `FlameGame`:
///
/// 1. **A target/max sizing model with letterboxing.** Pass [targetSize]
///    (the always-visible game area) and optionally [maxSize] (the largest
///    drawable area). Sizzle picks a uniform scale that keeps the target
///    area fully on-screen, fills outwards up to the max, and draws a
///    letterbox in [letterBoxColor] for anything beyond. Set
///    [scaleToWholePixels] for crisp pixel-art rendering, or [scale] to
///    clamp the auto-fit factor.
/// 2. **Scene routing.** Provide either a single [scene] or a map of named
///    [scenes]; the first entry is the initial route. Each value is a
///    *constructor reference* (`MyScene.new` or a closure) that the
///    underlying [RouterComponent] invokes lazily on first visit. Switch
///    scenes with [changeScene] from anywhere with a game reference, or
///    `Scene.changeScene` from inside a scene.
/// 3. **Coordinate-transformed input** so taps, drags and hover hit the
///    same components they appear over once the letterbox translation has
///    been applied (see [componentsAtPoint]).
/// 4. **A simulation clock decoupled from the paint clock.** [fixedUpdate]
///    runs at [fixedUpdateFps] (60 by default) no matter how often the game
///    paints, and [frameRateMode] can halve the paint rate to save GPU or
///    display power without slowing gameplay down. See [setFrameRateMode].
///
/// Read-only views of the resulting layout are exposed via [viewWindow]
/// (the visible area inside the letterbox), [gameWindow] (the full max
/// area, which may extend past the screen), [safeWindow] (the slice that
/// is always visible regardless of aspect ratio), [gameWindowOffset] (the
/// max area's offset from the canvas), and [snapScale] (the current
/// pixel-to-screen ratio used by `Snap` components).
///
/// A typical entry point:
///
/// ```dart
/// void main() {
///   final game = SizzleGame(
///     scenes: {
///       'menu': MenuScene.new,
///       'game': GameScene.new,
///     },
///     targetSize: Vector2(240, 180),
///     maxSize: Vector2(360, 180),
///   );
///   runApp(GameWidget(game: game));
/// }
/// ```
class SizzleGame extends FlameGame
    with SingleGameInstance, TapCallbacks, KeyboardEvents {
  /// Router component that owns the navigation stack of scenes. Exposed
  /// publicly via [router].
  late RouterComponent _router;

  final Vector2 _targetSize = Vector2(320, 240);

  /// The always-visible game area, in unscaled game pixels. Common sizes
  /// are 320x240, 160x120 etc. Set via the `targetSize` constructor
  /// parameter; once the game is constructed this getter is read-only.
  Vector2 get targetGameSize => _targetSize;

  final Vector2 _maxSize = Vector2(320, 240);

  /// The maximum drawable area, in unscaled game pixels.
  ///
  /// May be larger than [targetGameSize] to extend the visible area beyond
  /// the guaranteed-on-screen target. Anything outside [targetGameSize] is
  /// not guaranteed to be displayed on every aspect ratio, so keep
  /// gameplay-critical content inside the target area.
  Vector2 get maxGameSize => _maxSize;

  /// The size of one game pixel in screen pixels after the view window has
  /// been scaled. Updated automatically by [onGameResize]; bitmap sprites
  /// and `Snap` components read this to render at the right scale and snap
  /// to whole pixels.
  final Vector2 snapScale = Vector2.all(1.0);

  /// When `true`, [snapScale] is rounded down to an integer so each game
  /// pixel covers a whole number of screen pixels. Recommended for
  /// pixel-art games.
  bool scaleToWholePixels = false;

  /// Optional clamp on the auto-fit scale factor. When non-zero the scale
  /// chosen by [onGameResize] is restricted to this `[min, max]` range.
  Range scale = Range.zero;

  /// The visible game area inside the letterbox, in screen pixels.
  /// Updated by [onGameResize].
  final MutableRectangle<double> viewWindow =
      MutableRectangle(0.0, 0.0, 320.0, 240.0);

  /// The full max-size game area in screen pixels. May extend past the
  /// visible canvas - see [viewWindow] for what the user actually sees.
  final MutableRectangle<double> gameWindow =
      MutableRectangle(0.0, 0.0, 320.0, 240.0);

  /// The slice of [gameWindow] that is guaranteed to be visible at every
  /// aspect ratio. May be smaller than [viewWindow]. UI and critical game
  /// elements should stay inside this rectangle.
  final MutableRectangle<double> safeWindow =
      MutableRectangle(0.0, 0.0, 320.0, 240.0);

  /// Offset of [gameWindow] from the top-left of the canvas, in screen
  /// pixels. Negative when the max area extends past the canvas edges.
  final Vector2 gameWindowOffset = Vector2.zero();

  /// Paint used to draw the letterbox bars. Only the colour is consulted.
  final Paint _letterBoxPaint = Paint();

  /// Optional cleanup callback. Invoked from [onDispose] before the
  /// superclass tears down, giving the game a chance to release resources
  /// (file handles, audio sinks, services) it owns.
  Function? onCleanup;

  /// Tracks whether [onDispose] has already run, since some platforms can
  /// fire multiple lifecycle events that each route through it.
  bool _isDisposed = false;

  /// The mode asked for by the constructor or [setFrameRateMode], before any
  /// hardware fallback is applied. See [effectiveFrameRateMode].
  FrameRateMode _requestedMode;

  /// The mode actually in force. Never [FrameRateMode.hardwareHalfRate]
  /// unless the platform was measured to honour the request.
  FrameRateMode _effectiveMode = FrameRateMode.native;

  /// Whether an unhonoured [FrameRateMode.hardwareHalfRate] request should
  /// degrade to [FrameRateMode.softwareHalfRate] rather than
  /// [FrameRateMode.native].
  bool _fallbackToSoftware;

  final int _fixedUpdateFps;

  /// Drives [fixedUpdate] in [FrameRateMode.hardwareHalfRate], where the
  /// display refreshes less often than the simulation steps. A one-shot timer
  /// that reschedules itself so each delay can absorb the previous tick's
  /// own work time.
  Timer? _physicsTimer;

  /// The pending display-refresh callback that drives both clocks in
  /// [FrameRateMode.softwareHalfRate], or `null` while that loop is stopped.
  int? _refreshCallbackId;

  /// When the previous display refresh was, or `null` on the first one after
  /// the loop started.
  Duration? _lastRefresh;

  /// Time since the last software-cadenced paint, so [update] (and anything
  /// driven from it, like tweens) receives a truthful `dt`.
  double _sincePaint = 0.0;

  /// Unspent simulation time, in seconds. Grows by the real elapsed time and
  /// is drained in whole [_fixedDt] steps.
  double _accumulator = 0.0;

  /// Measures the wall time between physics ticks, so a starved or early
  /// timer still advances the simulation by the right amount.
  final Stopwatch _physicsClock = Stopwatch();

  /// Counts fixed steps towards the next software-cadenced paint.
  int _stepsSincePaint = 0;

  /// How far from a whole number of steps the accumulated time may be, as a
  /// fraction of a step, and still count as whole. Refresh timestamps vary by
  /// a little, and without this a variation of a few microseconds decides
  /// whether a refresh runs no step or two. Kept well under the distance of a
  /// 72 or 75Hz display from 60Hz, which must not be mistaken for one.
  static const double _refreshTolerance = 0.1;

  /// Everything that currently wants the game stopped, ignoring the frame
  /// rate mode's own use of the paused ticker.
  ///
  /// Empty means the title wants the game running. The engine resumes when
  /// the last reason clears, not the first, which is what keeps
  /// backgrounding, ambient mode and a pause menu from undoing each other.
  final Set<PauseReason> _pauseReasons = <PauseReason>{};

  /// Whether a refresh-rate request is currently outstanding with the
  /// platform. Owned by [_reconcile], which applies and releases it in step
  /// with the running state so it survives Surface recreation.
  bool _hardwareHintApplied = false;

  /// Whether a hardware rate request has been applied but not yet confirmed,
  /// because the game was not producing frames to measure at the time.
  /// [_reconcile] picks this up once the game runs again.
  bool _hardwareVerificationPending = false;

  bool _isPowerSaveMode = false;

  final FpsMeter _renderFpsMeter = FpsMeter();
  final RateCounter _fixedUpdateCounter = RateCounter();
  bool _measureFps;

  /// How often [_isHardwareRateHonoured] samples the render meter, and how
  /// many samples it takes before giving up. The product is the hard cap on
  /// how long a hardware-rate probe can run (~3s), chosen to outlast the
  /// Surface-reconfiguration stall that delays the first frame timings after
  /// the panel-rate hint is applied - on a Pixel Watch 3 that stall runs to
  /// ~1s before the first frame lands, and a clean averaging window is
  /// measured on top of it.
  ///
  /// Overridable so tests, which present no real frames, can shrink the probe
  /// to keep the suite fast without changing the behaviour under test.
  @visibleForTesting
  static Duration honourSampleStep = const Duration(milliseconds: 100);

  /// @nodoc
  @visibleForTesting
  static int honourMaxSamples = 30;

  /// Most fixed steps run for a single frame. Once the backlog needs more
  /// than this the game is already too slow to catch up, and trying would
  /// only make the next frame slower still - so the backlog is dropped.
  static const int _maxSubSteps = 5;

  /// The exact timestep handed to every [fixedUpdate] call.
  double get _fixedDt => 1.0 / _fixedUpdateFps;

  /// Whether the current mode drives the simulation itself rather than
  /// letting the engine ticker drive it from [update].
  bool get _ownsLoop => _effectiveMode != FrameRateMode.native;

  /// Whether the physics timer should be running.
  bool get _timerAllowed =>
      _pauseReasons.isEmpty && _effectiveMode == FrameRateMode.hardwareHalfRate;

  /// Whether the ticker being stopped is *only* the frame rate mode's doing.
  ///
  /// The refresh loop may step the engine in that case and only in that
  /// case: if anything in [_pauseReasons] also wants the game stopped, a
  /// step would resume simulation and painting behind the title's back.
  bool get _stepAllowed =>
      _pauseReasons.isEmpty && _effectiveMode == FrameRateMode.softwareHalfRate;

  /// Everything currently keeping the game paused.
  ///
  /// Empty while the game is running normally. Note that this stays empty in
  /// [FrameRateMode.softwareHalfRate] even though `paused` reads `true`
  /// there - the ticker is stopped to control the paint rate, not because
  /// anything wants the game to stop.
  Set<PauseReason> get pauseReasons => UnmodifiableSetView(_pauseReasons);

  /// Whether the device is in battery saver mode.
  ///
  /// Sizzle does not act on this by itself - what to trade away for
  /// endurance is the game's call. Listen for
  /// [SizzleMessage.powerSaveChanged] and switch [setFrameRateMode] if that
  /// is the trade you want. Always `false` where the platform cannot report
  /// it.
  bool get isPowerSaveMode => _isPowerSaveMode;

  /// Creates a new Sizzle game.
  ///
  /// Exactly one of [scene] (a single scene) or [scenes] (a named map)
  /// must be supplied. For [scenes], the first entry becomes the initial
  /// route. Each value is a constructor reference - typically `MyScene.new`,
  /// or `() => MyScene(arg)` if the scene needs constructor arguments.
  ///
  /// [targetSize] is the always-visible game area; [maxSize] (defaults to
  /// [targetSize]) lets you draw beyond it without the extra area becoming
  /// the new minimum visible area. [letterBoxColor] is painted around
  /// [maxSize] when the canvas is larger than the max area.
  /// [scaleToWholePixels] forces integer pixel scaling for crisp pixel-art.
  /// [scale] clamps the auto-fit scale factor.
  ///
  /// [frameRateMode] selects how often the game paints and
  /// [frameRateFallbackToSoftware] what happens when a hardware request is
  /// not honoured - both are applied on mount and can be changed later with
  /// [setFrameRateMode]. [fixedUpdateFps] is the simulation rate driving
  /// [fixedUpdate], independent of the paint rate. [measureFps] turns on the
  /// [measuredRenderFps] / [measuredFixedUpdateFps] meters; leave it off in
  /// production, where it costs nothing at all.
  SizzleGame({
    Map<String, Component Function()>? scenes,
    Component Function()? scene,
    Vector2? targetSize,
    Vector2? maxSize,
    Color letterBoxColor = const Color(0xff000000),
    this.scaleToWholePixels = false,
    Range? scale,
    FrameRateMode frameRateMode = FrameRateMode.native,
    bool frameRateFallbackToSoftware = true,
    int fixedUpdateFps = 60,
    bool measureFps = false,
  })  : _requestedMode = frameRateMode,
        _fallbackToSoftware = frameRateFallbackToSoftware,
        _fixedUpdateFps = fixedUpdateFps,
        _measureFps = measureFps,
        super() {
    assert(
      scene != null || scenes != null,
      'A scene or scenes must be provided',
    );
    assert(
      !(scene != null && scenes != null),
      'Provide either a scene or list of scenes, not both',
    );
    assert(
      fixedUpdateFps > 0,
      'fixedUpdateFps must be greater than zero',
    );

    if (targetSize != null) {
      _targetSize.setFrom(targetSize);
    }
    _maxSize.setFrom(maxSize ?? _targetSize);

    if (scale != null) {
      this.scale = scale;
    }

    _letterBoxPaint.color = letterBoxColor;

    final Map<String, Route> routes = {};
    if (scenes != null) {
      scenes.forEach((key, value) {
        routes[key] = Route(value);
      });
    } else if (scene != null) {
      routes['default'] = Route(scene);
    }
    add(
      _router =
          RouterComponent(initialRoute: routes.keys.first, routes: routes),
    );

    // Route lifecycle events through onDispose so platform-specific exit
    // paths (close button, OS shutdown) all converge on the same cleanup.
    // Held so [onDispose] can release it. Without that, every game ever
    // constructed stays registered with the binding and keeps receiving
    // callbacks - which matters in tests, where many games are built and
    // torn down in one process.
    _lifecycleListener = AppLifecycleListener(
      onDetach: () {
        onDispose();
      },
      onExitRequested: () async {
        onDispose();
        return AppExitResponse.exit;
      },
    );
  }

  /// Routes platform exit paths through [onDispose]. See the constructor.
  late final AppLifecycleListener _lifecycleListener;

  /// Recomputes [snapScale], [viewWindow], [gameWindow], [safeWindow] and
  /// [gameWindowOffset] for the new canvas size, then forwards to
  /// [FlameGame.onGameResize]. Honours [scale] and [scaleToWholePixels].
  @override
  void onGameResize(Vector2 canvasSize) {
    if (_targetSize.x != 0) {
      double s =
          min(canvasSize.x / _targetSize.x, canvasSize.y / _targetSize.y);
      if (scale.isNotZero) {
        s = scale.clamp(s);
      }
      if (scaleToWholePixels) s = max(s.floorToDouble(), 1.0);
      double xMax = _maxSize.x * s;
      double yMax = _maxSize.y * s;
      double xMin = _targetSize.x * s;
      double yMin = _targetSize.y * s;
      double w = min(canvasSize.x, xMax);
      double h = min(canvasSize.y, yMax);
      snapScale.setValues(s, s);
      viewWindow.setValues(
        (canvasSize.x - w) * 0.5,
        (canvasSize.y - h) * 0.5,
        w,
        h,
      );
      safeWindow.setValues(
        (xMax - xMin) * 0.5,
        (yMax - yMin) * 0.5,
        xMin,
        yMin,
      );
      gameWindow.setValues(
        (xMax - w) * 0.5,
        (yMax - h) * 0.5,
        xMax,
        yMax,
      );
      gameWindowOffset.setValues(
        (xMax - canvasSize.x) * 0.5,
        (yMax - canvasSize.y) * 0.5,
      );
    }
    super.onGameResize(canvasSize);
  }

  /// Advances the simulation, ticks Flame's component tree, then drives any
  /// global per-frame services (currently the tween service).
  ///
  /// This runs once per painted frame, so anything driven from here follows
  /// the paint rate. In [FrameRateMode.native] the fixed-timestep simulation
  /// is pumped from here too; in the half-rate modes Sizzle's own loop owns
  /// it instead, so it is deliberately not pumped twice.
  @override
  void update(double dt) {
    if (!_ownsLoop) {
      _advancePhysics(dt);
    }
    super.update(dt);
    Services.tween.update(dt);
  }

  /// Fixed-timestep update, called at [fixedUpdateFps] (60 by default)
  /// independently of how often the game paints.
  ///
  /// [fixedDt] is always exactly `1 / fixedUpdateFps`, so simulation stepped
  /// here is deterministic and frame-rate independent. Depending on how long
  /// the last frame took, this may be called zero, one, or several times per
  /// rendered frame.
  ///
  /// The default implementation does nothing. Override it for game-wide
  /// simulation; the active scene's [Scene.fixedUpdate] is called
  /// immediately afterwards for per-screen physics, mirroring the way
  /// [update] flows from the game into the scene.
  void fixedUpdate(double fixedDt) {}

  /// Drains [_accumulator] into whole fixed steps, driving [fixedUpdate] on
  /// the game and then on the current scene.
  ///
  /// [elapsed] is real time in seconds since the previous call, from
  /// whichever clock owns the loop in the current mode.
  ///
  /// [snap] rounds the backlog to whole steps when it is within
  /// [_refreshTolerance] of them, for a caller paced by the display.
  ///
  /// Returns how many steps ran.
  int _advancePhysics(double elapsed, {bool snap = false}) {
    final fixedDt = _fixedDt;
    _accumulator += elapsed;
    if (snap) {
      final whole = (_accumulator / fixedDt).roundToDouble();
      if (whole >= 1 &&
          (_accumulator - whole * fixedDt).abs() <
              _refreshTolerance * fixedDt) {
        // The nanosecond keeps rounding in the subtractions below from
        // leaving the last step fractionally short.
        _accumulator = whole * fixedDt + 1e-9;
      }
    }
    var steps = 0;
    while (_accumulator >= fixedDt && steps < _maxSubSteps) {
      fixedUpdate(fixedDt);
      final scene = currentScene;
      if (scene != null && !scene.paused) {
        scene.fixedUpdate(fixedDt);
      }
      _fixedUpdateCounter.increment();
      _accumulator -= fixedDt;
      steps++;
    }
    // Hitting the clamp means the simulation is falling behind wall time.
    // Drop the backlog rather than compounding it into the next frame.
    if (steps == _maxSubSteps) {
      _accumulator = 0.0;
    }
    return steps;
  }

  /// The frame-rate mode that was asked for, before any fallback.
  ///
  /// Compare with [effectiveFrameRateMode] to find out whether a hardware
  /// request actually took.
  FrameRateMode get frameRateMode => _requestedMode;

  /// The frame-rate mode currently in force.
  ///
  /// Differs from [frameRateMode] when [FrameRateMode.hardwareHalfRate] was
  /// requested but the platform could not, or would not, honour it.
  FrameRateMode get effectiveFrameRateMode => _effectiveMode;

  /// The rate at which [fixedUpdate] is driven, in calls per second. Fixed
  /// for the lifetime of the game; set it via the constructor.
  int get fixedUpdateFps => _fixedUpdateFps;

  /// Whether the frame-rate meters are running.
  ///
  /// While off, no timings callback is registered with the scheduler at all,
  /// so metering costs nothing. Turn it on from a debug overlay to read
  /// [measuredRenderFps] and [measuredFixedUpdateFps].
  bool get measureFps => _measureFps;

  set measureFps(bool value) {
    if (_measureFps == value) return;
    _measureFps = value;
    if (value) {
      _renderFpsMeter.start();
    } else {
      _renderFpsMeter.stop();
    }
    _fixedUpdateCounter.reset();
  }

  /// The rate at which frames are actually being presented, averaged over
  /// the last few frames.
  ///
  /// This is measured from the scheduler's frame timings rather than counted
  /// in [update], making it the ground truth for whether frame-rate limiting
  /// took effect. Returns `0` unless [measureFps] is on (or a hardware
  /// verification is in flight).
  double get measuredRenderFps =>
      _renderFpsMeter.isRunning ? _renderFpsMeter.fps : 0.0;

  /// The rate at which [fixedUpdate] is actually being called, averaged over
  /// roughly the last second.
  ///
  /// Should sit at [fixedUpdateFps]; a persistent sag means heavy frames are
  /// starving the physics timer. Returns `0` unless [measureFps] is on.
  double get measuredFixedUpdateFps =>
      _measureFps ? _fixedUpdateCounter.rate : 0.0;

  /// Feeds one presented-frame interval into the render meter, standing in for
  /// the real `FrameTiming` callbacks that never fire under `flutter test`.
  /// Lets a test drive the hardware-honour probe as if the panel were
  /// presenting at a chosen cadence.
  @visibleForTesting
  void debugAddRenderFrameInterval(int micros) =>
      _renderFpsMeter.addInterval(micros);

  /// Switches to [mode], returning the mode that ended up in force.
  ///
  /// Asynchronous because [FrameRateMode.hardwareHalfRate] cannot be trusted
  /// on its word: the request is made, the real frame cadence is then
  /// measured (for up to a few seconds, since applying the hint can stall
  /// presentation briefly), and the mode is only kept if the display
  /// genuinely slowed down. If it did not - or if no
  /// `Device.hwFrameRateProvider` is registered, which is the case for a
  /// stock Sizzle build - the result degrades to
  /// [FrameRateMode.softwareHalfRate] when [fallbackToSoftware] is `true`,
  /// or to [FrameRateMode.native] with a logged warning when it is `false`.
  ///
  /// The other two modes resolve synchronously; the returned future is
  /// already complete by the time it is handed back.
  Future<FrameRateMode> setFrameRateMode(
    FrameRateMode mode, {
    bool fallbackToSoftware = true,
  }) async {
    _requestedMode = mode;
    _fallbackToSoftware = fallbackToSoftware;

    // Snapshot up front so the whole call announces at most one change, even
    // though the hardware path engages a mode provisionally in order to
    // measure it and may then roll back.
    final previous = _effectiveMode;

    final resolved = _resolveModeSync(mode, fallbackToSoftware);
    if (resolved != null) {
      _applyMode(resolved, announce: false);
    } else {
      final verified = await _resolveHardwareMode(fallbackToSoftware);
      // A second call may have overtaken us while the cadence was being
      // sampled; in that case the newer request wins and has already
      // announced whatever it settled on.
      if (_requestedMode != mode) {
        return _effectiveMode;
      }
      _applyMode(verified, announce: false);
    }

    _announceModeChange(previous);
    return _effectiveMode;
  }

  /// Broadcasts [SizzleMessage.frameRateModeChanged] if the effective mode
  /// ended up somewhere other than [previous].
  void _announceModeChange(FrameRateMode previous) {
    if (_effectiveMode == previous) return;
    Services.messages.send(
      SizzleMessage.frameRateModeChanged,
      _effectiveMode,
    );
  }

  /// Resolves [mode] without touching the platform, or returns `null` when
  /// the answer depends on measuring a hardware request.
  FrameRateMode? _resolveModeSync(FrameRateMode mode, bool fallback) {
    if (mode != FrameRateMode.hardwareHalfRate) {
      return mode;
    }
    if (!Device.isHWFrameRateSupported) {
      return _hardwareFallback(
        fallback,
        'no hardware frame rate provider is available on this platform',
      );
    }
    return null;
  }

  /// Requests the reduced panel rate and confirms it by measurement.
  Future<FrameRateMode> _resolveHardwareMode(bool fallback) async {
    final provider = Device.hwFrameRateProvider!;
    final target = _fixedUpdateFps / 2;

    final accepted = await provider.setHardwareFrameRate(target);
    if (!accepted) {
      return _hardwareFallback(
        fallback,
        'the platform rejected a ${target}fps request',
      );
    }

    // Record the application before reconciling, so [_reconcile] knows a hint
    // is outstanding and can release it again if we are not actually running.
    _hardwareHintApplied = true;

    // Engage the mode before measuring. The meter has to sample the cadence
    // of the mode under test, not the one being replaced: going
    // softwareHalfRate -> hardwareHalfRate the old cadence is already ~30fps,
    // which would "verify" a panel change that never happened.
    _applyMode(FrameRateMode.hardwareHalfRate, announce: false);

    // Frames are the evidence, so there is nothing to measure while the game
    // is paused - it would read 0fps and degrade a mode that may be fine.
    // Leave the hint applied and let [_reconcile] verify once we run again.
    if (_pauseReasons.isNotEmpty) {
      _hardwareVerificationPending = true;
      return FrameRateMode.hardwareHalfRate;
    }

    if (!await _isHardwareRateHonoured(target)) {
      return _hardwareFallback(
        fallback,
        'the display kept presenting faster than the requested ${target}fps',
      );
    }
    return FrameRateMode.hardwareHalfRate;
  }

  /// Runs the verification that [_resolveHardwareMode] deferred because the
  /// game was not producing frames at the time.
  Future<void> _verifyDeferredHardwareRate() async {
    final target = _fixedUpdateFps / 2;
    if (await _isHardwareRateHonoured(target)) return;
    if (_isDisposed || _effectiveMode != FrameRateMode.hardwareHalfRate) return;

    final previous = _effectiveMode;
    _applyMode(
      _hardwareFallback(
        _fallbackToSoftware,
        'the display kept presenting faster than the requested ${target}fps',
      ),
      announce: false,
    );
    _announceModeChange(previous);
  }

  /// Samples the real frame cadence for long enough to tell whether the
  /// panel actually slowed down.
  ///
  /// Runs the render meter transiently when [measureFps] is off, so
  /// verification works without leaving metering registered afterwards.
  Future<bool> _isHardwareRateHonoured(double target) async {
    final wasRunning = _renderFpsMeter.isRunning;
    if (wasRunning) {
      _renderFpsMeter.reset();
    } else {
      _renderFpsMeter.start();
    }

    // Poll for a *settled* reading rather than trusting one fixed-delay
    // snapshot. Applying the panel-rate hint reconfigures the Surface, which
    // briefly stalls presentation and delays the first `FrameTiming`
    // callbacks - on a Pixel Watch 3 no timing arrives for ~1s, so the old
    // 500ms snapshot read 0fps (no intervals yet) and the `measured > 0` test
    // mistook "no data yet" for "panel did not slow down", wrongly falling
    // back to software on a device that genuinely honoured the request.
    //
    // So wait for the averaging window to fill instead. The first full window
    // still straddles the 60->30 switch - it holds a few leftover fast
    // intervals that pull the average up - so once the meter first saturates
    // it is reset and one clean window is measured on top. A hard cap
    // ([honourMaxSamples]) bounds the whole probe in case frames never flow.
    var measured = 0.0;
    var discardedStraddle = false;
    for (var i = 0; i < honourMaxSamples; i++) {
      await Future<void>.delayed(honourSampleStep);
      if (!_renderFpsMeter.isSaturated) continue;
      if (!discardedStraddle) {
        discardedStraddle = true;
        _renderFpsMeter.reset();
        continue;
      }
      measured = _renderFpsMeter.fps;
      break;
    }
    if (!wasRunning) {
      _renderFpsMeter.stop();
    }
    // Allow generous headroom over the target: a honoured half-rate panel
    // still reports the occasional short interval. A reading of 0 means no
    // clean window was ever measured (frames never flowed within the cap) -
    // treat that as not honoured rather than risk pinning a stalled display.
    return measured > 0 && measured <= target * 1.25;
  }

  /// Picks the degraded mode for an unhonoured hardware request and says why.
  FrameRateMode _hardwareFallback(bool fallback, String reason) {
    if (fallback) {
      Services.log.info(
        'FrameRateMode.hardwareHalfRate unavailable ($reason); '
        'using FrameRateMode.softwareHalfRate instead',
      );
      return FrameRateMode.softwareHalfRate;
    }
    Services.log.warn(
      'FrameRateMode.hardwareHalfRate unavailable ($reason) and '
      'fallbackToSoftware is false; rendering at the native frame rate',
    );
    return FrameRateMode.native;
  }

  /// Releases any outstanding panel rate request. Only needed on teardown -
  /// during normal running [_reconcile] owns the hint.
  Future<void> _clearHardwareHint() async {
    if (!_hardwareHintApplied) return;
    _hardwareHintApplied = false;
    await Device.hwFrameRateProvider?.clear();
  }

  /// Puts [mode] into force, reconfiguring the ticker and physics timer.
  ///
  /// Broadcasts [SizzleMessage.frameRateModeChanged] once the new mode is
  /// engaged, but only on an actual change - this is called repeatedly
  /// with the mode already in force.
  /// Set [announce] to `false` when the caller will decide for itself
  /// whether a change is worth broadcasting - the hardware path engages a
  /// mode provisionally in order to measure it, and a rolled-back probe is
  /// not a change anyone should hear about.
  void _applyMode(FrameRateMode mode, {bool announce = true}) {
    final bool changed = _effectiveMode != mode;
    _effectiveMode = mode;
    _reconcile();
    if (changed && announce) {
      Services.messages.send(SizzleMessage.frameRateModeChanged, mode);
    }
  }

  /// Brings the ticker and the physics timer into line with the current
  /// [pauseReasons] and [effectiveFrameRateMode].
  ///
  /// The single writer of both. Every event that could change either - mount,
  /// mode change, app lifecycle, ambient transitions, the title pausing -
  /// mutates its own input and then calls this. Because it derives
  /// everything from current state rather than reacting to the transition
  /// that got us here, it is idempotent and the order events arrive in does
  /// not matter. That is what stops a lifecycle callback and a mode change
  /// racing to leave the loop in a state neither of them intended.
  void _reconcile() {
    // softwareHalfRate stops the ticker so that `stepEngine` can drive paints
    // at its own cadence. That is not the same as wanting the game stopped,
    // so it is derived here rather than living in [_pauseReasons].
    final shouldPause = _pauseReasons.isNotEmpty ||
        _effectiveMode == FrameRateMode.softwareHalfRate;

    if (shouldPause != paused) {
      // Call Flame's implementations directly - the overrides below route
      // back into the reason set, which would recurse.
      if (shouldPause) {
        super.pauseEngine();
      } else {
        super.resumeEngine();
      }
    }

    // Sizzle drives the simulation in the half-rate modes, but only while the
    // game is actually meant to be running. Stopping it is what keeps a
    // backgrounded or ambient game from simulating invisibly.
    if (_stepAllowed) {
      if (_refreshCallbackId == null) _startRefreshLoop();
    } else {
      _stopRefreshLoop();
    }
    if (_timerAllowed) {
      if (_physicsTimer == null) _startPhysicsTimer();
    } else {
      _stopPhysicsTimer();
    }

    // The panel rate hint is attached to the live Surface, and Android
    // destroys that Surface across background and ambient transitions. Track
    // it against the running state so it is released when we stop and
    // re-applied - not merely assumed - when we start again.
    final wantsHint = _effectiveMode == FrameRateMode.hardwareHalfRate &&
        _pauseReasons.isEmpty;
    if (wantsHint != _hardwareHintApplied) {
      _hardwareHintApplied = wantsHint;
      final provider = Device.hwFrameRateProvider;
      if (provider != null) {
        unawaited(
          wantsHint
              ? provider.setHardwareFrameRate(_fixedUpdateFps / 2)
              : provider.clear(),
        );
      }
    }

    if (_hardwareVerificationPending &&
        _pauseReasons.isEmpty &&
        _effectiveMode == FrameRateMode.hardwareHalfRate) {
      _hardwareVerificationPending = false;
      unawaited(_verifyDeferredHardwareRate());
    }
  }

  /// Handles the display entering or leaving ambient mode.
  ///
  /// Ambient stops the game outright. Sizzle does not render a low-power
  /// screen: on Wear OS 6+ the activity stays *resumed* when the watch dims,
  /// so without this the game would keep simulating and painting at full rate
  /// on a display nobody is looking at. There is no way to opt out of that
  /// platform behaviour, so this is how a game is protected from it.
  void _onAmbientChanged(bool isAmbient) {
    _setPauseReason(PauseReason.ambient, isAmbient);
  }

  /// Records a battery saver transition and tells anyone listening.
  void _onPowerSaveChanged(bool isPowerSaveMode) {
    if (isPowerSaveMode == _isPowerSaveMode) return;
    _isPowerSaveMode = isPowerSaveMode;
    Services.messages.send(SizzleMessage.powerSaveChanged, isPowerSaveMode);
  }

  /// Adds or removes a pause reason, reconciling and announcing the result.
  ///
  /// [SizzleMessage.gamePaused] / [SizzleMessage.gameResumed] fire only when
  /// the set transitions between empty and non-empty, so a title that pauses
  /// while already backgrounded is not told twice, and the ticker stopping
  /// for [FrameRateMode.softwareHalfRate] is not announced at all.
  void _setPauseReason(PauseReason reason, bool active) {
    final wasRunning = _pauseReasons.isEmpty;
    final changed =
        active ? _pauseReasons.add(reason) : _pauseReasons.remove(reason);
    if (!changed) return;

    _reconcile();

    final isRunning = _pauseReasons.isEmpty;
    if (wasRunning != isRunning) {
      Services.messages.send(
        isRunning ? SizzleMessage.gameResumed : SizzleMessage.gamePaused,
      );
    }
  }

  void _startRefreshLoop() {
    _accumulator = 0.0;
    _stepsSincePaint = 0;
    _sincePaint = 0.0;
    _lastRefresh = null;
    _scheduleRefresh();
  }

  void _stopRefreshLoop() {
    final id = _refreshCallbackId;
    if (id == null) return;
    _refreshCallbackId = null;
    SchedulerBinding.instance.cancelFrameCallbackWithId(id);
  }

  void _scheduleRefresh() {
    _refreshCallbackId =
        SchedulerBinding.instance.scheduleFrameCallback(onDisplayRefresh);
  }

  /// One display refresh in [FrameRateMode.softwareHalfRate]: run the steps
  /// that are due, which is one on a 60Hz display, and paint after every
  /// second step.
  ///
  /// Paced by the display rather than by a timer, because the two are separate
  /// clocks that drift: a timer-paced paint can stay up for one refresh or
  /// three instead of two, which is visible as judder. Stepping on every
  /// refresh, rather than twice on every second one, keeps input sampled every
  /// 16.7ms, and painting in the same refresh as the second step shows the
  /// newest state.
  @visibleForTesting
  void onDisplayRefresh(Duration timeStamp) {
    _refreshCallbackId = null;
    if (!_stepAllowed || _isDisposed) return;

    final last = _lastRefresh;
    _lastRefresh = timeStamp;
    final elapsed =
        last == null ? _fixedDt : (timeStamp - last).inMicroseconds / 1e6;
    _sincePaint += elapsed;
    _stepsSincePaint += _advancePhysics(elapsed, snap: true);

    // A step can pause the game or change the mode, and may have restarted
    // this loop in doing so; don't fight it.
    if (!_stepAllowed || _isDisposed) return;

    if (_stepsSincePaint >= 2) {
      final paintElapsed = _sincePaint;
      _stepsSincePaint = 0;
      _sincePaint = 0.0;
      // `stepEngine` runs `update` and marks the render box dirty. This is a
      // frame callback, so the paint happens later in this same frame.
      if (isMounted && isAttached) stepEngine(stepTime: paintElapsed);
    } else {
      SizzleBinding.maybeInstance?.skipDraw();
    }

    if (_stepAllowed && !_isDisposed && _refreshCallbackId == null) {
      _scheduleRefresh();
    }
  }

  void _startPhysicsTimer() {
    _accumulator = 0.0;
    _physicsClock
      ..reset()
      ..start();
    _schedulePhysicsTick(_fixedDt);
  }

  void _stopPhysicsTimer() {
    _physicsTimer?.cancel();
    _physicsTimer = null;
    _physicsClock.stop();
  }

  void _schedulePhysicsTick(double delaySeconds) {
    final micros = (delaySeconds * 1e6).round();
    _physicsTimer = Timer(
      Duration(microseconds: micros < 0 ? 0 : micros),
      _onPhysicsTick,
    );
  }

  void _onPhysicsTick() {
    _physicsTimer = null;

    // Time since the previous tick started, not since it finished, so any
    // lateness is fed back into the accumulator instead of being lost.
    final elapsed = _physicsClock.elapsedMicroseconds / 1e6;
    _physicsClock
      ..reset()
      ..start();
    _advancePhysics(elapsed);

    // Subtract this tick's own work so the cadence tracks `fixedUpdateFps`
    // instead of drifting out by the cost of every step.
    final work = _physicsClock.elapsedMicroseconds / 1e6;
    final delay = _fixedDt - work;
    // A mode change from inside `fixedUpdate` may have already stopped or
    // restarted the loop; don't fight it.
    if (_timerAllowed && _physicsTimer == null) {
      _schedulePhysicsTick(delay < 0 ? 0 : delay);
    }
  }

  /// Transforms event coordinates to account for the letterbox offset
  /// applied in [renderTree].
  ///
  /// Without this, hit testing would use raw screen coordinates while
  /// components are rendered with the letterbox translation, causing
  /// every tap/drag/hover event to miss its target.
  @override
  Iterable<Component> componentsAtPoint(
    Vector2 point, [
    List<Vector2>? nestedPoints,
  ]) {
    if (_targetSize.x != 0) {
      return super.componentsAtPoint(
        point -
            Vector2(
              viewWindow.left - gameWindow.left,
              viewWindow.top - gameWindow.top,
            ),
        nestedPoints,
      );
    }
    return super.componentsAtPoint(point, nestedPoints);
  }

  /// Translates the canvas to the [viewWindow] origin, renders the
  /// component tree, and fills any space outside [viewWindow] with the
  /// letterbox colour.
  @override
  void renderTree(Canvas c) {
    if (_targetSize.x != 0) {
      c.save();
      c.translate(
        viewWindow.left - gameWindow.left,
        viewWindow.top - gameWindow.top,
      );
      super.renderTree(c);
      c.restore();

      if (viewWindow.width < size.x) {
        // Left
        c.drawRect(
          Rect.fromLTWH(
            0.0,
            viewWindow.top.floorToDouble(),
            viewWindow.left,
            viewWindow.bottom.ceilToDouble(),
          ),
          _letterBoxPaint,
        );
        // Right
        c.drawRect(
          Rect.fromLTWH(
            viewWindow.right,
            viewWindow.top.floorToDouble(),
            viewWindow.left,
            viewWindow.bottom.ceilToDouble(),
          ),
          _letterBoxPaint,
        );
      }
      if (viewWindow.height < size.y) {
        // Top
        c.drawRect(
          Rect.fromLTWH(0.0, 0.0, size.x, viewWindow.top),
          _letterBoxPaint,
        );
        // Bottom
        c.drawRect(
          Rect.fromLTWH(0.0, viewWindow.bottom, size.x, viewWindow.top),
          _letterBoxPaint,
        );
      }
    } else {
      super.renderTree(c);
    }
  }

  /// Switches to the scene registered under [scene].
  ///
  /// Pushes the route to the top of the navigation stack. If the route is
  /// already in the stack it is moved to the top instead of being mounted
  /// twice. If it is already the top, this is a no-op. The scene's page
  /// is built lazily on first visit.
  ///
  /// When [replace] is `true` the current top route is removed first, so
  /// the new scene takes its place rather than stacking on top of it.
  ///
  /// The named route must exist in the `scenes:` map passed to the
  /// constructor or this will assert.
  void changeScene(String scene, {bool replace = false}) {
    assert(
      _router.routes.keys.contains(scene),
      'The scene \'$scene\' does not exist',
    );

    _router.pushNamed(scene, replace: replace);
  }

  /// The scene currently on top of the navigation stack, or `null` while
  /// the initial route is still mounting.
  ///
  /// The router only fills its route stack when it is itself mounted, which
  /// happens a frame after the game mounts - and later still in the modes
  /// that pause the ticker. [fixedUpdate] can therefore run before there is
  /// any scene to hand to, hence the mounted check.
  Scene? get currentScene {
    if (!_router.isMounted) return null;
    final route = _router.currentRoute;
    return route.hasChildren ? route.lastChild() as Scene : null;
  }

  /// The underlying Flame [RouterComponent] driving scene navigation.
  ///
  /// Exposed for advanced use cases - inspecting the navigation stack,
  /// driving custom transitions, or popping routes - that the convenience
  /// methods on [SizzleGame] and [Scene] don't cover.
  RouterComponent get router => _router;

  /// Starts the frame-rate meters and engages the requested
  /// [FrameRateMode].
  ///
  /// This happens on mount rather than in the constructor because the modes
  /// that pause the ticker need the render box to exist before `stepEngine`
  /// can produce anything.
  @override
  void onMount() {
    super.onMount();

    // Sizzle owns backgrounding from here on. Flame's own handling stops the
    // ticker but not our physics timer, and worse, `FlameGame.pauseEngine`
    // unconditionally clears the flag it uses to remember that it was the one
    // who paused - so any Sizzle-initiated pause would silently destroy its
    // bookkeeping and the game would never resume. Handled in
    // [lifecycleStateChange] as [PauseReason.backgrounded] instead.
    pauseWhenBackgrounded = false;

    if (_measureFps) {
      _renderFpsMeter.start();
    }

    final ambientProvider = Device.ambientProvider;
    if (ambientProvider != null && ambientProvider.isSupported) {
      ambientProvider.listen(onChanged: _onAmbientChanged);
    }

    final powerProvider = Device.powerProvider;
    if (powerProvider != null && powerProvider.isSupported) {
      _isPowerSaveMode = powerProvider.isPowerSaveMode;
      powerProvider.listen(onChanged: _onPowerSaveChanged);
    }

    final resolved = _resolveModeSync(_requestedMode, _fallbackToSoftware);
    if (resolved != null) {
      _applyMode(resolved);
    } else {
      // Hardware verification takes half a second; run the game at the
      // native rate until it comes back with an answer, and let any
      // `setFrameRateMode` call made in the meantime win.
      _resolveHardwareMode(_fallbackToSoftware).then((mode) {
        if (_isDisposed) return;
        if (_requestedMode != FrameRateMode.hardwareHalfRate) return;
        _applyMode(mode);
      });
    }
  }

  /// Tracks backgrounding as a pause reason and broadcasts
  /// [SizzleMessage.appLifecycleChanged].
  ///
  /// Sizzle owns backgrounding rather than leaving it to Flame (see the
  /// `pauseWhenBackgrounded` note in [onMount]), because in the half-rate
  /// modes it also owns a timer that would otherwise keep simulating - and,
  /// in software mode, keep asking for paints - while the app is not
  /// visible.
  @override
  void lifecycleStateChange(AppLifecycleState state) {
    Services.messages.send(SizzleMessage.appLifecycleChanged, state);
    super.lifecycleStateChange(state);
    switch (state) {
      case AppLifecycleState.resumed:
      case AppLifecycleState.inactive:
        _setPauseReason(PauseReason.backgrounded, false);
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
      case AppLifecycleState.hidden:
        _setPauseReason(PauseReason.backgrounded, true);
    }
  }

  /// Pauses the game loop, broadcasting [SizzleMessage.gamePaused].
  ///
  /// Records [PauseReason.user] rather than stopping the ticker directly, so
  /// it composes with the engine's other reasons for being stopped. The
  /// practical consequence is that the game stays paused until *everything*
  /// wanting it paused has let go - a game paused here and then backgrounded
  /// does not start running again when it returns to the foreground.
  @override
  void pauseEngine() => _setPauseReason(PauseReason.user, true);

  /// Resumes the game loop, broadcasting [SizzleMessage.gameResumed].
  ///
  /// Clears [PauseReason.user]. This does not guarantee the game starts
  /// running: if it is also backgrounded or in ambient mode it stays paused
  /// until those clear too. See [pauseReasons].
  @override
  void resumeEngine() => _setPauseReason(PauseReason.user, false);

  /// Pauses or resumes the game loop, broadcasting
  /// [SizzleMessage.gamePaused] or [SizzleMessage.gameResumed].
  ///
  /// Overridden as well as [pauseEngine] / [resumeEngine] because Flame
  /// writes its backing field directly in those methods rather than
  /// routing through this setter, so all three are separate entry points.
  @override
  set paused(bool value) => _setPauseReason(PauseReason.user, value);

  /// Runs [onCleanup] (if set) and tears down the game.
  ///
  /// Idempotent: subsequent calls are no-ops, which lets multiple
  /// platform lifecycle paths (`onDetach`, `onExitRequested`, manual
  /// disposal) safely converge here.
  @override
  void onDispose() {
    if (!_isDisposed) {
      _stopRefreshLoop();
      _stopPhysicsTimer();
      _renderFpsMeter.stop();
      // Stop listening, but leave the provider itself registered - it belongs
      // to whoever installed it, not to this game.
      Device.ambientProvider?.cancel();
      Device.powerProvider?.cancel();
      _lifecycleListener.dispose();
      unawaited(_clearHardwareHint());
      onCleanup?.call();
      super.onDispose();
      _isDisposed = true;
    }
  }
}
