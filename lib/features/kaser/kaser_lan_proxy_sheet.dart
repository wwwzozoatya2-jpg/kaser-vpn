import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:gap/gap.dart';
import 'package:hiddify/core/notification/in_app_notification_controller.dart';
import 'package:hiddify/core/theme/app_theme.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/kaser/kaser_lan_proxy.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:qr_flutter/qr_flutter.dart';

/// Opens the Every Proxy-style LAN Proxy Sharing sheet/dialog cleanly from any route.
Future<void> showKaserLanProxySheet(BuildContext context) {
  final wide = MediaQuery.sizeOf(context).width >= 600;
  if (wide) {
    return showDialog<void>(
      context: context,
      builder: (_) => Dialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520, maxHeight: 760),
          child: const KaserLanProxySheet(isDialog: true),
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
      builder: (_, scrollController) => KaserLanProxySheet(scrollController: scrollController),
    ),
  );
}

/// Every Proxy-style "مشاركة الإنترنت (Proxy)" screen/sheet.
///
/// Includes:
/// - Control Card (instant ON/OFF toggle + editable port without VPN disconnect)
/// - Proxy Details Card (untruncated IPv4 list with Wi-Fi/Hotspot labels + Copy buttons + Auth: None badge)
/// - Live Traffic Card (Sent & Received: Current/s, Max/s, Total + Reset button)
/// - Live Connected Devices Card (unique client IPs, active count, bytes, last seen)
/// - Compact optional unauthenticated QR button (HTTP/SOCKS5, zero password)
class KaserLanProxySheet extends HookConsumerWidget {
  const KaserLanProxySheet({
    super.key,
    this.scrollController,
    this.isDialog = false,
  });

  final ScrollController? scrollController;
  final bool isDialog;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = _LanStrings.of(context);
    final status = ref.watch(kaserLanProxyProvider);
    final controller = ref.read(kaserLanProxyProvider.notifier);
    final vpnRunning = ref.watch(serviceRunningProvider);
    final theme = Theme.of(context);

    useEffect(() {
      Future.microtask(controller.refresh);
      return null;
    }, const []);

