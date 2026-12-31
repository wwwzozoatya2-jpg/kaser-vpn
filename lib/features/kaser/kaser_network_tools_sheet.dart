import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:gap/gap.dart';
import 'package:hiddify/core/notification/in_app_notification_controller.dart';
import 'package:hiddify/core/theme/app_theme.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/kaser/kaser_network_tools_service.dart';
import 'package:hiddify/features/settings/data/config_option_repository.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// Opens the Arabic "أدوات الشبكة" sheet (or dialog on wide/TV/desktop screens).
Future<void> showKaserNetworkToolsSheet(BuildContext context) {
  final wide = MediaQuery.sizeOf(context).width >= 600;
  if (wide) {
    return showDialog<void>(
      context: context,
      builder: (_) => Dialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 540, maxHeight: 780),
          child: const KaserNetworkToolsSheet(isDialog: true),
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
      builder: (_, scrollController) => KaserNetworkToolsSheet(scrollController: scrollController),
    ),
  );
}

/// Arabic "أدوات الشبكة" screen/sheet with:
/// - معرفة عنوان الـ IP (Cloudflare primary + ipwho.is fallback)
/// - اختبار السرعة (Ping / Download / Upload with live progress & immediate cancel)
class KaserNetworkToolsSheet extends HookConsumerWidget {
  const KaserNetworkToolsSheet({
    super.key,
    this.scrollController,
    this.isDialog = false,
  });

  final ScrollController? scrollController;
  final bool isDialog;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final vpnRunning = ref.watch(serviceRunningProvider);
    final enableMixedPort = ref.watch(ConfigOptions.enableMixedPort);
    final rawMixedPort = ref.watch(ConfigOptions.mixedPort);
    final mixedPort = enableMixedPort ? rawMixedPort : null;
    final viaVpn = vpnRunning && kaserIsValidMixedPort(mixedPort);

    // ── IP Checker state ─────────────────────────────────────────────────────
    final ipLoading = useState<bool>(false);
    final ipInfo = useState<KaserIpInfo?>(null);
    final ipError = useState<String?>(null);
    final ipRunId = useRef<int>(0);
    final copied = useState<bool>(false);
    final copiedTimer = useRef<Timer?>(null);

    // ── Speed Test state ─────────────────────────────────────────────────────
    final speedProgress = useState<KaserSpeedTestProgress>(
      KaserSpeedTestProgress(phase: KaserSpeedTestPhase.idle, viaVpn: viaVpn),
    );
    final cancelRef = useRef<KaserSpeedTestCancel?>(null);
    final isMounted = useIsMounted();

    Future<void> checkIp() async {
      final run = ++ipRunId.value;
      ipLoading.value = true;
      ipError.value = null;
      copied.value = false;
      try {
        final info = await fetchKaserIpInfo(
          vpnConnected: vpnRunning,
          mixedPort: mixedPort,
        );
        if (!isMounted() || run != ipRunId.value) return;
        ipInfo.value = info;
      } catch (e) {
        if (!isMounted() || run != ipRunId.value) return;
        ipError.value = kaserToolsFormatError(e);
      } finally {
        if (isMounted() && run == ipRunId.value) {
          ipLoading.value = false;
        }
      }
    }

    Future<void> startSpeedTest() async {
      cancelRef.value?.cancel();
      final cancel = KaserSpeedTestCancel();
      cancelRef.value = cancel;
      speedProgress.value = KaserSpeedTestProgress(
        phase: KaserSpeedTestPhase.ping,
        viaVpn: viaVpn,
        overallProgress: 0.02,
      );

      final result = await runKaserSpeedTest(
        vpnConnected: vpnRunning,
        mixedPort: mixedPort,
        cancel: cancel,
        onProgress: (p) {
          if (!isMounted() || !identical(cancelRef.value, cancel)) return;
          speedProgress.value = p;
        },
      );
      if (!isMounted() || !identical(cancelRef.value, cancel)) return;
      speedProgress.value = result;
      cancelRef.value = null;
    }

    void stopSpeedTest() {
      cancelRef.value?.cancel();
    }

    void copyIp(String ip) {
      Clipboard.setData(ClipboardData(text: ip));
      ref.read(inAppNotificationControllerProvider).showSuccessToast('تم نسخ عنوان الـ IP: $ip');
      copied.value = true;
      copiedTimer.value?.cancel();
      copiedTimer.value = Timer(const Duration(seconds: 2), () {
        if (isMounted()) copied.value = false;
      });
    }

