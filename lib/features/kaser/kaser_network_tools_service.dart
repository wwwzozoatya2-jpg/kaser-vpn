import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:hiddify/features/kaser/kaser_certs.dart';

/// Primary IP metadata endpoint (Cloudflare Speed).
const String kKaserIpPrimaryUrl = 'https://speed.cloudflare.com/meta';

/// Fallback IP metadata endpoint.
const String kKaserIpFallbackUrl = 'https://ipwho.is/';

/// Speed test endpoints (Cloudflare Speed).
const String kKaserSpeedPingUrl = 'https://speed.cloudflare.com/__down?bytes=0';
const String kKaserSpeedDownloadUrl = 'https://speed.cloudflare.com/__down?bytes=10000000';
const String kKaserSpeedUploadUrl = 'https://speed.cloudflare.com/__up';

/// Speed test tuning constants.
const int kKaserSpeedPingSamples = 4;
const int kKaserSpeedDownloadMaxBytes = 10000000; // 10 MB max
const Duration kKaserSpeedDownloadMaxDuration = Duration(seconds: 8);
const int kKaserSpeedUploadTotalBytes = 2000000; // 2 MB
const Duration kKaserSpeedUploadMaxDuration = Duration(seconds: 6);
const int kKaserSpeedUploadChunkBytes = 64 * 1024;
const Duration kKaserToolsTimeout = Duration(seconds: 10);
const Duration kKaserToolsPingTimeout = Duration(seconds: 5);
const Duration kKaserToolsProgressInterval = Duration(milliseconds: 150);

final RegExp _iso2Pattern = RegExp(r'^[A-Z]{2}$');

/// Common Arabic country names for Cloudflare `/meta` responses that only include ISO-2 codes.
const Map<String, String> _kArabicCountryNames = <String, String>{
  'EG': 'مصر',
  'SA': 'السعودية',
  'AE': 'الإمارات',
  'KW': 'الكويت',
  'QA': 'قطر',
  'BH': 'البحرين',
  'OM': 'عُمان',
  'JO': 'الأردن',
  'LB': 'لبنان',
  'IQ': 'العراق',
  'SY': 'سوريا',
  'PS': 'فلسطين',
  'YE': 'اليمن',
  'LY': 'ليبيا',
  'TN': 'تونس',
  'DZ': 'الجزائر',
  'MA': 'المغرب',
  'SD': 'السودان',
  'TR': 'تركيا',
  'DE': 'ألمانيا',
  'NL': 'هولندا',
  'FR': 'فرنسا',
  'GB': 'المملكة المتحدة',
  'US': 'الولايات المتحدة',
  'CA': 'كندا',
  'SE': 'السويد',
  'FI': 'فنلندا',
  'CH': 'سويسرا',
  'IT': 'إيطاليا',
  'ES': 'إسبانيا',
  'PL': 'بولندا',
  'RU': 'روسيا',
  'SG': 'سنغافورة',
  'JP': 'اليابان',
  'KR': 'كوريا الجنوبية',
  'IN': 'الهند',
  'HK': 'هونغ كونغ',
  'AU': 'أستراليا',
  'BR': 'البرازيل',
};

/// Returns true if [port] is a valid TCP port number (1..65535).
bool kaserIsValidMixedPort(int? port) => port != null && port > 0 && port <= 65535;

/// Resolves the `HttpClient.findProxy` directive for Kaser Network Tools.
///
/// When the VPN tunnel is active and the local `sing-box` mixed port is valid,
/// traffic MUST be routed through `PROXY 127.0.0.1:<mixedPort>` because the
/// app itself is excluded from `tun0`. Otherwise, traffic goes `DIRECT`.
String resolveKaserToolsProxy({
  required bool vpnConnected,
  required int? mixedPort,
}) {
  if (vpnConnected && kaserIsValidMixedPort(mixedPort)) {
    return 'PROXY 127.0.0.1:$mixedPort';
  }
  return 'DIRECT';
}