    return Material(
      color: theme.colorScheme.surface,
      child: Column(
        children: [
          Padding(
            padding: EdgeInsetsDirectional.fromSTEB(20, isDialog ? 16 : 4, 12, 8),
            child: Row(
              children: [
                Icon(Icons.wifi_tethering_rounded, color: KaserPalette.cyan, size: 24),
                const Gap(10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        s.title,
                        style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      Text(
                        s.subtitle,
                        style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: s.refresh,
                  onPressed: controller.refresh,
                  icon: const Icon(Icons.refresh_rounded),
                ),
                IconButton(
                  tooltip: MaterialLocalizations.of(context).closeButtonLabel,
                  onPressed: () => Navigator.of(context).maybePop(),
                  icon: const Icon(Icons.close_rounded),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: ListView(
              controller: scrollController,
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
              children: [
                if (!vpnRunning) _VpnNoticeBanner(text: s.connectVpnHint),
                _ControlCard(
                  status: status,
                  s: s,
                  onToggle: (val) => controller.toggle(val),
                  onEditPort: () => _showEditPortDialog(context, ref, status.port, s),
                ),
                const Gap(12),
                _ProxyDetailsCard(status: status, s: s),
                const Gap(12),
                _LiveTrafficCard(
                  status: status,
                  s: s,
                  onReset: controller.resetStats,
                ),
                const Gap(12),
                _ConnectedDevicesCard(status: status, s: s),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _showEditPortDialog(
    BuildContext context,
    WidgetRef ref,
    int currentPort,
    _LanStrings s,
  ) async {
    final result = await showDialog<int>(
      context: context,
      builder: (_) => _EditPortDialog(initialPort: currentPort, s: s),
    );
    if (result != null && result != currentPort) {
      await ref.read(kaserLanProxyProvider.notifier).setPort(result);
    }
  }
}

class _EditPortDialog extends HookWidget {
  const _EditPortDialog({required this.initialPort, required this.s});

  final int initialPort;
  final _LanStrings s;

  @override
  Widget build(BuildContext context) {
    final textController = useTextEditingController(text: '$initialPort');
    useListenable(textController);
    final parsed = int.tryParse(textController.text.trim());
    final valid = kaserIsValidLanProxyPort(parsed);
    return AlertDialog(
      title: Text(s.editPort),
      content: TextField(
        controller: textController,
        autofocus: true,
        keyboardType: TextInputType.number,
        textDirection: TextDirection.ltr,
        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
        onSubmitted: (_) {
          if (valid) Navigator.of(context).pop(parsed);
        },
        decoration: InputDecoration(
          labelText: s.port,
          hintText: '$kKaserDefaultLanProxyPort',
          errorText: valid ? null : s.portRangeError,
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
        ),
        FilledButton(
          onPressed: valid ? () => Navigator.of(context).pop(parsed) : null,
          child: Text(MaterialLocalizations.of(context).saveButtonLabel),
        ),
      ],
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

class _VpnNoticeBanner extends StatelessWidget {
  const _VpnNoticeBanner({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: Colors.amber.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.amber.withValues(alpha: 0.4)),
      ),
      child: Row(
        children: [
          const Icon(Icons.info_outline_rounded, color: Colors.amber, size: 20),
          const Gap(10),
          Expanded(
            child: Text(text, style: theme.textTheme.bodySmall),
          ),
        ],
      ),
    );
  }
}

class _ControlCard extends StatelessWidget {
  const _ControlCard({
    required this.status,
    required this.s,
    required this.onToggle,
    required this.onEditPort,
  });

  final KaserLanProxyStatus status;
  final _LanStrings s;
  final ValueChanged<bool> onToggle;
  final VoidCallback onEditPort;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = status.running ? KaserPalette.emerald : theme.colorScheme.onSurfaceVariant;

    return _SectionCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                width: 10,
                height: 10,
                decoration: BoxDecoration(color: accent, shape: BoxShape.circle),
              ),
              const Gap(8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      status.running ? s.statusRunning : s.statusStopped,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                        color: status.running ? KaserPalette.emerald : null,
                      ),
                    ),
                    Text(
                      s.instantToggleHint,
                      style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              Switch.adaptive(value: status.running, onChanged: onToggle),
            ],
          ),
          const Divider(height: 20),
          Row(
            children: [
              Icon(Icons.settings_input_component_rounded, size: 18, color: KaserPalette.cyan),
              const Gap(8),
              Text(s.port, style: theme.textTheme.bodyMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
              const Spacer(),
              SelectableText(
                '${status.port}',
                textDirection: TextDirection.ltr,
                style: theme.textTheme.titleMedium?.copyWith(
                  fontFamily: 'monospace',
                  fontWeight: FontWeight.w700,
                ),
              ),
              const Gap(8),
              OutlinedButton.icon(
                onPressed: onEditPort,
                icon: const Icon(Icons.edit_outlined, size: 16),
                label: Text(s.edit),
                style: OutlinedButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                ),
              ),
            ],
          ),
          if (status.error != null) ...[
            const Gap(10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: theme.colorScheme.error.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                children: [
                  Icon(Icons.error_outline_rounded, size: 18, color: theme.colorScheme.error),
                  const Gap(8),
                  Expanded(
                    child: Text(
                      s.errorText(status.error!),
                      style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _ProxyDetailsCard extends ConsumerWidget {
  const _ProxyDetailsCard({required this.status, required this.s});

  final KaserLanProxyStatus status;
  final _LanStrings s;

  void _copy(WidgetRef ref, String value, String msg) {
    Clipboard.setData(ClipboardData(text: value));
    ref.read(inAppNotificationControllerProvider).showSuccessToast(msg);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    return _SectionCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.lan_rounded, size: 18, color: KaserPalette.cyan),
              const Gap(8),
              Expanded(
                child: Text(
                  s.proxyDetails,
                  style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: KaserPalette.emerald.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: KaserPalette.emerald.withValues(alpha: 0.35)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.lock_open_rounded, size: 13, color: KaserPalette.emerald),
                    const Gap(4),
                    Text(
                      s.authNone,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: KaserPalette.emerald,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const Gap(6),
          Text(
            s.protocolHint,
            style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
          ),
          const Gap(10),
          if (status.addresses.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Row(
                children: [
                  Icon(Icons.wifi_off_rounded, size: 20, color: theme.colorScheme.onSurfaceVariant),
                  const Gap(10),
                  Expanded(
                    child: Text(
                      s.noAddresses,
                      style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                    ),
                  ),
                ],
              ),
            )
          else
            for (final (idx, addr) in status.addresses.indexed) ...[
              if (idx > 0) const Gap(8),
              _AddressRow(
                addr: addr,
                port: status.port,
                s: s,
                onCopyIp: () => _copy(ref, addr.ip, s.copiedValue(addr.ip)),
                onCopyPort: () => _copy(ref, '${status.port}', s.copiedValue('${status.port}')),
                onCopyHostPort: () {
                  final hp = '${addr.ip}:${status.port}';
                  _copy(ref, hp, s.copiedValue(hp));
                },
                onShowQr: () => _showProxyQrDialog(context, addr, status.port, s),
              ),
            ],
        ],
      ),
    );
  }

  Future<void> _showProxyQrDialog(
    BuildContext context,
    KaserLanProxyAddress addr,
    int port,
    _LanStrings s,
  ) {
    return showDialog<void>(
      context: context,
      builder: (_) => _UnauthProxyQrDialog(ip: addr.ip, port: port, label: s.interfaceLabel(addr.kind, addr.label), s: s),
    );
  }
}

class _AddressRow extends StatelessWidget {
  const _AddressRow({
    required this.addr,
    required this.port,
    required this.s,
    required this.onCopyIp,
    required this.onCopyPort,
    required this.onCopyHostPort,
    required this.onShowQr,
  });

  final KaserLanProxyAddress addr;
  final int port;
  final _LanStrings s;
  final VoidCallback onCopyIp;
  final VoidCallback onCopyPort;
  final VoidCallback onCopyHostPort;
  final VoidCallback onShowQr;

  IconData get _icon => switch (addr.kind) {
        'hotspot' => Icons.wifi_tethering_rounded,
        'wifi' => Icons.wifi_rounded,
        'usb' => Icons.usb_rounded,
        'ethernet' => Icons.settings_ethernet_rounded,
        _ => Icons.lan_rounded,
      };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final label = s.interfaceLabel(addr.kind, addr.label);
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: theme.colorScheme.surface.withValues(alpha: 0.7),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: theme.colorScheme.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(_icon, size: 17, color: addr.kind == 'hotspot' ? KaserPalette.emerald : KaserPalette.cyan),
              const Gap(6),
              Text(
                label,
                style: theme.textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w700),
              ),
              if (addr.interfaceName.isNotEmpty) ...[
                const Gap(6),
                Text(
                  '(${addr.interfaceName})',
                  textDirection: TextDirection.ltr,
                  style: theme.textTheme.labelSmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                ),
              ],
              const Spacer(),
              IconButton(
                tooltip: s.showQr,
                onPressed: onShowQr,
                icon: const Icon(Icons.qr_code_rounded, size: 18),
                visualDensity: VisualDensity.compact,
              ),
            ],
          ),
          const Gap(4),
          // Full untruncated IPv4 + Port on LTR line so nothing is ever cut off with ellipsis.
          SelectableText(
            '${addr.ip}:$port',
            textDirection: TextDirection.ltr,
            style: theme.textTheme.titleMedium?.copyWith(
              fontFamily: 'monospace',
              fontWeight: FontWeight.w700,
              letterSpacing: 0.3,
            ),
          ),
          const Gap(8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              _MiniCopyChip(label: s.copyIp, onTap: onCopyIp),
              _MiniCopyChip(label: s.copyPort, onTap: onCopyPort),
              _MiniCopyChip(label: s.copyHostPort, onTap: onCopyHostPort, emphasized: true),
            ],
          ),
        ],
      ),
    );
  }
}

class _MiniCopyChip extends StatelessWidget {
  const _MiniCopyChip({
    required this.label,
    required this.onTap,
    this.emphasized = false,
  });

  final String label;
  final VoidCallback onTap;
  final bool emphasized;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ActionChip(
      avatar: Icon(Icons.copy_rounded, size: 14, color: emphasized ? KaserPalette.cyan : null),
      label: Text(label, style: theme.textTheme.labelSmall),
      visualDensity: VisualDensity.compact,
      padding: const EdgeInsets.symmetric(horizontal: 4),
      side: BorderSide(
        color: emphasized ? KaserPalette.cyan.withValues(alpha: 0.5) : theme.colorScheme.outlineVariant,
      ),
      onPressed: onTap,
    );
  }
}

class _LiveTrafficCard extends StatelessWidget {
  const _LiveTrafficCard({
    required this.status,
    required this.s,
    required this.onReset,
  });

  final KaserLanProxyStatus status;
  final _LanStrings s;
  final VoidCallback onReset;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return _SectionCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.speed_rounded, size: 18, color: KaserPalette.cyan),
              const Gap(8),
              Expanded(
                child: Text(
                  s.liveTraffic,
                  style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
              TextButton.icon(
                onPressed: onReset,
                icon: const Icon(Icons.restart_alt_rounded, size: 16),
                label: Text(s.reset),
                style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
              ),
            ],
          ),
          const Gap(8),
          Row(
            children: [
              Expanded(
                child: _TrafficColumn(
                  title: s.sent,
                  icon: Icons.arrow_upward_rounded,
                  color: KaserPalette.cyan,
                  current: '${_formatBytes(status.sentBps)}/s',
                  max: '${_formatBytes(status.maxSentBps)}/s',
                  total: _formatBytes(status.totalSentBytes),
                  s: s,
                ),
              ),
              const Gap(8),
              Expanded(
                child: _TrafficColumn(
                  title: s.received,
                  icon: Icons.arrow_downward_rounded,
                  color: KaserPalette.emerald,
                  current: '${_formatBytes(status.recvBps)}/s',
                  max: '${_formatBytes(status.maxRecvBps)}/s',
                  total: _formatBytes(status.totalRecvBytes),
                  s: s,
                ),
              ),
            ],
          ),
          const Gap(10),
          Row(
            children: [
              Expanded(
                child: _StatPill(
                  label: s.activeConnections,
                  value: '${status.activeConnections}',
                ),
              ),
              const Gap(8),
              Expanded(
                child: _StatPill(
                  label: s.totalConnections,
                  value: '${status.totalConnections}',
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _TrafficColumn extends StatelessWidget {
  const _TrafficColumn({
    required this.title,
    required this.icon,
    required this.color,
    required this.current,
    required this.max,
    required this.total,
    required this.s,
  });

  final String title;
  final IconData icon;
  final Color color;
  final String current;
  final String max;
  final String total;
  final _LanStrings s;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: theme.colorScheme.surface.withValues(alpha: 0.7),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.28)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 15, color: color),
              const Gap(4),
              Text(
                title,
                style: theme.textTheme.labelMedium?.copyWith(color: color, fontWeight: FontWeight.w700),
              ),
            ],
          ),
          const Gap(6),
          _TrafficMetricRow(label: s.current, value: current, bold: true),
          _TrafficMetricRow(label: s.max, value: max),
          _TrafficMetricRow(label: s.total, value: total),
        ],
      ),
    );
  }
}

