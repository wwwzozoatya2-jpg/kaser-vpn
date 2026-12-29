import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

const _kKaserSshSystemChannel = MethodChannel('kaser.vpn/system');

/// Supported SSH tunneling modes for `kaser-ssh://` entries.
enum KaserSshMode {
  direct('direct'),
  directPayload('direct_payload'),
  proxyPayload('proxy_payload'),
  tlsSni('tls_sni'),
  tlsPayload('tls_payload');

  const KaserSshMode(this.wireName);
  final String wireName;

  static KaserSshMode fromWire(String? raw) {
    final normalized = (raw ?? 'direct').trim().toLowerCase().replaceAll('-', '_');
    return KaserSshMode.values.firstWhere(
      (m) => m.wireName == normalized,
      orElse: () => KaserSshMode.direct,
    );
  }
}

/// A single rendered payload chunk to write onto the TCP/TLS stream.
class KaserPayloadChunk {
  const KaserPayloadChunk({required this.data, this.delayBeforeMs = 0});

  final String data;
  final int delayBeforeMs;

  List<int> get bytes => utf8.encode(data);
}

/// Decrypted `kaser-ssh` server configuration. Never pass [toJson] or fields to logs/UI.
class KaserSshEntry {
  const KaserSshEntry({
    required this.name,
    required this.host,
    required this.port,
    required this.user,
    required this.mode,
    required this.localPort,
    this.pass = '',
    this.privateKey = '',
    this.privateKeyPassphrase = '',
    this.sni = '',
    this.alpn = const [],
    this.allowInsecure = false,
    this.proxyHost = '',
    this.proxyPort = 0,
    this.proxyUser = '',
    this.proxyPass = '',
    this.payload = '',
  });

  final String name;
  final String host;
  final int port;
  final String user;
  final String pass;
  final String privateKey;
  final String privateKeyPassphrase;
  final KaserSshMode mode;
  final String sni;
  final List<String> alpn;
  final bool allowInsecure;
  final String proxyHost;
  final int proxyPort;
  final String proxyUser;
  final String proxyPass;
  final String payload;
  final int localPort;

  bool get usesPrivateKey => privateKey.trim().isNotEmpty;

  /// Safe description for logging — contains zero host/credential/payload info.
  String toSanitizedSummary() => 'KaserSsh(mode=${mode.wireName}, localPort=$localPort)';

  /// Serializes for the private local Android/Desktop injector store (`kaser_ssh_injector.json`).
  Map<String, dynamic> toJson() => <String, dynamic>{
    'name': name,
    'host': host,
    'port': port,
    'user': user,
    'pass': pass,
    'private_key': privateKey,
    'private_key_passphrase': privateKeyPassphrase,
    'mode': mode.wireName,
    'sni': sni,
    'alpn': alpn,
    'allow_insecure': allowInsecure,
    'proxy_host': proxyHost,
    'proxy_port': proxyPort,
    'proxy_user': proxyUser,
    'proxy_pass': proxyPass,
    'payload': payload,
    'local_port': localPort,
  };

  /// Generates the stub `ssh://` URI pointing at `127.0.0.1:<localPort>` so `sing-box`
  /// and `core.parse()` register the outbound seamlessly with VLESS/VMess servers.
  String toLocalStubUri() {
    final encUser = Uri.encodeComponent(user.isEmpty ? 'user' : user);
    final encPass = Uri.encodeComponent(usesPrivateKey ? '__kaser_pk__' : pass);
    final encName = Uri.encodeComponent(name);
    return 'ssh://$encUser:$encPass@127.0.0.1:$localPort#$encName';
  }

  /// Generates a standard `sing-box` `ssh` outbound JSON object pointing at `127.0.0.1:<localPort>`.
  Map<String, dynamic> toSingBoxOutbound() {
    final out = <String, dynamic>{
      'type': 'ssh',
      'tag': name,
      'server': '127.0.0.1',
      'server_port': localPort,
      'user': user,
    };
    if (usesPrivateKey) {
      out['private_key'] = privateKey;
      if (privateKeyPassphrase.isNotEmpty) {
        out['private_key_passphrase'] = privateKeyPassphrase;
      }
    } else {
      out['password'] = pass;
    }
    return out;
  }

