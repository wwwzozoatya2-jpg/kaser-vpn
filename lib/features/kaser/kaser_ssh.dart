import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _kKaserSshSystemChannel = MethodChannel('kaser.vpn/system');

/// SharedPreferences key storing per-server user SSH customization overrides.
const kKaserSshOverridesPrefsKey = 'kaser_ssh_custom_overrides_v1';

/// Supported SSH tunneling modes for `kaser-ssh://` entries.
enum KaserSshMode {
  direct('direct'),
  directPayload('direct_payload'),
  proxyPayload('proxy_payload'),
  tlsSni('tls_sni'),
  tlsPayload('tls_payload'),
  proxyTlsPayload('proxy_tls_payload');

  const KaserSshMode(this.wireName);
  final String wireName;

  static KaserSshMode fromWire(String? raw) {
    final normalized = (raw ?? 'direct').trim().toLowerCase().replaceAll('-', '_');
    if (normalized == 'ssl') return KaserSshMode.tlsSni;
    if (normalized == 'ssl_payload') return KaserSshMode.tlsPayload;
    if (normalized == 'proxy_tls_payload' || normalized == 'proxy_ssl_payload') {
      return KaserSshMode.proxyTlsPayload;
    }
    return KaserSshMode.values.firstWhere(
      (m) => m.wireName == normalized,
      orElse: () => KaserSshMode.direct,
    );
  }
}

/// Maps the 3 Custom SSH mode checkboxes (`Proxy`, `Payload`, `SNI`) to a [KaserSshMode].
KaserSshMode kaserModeFromFlags({
  required bool useProxy,
  required bool usePayload,
  required bool useSni,
}) {
  if (useProxy && usePayload && useSni) return KaserSshMode.proxyTlsPayload;
  if (useProxy && useSni && !usePayload) return KaserSshMode.tlsSni;
  if (useProxy && !useSni) return KaserSshMode.proxyPayload;
  if (!useProxy && usePayload && useSni) return KaserSshMode.tlsPayload;
  if (!useProxy && !usePayload && useSni) return KaserSshMode.tlsSni;
  if (!useProxy && usePayload && !useSni) return KaserSshMode.directPayload;
  return KaserSshMode.direct;
}

/// Inverse mapping from [KaserSshMode] to the 3 Custom SSH mode checkboxes (`Proxy`, `Payload`, `SNI`).
({bool useProxy, bool usePayload, bool useSni}) kaserFlagsFromMode(
  KaserSshMode mode, {
  bool hasProxy = false,
}) {
  switch (mode) {
    case KaserSshMode.direct:
      return (useProxy: false, usePayload: false, useSni: false);
    case KaserSshMode.directPayload:
      return (useProxy: false, usePayload: true, useSni: false);
    case KaserSshMode.proxyPayload:
      return (useProxy: true, usePayload: true, useSni: false);
    case KaserSshMode.tlsSni:
      return (useProxy: hasProxy, usePayload: false, useSni: true);
    case KaserSshMode.tlsPayload:
      return (useProxy: hasProxy, usePayload: true, useSni: true);
    case KaserSshMode.proxyTlsPayload:
      return (useProxy: true, usePayload: true, useSni: true);
  }
}

