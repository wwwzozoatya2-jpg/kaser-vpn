import 'package:flutter/material.dart';
import 'package:hiddify/features/route_rules/model/family_block_level.dart';
import 'package:hiddify/features/settings/data/config_option_repository.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// Kaser: the family protection level, always in sight. Shows the current level
/// and opens the picker on a tap; [prominent] wraps it in a tinted card for the
/// top of the settings page. Arabic, like the rest of the Kaser interface.
class FamilyProtectionTile extends ConsumerWidget {
  const FamilyProtectionTile({super.key, this.prominent = false});

  final bool prominent;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final level = ref.watch(ConfigOptions.familyBlockLevel);
    final foreground = prominent ? theme.colorScheme.onPrimaryContainer : theme.colorScheme.primary;
    final tile = ListTile(
      leading: Icon(Icons.family_restroom_rounded, color: foreground),
      title: Text('حماية العائلة', style: prominent ? theme.textTheme.titleMedium?.copyWith(color: foreground) : null),
      subtitle: Text(
        '${level.presentName} · ${level.description}',
        style: prominent ? TextStyle(color: foreground.withValues(alpha: 0.8)) : null,
      ),
      trailing: Icon(Icons.tune_rounded, color: foreground),
      onTap: () => pickFamilyProtectionLevel(context, ref, level),
    );
    if (!prominent) return tile;
    return Card(
      margin: const EdgeInsets.fromLTRB(12, 4, 12, 8),
      color: theme.colorScheme.primaryContainer,
      child: tile,
    );
  }
}

/// Kaser: the level picker, one tap per level.
Future<void> pickFamilyProtectionLevel(BuildContext context, WidgetRef ref, FamilyBlockLevel current) async {
  final picked = await showDialog<FamilyBlockLevel>(
    context: context,
    builder: (context) {
      final theme = Theme.of(context);
      return SimpleDialog(
        title: const Text('حماية العائلة'),
        children: [
          for (final level in FamilyBlockLevel.values)
            ListTile(
              title: Text(level.presentName),
              subtitle: Text(level.description),
              trailing: level == current ? Icon(Icons.check_rounded, color: theme.colorScheme.primary) : null,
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
