import 'package:flutter/widgets.dart';

/// A [WidgetsFlutterBinding] that can leave a display refresh undrawn.
///
/// Flutter submits a picture to the GPU on every frame it runs, whether or not
/// anything changed. `FrameRateMode.softwareHalfRate` runs a frame on every
/// refresh, because that is how it follows the display, but only has something
/// new to show on every second one. With this binding installed the refreshes
/// in between submit nothing.
///
/// Call [ensureInitialized] first thing in `main`, in place of
/// `WidgetsFlutterBinding.ensureInitialized()`. Without it the mode still
/// paces correctly, but the unchanged picture is submitted again on the
/// refreshes in between, which gives away much of the GPU saving.
class SizzleBinding extends WidgetsFlutterBinding {
  static SizzleBinding? _instance;

  /// The installed binding, or `null` if the app (or a test) uses another one.
  static SizzleBinding? get maybeInstance => _instance;

  bool _skipDraw = false;

  /// Installs this binding if no binding exists yet, and returns whichever
  /// binding is in force.
  static WidgetsBinding ensureInitialized() {
    if (_instance == null) SizzleBinding();
    return WidgetsBinding.instance;
  }

  @override
  void initInstances() {
    super.initInstances();
    _instance = this;
  }

  /// Leaves the frame now being built undrawn.
  ///
  /// Only meaningful from a frame callback. Widgets marked dirty stay dirty and
  /// are built by the next frame that is drawn.
  void skipDraw() => _skipDraw = true;

  @override
  void drawFrame() {
    final bool skip = _skipDraw;
    _skipDraw = false;
    // Never before the first frame is up: the native splash waits for it.
    if (skip && firstFrameRasterized) return;
    super.drawFrame();
  }
}
