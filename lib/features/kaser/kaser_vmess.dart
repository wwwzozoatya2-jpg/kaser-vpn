import 'dart:convert';

final _vmessSchemePattern = RegExp(r'^([ \t]*)vmess://', caseSensitive: false);
final _whitespacePattern = RegExp(r'\s+');
final _truthyInsecurePattern = RegExp(r'^(true|1)$', caseSensitive: false);
final _linePattern = RegExp(r'[^\r\n]+');

const _insecureFlagKeys = <String>[
  'allowInsecure',
  'allow_insecure',
  'allowinsecure',
  'skip-cert-verify',
  'skipCertVerify',
  'Insecure',
  'insecure',
];

bool _isTruthyInsecure(Object? value) {
  if (value is bool) return value;
  if (value is num) return value == 1;
  if (value is String) return _truthyInsecurePattern.hasMatch(value.trim());
  return false;
}

/// Normalizes a single `vmess://` URI line so `ray2sing` / `sing-box` parses it reliably:
/// - Lowercases the scheme prefix (`Vmess://` / `VMESS://` -> `vmess://`), preserving any `#fragment`.
/// - When any common insecure flag (`allowInsecure`, `allow_insecure`, `allowinsecure`,
///   `skip-cert-verify`, `skipCertVerify`, `Insecure`, `insecure`) is truthy (`true`, `1`, `"true"`,
///   `"1"`), adds lowercase `"allowinsecure": true` and `"insecure": true` so `ray2sing`'s
///   case-sensitive VMess JSON lookup honors it.
/// - Leaves falsy/absent insecure flags, non-VMess lines, and malformed payloads untouched (except
///   lowercasing the `vmess://` scheme).
String kaserNormalizeVmessLine(String line) {
  final match = _vmessSchemePattern.firstMatch(line);
  if (match == null) return line;

  final leading = match.group(1) ?? '';
  final rest = line.substring(match.end);
  final hashIdx = rest.indexOf('#');
  final body = (hashIdx >= 0 ? rest.substring(0, hashIdx) : rest).trim();
  final fragment = hashIdx >= 0 ? rest.substring(hashIdx) : '';
  if (body.isEmpty) return '${leading}vmess://$rest';

  try {
    var b64 = body.replaceAll(_whitespacePattern, '').replaceAll('-', '+').replaceAll('_', '/');
    final pad = b64.length % 4;
    if (pad != 0) b64 += '=' * (4 - pad);
    final decoded = jsonDecode(utf8.decode(base64Decode(b64)));
    if (decoded is! Map<String, dynamic>) {
      return '${leading}vmess://$rest';
    }

    final isInsecure = _insecureFlagKeys.any((k) => _isTruthyInsecure(decoded[k]));
    if (!isInsecure) return '${leading}vmess://$rest';

    decoded['allowinsecure'] = true;
    decoded['insecure'] = true;
    final encoded = base64Encode(utf8.encode(jsonEncode(decoded)));
    return '${leading}vmess://$encoded$fragment';
  } catch (_) {
    return '${leading}vmess://$rest';
  }
}

/// Applies [kaserNormalizeVmessLine] to every line in [text] while preserving line endings
/// (`\r\n` / `\n`) and skipping JSON config documents starting with `{`.
String kaserNormalizeVmessText(String text) {
  if (text.trimLeft().startsWith('{')) return text;
  return text.replaceAllMapped(_linePattern, (m) => kaserNormalizeVmessLine(m.group(0)!));
}
