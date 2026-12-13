import 'package:fluentui_system_icons/fluentui_system_icons.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:gap/gap.dart';
import 'package:hiddify/core/app_info/app_info_provider.dart';
import 'package:hiddify/core/directories/directories_provider.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/model/constants.dart';
import 'package:hiddify/core/model/failures.dart';
import 'package:hiddify/core/notification/in_app_notification_controller.dart';
import 'package:hiddify/core/preferences/general_preferences.dart';
import 'package:hiddify/core/router/dialog/dialog_notifier.dart';
import 'package:hiddify/core/widget/adaptive_icon.dart';
import 'package:hiddify/features/app_update/notifier/app_update_notifier.dart';
import 'package:hiddify/features/app_update/notifier/app_update_state.dart';
import 'package:hiddify/features/app_update/notifier/app_updater.dart';
import 'package:hiddify/gen/assets.gen.dart';
import 'package:hiddify/utils/utils.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

class AboutPage extends HookConsumerWidget {
  const AboutPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(translationsProvider).requireValue;
    final appInfo = ref.watch(appInfoProvider).requireValue;
    final appUpdate = ref.watch(appUpdateNotifierProvider);

    ref.listen(appUpdateNotifierProvider, (_, next) async {
      if (!context.mounted) return;
      switch (next) {
        case AppUpdateStateAvailable(:final versionInfo) || AppUpdateStateIgnored(:final versionInfo):
          return await ref
              .read(dialogNotifierProvider.notifier)
              .showNewVersion(currentVersion: appInfo.presentVersion, newVersion: versionInfo, canIgnore: false);
        case AppUpdateStateError(:final error):
          return ref.read(inAppNotificationControllerProvider).showErrorToast(t.presentShortError(error));
        case AppUpdateStateNotAvailable():
          return ref.read(inAppNotificationControllerProvider).showSuccessToast(t.pages.about.notAvailableMsg);
      }
    });

    // the release the route test would fetch: the same one the download would use
    final testableRelease = switch (appUpdate) {
      AppUpdateStateAvailable(:final versionInfo) || AppUpdateStateIgnored(:final versionInfo) => versionInfo,
      _ => null,
    };

    final conditionalTiles = [
      if (appInfo.release.allowCustomUpdateChecker)
        ListTile(
          title: Text(t.pages.about.checkForUpdate),
          // the row says what the check found, or that it could not check: a check that never
          // answers used to leave this spinning with nothing to read
          subtitle: switch (appUpdate) {
            AppUpdateStateAvailable(:final versionInfo) ||
            AppUpdateStateIgnored(:final versionInfo) =>
              Text(t.pages.about.updateAvailable(version: versionInfo.version)),
            AppUpdateStateNotAvailable() => Text(t.pages.about.notAvailableMsg),
            AppUpdateStateError(:final error) => Text(t.presentShortError(error)),
            _ => null,
          },
          trailing: switch (appUpdate) {
            AppUpdateStateChecking() => const SizedBox(width: 24, height: 24, child: CircularProgressIndicator()),
            _ => const Icon(FluentIcons.arrow_sync_24_regular),
          },
          onTap: () async {
            if (appUpdate is AppUpdateStateChecking) return;
            await ref.read(appUpdateNotifierProvider.notifier).check();
          },
        ),
      if (appInfo.release.allowCustomUpdateChecker && testableRelease != null)
        ListTile(
          title: Text(t.pages.about.testDownload),
          subtitle: Text(t.pages.about.testDownloadMsg),
          trailing: const Icon(FluentIcons.arrow_download_24_regular),
          onTap: () async {
            final messenger = ref.read(inAppNotificationControllerProvider);
            final probe = await ref.read(appUpdaterProvider.notifier).probe(testableRelease);
            final routeText = switch (probe.route) {
              UpdateRoute.connection => t.dialogs.newVersion.viaConnection,
              UpdateRoute.direct => t.dialogs.newVersion.direct,
              UpdateRoute.unavailable => t.dialogs.newVersion.noTunnelRoute,
            };
            final cause = probe.localPortClosed ? ' · ${t.dialogs.newVersion.portClosed}' : '';
            final port = probe.port == null ? '' : ' · :${probe.port}';
            if (probe.route == UpdateRoute.unavailable) {
              messenger.showErrorToast(routeText);
              return;
            }
            if (probe.error case final error?) {
              messenger.showErrorToast('$routeText$cause$port · $error');
              return;
            }
            final mb = probe.bytes / (1024 * 1024);
            final seconds = probe.took.inMilliseconds / 1000;
            final speed = seconds > 0 ? mb / seconds : 0.0;
            messenger.showSuccessToast(
              '$routeText$cause$port · ${mb.toStringAsFixed(1)} MB · ${speed.toStringAsFixed(1)} MB/s',
            );
          },
        ),
      if (appInfo.release.allowCustomUpdateChecker)
        SwitchListTile.adaptive(
          title: Text(t.pages.about.betaUpdates),
          subtitle: Text(t.pages.about.betaUpdatesMsg),
          value: ref.watch(Preferences.betaUpdates),
          onChanged: ref.read(Preferences.betaUpdates.notifier).update,
        ),
      if (PlatformUtils.isDesktop)
        ListTile(
          title: Text(t.pages.about.openWorkingDir),
          trailing: const Icon(FluentIcons.open_folder_24_regular),
          onTap: () async {
            final path = ref.watch(appDirectoriesProvider).requireValue.workingDir.uri;
            await UriUtils.tryLaunch(path);
          },
        ),
    ];

