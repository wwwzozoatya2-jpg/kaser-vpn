import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/logger/logger_setup.dart';
import 'package:hiddify/features/kaser/kaser_ssh.dart';
import 'package:hiddify/features/profile/data/ssh_tls.dart';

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

    test('auto-injects RFC 6455 WS headers only on Upgrade: websocket blocks (single & double payload)', () {
      const dbl =
          'GET / HTTP/1.1[crlf]Host: decoy.example.test[crlf]Connection: Keep-Alive[crlf][crlf]'
          'GET / HTTP/1.1[crlf]Host: ssh.example.test[crlf]Upgrade: websocket[crlf]Connection: Upgrade[crlf][crlf]';
      final chunks = kaserRenderSshPayload(
        dbl,
        host: 'ssh.example.test',
        port: 80,
        wsKeyGen: () => 'dGhlIHNhbXBsZSBub25jZQ==',
      );
      final out = chunks.map((c) => c.data).join();
      expect(kaserCountHttpRequests(out), 2);
      expect(
        out,
        'GET / HTTP/1.1\r\nHost: decoy.example.test\r\nConnection: Keep-Alive\r\n\r\n'
        'GET / HTTP/1.1\r\nHost: ssh.example.test\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n'
        'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n',
      );
    });

    test('does not duplicate existing Sec-WebSocket-Key or Sec-WebSocket-Version', () {
      const raw =
          'GET / HTTP/1.1[crlf]Host: h.test[crlf]Upgrade: websocket[crlf]'
          'Sec-WebSocket-Key: CUSTOM==[crlf]Sec-WebSocket-Version: 13[crlf][crlf]';
      final out = kaserRenderSshPayload(raw, host: 'h.test', port: 80, wsKeyGen: () => 'UNUSED==').single.data;
      expect(RegExp('sec-websocket-key:', caseSensitive: false).allMatches(out).length, 1);
      expect(RegExp('sec-websocket-version:', caseSensitive: false).allMatches(out).length, 1);
      expect(out, contains('Sec-WebSocket-Key: CUSTOM=='));
      expect(out, contains('\r\nConnection: Upgrade\r\n'));
    });

    test('adds Connection: Upgrade when missing on Upgrade: websocket blocks', () {
      const raw = 'GET / HTTP/1.1[crlf]Host: h.test[crlf]Upgrade: websocket[crlf][crlf]';
      final out = kaserRenderSshPayload(raw, host: 'h.test', port: 80, wsKeyGen: () => 'KEY==').single.data;
      expect(
        out,
        'GET / HTTP/1.1\r\nHost: h.test\r\nUpgrade: websocket\r\n'
        'Connection: Upgrade\r\nSec-WebSocket-Key: KEY==\r\nSec-WebSocket-Version: 13\r\n\r\n',
      );
    });

    test('appends , Upgrade when Connection lacks upgrade while leaving decoy block untouched', () {
      const dbl =
          'GET / HTTP/1.1[crlf]Host: decoy.example.test[crlf]Connection: Keep-Alive[crlf][crlf]'
          'GET / HTTP/1.1[crlf]Host: ssh.example.test[crlf]Upgrade: websocket[crlf]Connection: Keep-Alive[crlf][crlf]';
      final out = kaserRenderSshPayload(dbl, host: 'ssh.example.test', port: 80, wsKeyGen: () => 'KEY==')
          .map((c) => c.data)
          .join();
      expect(
        out,
        'GET / HTTP/1.1\r\nHost: decoy.example.test\r\nConnection: Keep-Alive\r\n\r\n'
        'GET / HTTP/1.1\r\nHost: ssh.example.test\r\nUpgrade: websocket\r\n'
        'Connection: Keep-Alive, Upgrade\r\nSec-WebSocket-Key: KEY==\r\nSec-WebSocket-Version: 13\r\n\r\n',
      );
    });

    test('leaves existing Connection: Upgrade untouched', () {
      const raw = 'GET / HTTP/1.1[crlf]Host: h.test[crlf]Connection: Upgrade[crlf]Upgrade: websocket[crlf][crlf]';
      final out = kaserRenderSshPayload(raw, host: 'h.test', port: 80, wsKeyGen: () => 'KEY==').single.data;
      expect(RegExp(r'connection:', caseSensitive: false).allMatches(out).length, 1);
      expect(out, contains('Connection: Upgrade\r\n'));
      expect(out, isNot(contains('Upgrade, Upgrade')));
    });

    test('does not confuse Proxy-Connection with Connection header', () {
      const raw =
          'GET / HTTP/1.1[crlf]Host: h.test[crlf]Proxy-Connection: Keep-Alive[crlf]Upgrade: websocket[crlf][crlf]';
      final out = kaserRenderSshPayload(raw, host: 'h.test', port: 80, wsKeyGen: () => 'KEY==').single.data;
      expect(out, contains('Proxy-Connection: Keep-Alive\r\n'));
      expect(out, contains('\r\nConnection: Upgrade\r\n'));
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

    test('extracts extended ssh:// query-param URIs converting + to spaces', () {
      const uri =
          'ssh://u1:p1@ssh.example.test:80?mode=proxy_payload&proxy_host=198.51.100.1&proxy_port=80'
          '&payload=GET+%2F+HTTP%2F1.1%5Bcrlf%5DHost%3A+ssh.example.test%5Bcrlf%5D%5Bcrlf%5D#My%20SSH';
      final result = kaserExtractSshEntries(uri, basePort: 18401);
      expect(result.sshEntries.length, 1);
      final e = result.sshEntries.single;
      expect(e.mode, KaserSshMode.proxyPayload);
      expect(e.proxyHost, '198.51.100.1');
      expect(e.proxyPort, 80);
      expect(e.payload, 'GET / HTTP/1.1[crlf]Host: ssh.example.test[crlf][crlf]');
      expect(e.name, 'My SSH');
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

    test('strips empty optional ssh fields even when entries is empty while keeping real values', () {
      final raw = jsonEncode({
        'outbounds': [
          {
            'type': 'ssh',
            'tag': 'empty-str',
            'server': 'ssh1.example.test',
            'server_port': 22,
            'user': 'u',
            'password': 'pw',
            'host_key': '',
            'host_key_algorithms': ['  ', ''],
            'private_key': '   ',
            'private_key_path': '',
            'private_key_passphrase': '',
            'client_version': '  ',
          },
          {
            'type': 'ssh',
            'tag': 'empty-list-and-keep',
            'server': 'ssh2.example.test',
            'server_port': 22,
            'user': 'u',
            'host_key': [''],
            'host_key_algorithms': [' ssh-ed25519 ', ''],
            'private_key': 'REAL_KEY',
            'private_key_path': '/path/to/key',
            'private_key_passphrase': 'secret',
            'client_version': 'SSH-2.0-OpenSSH_9.0',
          },
          {
            'type': 'ssh',
            'tag': 'plain-empty-list',
            'server': 'ssh3.example.test',
            'server_port': 22,
            'user': 'u',
            'host_key': [],
            'host_key_algorithms': [],
          },
        ],
      });
      final patchedStr = kaserPatchSingBoxForSsh(raw, const []);
      expect(patchedStr, isNotNull);
      final outbounds = ((jsonDecode(patchedStr!) as Map<String, dynamic>)['outbounds'] as List)
          .cast<Map<String, dynamic>>();

      final ob1 = outbounds[0];
      expect(ob1.containsKey('host_key'), isFalse);
      expect(ob1.containsKey('host_key_algorithms'), isFalse);
      expect(ob1.containsKey('private_key'), isFalse);
      expect(ob1.containsKey('private_key_path'), isFalse);
      expect(ob1.containsKey('private_key_passphrase'), isFalse);
      expect(ob1.containsKey('client_version'), isFalse);

      final ob2 = outbounds[1];
      expect(ob2.containsKey('host_key'), isFalse);
      expect(ob2['host_key_algorithms'], ['ssh-ed25519']);
      expect(ob2['private_key'], 'REAL_KEY');
      expect(ob2['private_key_path'], '/path/to/key');
      expect(ob2['private_key_passphrase'], 'secret');
      expect(ob2['client_version'], 'SSH-2.0-OpenSSH_9.0');

      final ob3 = outbounds[2];
      expect(ob3.containsKey('host_key'), isFalse);
      expect(ob3.containsKey('host_key_algorithms'), isFalse);
    });

    test('preserves freshly injected private_key while stripping empty optional fields', () {
      const entry = KaserSshEntry(
        name: 'PK',
        host: 'ssh.example.test',
        port: 22,
        user: 'u',
        privateKey: 'INJECTED_KEY',
        mode: KaserSshMode.direct,
        localPort: 18401,
      );
      final raw = jsonEncode({
        'outbounds': [
          {
            'type': 'ssh',
            'tag': 'PK',
            'server': '127.0.0.1',
            'server_port': 18401,
            'user': 'u',
            'password': '__kaser_pk__',
            'host_key': [''],
            'private_key': '',
            'client_version': '',
          },
        ],
      });
      final patchedStr = kaserPatchSingBoxForSsh(raw, [entry]);
      expect(patchedStr, isNotNull);
      final ob = ((jsonDecode(patchedStr!) as Map<String, dynamic>)['outbounds'] as List).first as Map<String, dynamic>;
      expect(ob['private_key'], 'INJECTED_KEY');
      expect(ob.containsKey('password'), isFalse);
      expect(ob.containsKey('host_key'), isFalse);
      expect(ob.containsKey('client_version'), isFalse);
    });
  });

  group('kaserSshTlsConfig', () {
    test('strips empty optional ssh fields on plain non-TLS ssh outbounds and keeps real values', () {
      final raw = jsonEncode({
        'outbounds': [
          {
            'type': 'ssh',
            'tag': 'plain',
            'server': 'ssh.example.test',
            'server_port': 22,
            'user': 'u',
            'password': 'pw',
            'host_key': '',
            'host_key_algorithms': [''],
            'private_key': '',
            'private_key_path': '  ',
            'private_key_passphrase': null,
            'client_version': '',
          },
          {
            'type': 'ssh',
            'tag': 'tls443',
            'server': 'tls.example.test',
            'server_port': 443,
            'user': 'u',
            'host_key': ['ssh-ed25519 AAAA'],
            'host_key_algorithms': [],
            'private_key': 'KEEP_ME',
            'client_version': 'SSH-2.0-Test',
          },
        ],
      });
      final patchedStr = kaserSshTlsConfig(raw);
      expect(patchedStr, isNotNull);
      final outbounds = ((jsonDecode(patchedStr!) as Map<String, dynamic>)['outbounds'] as List)
          .cast<Map<String, dynamic>>();

      final plain = outbounds[0];
      expect(plain.containsKey('tls'), isFalse);
      expect(plain.containsKey('host_key'), isFalse);
      expect(plain.containsKey('host_key_algorithms'), isFalse);
      expect(plain.containsKey('private_key'), isFalse);
      expect(plain.containsKey('private_key_path'), isFalse);
      expect(plain.containsKey('private_key_passphrase'), isFalse);
      expect(plain.containsKey('client_version'), isFalse);

      final tls = outbounds[1];
      expect((tls['tls'] as Map)['enabled'], isTrue);
      expect((tls['tls'] as Map)['server_name'], 'tls.example.test');
      expect((tls['tls'] as Map)['insecure'], isTrue);
      expect(tls['host_key'], ['ssh-ed25519 AAAA']);
      expect(tls.containsKey('host_key_algorithms'), isFalse);
      expect(tls['private_key'], 'KEEP_ME');
      expect(tls['client_version'], 'SSH-2.0-Test');
    });

    test('returns null when ssh outbound has no empty fields and no TLS needed', () {
      final raw = jsonEncode({
        'outbounds': [
          {
            'type': 'ssh',
            'tag': 'clean',
            'server': 'ssh.example.test',
            'server_port': 22,
            'user': 'u',
            'password': 'pw',
            'host_key': ['ssh-ed25519 AAAA'],
          },
        ],
      });
      expect(kaserSshTlsConfig(raw), isNull);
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
