import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/widget/native_splash.dart';

void main() {
  setUp(NativeSplash.resetForTest);

  testWidgets('the launch art covers the screen and never distorts', (tester) async {
    for (final size in [const Size(360, 800), const Size(800, 1280), const Size(1280, 800)]) {
      await tester.binding.setSurfaceSize(size);
      await tester.pumpWidget(const MediaQuery(data: MediaQueryData(), child: LaunchArt()));
      final image = tester.widget<Image>(find.byType(Image));
      expect(image.fit, BoxFit.cover, reason: 'cover at $size: fill, centred, crop the overflow');
      expect(image.alignment, Alignment.center);
      expect(tester.getSize(find.byType(LaunchArt)), size, reason: 'the art fills the screen');
    }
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
    await tester.pumpWidget(const MediaQuery(data: MediaQueryData(disableAnimations: true), child: _App()));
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
  Widget build(BuildContext context) =>
      NativeSplash.cover(const Directionality(textDirection: TextDirection.ltr, child: Text('app')));
}