class _TrafficMetricRow extends StatelessWidget {
  const _TrafficMetricRow({required this.label, required this.value, this.bold = false});

  final String label;
  final String value;
  final bool bold;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          Text(label, style: theme.textTheme.labelSmall?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
          const Spacer(),
          Text(
            value,
            textDirection: TextDirection.ltr,
            style: theme.textTheme.labelMedium?.copyWith(
              fontFamily: 'monospace',
              fontWeight: bold ? FontWeight.w700 : FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }
}

class _StatPill extends StatelessWidget {
  const _StatPill({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: theme.colorScheme.surface.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label,
              style: theme.textTheme.labelSmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
          ),
          Text(
            value,
            textDirection: TextDirection.ltr,
            style: theme.textTheme.labelMedium?.copyWith(fontFamily: 'monospace', fontWeight: FontWeight.w700),
          ),
        ],
      ),
    );
  }
}

class _ConnectedDevicesCard extends StatelessWidget {
  const _ConnectedDevicesCard({required this.status, required this.s});

  final KaserLanProxyStatus status;
  final _LanStrings s;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final devices = status.connectedDevices;
    return _SectionCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.devices_rounded, size: 18, color: KaserPalette.cyan),
              const Gap(8),
              Expanded(
                child: Text(
                  s.connectedDevices,
                  style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: KaserPalette.cyan.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(
                  '${devices.length}',
                  textDirection: TextDirection.ltr,
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: KaserPalette.cyan,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const Gap(8),
          if (devices.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Text(
                s.noDevices,
                style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                textAlign: TextAlign.center,
              ),
            )
          else
            for (final (idx, dev) in devices.indexed) ...[
              if (idx > 0) const Gap(6),
              _DeviceRow(device: dev, s: s),
            ],
        ],
      ),
    );
  }
}