    useEffect(() {
      Future.microtask(checkIp);
      return () {
        copiedTimer.value?.cancel();
        cancelRef.value?.cancel();
      };
    }, const []);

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
                  const Icon(Icons.speed_rounded, color: KaserPalette.cyan, size: 24),
                  const Gap(10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'أدوات الشبكة',
                          style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                        ),
                        const Gap(2),
                        Text(
                          'فحص عنوان الـ IP وقياس سرعة الاتصال',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  _ConnectionBadge(viaVpn: viaVpn),
                  const Gap(4),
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
              child: ListView(
                controller: scrollController,
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
                children: [
                  _IpCheckerCard(
                    info: ipInfo.value,
                    loading: ipLoading.value,
                    error: ipError.value,
                    viaVpn: viaVpn,
                    copied: copied.value,
                    onRefresh: ipLoading.value ? null : checkIp,
                    onCopy: copyIp,
                  ),
                  const Gap(12),
                  _SpeedTestCard(
                    progress: speedProgress.value,
                    currentViaVpn: viaVpn,
                    onStart: startSpeedTest,
                    onStop: stopSpeedTest,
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

class _ConnectionBadge extends StatelessWidget {
  const _ConnectionBadge({required this.viaVpn, this.compact = false});

  final bool viaVpn;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final color = viaVpn ? KaserPalette.emerald : Colors.amber;
    final label = viaVpn ? 'عبر VPN' : 'اتصال مباشر';
    final icon = viaVpn ? Icons.shield_rounded : Icons.public_rounded;

    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 8 : 10,
        vertical: compact ? 3 : 5,
      ),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: 0.45)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: compact ? 13 : 14, color: color),
          const Gap(4),
          Text(
            label,
            style: TextStyle(
              fontSize: compact ? 11 : 12,
              fontWeight: FontWeight.w700,
              color: color,
            ),
          ),
        ],
      ),
    );
  }
}

class _IpCheckerCard extends StatelessWidget {
  const _IpCheckerCard({
    required this.info,
    required this.loading,
    required this.error,
    required this.viaVpn,
    required this.copied,
    required this.onRefresh,
    required this.onCopy,
  });

  final KaserIpInfo? info;
  final bool loading;
  final String? error;
  final bool viaVpn;
  final bool copied;
  final VoidCallback? onRefresh;
  final void Function(String ip) onCopy;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final current = info;

    return _SectionCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Icon(Icons.language_rounded, color: KaserPalette.cyan, size: 20),
              const Gap(8),
              Expanded(
                child: Text(
                  'معرفة عنوان الـ IP',
                  style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
              if (current != null) _ConnectionBadge(viaVpn: current.viaVpn, compact: true),
            ],
          ),
          const Gap(12),
          if (loading && current == null)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 20),
              child: Column(
                children: [
                  const SizedBox(
                    width: 28,
                    height: 28,
                    child: CircularProgressIndicator(strokeWidth: 2.6),
                  ),
                  const Gap(10),
                  Text(
                    'جارٍ فحص عنوان الـ IP...',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            )
          else if (error != null && current == null)
            _ErrorBanner(message: error!, onRetry: onRefresh)
          else if (current != null) ...[
            if (error != null) ...[
              _ErrorBanner(message: error!, onRetry: onRefresh, compact: true),
              const Gap(10),
            ],
            // IP Address Hero Row (LTR isolated + copy button)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: theme.colorScheme.surface.withValues(alpha: 0.7),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: theme.colorScheme.outlineVariant),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'عنوان الـ IP الحالي',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                        const Gap(4),
                        SelectableText(
                          current.ip,
                          textDirection: TextDirection.ltr,
                          style: theme.textTheme.titleLarge?.copyWith(
                            fontWeight: FontWeight.w800,
                            letterSpacing: 0.4,
                            color: KaserPalette.cyan,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton.filledTonal(
                    tooltip: 'نسخ عنوان الـ IP',
                    onPressed: () => onCopy(current.ip),
                    icon: Icon(
                      copied ? Icons.check_rounded : Icons.copy_rounded,
                      color: copied ? KaserPalette.emerald : null,
                      size: 20,
                    ),
                  ),
                ],
              ),
            ),
            const Gap(10),
            _InfoRow(
              label: 'الدولة',
              value: current.countryName.isNotEmpty
                  ? '${current.flagEmoji != null ? '${current.flagEmoji} ' : ''}${current.countryName}'
                  : 'غير معروفة',
            ),
            const Gap(6),
            _InfoRow(
              label: 'المدينة',
              value: current.city.isNotEmpty ? current.city : 'غير متوفرة',
            ),
            const Gap(6),
            _InfoRow(
              label: 'مزود الخدمة',
              value: current.isp.isNotEmpty ? current.isp : 'غير متوفر',
              ltr: true,
            ),
            const Gap(6),
            _InfoRow(
              label: 'المصدر',
              value: current.source,
              ltr: true,
            ),
          ],
          const Gap(12),
          FilledButton.tonalIcon(
            onPressed: onRefresh,
            icon: loading
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.refresh_rounded, size: 18),
            label: Text(
              loading
                  ? 'جارٍ الفحص...'
                  : (current == null ? 'فحص الآن' : 'تحديث / فحص الآن'),
            ),
          ),
        ],
      ),
    );
  }
}