/// Creates a configured [HttpClient] for IP checking and speed testing.
HttpClient createKaserToolsHttpClient({
  required bool vpnConnected,
  required int? mixedPort,
}) {
  final proxyDirective = resolveKaserToolsProxy(
    vpnConnected: vpnConnected,
    mixedPort: mixedPort,
  );
  final client = HttpClient(context: kaserCreateHttpSecurityContext());
  client.connectionTimeout = kKaserToolsTimeout;
  client.idleTimeout = const Duration(seconds: 15);
  client.userAgent = 'KaserVPN-NetworkTools/1.0';
  client.findProxy = (_) => proxyDirective;
  return client;
}

/// Converts a 2-letter ISO country code (e.g. `"US"`) into its Unicode flag emoji (e.g. `"🇺🇸"`).
String? kaserToolsFlagEmoji(String? iso2) {
  final code = iso2?.trim().toUpperCase();
  if (code == null || !_iso2Pattern.hasMatch(code)) return null;
  return String.fromCharCodes([
    0x1F1E6 + (code.codeUnitAt(0) - 0x41),
    0x1F1E6 + (code.codeUnitAt(1) - 0x41),
  ]);
}

/// Computes decimal megabits per second (Mbps) from transferred [bytes] and [elapsed] duration.
double calculateKaserMbps({
  required int bytes,
  required Duration elapsed,
}) {
  final micros = elapsed.inMicroseconds;
  if (bytes <= 0 || micros <= 0) return 0.0;
  // (bytes * 8 bits) / (micros / 1e6 s) / 1e6 = (bytes * 8) / micros
  return (bytes * 8.0) / micros;
}

/// Exception thrown when a network tool receives a non-2xx HTTP response.
class KaserToolsHttpException implements Exception {
  const KaserToolsHttpException(this.statusCode, [this.message]);

  final int statusCode;
  final String? message;

  @override
  String toString() =>
      message != null ? 'KaserToolsHttpException($statusCode: $message)' : 'KaserToolsHttpException($statusCode)';
}

/// Exception thrown internally when the user cancels a running test.
class KaserToolsCancelledException implements Exception {
  const KaserToolsCancelledException();

  @override
  String toString() => 'KaserToolsCancelledException';
}

/// Typed result returned by the IP Checker.
class KaserIpInfo {
  const KaserIpInfo({
    required this.ip,
    required this.countryCode,
    required this.countryName,
    required this.city,
    required this.isp,
    required this.viaVpn,
    required this.source,
  });

  final String ip;
  final String countryCode;
  final String countryName;
  final String city;
  final String isp;
  final bool viaVpn;
  final String source;

  String? get flagEmoji => kaserToolsFlagEmoji(countryCode);

  /// Parses JSON returned by `https://speed.cloudflare.com/meta`.
  factory KaserIpInfo.fromCloudflareMeta(
    Map<String, dynamic> json, {
    required bool viaVpn,
  }) {
    final ip = _cleanStr(json['clientIp']);
    if (ip.isEmpty) {
      throw const FormatException('Missing clientIp in Cloudflare meta response');
    }
    final countryCode = _cleanStr(json['country']).toUpperCase();
    final countryName = _kArabicCountryNames[countryCode] ?? countryCode;
    final city = _cleanStr(json['city']);
    final asOrg = _cleanStr(json['asOrganization']);
    final asn = json['asn'];
    final isp = asOrg.isNotEmpty
        ? asOrg
        : (asn != null && _cleanStr(asn).isNotEmpty ? 'AS${_cleanStr(asn)}' : '');

    return KaserIpInfo(
      ip: ip,
      countryCode: countryCode,
      countryName: countryName,
      city: city,
      isp: isp,
      viaVpn: viaVpn,
      source: 'Cloudflare',
    );
  }

