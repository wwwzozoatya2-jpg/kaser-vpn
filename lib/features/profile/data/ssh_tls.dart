import 'dart:convert';

/// Kaser: the servers we use answer TLS on the port instead of SSH, and the core runs the SSH
/// session inside that TLS layer when the outbound asks for it. A config that reaches us without
/// the ask — a plain ssh outbound on 443, or a tls block that says nothing about what to verify —
/// connects to nothing: the tunnel comes up, every dial through it fails, and not one byte moves.
///
/// Returns the config with those outbounds given a usable TLS block, or null when nothing needs
/// changing. The caller keeps his own file untouched and hands the core the returned text.
String? kaserSshTlsConfig(String raw) {
  final Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } catch (_) {
    return null;
  }
  if (decoded is! Map<String, dynamic>) return null;
  final outbounds = decoded['outbounds'];
  if (outbounds is! List) return null;

  var changed = false;
  for (final outbound in outbounds) {
    if (outbound is! Map<String, dynamic>) continue;
    if (outbound['type'] != 'ssh') continue;
    final server = outbound['server'];
    final port = _port(outbound['server_port']);
    final tls = outbound['tls'];
    final asksForTls = (tls is Map && tls['enabled'] == true) || port == 443;
    if (!asksForTls) continue;

    final next = tls is Map<String, dynamic> ? Map<String, dynamic>.from(tls) : <String, dynamic>{};
    var touched = false;
    if (next['enabled'] != true) {
      next['enabled'] = true;
      touched = true;
    }
    // The name goes in the handshake only when the config names one or the server is known: an
    // empty name with the chain checked is a handshake Go refuses to start at all.
    final name = next['server_name'];
    if ((name is! String || name.isEmpty) && server is String && server.isNotEmpty) {
      next['server_name'] = server;
      touched = true;
    }
    // These servers ship no chain anything can verify, which is what the TLS layer here has always
    // done: the session is encrypted, the certificate is not what proves the server.
    if (next['insecure'] != true) {
      next['insecure'] = true;
      touched = true;
    }
    if (touched) {
      outbound['tls'] = next;
      changed = true;
    }
  }
  if (!changed) return null;
  return jsonEncode(decoded);
}

int? _port(Object? value) {
  if (value is int) return value;
  if (value is String) return int.tryParse(value);
  return null;
}