class _InfoRow extends StatelessWidget {
  const _InfoRow({
    required this.label,
    required this.value,
    this.ltr = false,
  });

  final String label;
  final String value;
  final bool ltr;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      children: [
        Text(
          label,
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const Gap(12),
        Expanded(
          child: Text(
            value,
            textAlign: TextAlign.end,
            textDirection: ltr ? TextDirection.ltr : null,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
          ),
        ),
      ],
    );
  }
}

class _ErrorBanner extends StatelessWidget {
  const _ErrorBanner({
    required this.message,
    required this.onRetry,
    this.compact = false,
  });

  final String message;
  final VoidCallback? onRetry;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final errColor = theme.colorScheme.error;
    return Container(
      padding: EdgeInsets.all(compact ? 10 : 12),
      decoration: BoxDecoration(
        color: errColor.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: errColor.withValues(alpha: 0.35)),
      ),
      child: Row(
        children: [
          Icon(Icons.error_outline_rounded, color: errColor, size: 20),
          const Gap(8),
          Expanded(
            child: Text(
              message,
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurface),
            ),
          ),
          if (onRetry != null) ...[
            const Gap(6),
            TextButton(
              onPressed: onRetry,
              child: const Text('إعادة'),
            ),
          ],
        ],
      ),
    );
  }
}

class _SpeedTestCard extends StatelessWidget {
  const _SpeedTestCard({
    required this.progress,
    required this.currentViaVpn,
    required this.onStart,
    required this.onStop,
  });

  final KaserSpeedTestProgress progress;
  final bool currentViaVpn;
  final VoidCallback onStart;
  final VoidCallback onStop;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final running = progress.isRunning;
    final badgeViaVpn = progress.phase == KaserSpeedTestPhase.idle ? currentViaVpn : progress.viaVpn;

    final phaseText = switch (progress.phase) {
      KaserSpeedTestPhase.idle => 'جاهز لقياس السرعة',
      KaserSpeedTestPhase.ping => 'جارٍ قياس البنج (Ping)...',
      KaserSpeedTestPhase.download => 'جارٍ قياس سرعة التنزيل...',
      KaserSpeedTestPhase.upload => 'جارٍ قياس سرعة الرفع...',
      KaserSpeedTestPhase.done => 'اكتمل اختبار السرعة',
      KaserSpeedTestPhase.cancelled => 'تم إيقاف الاختبار',
      KaserSpeedTestPhase.error => 'تعذّر إكمال الاختبار',
    };

    final pingRatio = switch (progress.phase) {
      KaserSpeedTestPhase.ping => progress.phaseProgress,
      KaserSpeedTestPhase.download || KaserSpeedTestPhase.upload || KaserSpeedTestPhase.done => 1.0,
      _ => progress.pingMs != null ? 1.0 : 0.0,
    };
    final downRatio = switch (progress.phase) {
      KaserSpeedTestPhase.download => progress.phaseProgress,
      KaserSpeedTestPhase.upload || KaserSpeedTestPhase.done => 1.0,
      _ => progress.downloadMbps != null ? 1.0 : 0.0,
    };
    final upRatio = switch (progress.phase) {
      KaserSpeedTestPhase.upload => progress.phaseProgress,
      KaserSpeedTestPhase.done => 1.0,
      _ => progress.uploadMbps != null ? 1.0 : 0.0,
    };

    final isFinished = progress.phase == KaserSpeedTestPhase.done ||
        progress.phase == KaserSpeedTestPhase.cancelled ||
        progress.phase == KaserSpeedTestPhase.error;