  static KaserSshEntry? fromJson(Map<String, dynamic> map, {required int localPort}) {
    final host = (map['host'] ?? '').toString().trim();
    final port = _asInt(map['port']) ?? 22;
    final user = (map['user'] ?? '').toString();
    if (host.isEmpty || port <= 0 || port > 65535 || user.isEmpty) return null;

    final pass = (map['pass'] ?? map['password'] ?? '').toString();
    final privateKey = (map['private_key'] ?? map['privateKey'] ?? '').toString();
    final privateKeyPass = (map['private_key_passphrase'] ?? '').toString();
    if (pass.isEmpty && privateKey.trim().isEmpty) return null;

    final rawName = (map['name'] ?? map['ps'] ?? map['tag'] ?? '').toString().trim();
    final name = rawName.isEmpty ? 'SSH' : rawName;
    final mode = KaserSshMode.fromWire(map['mode']?.toString());
    final sni = (map['sni'] ?? '').toString().trim();
    final rawAlpn = map['alpn'];
    final alpn = rawAlpn is List
        ? rawAlpn.map((e) => e.toString().trim()).where((e) => e.isNotEmpty).toList()
        : rawAlpn is String
        ? rawAlpn.split(',').map((e) => e.trim()).where((e) => e.isNotEmpty).toList()
        : const <String>[];
    final allowInsecure = map['allow_insecure'] == true || map['allowInsecure'] == true || map['insecure'] == true;
    final proxyHost = (map['proxy_host'] ?? map['proxyHost'] ?? '').toString().trim();
    final proxyPort = _asInt(map['proxy_port'] ?? map['proxyPort']) ?? 0;
    final proxyUser = (map['proxy_user'] ?? map['proxyUser'] ?? '').toString();
    final proxyPass = (map['proxy_pass'] ?? map['proxyPass'] ?? '').toString();
    final payload = (map['payload'] ?? '').toString();
    final parsedLocalPort = _asInt(map['local_port'] ?? map['localPort']) ?? localPort;

    return KaserSshEntry(
      name: name,
      host: host,
      port: port,
      user: user,
      pass: pass,
      privateKey: privateKey,
      privateKeyPassphrase: privateKeyPass,
      mode: mode,
      sni: sni,
      alpn: alpn,
      allowInsecure: allowInsecure,
      proxyHost: proxyHost,
      proxyPort: proxyPort,
      proxyUser: proxyUser,
      proxyPass: proxyPass,
      payload: payload,
      localPort: parsedLocalPort,
    );
  }
}

int? _asInt(Object? v) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v.trim());
  return null;
}

const kKaserDefaultUserAgent =
    'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36';

/// Renders HTTP Injector / NetMod style payload placeholders into sequential write chunks.
///
/// Supports: `[crlf]`, `[lf]`, `[cr]`, `[host]`, `[port]`, `[host_port]`, `[protocol]`,
/// `[split]`, `[delay_split]`, `[ua]`.
List<KaserPayloadChunk> kaserRenderSshPayload(
  String rawTemplate, {
  required String host,
  required int port,
  String proxyUser = '',
  String proxyPass = '',
  String userAgent = kKaserDefaultUserAgent,
  int delaySplitMs = 200,
}) {
  var template = rawTemplate.isEmpty
      ? 'CONNECT [host_port] [protocol][crlf]Host: [host_port][crlf][crlf]'
      : rawTemplate;

  final hostPort = '$host:$port';
  String replaceToken(String input, String token, String value) =>
      input.replaceAll(RegExp(RegExp.escape(token), caseSensitive: false), value);

  // Value substitutions first.
  template = replaceToken(template, '[host_port]', hostPort);
  template = replaceToken(template, '[host]', host);
  template = replaceToken(template, '[port]', '$port');
  template = replaceToken(template, '[protocol]', 'HTTP/1.1');
  template = replaceToken(template, '[ua]', userAgent);
  template = replaceToken(template, '[crlf]', '\r\n');
  template = replaceToken(template, '[lf]', '\n');
  template = replaceToken(template, '[cr]', '\r');

  // Inject Proxy-Authorization header when proxy credentials are provided and not already present.
  if (proxyUser.isNotEmpty && !template.toLowerCase().contains('proxy-authorization:')) {
    final basic = base64Encode(utf8.encode('$proxyUser:$proxyPass'));
    final header = 'Proxy-Authorization: Basic $basic\r\n';
    final endHeaders = template.indexOf('\r\n\r\n');
    if (endHeaders >= 0) {
      template = '${template.substring(0, endHeaders)}\r\n$header\r\n${template.substring(endHeaders + 4)}';
    } else {
      final firstLf = template.indexOf('\r\n');
      if (firstLf >= 0) {
        template = '${template.substring(0, firstLf + 2)}$header${template.substring(firstLf + 2)}';
      }
    }
  }

  // Ensure headers terminate properly if template doesn't already end with CRLF CRLF.
  final hasSplit = RegExp(r'\[(delay_split|split)\]', caseSensitive: false).hasMatch(template);
  if (!hasSplit && !template.endsWith('\r\n\r\n') && !template.endsWith('\n\n')) {
    template = template.endsWith('\r\n') ? '$template\r\n' : '$template\r\n\r\n';
  }

  // Split into sequential write chunks honoring [split] and [delay_split].
  final splitRx = RegExp(r'\[(delay_split|split)\]', caseSensitive: false);
  final chunks = <KaserPayloadChunk>[];
  var cursor = 0;
  var nextDelay = 0;
  for (final match in splitRx.allMatches(template)) {
    final part = template.substring(cursor, match.start);
    if (part.isNotEmpty) {
      chunks.add(KaserPayloadChunk(data: part, delayBeforeMs: nextDelay));
    }
    final marker = match.group(1)!.toLowerCase();
    nextDelay = marker == 'delay_split' ? delaySplitMs : 0;
    cursor = match.end;
  }
  final tail = template.substring(cursor);
  if (tail.isNotEmpty) {
    chunks.add(KaserPayloadChunk(data: tail, delayBeforeMs: nextDelay));
  }
  if (chunks.isEmpty) {
    chunks.add(KaserPayloadChunk(data: template));
  }
  return chunks;
}

