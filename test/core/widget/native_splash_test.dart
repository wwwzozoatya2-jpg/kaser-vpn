import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/widget/native_splash.dart';

Widget _app(Widget child, {bool reduceMotion = false}) => MediaQuery(
  data: MediaQueryData(disableAnimations: reduceMotion),
  child: Directionality(textDirection: TextDirection.ltr, child: child),
);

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

  testWidgets('the art covers the app until it is removed', (tester) async {
    NativeSplash.minOnScreen = Duration.zero;
    await tester.pumpWidget(_app(NativeSplash.cover(const SizedBox.expand())));

    expect(find.byType(LaunchArt), findsOneWidget);
  });

  testWidgets('the art does not go before it has had its moment', (tester) async {
    await tester.pumpWidget(_app(NativeSplash.cover(const SizedBox.expand())));

    // the first screen is ready straight away: the art still stays for its floor
    NativeSplash.remove();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byType(LaunchArt), findsOneWidget, reason: 'held through the first 200 ms');

    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(LaunchArt), findsOneWidget, reason: 'still fading at 500 ms');

    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(find.byType(LaunchArt), findsNothing, reason: 'out of the tree once faded');
  });

  testWidgets('the fade takes the art out of the tree when it ends', (tester) async {
    NativeSplash.minOnScreen = Duration.zero;
    await tester.pumpWidget(_app(NativeSplash.cover(const SizedBox.expand())));

    NativeSplash.remove();
    // the frame that starts the fade, then the fade itself
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 140));
    expect(find.byType(LaunchArt), findsOneWidget, reason: 'still fading halfway through 280 ms');

    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump();
    expect(find.byType(LaunchArt), findsNothing, reason: 'out of the tree once faded');
  });

  testWidgets('reduced motion takes the art away at once', (tester) async {
    NativeSplash.minOnScreen = Duration.zero;
    await tester.pumpWidget(_app(NativeSplash.cover(const SizedBox.expand()), reduceMotion: true));

    expect(find.byType(LaunchArt), findsOneWidget);
    NativeSplash.remove();
    await tester.pump();

    expect(find.byType(LaunchArt), findsNothing, reason: 'no fade to watch');
  });

  testWidgets('the app is under the art and takes the screen back afterwards', (tester) async {
    NativeSplash.minOnScreen = Duration.zero;
    const key = Key('app');
    await tester.pumpWidget(_app(NativeSplash.cover(const SizedBox.expand(key: key))));

    expect(find.byKey(key), findsOneWidget);
    NativeSplash.remove();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();

    expect(find.byKey(key), findsOneWidget);
    expect(find.byType(LaunchArt), findsNothing);
  });
}