    return _SectionCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Icon(Icons.network_check_rounded, color: KaserPalette.emerald, size: 20),
              const Gap(8),
              Expanded(
                child: Text(
                  'اختبار السرعة',
                  style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
              _ConnectionBadge(viaVpn: badgeViaVpn, compact: true),
            ],
          ),
          const Gap(8),
          Text(
            phaseText,
            style: theme.textTheme.bodySmall?.copyWith(
              color: running ? KaserPalette.cyan : theme.colorScheme.onSurfaceVariant,
              fontWeight: running ? FontWeight.w600 : FontWeight.normal,
            ),
          ),
          const Gap(8),
          ClipRRect(
            borderRadius: BorderRadius.circular(999),
            child: LinearProgressIndicator(
              value: running ? progress.overallProgress.clamp(0.02, 1.0) : (progress.phase == KaserSpeedTestPhase.done ? 1.0 : 0.0),
              minHeight: 6,
              backgroundColor: theme.colorScheme.outlineVariant,
              color: running ? KaserPalette.cyan : KaserPalette.emerald,
            ),
          ),
          const Gap(12),
          Row(
            children: [
              Expanded(
                child: _SpeedMetricTile(
                  label: 'البنج',
                  value: progress.pingMs != null ? progress.pingMs!.toStringAsFixed(0) : '--',
                  unit: 'ms',
                  icon: Icons.timer_rounded,
                  accent: Colors.amber,
                  progress: pingRatio,
                  active: progress.phase == KaserSpeedTestPhase.ping,
                ),
              ),
              const Gap(8),
              Expanded(
                child: _SpeedMetricTile(
                  label: 'التنزيل',
                  value: progress.downloadMbps != null ? _formatMbps(progress.downloadMbps!) : '--',
                  unit: 'Mbps',
                  icon: Icons.arrow_downward_rounded,
                  accent: KaserPalette.emerald,
                  progress: downRatio,
                  active: progress.phase == KaserSpeedTestPhase.download,
                ),
              ),
              const Gap(8),
              Expanded(
                child: _SpeedMetricTile(
                  label: 'الرفع',
                  value: progress.uploadMbps != null ? _formatMbps(progress.uploadMbps!) : '--',
                  unit: 'Mbps',
                  icon: Icons.arrow_upward_rounded,
                  accent: KaserPalette.cyan,
                  progress: upRatio,
                  active: progress.phase == KaserSpeedTestPhase.upload,
                ),
              ),
            ],
          ),
          if (progress.phase == KaserSpeedTestPhase.error && progress.errorMessage != null) ...[
            const Gap(10),
            _ErrorBanner(message: progress.errorMessage!, onRetry: null, compact: true),
          ],
          const Gap(10),
          Text(
            badgeViaVpn
                ? 'يتم قياس السرعة الفعلية عبر اتصال الـ VPN الحالي.'
                : 'الـ VPN غير متصل — يتم قياس سرعة اتصالك المباشر بالإنترنت.',
            style: theme.textTheme.labelSmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const Gap(12),
          if (running)
            FilledButton.icon(
              onPressed: onStop,
              style: FilledButton.styleFrom(
                backgroundColor: theme.colorScheme.error,
                foregroundColor: theme.colorScheme.onError,
              ),
              icon: const Icon(Icons.stop_rounded, size: 20),
              label: const Text('إيقاف'),
            )
          else
            FilledButton.icon(
              onPressed: onStart,
              icon: Icon(isFinished ? Icons.replay_rounded : Icons.play_arrow_rounded, size: 20),
              label: Text(isFinished ? 'إعادة الاختبار' : 'ابدأ الاختبار'),
            ),
        ],
      ),
    );
  }
}

class _SpeedMetricTile extends StatelessWidget {
  const _SpeedMetricTile({
    required this.label,
    required this.value,
    required this.unit,
    required this.icon,
    required this.accent,
    required this.progress,
    required this.active,
  });

  final String label;
  final String value;
  final String unit;
  final IconData icon;
  final Color accent;
  final double progress;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: theme.colorScheme.surface.withValues(alpha: 0.72),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: active ? accent.withValues(alpha: 0.85) : theme.colorScheme.outlineVariant,
          width: active ? 1.4 : 1,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 14, color: accent),
              const Gap(4),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
          const Gap(6),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              value,
              textDirection: TextDirection.ltr,
              style: theme.textTheme.titleLarge?.copyWith(
                fontWeight: FontWeight.w800,
                color: value == '--' ? theme.colorScheme.onSurfaceVariant : accent,
              ),
            ),
          ),
          Text(
            unit,
            textDirection: TextDirection.ltr,
            style: theme.textTheme.labelSmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const Gap(6),
          ClipRRect(
            borderRadius: BorderRadius.circular(999),
            child: LinearProgressIndicator(
              value: progress.clamp(0.0, 1.0),
              minHeight: 4,
              backgroundColor: theme.colorScheme.outlineVariant,
              color: accent,
            ),
          ),
        ],
      ),
    );
  }
}

String _formatMbps(double mbps) {
  if (mbps >= 100) return mbps.toStringAsFixed(0);
  if (mbps >= 10) return mbps.toStringAsFixed(1);
  return mbps.toStringAsFixed(2);
}
