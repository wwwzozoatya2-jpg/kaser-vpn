import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/widget/native_splash.dart';

void main() {
  setUp(NativeSplash.resetForTest);

  testWidgets('the art fills a tall screen and shows whole on a wide one', (tester) async {
    // a phone: taller than the art, so it fills and crops the sides, never stretches
    await tester.binding.setSurfaceSize(const Size(360, 800));
    await tester.pumpWidget(const MediaQuery(data: MediaQueryData(), child: LaunchArt()));
    expect(tester.widget<Image>(find.byType(Image)).fit, BoxFit.cover);
    expect(tester.widget<Image>(find.byType(Image)).alignment, Alignment.center);
    expect(tester.getSize(find.byType(LaunchArt)), const Size(360, 800));

    // a tablet held sideways: filling it would cut the head and lose the wordmark, so the whole
    // art is shown, centred, on its own background
    await tester.binding.setSurfaceSize(const Size(1280, 800));
    await tester.pumpWidget(const MediaQuery(data: MediaQueryData(), child: LaunchArt()));
    expect(tester.widget<Image>(find.byType(Image)).fit, BoxFit.contain);
    expect(tester.getSize(find.byType(LaunchArt)), const Size(1280, 800));
    await tester.binding.setSurfaceSize(null);
  });

  testWidgets('the app is under the art until it is ready, then fades in 280 ms', (tester) async {
    await tester.pumpWidget(const MediaQuery(data: MediaQueryData(), child: _App()));
    expect(find.byType(LaunchArt), findsOneWidget);
    expect(find.text('app'), findsOneWidget);
    NativeSplash.remove();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 140));
    expect(find.byType(LaunchArt), findsOneWidget, reason: 'still fading halfway through 280 ms');
    await tester.pumpAndSettle();
    expect(find.byType(LaunchArt), findsNothing, reason: 'out of the tree once faded');
    expect(find.text('app'), findsOneWidget);
  });

  testWidgets('reduced motion: the art goes with no fade at all', (tester) async {
    await tester.pumpWidget(
      const MediaQuery(data: MediaQueryData(disableAnimations: true), child: _App()),
    );
    expect(find.byType(LaunchArt), findsOneWidget);
    NativeSplash.remove();
    await tester.pump();
    expect(find.byType(LaunchArt), findsNothing, reason: 'no fade to watch');
    expect(find.text('app'), findsOneWidget);
  });
}

class _App extends StatelessWidget {
  const _App();

  @override
  Widget build(BuildContext context) => NativeSplash.cover(
    const Directionality(textDirection: TextDirection.ltr, child: Text('app')),
  );
}