  /// Parses JSON returned by `https://ipwho.is/`.
  factory KaserIpInfo.fromIpWhoIs(
    Map<String, dynamic> json, {
    required bool viaVpn,
  }) {
    if (json['success'] == false) {
      final msg = _cleanStr(json['message']);
      throw FormatException(msg.isNotEmpty ? msg : 'ipwho.is returned success=false');
    }
    final ip = _cleanStr(json['ip']);
    if (ip.isEmpty) {
      throw const FormatException('Missing ip in ipwho.is response');
    }
    final countryCode = _cleanStr(json['country_code']).toUpperCase();
    final rawCountry = _cleanStr(json['country']);
    final countryName = _kArabicCountryNames[countryCode] ?? (rawCountry.isNotEmpty ? rawCountry : countryCode);
    final city = _cleanStr(json['city']);

    final connection = json['connection'];
    var isp = '';
    if (connection is Map) {
      final rawIsp = _cleanStr(connection['isp']);
      final rawOrg = _cleanStr(connection['org']);
      isp = rawIsp.isNotEmpty ? rawIsp : rawOrg;
    }

    return KaserIpInfo(
      ip: ip,
      countryCode: countryCode,
      countryName: countryName,
      city: city,
      isp: isp,
      viaVpn: viaVpn,
      source: 'ipwho.is',
    );
  }
}

/// Converts low-level network exceptions into simple, user-friendly Arabic messages.
String kaserToolsFormatError(Object error) {
  if (error is KaserToolsCancelledException) {
    return 'تم إيقاف الفحص.';
  }
  if (error is TimeoutException) {
    return 'انتهت مهلة الاتصال — تحقّق من سرعة الإنترنت أو جرّب مرة أخرى.';
  }
  if (error is KaserToolsHttpException) {
    return 'تعذّر إتمام الطلب (رمز الاستجابة ${error.statusCode}). حاول مرة أخرى بعد قليل.';
  }
  if (error is HandshakeException || error is TlsException) {
    return 'فشل الاتصال الآمن (TLS) بالخادم. تحقّق من التاريخ والوقت أو جرّب خادماً آخر.';
  }
  if (error is SocketException) {
    final lower = error.message.toLowerCase();
    final osLower = (error.osError?.message ?? '').toLowerCase();
    final combined = '$lower $osLower';
    if (combined.contains('failed host lookup') ||
        combined.contains('no address associated') ||
        combined.contains('name or service not known') ||
        combined.contains('temporary failure in name resolution')) {
      return 'تعذّر الوصول إلى العنوان (DNS) — تأكّد من اتصال الإنترنت.';
    }
    if (combined.contains('connection refused')) {
      return 'تم رفض الاتصال المحلي — تأكّد من استقرار اتصال الـ VPN ثم أعد المحاولة.';
    }
    if (combined.contains('network is unreachable') ||
        combined.contains('no route to host') ||
        combined.contains('software caused connection abort')) {
      return 'لا يوجد اتصال بالإنترنت حالياً. تحقّق من الشبكة وأعد المحاولة.';
    }
    return 'تعذّر الاتصال بالخادم — تحقّق من اتصال الإنترنت أو الـ VPN.';
  }
  if (error is HttpException) {
    return 'حدث خطأ أثناء الاتصال بالخادم. حاول مرة أخرى.';
  }
  if (error is FormatException) {
    return 'تم استلام بيانات غير مكتملة من الخادم. حاول مرة أخرى.';
  }
  return 'حدث خطأ غير متوقع أثناء الفحص. حاول مرة أخرى.';
}

/// Optional injection point for unit-testing [fetchKaserIpInfo] without live network calls.
typedef KaserJsonFetcher = Future<Map<String, dynamic>> Function(Uri uri);

/// Fetches the current public IP metadata, trying Cloudflare first then falling back to `ipwho.is`.
Future<KaserIpInfo> fetchKaserIpInfo({
  required bool vpnConnected,
  required int? mixedPort,
  KaserJsonFetcher? jsonFetcher,
}) async {
  final viaVpn = vpnConnected && kaserIsValidMixedPort(mixedPort);
  HttpClient? ownedClient;
  final fetcher = jsonFetcher ??
      (Uri uri) {
        ownedClient ??= createKaserToolsHttpClient(
          vpnConnected: vpnConnected,
          mixedPort: mixedPort,
        );
        return _fetchJson(ownedClient!, uri);
      };

  try {
    Object? primaryError;
    try {
      final data = await fetcher(Uri.parse(kKaserIpPrimaryUrl));
      return KaserIpInfo.fromCloudflareMeta(data, viaVpn: viaVpn);
    } catch (e) {
      primaryError = e;
    }

    try {
      final data = await fetcher(Uri.parse(kKaserIpFallbackUrl));
      return KaserIpInfo.fromIpWhoIs(data, viaVpn: viaVpn);
    } catch (fallbackError) {
      // Prefer the primary error when both fail unless fallback gave a clearer HTTP/TLS failure.
      if (primaryError is SocketException || primaryError is TimeoutException) {
        throw primaryError;
      }
      throw fallbackError;
    }
  } finally {
    ownedClient?.close(force: true);
  }
}

