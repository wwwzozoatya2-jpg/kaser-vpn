import 'dart:io';

import 'package:hiddify/core/directories/directories_provider.dart';
import 'package:hiddify/features/app_update/notifier/app_updater.dart';
import 'package:hiddify/features/settings/data/config_option_repository.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hiddify/hiddifycore/hiddify_core_service_provider.dart';
import 'package:hiddify/singbox/model/core_status.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// What the app keeps on disk: the update files, the core's log and everything else. Read again
/// after anything is deleted, so the numbers the user sees are the ones on disk.
final storageBreakdownProvider = FutureProvider.autoDispose<StorageBreakdown>((ref) async {
  final directories = ref.watch(appDirectoriesProvider).requireValue;
  return readStorageBreakdown(directories.workingDir);
});