    return Scaffold(
      appBar: AppBar(
        title: Text(t.pages.about.title),
        actions: [
          PopupMenuButton(
            icon: Icon(AdaptiveIcon(context).more),
            itemBuilder: (context) {
              return [
                PopupMenuItem(
                  child: Text(t.common.addToClipboard),
                  onTap: () {
                    Clipboard.setData(ClipboardData(text: appInfo.format()));
                  },
                ),
              ];
            },
          ),
          const Gap(8),
        ],
      ),
      body: CustomScrollView(
        slivers: [
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Image.asset('assets/images/kaser_icon.png', width: 72, height: 72),
                  const Gap(16),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(Constants.appName, style: Theme.of(context).textTheme.titleLarge),
                      const Gap(4),
                      Text("${t.common.version} ${appInfo.presentVersion}"),
                    ],
                  ),
                ],
              ),
            ),
          ),
          SliverList(
            delegate: SliverChildListDelegate([
              ...conditionalTiles,
              if (conditionalTiles.isNotEmpty) const Divider(),
              ListTile(
                title: Text(t.pages.about.reportProblem),
                subtitle: Text(t.pages.about.reportProblemMsg),
                trailing: const Icon(FluentIcons.chat_warning_24_regular),
                onTap: () async {
                  await ref.read(dialogNotifierProvider.notifier).showReportProblem();
                },
              ),
              ListTile(
                title: Text(t.pages.about.sourceCode),
                trailing: const Icon(FluentIcons.open_24_regular),
                onTap: () async {
                  await UriUtils.tryLaunch(Uri.parse(Constants.githubUrl));
                },
              ),
              ListTile(
                title: Text(t.pages.about.telegramChannel),
                trailing: const Icon(FluentIcons.open_24_regular),
                onTap: () async {
                  await UriUtils.tryLaunchAppOrWeb(
                    Uri.parse(Constants.telegramChannelAppUrl),
                    Uri.parse(Constants.telegramChannelUrl),
                  );
                },
              ),
              ListTile(
                title: Text(t.pages.about.termsAndConditions),
                trailing: const Icon(FluentIcons.open_24_regular),
                onTap: () async {
                  await UriUtils.tryLaunch(Uri.parse(Constants.termsAndConditionsUrl));
                },
              ),
              ListTile(
                title: Text(t.pages.about.privacyPolicy),
                trailing: const Icon(FluentIcons.open_24_regular),
                onTap: () async {
                  await UriUtils.tryLaunch(Uri.parse(Constants.privacyPolicyUrl));
                },
              ),
            ]),
          ),
        ],
      ),
    );
  }
}