/// Parses a smart proxy string into `(host, port, user, pass)`.
/// Supports:
/// - `host:port` (e.g. `uwest.edu:80`)
/// - `host:port@user:pass` (e.g. `104.18.14.249:80@u:p:w` — `pass` may contain `:`)
/// - `[ipv6]:port` and `[ipv6]:port@user:pass`
/// - bare `host` (`port: 0`)
/// Returns `null` when [raw] is empty or malformed.
({String host, int port, String user, String pass})? kaserParseProxySpec(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;

  var hostPortPart = trimmed;
  var user = '';
  var pass = '';

  final atIdx = trimmed.indexOf('@');
  if (atIdx >= 0) {
    hostPortPart = trimmed.substring(0, atIdx).trim();
    final authPart = trimmed.substring(atIdx + 1);
    final colonIdx = authPart.indexOf(':');
    if (colonIdx >= 0) {
      user = authPart.substring(0, colonIdx);
      pass = authPart.substring(colonIdx + 1);
    } else {
      user = authPart;
    }
  }

  if (hostPortPart.isEmpty) return null;

  String host;
  var port = 0;

  if (hostPortPart.startsWith('[')) {
    final closeIdx = hostPortPart.indexOf(']');
    if (closeIdx < 0) return null;
    host = hostPortPart.substring(1, closeIdx).trim();
    final rest = hostPortPart.substring(closeIdx + 1).trim();
    if (rest.isNotEmpty) {
      if (!rest.startsWith(':')) return null;
      final portStr = rest.substring(1).trim();
      final parsedPort = int.tryParse(portStr);
      if (parsedPort == null || parsedPort < 1 || parsedPort > 65535) return null;
      port = parsedPort;
    }
  } else {
    final firstColon = hostPortPart.indexOf(':');
    final lastColon = hostPortPart.lastIndexOf(':');
    if (firstColon >= 0 && firstColon == lastColon) {
      host = hostPortPart.substring(0, firstColon).trim();
      final portStr = hostPortPart.substring(firstColon + 1).trim();
      if (portStr.isEmpty) {
        port = 0;
      } else {
        final parsedPort = int.tryParse(portStr);
        if (parsedPort == null || parsedPort < 1 || parsedPort > 65535) return null;
        port = parsedPort;
      }
    } else {
      host = hostPortPart;
      port = 0;
    }
  }

  if (host.isEmpty) return null;
  return (host: host, port: port, user: user, pass: pass);
}

/// A single rendered payload chunk to write onto the TCP/TLS stream.
class KaserPayloadChunk {
  const KaserPayloadChunk({required this.data, this.delayBeforeMs = 0});

  final String data;
  final int delayBeforeMs;

  List<int> get bytes => utf8.encode(data);
}

/// Returns a stable normalized server key for SSH override matching:
/// strips any trailing ` § <digits>` numbering suffix, trims, and lowercases.
String kaserSshOverrideKey(String tagOrName) {
  final withoutSuffix = tagOrName.replaceFirst(RegExp(r'\s*§\s*\d+\s*$'), '');
  return withoutSuffix.trim().toLowerCase();
}

/// Secret-safe view model exposed to the Custom SSH UI sheet.
/// Never contains host, port, user, pass, privateKey, privateKeyPassphrase, proxyUser, or proxyPass.
class KaserSshCustomView {
  const KaserSshCustomView({
    required this.key,
    required this.name,
    required this.allowCustom,
    required this.hasCustomOverride,
    required this.mode,
    required this.proxyHost,
    required this.proxyPort,
    required this.payload,
    required this.sni,
    required this.localPort,
  });

  final String key;
  final String name;
  final bool allowCustom;
  final bool hasCustomOverride;
  final KaserSshMode mode;
  final String proxyHost;
  final int proxyPort;
  final String payload;
  final String sni;
  final int localPort;

  /// Safe description for logging — contains zero host/proxy/credential/payload info.
  String toSanitizedSummary() =>
      'KaserSshCustomView(mode=${mode.wireName}, allowCustom=$allowCustom, customized=$hasCustomOverride, localPort=$localPort)';

  @override
  String toString() => toSanitizedSummary();

  Map<String, dynamic> toJson() => <String, dynamic>{
    'key': key,
    'name': name,
    'allow_custom': allowCustom,
    'has_custom_override': hasCustomOverride,
    'mode': mode.wireName,
    'proxy_host': proxyHost,
    'proxy_port': proxyPort,
    'payload': payload,
    'sni': sni,
    'local_port': localPort,
  };
}