Future<Map<String, dynamic>> _fetchJson(HttpClient client, Uri uri) async {
  final request = await client.getUrl(uri).timeout(kKaserToolsTimeout);
  request.headers.set(HttpHeaders.acceptHeader, 'application/json');
  request.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
  final response = await request.close().timeout(kKaserToolsTimeout);
  final body = await response.transform(utf8.decoder).join().timeout(kKaserToolsTimeout);
  if (response.statusCode < 200 || response.statusCode >= 300) {
    throw KaserToolsHttpException(response.statusCode);
  }
  final decoded = jsonDecode(body);
  if (decoded is! Map) {
    throw const FormatException('Expected JSON object');
  }
  return Map<String, dynamic>.from(decoded);
}

/// Active phase of the speed test pipeline.
enum KaserSpeedTestPhase {
  idle,
  ping,
  download,
  upload,
  done,
  cancelled,
  error,
}

/// Live snapshot emitted during and after [runKaserSpeedTest].
class KaserSpeedTestProgress {
  const KaserSpeedTestProgress({
    required this.phase,
    required this.viaVpn,
    this.phaseProgress = 0.0,
    this.overallProgress = 0.0,
    this.pingMs,
    this.downloadMbps,
    this.uploadMbps,
    this.downloadedBytes = 0,
    this.uploadedBytes = 0,
    this.errorMessage,
  });

  final KaserSpeedTestPhase phase;
  final bool viaVpn;
  final double phaseProgress;
  final double overallProgress;
  final double? pingMs;
  final double? downloadMbps;
  final double? uploadMbps;
  final int downloadedBytes;
  final int uploadedBytes;
  final String? errorMessage;

  bool get isRunning =>
      phase == KaserSpeedTestPhase.ping ||
      phase == KaserSpeedTestPhase.download ||
      phase == KaserSpeedTestPhase.upload;

  KaserSpeedTestProgress copyWith({
    KaserSpeedTestPhase? phase,
    bool? viaVpn,
    double? phaseProgress,
    double? overallProgress,
    double? pingMs,
    double? downloadMbps,
    double? uploadMbps,
    int? downloadedBytes,
    int? uploadedBytes,
    String? errorMessage,
  }) {
    return KaserSpeedTestProgress(
      phase: phase ?? this.phase,
      viaVpn: viaVpn ?? this.viaVpn,
      phaseProgress: phaseProgress ?? this.phaseProgress,
      overallProgress: overallProgress ?? this.overallProgress,
      pingMs: pingMs ?? this.pingMs,
      downloadMbps: downloadMbps ?? this.downloadMbps,
      uploadMbps: uploadMbps ?? this.uploadMbps,
      downloadedBytes: downloadedBytes ?? this.downloadedBytes,
      uploadedBytes: uploadedBytes ?? this.uploadedBytes,
      errorMessage: errorMessage ?? this.errorMessage,
    );
  }
}

/// Immediate cancellation token that aborts any active [HttpClient] with `force: true`.
class KaserSpeedTestCancel {
  bool _cancelled = false;
  HttpClient? _activeClient;
  final List<void Function()> _listeners = <void Function()>[];

  bool get isCancelled => _cancelled;

  void attachClient(HttpClient client) {
    _activeClient = client;
    if (_cancelled) {
      _safeForceClose(client);
    }
  }

  void detachClient(HttpClient client) {
    if (identical(_activeClient, client)) {
      _activeClient = null;
    }
  }

  void onCancel(void Function() listener) {
    if (_cancelled) {
      try {
        listener();
      } catch (_) {}
      return;
    }
    _listeners.add(listener);
  }

  void removeCancelListener(void Function() listener) {
    _listeners.remove(listener);
  }

