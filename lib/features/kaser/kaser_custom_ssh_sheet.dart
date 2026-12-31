import 'dart:io';

import 'package:flutter/material.dart';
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

/// Opens the Arabic RTL **«تخصيص SSH»** sheet (or centered dialog on wide/TV/desktop screens).
///
/// Open Custom-style setup with a master toggle, 3 independent checkboxes (Proxy / Payload / SNI),
/// and a smart proxy paste box (`host:port` or `host:port@user:pass`).
/// Only ever reads [KaserSshCustomView] — never displays, hints, or logs server host, port,
/// SSL port, credentials, private keys, or base proxy auth.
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
          constraints: const BoxConstraints(maxWidth: 540, maxHeight: 820),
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
      initialChildSize: 0.9,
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
/// (`mode`, `proxyHost`, `proxyPort`, optional pasted proxy auth, `payload`, `sni`) for servers
/// where `allowCustom == true`.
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

    // Master toggle: Custom Setup ON/OFF
    final customEnabled = useState<bool>(false);
    // 3 independent Open Custom-style checkboxes
    final useProxy = useState<bool>(false);
    final usePayload = useState<bool>(false);
    final useSni = useState<bool>(false);

    final proxyController = useTextEditingController();
    final sniController = useTextEditingController();
    final payloadController = useTextEditingController();
    useListenable(proxyController);

    void applyViewToForm(KaserSshCustomView view) {
      final hasProxy = view.proxyHost.trim().isNotEmpty && view.proxyPort > 0;
      final flags = kaserFlagsFromMode(view.mode, hasProxy: hasProxy);
      customEnabled.value = view.hasCustomOverride;
      useProxy.value = flags.useProxy;
      usePayload.value = flags.usePayload;
      useSni.value = flags.useSni;
      proxyController.text = hasProxy
          ? '${view.proxyHost.trim()}:${view.proxyPort}'
          : view.proxyHost.trim();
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

    void showSavedToast({required bool wasReset}) {
      final vpnRunning = ref.read(serviceRunningProvider);
      final message = wasReset
          ? (vpnRunning
                ? 'تمت استعادة الإعدادات الافتراضية — أعد الاتصال لتطبيق التعديلات'
                : 'تمت استعادة الإعدادات الافتراضية')
          : (vpnRunning
                ? 'تم الحفظ — أعد الاتصال لتطبيق التعديلات'
                : 'تم حفظ التخصيص وتطبيقه ✓');
      ref.read(inAppNotificationControllerProvider).showSuccessToast(message);
    }

    Future<void> onReset({bool closeAfter = false}) async {
      final dir = workingDir.value;
      final view = currentView();
      if (dir == null || view == null || saving.value) return;

      saving.value = true;
      validationError.value = null;
      try {
        await kaserResetSshOverride(dir, view.key);
        await reloadDesktopInjectorIfRunning(dir);
        if (!isMounted()) return;
        showSavedToast(wasReset: true);
        if (closeAfter) {
          Navigator.of(context).maybePop();
          return;
        }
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
      } catch (_) {
        if (!isMounted()) return;
        validationError.value = 'تعذّر استعادة الإعدادات الافتراضية.';
      } finally {
        if (isMounted()) saving.value = false;
      }
    }

    Future<void> onSave() async {
      final dir = workingDir.value;
      final view = currentView();
      if (dir == null || view == null || saving.value) return;

      // Turning Custom Setup OFF + tapping Save restores original panel defaults in one tap.
      if (!customEnabled.value) {
        if (!view.hasCustomOverride) {
          Navigator.of(context).maybePop();
          return;
        }
        await onReset(closeAfter: true);
        return;
      }

      final proxyEnabled = useProxy.value;
      final payloadEnabled = usePayload.value;
      final sniEnabled = useSni.value;
      final resolvedMode = kaserModeFromFlags(
        useProxy: proxyEnabled,
        usePayload: payloadEnabled,
        useSni: sniEnabled,
      );

      var pHost = '';
      var pPort = 0;
      String? pUser;
      String? pPass;

      // Validate proxy input ONLY when the Proxy checkbox is checked.
      if (proxyEnabled) {
        final rawProxy = proxyController.text.trim();
        final spec = kaserParseProxySpec(rawProxy);
        if (spec == null || spec.host.isEmpty || spec.port < 1 || spec.port > 65535) {
          validationError.value =
              'أدخل البروكسي بصيغة host:port أو host:port@user:pass (البورت بين 1 و 65535).';
          return;
        }
        pHost = spec.host;
        pPort = spec.port;
        // Only override credentials when the user explicitly pasted "@user:pass".
        if (rawProxy.contains('@') && spec.user.isNotEmpty) {
          pUser = spec.user;
          pPass = spec.pass;
        }
      }

      final sniValue = sniEnabled ? sniController.text.trim() : '';
      final payloadValue = payloadEnabled ? payloadController.text : '';

      validationError.value = null;
      saving.value = true;
      try {
        final override = KaserSshOverride(
          mode: resolvedMode,
          proxyHost: pHost,
          proxyPort: pPort,
          proxyUser: pUser,
          proxyPass: pPass,
          sni: sniValue,
          payload: payloadValue,
        );
        await kaserSaveSshOverride(dir, view.key, override);
        await reloadDesktopInjectorIfRunning(dir);
        if (!isMounted()) return;
        showSavedToast(wasReset: false);
        Navigator.of(context).maybePop();
      } catch (_) {
        if (!isMounted()) return;
        validationError.value = 'تعذّر حفظ التخصيص. حاول مرة أخرى.';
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
    final isLockedDirectOpen =
        initialServerKey != null && !loading.value && activeView == null && loadError.value == null;
    final controlsActive = customEnabled.value && !saving.value;
    final resolvedMode = kaserModeFromFlags(
      useProxy: useProxy.value,
      usePayload: usePayload.value,
      useSni: useSni.value,
    );
    final rawProxyText = proxyController.text.trim();
    final parsedPreview = rawProxyText.isNotEmpty ? kaserParseProxySpec(rawProxyText) : null;
    final previewHasAuth = rawProxyText.contains('@') && parsedPreview != null && parsedPreview.user.isNotEmpty;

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
                              const _StatusBadge(label: 'مخصّص', color: KaserPalette.cyan),
                            ],
                          ],
                        ),
                        const Gap(2),
                        Text(
                          activeView != null && initialServerKey != null
                              ? activeView.name
                              : 'Proxy / Payload / SNI',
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
                                                  const _StatusBadge(label: 'مخصّص', color: KaserPalette.cyan),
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
                        // Master Toggle Switch: Custom Setup ON/OFF
                        _SectionCard(
                          padding: EdgeInsets.zero,
                          child: SwitchListTile(
                            value: customEnabled.value,
                            onChanged: saving.value
                                ? null
                                : (val) {
                                    customEnabled.value = val;
                                    validationError.value = null;
                                  },
                            secondary: Icon(
                              Icons.tune_rounded,
                              color: customEnabled.value ? KaserPalette.cyan : KaserPalette.muted,
                            ),
                            title: const Text(
                              'تخصيص الإعدادات (Custom Setup)',
                              style: TextStyle(fontWeight: FontWeight.w700, fontSize: 14),
                            ),
                            subtitle: Text(
                              customEnabled.value
                                  ? 'مفعّل — يمكنك اختيار البروكسي أو البايلود أو SNI'
                                  : 'معطّل — سيتم استخدام إعدادات السيرفر الافتراضية',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ),
                        const Gap(12),
                        // Dimmed & disabled when Custom Setup toggle is OFF
                        AnimatedOpacity(
                          duration: const Duration(milliseconds: 180),
                          opacity: customEnabled.value ? 1.0 : 0.45,
                          child: IgnorePointer(
                            ignoring: !controlsActive,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                // 3 Independent Checkboxes (Proxy / Payload / SNI)
                                _SectionCard(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Row(
                                        children: [
                                          const Icon(Icons.alt_route_rounded, color: KaserPalette.cyan, size: 18),
                                          const Gap(8),
                                          Expanded(
                                            child: Text(
                                              'خيارات الاتصال',
                                              style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                                            ),
                                          ),
                                          _StatusBadge(
                                            label: _modeBadgeLabel(resolvedMode),
                                            color: KaserPalette.emerald,
                                            ltr: resolvedMode != KaserSshMode.direct,
                                          ),
                                        ],
                                      ),
                                      const Gap(10),
                                      Wrap(
                                        spacing: 8,
                                        runSpacing: 8,
                                        children: [
                                          _OptionCheckbox(
                                            title: 'بروكسي',
                                            subtitle: 'Proxy',
                                            checked: useProxy.value,
                                            onChanged: (v) {
                                              useProxy.value = v;
                                              validationError.value = null;
                                            },
                                          ),
                                          _OptionCheckbox(
                                            title: 'بايلود',
                                            subtitle: 'Payload',
                                            checked: usePayload.value,
                                            onChanged: (v) {
                                              usePayload.value = v;
                                              validationError.value = null;
                                            },
                                          ),
                                          _OptionCheckbox(
                                            title: 'SSL / SNI',
                                            subtitle: 'SNI',
                                            checked: useSni.value,
                                            onChanged: (v) {
                                              useSni.value = v;
                                              validationError.value = null;
                                            },
                                          ),
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
                                // Smart Proxy paste box (when Proxy checkbox is checked)
                                if (useProxy.value) ...[
                                  const Gap(12),
                                  _SectionCard(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Row(
                                          children: [
                                            const Icon(Icons.hub_rounded, color: KaserPalette.emerald, size: 18),
                                            const Gap(8),
                                            Expanded(
                                              child: Text(
                                                'البروكسي (HTTP Proxy)',
                                                style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                                              ),
                                            ),
                                            if (parsedPreview != null && parsedPreview.port > 0)
                                              _StatusBadge(
                                                label: 'Port: ${parsedPreview.port}',
                                                color: KaserPalette.cyan,
                                                ltr: true,
                                              ),
                                            if (previewHasAuth) ...[
                                              const Gap(4),
                                              const _StatusBadge(
                                                label: 'Auth',
                                                color: Colors.amber,
                                                ltr: true,
                                              ),
                                            ],
                                          ],
                                        ),
                                        const Gap(10),
                                        TextField(
                                          controller: proxyController,
                                          textDirection: TextDirection.ltr,
                                          keyboardType: TextInputType.url,
                                          enabled: controlsActive,
                                          decoration: const InputDecoration(
                                            labelText: 'host:port أو host:port@user:pass',
                                            hintText: '104.18.14.249:80',
                                            border: OutlineInputBorder(),
                                            isDense: true,
                                          ),
                                        ),
                                        const Gap(6),
                                        Text(
                                          'يمكنك لصق البروكسي مباشرة بصيغة host:port أو host:port@user:pass.',
                                          style: theme.textTheme.labelSmall?.copyWith(
                                            color: theme.colorScheme.onSurfaceVariant,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                                // SNI (when SNI checkbox is checked)
                                if (useSni.value) ...[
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
                                          enabled: controlsActive,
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
                                // Payload (when Payload checkbox is checked)
                                if (usePayload.value) ...[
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
                                                onPressed: controlsActive ? () => insertChip(token) : null,
                                              ),
                                          ],
                                        ),
                                        const Gap(10),
                                        Directionality(
                                          textDirection: TextDirection.ltr,
                                          child: TextField(
                                            controller: payloadController,
                                            enabled: controlsActive,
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
                                          'يدعم العربية (UTF-8) وتتم إضافة ترويسات WebSocket تلقائياً عند الحاجة.',
                                          style: theme.textTheme.labelSmall?.copyWith(
                                            color: theme.colorScheme.onSurfaceVariant,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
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
                              : Icon(
                                  customEnabled.value ? Icons.check_rounded : Icons.restore_rounded,
                                  size: 20,
                                ),
                          label: Text(
                            customEnabled.value ? 'حفظ وتطبيق' : 'حفظ واستعادة الافتراضي',
                          ),
                        ),
                        if (activeView != null && activeView.hasCustomOverride) ...[
                          const Gap(8),
                          OutlinedButton.icon(
                            onPressed: saving.value ? null : () => onReset(),
                            icon: const Icon(Icons.restore_rounded, size: 18),
                            label: const Text('استعادة الإعدادات الافتراضية'),
                          ),
                        ],
                      ],
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

String _modeBadgeLabel(KaserSshMode mode) => switch (mode) {
  KaserSshMode.proxyTlsPayload => 'Proxy + Payload + SNI',
  KaserSshMode.proxyPayload => 'Proxy + Payload',
  KaserSshMode.tlsPayload => 'SSL + Payload',
  KaserSshMode.tlsSni => 'SSL / SNI',
  KaserSshMode.directPayload => 'Payload',
  KaserSshMode.direct => 'مباشر',
};

class _SectionCard extends StatelessWidget {
  const _SectionCard({
    required this.child,
    this.padding = const EdgeInsets.all(14),
  });

  final Widget child;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    return Container(
      padding: padding,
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

class _StatusBadge extends StatelessWidget {
  const _StatusBadge({
    required this.label,
    required this.color,
    this.ltr = false,
  });

  final String label;
  final Color color;
  final bool ltr;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: 0.45)),
      ),
      child: Text(
        label,
        textDirection: ltr ? TextDirection.ltr : null,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w700,
          color: color,
        ),
      ),
    );
  }
}

class _OptionCheckbox extends StatelessWidget {
  const _OptionCheckbox({
    required this.title,
    required this.subtitle,
    required this.checked,
    required this.onChanged,
  });

  final String title;
  final String subtitle;
  final bool checked;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final borderColor = checked ? KaserPalette.cyan : theme.colorScheme.outlineVariant;
    final bgColor = checked
        ? KaserPalette.cyan.withValues(alpha: 0.15)
        : theme.colorScheme.surface.withValues(alpha: 0.65);

    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: () => onChanged(!checked),
      child: Container(
        constraints: const BoxConstraints(minWidth: 108),
        padding: const EdgeInsetsDirectional.fromSTEB(4, 4, 12, 4),
        decoration: BoxDecoration(
          color: bgColor,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: borderColor, width: checked ? 1.4 : 1),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Checkbox(
              value: checked,
              onChanged: (v) => onChanged(v ?? false),
              visualDensity: VisualDensity.compact,
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              activeColor: KaserPalette.cyan,
            ),
            Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: theme.textTheme.labelMedium?.copyWith(
                    fontWeight: FontWeight.w700,
                    color: checked ? KaserPalette.cyan : theme.colorScheme.onSurface,
                  ),
                ),
                Text(
                  subtitle,
                  textDirection: TextDirection.ltr,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                    fontSize: 10,
                  ),
                ),
              ],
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
