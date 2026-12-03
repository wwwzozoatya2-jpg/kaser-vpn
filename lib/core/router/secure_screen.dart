import 'package:flutter/widgets.dart';

/// Kaser VPN screenshot policy.
///
/// Owner decision (Abdelaziz, 2026-12-03): screenshots, screen recording and
/// the recents thumbnail are ALLOWED in the whole app, including screens that
/// show config contents. The per-screen hooks stay in place (MainActivity's
/// kaser.vpn/secure channel and the SecureOverlay wrappers) but nothing ever
/// turns the flag on. To re-enable protection on config screens later, restore
/// the bodies of [SecureRoutes.syncLocation] and [SecureRoutes.overlay] from
/// git history (commit 1564162a).
class SecureRoutes {
  SecureRoutes._();

  static void syncLocation(String location) {
    // Screenshots allowed everywhere - owner decision, see class comment.
  }

  static void overlay({required bool opened}) {
    // Screenshots allowed everywhere - owner decision, see class comment.
  }
}

/// No-op wrapper kept so existing call sites compile unchanged.
class SecureOverlay extends StatelessWidget {
  const SecureOverlay({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context) => child;
}