/// Decodes a `kaser-ssh://` URI (base64url/base64 JSON or inline JSON) into a map.
Map<String, dynamic>? _decodeKaserSshLine(String line) {
  final trimmed = line.trim();
  if (trimmed.toLowerCase().startsWith('kaser-ssh://')) {
    final body = trimmed.substring('kaser-ssh://'.length).split('#').first.trim();
    if (body.isEmpty) return null;
    if (body.startsWith('{')) {
      final decoded = jsonDecode(body);
      return decoded is Map<String, dynamic> ? decoded : null;
    }
    var b64 = body.replaceAll('-', '+').replaceAll('_', '/').replaceAll(RegExp(r'\s+'), '');
    final mod = b64.length % 4;
    if (mod > 0) b64 += '=' * (4 - mod);
    final jsonText = utf8.decode(base64Decode(b64));
    final decoded = jsonDecode(jsonText);
    return decoded is Map<String, dynamic> ? decoded : null;
  }
  if (trimmed.startsWith('{') && trimmed.endsWith('}')) {
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map<String, dynamic> &&
          (decoded['type']?.toString().toLowerCase() == 'kaser-ssh' ||
              decoded['type']?.toString().toLowerCase() == 'kaser_ssh')) {
        return decoded;
      }
    } catch (_) {}
  }
  return null;
}

/// Extracts all `kaser-ssh://` / JSON entries from a decrypted subscription payload,
/// replacing each with a local loopback `ssh://127.0.0.1:<port>` stub URI while leaving
/// standard VLESS/VMess/Trojan/SS lines completely untouched.
({String cleanConfig, List<KaserSshEntry> sshEntries}) kaserExtractSshEntries(
  String plaintext, {
  int basePort = 18401,
}) {
  final outLines = <String>[];
  final entries = <KaserSshEntry>[];
  var nextPort = basePort;

  for (final rawLine in plaintext.split('\n')) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;
    try {
      final map = _decodeKaserSshLine(line);
      if (map != null) {
        final entry = KaserSshEntry.fromJson(map, localPort: nextPort);
        if (entry != null) {
          entries.add(entry);
          outLines.add(entry.toLocalStubUri());
          nextPort = entry.localPort >= nextPort ? entry.localPort + 1 : nextPort + 1;
          continue;
        }
        // Invalid kaser-ssh line: drop silently instead of feeding raw credentials to core.parse().
        continue;
      }
    } catch (_) {
      if (line.toLowerCase().startsWith('kaser-ssh://')) continue;
    }
    outLines.add(line);
  }

  return (cleanConfig: outLines.join('\n'), sshEntries: entries);
}

/// Private file path storing decrypted SSH injector entries for Android `BoxService` & Desktop.
File kaserSshStoreFile(String workingDir) => File('$workingDir${Platform.pathSeparator}kaser_ssh_injector.json');

