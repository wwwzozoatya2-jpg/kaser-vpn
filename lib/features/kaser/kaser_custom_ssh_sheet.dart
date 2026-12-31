import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:gap/gap.dart';
import 'package:hiddify/core/directories/directories_provider.dart';
import 'package:hiddify/core/notification/in_app_notification_controller.dart';
import 'package:hiddify/core/theme/app_theme.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/kaser/kaser_ssh.dart';
import 'package:hiddify/features/kaser/kaser_ssh_injector.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// Quick payload tokens offered as one-tap insert chips in «تخصيص SSH».
const List<String> _kPayloadChips = <String>[
  '[crlf]',
  '[host]',
  '[ua]',
  '[split]',
  '[delay_split]',
  '[protocol]',
  '[host_port]',
];

/// The 4 user-selectable SSH tunnel modes in «تخصيص SSH».
const List<(KaserSshMode, String, String)> _kModeChoices = <(KaserSshMode, String, String)>[
  (KaserSshMode.proxyPayload, 'بروكسي + بايلود', 'HTTP Proxy'),
  (KaserSshMode.tlsSni, 'SSL / SNI فقط', 'TLS SNI'),
  (KaserSshMode.tlsPayload, 'SSL + بايلود', 'TLS Payload'),
  (KaserSshMode.direct, 'مباشر', 'Direct SSH'),
];

/// Opens the Arabic RTL **«تخصيص SSH»** sheet (or centered dialog on wide/TV/desktop screens).
///
/// Only ever reads [KaserSshCustomView] — never displays, hints, or logs server host, port,
/// credentials, private keys, or proxy auth.
Future<void> showKaserCustomSshSheet(
  BuildContext context, {
  String? initialServerKey,
}) {
  final wide = MediaQuery.sizeOf(context).width >= 600;
  if (wide) {
    return showDialog<void>(
      context: context,
      builder: (_) => Dialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 540, maxHeight: 800),
          child: KaserCustomSshSheet(
            initialServerKey: initialServerKey,
            isDialog: true,
          ),
        ),
      ),
    );
  }
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    backgroundColor: Theme.of(context).colorScheme.surface,
    builder: (_) => DraggableScrollableSheet(
      initialChildSize: 0.88,
      minChildSize: 0.55,
      maxChildSize: 0.96,
      expand: false,
      builder: (_, scrollController) => KaserCustomSshSheet(
        initialServerKey: initialServerKey,
        scrollController: scrollController,
      ),
    ),
  );
}

/// Arabic RTL **«تخصيص SSH»** sheet allowing users to customize non-secret SSH transport settings
/// (`mode`, `proxyHost`, `proxyPort`, `payload`, `sni`) for servers with `allowCustom == true`.
class KaserCustomSshSheet extends HookConsumerWidget {
  const KaserCustomSshSheet({
    super.key,
    this.initialServerKey,
    this.scrollController,
    this.isDialog = false,
  });

  final String? initialServerKey;
  final ScrollController? scrollController;
  final bool isDialog;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final isMounted = useIsMounted();

    final loading = useState<bool>(true);
    final saving = useState<bool>(false);
    final loadError = useState<String?>(null);
    final validationError = useState<String?>(null);
    final workingDir = useState<String?>(null);
    final views = useState<List<KaserSshCustomView>>(const <KaserSshCustomView>[]);
    final selectedKey = useState<String?>(null);

    final mode = useState<KaserSshMode>(KaserSshMode.proxyPayload);
    final proxyHostController = useTextEditingController();
    final proxyPortController = useTextEditingController();
    final sniController = useTextEditingController();
    final payloadController = useTextEditingController();

    void applyViewToForm(KaserSshCustomView view) {
      mode.value = switch (view.mode) {
        KaserSshMode.directPayload => KaserSshMode.proxyPayload,
        _ => view.mode,
      };
      proxyHostController.text = view.proxyHost;
      proxyPortController.text = view.proxyPort > 0 ? '${view.proxyPort}' : '';
      sniController.text = view.sni;
      payloadController.text = view.payload;
      validationError.value = null;
    }

    KaserSshCustomView? currentView() {
      final key = selectedKey.value;
      if (key == null) return null;
      for (final v in views.value) {
        if (v.key == key) return v;
      }
      return null;
    }

