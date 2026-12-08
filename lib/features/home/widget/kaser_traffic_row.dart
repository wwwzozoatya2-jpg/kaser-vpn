import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:gap/gap.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/stats/notifier/stats_notifier.dart';
import 'package:hiddify/utils/number_formatters.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// Running total of everything used through the app, across connections.
const _totalKey = "kaser.traffic-total";

/// Live speed and data used, shown under the connect button while connected.
class KaserTrafficRow extends HookConsumerWidget {
  const KaserTrafficRow({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final running = ref.watch(serviceRunningProvider);
    final prefs = ref.watch(sharedPreferencesProvider).value;
    final (up, down, upTotal, downTotal) = ref.watch(
      statsNotifierProvider.select((stats) {
        final s = stats.asData?.value;
        return s == null
            ? (0, 0, 0, 0)
            : (s.uplink.toInt(), s.downlink.toInt(), s.uplinkTotal.toInt(), s.downlinkTotal.toInt());
      }),
    );
    final session = up == 0 && down == 0 && upTotal == 0 && downTotal == 0 ? 0 : upTotal + downTotal;
    final base = useState<int?>(null);
    final lastWrite = useRef(DateTime.fromMillisecondsSinceEpoch(0));
    final latest = useRef(0);
    latest.value = session;

    // the saved total from before this connection, read once
    useEffect(() {
      if (prefs != null && base.value == null) {
        Future.microtask(() => base.value = prefs.getInt(_totalKey) ?? 0);
      }
      return null;
    }, [prefs != null]);

    // keep the saved total up to date, at most every ten seconds, and once more on the way out
    useEffect(() {
      final b = base.value;
      if (prefs != null && b != null && DateTime.now().difference(lastWrite.value).inSeconds >= 10) {
        lastWrite.value = DateTime.now();
        prefs.setInt(_totalKey, b + session);
      }
      return null;
    }, [session, base.value]);
    useEffect(() {
      return () {
        final b = base.value;
        if (prefs != null && b != null) prefs.setInt(_totalKey, b + latest.value);
      };
    }, [prefs != null, base.value]);

    if (!running) return const SliverToBoxAdapter(child: SizedBox.shrink());

    final total = (base.value ?? 0) + session;
    final muted = theme.colorScheme.onSurfaceVariant;

    Widget cell(IconData icon, Color color, String value, String label) => Expanded(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 14, color: color),
              const Gap(4),
              Flexible(
                child: Text(
                  value,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
            ],
          ),
          const Gap(2),
          Text(label, style: theme.textTheme.labelSmall?.copyWith(color: muted)),
        ],
      ),
    );

    return SliverToBoxAdapter(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        child: Card(
          margin: EdgeInsets.zero,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    cell(Icons.arrow_downward_rounded, Colors.lightGreen, down.speed(), 'تحميل الآن'),
                    cell(Icons.arrow_upward_rounded, Colors.lightBlue, up.speed(), 'رفع الآن'),
                  ],
                ),
                const Gap(10),
                Row(
                  children: [
                    cell(Icons.data_usage_rounded, theme.colorScheme.primary, session.size(), 'هذه الجلسة'),
                    cell(Icons.storage_rounded, theme.colorScheme.primary, total.size(), 'الإجمالي'),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
