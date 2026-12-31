import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/kaser/kaser_network_tools_service.dart';

void main() {
  group('resolveKaserToolsProxy & createKaserToolsHttpClient', () {
    test('routes through local mixed proxy when VPN is connected and port is valid', () {
      expect(
        resolveKaserToolsProxy(vpnConnected: true, mixedPort: 12334),
        'PROXY 127.0.0.1:12334',
      );
      expect(
        resolveKaserToolsProxy(vpnConnected: true, mixedPort: 1),
        'PROXY 127.0.0.1:1',
      );
      expect(
        resolveKaserToolsProxy(vpnConnected: true, mixedPort: 65535),
        'PROXY 127.0.0.1:65535',
      );
    });

    test('falls back to DIRECT when disconnected or port is invalid', () {
      expect(resolveKaserToolsProxy(vpnConnected: false, mixedPort: 12334), 'DIRECT');
      expect(resolveKaserToolsProxy(vpnConnected: true, mixedPort: null), 'DIRECT');
      expect(resolveKaserToolsProxy(vpnConnected: true, mixedPort: 0), 'DIRECT');
      expect(resolveKaserToolsProxy(vpnConnected: true, mixedPort: -10), 'DIRECT');
      expect(resolveKaserToolsProxy(vpnConnected: true, mixedPort: 65536), 'DIRECT');
    });

    test('configures HttpClient connectionTimeout and routes HTTP via local mixed proxy', () async {
      final proxyServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var proxyHit = false;
      String? proxiedHost;
      String? proxiedPath;

      final serverSub = proxyServer.listen((HttpRequest request) {
        proxyHit = true;
        proxiedHost = request.headers.host;
        proxiedPath = request.uri.path;
        request.response
          ..statusCode = HttpStatus.ok
          ..write('ok')
          ..close();
      });

      final proxyClient = createKaserToolsHttpClient(
        vpnConnected: true,
        mixedPort: proxyServer.port,
      );
      final directClient = createKaserToolsHttpClient(
        vpnConnected: false,
        mixedPort: proxyServer.port,
      );
      try {
        expect(proxyClient.connectionTimeout, const Duration(seconds: 10));
        expect(directClient.connectionTimeout, const Duration(seconds: 10));

        final req = await proxyClient.getUrl(Uri.parse('http://example.invalid/ip-check'));
        final res = await req.close();
        await res.drain<void>();

        expect(proxyHit, isTrue);
        expect(proxiedHost, 'example.invalid');
        expect(proxiedPath, '/ip-check');
      } finally {
        proxyClient.close(force: true);
        directClient.close(force: true);
        await serverSub.cancel();
        await proxyServer.close(force: true);
      }
    });
  });

  group('KaserIpInfo parsing & fallback', () {
    test('parses Cloudflare /meta response with asOrganization and ASN fallback', () {
      final withOrg = KaserIpInfo.fromCloudflareMeta(
        <String, dynamic>{
          'clientIp': '198.51.100.42',
          'country': 'de',
          'city': 'Frankfurt',
          'asOrganization': 'Example Hosting GmbH',
          'asn': 64512,
        },
        viaVpn: true,
      );
      expect(withOrg.ip, '198.51.100.42');
      expect(withOrg.countryCode, 'DE');
      expect(withOrg.countryName, 'ألمانيا');
      expect(withOrg.flagEmoji, '🇩🇪');
      expect(withOrg.city, 'Frankfurt');
      expect(withOrg.isp, 'Example Hosting GmbH');
      expect(withOrg.viaVpn, isTrue);
      expect(withOrg.source, 'Cloudflare');

      final asnOnly = KaserIpInfo.fromCloudflareMeta(
        <String, dynamic>{
          'clientIp': '198.51.100.43',
          'country': 'ZZ',
          'asn': 64513,
        },
        viaVpn: false,
      );
      expect(asnOnly.countryCode, 'ZZ');
      expect(asnOnly.countryName, 'ZZ');
      expect(asnOnly.isp, 'AS64513');
      expect(asnOnly.viaVpn, isFalse);
    });

    test('parses ipwho.is response and rejects success=false or missing IP', () {
      final parsed = KaserIpInfo.fromIpWhoIs(
        <String, dynamic>{
          'success': true,
          'ip': '203.0.113.9',
          'country': 'Egypt',
          'country_code': 'EG',
          'city': 'Cairo',
          'connection': <String, dynamic>{
            'isp': 'Example Telecom',
            'org': 'Example Org',
          },
        },
        viaVpn: false,
      );
      expect(parsed.ip, '203.0.113.9');
      expect(parsed.countryCode, 'EG');
      expect(parsed.countryName, 'مصر');
      expect(parsed.flagEmoji, '🇪🇬');
      expect(parsed.city, 'Cairo');
      expect(parsed.isp, 'Example Telecom');
      expect(parsed.source, 'ipwho.is');

      expect(
        () => KaserIpInfo.fromIpWhoIs(<String, dynamic>{'success': false, 'message': 'rate limit'}, viaVpn: false),
        throwsFormatException,
      );
      expect(
        () => KaserIpInfo.fromCloudflareMeta(<String, dynamic>{'country': 'US'}, viaVpn: true),
        throwsFormatException,
      );
    });

    test('fetchKaserIpInfo uses Cloudflare first and falls back to ipwho.is on error', () async {
      final primaryCalls = <Uri>[];
      final primaryResult = await fetchKaserIpInfo(
        vpnConnected: true,
        mixedPort: 12334,
        jsonFetcher: (uri) async {
          primaryCalls.add(uri);
          return <String, dynamic>{
            'clientIp': '198.51.100.1',
            'country': 'NL',
            'city': 'Amsterdam',
            'asOrganization': 'Primary ISP',
          };
        },
      );
      expect(primaryCalls, [Uri.parse(kKaserIpPrimaryUrl)]);
      expect(primaryResult.source, 'Cloudflare');
      expect(primaryResult.viaVpn, isTrue);

      final fallbackCalls = <Uri>[];
      final fallbackResult = await fetchKaserIpInfo(
        vpnConnected: false,
        mixedPort: 12334,
        jsonFetcher: (uri) async {
          fallbackCalls.add(uri);
          if (uri.toString() == kKaserIpPrimaryUrl) {
            throw const SocketException('Primary blocked');
          }
          return <String, dynamic>{
            'success': true,
            'ip': '203.0.113.77',
            'country': 'United States',
            'country_code': 'US',
            'city': 'Ashburn',
            'connection': <String, dynamic>{'org': 'Fallback Org'},
          };
        },
      );
      expect(fallbackCalls, [Uri.parse(kKaserIpPrimaryUrl), Uri.parse(kKaserIpFallbackUrl)]);
      expect(fallbackResult.source, 'ipwho.is');
      expect(fallbackResult.isp, 'Fallback Org');
      expect(fallbackResult.viaVpn, isFalse);
    });
  });

  group('kaserToolsFlagEmoji', () {
    test('returns Unicode flag emoji for valid ISO-2 codes and null otherwise', () {
      expect(kaserToolsFlagEmoji('US'), '🇺🇸');
      expect(kaserToolsFlagEmoji('eg'), '🇪🇬');
      expect(kaserToolsFlagEmoji(' de '), '🇩🇪');
      expect(kaserToolsFlagEmoji(null), isNull);
      expect(kaserToolsFlagEmoji(''), isNull);
      expect(kaserToolsFlagEmoji('USA'), isNull);
      expect(kaserToolsFlagEmoji('12'), isNull);
    });
  });

  group('calculateKaserMbps', () {
    test('calculates accurate decimal Mbps and handles zero edge cases', () {
      expect(
        calculateKaserMbps(bytes: 1250000, elapsed: const Duration(seconds: 1)),
        closeTo(10.0, 0.001),
      );
      expect(
        calculateKaserMbps(bytes: 250000, elapsed: const Duration(milliseconds: 500)),
        closeTo(4.0, 0.001),
      );
      expect(calculateKaserMbps(bytes: 0, elapsed: const Duration(seconds: 1)), 0.0);
      expect(calculateKaserMbps(bytes: 1000, elapsed: Duration.zero), 0.0);
    });
  });

  group('KaserSpeedTestCancel & error formatting', () {
    test('cancel token is idempotent, notifies listeners, and throws when checked', () {
      final token = KaserSpeedTestCancel();
      var calls = 0;
      token.onCancel(() => calls++);

      expect(token.isCancelled, isFalse);
      token.cancel();
      token.cancel();

      expect(token.isCancelled, isTrue);
      expect(calls, 1);
      expect(token.throwIfCancelled, throwsA(isA<KaserToolsCancelledException>()));
    });

    test('pre-cancelled runKaserSpeedTest returns cancelled without opening a client', () async {
      final token = KaserSpeedTestCancel()..cancel();
      var factoryCalled = false;
      final result = await runKaserSpeedTest(
        vpnConnected: true,
        mixedPort: 12334,
        cancel: token,
        clientFactory: () {
          factoryCalled = true;
          return HttpClient();
        },
      );
      expect(factoryCalled, isFalse);
      expect(result.phase, KaserSpeedTestPhase.cancelled);
    });

    test('formats common errors into simple Arabic messages', () {
      expect(kaserToolsFormatError(TimeoutException('timeout')), contains('انتهت مهلة الاتصال'));
      expect(kaserToolsFormatError(const SocketException('Failed host lookup')), contains('DNS'));
      expect(kaserToolsFormatError(const HandshakeException('tls')), contains('TLS'));
      expect(kaserToolsFormatError(const KaserToolsHttpException(503)), contains('503'));
    });
  });
}