  void throwIfCancelled() {
    if (_cancelled) throw const KaserToolsCancelledException();
  }

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    final client = _activeClient;
    _activeClient = null;
    if (client != null) {
      _safeForceClose(client);
    }
    final pending = List<void Function()>.of(_listeners);
    _listeners.clear();
    for (final listener in pending) {
      try {
        listener();
      } catch (_) {}
    }
  }

  static void _safeForceClose(HttpClient client) {
    try {
      client.close(force: true);
    } catch (_) {}
  }
}

/// Runs Ping -> Download -> Upload speed test against Cloudflare Speed endpoints.
///
/// Emits throttled progress updates via [onProgress] and stops immediately when
/// [cancel] is triggered. Always closes its [HttpClient] in `finally`.
Future<KaserSpeedTestProgress> runKaserSpeedTest({
  required bool vpnConnected,
  required int? mixedPort,
  required KaserSpeedTestCancel cancel,
  void Function(KaserSpeedTestProgress progress)? onProgress,
  HttpClient Function()? clientFactory,
}) async {
  final viaVpn = vpnConnected && kaserIsValidMixedPort(mixedPort);
  var current = KaserSpeedTestProgress(
    phase: KaserSpeedTestPhase.idle,
    viaVpn: viaVpn,
  );

  void emit(KaserSpeedTestProgress next) {
    current = next;
    onProgress?.call(next);
  }

  if (cancel.isCancelled) {
    final cancelled = current.copyWith(phase: KaserSpeedTestPhase.cancelled);
    emit(cancelled);
    return cancelled;
  }

  final client = clientFactory?.call() ??
      createKaserToolsHttpClient(
        vpnConnected: vpnConnected,
        mixedPort: mixedPort,
      );
  cancel.attachClient(client);

  try {
    // ── Step 1: Ping (average of 4 lightweight GETs) ────────────────────────
    emit(
      current.copyWith(
        phase: KaserSpeedTestPhase.ping,
        phaseProgress: 0.0,
        overallProgress: 0.02,
      ),
    );
    final pingMs = await _measurePing(
      client: client,
      cancel: cancel,
      onSample: (avgMs, done, total) {
        final ratio = done / total;
        emit(
          current.copyWith(
            phase: KaserSpeedTestPhase.ping,
            pingMs: avgMs,
            phaseProgress: ratio,
            overallProgress: 0.20 * ratio,
          ),
        );
      },
    );
    cancel.throwIfCancelled();

    // ── Step 2: Download (10 MB max OR 8 seconds max) ───────────────────────
    emit(
      current.copyWith(
        phase: KaserSpeedTestPhase.download,
        pingMs: pingMs,
        phaseProgress: 0.0,
        overallProgress: 0.20,
      ),
    );
    final (downloadMbps, downloadedBytes) = await _measureDownload(
      client: client,
      cancel: cancel,
      onUpdate: (mbps, bytes, ratio) {
        emit(
          current.copyWith(
            phase: KaserSpeedTestPhase.download,
            downloadMbps: mbps,
            downloadedBytes: bytes,
            phaseProgress: ratio,
            overallProgress: 0.20 + (0.45 * ratio),
          ),
        );
      },
    );
    cancel.throwIfCancelled();

    // ── Step 3: Upload (2 MB chunked POST, 6 seconds max) ───────────────────
    emit(
      current.copyWith(
        phase: KaserSpeedTestPhase.upload,
        downloadMbps: downloadMbps,
        downloadedBytes: downloadedBytes,
        phaseProgress: 0.0,
        overallProgress: 0.65,
      ),
    );
    final (uploadMbps, uploadedBytes) = await _measureUpload(
      client: client,
      cancel: cancel,
      onUpdate: (mbps, bytes, ratio) {
        emit(
          current.copyWith(
            phase: KaserSpeedTestPhase.upload,
            uploadMbps: mbps,
            uploadedBytes: bytes,
            phaseProgress: ratio,
            overallProgress: 0.65 + (0.35 * ratio),
          ),
        );
      },
    );
    cancel.throwIfCancelled();

    final done = current.copyWith(
      phase: KaserSpeedTestPhase.done,
      pingMs: pingMs,
      downloadMbps: downloadMbps,
      uploadMbps: uploadMbps,
      downloadedBytes: downloadedBytes,
      uploadedBytes: uploadedBytes,
      phaseProgress: 1.0,
      overallProgress: 1.0,
    );
    emit(done);
    return done;
  } on KaserToolsCancelledException {
    final cancelled = current.copyWith(phase: KaserSpeedTestPhase.cancelled);
    emit(cancelled);
    return cancelled;
  } catch (e) {
    if (cancel.isCancelled) {
      final cancelled = current.copyWith(phase: KaserSpeedTestPhase.cancelled);
      emit(cancelled);
      return cancelled;
    }
    final errored = current.copyWith(
      phase: KaserSpeedTestPhase.error,
      errorMessage: kaserToolsFormatError(e),
    );
    emit(errored);
    return errored;
  } finally {
    cancel.detachClient(client);
    try {
      client.close(force: true);
    } catch (_) {}
  }
}

