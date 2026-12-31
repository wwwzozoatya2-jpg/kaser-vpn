import 'dart:convert';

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

/// Kaser: the servers we use answer TLS on the port instead of SSH, and the core runs the SSH
/// session inside that TLS layer when the outbound asks for it. A config that reaches us without
/// the ask — a plain ssh outbound on 443, or a tls block that says nothing about what to verify —
/// connects to nothing: the tunnel comes up, every dial through it fails, and not one byte moves.
///
/// Also strips empty optional SSH fields that break `sing-box 1.13.0` on every `ssh` outbound.
///
/// Returns the config with those outbounds patched, or null when nothing needs changing. The
/// caller keeps his own file untouched and hands the core the returned text.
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
    if (_stripEmptySshFields(outbound)) {
      changed = true;
    }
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
