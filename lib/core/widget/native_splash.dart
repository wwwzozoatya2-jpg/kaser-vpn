import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_native_splash/flutter_native_splash.dart';
import 'package:hiddify/utils/platform_utils.dart';
import 'package:hiddify/utils/custom_loggers.dart';

/// The launch art's own edge colour: the average of its left and right edge pixels (2, 11, 17),
/// which is what shows beside the art on a screen wider than it. Sampled from his file, not
/// guessed, so the bars blend into the image with no seam. The Android window behind Flutter uses
/// the same colour, so the handover from the system splash to Flutter's first frame is invisible:
/// no white, no black, nothing moves.
const _launchBackground = Color(0xFF020B11);

/// How long the launch art takes to fade into the app once it is done.
const _fade = Duration(milliseconds: 280);

/// The approved launch art: the emblem with the KASER VPN wordmark already in the image, so
/// nothing is drawn over it.
const _art = 'assets/images/splash_final.png';

/// The launch art, and the layer that fades it away.
///
/// The art is decoded before the app is built ([preserve]), so the app's very first frame can
/// draw it: an `Image` whose bytes are already in the cache paints in the frame that builds it,
/// and one that has to load first paints nothing at all. That was the bug in v1.0.80 and v1.0.81:
/// the first frame of the app was the home screen with an empty art layer over it, so the phone
/// showed the window's dark colour and then the app.
///
/// How long the art stays is not decided here. The launch screen ([SplashPage], the router's
/// first route) owns the hold, counts it from the frame the art is actually on screen, and calls
/// [remove] when it is over. This layer draws the art and fades it, so the timing lives in one
/// timer in one place.
abstract final class NativeSplash {
  /// The colour the art sits on, for the screens that stand in for it.
  static const background = _launchBackground;

  /// The art, for the launch screen to draw itself.
  static const art = AssetImage(_art);

  static final _log = infraLogger('NativeSplash');

  static bool _nativeRemoved = false;
  static bool _removeRequested = false;
  static final _showing = ValueNotifier(true);
  static DateTime? _paintedAt;

  /// Decodes the art before anything is built. Returns false when it could not be loaded, which
  /// is worth a line in the app's log: the launch screen then shows its colour and says so.
  static Future<bool> preserve(WidgetsBinding binding) async {
    if (kIsWeb) return true;
    if (!PlatformUtils.isDesktop) FlutterNativeSplash.preserve(widgetsBinding: binding);
    final loaded = await _precache();
    _log.info("launch: art ${loaded ? 'decoded' : 'did not decode'}");
    return loaded;
  }

  /// Loads the art into the image cache, so the frame that draws it has the pixels instead of
  /// showing the bare background colour.
  static Future<bool> _precache() async {
    final loaded = Completer<bool>();
    final stream = const AssetImage(_art).resolve(ImageConfiguration.empty);
    late final ImageStreamListener listener;
    void finish(bool ok) {
      if (!loaded.isCompleted) loaded.complete(ok);
      stream.removeListener(listener);
    }

    listener = ImageStreamListener((info, synchronousCall) => finish(true), onError: (error, stack) {
      _log.warning("launch: the art did not decode: $error");
      finish(false);
    });
    stream.addListener(listener);
    // a picture must never hold the launch
    return loaded.future.timeout(const Duration(seconds: 3), onTimeout: () => false);
  }

  /// Back to the launch state, for a test that runs more than one launch.
  @visibleForTesting
  static void resetForTest() {
    _nativeRemoved = true;
    _removeRequested = false;
    _paintedAt = null;
    _showing.value = true;
  }

  /// The art has painted. The fade may not start before this.
  @visibleForTesting
  static void markPainted() {
    _paintedAt ??= DateTime.now();
    if (_removeRequested) _showing.value = false;
  }

  static void _removeNative() {
    if (kIsWeb || _nativeRemoved) return;
    _nativeRemoved = true;
    FlutterNativeSplash.remove();
  }

  /// The app, under the launch art until [remove] fades it away.
  static Widget cover(Widget app) => kIsWeb ? app : _SplashCover(child: app);

  /// The hold is over and the app's first screen is under the art: fade the art away.
  static void remove() {
    if (kIsWeb || _removeRequested) return;
    _removeRequested = true;
    _removeNative();
    // never fade a layer that has not painted: it would look like nothing was ever there
    if (_paintedAt != null) _showing.value = false;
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
      color: NativeSplash.background,
      child: SizedBox.expand(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final wide = constraints.maxWidth / constraints.maxHeight > LaunchArt._artAspect;
            return Image(
              image: NativeSplash.art,
              fit: wide ? BoxFit.contain : BoxFit.cover,
              gaplessPlayback: true,
            );
          },
        ),
      ),
    );
  }
}
