import 'package:flutter/material.dart';
import 'package:gap/gap.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/stats/notifier/stats_notifier.dart';
import 'package:hiddify/utils/number_formatters.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// Live speed and this connection's data, shown under the connect button while connected.
class KaserTrafficRow extends ConsumerWidget {
  const KaserTrafficRow({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final running = ref.watch(serviceRunningProvider);
    final (up, down, upTotal, downTotal) = ref.watch(
      statsNotifierProvider.select((stats) {
        final s = stats.asData?.value;
        return s == null
            ? (0, 0, 0, 0)
            : (s.uplink.toInt(), s.downlink.toInt(), s.uplinkTotal.toInt(), s.downlinkTotal.toInt());
      }),
    );

    if (!running) return const SliverToBoxAdapter(child: SizedBox.shrink());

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
                    cell(Icons.arrow_downward_rounded, Colors.lightGreen, downTotal.size(), 'إجمالي التحميل'),
                    cell(Icons.arrow_upward_rounded, Colors.lightBlue, upTotal.size(), 'إجمالي الرفع'),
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
