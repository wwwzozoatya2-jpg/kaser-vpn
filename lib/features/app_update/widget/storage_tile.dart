import 'dart:io';

import 'package:flutter/material.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/notification/in_app_notification_controller.dart';
import 'package:hiddify/features/app_update/data/storage_breakdown_provider.dart';
import 'package:hiddify/features/app_update/notifier/app_updater.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// What the app keeps on disk, with the one thing worth deleting in front of the user: the
/// downloaded update files. The core log is capped by the core itself (one previous file), so it
/// is shown for information, not offered for deletion.
class StorageTile extends ConsumerWidget {
  const StorageTile({super.key});

  static String _mb(int bytes) => '${(bytes / (1024 * 1024)).toStringAsFixed(bytes < 10 * 1024 * 1024 ? 1 : 0)} MB';

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(translationsProvider).requireValue;
    final text = t.pages.settings.general;
    final breakdown = ref.watch(storageBreakdownProvider);
    final theme = Theme.of(context);
    return ListTile(
      leading: const Icon(Icons.storage_rounded),
      title: Text(text.storage),
      subtitle: switch (breakdown) {
        AsyncData(:final value) => Text(
          [
            '${text.updateFiles}: ${_mb(value.updateFiles)}',
            '${text.coreLog}: ${_mb(value.coreLog)}',
            '${text.otherFiles}: ${_mb(value.other)}',
          ].join(' · '),
          style: theme.textTheme.bodySmall,
        ),
        AsyncError() => Text(text.storageUnreadable, style: theme.textTheme.bodySmall),
        _ => const LinearProgressIndicator(minHeight: 2),
      },
      trailing: switch (breakdown) {
        AsyncData(:final value) when value.updateFiles > 0 => TextButton(
          onPressed: () async {
            await deleteDownloadedUpdates();
            ref.invalidate(storageBreakdownProvider);
            if (context.mounted) {
              ref.read(inAppNotificationControllerProvider).showSuccessToast(text.updateFilesCleared);
            }
          },
          child: Text(text.clearUpdateFiles),
        ),
        _ => null,
      },
    );
  }
}
