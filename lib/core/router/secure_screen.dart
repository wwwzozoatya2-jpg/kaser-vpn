import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Kaser VPN screenshot policy: screenshots, screen recording and the recents
/// thumbnail are blocked only where config contents (server links, keys,
/// addresses) can appear. Every other screen, including the enrollment ID
/// screen, allows screenshots.
class SecureRoutes {
  SecureRoutes._();

  static const _channel = MethodChannel('kaser.vpn/secure');

  /// Current-location prefixes that expose config contents.
  static const _prefixes = <String>[
    '/profiles', // config list and config details
    '/home/proxies', // proxy list and config details (server addresses)
    '/logs', // connection logs can carry server addresses
    '/settings/logs',
  ];

  static bool _locationSecure = false;
  static int _overlays = 0;
  static bool _applied = false;

  /// Driven by the GoRouter's routeInformationProvider, so it tracks real
  /// navigation instead of widget mount state (the shell's IndexedStack keeps
  /// inactive branch pages mounted).
  static void syncLocation(String location) {
    _locationSecure = _prefixes.any((p) => location == p || location.startsWith('$p/'));
    _apply();
  }

  /// A pushed dialog or bottom sheet showing config contents was opened or
  /// closed. Dialog routes mount only while visible, so mount state is
  /// accurate for them.
  static void overlay({required bool opened}) {
    _overlays += opened ? 1 : -1;
    if (_overlays < 0) _overlays = 0;
    _apply();
  }

  static void _apply() {
    final secure = _locationSecure || _overlays > 0;
    if (secure == _applied) return;
    _applied = secure;
    _channel.invokeMethod<void>('setSecure', {'secure': secure}).ignore();
  }
}

/// Marks a pushed dialog or bottom sheet as showing config contents:
/// screenshots blocked while mounted, allowed again on dispose.
class SecureOverlay extends StatefulWidget {
  const SecureOverlay({required this.child, super.key});

  final Widget child;

  @override
  State<SecureOverlay> createState() => _SecureOverlayState();
}

class _SecureOverlayState extends State<SecureOverlay> {
  @override
  void initState() {
    super.initState();
    SecureRoutes.overlay(opened: true);
  }

  @override
  void dispose() {
    SecureRoutes.overlay(opened: false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
