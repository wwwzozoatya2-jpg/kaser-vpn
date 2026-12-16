import 'package:flutter/material.dart';
import 'package:hiddify/core/theme/app_theme.dart';
import 'package:hiddify/features/kaser/kaser_strings.dart';
import 'package:hiddify/features/route_rules/model/family_block_level.dart';
import 'package:hiddify/features/settings/data/config_option_repository.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// Kaser: the family protection level, always in sight. Shows the current level
/// and opens the picker on a tap; [prominent] wraps it in a card for the top of
/// the settings page.
///
/// The card is navy with an emerald edge rather than the old warm maroon: the level
/// is what keeps the family safe, and it should not read as a warning.
class FamilyProtectionTile extends ConsumerWidget {
  const FamilyProtectionTile({super.key, this.prominent = false});

  final bool prominent;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final strings = KaserStrings.of(context);
    final level = ref.watch(ConfigOptions.familyBlockLevel);
    final foreground = prominent ? KaserPalette.emerald : theme.colorScheme.secondary;
    final tile = ListTile(
      leading: Icon(Icons.family_restroom_rounded, color: foreground),
      title: Text(
        strings.familyProtection,
        style: prominent ? theme.textTheme.titleMedium?.copyWith(color: theme.colorScheme.onSurface) : null,
      ),
      subtitle: Text(
        '${strings.familyName(level)} · ${strings.familyDescription(level)}',
        style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
      ),
      trailing: Icon(Icons.tune_rounded, color: foreground),
      onTap: () => pickFamilyProtectionLevel(context, ref, level),
    );
    if (!prominent) return tile;
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 4, 12, 8),
      decoration: BoxDecoration(
        // emerald-tinted navy: safety, not a warning
        color: Color.alphaBlend(KaserPalette.emerald.withValues(alpha: .12), KaserPalette.surface),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: KaserPalette.emerald.withValues(alpha: .30)),
      ),
      child: tile,
    );
  }
}

/// Kaser: the level picker, one tap per level.
Future<void> pickFamilyProtectionLevel(BuildContext context, WidgetRef ref, FamilyBlockLevel current) async {
  final strings = KaserStrings.of(context);
  final picked = await showDialog<FamilyBlockLevel>(
    context: context,
    builder: (context) {
      final theme = Theme.of(context);
      return SimpleDialog(
        title: Text(strings.familyProtection),
        children: [
          for (final level in FamilyBlockLevel.values)
            ListTile(
              title: Text(strings.familyName(level)),
              subtitle: Text(strings.familyDescription(level)),
              trailing: level == current ? Icon(Icons.check_rounded, color: theme.colorScheme.secondary) : null,
              onTap: () => Navigator.of(context).pop(level),
            ),
        ],
      );
    },
  );
  if (picked != null && picked != current) {
    await ref.read(ConfigOptions.familyBlockLevel.notifier).update(picked);
  }
}
