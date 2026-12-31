import 'package:flutter/material.dart';
import 'package:gap/gap.dart';
import 'package:go_router/go_router.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/router/dialog/dialog_notifier.dart';
import 'package:hiddify/core/app_info/app_info_provider.dart';
import 'package:hiddify/core/router/go_router/helper/active_breakpoint_notifier.dart';
import 'package:hiddify/core/theme/app_theme.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/settings/notifier/config_option/config_option_notifier.dart';
import 'package:hiddify/features/settings/widget/family_protection_tile.dart';
import 'package:hiddify/features/settings/notifier/reset_tunnel/reset_tunnel_notifier.dart';
import 'package:hiddify/hiddifycore/hiddify_core_service_provider.dart';
import 'package:hiddify/utils/utils.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

enum ConfigOptionSection {
  warp,
  fragment;

  static final _warpKey = GlobalKey(debugLabel: "warp-section-key");
  static final _fragmentKey = GlobalKey(debugLabel: "fragment-section-key");

  GlobalKey get key => switch (this) {
    ConfigOptionSection.warp => _warpKey,
    ConfigOptionSection.fragment => _fragmentKey,
  };
}

class SettingsPage extends HookConsumerWidget {
  SettingsPage({super.key, String? section})
    : section = section != null ? ConfigOptionSection.values.byName(section) : null;

  final ConfigOptionSection? section;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = ref.watch(translationsProvider).requireValue;
    // final scrollController = useScrollController();

    // useMemoized(
    //   () {
    //     if (section != null) {
    //       WidgetsBinding.instance.addPostFrameCallback(
    //         (_) {
    //           final box = section!.key.currentContext?.findRenderObject() as RenderBox?;

    //           final offset = box?.localToGlobal(Offset.zero);
    //           if (offset == null) return;
    //           final height = scrollController.offset + offset.dy - MediaQueryData.fromView(View.of(context)).padding.top - kToolbarHeight;
    //           scrollController.animateTo(
    //             height,
    //             duration: const Duration(milliseconds: 500),
    //             curve: Curves.decelerate,
    //           );
    //         },
    //       );
    //     }
    //   },
    // );