    Future<void> loadViews({String? preferKey}) async {
      loading.value = true;
      loadError.value = null;
      try {
        final dirs = await ref.read(appDirectoriesProvider.future);
        final dir = dirs.workingDir.path;
        final all = await kaserListCustomSshViews(dir);
        final customizable = all.where((v) => v.allowCustom).toList(growable: false);
        if (!isMounted()) return;
        workingDir.value = dir;
        views.value = customizable;

        if (customizable.isEmpty) {
          selectedKey.value = null;
          return;
        }

        final targetNorm = preferKey != null && preferKey.trim().isNotEmpty
            ? kaserSshOverrideKey(preferKey)
            : null;
        KaserSshCustomView? chosen;
        if (targetNorm != null) {
          for (final v in customizable) {
            if (v.key == targetNorm) {
              chosen = v;
              break;
            }
          }
        }
        chosen ??= initialServerKey == null ? customizable.first : null;
        selectedKey.value = chosen?.key;
        if (chosen != null) applyViewToForm(chosen);
      } catch (_) {
        if (!isMounted()) return;
        loadError.value = 'تعذّر تحميل قائمة سيرفرات SSH القابلة للتخصيص.';
      } finally {
        if (isMounted()) loading.value = false;
      }
    }

    useEffect(() {
      Future.microtask(() => loadViews(preferKey: initialServerKey));
      return null;
    }, const []);

    Future<void> reloadDesktopInjectorIfRunning(String dir) async {
      if (!Platform.isAndroid && KaserSshInjector.instance.isRunning) {
        await KaserSshInjector.instance.reloadFromStore(dir);
      }
    }

    Future<void> onSave() async {
      final dir = workingDir.value;
      final view = currentView();
      if (dir == null || view == null || saving.value) return;

      final chosenMode = mode.value;
      final proxyHost = proxyHostController.text.trim();
      final proxyPortText = proxyPortController.text.trim();
      final sni = sniController.text.trim();
      final payload = payloadController.text;

      var parsedPort = 0;
      if (chosenMode == KaserSshMode.proxyPayload) {
        if (proxyHost.isEmpty) {
          validationError.value = 'يرجى إدخال عنوان البروكسي.';
          return;
        }
        parsedPort = int.tryParse(proxyPortText) ?? 0;
        if (parsedPort < 1 || parsedPort > 65535) {
          validationError.value = 'يرجى إدخال بورت بروكسي صحيح بين 1 و 65535.';
          return;
        }
      }

      validationError.value = null;
      saving.value = true;
      try {
        final override = KaserSshOverride(
          mode: chosenMode,
          proxyHost: chosenMode == KaserSshMode.proxyPayload ? proxyHost : '',
          proxyPort: chosenMode == KaserSshMode.proxyPayload ? parsedPort : 0,
          sni: (chosenMode == KaserSshMode.tlsSni || chosenMode == KaserSshMode.tlsPayload) ? sni : '',
          payload: (chosenMode == KaserSshMode.proxyPayload || chosenMode == KaserSshMode.tlsPayload)
              ? payload
              : '',
        );
        await kaserSaveSshOverride(dir, view.key, override);
        await reloadDesktopInjectorIfRunning(dir);
        if (!isMounted()) return;
        final vpnRunning = ref.read(serviceRunningProvider);
        ref.read(inAppNotificationControllerProvider).showSuccessToast(
              vpnRunning
                  ? 'تم الحفظ — أعد الاتصال لتطبيق التعديلات'
                  : 'تم حفظ التخصيص وتطبيقه ✓',
            );
        Navigator.of(context).maybePop();
      } catch (_) {
        if (!isMounted()) return;
        validationError.value = 'تعذّر حفظ التخصيص. حاول مرة أخرى.';
      } finally {
        if (isMounted()) saving.value = false;
      }
    }

    Future<void> onReset() async {
      final dir = workingDir.value;
      final view = currentView();
      if (dir == null || view == null || saving.value) return;

      saving.value = true;
      validationError.value = null;
      try {
        await kaserResetSshOverride(dir, view.key);
        await reloadDesktopInjectorIfRunning(dir);
        final all = await kaserListCustomSshViews(dir);
        final customizable = all.where((v) => v.allowCustom).toList(growable: false);
        if (!isMounted()) return;
        views.value = customizable;
        for (final v in customizable) {
          if (v.key == view.key) {
            applyViewToForm(v);
            break;
          }
        }
        final vpnRunning = ref.read(serviceRunningProvider);
        ref.read(inAppNotificationControllerProvider).showSuccessToast(
              vpnRunning
                  ? 'تمت استعادة الإعدادات الافتراضية — أعد الاتصال لتطبيق التعديلات'
                  : 'تمت استعادة الإعدادات الافتراضية',
            );
      } catch (_) {
        if (!isMounted()) return;
        validationError.value = 'تعذّر استعادة الإعدادات الافتراضية.';
      } finally {
        if (isMounted()) saving.value = false;
      }
    }

