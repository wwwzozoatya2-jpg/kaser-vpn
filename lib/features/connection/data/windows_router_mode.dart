import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

/// Router (whole network) mode on Windows.
///
/// The tunnel is the app's normal VPN; on top of it Windows' Internet Connection Sharing carries a
/// second network adapter's traffic into the tunnel, so the other devices need no proxy address and
/// no client app. Windows, not this app, does the NAT, the DHCP leases and the DNS.
///
/// The privileged half lives in `assets/router_mode.ps1`, which asks for the administrator prompt
/// itself. It journals everything it turns on before it turns it on, rolls back on any error, and
/// tears the previous run down before it starts again, so a crash cannot leave the machine routing
/// half way.
class WindowsRouterMode {
  WindowsRouterMode._();

  static const _asset = 'assets/router_mode.ps1';
  static const _scriptName = 'kaser_router_mode.ps1';

  /// Enables router mode. Throws [WindowsRouterModeFailure] with the reason when it could not be
  /// fully enabled; the script has already switched off whatever it applied in that case.
  static Future<void> enable() async {
    await _run('enable');
  }

  /// Switches router mode off and gives the devices adapter back to DHCP. Never throws: a failed
  /// teardown is retried by the next [enable], which starts by clearing the last run.
  static Future<void> disable() async {
    try {
      await _run('disable');
    } on WindowsRouterModeFailure {
      // the journal stays behind and the next enable clears it
    } on ProcessException {
      // powershell itself is gone; nothing more this app can do here
    }
  }

  /// Whether a previous run left router mode on (a crash, or the app killed while connected).
  static Future<bool> isEnabled() async {
    try {
      final output = await _run('status');
      return output.contains('enabled=true');
    } on WindowsRouterModeFailure {
      return false;
    } on ProcessException {
      return false;
    }
  }

  static Future<String> _run(String action) async {
    if (!Platform.isWindows) {
      throw const WindowsRouterModeFailure('Router mode is only available on Windows.');
    }
    final script = await _materializeScript();
    final result = await Process.run('powershell.exe', [
      '-NoProfile',
      '-ExecutionPolicy',
      'Bypass',
      '-File',
      script.path,
      '-Action',
      action,
    ]);
    final stdout = '${result.stdout}'.trim();
    final stderr = '${result.stderr}'.trim();
    if (result.exitCode == 0) return stdout;
    throw WindowsRouterModeFailure(_reason(result.exitCode, stdout, stderr));
  }

  /// The reason the script reported, in the words it printed, so the app can show it as it is.
  static String _reason(int exitCode, String stdout, String stderr) {
    for (final line in stdout.split('\n')) {
      final trimmed = line.trim();
      if (!trimmed.startsWith('RESULT: ')) continue;
      final body = trimmed.substring('RESULT: '.length);
      final space = body.indexOf(' ');
      if (space < 0) continue;
      return body.substring(space + 1).trim();
    }
    if (stderr.isNotEmpty) return stderr;
    switch (exitCode) {
      case 2:
        return 'Administrator permission was not given, so router mode was not enabled.';
      case 3:
        return 'Router mode needs a second network adapter for the other devices.';
      case 4:
        return 'Router mode could not be enabled and was switched off again.';
      default:
        return 'Router mode could not be enabled.';
    }
  }

  /// Writes the script out of the bundle so PowerShell can run it from a file: a file needs no
  /// quoting of its own, and the path is the same on every launch.
  static Future<File> _materializeScript() async {
    final file = File(p.join(Directory.systemTemp.path, _scriptName));
    final source = await rootBundle.loadString(_asset);
    if (!file.existsSync() || file.readAsStringSync() != source) {
      await file.writeAsString(source);
    }
    return file;
  }
}

class WindowsRouterModeFailure implements Exception {
  const WindowsRouterModeFailure(this.message);

  final String message;

  @override
  String toString() => message;
}
