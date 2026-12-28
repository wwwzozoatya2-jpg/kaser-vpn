import 'package:flutter/material.dart';
import 'package:hiddify/core/router/dialog/dialog_notifier.dart';
import 'package:hiddify/features/kaser/kaser_lan_proxy.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

class LanSharingPreferenceWidget extends ConsumerWidget {
  const LanSharingPreferenceWidget({super.key, this.showLeading = true});

  /// Whether to show the leading icon of the [ListTile].
  ///
  /// Hidden when the widget is embedded in the quick settings modal, where it is titled Connection
  /// sharing.
  final bool showLeading;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isAr = Localizations.localeOf(context).languageCode == 'ar';
    final status = ref.watch(kaserLanProxyProvider);
    final controller = ref.read(kaserLanProxyProvider.notifier);
    final title = isAr ? 'مشاركة الإنترنت (Proxy)' : 'Share Internet (Proxy)';
    final subtitle = status.running
        ? (isAr
              ? 'يعمل على منفذ ${status.port} · بدون كلمة سر · ${status.connectedDevices.length} جهاز'
              : 'Running on port ${status.port} · Auth: None · ${status.connectedDevices.length} devices')
        : (isAr
              ? 'HTTP / HTTPS / SOCKS5 · منفذ ${status.port} · بدون كلمة سر'
              : 'HTTP / HTTPS / SOCKS5 · Port ${status.port} · Auth: None');

    return ListTile(
      leading: showLeading ? const Icon(Icons.wifi_tethering_rounded, size: 28) : null,
      title: Text(title),
      subtitle: Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis),
      // Tapping the row opens the Every Proxy-style sheet; the switch toggles instantly without VPN restart.
      onTap: () => ref.read(dialogNotifierProvider.notifier).showLanSharingQr(),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton.filledTonal(
            tooltip: isAr ? 'فتح تفاصيل البروكسي' : 'Open proxy details',
            onPressed: () => ref.read(dialogNotifierProvider.notifier).showLanSharingQr(),
            icon: const Icon(Icons.tune_rounded, size: 20),
          ),
          const SizedBox(width: 6),
          Switch.adaptive(
            value: status.running,
            onChanged: (value) => controller.toggle(value),
          ),
        ],
      ),
    );
  }
}