class _DeviceRow extends StatelessWidget {
  const _DeviceRow({required this.device, required this.s});

  final KaserLanProxyDevice device;
  final _LanStrings s;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final active = device.activeCount > 0;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: theme.colorScheme.surface.withValues(alpha: 0.7),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: active ? KaserPalette.emerald.withValues(alpha: 0.4) : theme.colorScheme.outlineVariant,
        ),
      ),
      child: Row(
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              color: active ? KaserPalette.emerald : theme.colorScheme.onSurfaceVariant,
              shape: BoxShape.circle,
            ),
          ),
          const Gap(8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SelectableText(
                  device.ip,
                  textDirection: TextDirection.ltr,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontFamily: 'monospace',
                    fontWeight: FontWeight.w700,
                  ),
                ),
                Text(
                  '↑ ${_formatBytes(device.bytesSent)} · ↓ ${_formatBytes(device.bytesRecv)} · ${s.formatLastSeen(device.lastSeenMs)}',
                  textDirection: TextDirection.ltr,
                  style: theme.textTheme.labelSmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                ),
              ],
            ),
          ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
            decoration: BoxDecoration(
              color: active
                  ? KaserPalette.emerald.withValues(alpha: 0.14)
                  : theme.colorScheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Text(
              s.activeCountLabel(device.activeCount),
              style: theme.textTheme.labelSmall?.copyWith(
                color: active ? KaserPalette.emerald : theme.colorScheme.onSurfaceVariant,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _UnauthProxyQrDialog extends HookConsumerWidget {
  const _UnauthProxyQrDialog({
    required this.ip,
    required this.port,
    required this.label,
    required this.s,
  });

  final String ip;
  final int port;
  final String label;
  final _LanStrings s;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isSocks = useState(false);
    final scheme = isSocks.value ? 'socks' : 'http';
    final uri = '$scheme://$ip:$port';
    final theme = Theme.of(context);
    return AlertDialog(
      title: Text('$label · $ip:$port', textDirection: TextDirection.ltr, style: theme.textTheme.titleSmall),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SegmentedButton<bool>(
            showSelectedIcon: false,
            segments: const [
              ButtonSegment(value: false, label: Text('HTTP')),
              ButtonSegment(value: true, label: Text('SOCKS5')),
            ],
            selected: {isSocks.value},
            onSelectionChanged: (sel) => isSocks.value = sel.first,
          ),
          const Gap(12),
          Container(
            width: 210,
            height: 210,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(12)),
            child: QrImageView(data: uri, padding: EdgeInsets.zero),
          ),
          const Gap(10),
          SelectableText(
            uri,
            textDirection: TextDirection.ltr,
            style: theme.textTheme.bodyMedium?.copyWith(fontFamily: 'monospace'),
          ),
          const Gap(4),
          Text(s.authNone, style: theme.textTheme.labelSmall?.copyWith(color: KaserPalette.emerald)),
        ],
      ),
      actions: [
        TextButton.icon(
          onPressed: () {
            Clipboard.setData(ClipboardData(text: uri));
            ref.read(inAppNotificationControllerProvider).showSuccessToast(s.copiedValue(uri));
          },
          icon: const Icon(Icons.copy_rounded, size: 16),
          label: Text(s.copy),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(MaterialLocalizations.of(context).closeButtonLabel),
        ),
      ],
    );
  }
}

