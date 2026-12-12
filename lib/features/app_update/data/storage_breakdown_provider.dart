import 'package:hiddify/core/directories/directories_provider.dart';
import 'package:hiddify/features/app_update/notifier/app_updater.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// What the app keeps on disk: the update files, the core's log and everything else. Read again
/// after anything is deleted, so the numbers the user sees are the ones on disk.
final storageBreakdownProvider = FutureProvider.autoDispose<StorageBreakdown>((ref) {
  final directories = ref.watch(appDirectoriesProvider).requireValue;
  return readStorageBreakdown(directories.workingDir);
});
