import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:hiddify/core/widget/native_splash.dart';

Widget _app(Widget child, {bool reduceMotion = false}) => MediaQuery(
  data: MediaQueryData(disableAnimations: reduceMotion),
  child: Directionality(textDirection: TextDirection.ltr, child: child),
);

GoRouter _router() => GoRouter(
  initialLocation: '/splash',
  routes: [
    GoRoute(path: '/splash', builder: (_, _) => const SplashPage()),
    GoRoute(path: '/home', builder: (_, _) => const Text('home')),
  ],
);

Future<void> _start(WidgetTester tester) => tester.pumpWidget(MaterialApp.router(routerConfig: _router()));

void main() {
  setUp(NativeSplash.resetForTest);

  testWidgets('the art fills a phone screen', (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(_app(const LaunchArt()));

    expect(tester.getSize(find.byType(LaunchArt)), const Size(360, 800));
    expect(tester.widget<Image>(find.byType(Image)).fit, BoxFit.cover);
  });

  testWidgets('a screen wider than the art shows all of it', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(_app(const LaunchArt()));

    expect(tester.getSize(find.byType(LaunchArt)), const Size(1280, 800));
    expect(tester.widget<Image>(find.byType(Image)).fit, BoxFit.contain);
  });

  testWidgets('the art covers the app until it is told the hold is over', (tester) async {
    const key = Key('app');
    await tester.pumpWidget(_app(NativeSplash.cover(const SizedBox.expand(key: key))));

    expect(find.byKey(key), findsOneWidget);
    expect(find.byType(LaunchArt), findsOneWidget);

    NativeSplash.remove();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 140));
    expect(find.byType(LaunchArt), findsOneWidget, reason: 'still fading halfway through 280 ms');

    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump();
    expect(find.byType(LaunchArt), findsNothing, reason: 'out of the tree once faded');
    expect(find.byKey(key), findsOneWidget);
  });

  testWidgets('the art does not fade before it has painted', (tester) async {
    // told to go before the first frame has been drawn: it waits for the paint, so the screen
    // never goes from "nothing" to "nothing"
    NativeSplash.remove();
    await tester.pumpWidget(_app(NativeSplash.cover(const SizedBox.expand())));

    expect(find.byType(LaunchArt), findsOneWidget, reason: 'painted, then faded');

    // the frame that starts the fade, then the fade
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(find.byType(LaunchArt), findsNothing);
  });

  testWidgets('reduced motion takes the art away with no fade', (tester) async {
    await tester.pumpWidget(_app(NativeSplash.cover(const SizedBox.expand()), reduceMotion: true));
    expect(find.byType(LaunchArt), findsOneWidget);

    NativeSplash.remove();
    await tester.pump();

    expect(find.byType(LaunchArt), findsNothing, reason: 'no fade to watch');
  });

  // ---- the launch screen, the router's first route ----

  setUp(() {
    NativeSplash.resetForTest();
    appRoutesReady.value = true;
  });

  testWidgets('the launch screen holds its full time before home', (tester) async {
    await _start(tester);

    expect(find.text('home'), findsNothing, reason: 'the splash is the first screen');
    expect(find.byType(LaunchArt), findsOneWidget, reason: 'the art is what is on screen');

    await tester.pump(launchHold - const Duration(milliseconds: 100));
    expect(find.text('home'), findsNothing, reason: 'still holding 100 ms before the end');

    await tester.pump(const Duration(milliseconds: 150));
    await tester.pump();
    expect(find.text('home'), findsOneWidget, reason: 'home once the hold is up');
  });

  testWidgets('the hold is the same when everything else is instant', (tester) async {
    await _start(tester);
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('home'), findsNothing);

    await tester.pump(launchHold);
    await tester.pump();
    expect(find.text('home'), findsOneWidget);
  });

  testWidgets('it gives the app a moment, then goes on without it', (tester) async {
    appRoutesReady.value = false;
    await _start(tester);

    // the hold is up and the app has not built its real screens yet: the splash waits a moment
    await tester.pump(launchHold + const Duration(milliseconds: 100));
    expect(find.text('home'), findsNothing, reason: 'still on the splash inside the grace');

    // past the grace it hands over anyway: the splash must never add time to the start-up
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
    expect(find.text('home'), findsOneWidget);
  });
}