String _formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}

class _LanStrings {
  const _LanStrings({required this.isAr});

  final bool isAr;

  static _LanStrings of(BuildContext context) =>
      _LanStrings(isAr: Localizations.localeOf(context).languageCode == 'ar');

  String get title => isAr ? 'مشاركة الإنترنت (Proxy)' : 'Share Internet (Proxy)';
  String get subtitle => isAr ? 'HTTP / HTTPS / SOCKS5 بدون كلمة سر' : 'HTTP / HTTPS / SOCKS5 · No password';
  String get refresh => isAr ? 'تحديث' : 'Refresh';
  String get connectVpnHint => isAr
      ? 'شغّل اتصال الـ VPN أولاً حتى تتمكن الأجهزة الأخرى من تصفح الإنترنت عبر البروكسي.'
      : 'Connect VPN first so other devices can route traffic through the proxy.';
  String get statusRunning => isAr ? 'يعمل الآن' : 'Running';
  String get statusStopped => isAr ? 'متوقف' : 'Stopped';
  String get instantToggleHint => isAr
      ? 'تشغيل وإيقاف وتعديل المنفذ فوراً بدون قطع الـ VPN'
      : 'Toggle or edit port instantly without disconnecting VPN';
  String get port => isAr ? 'المنفذ (Port)' : 'Port';
  String get edit => isAr ? 'تعديل' : 'Edit';
  String get editPort => isAr ? 'تعديل منفذ البروكسي' : 'Edit Proxy Port';
  String get portRangeError => isAr
      ? 'أدخل منفذاً بين $kKaserMinLanProxyPort و $kKaserMaxLanProxyPort'
      : 'Enter a port between $kKaserMinLanProxyPort and $kKaserMaxLanProxyPort';
  String get proxyDetails => isAr ? 'بيانات البروكسي' : 'Proxy Details';
  String get authNone => isAr ? 'Auth: None · بدون كلمة سر' : 'Auth: None';
  String get protocolHint => isAr
      ? 'أضف الـ IP والمنفذ في إعدادات الواي فاي على الجهاز الآخر (HTTP أو SOCKS5).'
      : 'Enter the IP and Port in the other device Wi-Fi proxy settings (HTTP or SOCKS5).';
  String get noAddresses => isAr
      ? 'لا يوجد عنوان شبكة محلية IPv4 متاح حالياً. شغّل الواي فاي أو نقطة الاتصال.'
      : 'No local IPv4 address detected. Turn on Wi-Fi or Hotspot.';
  String get copy => isAr ? 'نسخ' : 'Copy';
  String get copyIp => isAr ? 'نسخ IP' : 'Copy IP';
  String get copyPort => isAr ? 'نسخ Port' : 'Copy Port';
  String get copyHostPort => isAr ? 'نسخ IP:Port' : 'Copy host:port';
  String get showQr => isAr ? 'عرض QR' : 'Show QR';
  String get liveTraffic => isAr ? 'حركة البيانات المباشرة' : 'Live Traffic';
  String get reset => isAr ? 'تصفير' : 'Reset';
  String get sent => isAr ? 'المرسل (Sent)' : 'Sent';
  String get received => isAr ? 'المستلم (Recv)' : 'Received';
  String get current => isAr ? 'الحالي/ث' : 'Current';
  String get max => isAr ? 'الأقصى/ث' : 'Max';
  String get total => isAr ? 'الإجمالي' : 'Total';
  String get activeConnections => isAr ? 'اتصالات نشطة' : 'Active connections';
  String get totalConnections => isAr ? 'إجمالي الاتصالات' : 'Total connections';
  String get connectedDevices => isAr ? 'الأجهزة المتصلة' : 'Connected Devices';
  String get noDevices => isAr
      ? 'لم يتصل أي جهاز بعد. عند اتصال أي جهاز سيظهر هنا فوراً.'
      : 'No devices connected yet. Connected clients will appear here live.';