Future<double> _measurePing({
  required HttpClient client,
  required KaserSpeedTestCancel cancel,
  required void Function(double avgMs, int done, int total) onSample,
}) async {
  final pingUri = Uri.parse(kKaserSpeedPingUrl);
  final samples = <double>[];

  for (var i = 0; i < kKaserSpeedPingSamples; i++) {
    cancel.throwIfCancelled();
    final sw = Stopwatch()..start();
    final request = await client.getUrl(pingUri).timeout(kKaserToolsPingTimeout);
    request.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
    final response = await request.close().timeout(kKaserToolsPingTimeout);
    await response.drain<void>().timeout(kKaserToolsPingTimeout);
    sw.stop();
    cancel.throwIfCancelled();

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw KaserToolsHttpException(response.statusCode);
    }
    samples.add(sw.elapsedMicroseconds / 1000.0);
    final avg = samples.reduce((a, b) => a + b) / samples.length;
    onSample(avg, i + 1, kKaserSpeedPingSamples);
  }

  return samples.reduce((a, b) => a + b) / samples.length;
}

Future<(double, int)> _measureDownload({
  required HttpClient client,
  required KaserSpeedTestCancel cancel,
  required void Function(double mbps, int bytes, double ratio) onUpdate,
}) async {
  final uri = Uri.parse(kKaserSpeedDownloadUrl);
  final request = await client.getUrl(uri).timeout(kKaserToolsTimeout);
  request.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
  request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
  final response = await request.close().timeout(kKaserToolsTimeout);
  cancel.throwIfCancelled();

  if (response.statusCode < 200 || response.statusCode >= 300) {
    await response.drain<void>().catchError((_) {});
    throw KaserToolsHttpException(response.statusCode);
  }

  final sw = Stopwatch()..start();
  final completer = Completer<void>();
  var totalBytes = 0;
  var lastEmitMs = -kKaserToolsProgressInterval.inMilliseconds;
  StreamSubscription<List<int>>? sub;
  Timer? deadlineTimer;
  var stoppedByDeadline = false;

  void finishOk() {
    if (!completer.isCompleted) completer.complete();
  }

  void finishErr(Object err, [StackTrace? st]) {
    if (!completer.isCompleted) completer.completeError(err, st);
  }

  void onCancelCallback() {
    finishErr(const KaserToolsCancelledException());
  }

  cancel.onCancel(onCancelCallback);
  deadlineTimer = Timer(kKaserSpeedDownloadMaxDuration, () {
    stoppedByDeadline = true;
    finishOk();
  });

  sub = response.listen(
    (chunk) {
      if (completer.isCompleted) return;
      totalBytes += chunk.length;
      final elapsedMs = sw.elapsedMilliseconds;
      if (elapsedMs - lastEmitMs >= kKaserToolsProgressInterval.inMilliseconds) {
        lastEmitMs = elapsedMs;
        final mbps = calculateKaserMbps(bytes: totalBytes, elapsed: sw.elapsed);
        final byteRatio = totalBytes / kKaserSpeedDownloadMaxBytes;
        final timeRatio = elapsedMs / kKaserSpeedDownloadMaxDuration.inMilliseconds;
        final ratio = (byteRatio > timeRatio ? byteRatio : timeRatio).clamp(0.0, 1.0);
        onUpdate(mbps, totalBytes, ratio);
      }
      if (totalBytes >= kKaserSpeedDownloadMaxBytes) {
        finishOk();
      }
    },
    onDone: finishOk,
    onError: (Object err, StackTrace st) {
      if (cancel.isCancelled) {
        finishErr(const KaserToolsCancelledException());
      } else if (stoppedByDeadline && totalBytes > 0) {
        finishOk();
      } else {
        finishErr(err, st);
      }
    },
    cancelOnError: true,
  );

  try {
    await completer.future;
  } finally {
    deadlineTimer.cancel();
    cancel.removeCancelListener(onCancelCallback);
    await sub.cancel().catchError((_) {});
    sw.stop();
  }

  cancel.throwIfCancelled();
  final finalMbps = calculateKaserMbps(bytes: totalBytes, elapsed: sw.elapsed);
  onUpdate(finalMbps, totalBytes, 1.0);
  return (finalMbps, totalBytes);
}

