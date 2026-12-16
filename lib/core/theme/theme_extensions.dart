import 'package:flutter/material.dart';

class ConnectionButtonTheme extends ThemeExtension<ConnectionButtonTheme> {
  const ConnectionButtonTheme({this.idleColor, this.connectedColor});

  final Color? idleColor;
  final Color? connectedColor;

  /// Kaser: the button idles in slate and glows emerald once the tunnel is up, so the strongest
  /// colour on the home screen is the one that means "connected".
  static const ConnectionButtonTheme dark = ConnectionButtonTheme(
    idleColor: Color(0xFF38BDF8),
    connectedColor: Color(0xFF10B981),
  );

  static const ConnectionButtonTheme light = ConnectionButtonTheme(
    idleColor: Color(0xFF0284C7),
    connectedColor: Color(0xFF059669),
  );

  @override
  ThemeExtension<ConnectionButtonTheme> copyWith({Color? idleColor, Color? connectedColor}) => ConnectionButtonTheme(
    idleColor: idleColor ?? this.idleColor,
    connectedColor: connectedColor ?? this.connectedColor,
  );

  @override
  ThemeExtension<ConnectionButtonTheme> lerp(covariant ThemeExtension<ConnectionButtonTheme>? other, double t) {
    if (other is! ConnectionButtonTheme) {
      return this;
    }
    return ConnectionButtonTheme(
      idleColor: Color.lerp(idleColor, other.idleColor, t),
      connectedColor: Color.lerp(connectedColor, other.connectedColor, t),
    );
  }
}