  String copiedValue(String value) => isAr ? 'تم النسخ: $value' : 'Copied: $value';

  String activeCountLabel(int count) => isAr ? '$count نشط' : '$count active';

  String interfaceLabel(String kind, String fallback) => switch (kind) {
        'hotspot' => isAr ? 'نقطة اتصال (Hotspot)' : 'Hotspot',
        'wifi' => isAr ? 'واي فاي (Wi-Fi)' : 'Wi-Fi',
        'usb' => isAr ? 'USB' : 'USB Tethering',
        'ethernet' => isAr ? 'إيثرنت (Ethernet)' : 'Ethernet',
        _ => fallback.isNotEmpty ? fallback : (isAr ? 'شبكة محلية' : 'LAN'),
      };

  String formatLastSeen(int lastSeenMs) {
    final diffSec = ((DateTime.now().millisecondsSinceEpoch - lastSeenMs) / 1000).floor();
    if (diffSec <= 2) return isAr ? 'الآن' : 'now';
    if (diffSec < 60) return '${diffSec}s';
    final diffMin = diffSec ~/ 60;
    if (diffMin < 60) return '${diffMin}m';
    return '${diffMin ~/ 60}h';
  }

  String errorText(String raw) {
    if (raw == 'invalid_port') return portRangeError;
    if (raw.toLowerCase().contains('address already in use') || raw.contains('EADDRINUSE')) {
      return isAr ? 'المنفذ مستخدم بالفعل — جرّب منفذاً آخر.' : 'Port is already in use — try another port.';
    }
    return isAr ? 'تعذّر تشغيل البروكسي: $raw' : 'Proxy error: $raw';
  }
}