/// Persists SSH injector entries to disk inside the app-private working directory,
/// and notifies the running Android VPN service (if active) to reload listeners cleanly.
Future<void> kaserSaveSshStore(String workingDir, List<KaserSshEntry> entries) async {
  final file = kaserSshStoreFile(workingDir);
  if (entries.isEmpty) {
    if (await file.exists()) await file.delete();
  } else {
    await file.parent.create(recursive: true);
    final encoded = jsonEncode([for (final e in entries) e.toJson()]);
    await file.writeAsString(encoded, flush: true);
  }
  kaserNotifySshInjectorReload();
}

/// Asks the active Android VPN service to reload `kaser_ssh_injector.json` without restarting the tunnel.
void kaserNotifySshInjectorReload() {
  if (!Platform.isAndroid) return;
  try {
    unawaited(_kKaserSshSystemChannel.invokeMethod<void>('reload_ssh_injector').catchError((Object _) {}));
  } catch (_) {}
}

/// Reads persisted SSH injector entries from the app-private working directory.
List<KaserSshEntry> kaserLoadSshStoreSync(String workingDir) {
  final file = kaserSshStoreFile(workingDir);
  if (!file.existsSync()) return const [];
  try {
    final decoded = jsonDecode(file.readAsStringSync());
    if (decoded is! List) return const [];
    final out = <KaserSshEntry>[];
    var nextPort = 18401;
    for (final item in decoded) {
      if (item is Map<String, dynamic>) {
        final entry = KaserSshEntry.fromJson(item, localPort: nextPort);
        if (entry != null) {
          out.add(entry);
          nextPort = entry.localPort >= nextPort ? entry.localPort + 1 : nextPort + 1;
        }
      }
    }
    return out;
  } catch (_) {
    return const [];
  }
}

/// Patches a parsed sing-box JSON config for `kaser-ssh` entries:
/// 1. Replaces placeholder `password` with `private_key` (and passphrase) on matching outbounds.
/// 2. When [addDirectBypass] is true (Desktop), adds `route.rules` bypass entries for real SSH /
///    proxy hosts & IPs so local injector sockets never loop back into TUN.
/// Returns patched JSON string, or null when no changes are needed.
String? kaserPatchSingBoxForSsh(
  String rawConfigJson,
  List<KaserSshEntry> entries, {
  bool addDirectBypass = false,
}) {
  if (entries.isEmpty) return null;
  final Object? decoded;
  try {
    decoded = jsonDecode(rawConfigJson);
  } catch (_) {
    return null;
  }
  if (decoded is! Map<String, dynamic>) return null;

  var changed = false;
  final byLocalPort = {for (final e in entries) e.localPort: e};
  final outbounds = decoded['outbounds'];
  if (outbounds is List) {
    for (final ob in outbounds) {
      if (ob is! Map<String, dynamic>) continue;
      if (ob['type'] != 'ssh') continue;
      if (ob['server'] != '127.0.0.1') continue;
      final port = _asInt(ob['server_port']);
      if (port == null) continue;
      final entry = byLocalPort[port];
      if (entry == null) continue;
      if (entry.usesPrivateKey) {
        ob.remove('password');
        ob['private_key'] = entry.privateKey;
        if (entry.privateKeyPassphrase.isNotEmpty) {
          ob['private_key_passphrase'] = entry.privateKeyPassphrase;
        }
        changed = true;
      }
    }
  }

  if (addDirectBypass) {
    final ips = <String>{};
    final domains = <String>{};
    final ipv4Rx = RegExp(r'^(?:\d{1,3}\.){3}\d{1,3}$');
    for (final e in entries) {
      for (final candidate in [e.host, e.proxyHost]) {
        final h = candidate.trim();
        if (h.isEmpty || h == '127.0.0.1' || h == 'localhost') continue;
        if (ipv4Rx.hasMatch(h) || h.contains(':')) {
          ips.add(h.contains(':') ? h : '$h/32');
        } else {
          domains.add(h);
        }
      }
    }
    if (ips.isNotEmpty || domains.isNotEmpty) {
      final route = decoded['route'] is Map<String, dynamic>
          ? Map<String, dynamic>.from(decoded['route'] as Map<String, dynamic>)
          : <String, dynamic>{};
      final rules = route['rules'] is List ? List<dynamic>.from(route['rules'] as List) : <dynamic>[];
      final bypassRule = <String, dynamic>{
        'outbound': 'direct',
        if (ips.isNotEmpty) 'ip_cidr': ips.toList(),
        if (domains.isNotEmpty) 'domain': domains.toList(),
      };
      rules.insert(0, bypassRule);
      route['rules'] = rules;
      decoded['route'] = route;
      changed = true;
    }
  }

  return changed ? jsonEncode(decoded) : null;
}