    return Scaffold(
      appBar: AppBar(
        title: Text(t.pages.settings.title),
        actions: [
          MenuAnchor(
            menuChildren: <Widget>[
              SubmenuButton(
                menuChildren: <Widget>[
                  MenuItemButton(
                    onPressed: () async => await ref
                        .read(dialogNotifierProvider.notifier)
                        .showConfirmation(
                          title: t.common.msg.import.confirm,
                          message: t.dialogs.confirmation.settings.import.msg,
                        )
                        .then((shouldImport) async {
                          if (shouldImport) {
                            await ref.read(configOptionNotifierProvider.notifier).importFromClipboard();
                          }
                        }),
                    child: Text(t.pages.settings.options.import.clipboard),
                  ),
                  MenuItemButton(
                    onPressed: () async => await ref
                        .read(dialogNotifierProvider.notifier)
                        .showConfirmation(
                          title: t.common.msg.import.confirm,
                          message: t.dialogs.confirmation.settings.import.msg,
                        )
                        .then((shouldImport) async {
                          if (shouldImport) {
                            await ref.read(configOptionNotifierProvider.notifier).importFromJsonFile();
                          }
                        }),
                    child: Text(t.pages.settings.options.import.file),
                  ),
                ],
                child: Text(t.common.import),
              ),
              SubmenuButton(
                menuChildren: <Widget>[
                  MenuItemButton(
                    onPressed: () async => await ref.read(configOptionNotifierProvider.notifier).exportJsonClipboard(),
                    child: Text(t.pages.settings.options.export.anonymousToClipboard),
                  ),
                  MenuItemButton(
                    onPressed: () async => await ref.read(configOptionNotifierProvider.notifier).exportJsonFile(),
                    child: Text(t.pages.settings.options.export.anonymousToFile),
                  ),
                  const PopupMenuDivider(),
                  MenuItemButton(
                    onPressed: () async => await ref
                        .read(configOptionNotifierProvider.notifier)
                        .exportJsonClipboard(excludePrivate: false),
                    child: Text(t.pages.settings.options.export.allToClipboard),
                  ),
                  MenuItemButton(
                    onPressed: () async =>
                        await ref.read(configOptionNotifierProvider.notifier).exportJsonFile(excludePrivate: false),
                    child: Text(t.pages.settings.options.export.allToFile),
                  ),
                ],
                child: Text(t.common.export),
              ),
              const PopupMenuDivider(),
              MenuItemButton(
                child: Text(t.pages.settings.options.reset),
                onPressed: () async => await ref.read(configOptionNotifierProvider.notifier).resetOption(),
              ),
            ],
            builder: (context, controller, child) => IconButton(
              onPressed: () {
                if (controller.isOpen) {
                  controller.close();
                } else {
                  controller.open();
                }
              },
              icon: const Icon(Icons.more_vert_rounded),
            ),
          ),
          const Gap(8),
        ],
      ),
      body: ListView(
        children: [
          // Kaser: family protection first, one tap to change the level
          const FamilyProtectionTile(prominent: true),
          // Kaser: the sections are grouped cards now: what the app is, how it connects, and
          // what sits behind it. Each group is one surface with hairlines between its rows.
          _SettingsGroup(
            children: [
              ListTile(
                leading: const Icon(Icons.speed_rounded, color: KaserPalette.cyan),
                title: const Text('أدوات الشبكة'),
                subtitle: const Text(
                  'فحص عنوان الـ IP واختبار السرعة',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => ref.read(dialogNotifierProvider.notifier).showNetworkTools(),
              ),
              ListTile(
                leading: const Icon(Icons.tune_rounded, color: KaserPalette.cyan),
                title: const Text('تخصيص SSH'),
                subtitle: const Text(
                  'تعديل الوضع والبروكسي والبايلود و SNI',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: const Icon(Icons.chevron_right_rounded),
                onTap: () => ref.read(dialogNotifierProvider.notifier).showCustomSsh(),
              ),
              SettingsSection(
                title: t.pages.settings.general.title,
                icon: Icons.layers_rounded,
                namedLocation: context.namedLocation('general'),
              ),
            ],
          ),
          _SettingsGroup(
            children: [
              if (ref.watch(hasAnyProfileProvider).value ?? false)
                SettingsSection(
                  title: t.pages.settings.chain.title,
                  icon: Icons.webhook_rounded,
                  subtitle: Text(t.pages.settings.chain.subtitle),
                  namedLocation: context.namedLocation('chainOptions'),
                ),
              SettingsSection(
                title: t.pages.settings.routing.title,
                icon: Icons.route_rounded,
                namedLocation: context.namedLocation('routingOptions'),
              ),
              SettingsSection(
                title: t.pages.settings.dns.title,
                icon: Icons.dns_rounded,
                namedLocation: context.namedLocation('dnsOptions'),
              ),
              SettingsSection(
                title: t.pages.settings.inbound.title,
                icon: Icons.input_rounded,
                namedLocation: context.namedLocation('inboundOptions'),
              ),
              SettingsSection(
                title: t.pages.settings.tlsTricks.title,
                icon: Icons.content_cut_rounded,
                namedLocation: context.namedLocation('tlsTricks'),
              ),
            ],
          ),
          _SettingsGroup(
            children: [
              if ((PlatformUtils.isIOS || PlatformUtils.isMacOS) &&
                  ref.watch(hiddifyCoreServiceProvider).core.hasVpnProfile)
                ListTile(
                  title: Text(t.pages.settings.resetTunnel),
                  leading: const Icon(Icons.autorenew_rounded),
                  onTap: () async {
                    await ref.read(resetTunnelNotifierProvider.notifier).run();
                  },
                ),
              if (Breakpoint(context).isMobile()) ...[
                SettingsSection(
                  title: t.pages.logs.title,
                  icon: Icons.description_rounded,
                  namedLocation: context.namedLocation('logs'),
                ),
                SettingsSection(
                  title: t.pages.about.title,
                  icon: Icons.info_rounded,
                  // Kaser: the version lives here now, muted, instead of in the home header.
                  subtitle: Text(
                    ref.watch(appInfoProvider).valueOrNull?.presentVersion ?? '',
                    style: const TextStyle(color: KaserPalette.muted),
                  ),
                  namedLocation: context.namedLocation('about'),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }
}

/// Kaser: one rounded navy surface holding related settings rows, with a hairline between
/// them. The margin keeps the groups apart without giving each one a header.
class _SettingsGroup extends StatelessWidget {
  const _SettingsGroup({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final rows = <Widget>[];
    for (final child in children) {
      if (rows.isNotEmpty) rows.add(const Divider(height: 1));
      rows.add(child);
    }
    if (rows.isEmpty) return const SizedBox.shrink();
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 4, 12, 8),
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Theme.of(context).colorScheme.outlineVariant),
      ),
      child: Column(mainAxisSize: MainAxisSize.min, children: rows),
    );
  }
}

class SettingsSection extends HookConsumerWidget {
  const SettingsSection({
    super.key,
    required this.title,
    required this.icon,
    this.subtitle,
    required this.namedLocation,
  });

  final String title;
  final Widget? subtitle;
  final IconData icon;
  final String namedLocation;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return ListTile(
      leading: Icon(icon),
      title: Text(title),
      subtitle: subtitle,
      trailing: const Icon(Icons.chevron_right_rounded),
      onTap: () => context.go(namedLocation),
    );
  }
}
