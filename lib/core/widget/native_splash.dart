import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_native_splash/flutter_native_splash.dart';
import 'package:hiddify/utils/platform_utils.dart';

/// The launch art's own edge colour: the average of its left and right edge pixels (2, 11, 17),
/// which is what shows beside the art on a screen wider than it. Sampled from his file, not
/// guessed, so the bars blend into the image with no seam. The Android window behind Flutter uses
/// the same colour, so the handover from the system splash to Flutter's first frame is invisible:
/// no white, no black, nothing moves.
const _launchBackground = Color(0xFF020B11);

/// How long the launch art takes to fade into the app once the first screen is ready.
const _fade = Duration(milliseconds: 280);

/// How long the art stays on screen after it first paints, even when the app is ready sooner.
/// Without this the fade can run in the same breath as the first frame: on a fast start the art
/// is gone before the eye has seen it, which is the same as having no splash at all.
const _defaultMinOnScreen = Duration(milliseconds: 450);

/// The approved launch art: the emblem with the KASER VPN wordmark already in the image, so
/// nothing is drawn over it.
const _art = 'assets/images/splash_final.png';

/// The launch art, from the tap until the app's first screen is ready.
///
/// The art is decoded and drawn before the rest of the start-up work, so it is the first frame
/// Flutter paints: Android shows the window's own black surface until then, and a splash that
/// only arrives after the app has finished starting is no splash at all. From there the art stays
/// up over the app and fades once the first screen is ready.
abstract final class NativeSplash {
  static bool _removed = false;
  static bool _nativeRemoved = false;
  static final _showing = ValueNotifier(true);
  static DateTime? _paintedAt;
  static Timer? _fadeTimer;

  /// The floor above, as a test can shorten it.
  @visibleForTesting
  static Duration minOnScreen = _defaultMinOnScreen;

  /// Decodes the art, puts it on screen, and holds the system launch screen where the platform
  /// still has one. Called once, before the rest of the start-up work.
  static Future<void> preserve(WidgetsBinding binding) async {
    if (kIsWeb) return;
    await _precache();
    runApp(const _EarlyLaunchArt());
    // Android keeps its own system splash (the launch theme) and this plugin does nothing there;
    // iOS and the desktops hold their launch screen until remove().
    if (!PlatformUtils.isDesktop) FlutterNativeSplash.preserve(widgetsBinding: binding);
  }

  /// Loads the art into the image cache, so the frame that draws it has the pixels instead of
  /// showing the bare background colour for a frame or two first.
  static Future<void> _precache() async {
    final loaded = Completer<void>();
    final stream = const AssetImage(_art).resolve(ImageConfiguration.empty);
    late final ImageStreamListener listener;
    void finish() {
      if (!loaded.isCompleted) loaded.complete();
      stream.removeListener(listener);
    }

    listener = ImageStreamListener((info, synchronousCall) => finish(), onError: (error, stack) => finish());
    stream.addListener(listener);
    // a picture must never hold the launch: past this the art simply arrives a frame late
    await loaded.future.timeout(const Duration(seconds: 2), onTimeout: () {});
  }

  /// Back to the launch state, for a test that runs more than one launch.
  @visibleForTesting
  static void resetForTest() {
    _fadeTimer?.cancel();
    _fadeTimer = null;
    _removed = false;
    _nativeRemoved = true;
    _paintedAt = null;
    _showing.value = true;
    minOnScreen = _defaultMinOnScreen;
  }

  /// The art has painted. The fade may not start before this.
  @visibleForTesting
  static void markPainted() {
    _paintedAt ??= DateTime.now();
    _flushFade();
  }

  static void _removeNative() {
    if (kIsWeb || _nativeRemoved) return;
    _nativeRemoved = true;
    FlutterNativeSplash.remove();
  }

  /// The app, under the launch art until [remove] fades it away.
  static Widget cover(Widget app) => kIsWeb ? app : _SplashCover(child: app);

  /// Lets the app through once the art has had its moment: it fades out, or goes at once when
  /// the system asks for less motion.
  static void remove() {
    if (kIsWeb) return;
    _removed = true;
    _removeNative();
    _flushFade();
  }

  static void _flushFade() {
    if (!_removed || _fadeTimer != null || !_showing.value) return;
    final paintedAt = _paintedAt;
    // not painted yet: the first paint calls back here, so the art never fades unseen
    if (paintedAt == null) return;
    final left = minOnScreen - DateTime.now().difference(paintedAt);
    if (left <= Duration.zero) {
      _showing.value = false;
      return;
    }
    _fadeTimer = Timer(left, () {
      _fadeTimer = null;
      _showing.value = false;
    });
  }
}

/// The launch art, full bleed. Kept out of the tree once faded, so it costs nothing afterwards.
class _SplashCover extends StatefulWidget {
  const _SplashCover({required this.child});

  final Widget child;

  @override
  State<_SplashCover> createState() => _SplashCoverState();
}

class _SplashCoverState extends State<_SplashCover> {
  /// Out of the tree once faded, so it costs nothing afterwards.
  bool _gone = !NativeSplash._showing.value;

  @override
  Widget build(BuildContext context) {
    // the cover sits above the app, outside the MediaQuery the app itself builds, so the
    // platform's own accessibility flag is the one that counts here
    final reduceMotion =
        MediaQuery.maybeDisableAnimationsOf(context) ??
        WidgetsBinding.instance.platformDispatcher.accessibilityFeatures.disableAnimations;
    return ValueListenableBuilder(
      valueListenable: NativeSplash._showing,
      builder: (context, showing, _) {
        if (!showing && (_gone || reduceMotion)) return widget.child;
        return Directionality(
          textDirection: TextDirection.ltr,
          child: Stack(
            fit: StackFit.expand,
            children: [
              widget.child,
              IgnorePointer(
                ignoring: !showing,
                child: AnimatedOpacity(
                  opacity: showing ? 1 : 0,
                  duration: reduceMotion ? Duration.zero : _fade,
                  curve: Curves.easeOut,
                  onEnd: () {
                    if (!NativeSplash._showing.value && !_gone) setState(() => _gone = true);
                  },
                  child: const LaunchArt(),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// The art itself: scaled to fill, centred, overflow cropped.
///
/// On a screen wider than the art (a tablet held sideways, a desktop window) filling it would crop
/// the emblem's head and lose the KASER VPN wordmark entirely, so there the whole art is shown,
/// centred, on its own background colour. Everywhere else it fills the screen.
class LaunchArt extends StatefulWidget {
  const LaunchArt({super.key});

  /// The art's own shape, 1530 x 2720.
  static const _artAspect = 1530 / 2720;

  @override
  State<LaunchArt> createState() => _LaunchArtState();
}

class _LaunchArtState extends State<LaunchArt> {
  @override
  void initState() {
    super.initState();
    // the first frame that holds the art, painted or not: the fade waits for it
    WidgetsBinding.instance.addPostFrameCallback((_) => NativeSplash.markPainted());
  }

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: _launchBackground,
      child: SizedBox.expand(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final wide = constraints.maxWidth / constraints.maxHeight > LaunchArt._artAspect;
            return Image(
              image: const AssetImage(_art),
              fit: wide ? BoxFit.contain : BoxFit.cover,
              gaplessPlayback: true,
            );
          },
        ),
      ),
    );
  }
}

/// The art before the app is built: the first frame Flutter paints, on every platform.
class _EarlyLaunchArt extends StatelessWidget {
  const _EarlyLaunchArt();

  @override
  Widget build(BuildContext context) => const Directionality(textDirection: TextDirection.ltr, child: LaunchArt());
}