    void insertChip(String token) {
      final value = payloadController.value;
      final text = value.text;
      final sel = value.selection;
      if (!sel.isValid || sel.start < 0 || sel.end < 0) {
        final nextText = '$text$token';
        payloadController.value = TextEditingValue(
          text: nextText,
          selection: TextSelection.collapsed(offset: nextText.length),
        );
        return;
      }
      final nextText = text.replaceRange(sel.start, sel.end, token);
      final nextOffset = sel.start + token.length;
      payloadController.value = TextEditingValue(
        text: nextText,
        selection: TextSelection.collapsed(offset: nextOffset),
      );
    }

    final activeView = currentView();
    final showProxyFields = mode.value == KaserSshMode.proxyPayload;
    final showSniField = mode.value == KaserSshMode.tlsSni || mode.value == KaserSshMode.tlsPayload;
    final showPayloadField = mode.value == KaserSshMode.proxyPayload || mode.value == KaserSshMode.tlsPayload;
    final isLockedDirectOpen = initialServerKey != null && !loading.value && activeView == null && loadError.value == null;

    return Directionality(
      textDirection: TextDirection.rtl,
      child: Material(
        color: theme.colorScheme.surface,
        child: Column(
          children: [
            // ── Header ───────────────────────────────────────────────────────
            Padding(
              padding: EdgeInsetsDirectional.fromSTEB(20, isDialog ? 16 : 4, 12, 10),
              child: Row(
                children: [
                  const Icon(Icons.tune_rounded, color: KaserPalette.cyan, size: 24),
                  const Gap(10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                'تخصيص SSH',
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                              ),
                            ),
                            if (activeView != null && activeView.hasCustomOverride) ...[
                              const Gap(8),
                              const _CustomBadge(),
                            ],
                          ],
                        ),
                        const Gap(2),
                        Text(
                          activeView != null && initialServerKey != null
                              ? activeView.name
                              : 'تعديل الوضع والبروكسي والبايلود و SNI',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: 'إغلاق',
                    onPressed: () => Navigator.of(context).maybePop(),
                    icon: const Icon(Icons.close_rounded),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            // ── Body ─────────────────────────────────────────────────────────
            Expanded(
              child: loading.value
                  ? const Center(child: CircularProgressIndicator())
                  : loadError.value != null
                  ? _EmptyOrErrorView(
                      icon: Icons.error_outline_rounded,
                      color: theme.colorScheme.error,
                      message: loadError.value!,
                      actionLabel: 'إعادة المحاولة',
                      onAction: () => loadViews(preferKey: initialServerKey),
                    )
                  : views.value.isEmpty || isLockedDirectOpen
                  ? _EmptyOrErrorView(
                      icon: Icons.lock_outline_rounded,
                      color: KaserPalette.muted,
                      message: isLockedDirectOpen
                          ? 'هذا السيرفر غير متاح للتخصيص حالياً.'
                          : 'لا توجد سيرفرات SSH قابلة للتخصيص حالياً.',
                    )
                  : ListView(
                      controller: scrollController,
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
                      children: [
                        // Security / Lock notice
                        const _LockNoticeBanner(),
                        const Gap(12),
                        // Server selector (when opened from menu without initialServerKey)
                        if (initialServerKey == null) ...[
                          _SectionCard(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'السيرفر',
                                  style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                                ),
                                const Gap(8),
                                InputDecorator(
                                  decoration: const InputDecoration(
                                    isDense: true,
                                    border: OutlineInputBorder(),
                                    contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                                  ),
                                  child: DropdownButtonHideUnderline(
                                    child: DropdownButton<String>(
                                      value: activeView?.key,
                                      isExpanded: true,
                                      isDense: true,
                                      items: [
                                        for (final v in views.value)
                                          DropdownMenuItem<String>(
                                            value: v.key,
                                            child: Row(
                                              children: [
                                                Expanded(
                                                  child: Text(
                                                    v.name,
                                                    maxLines: 1,
                                                    overflow: TextOverflow.ellipsis,
                                                  ),
                                                ),
                                                if (v.hasCustomOverride) ...[
                                                  const Gap(6),
                                                  const _CustomBadge(),
                                                ],
                                              ],
                                            ),
                                          ),
                                      ],
                                      onChanged: saving.value
                                          ? null
                                          : (nextKey) {
                                              if (nextKey == null) return;
                                              selectedKey.value = nextKey;
                                              for (final v in views.value) {
                                                if (v.key == nextKey) {
                                                  applyViewToForm(v);
                                                  break;
                                                }
                                              }
                                            },
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const Gap(12),
                        ],
                        // Mode selector
                        _SectionCard(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  const Icon(Icons.alt_route_rounded, color: KaserPalette.cyan, size: 18),
                                  const Gap(8),
                                  Text(
                                    'وضع الاتصال',
                                    style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                                  ),
                                ],
                              ),
                              const Gap(10),
                              Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                children: [
                                  for (final (m, label, sub) in _kModeChoices)
                                    _ModeChip(
                                      label: label,
                                      subtitle: sub,
                                      selected: mode.value == m,
                                      onTap: saving.value
                                          ? null
                                          : () {
                                              mode.value = m;
                                              validationError.value = null;
                                            },
                                    ),
                                ],
                              ),
                            ],
                          ),
                        ),
                        // Proxy Host & Port (proxy_payload)
                        if (showProxyFields) ...[
                          const Gap(12),
                          _SectionCard(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    const Icon(Icons.hub_rounded, color: KaserPalette.emerald, size: 18),
                                    const Gap(8),
                                    Text(
                                      'إعدادات البروكسي',
                                      style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                                    ),
                                  ],
                                ),
                                const Gap(10),
                                Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Expanded(
                                      flex: 3,
                                      child: TextField(
                                        controller: proxyHostController,
                                        textDirection: TextDirection.ltr,
                                        keyboardType: TextInputType.url,
                                        enabled: !saving.value,
                                        decoration: const InputDecoration(
                                          labelText: 'عنوان البروكسي',
                                          hintText: 'proxy.example.com',
                                          border: OutlineInputBorder(),
                                          isDense: true,
                                        ),
                                      ),
                                    ),
                                    const Gap(10),
                                    Expanded(
                                      flex: 2,
                                      child: TextField(
                                        controller: proxyPortController,
                                        textDirection: TextDirection.ltr,
                                        keyboardType: TextInputType.number,
                                        enabled: !saving.value,
                                        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                                        decoration: const InputDecoration(
                                          labelText: 'البورت',
                                          hintText: '8080',
                                          border: OutlineInputBorder(),
                                          isDense: true,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ],
                        // SNI (ssl / ssl_payload)
                        if (showSniField) ...[
                          const Gap(12),
                          _SectionCard(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    const Icon(Icons.security_rounded, color: KaserPalette.emerald, size: 18),
                                    const Gap(8),
                                    Text(
                                      'إعدادات SSL / SNI',
                                      style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                                    ),
                                  ],
                                ),
                                const Gap(10),
                                TextField(
                                  controller: sniController,
                                  textDirection: TextDirection.ltr,
                                  keyboardType: TextInputType.url,
                                  enabled: !saving.value,
                                  decoration: const InputDecoration(
                                    labelText: 'SNI',
                                    hintText: 'example.com',
                                    border: OutlineInputBorder(),
                                    isDense: true,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                        // Payload (proxy_payload / ssl_payload)
                        if (showPayloadField) ...[
                          const Gap(12),
                          _SectionCard(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    const Icon(Icons.code_rounded, color: KaserPalette.cyan, size: 18),
                                    const Gap(8),
                                    Text(
                                      'البايلود (Payload)',
                                      style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                                    ),
                                  ],
                                ),
                                const Gap(8),
                                Wrap(
                                  spacing: 6,
                                  runSpacing: 6,
                                  children: [
                                    for (final token in _kPayloadChips)
                                      ActionChip(
                                        label: Text(
                                          token,
                                          textDirection: TextDirection.ltr,
                                          style: const TextStyle(fontSize: 12),
                                        ),
                                        visualDensity: VisualDensity.compact,
                                        onPressed: saving.value ? null : () => insertChip(token),
                                      ),
                                  ],
                                ),
                                const Gap(10),
                                Directionality(
                                  textDirection: TextDirection.ltr,
                                  child: TextField(
                                    controller: payloadController,
                                    enabled: !saving.value,
                                    minLines: 4,
                                    maxLines: 8,
                                    style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
                                    decoration: const InputDecoration(
                                      hintText: 'GET / HTTP/1.1[crlf]Host: [host][crlf][crlf]',
                                      border: OutlineInputBorder(),
                                      alignLabelWithHint: true,
                                    ),
                                  ),
                                ),
                                const Gap(8),
                                Text(
                                  'تتم إضافة ترويسات WebSocket تلقائياً عند الحاجة.',
                                  style: theme.textTheme.labelSmall?.copyWith(
                                    color: theme.colorScheme.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                        if (validationError.value != null) ...[
                          const Gap(12),
                          Container(
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: theme.colorScheme.error.withValues(alpha: 0.12),
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(color: theme.colorScheme.error.withValues(alpha: 0.4)),
                            ),
                            child: Row(
                              children: [
                                Icon(Icons.error_outline_rounded, color: theme.colorScheme.error, size: 18),
                                const Gap(8),
                                Expanded(
                                  child: Text(
                                    validationError.value!,
                                    style: theme.textTheme.bodySmall,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                        const Gap(16),
                        FilledButton.icon(
                          onPressed: saving.value ? null : onSave,
                          icon: saving.value
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(strokeWidth: 2),
                                )
                              : const Icon(Icons.check_rounded, size: 20),
                          label: const Text('حفظ وتطبيق'),
                        ),
                        const Gap(8),
                        OutlinedButton.icon(
                          onPressed: (saving.value || activeView == null || !activeView.hasCustomOverride)
                              ? null
                              : onReset,
                          icon: const Icon(Icons.restore_rounded, size: 18),
                          label: const Text('استعادة الإعدادات الافتراضية'),
                        ),
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SectionCard extends StatelessWidget {
  const _SectionCard({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: isDark ? KaserPalette.surfaceHigh : theme.colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: theme.colorScheme.outlineVariant),
      ),
      child: child,
    );
  }
}

class _LockNoticeBanner extends StatelessWidget {
  const _LockNoticeBanner();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: KaserPalette.emerald.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: KaserPalette.emerald.withValues(alpha: 0.35)),
      ),
      child: Row(
        children: [
          const Icon(Icons.lock_rounded, color: KaserPalette.emerald, size: 18),
          const Gap(8),
          Expanded(
            child: Text(
              'بيانات السيرفر الأساسية محمية ومقفولة',
              style: theme.textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }
}

class _CustomBadge extends StatelessWidget {
  const _CustomBadge();

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: KaserPalette.cyan.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: KaserPalette.cyan.withValues(alpha: 0.45)),
      ),
      child: const Text(
        'مخصّص',
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w700,
          color: KaserPalette.cyan,
        ),
      ),
    );
  }
}

class _ModeChip extends StatelessWidget {
  const _ModeChip({
    required this.label,
    required this.subtitle,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final String subtitle;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final borderColor = selected ? KaserPalette.cyan : theme.colorScheme.outlineVariant;
    final bgColor = selected
        ? KaserPalette.cyan.withValues(alpha: 0.15)
        : theme.colorScheme.surface.withValues(alpha: 0.65);

    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: Container(
        constraints: const BoxConstraints(minWidth: 132),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
        decoration: BoxDecoration(
          color: bgColor,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: borderColor, width: selected ? 1.4 : 1),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              label,
              style: theme.textTheme.labelMedium?.copyWith(
                fontWeight: FontWeight.w700,
                color: selected ? KaserPalette.cyan : theme.colorScheme.onSurface,
              ),
            ),
            const Gap(2),
            Text(
              subtitle,
              textDirection: TextDirection.ltr,
              style: theme.textTheme.labelSmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _EmptyOrErrorView extends StatelessWidget {
  const _EmptyOrErrorView({
    required this.icon,
    required this.color,
    required this.message,
    this.actionLabel,
    this.onAction,
  });

  final IconData icon;
  final Color color;
  final String message;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 40, color: color),
            const Gap(12),
            Text(
              message,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            if (actionLabel != null && onAction != null) ...[
              const Gap(12),
              FilledButton.tonal(
                onPressed: onAction,
                child: Text(actionLabel!),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
