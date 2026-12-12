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

/// The approved launch art: the emblem with the KASER VPN wordmark already in the image, so
/// nothing is drawn over it. It fills the screen on every aspect ratio (cover: scaled to fill,
/// centred, overflow cropped) and never stretches or letterboxes.
const _art = 'assets/images/splash_final.png';

/// The launch art, from the tap until the app's first screen is ready.
///
/// Android holds its own window (a plain [_launchBackground]) until Flutter's first frame is
/// painted; that frame is this art, so the system splash and the app's splash are the same
/// colour and nothing jumps. The art then fades into the app.
abstract final class NativeSplash {
  static bool _removed = false;
  static bool _nativeRemoved = false;
  static final _showing = ValueNotifier(true);

  /// Holds the system window until Flutter paints, and lets it go on the very first frame so the
  /// art is on screen from then on. Removing it twice fails an assertion, hence [_nativeRemoved].
  static void preserve(WidgetsBinding binding) {
    if (kIsWeb) return;
    if (PlatformUtils.isDesktop) {
      // no system splash on desktop and the window is shown long before the app's first screen:
      // draw the art from the start, so the window is never blank
      runApp(const _EarlyLaunchArt());
      return;
    }
    FlutterNativeSplash.preserve(widgetsBinding: binding);
    binding.addPostFrameCallback((_) => _removeNative());
  }

  /// Back to the launch state, for a test that runs more than one launch.
  @visibleForTesting
  static void resetForTest() {
    _removed = false;
    _nativeRemoved = true;
    _showing.value = true;
  }

  static void _removeNative() {
    if (kIsWeb || _nativeRemoved) return;
    _nativeRemoved = true;
    FlutterNativeSplash.remove();
  }

  /// The app, under the launch art until [remove] fades it away.
  static Widget cover(Widget app) => kIsWeb ? app : _SplashCover(child: app);

  /// Lets the app through: the art fades out, or goes at once when the system asks for less motion.
  static void remove() {
    _removeNative();
    if (kIsWeb || _removed) return;
    _removed = true;
    _showing.value = false;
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
    // reduced motion: no fade at all, the art simply goes when the app is ready
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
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
class LaunchArt extends StatelessWidget {
  const LaunchArt({super.key});

  /// The art's own shape, 1530 x 2720.
  static const _artAspect = 1530 / 2720;

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: _launchBackground,
      child: SizedBox.expand(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final wide = constraints.maxWidth / constraints.maxHeight > _artAspect;
            return Image(
              image: const AssetImage(_art),
              fit: wide ? BoxFit.contain : BoxFit.cover,
              alignment: Alignment.center,
              filterQuality: FilterQuality.medium,
              gaplessPlayback: true,
            );
          },
        ),
      ),
    );
  }
}

/// Desktop's stand-in for the system splash: the art, before the app is built.
class _EarlyLaunchArt extends StatelessWidget {
  const _EarlyLaunchArt();

  @override
  Widget build(BuildContext context) => const Directionality(textDirection: TextDirection.ltr, child: LaunchArt());
}
