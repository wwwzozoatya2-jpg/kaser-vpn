import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/logger/logger_setup.dart';
import 'package:hiddify/features/kaser/kaser_ssh.dart';

void main() {
  group('kaserRenderSshPayload', () {
    test('replaces all standard HTTP Injector tokens case-insensitively', () {
      final chunks = kaserRenderSshPayload(
        'CONNECT [HOST_PORT] [Protocol][CrLf]Host: [host]:[port][lf]User-Agent: [ua][cr][lf][crlf]',
        host: 'ssh.example.test',
        port: 443,
        userAgent: 'TestUA/1.0',
      );
      expect(chunks.length, 1);
      expect(
        chunks.first.data,
        'CONNECT ssh.example.test:443 HTTP/1.1\r\nHost: ssh.example.test:443\nUser-Agent: TestUA/1.0\r\n\r\n',
      );
    });

    test('injects Basic Proxy-Authorization header when proxyUser is set', () {
      final chunks = kaserRenderSshPayload(
        'CONNECT [host_port] [protocol][crlf]Host: [host_port][crlf][crlf]',
        host: 'ssh.example.test',
        port: 22,
        proxyUser: 'alice',
        proxyPass: 's3cr3t',
      );
      final expectedBasic = base64Encode(utf8.encode('alice:s3cr3t'));
      expect(chunks.single.data, contains('Proxy-Authorization: Basic $expectedBasic\r\n'));
      expect(chunks.single.data.endsWith('\r\n\r\n'), isTrue);
    });

    test('splits chunks on [split] and [delay_split]', () {
      final chunks = kaserRenderSshPayload(
        'HEAD1[crlf][split]HEAD2[crlf][delay_split]TAIL[crlf][crlf]',
        host: 'ssh.example.test',
        port: 80,
        delaySplitMs: 250,
      );
      expect(chunks.length, 3);
      expect(chunks[0].delayBeforeMs, 0);
      expect(chunks[0].data, 'HEAD1\r\n');
      expect(chunks[1].delayBeforeMs, 0);
      expect(chunks[1].data, 'HEAD2\r\n');
      expect(chunks[2].delayBeforeMs, 250);
      expect(chunks[2].data, 'TAIL\r\n\r\n');
    });
  });

  group('kaserExtractSshEntries', () {
    test('extracts base64url and inline kaser-ssh URIs alongside vless lines', () {
      final obj1 = {
        'name': 'DE Test',
        'host': 'ssh1.example.test',
        'port': 443,
        'user': 'u1',
        'pass': 'p1',
        'mode': 'tls_sni',
        'sni': 'sni.example.test',
      };
      final b64url = base64Url.encode(utf8.encode(jsonEncode(obj1))).replaceAll('=', '');
      final obj2 = {
        'name': 'US Key',
        'host': 'ssh2.example.test',
        'port': 22,
        'user': 'u2',
        'private_key': 'KEY_DATA',
        'mode': 'proxy_payload',
        'proxy_host': '198.51.100.10',
        'proxy_port': 8080,
      };
      final input = [
        'vless://00000000-0000-0000-0000-000000000000@vless.example.test:443#VLESS1',
        'kaser-ssh://$b64url',
        'kaser-ssh://${jsonEncode(obj2)}',
      ].join('\n');

      final result = kaserExtractSshEntries(input, basePort: 18401);
      expect(result.sshEntries.length, 2);
      expect(result.sshEntries[0].localPort, 18401);
      expect(result.sshEntries[0].mode, KaserSshMode.tlsSni);
      expect(result.sshEntries[1].localPort, 18402);
      expect(result.sshEntries[1].usesPrivateKey, isTrue);

      final outLines = result.cleanConfig.split('\n');
      expect(outLines.length, 3);
      expect(outLines[0], startsWith('vless://'));
      expect(outLines[1], contains('@127.0.0.1:18401#'));
      expect(outLines[2], contains('@127.0.0.1:18402#'));
      expect(result.cleanConfig, isNot(contains('ssh1.example.test')));
      expect(result.cleanConfig, isNot(contains('KEY_DATA')));
    });

    test('toSingBoxOutbound emits password or private_key accurately', () {
      const passEntry = KaserSshEntry(
        name: 'Pass',
        host: 'h.example.test',
        port: 22,
        user: 'u',
        pass: 'pw',
        mode: KaserSshMode.direct,
        localPort: 18401,
      );
      final ob1 = passEntry.toSingBoxOutbound();
      expect(ob1['server'], '127.0.0.1');
      expect(ob1['server_port'], 18401);
      expect(ob1['password'], 'pw');
      expect(ob1.containsKey('private_key'), isFalse);

      const pkEntry = KaserSshEntry(
        name: 'PK',
        host: 'h.example.test',
        port: 22,
        user: 'u',
        privateKey: 'PK_CONTENT',
        privateKeyPassphrase: 'PP',
        mode: KaserSshMode.tlsPayload,
        localPort: 18402,
      );
      final ob2 = pkEntry.toSingBoxOutbound();
      expect(ob2['private_key'], 'PK_CONTENT');
      expect(ob2['private_key_passphrase'], 'PP');
      expect(ob2.containsKey('password'), isFalse);
    });
  });

  group('kaserPatchSingBoxForSsh', () {
    test('patches private_key and prepends direct bypass rules on desktop', () {
      const entry = KaserSshEntry(
        name: 'PK',
        host: 'ssh.example.test',
        port: 443,
        user: 'u',
        privateKey: 'PK_CONTENT',
        mode: KaserSshMode.proxyPayload,
        proxyHost: '198.51.100.7',
        proxyPort: 8080,
        localPort: 18401,
      );
      final raw = jsonEncode({
        'outbounds': [
          {'type': 'ssh', 'tag': 'PK', 'server': '127.0.0.1', 'server_port': 18401, 'user': 'u', 'password': '__kaser_pk__'},
        ],
        'route': {'rules': []},
      });
      final patchedStr = kaserPatchSingBoxForSsh(raw, [entry], addDirectBypass: true);
      expect(patchedStr, isNotNull);
      final patched = jsonDecode(patchedStr!) as Map<String, dynamic>;
      final ob = (patched['outbounds'] as List).first as Map<String, dynamic>;
      expect(ob['private_key'], 'PK_CONTENT');
      expect(ob.containsKey('password'), isFalse);

      final firstRule = ((patched['route'] as Map)['rules'] as List).first as Map<String, dynamic>;
      expect(firstRule['outbound'], 'direct');
      expect(firstRule['ip_cidr'], contains('198.51.100.7/32'));
      expect(firstRule['domain'], contains('ssh.example.test'));
    });
  });

  group('maskSecrets', () {
    test('redacts kaser-ssh URIs and sensitive SSH fields', () {
      final raw =
          'failed kaser-ssh://abc123 proxy_host=198.51.100.5 proxy_pass=topsecret private_key=PEM payload=CONNECT';
      final masked = maskSecrets(raw);
      expect(masked, isNot(contains('abc123')));
      expect(masked, isNot(contains('198.51.100.5')));
      expect(masked, isNot(contains('topsecret')));
      expect(masked, isNot(contains('PEM')));
      expect(masked, isNot(contains('CONNECT')));
      expect(masked, contains('[redacted]'));
    });
  });
}
