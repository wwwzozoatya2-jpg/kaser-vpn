import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/core/logger/logger_setup.dart';
import 'package:hiddify/features/kaser/kaser_ssh.dart';
import 'package:hiddify/features/profile/data/ssh_tls.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

  group('Custom SSH overrides', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    test('allow_custom defaults to true and parses explicit false variants', () {
      final base = {'host': 'ssh.example.test', 'port': 22, 'user': 'u', 'pass': 'pw'};
      expect(KaserSshEntry.fromJson(base, localPort: 18401)!.allowCustom, isTrue);
      expect(KaserSshEntry.fromJson({...base, 'allow_custom': true}, localPort: 18401)!.allowCustom, isTrue);
      expect(KaserSshEntry.fromJson({...base, 'allow_custom': false}, localPort: 18401)!.allowCustom, isFalse);
      expect(KaserSshEntry.fromJson({...base, 'allow_custom': 'false'}, localPort: 18401)!.allowCustom, isFalse);
      expect(KaserSshEntry.fromJson({...base, 'allow_custom': 0}, localPort: 18401)!.allowCustom, isFalse);
      expect(KaserSshEntry.fromJson({...base, 'allow_custom': false}, localPort: 18401)!.toJson()['allow_custom'], isFalse);
    });

    test('KaserSshMode.fromWire maps ssl and ssl_payload aliases', () {
      expect(KaserSshMode.fromWire('ssl'), KaserSshMode.tlsSni);
      expect(KaserSshMode.fromWire('SSL'), KaserSshMode.tlsSni);
      expect(KaserSshMode.fromWire('ssl_payload'), KaserSshMode.tlsPayload);
      expect(KaserSshMode.fromWire('ssl-payload'), KaserSshMode.tlsPayload);
      expect(KaserSshMode.fromWire('tls_sni'), KaserSshMode.tlsSni);
      expect(KaserSshMode.fromWire('tls_payload'), KaserSshMode.tlsPayload);
    });

    test('kaserSshOverrideKey strips § numbering suffix and normalizes', () {
      expect(kaserSshOverrideKey('DE SSH § 16'), 'de ssh');
      expect(kaserSshOverrideKey('  DE SSH § 3  '), 'de ssh');
      expect(kaserSshOverrideKey('My Server§12'), 'my server');
      expect(kaserSshOverrideKey('DE SSH'), 'de ssh');
    });

    test('kaserApplySshOverride merges editable fields and keeps locked credentials intact', () {
      const base = KaserSshEntry(
        name: 'DE SSH',
        host: 'secret.host.example',
        port: 443,
        user: 'secret_user',
        pass: 'secret_pass',
        privateKey: 'SECRET_PK',
        privateKeyPassphrase: 'SECRET_PK_PASS',
        mode: KaserSshMode.direct,
        sni: 'old.sni.example',
        alpn: ['h2'],
        allowInsecure: false,
        proxyHost: '198.51.100.1',
        proxyPort: 8080,
        proxyUser: 'pu',
        proxyPass: 'pp',
        payload: 'OLD',
        localPort: 18401,
      );
      const ov = KaserSshOverride(
        mode: KaserSshMode.tlsPayload,
        proxyHost: ' 203.0.113.5 ',
        proxyPort: 80,
        payload: 'GET / HTTP/1.1[crlf]Host: [host][crlf][crlf]',
        sni: ' cdn.example.net ',
        allowInsecure: true,
      );
      final merged = kaserApplySshOverride(base, ov);
      expect(merged.mode, KaserSshMode.tlsPayload);
      expect(merged.proxyHost, '203.0.113.5');
      expect(merged.proxyPort, 80);
      expect(merged.payload, 'GET / HTTP/1.1[crlf]Host: [host][crlf][crlf]');
      expect(merged.sni, 'cdn.example.net');
      expect(merged.allowInsecure, isTrue);
      // Locked fields strictly preserved
      expect(merged.host, 'secret.host.example');
      expect(merged.port, 443);
      expect(merged.user, 'secret_user');
      expect(merged.pass, 'secret_pass');
      expect(merged.privateKey, 'SECRET_PK');
      expect(merged.privateKeyPassphrase, 'SECRET_PK_PASS');
      expect(merged.proxyUser, 'pu');
      expect(merged.proxyPass, 'pp');
      expect(merged.alpn, ['h2']);
      expect(merged.localPort, 18401);
      expect(merged.name, 'DE SSH');
    });

    test('kaserApplySshOverride refuses override when allowCustom is false', () {
      const locked = KaserSshEntry(
        name: 'Locked SSH',
        host: 'secret.host.example',
        port: 22,
        user: 'u',
        pass: 'p',
        mode: KaserSshMode.direct,
        localPort: 18402,
        allowCustom: false,
      );
      const ov = KaserSshOverride(
        mode: KaserSshMode.proxyPayload,
        proxyHost: '203.0.113.9',
        proxyPort: 8080,
        payload: 'NEW',
      );
      final merged = kaserApplySshOverride(locked, ov);
      expect(merged.mode, KaserSshMode.direct);
      expect(merged.proxyHost, isEmpty);
      expect(merged.payload, isEmpty);
    });

    test('KaserSshCustomView json and toString never expose server secrets', () {
      const view = KaserSshCustomView(
        key: 'de ssh',
        name: 'DE SSH',
        allowCustom: true,
        hasCustomOverride: true,
        mode: KaserSshMode.tlsSni,
        proxyHost: '',
        proxyPort: 0,
        payload: 'SECRET_PAYLOAD',
        sni: 'cdn.example.net',
        localPort: 18401,
      );
      final json = view.toJson();
      expect(json.containsKey('host'), isFalse);
      expect(json.containsKey('port'), isFalse);
      expect(json.containsKey('user'), isFalse);
      expect(json.containsKey('pass'), isFalse);
      expect(json.containsKey('private_key'), isFalse);
      expect(json.containsKey('private_key_passphrase'), isFalse);
      expect(json.containsKey('proxy_user'), isFalse);
      expect(json.containsKey('proxy_pass'), isFalse);
      final str = view.toString();
      expect(str, isNot(contains('cdn.example.net')));
      expect(str, isNot(contains('SECRET_PAYLOAD')));
    });

    test('override persists across /sub refresh and reset restores original panel settings', () async {
      final tmp = await Directory.systemTemp.createTemp('kaser_ssh_custom_test_');
      try {
        const panel1 = KaserSshEntry(
          name: 'DE SSH',
          host: 'panel.host.example',
          port: 443,
          user: 'u1',
          pass: 'p1',
          mode: KaserSshMode.proxyPayload,
          proxyHost: '198.51.100.1',
          proxyPort: 8080,
          proxyUser: 'pu',
          proxyPass: 'pp',
          payload: 'PANEL_PAYLOAD_1',
          localPort: 18401,
        );
        await kaserSaveSshStore(tmp.path, [panel1]);

        await kaserSaveSshOverride(
          tmp.path,
          'DE SSH § 16',
          const KaserSshOverride(
            mode: KaserSshMode.tlsPayload,
            sni: 'custom.sni.example',
            payload: 'CUSTOM_PAYLOAD',
          ),
        );

        var loaded = kaserLoadSshStoreSync(tmp.path);
        expect(loaded.single.mode, KaserSshMode.tlsPayload);
        expect(loaded.single.sni, 'custom.sni.example');
        expect(loaded.single.payload, 'CUSTOM_PAYLOAD');
        expect(loaded.single.host, 'panel.host.example');
        expect(loaded.single.pass, 'p1');

        // Simulate /sub refresh with updated panel credentials & default payload.
        const panel2 = KaserSshEntry(
          name: 'DE SSH',
          host: 'panel2.host.example',
          port: 443,
          user: 'u2',
          pass: 'p2',
          mode: KaserSshMode.proxyPayload,
          proxyHost: '198.51.100.2',
          proxyPort: 80,
          proxyUser: 'pu2',
          proxyPass: 'pp2',
          payload: 'PANEL_PAYLOAD_2',
          localPort: 18401,
        );
        await kaserSaveSshStore(tmp.path, [panel2]);

        loaded = kaserLoadSshStoreSync(tmp.path);
        expect(loaded.single.host, 'panel2.host.example');
        expect(loaded.single.user, 'u2');
        expect(loaded.single.pass, 'p2');
        expect(loaded.single.mode, KaserSshMode.tlsPayload);
        expect(loaded.single.sni, 'custom.sni.example');
        expect(loaded.single.payload, 'CUSTOM_PAYLOAD');

        var views = await kaserListCustomSshViews(tmp.path);
        expect(views.single.hasCustomOverride, isTrue);
        expect(views.single.key, 'de ssh');
        expect(views.single.sni, 'custom.sni.example');

        // Reset restores exact panel2 settings.
        await kaserResetSshOverride(tmp.path, 'DE SSH');
        loaded = kaserLoadSshStoreSync(tmp.path);
        expect(loaded.single.mode, KaserSshMode.proxyPayload);
        expect(loaded.single.proxyHost, '198.51.100.2');
        expect(loaded.single.proxyPort, 80);
        expect(loaded.single.payload, 'PANEL_PAYLOAD_2');
        expect(loaded.single.sni, isEmpty);

        views = await kaserListCustomSshViews(tmp.path);
        expect(views.single.hasCustomOverride, isFalse);
      } finally {
        await tmp.delete(recursive: true);
      }
    });

    test('ssl_port is parsed, serialized only when > 0, hidden from view, and kept locked', () {
      final baseMap = {'host': 'ssh.example.test', 'port': 22, 'user': 'u', 'pass': 'pw'};
      final withoutSsl = KaserSshEntry.fromJson(baseMap, localPort: 18401)!;
      expect(withoutSsl.sslPort, 0);
      expect(withoutSsl.toJson().containsKey('ssl_port'), isFalse);

      final withInvalidSsl = KaserSshEntry.fromJson({...baseMap, 'ssl_port': 70000}, localPort: 18401)!;
      expect(withInvalidSsl.sslPort, 0);
      expect(withInvalidSsl.toJson().containsKey('ssl_port'), isFalse);

      final withSsl = KaserSshEntry.fromJson({...baseMap, 'ssl_port': '444'}, localPort: 18401)!;
      expect(withSsl.sslPort, 444);
      expect(withSsl.toJson()['ssl_port'], 444);

      final merged = kaserApplySshOverride(
        withSsl,
        const KaserSshOverride(mode: KaserSshMode.proxyTlsPayload, sni: 'cdn.example.net'),
      );
      expect(merged.sslPort, 444);

      const view = KaserSshCustomView(
        key: 'de ssh',
        name: 'DE SSH',
        allowCustom: true,
        hasCustomOverride: false,
        mode: KaserSshMode.tlsSni,
        proxyHost: '',
        proxyPort: 0,
        payload: '',
        sni: '',
        localPort: 18401,
      );
      expect(view.toJson().containsKey('ssl_port'), isFalse);
      expect(view.toJson().containsKey('sslPort'), isFalse);
    });

    test('proxy_tls_payload and proxy_ssl_payload wire aliases map accurately', () {
      expect(KaserSshMode.fromWire('proxy_tls_payload'), KaserSshMode.proxyTlsPayload);
      expect(KaserSshMode.fromWire('proxy_ssl_payload'), KaserSshMode.proxyTlsPayload);
      expect(KaserSshMode.fromWire('proxy-ssl-payload'), KaserSshMode.proxyTlsPayload);
      expect(KaserSshMode.proxyTlsPayload.wireName, 'proxy_tls_payload');
    });

    test('kaserModeFromFlags and kaserFlagsFromMode handle all 8 combinations', () {
      expect(kaserModeFromFlags(useProxy: true, usePayload: true, useSni: true), KaserSshMode.proxyTlsPayload);
      expect(kaserModeFromFlags(useProxy: true, usePayload: false, useSni: true), KaserSshMode.tlsSni);
      expect(kaserModeFromFlags(useProxy: true, usePayload: true, useSni: false), KaserSshMode.proxyPayload);
      expect(kaserModeFromFlags(useProxy: true, usePayload: false, useSni: false), KaserSshMode.proxyPayload);
      expect(kaserModeFromFlags(useProxy: false, usePayload: true, useSni: true), KaserSshMode.tlsPayload);
      expect(kaserModeFromFlags(useProxy: false, usePayload: false, useSni: true), KaserSshMode.tlsSni);
      expect(kaserModeFromFlags(useProxy: false, usePayload: true, useSni: false), KaserSshMode.directPayload);
      expect(kaserModeFromFlags(useProxy: false, usePayload: false, useSni: false), KaserSshMode.direct);

      expect(
        kaserFlagsFromMode(KaserSshMode.direct),
        (useProxy: false, usePayload: false, useSni: false),
      );
      expect(
        kaserFlagsFromMode(KaserSshMode.directPayload),
        (useProxy: false, usePayload: true, useSni: false),
      );
      expect(
        kaserFlagsFromMode(KaserSshMode.proxyPayload),
        (useProxy: true, usePayload: true, useSni: false),
      );
      expect(
        kaserFlagsFromMode(KaserSshMode.tlsSni, hasProxy: false),
        (useProxy: false, usePayload: false, useSni: true),
      );
      expect(
        kaserFlagsFromMode(KaserSshMode.tlsSni, hasProxy: true),
        (useProxy: true, usePayload: false, useSni: true),
      );
      expect(
        kaserFlagsFromMode(KaserSshMode.tlsPayload, hasProxy: false),
        (useProxy: false, usePayload: true, useSni: true),
      );
      expect(
        kaserFlagsFromMode(KaserSshMode.tlsPayload, hasProxy: true),
        (useProxy: true, usePayload: true, useSni: true),
      );
      expect(
        kaserFlagsFromMode(KaserSshMode.proxyTlsPayload),
        (useProxy: true, usePayload: true, useSni: true),
      );
    });

    test('kaserParseProxySpec parses host:port, auth with colons, IPv6, bare host, and empty', () {
      expect(
        kaserParseProxySpec('uwest.edu:80'),
        (host: 'uwest.edu', port: 80, user: '', pass: ''),
      );
      expect(
        kaserParseProxySpec('104.18.14.249:80@u:p:w'),
        (host: '104.18.14.249', port: 80, user: 'u', pass: 'p:w'),
      );
      expect(
        kaserParseProxySpec('[::1]:8080@u:p'),
        (host: '::1', port: 8080, user: 'u', pass: 'p'),
      );
      expect(
        kaserParseProxySpec('proxy.example.test'),
        (host: 'proxy.example.test', port: 0, user: '', pass: ''),
      );
      expect(kaserParseProxySpec('   '), isNull);
      expect(kaserParseProxySpec('uwest.edu:99999'), isNull);
    });

    test('UTF-8 Arabic Connection header preserves value and appends , Upgrade safely', () {
      const raw =
          'GET / HTTP/1.1[crlf]Host: [host][crlf]Connection: @مين[crlf]Upgrade: websocket[crlf][crlf]';
      final chunk = kaserRenderSshPayload(
        raw,
        host: 'ssh.example.test',
        port: 443,
        wsKeyGen: () => 'ARKEY==',
      ).single;
      expect(
        chunk.data,
        'GET / HTTP/1.1\r\nHost: ssh.example.test\r\nConnection: @مين, Upgrade\r\n'
        'Upgrade: websocket\r\nSec-WebSocket-Key: ARKEY==\r\nSec-WebSocket-Version: 13\r\n\r\n',
      );
      expect(utf8.decode(chunk.bytes), chunk.data);
    });

    test('custom SNI override in TLS mode auto-enables allowInsecure and keeps optional proxy auth', () {
      const base = KaserSshEntry(
        name: 'Dual SSH',
        host: 'ssh.example.test',
        port: 22,
        sslPort: 444,
        user: 'u',
        pass: 'p',
        mode: KaserSshMode.direct,
        allowInsecure: false,
        proxyUser: 'base_pu',
        proxyPass: 'base_pp',
        localPort: 18401,
      );
      const ovNoAuth = KaserSshOverride(
        mode: KaserSshMode.proxyTlsPayload,
        proxyHost: '198.51.100.5',
        proxyPort: 80,
        sni: 'cdn.example.net',
        payload: 'GET / HTTP/1.1[crlf]Host: [host][crlf][crlf]',
      );
      final mergedNoAuth = kaserApplySshOverride(base, ovNoAuth);
      expect(mergedNoAuth.allowInsecure, isTrue);
      expect(mergedNoAuth.sslPort, 444);
      expect(mergedNoAuth.proxyUser, 'base_pu');
      expect(mergedNoAuth.proxyPass, 'base_pp');

      const ovExplicitAuth = KaserSshOverride(
        mode: KaserSshMode.proxyTlsPayload,
        proxyHost: '198.51.100.5',
        proxyPort: 80,
        proxyUser: 'custom_pu',
        proxyPass: 'custom_pp',
        sni: 'cdn.example.net',
        allowInsecure: false,
      );
      final mergedExplicit = kaserApplySshOverride(base, ovExplicitAuth);
      expect(mergedExplicit.allowInsecure, isFalse);
      expect(mergedExplicit.proxyUser, 'custom_pu');
      expect(mergedExplicit.proxyPass, 'custom_pp');
    });
  });
}