/// User-customized SSH connection parameters persisted in [SharedPreferences].
/// Never stores or overrides locked server credentials (`host`, `port`, `sslPort`, `user`,
/// `pass`, `privateKey`, `privateKeyPassphrase`). Optional [proxyUser]/[proxyPass] are only
/// set when the user explicitly supplies `host:port@user:pass` in their custom proxy box.
class KaserSshOverride {
  const KaserSshOverride({
    required this.mode,
    this.proxyHost = '',
    this.proxyPort = 0,
    this.proxyUser,
    this.proxyPass,
    this.payload = '',
    this.sni = '',
    this.allowInsecure,
  });

  final KaserSshMode mode;
  final String proxyHost;
  final int proxyPort;
  final String? proxyUser;
  final String? proxyPass;
  final String payload;
  final String sni;
  final bool? allowInsecure;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'mode': mode.wireName,
    'proxy_host': proxyHost.trim(),
    'proxy_port': proxyPort,
    if (proxyUser != null) 'proxy_user': proxyUser,
    if (proxyPass != null) 'proxy_pass': proxyPass,
    'payload': payload,
    'sni': sni.trim(),
    if (allowInsecure != null) 'allow_insecure': allowInsecure,
  };

  static KaserSshOverride? fromJson(Map<String, dynamic> map) {
    final modeRaw = map['mode']?.toString();
    if (modeRaw == null || modeRaw.trim().isEmpty) return null;
    final proxyHost = (map['proxy_host'] ?? map['proxyHost'] ?? '').toString().trim();
    final proxyPort = _asInt(map['proxy_port'] ?? map['proxyPort']) ?? 0;
    final rawProxyUser = map['proxy_user'] ?? map['proxyUser'];
    final rawProxyPass = map['proxy_pass'] ?? map['proxyPass'];
    final String? proxyUser = rawProxyUser is String ? rawProxyUser : null;
    final String? proxyPass = rawProxyPass is String ? rawProxyPass : null;
    final payload = (map['payload'] ?? '').toString();
    final sni = (map['sni'] ?? '').toString().trim();
    final rawInsecure = map['allow_insecure'] ?? map['allowInsecure'];
    final bool? allowInsecure = rawInsecure is bool ? rawInsecure : null;
    return KaserSshOverride(
      mode: KaserSshMode.fromWire(modeRaw),
      proxyHost: proxyHost,
      proxyPort: proxyPort,
      proxyUser: proxyUser,
      proxyPass: proxyPass,
      payload: payload,
      sni: sni,
      allowInsecure: allowInsecure,
    );
  }
}

