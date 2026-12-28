import 'dart:async';

import 'package:dartx/dartx.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:gap/gap.dart';
import 'package:go_router/go_router.dart';
import 'package:hiddify/core/app_info/app_info_provider.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/model/constants.dart';
import 'package:hiddify/core/router/bottom_sheets/bottom_sheets_notifier.dart';
import 'package:hiddify/core/theme/app_theme.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/home/widget/connection_button.dart';
import 'package:hiddify/features/home/widget/kaser_networks_list.dart';
import 'package:hiddify/features/home/widget/kaser_traffic_row.dart';
import 'package:hiddify/features/home/widget/local_proxy_hint.dart';
import 'package:hiddify/features/kaser/kaser_device.dart';
import 'package:hiddify/features/kaser/kaser_strings.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/profile/widget/profile_tile.dart';
import 'package:hiddify/features/proxy/active/active_proxy_delay_indicator.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:sliver_tools/sliver_tools.dart';

class HomePage extends HookConsumerWidget {
  const HomePage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final t = ref.watch(translationsProvider).requireValue;
    // final hasAnyProfile = ref.watch(hasAnyProfileProvider);
    final activeProfile = ref.watch(activeProfileProvider);

    return Scaffold(
      appBar: AppBar(
        // leading: (RootScaffold.stateKey.currentState?.hasDrawer ?? false) && showDrawerButton(context)
        //     ? DrawerButton(
        //         onPressed: () {
        //           RootScaffold.stateKey.currentState?.openDrawer();
        //         },
        //       )
        //     : null,
        title: Row(
          children: [
            Image.asset('assets/images/kaser_icon.png', height: 30),
            const Gap(8),
            // Kaser: the version badge left the header; it lives under About in settings now.
            Text(Constants.appName, style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w600)),
          ],
        ),
        actions: [
          // IconButton(
          //     onPressed: () => const QuickSettingsRoute().push(context),
          //     icon: const Icon(FluentIcons.options_24_filled),
          //     material: (context, platform) => MaterialIconButtonData(
          //           tooltip: t.config.quickSettings,
          //         )),
          // IconButton(
          //     onPressed: () => const AddProfileRoute().push(context),
          //     icon: const Icon(FluentIcons.add_circle_24_filled),
          //     material: (context, platform) => MaterialIconButtonData(
          //           tooltip: t.profile.add.buttonText,
          //         )),
          Semantics(
            key: const ValueKey("profile_refresh_button"),
            label: t.pages.profiles.update,
            child: ValueListenableBuilder<bool>(
              valueListenable: kaserSyncing,
              builder: (context, syncing, _) => IconButton(
                tooltip: t.pages.profiles.update,
                onPressed: syncing ? null : () => kaserRefreshWithFeedback(context, ref),
                icon: syncing
                    ? const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Icon(Icons.refresh_rounded, color: theme.colorScheme.primary),
              ),
            ),
          ),
          Semantics(
            key: const ValueKey("profile_add_button"),
            label: t.pages.profiles.add,
            child: IconButton(
              icon: Icon(Icons.add_rounded, color: theme.colorScheme.primary),
              onPressed: () => ref.read(bottomSheetsNotifierProvider.notifier).showAddProfile(),
            ),
          ),
          const Gap(8),
        ],
      ),
      // The sky and the map are drawn once into their own layer: a ripple or a label changing on
      // the page no longer redraws the whole map image under it.
      body: Stack(
        fit: StackFit.expand,
        children: [
          // Kaser: his own starfield behind the page, under the 20% black scrim he picked. The scrim is
          // drawn over the image, not as its own color under it.
          RepaintBoundary(
            child: Stack(
              fit: StackFit.expand,
              children: [
                Image.asset('assets/images/home_starfield.jpg', fit: BoxFit.cover, filterQuality: FilterQuality.medium),
                const IgnorePointer(child: ColoredBox(color: Color(0x33000000))),
              ],
            ),
          ),
          Stack(
            alignment: Alignment.center,
            children: [
              Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    maxWidth: 600, // Set the maximum width here
                  ),
                  // The page does not move under the finger: no bounce (iOS) or stretch (Android) when it
                  // fits the screen. It still scrolls, without them, when it does not (a small screen or a
                  // large font).
                  child: ScrollConfiguration(
                    behavior: ScrollConfiguration.of(context).copyWith(overscroll: false),
                    // A right-to-left swipe anywhere on the page opens the logs
                    // (the reading direction in Arabic, so it reads as "forward").
                    // The system's back gesture lives on the screen edge, so the
                    // two do not compete; a normal back swipe returns here.
                    child: GestureDetector(
                      behavior: HitTestBehavior.translucent,
                      onHorizontalDragEnd: (details) {
                        final velocity = details.primaryVelocity;
                        if (velocity != null && velocity < -300) {
                          context.push(context.namedLocation('logs'));
                        }
                      },
                      child: CustomScrollView(
                        physics: const ClampingScrollPhysics(),
                        slivers: [
                          // switch (activeProfile) {
                          // AsyncData(value: final profile?) =>
                          MultiSliver(
                            children: [
                              // const Gap(100),
                              switch (activeProfile) {
                                AsyncData(value: final profile?) => ProfileTile(
                                  profile: profile,
                                  isMain: true,
                                  margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                                ),
                                AsyncData(value: null) => const _KaserEmptyServersCard(),
                                _ => const SizedBox.shrink(),
                              },
                              const KaserDeviceCard(),
                              const SliverToBoxAdapter(
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Gap(20),
                                    ConnectionButton(),
                                    _KaserConnectedTimer(),
                                    ActiveProxyDelayIndicator(),
                                    // Kaser: the selector card sits lower, about where the old
                                    // active-proxy card used to be, with clear air under the button.
                                    Gap(28),
                                  ],
                                ),
                              ),
                              const KaserTrafficRow(),
                              // Kaser: the one network selector card under the connect button.
                              const KaserNetworksList(),
                              const SliverFillRemaining(
                                hasScrollBody: false,
                                child: Column(mainAxisAlignment: MainAxisAlignment.end, children: [Gap(32)]),
                              ),
                            ],
                          ),
                          // AsyncData() => switch (hasAnyProfile) {
                          //     AsyncData(value: true) => const EmptyActiveProfileHomeBody(),
                          //     _ => const EmptyProfilesHomeBody(),
                          //   },
                          // AsyncError(:final error) => SliverErrorBodyPlaceholder(t.presentShortError(error)),
                          // _ => const SliverToBoxAdapter(),
                          // },
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              if (ref.watch(hasAnyProfileProvider).value ?? false)
                Positioned(
                  right: 0,
                  left: 0,
                  bottom: 0,
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    // tabs of either height stand on the bottom edge
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      // in proxy mode, a smaller tab beside this one on how to point apps at the proxy
                      const Flexible(child: LocalProxyHint()),
                      Material(
                        // Kaser: dark glass with the hairline, not the old warm container.
                        color: KaserPalette.glass,
                        shape: const RoundedRectangleBorder(
                          borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
                          side: BorderSide(color: KaserPalette.hairline),
                        ),
                        child: InkWell(
                          borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
                          onTap: () => ref.read(bottomSheetsNotifierProvider.notifier).showQuickSettings(),
                          child: Container(
                            height: 32,
                            padding: const EdgeInsetsDirectional.only(start: 16, end: 8),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  t.pages.home.quickSettings,
                                  style: theme.textTheme.labelLarge?.copyWith(color: theme.colorScheme.onSurface),
                                ),
                                const Gap(4),
                                Icon(Icons.arrow_drop_up_rounded, size: 16, color: KaserPalette.cyan),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class AppVersionLabel extends HookConsumerWidget {
  const AppVersionLabel({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(translationsProvider).requireValue;
    final theme = Theme.of(context);

    final version = ref.watch(appInfoProvider).requireValue.presentVersion;
    if (version.isBlank) return const SizedBox();

    return Semantics(
      label: t.common.version,
      button: false,
      child: Container(
        decoration: BoxDecoration(color: theme.colorScheme.secondaryContainer, borderRadius: BorderRadius.circular(4)),
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
        child: Text(
          version,
          textDirection: TextDirection.ltr,
          style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSecondaryContainer),
        ),
      ),
    );
  }
}

/// Kaser: how long the tunnel has been up, right under the status.
///
/// The start time lives in this widget and nowhere else: it watches the service, it does not
/// change how the service starts or stops, so the connection logic is untouched.
class _KaserConnectedTimer extends HookConsumerWidget {
  const _KaserConnectedTimer();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final strings = KaserStrings.of(context);
    final running = ref.watch(serviceRunningProvider);
    final startedAt = useRef<DateTime?>(null);
    final now = useState(DateTime.now());
    useEffect(() {
      if (!running) {
        startedAt.value = null;
        return null;
      }
      startedAt.value ??= DateTime.now();
      now.value = DateTime.now();
      final timer = Timer.periodic(const Duration(seconds: 1), (_) => now.value = DateTime.now());
      return timer.cancel;
    }, [running]);
    final start = startedAt.value;
    if (!running || start == null) return const SizedBox.shrink();
    final elapsed = now.value.difference(start);
    String two(int n) => n.toString().padLeft(2, '0');
    final text = '${two(elapsed.inHours)}:${two(elapsed.inMinutes % 60)}:${two(elapsed.inSeconds % 60)}';
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Semantics(
        label: '${strings.connectedFor} $text',
        child: Text(
          text,
          textDirection: TextDirection.ltr,
          style: theme.textTheme.titleMedium?.copyWith(
            color: KaserPalette.text,
            fontFeatures: const [FontFeature.tabularFigures()],
            letterSpacing: 1,
          ),
        ),
      ),
    );
  }
}

/// Shown on HomePage when an approved device has no profile loaded yet (e.g. offline first launch),
/// giving the user a prominent retry button with live spinner feedback.
class _KaserEmptyServersCard extends ConsumerWidget {
  const _KaserEmptyServersCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final approved = ref.watch(kaserApprovedProvider);
    final loaded = ref.watch(kaserApprovedLoadedProvider);
    if (!loaded || approved == false) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final strings = KaserStrings.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Card(
        margin: EdgeInsets.zero,
        color: KaserPalette.glass,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: ValueListenableBuilder<bool>(
            valueListenable: kaserSyncing,
            builder: (context, syncing, _) => ValueListenableBuilder<KaserRefreshResult?>(
              valueListenable: kaserLastSyncError,
              builder: (context, lastError, _) => Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    strings.loadServersHint,
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                  ),
                  if (lastError != null) ...[
                    const Gap(8),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      decoration: BoxDecoration(
                        color: theme.colorScheme.errorContainer.withValues(alpha: 0.35),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: theme.colorScheme.error.withValues(alpha: 0.4)),
                      ),
                      child: Text(
                        kaserFormatRefreshError(strings, lastError),
                        textAlign: TextAlign.center,
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: theme.colorScheme.error,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                  const Gap(10),
                  FilledButton.icon(
                    onPressed: syncing ? null : () => kaserRefreshWithFeedback(context, ref),
                    icon: syncing
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.refresh_rounded, size: 18),
                    label: Text(strings.loadServers),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
