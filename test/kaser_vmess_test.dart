import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/kaser/kaser_vmess.dart';

String _encodeVmess(Map<String, dynamic> map, {String scheme = 'vmess://', bool urlSafe = false, String fragment = ''}) {
  var b64 = base64Encode(utf8.encode(jsonEncode(map)));
  if (urlSafe) {
    b64 = b64.replaceAll('+', '-').replaceAll('/', '_').replaceAll('=', '');
  }
  return '$scheme$b64$fragment';
}

Map<String, dynamic> _decodeVmess(String line) {
  final withoutScheme = line.substring('vmess://'.length);
  final hashIdx = withoutScheme.indexOf('#');
  final body = hashIdx >= 0 ? withoutScheme.substring(0, hashIdx) : withoutScheme;
  return jsonDecode(utf8.decode(base64Decode(base64.normalize(body)))) as Map<String, dynamic>;
}

Map<String, dynamic> _basePayload() => <String, dynamic>{
  'v': '2',
  'ps': 'سيرفر تجريبي ⚡',
  'add': '203.0.113.10',
  'port': '11371',
  'id': '00000000-0000-0000-0000-000000000000',
  'aid': '0',
  'scy': 'auto',
  'net': 'tcp',
  'type': 'none',
  'sni': 'spoofed.example.test',
  'tls': 'tls',
};

void main() {
  group('kaserNormalizeVmessLine', () {
    test('lowercases uppercase Vmess:// and VMESS:// schemes', () {
      final rawUpper = _encodeVmess(_basePayload(), scheme: 'Vmess://');
      final rawAllCaps = _encodeVmess(_basePayload(), scheme: 'VMESS://');
      final expected = _encodeVmess(_basePayload());

      expect(kaserNormalizeVmessLine(rawUpper), expected);
      expect(kaserNormalizeVmessLine(rawAllCaps), expected);
    });

    test('sets allowinsecure and insecure true for all truthy insecure flag variants', () {
      final cases = <(String, dynamic)>[
        ('allowInsecure', true),
        ('allowInsecure', 1),
        ('allowInsecure', '1'),
        ('allowInsecure', 'true'),
        ('allowInsecure', ' TRUE '),
        ('allow_insecure', true),
        ('allowinsecure', 1),
        ('skip-cert-verify', true),
        ('skipCertVerify', '1'),
        ('Insecure', true),
        ('insecure', 'true'),
      ];

      for (final (key, value) in cases) {
        final payload = _basePayload()..[key] = value;
        final input = _encodeVmess(payload, scheme: 'Vmess://', urlSafe: true, fragment: '#تجربة');
        final output = kaserNormalizeVmessLine(input);

        expect(output.startsWith('vmess://'), isTrue, reason: '$key=$value scheme');
        expect(output.endsWith('#تجربة'), isTrue, reason: '$key=$value fragment');

        final decoded = _decodeVmess(output);
        expect(decoded['allowinsecure'], isTrue, reason: '$key=$value allowinsecure');
        expect(decoded['insecure'], isTrue, reason: '$key=$value insecure');
        expect(decoded['ps'], 'سيرفر تجريبي ⚡');
        expect(decoded['port'], '11371');
        expect(decoded['aid'], '0');
        expect(decoded['scy'], 'auto');
        expect(decoded['sni'], 'spoofed.example.test');
      }
    });

    test('does not inject insecure: true when flag is absent or falsy', () {
      final falsyPayloads = <Map<String, dynamic>>[
        _basePayload(),
        _basePayload()..['allowInsecure'] = false,
        _basePayload()..['allowInsecure'] = 0,
        _basePayload()..['allowInsecure'] = 'false',
        _basePayload()..['allowInsecure'] = '0',
      ];

      for (final payload in falsyPayloads) {
        final raw = _encodeVmess(payload, scheme: 'Vmess://');
        final normalized = kaserNormalizeVmessLine(raw);
        expect(normalized, _encodeVmess(payload));
        final decoded = _decodeVmess(normalized);
        expect(decoded['insecure'], isNot(true));
        expect(decoded['allowinsecure'], isNot(true));
      }
    });

    test('leaves non-VMess lines untouched', () {
      const vless = 'vless://00000000-0000-0000-0000-000000000000@203.0.113.10:443?security=tls#Test';
      const kaserSsh = 'kaser-ssh://eyJuYW1lIjoidGVzdCJ9';
      expect(kaserNormalizeVmessLine(vless), vless);
      expect(kaserNormalizeVmessLine(kaserSsh), kaserSsh);
    });

    test('handles malformed base64 and non-object JSON safely without throwing', () {
      expect(kaserNormalizeVmessLine('Vmess://not-base64#f'), 'vmess://not-base64#f');
      expect(kaserNormalizeVmessLine('Vmess://'), 'vmess://');
      final nonObj = 'Vmess://${base64Encode(utf8.encode('[1,2,3]'))}#arr';
      expect(kaserNormalizeVmessLine(nonObj), 'vmess://${nonObj.substring(8)}');
    });
  });

  group('kaserNormalizeVmessText', () {
    test('preserves line endings and skips JSON config documents', () {
      final vmess = _encodeVmess(_basePayload()..['allowInsecure'] = 1, scheme: 'VMESS://');
      const vless = 'vless://00000000-0000-0000-0000-000000000000@203.0.113.10:443#V';
      final input = '$vmess\r\n$vless\n';
      final out = kaserNormalizeVmessText(input);
      expect(out.contains('\r\n$vless\n'), isTrue);
      final firstLine = out.split('\r\n').first;
      expect(firstLine.startsWith('vmess://'), isTrue);
      expect(_decodeVmess(firstLine)['insecure'], isTrue);

      const jsonDoc = '{\n  "outbounds": []\n}';
      expect(kaserNormalizeVmessText(jsonDoc), jsonDoc);
    });
  });
}