bool _parseAllowCustom(Object? raw) {
  if (raw == null) return true;
  if (raw is bool) return raw;
  if (raw is num) return raw != 0;
  if (raw is String) {
    final normalized = raw.trim().toLowerCase();
    if (normalized == 'false' || normalized == '0' || normalized == 'no') return false;
  }
  return true;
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
    this.sslPort = 0,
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
    this.allowCustom = true,
  });

  final String name;
  final String host;
  final int port;
  final int sslPort;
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
  final bool allowCustom;

  bool get usesPrivateKey => privateKey.trim().isNotEmpty;

  /// Safe description for logging — contains zero host/port/sslPort/credential/payload info.
  String toSanitizedSummary() => 'KaserSsh(mode=${mode.wireName}, localPort=$localPort)';

  /// Serializes for the private local Android/Desktop injector store (`kaser_ssh_injector.json`).
  Map<String, dynamic> toJson() => <String, dynamic>{
    'name': name,
    'host': host,
    'port': port,
    if (sslPort > 0) 'ssl_port': sslPort,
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
    'allow_custom': allowCustom,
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
      if (privateKeyPassphrase.trim().isNotEmpty) {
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
    final rawSslPort = _asInt(map['ssl_port'] ?? map['sslPort']) ?? 0;
    final sslPort = (rawSslPort >= 1 && rawSslPort <= 65535) ? rawSslPort : 0;
    final payload = (map['payload'] ?? '').toString();
    final parsedLocalPort = _asInt(map['local_port'] ?? map['localPort']) ?? localPort;
    final allowCustom = _parseAllowCustom(map['allow_custom'] ?? map['allowCustom']);

    return KaserSshEntry(
      name: name,
      host: host,
      port: port,
      sslPort: sslPort,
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
      allowCustom: allowCustom,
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

final _kWsHeaderRng = Random.secure();

String _generateWsKey() {
  final bytes = List<int>.generate(16, (_) => _kWsHeaderRng.nextInt(256));
  return base64Encode(bytes);
}

/// Ensures every HTTP request block that specifies `Upgrade: websocket` also includes
/// `Connection: Upgrade` (appending `, Upgrade` to an existing `Connection:` header if it
/// lacks the `upgrade` token) and RFC 6455 `Sec-WebSocket-Key` / `Sec-WebSocket-Version: 13`,
/// matching NetMod behavior (Cloudflare rejects WS upgrades without those headers with `400`).
String _ensureWebSocketHeaders(String payload, {String Function()? wsKeyGen}) {
  final gen = wsKeyGen ?? _generateWsKey;
  final sepRx = RegExp(r'\r\n\r\n|\n\n');
  final wsUpgradeRx = RegExp(r'(^|\r?\n)upgrade\s*:\s*websocket\b', caseSensitive: false);
  final connRx = RegExp(r'(^|\r?\n)(connection[ \t]*:[ \t]*)([^\r\n]*)', caseSensitive: false);
  final upgradeTokenRx = RegExp(r'\bupgrade\b', caseSensitive: false);
  final out = StringBuffer();
  var cursor = 0;

  String patchBlock(String block) {
    if (!wsUpgradeRx.hasMatch(block)) return block;
    final eol = block.contains('\r\n') ? '\r\n' : '\n';
    var next = block;
    final connMatch = connRx.firstMatch(next);
    if (connMatch == null) {
      next += '${eol}Connection: Upgrade';
    } else {
      final currentVal = connMatch.group(3)!.trimRight();
      if (!upgradeTokenRx.hasMatch(currentVal)) {
        final newVal = currentVal.isEmpty ? 'Upgrade' : '$currentVal, Upgrade';
        next = next.replaceRange(
          connMatch.start,
          connMatch.end,
          '${connMatch.group(1)}${connMatch.group(2)}$newVal',
        );
      }
    }
    final lower = next.toLowerCase();
    if (!lower.contains('sec-websocket-key:')) {
      next += '${eol}Sec-WebSocket-Key: ${gen()}';
    }
    if (!lower.contains('sec-websocket-version:')) {
      next += '${eol}Sec-WebSocket-Version: 13';
    }
    return next;
  }

  for (final m in sepRx.allMatches(payload)) {
    final block = payload.substring(cursor, m.start);
    out.write(patchBlock(block));
    out.write(m.group(0));
    cursor = m.end;
  }
  final tail = payload.substring(cursor);
  if (tail.isNotEmpty) {
    out.write(patchBlock(tail));
  }
  return out.toString();
}

/// Counts how many HTTP request headers appear in a rendered payload (supports double payloads).
int kaserCountHttpRequests(String renderedPayload) {
  final cleaned = renderedPayload.replaceAll(RegExp(r'\[(delay_split|split)\]', caseSensitive: false), '');
  final reqRx = RegExp(
    r'(?:^|\r?\n\r?\n|\n\n)\s*(?:GET|POST|HEAD|PUT|DELETE|OPTIONS|PATCH|CONNECT|TRACE)\s+\S+\s+HTTP/\d\.\d',
    caseSensitive: false,
  );
  final count = reqRx.allMatches(cleaned).length;
  return count > 0 ? count : 1;
}

/// Renders HTTP Injector / NetMod style payload placeholders into sequential write chunks.
///
/// Supports: `[crlf]`, `[lf]`, `[cr]`, `[host]`, `[port]`, `[host_port]`, `[protocol]`,
/// `[split]`, `[delay_split]`, `[ua]`, double payloads, and auto-injects RFC 6455 WebSocket
/// headers (`Sec-WebSocket-Key`, `Sec-WebSocket-Version: 13`) when `Upgrade: websocket` is used.
List<KaserPayloadChunk> kaserRenderSshPayload(
  String rawTemplate, {
  required String host,
  required int port,
  String proxyUser = '',
  String proxyPass = '',
  String userAgent = kKaserDefaultUserAgent,
  int delaySplitMs = 200,
  String Function()? wsKeyGen,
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

  // Ensure headers terminate properly if template doesn't already end with CRLF CRLF.
  final hasSplit = RegExp(r'\[(delay_split|split)\]', caseSensitive: false).hasMatch(template);
  if (!hasSplit && !template.endsWith('\r\n\r\n') && !template.endsWith('\n\n')) {
    template = template.endsWith('\r\n') ? '$template\r\n' : '$template\r\n\r\n';
  }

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

  // Auto-inject RFC 6455 WebSocket headers on any `Upgrade: websocket` request block.
  template = _ensureWebSocketHeaders(template, wsKeyGen: wsKeyGen);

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

Map<String, String> _decodeQueryParams(String query) {
  final params = <String, String>{};
  for (final part in query.split('&')) {
    if (part.isEmpty) continue;
    final eq = part.indexOf('=');
    final rawKey = eq >= 0 ? part.substring(0, eq) : part;
    final rawVal = eq >= 0 ? part.substring(eq + 1) : '';
    try {
      final key = Uri.decodeQueryComponent(rawKey);
      // decodeQueryComponent converts '+' to ' ' (application/x-www-form-urlencoded) and %XX to UTF-8.
      final val = Uri.decodeQueryComponent(rawVal);
      if (key.isNotEmpty) params[key] = val;
    } catch (_) {
      if (rawKey.isNotEmpty) params[rawKey] = rawVal.replaceAll('+', ' ');
    }
  }
  return params;
}

/// Decodes a `kaser-ssh://` URI (base64url/base64 JSON or inline JSON), a structured JSON line,
/// or an extended `ssh://user:pass@host:port?mode=proxy_payload&proxy_host=...&payload=...#name`
/// URI (converting `+` to spaces inside query parameters).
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
  if (trimmed.toLowerCase().startsWith('ssh://') && trimmed.contains('?')) {
    final parsed = Uri.tryParse(trimmed);
    if (parsed != null && parsed.hasQuery && parsed.host.isNotEmpty) {
      final q = _decodeQueryParams(parsed.query);
      final hasInjectorParams =
          q.containsKey('mode') ||
          q.containsKey('payload') ||
          q.containsKey('proxy_host') ||
          q.containsKey('proxyHost') ||
          q.containsKey('sni');
      if (hasInjectorParams) {
        final ui = parsed.userInfo;
        final colon = ui.indexOf(':');
        final user = colon >= 0 ? Uri.decodeComponent(ui.substring(0, colon)) : Uri.decodeComponent(ui);
        final pass = colon >= 0 ? Uri.decodeComponent(ui.substring(colon + 1)) : '';
        final frag = parsed.fragment.isNotEmpty ? Uri.decodeComponent(parsed.fragment) : '';
        return <String, dynamic>{
          ...q,
          'host': parsed.host,
          'port': parsed.hasPort ? parsed.port : 22,
          if (user.isNotEmpty) 'user': user,
          if (pass.isNotEmpty) 'pass': pass,
          if (frag.isNotEmpty && !q.containsKey('name')) 'name': frag,
        };
      }
    }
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

/// Private file path storing merged (panel + user override) SSH injector entries for Android & Desktop.
File kaserSshStoreFile(String workingDir) => File('$workingDir${Platform.pathSeparator}kaser_ssh_injector.json');

/// Private file path storing raw un-overridden panel SSH injector entries.
File kaserSshBaseStoreFile(String workingDir) =>
    File('$workingDir${Platform.pathSeparator}kaser_ssh_injector_base.json');

/// Pure merge function: applies [override] onto [base] ONLY when [base.allowCustom] is true
/// and [override] is non-null. Always preserves locked server credentials and identity
/// (`host`, `port`, `sslPort`, `user`, `pass`, `privateKey`, `privateKeyPassphrase`,
/// `alpn`, `localPort`, `name`, `allowCustom`). Preserves `base.proxyUser`/`base.proxyPass`
/// unless [override] explicitly supplies them (e.g. from `host:port@user:pass`).
/// When switching to a TLS mode with a custom non-empty `sni` and `override.allowInsecure == null`,
/// automatically sets `allowInsecure: true` so carrier SNI fronting does not fail cert mismatch.
KaserSshEntry kaserApplySshOverride(KaserSshEntry base, KaserSshOverride? override) {
  if (!base.allowCustom || override == null) return base;
  final trimmedSni = override.sni.trim();
  final isTlsMode =
      override.mode == KaserSshMode.tlsSni ||
      override.mode == KaserSshMode.tlsPayload ||
      override.mode == KaserSshMode.proxyTlsPayload;
  final effectiveAllowInsecure =
      override.allowInsecure ?? (isTlsMode && trimmedSni.isNotEmpty ? true : base.allowInsecure);
  return KaserSshEntry(
    name: base.name,
    host: base.host,
    port: base.port,
    sslPort: base.sslPort,
    user: base.user,
    pass: base.pass,
    privateKey: base.privateKey,
    privateKeyPassphrase: base.privateKeyPassphrase,
    mode: override.mode,
    sni: trimmedSni,
    alpn: base.alpn,
    allowInsecure: effectiveAllowInsecure,
    proxyHost: override.proxyHost.trim(),
    proxyPort: override.proxyPort,
    proxyUser: override.proxyUser ?? base.proxyUser,
    proxyPass: override.proxyPass ?? base.proxyPass,
    payload: override.payload,
    localPort: base.localPort,
    allowCustom: base.allowCustom,
  );
}

List<KaserSshEntry> _readSshEntriesFromFileSync(File file) {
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

List<KaserSshEntry> _loadBaseEntriesForMergeSync(String workingDir) {
  final baseFile = kaserSshBaseStoreFile(workingDir);
  if (baseFile.existsSync()) {
    return _readSshEntriesFromFileSync(baseFile);
  }
  // Upgrade fallback before the next /sub refresh creates kaser_ssh_injector_base.json.
  return _readSshEntriesFromFileSync(kaserSshStoreFile(workingDir));
}

Future<void> _writeEntriesFile(File file, List<KaserSshEntry> entries) async {
  if (entries.isEmpty) {
    if (await file.exists()) await file.delete();
    return;
  }
  await file.parent.create(recursive: true);
  final encoded = jsonEncode([for (final e in entries) e.toJson()]);
  await file.writeAsString(encoded, flush: true);
}

Future<void> _persistOverrides(Map<String, KaserSshOverride> overrides) async {
  final prefs = await SharedPreferences.getInstance();
  if (overrides.isEmpty) {
    await prefs.remove(kKaserSshOverridesPrefsKey);
  } else {
    final map = <String, dynamic>{
      for (final entry in overrides.entries) entry.key: entry.value.toJson(),
    };
    await prefs.setString(kKaserSshOverridesPrefsKey, jsonEncode(map));
  }
}

List<KaserSshEntry> _mergeEntriesWithOverrides(
  List<KaserSshEntry> baseEntries,
  Map<String, KaserSshOverride> overrides,
) {
  return [
    for (final base in baseEntries)
      kaserApplySshOverride(base, overrides[kaserSshOverrideKey(base.name)]),
  ];
}

/// Loads persisted per-server SSH customization overrides from [SharedPreferences].
Future<Map<String, KaserSshOverride>> kaserLoadSshOverrides() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(kKaserSshOverridesPrefsKey);
    if (raw == null || raw.isEmpty) return {};
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) return {};
    final out = <String, KaserSshOverride>{};
    for (final entry in decoded.entries) {
      final value = entry.value;
      if (value is! Map<String, dynamic>) continue;
      final parsed = KaserSshOverride.fromJson(value);
      final normalizedKey = kaserSshOverrideKey(entry.key);
      if (parsed != null && normalizedKey.isNotEmpty) {
        out[normalizedKey] = parsed;
      }
    }
    return out;
  } catch (_) {
    return {};
  }
}

/// Persists raw panel entries to `kaser_ssh_injector_base.json`, merges any saved user
/// overrides into `kaser_ssh_injector.json`, and notifies the active Android VPN service
/// to reload listeners cleanly. Never deletes saved user overrides on an empty panel save.
Future<void> kaserSaveSshStore(String workingDir, List<KaserSshEntry> entries) async {
  await _writeEntriesFile(kaserSshBaseStoreFile(workingDir), entries);
  if (entries.isEmpty) {
    await _writeEntriesFile(kaserSshStoreFile(workingDir), const []);
  } else {
    final overrides = await kaserLoadSshOverrides();
    final merged = _mergeEntriesWithOverrides(entries, overrides);
    await _writeEntriesFile(kaserSshStoreFile(workingDir), merged);
  }
  kaserNotifySshInjectorReload();
}

/// Saves a user customization override for [serverKey], re-merges over the base panel store,
/// writes `kaser_ssh_injector.json`, and triggers Android reload.
Future<void> kaserSaveSshOverride(
  String workingDir,
  String serverKey,
  KaserSshOverride override,
) async {
  final key = kaserSshOverrideKey(serverKey);
  if (key.isEmpty) return;

  final baseFile = kaserSshBaseStoreFile(workingDir);
  final baseEntries = _loadBaseEntriesForMergeSync(workingDir);
  // Snapshot pre-override entries on upgraded installs so reset restores original panel settings.
  if (!baseFile.existsSync() && baseEntries.isNotEmpty) {
    await _writeEntriesFile(baseFile, baseEntries);
  }

  final overrides = await kaserLoadSshOverrides();
  overrides[key] = override;
  await _persistOverrides(overrides);

  final merged = _mergeEntriesWithOverrides(baseEntries, overrides);
  await _writeEntriesFile(kaserSshStoreFile(workingDir), merged);
  kaserNotifySshInjectorReload();
}

/// Removes the user customization override for [serverKey], re-merges from the base panel store,
/// writes `kaser_ssh_injector.json`, and triggers Android reload.
Future<void> kaserResetSshOverride(String workingDir, String serverKey) async {
  final key = kaserSshOverrideKey(serverKey);
  final overrides = await kaserLoadSshOverrides();
  overrides.remove(key);
  await _persistOverrides(overrides);

  final baseEntries = _loadBaseEntriesForMergeSync(workingDir);
  final merged = _mergeEntriesWithOverrides(baseEntries, overrides);
  await _writeEntriesFile(kaserSshStoreFile(workingDir), merged);
  kaserNotifySshInjectorReload();
}

/// Returns secret-safe [KaserSshCustomView] entries combining base panel config and user overrides.
Future<List<KaserSshCustomView>> kaserListCustomSshViews(String workingDir) async {
  final baseEntries = _loadBaseEntriesForMergeSync(workingDir);
  if (baseEntries.isEmpty) return const [];
  final overrides = await kaserLoadSshOverrides();
  final out = <KaserSshCustomView>[];
  for (final base in baseEntries) {
    final key = kaserSshOverrideKey(base.name);
    final override = overrides[key];
    final hasCustom = base.allowCustom && override != null;
    final effective = kaserApplySshOverride(base, override);
    out.add(
      KaserSshCustomView(
        key: key,
        name: base.name,
        allowCustom: base.allowCustom,
        hasCustomOverride: hasCustom,
        mode: effective.mode,
        proxyHost: effective.proxyHost,
        proxyPort: effective.proxyPort,
        payload: effective.payload,
        sni: effective.sni,
        localPort: base.localPort,
      ),
    );
  }
  return out;
}

/// Asks the active Android VPN service to reload `kaser_ssh_injector.json` without restarting the tunnel.
void kaserNotifySshInjectorReload() {
  if (!Platform.isAndroid) return;
  try {
    unawaited(_kKaserSshSystemChannel.invokeMethod<void>('reload_ssh_injector').catchError((Object _) {}));
  } catch (_) {}
}

/// Reads persisted (merged) SSH injector entries from the app-private working directory.
List<KaserSshEntry> kaserLoadSshStoreSync(String workingDir) =>
    _readSshEntriesFromFileSync(kaserSshStoreFile(workingDir));

const _kEmptyListOrStringSshFields = <String>['host_key', 'host_key_algorithms'];
const _kEmptyStringSshFields = <String>[
  'private_key',
  'private_key_path',
  'private_key_passphrase',
  'client_version',
];

bool _stripEmptySshFields(Map<String, dynamic> ob) {
  var changed = false;
  for (final key in _kEmptyListOrStringSshFields) {
    if (!ob.containsKey(key)) continue;
    final val = ob[key];
    if (val == null) {
      ob.remove(key);
      changed = true;
    } else if (val is String) {
      final trimmed = val.trim();
      if (trimmed.isEmpty) {
        ob.remove(key);
        changed = true;
      } else if (trimmed != val) {
        ob[key] = trimmed;
        changed = true;
      }
    } else if (val is List) {
      final cleaned = <String>[];
      var listChanged = false;
      for (final item in val) {
        if (item == null) {
          listChanged = true;
          continue;
        }
        final trimmed = item.toString().trim();
        if (trimmed.isEmpty) {
          listChanged = true;
          continue;
        }
        if (item is! String || trimmed != item) {
          listChanged = true;
        }
        cleaned.add(trimmed);
      }
      if (cleaned.isEmpty) {
        ob.remove(key);
        changed = true;
      } else if (listChanged) {
        ob[key] = cleaned;
        changed = true;
      }
    }
  }
  for (final key in _kEmptyStringSshFields) {
    if (!ob.containsKey(key)) continue;
    final val = ob[key];
    if (val == null || (val is String && val.trim().isEmpty)) {
      ob.remove(key);
      changed = true;
    }
  }
  return changed;
}

/// Patches a parsed sing-box JSON config for `ssh` / `kaser-ssh` entries:
/// 1. Replaces placeholder `password` with `private_key` (and passphrase) on matching outbounds.
/// 2. Strips empty optional SSH fields that break `sing-box 1.13.0` on all `ssh` outbounds.
/// 3. When [addDirectBypass] is true (Desktop), adds `route.rules` bypass entries for real SSH /
///    proxy hosts & IPs so local injector sockets never loop back into TUN.
/// Returns patched JSON string, or null when no changes are needed.
String? kaserPatchSingBoxForSsh(
  String rawConfigJson,
  List<KaserSshEntry> entries, {
  bool addDirectBypass = false,
}) {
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
      if (ob['server'] == '127.0.0.1') {
        final port = _asInt(ob['server_port']);
        final entry = port == null ? null : byLocalPort[port];
        if (entry != null && entry.usesPrivateKey) {
          ob.remove('password');
          ob['private_key'] = entry.privateKey;
          if (entry.privateKeyPassphrase.trim().isNotEmpty) {
            ob['private_key_passphrase'] = entry.privateKeyPassphrase;
          }
          changed = true;
        }
      }
      if (_stripEmptySshFields(ob)) {
        changed = true;
      }
    }
  }

  if (addDirectBypass && entries.isNotEmpty) {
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
