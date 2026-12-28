import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:gap/gap.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/model/constants.dart';
import 'package:hiddify/core/theme/app_theme.dart';
import 'package:hiddify/core/theme/theme_extensions.dart';
import 'package:hiddify/core/widget/shimmer_skeleton.dart';
import 'package:hiddify/core/widget/unique_keys_layout.dart';
import 'package:hiddify/features/connection/model/connection_status.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/kaser/kaser_strings.dart';
import 'package:hiddify/features/proxy/active/active_proxy_notifier.dart';
import 'package:hiddify/features/proxy/model/proxy_entity.dart';
import 'package:hiddify/features/stats/notifier/stats_notifier.dart';
import 'package:hiddify/utils/custom_loggers.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

class ActiveProxyDelayIndicator extends HookConsumerWidget with InfraLogger {
  const ActiveProxyDelayIndicator({super.key});

  /// Matches the padded delay row so a stream rebind on resume cannot collapse
  /// this slot and recenter the connect button.
  static const _slotHeight = 40.0;

  /// Connected, but the check got no answer: amber, between connected and failed.
  static const _noAnswer = Color(0xFFE3A63A);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(translationsProvider).requireValue;
    // a hook: it has to run before any early return below
    final lastFlow = useRef<DateTime?>(null);
    // the ping the core found, the timeout it found, or the check still out: the pill is the
    // check, and it shows while the tunnel is up
    final connected = ref.watch(
      connectionNotifierProvider.select(
        (s) => s.valueOrNull is Connected || s.valueOrNull is NoAvailableProxies || s.valueOrNull is Waiting,
      ),
    );
    // Stale OutboundInfo can linger in valueOrNull after disconnect; never show then.
    if (!connected) return const SizedBox.shrink();

    final activeProxy = ref.watch(activeProxyNotifierProvider);
    final theme = Theme.of(context);

    // Prefer valueOrNull so AsyncLoading-with-previous (coreRestart after resume)
    // keeps the last delay instead of returning an empty box via `is! AsyncData`.
    final proxy = activeProxy.valueOrNull;
    if (proxy == null) {
      // Only reserve space while rebinding; stay collapsed when truly disconnected.
      if (!activeProxy.isLoading) return const SizedBox.shrink();
      return const SizedBox(
        height: _slotHeight,
        child: Center(child: ShimmerSkeleton(width: 48, height: 18)),
      );
    }

    final delay = proxy.urlTestDelay;
    final isValid = ConnectionConst.isValidDelay(delay);
    final card = ref.watch(activeProxyCardProvider);
    final green = theme.extension<ConnectionButtonTheme>()!.connectedColor!;
    final error = theme.colorScheme.error;
    final bold = theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600);
    // The selected proxy can be dead while the hop shows no delay yet, so the card says so too.
    // bytes moving through the tunnel are stronger proof than a url test: while they are, the
    // pill must not claim the proxy is dead. Five seconds of grace, so one idle sample between
    // two bursts does not flip the badge back on.
    final flowing = ref.watch(
      statsNotifierProvider.select((s) {
        final v = s.valueOrNull;
        return v != null && (v.downlink + v.uplink) > 0;
      }),
    );
    if (flowing) lastFlow.value = DateTime.now();
    final aliveByTraffic =
        lastFlow.value != null && DateTime.now().difference(lastFlow.value!) < const Duration(seconds: 5);
    final dead = ((delay > 0 && !isValid) || card?.serverStatus == StepStatus.failed) && !aliveByTraffic;
    final offer = card?.offerLowest ?? false;
    final fastestName = cleanOutboundName(card?.fastest);
    final fastestDelay = card?.fastest?.urlTestDelay ?? 0;
    final offerLabel = fastestName.isNotEmpty
        ? KaserStrings.of(context).switchToFastestNamed(fastestName, fastestDelay)
        : t.connection.health.useFastest;

    final content = switch ((offer, dead)) {
      (true, _) => ConstrainedBox(
        key: const ValueKey('offer'),
        constraints: const BoxConstraints(maxWidth: 290),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 28,
              height: 28,
              decoration: BoxDecoration(color: error.withValues(alpha: .18), shape: BoxShape.circle),
              child: Center(child: Icon(FluentIcons.wifi_off_24_regular, size: 16, color: error)),
            ),
            const Gap(8),
            Icon(Icons.bolt_rounded, size: 18, color: green),
            const Gap(4),
            Flexible(
              child: Text(
                offerLabel,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: bold?.copyWith(color: green),
              ),
            ),
          ],
        ),
      ),
      (_, true) => Row(
        key: const ValueKey('dead'),
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(FluentIcons.wifi_off_24_regular, size: 18, color: _noAnswer),
          const Gap(6),
          // the check got no answer; the tunnel itself is up, so this is not the connection failing
          Text(t.connection.health.notResponding, style: bold?.copyWith(color: _noAnswer)),
        ],
      ),
      _ => Row(
        key: ValueKey(delay),
        mainAxisSize: MainAxisSize.min,
        children: [
          // Kaser: the signal is emerald while the tunnel carries traffic.
          Icon(FluentIcons.wifi_1_24_regular, size: 20, color: KaserPalette.emerald),
          const Gap(6),
          if (isValid)
            Text.rich(
              semanticsLabel: t.pages.proxies.delay.result(delay: delay),
              TextSpan(
                children: [
                  TextSpan(text: delay.toString(), style: bold),
                  TextSpan(
                    text: " ms",
                    style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                  ),
                ],
              ),
            )
          else
            Semantics(label: t.pages.proxies.delay.testing, child: const ShimmerSkeleton(width: 44, height: 16)),
        ],
      ),
    };

    final pingPill = AnimatedContainer(
      duration: const Duration(milliseconds: 350),
      curve: Curves.easeOut,
      height: 36,
      decoration: BoxDecoration(
        // Kaser: a glass pill with the hairline, so the ping reads as part of the same family
        // as the traffic card under it.
        color: offer
            ? green.withValues(alpha: .16)
            : dead
            ? error.withValues(alpha: .14)
            : KaserPalette.glass,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: offer
              ? green.withValues(alpha: .35)
              : dead
              ? error.withValues(alpha: .35)
              : KaserPalette.hairline,
        ),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: () async {
            final notifier = ref.read(activeProxyNotifierProvider.notifier);
            try {
              if (offer) {
                await notifier.switchToLowest(card!.mainGroup);
              } else {
                await notifier.urlTest("");
              }
            } catch (e) {
              loggy.error("Error during ${offer ? "switch to lowest" : "URL test"}: $e");
            }
          },
          // the upload speed of the proxy in use, shown on the proxy card
          onLongPress: offer || dead ? null : () => ref.read(activeProxyNotifierProvider.notifier).uploadTest(),
          borderRadius: BorderRadius.circular(18),
          child: AnimatedPadding(
            duration: const Duration(milliseconds: 350),
            curve: Curves.easeOut,
            padding: EdgeInsets.only(left: offer ? 4 : 14, right: 14),
            child: AnimatedSize(
              duration: const Duration(milliseconds: 350),
              curve: Curves.easeOut,
              child: AnimatedSwitcher(
                layoutBuilder: uniqueKeysLayout(),
                duration: const Duration(milliseconds: 300),
                transitionBuilder: (child, animation) => FadeTransition(
                  opacity: animation,
                  child: ScaleTransition(scale: Tween(begin: .94, end: 1.0).animate(animation), child: child),
                ),
                child: content,
              ),
            ),
          ),
        ),
      ),
    );

    return SizedBox(
      height: _slotHeight,
      child: Center(child: pingPill),
    );
  }
}