Future<(double, int)> _measureUpload({
  required HttpClient client,
  required KaserSpeedTestCancel cancel,
  required void Function(double mbps, int bytes, double ratio) onUpdate,
}) async {
  final uri = Uri.parse(kKaserSpeedUploadUrl);
  final request = await client.postUrl(uri).timeout(kKaserToolsTimeout);
  request.bufferOutput = false;
  request.headers.contentType = ContentType.binary;
  request.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
  request.contentLength = kKaserSpeedUploadTotalBytes;
  cancel.throwIfCancelled();

  final chunkBuffer = Uint8List(kKaserSpeedUploadChunkBytes);
  final sw = Stopwatch()..start();
  var sentBytes = 0;
  var lastEmitMs = -kKaserToolsProgressInterval.inMilliseconds;
  var deadlineHit = false;

  final deadlineTimer = Timer(kKaserSpeedUploadMaxDuration, () {
    deadlineHit = true;
    try {
      request.abort();
    } catch (_) {}
  });

  void onCancelCallback() {
    try {
      request.abort();
    } catch (_) {}
  }

  cancel.onCancel(onCancelCallback);

  try {
    while (sentBytes < kKaserSpeedUploadTotalBytes && !deadlineHit && !cancel.isCancelled) {
      final remaining = kKaserSpeedUploadTotalBytes - sentBytes;
      final size = remaining < chunkBuffer.length ? remaining : chunkBuffer.length;
      final slice = size == chunkBuffer.length
          ? chunkBuffer
          : Uint8List.sublistView(chunkBuffer, 0, size);

      request.add(slice);
      await request.flush();
      sentBytes += size;

      final elapsedMs = sw.elapsedMilliseconds;
      if (elapsedMs - lastEmitMs >= kKaserToolsProgressInterval.inMilliseconds) {
        lastEmitMs = elapsedMs;
        final mbps = calculateKaserMbps(bytes: sentBytes, elapsed: sw.elapsed);
        final byteRatio = sentBytes / kKaserSpeedUploadTotalBytes;
        final timeRatio = elapsedMs / kKaserSpeedUploadMaxDuration.inMilliseconds;
        final ratio = (byteRatio > timeRatio ? byteRatio : timeRatio).clamp(0.0, 1.0);
        onUpdate(mbps, sentBytes, ratio);
      }
    }

    cancel.throwIfCancelled();

    if (!deadlineHit) {
      final response = await request.close().timeout(kKaserToolsTimeout);
      await response.drain<void>().timeout(kKaserToolsTimeout);
      cancel.throwIfCancelled();
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw KaserToolsHttpException(response.statusCode);
      }
    }
  } catch (e) {
    if (cancel.isCancelled) {
      throw const KaserToolsCancelledException();
    }
    if (deadlineHit && sentBytes > 0) {
      // Stopped cleanly at the 6s upload cap with real measured bytes.
    } else {
      rethrow;
    }
  } finally {
    deadlineTimer.cancel();
    cancel.removeCancelListener(onCancelCallback);
    sw.stop();
  }

  cancel.throwIfCancelled();
  final finalMbps = calculateKaserMbps(bytes: sentBytes, elapsed: sw.elapsed);
  onUpdate(finalMbps, sentBytes, 1.0);
  return (finalMbps, sentBytes);
}

String _cleanStr(Object? value) => value == null ? '' : value.toString().trim();
