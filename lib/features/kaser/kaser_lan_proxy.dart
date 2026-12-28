import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:hiddify/core/notification/in_app_notification_controller.dart';
import 'package:hiddify/core/router/go_router/go_router_notifier.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/settings/data/config_option_repository.dart';
import 'package:hiddify/utils/custom_loggers.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

const int kKaserDefaultLanProxyPort = 8888;
const int kKaserMinLanProxyPort = 1024;
const int kKaserMaxLanProxyPort = 65535;
const String kKaserLanProxyPortKey = 'kaser_lan_proxy_port';
const String kKaserLanProxyEnabledKey = 'kaser_lan_proxy_enabled';

const String kKaserLanProxyMethodChannel = 'kaser.vpn/lan_proxy';
const String kKaserLanProxyEventChannel = 'kaser.vpn/lan_proxy/events';

final _log = infraLogger('KaserLanProxy');

@immutable
class KaserLanProxyAddress {
  const KaserLanProxyAddress({
    required this.ip,
    required this.interfaceName,
    required this.kind,
    required this.label,
  });

  final String ip;
  final String interfaceName;
  final String kind; // hotspot | wifi | ethernet | usb | other
  final String label;

  factory KaserLanProxyAddress.fromMap(Map<Object?, Object?> map) {
    return KaserLanProxyAddress(
      ip: (map['ip'] ?? '').toString(),
      interfaceName: (map['interface'] ?? '').toString(),
      kind: (map['kind'] ?? 'other').toString(),
      label: (map['label'] ?? 'LAN').toString(),
    );
  }
}

@immutable
class KaserLanProxyDevice {
  const KaserLanProxyDevice({
    required this.ip,
    required this.activeCount,
    required this.bytesSent,
    required this.bytesRecv,
    required this.firstSeenMs,
    required this.lastSeenMs,
  });

  final String ip;
  final int activeCount;
  final int bytesSent;
  final int bytesRecv;
  final int firstSeenMs;
  final int lastSeenMs;

  factory KaserLanProxyDevice.fromMap(Map<Object?, Object?> map) {
    return KaserLanProxyDevice(
      ip: (map['ip'] ?? '').toString(),
      activeCount: _toInt(map['activeCount']),
      bytesSent: _toInt(map['bytesSent']),
      bytesRecv: _toInt(map['bytesRecv']),
      firstSeenMs: _toInt(map['firstSeenMs']),
      lastSeenMs: _toInt(map['lastSeenMs']),
    );
  }
}

@immutable
class KaserLanProxyStatus {
  const KaserLanProxyStatus({
    this.running = false,
    this.port = kKaserDefaultLanProxyPort,
    this.mixedPort = 12334,
    this.authRequired = false,
    this.addresses = const [],
    this.activeConnections = 0,
    this.totalConnections = 0,
    this.sentBps = 0,
    this.recvBps = 0,
    this.maxSentBps = 0,
    this.maxRecvBps = 0,
    this.totalSentBytes = 0,
    this.totalRecvBytes = 0,
    this.connectedDevices = const [],
    this.newDeviceIp,
    this.error,
  });

  final bool running;
  final int port;
  final int mixedPort;
  final bool authRequired;
  final List<KaserLanProxyAddress> addresses;
  final int activeConnections;
  final int totalConnections;
  final int sentBps;
  final int recvBps;
  final int maxSentBps;
  final int maxRecvBps;
  final int totalSentBytes;
  final int totalRecvBytes;
  final List<KaserLanProxyDevice> connectedDevices;
  final String? newDeviceIp;
  final String? error;

  KaserLanProxyStatus copyWith({
    bool? running,
    int? port,
    int? mixedPort,
    bool? authRequired,
    List<KaserLanProxyAddress>? addresses,
    int? activeConnections,
    int? totalConnections,
    int? sentBps,
    int? recvBps,
    int? maxSentBps,
    int? maxRecvBps,
    int? totalSentBytes,
    int? totalRecvBytes,
    List<KaserLanProxyDevice>? connectedDevices,
    String? newDeviceIp,
    bool clearNewDeviceIp = false,
    String? error,
    bool clearError = false,
  }) {
    return KaserLanProxyStatus(
      running: running ?? this.running,
      port: port ?? this.port,
      mixedPort: mixedPort ?? this.mixedPort,
      authRequired: authRequired ?? this.authRequired,
      addresses: addresses ?? this.addresses,
      activeConnections: activeConnections ?? this.activeConnections,
      totalConnections: totalConnections ?? this.totalConnections,
      sentBps: sentBps ?? this.sentBps,
      recvBps: recvBps ?? this.recvBps,
      maxSentBps: maxSentBps ?? this.maxSentBps,
      maxRecvBps: maxRecvBps ?? this.maxRecvBps,
      totalSentBytes: totalSentBytes ?? this.totalSentBytes,
      totalRecvBytes: totalRecvBytes ?? this.totalRecvBytes,
      connectedDevices: connectedDevices ?? this.connectedDevices,
      newDeviceIp: clearNewDeviceIp ? null : (newDeviceIp ?? this.newDeviceIp),
      error: clearError ? null : (error ?? this.error),
    );
  }

  factory KaserLanProxyStatus.fromMap(Map<Object?, Object?> map) {
    final rawAddrs = map['addresses'];
    final addrs = <KaserLanProxyAddress>[];
    if (rawAddrs is List) {
      for (final item in rawAddrs) {
        if (item is Map) addrs.add(KaserLanProxyAddress.fromMap(item));
      }
    }
    final rawDevices = map['connectedDevices'];
    final devices = <KaserLanProxyDevice>[];
    if (rawDevices is List) {
      for (final item in rawDevices) {
        if (item is Map) devices.add(KaserLanProxyDevice.fromMap(item));
      }
    }
    final rawNewIp = map['newDeviceIp'];
    final rawError = map['error'];
    return KaserLanProxyStatus(
      running: map['running'] == true,
      port: _toInt(map['port'], fallback: kKaserDefaultLanProxyPort),
      mixedPort: _toInt(map['mixedPort'], fallback: 12334),
      authRequired: map['authRequired'] == true,
      addresses: addrs,
      activeConnections: _toInt(map['activeConnections']),
      totalConnections: _toInt(map['totalConnections']),
      sentBps: _toInt(map['sentBps']),
      recvBps: _toInt(map['recvBps']),
      maxSentBps: _toInt(map['maxSentBps']),
      maxRecvBps: _toInt(map['maxRecvBps']),
      totalSentBytes: _toInt(map['totalSentBytes']),
      totalRecvBytes: _toInt(map['totalRecvBytes']),
      connectedDevices: devices,
      newDeviceIp: rawNewIp == null || rawNewIp.toString().isEmpty ? null : rawNewIp.toString(),
      error: rawError == null || rawError.toString().isEmpty ? null : rawError.toString(),
    );
  }
}

int _toInt(Object? value, {int fallback = 0}) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  return int.tryParse(value?.toString() ?? '') ?? fallback;
}

bool kaserIsValidLanProxyPort(int? port) =>
    port != null && port >= kKaserMinLanProxyPort && port <= kKaserMaxLanProxyPort;

/// Pure-Dart TCP LAN relay for Windows, Linux, and macOS.
/// Mirrors the Android `KaserLanProxy.kt` behavior & telemetry contract.
class _DesktopDeviceStats {
  _DesktopDeviceStats(this.ip, this.firstSeenMs) : lastSeenMs = firstSeenMs;

  final String ip;
  final int firstSeenMs;
  int lastSeenMs;
  int activeCount = 0;
  int bytesSent = 0;
  int bytesRecv = 0;
}

class _DesktopLanProxyEngine {
  static const int _maxActiveConnections = 128;

  final StreamController<KaserLanProxyStatus> _controller = StreamController<KaserLanProxyStatus>.broadcast();
  ServerSocket? _server;
  final Set<Socket> _activeSockets = {};
  Timer? _tickTimer;

  bool _running = false;
  int _port = kKaserDefaultLanProxyPort;
  int _mixedPort = 12334;
  String? _lastError;

  int _activeConnections = 0;
  int _totalConnections = 0;
  int _totalSentBytes = 0;
  int _totalRecvBytes = 0;
  int _sentBps = 0;
  int _recvBps = 0;
  int _maxSentBps = 0;
  int _maxRecvBps = 0;
  int _prevSentBytes = 0;
  int _prevRecvBytes = 0;
  int _prevSampleMs = 0;

  final Map<String, _DesktopDeviceStats> _devices = {};
  final Set<String> _knownIps = {};

  Stream<KaserLanProxyStatus> get stream => _controller.stream;

  Future<KaserLanProxyStatus> start({int? port, required int mixedPort}) async {
    final prefs = await SharedPreferences.getInstance();
    final savedPort = prefs.getInt(kKaserLanProxyPortKey) ?? kKaserDefaultLanProxyPort;
    final targetPort = kaserIsValidLanProxyPort(port)
        ? port!
        : (kaserIsValidLanProxyPort(savedPort) ? savedPort : kKaserDefaultLanProxyPort);
    _mixedPort = kaserIsValidLanProxyPort(mixedPort) ? mixedPort : _mixedPort;
    await prefs.setInt(kKaserLanProxyPortKey, targetPort);

    if (_running && _port == targetPort && _server != null) {
      _lastError = null;
      await prefs.setBool(kKaserLanProxyEnabledKey, true);
      final snap = await _buildSnapshot();
      _emit(snap);
      return snap;
    }

    await _stopInternal();

    try {
      final server = await ServerSocket.bind(InternetAddress.anyIPv4, targetPort, shared: false);
      _server = server;
      _port = targetPort;
      _running = true;
      _lastError = null;
      _prevSentBytes = _totalSentBytes;
      _prevRecvBytes = _totalRecvBytes;
      _prevSampleMs = DateTime.now().millisecondsSinceEpoch;
      _sentBps = 0;
      _recvBps = 0;
      await prefs.setBool(kKaserLanProxyEnabledKey, true);

      server.listen(
        (client) => unawaited(_handleClient(client)),
        onError: (_) {},
        cancelOnError: false,
      );

      _tickTimer = Timer.periodic(const Duration(seconds: 1), (_) => unawaited(_onTick()));
      _log.info('desktop LAN proxy started on 0.0.0.0:$_port -> 127.0.0.1:$_mixedPort');
    } on SocketException catch (e) {
      _port = targetPort;
      _running = false;
      _lastError = e.message.isNotEmpty ? e.message : e.osError?.message ?? 'bind_failed';
      await prefs.setBool(kKaserLanProxyEnabledKey, false);
      _log.warning('desktop LAN proxy failed to bind port $targetPort: ${e.runtimeType}');
    } catch (e) {
      _port = targetPort;
      _running = false;
      _lastError = e.runtimeType.toString();
      await prefs.setBool(kKaserLanProxyEnabledKey, false);
      _log.warning('desktop LAN proxy failed to start: ${e.runtimeType}');
    }

    final snap = await _buildSnapshot();
    _emit(snap);
    return snap;
  }

  Future<KaserLanProxyStatus> stop({bool persistDisabled = true}) async {
    if (persistDisabled) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(kKaserLanProxyEnabledKey, false);
    }
    await _stopInternal();
    final snap = await _buildSnapshot();
    _emit(snap);
    return snap;
  }

  Future<void> _stopInternal() async {
    final wasRunning = _running;
    _running = false;
    _tickTimer?.cancel();
    _tickTimer = null;

    final server = _server;
    _server = null;
    if (server != null) {
      try {
        await server.close();
      } catch (_) {}
    }

    final sockets = List<Socket>.from(_activeSockets);
    _activeSockets.clear();
    for (final s in sockets) {
      try {
        s.destroy();
      } catch (_) {}
    }

    _activeConnections = 0;
    for (final d in _devices.values) {
      d.activeCount = 0;
    }
    _knownIps.clear();
    _sentBps = 0;
    _recvBps = 0;

    if (wasRunning) {
      _log.info('desktop LAN proxy stopped');
    }
  }

  Future<KaserLanProxyStatus> setPort(int port, {required int mixedPort}) async {
    if (!kaserIsValidLanProxyPort(port)) {
      _lastError = 'invalid_port';
      final snap = await _buildSnapshot();
      _emit(snap);
      return snap;
    }
    _mixedPort = kaserIsValidLanProxyPort(mixedPort) ? mixedPort : _mixedPort;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(kKaserLanProxyPortKey, port);
    if (!_running) {
      _port = port;
      _lastError = null;
      final snap = await _buildSnapshot();
      _emit(snap);
      return snap;
    }
    return start(port: port, mixedPort: _mixedPort);
  }

  void setMixedPort(int mixedPort) {
    if (kaserIsValidLanProxyPort(mixedPort)) {
      _mixedPort = mixedPort;
    }
  }

  Future<KaserLanProxyStatus> resetStats() async {
    _totalConnections = 0;
    _totalSentBytes = 0;
    _totalRecvBytes = 0;
    _sentBps = 0;
    _recvBps = 0;
    _maxSentBps = 0;
    _maxRecvBps = 0;
    _prevSentBytes = 0;
    _prevRecvBytes = 0;
    _prevSampleMs = DateTime.now().millisecondsSinceEpoch;
    _devices.removeWhere((_, v) => v.activeCount <= 0);
    for (final d in _devices.values) {
      d.bytesSent = 0;
      d.bytesRecv = 0;
    }
    _knownIps
      ..clear()
      ..addAll(_devices.keys);
    final snap = await _buildSnapshot();
    _emit(snap);
    return snap;
  }

  Future<KaserLanProxyStatus> getStatus({int? mixedPort}) async {
    if (!_running) {
      final prefs = await SharedPreferences.getInstance();
      final savedPort = prefs.getInt(kKaserLanProxyPortKey) ?? kKaserDefaultLanProxyPort;
      _port = kaserIsValidLanProxyPort(savedPort) ? savedPort : kKaserDefaultLanProxyPort;
      if (mixedPort != null && kaserIsValidLanProxyPort(mixedPort)) {
        _mixedPort = mixedPort;
      }
    }
    return _buildSnapshot();
  }

  Future<void> _handleClient(Socket client) async {
    if (!_running || _activeConnections >= _maxActiveConnections) {
      try {
        client.destroy();
      } catch (_) {}
      return;
    }

    final now = DateTime.now().millisecondsSinceEpoch;
    final rawIp = client.remoteAddress.address;
    final clientIp = rawIp.startsWith('::ffff:') ? rawIp.substring(7) : rawIp;

    _activeSockets.add(client);
    _activeConnections++;
    _totalConnections++;

    final stats = _devices.putIfAbsent(clientIp, () => _DesktopDeviceStats(clientIp, now));
    stats.activeCount++;
    stats.lastSeenMs = now;

    if (_knownIps.add(clientIp)) {
      unawaited(_buildSnapshot(newDeviceIp: clientIp).then(_emit));
    }

    Socket? upstream;
    StreamSubscription<List<int>>? c2u;
    StreamSubscription<List<int>>? u2c;
    try {
      client.setOption(SocketOption.tcpNoDelay, true);
      upstream = await Socket.connect(
        InternetAddress.loopbackIPv4,
        _mixedPort,
        timeout: const Duration(seconds: 5),
      );
      upstream.setOption(SocketOption.tcpNoDelay, true);
      _activeSockets.add(upstream);

      final done = Completer<void>();
      final up = upstream;

      c2u = client.listen(
        (data) {
          final n = data.length;
          _totalSentBytes += n;
          stats.bytesSent += n;
          stats.lastSeenMs = DateTime.now().millisecondsSinceEpoch;
          try {
            up.add(data);
          } catch (_) {
            if (!done.isCompleted) done.complete();
          }
        },
        onError: (_) {
          if (!done.isCompleted) done.complete();
        },
        onDone: () {
          try {
            up.close();
          } catch (_) {}
          if (!done.isCompleted) done.complete();
        },
        cancelOnError: true,
      );

      u2c = up.listen(
        (data) {
          final n = data.length;
          _totalRecvBytes += n;
          stats.bytesRecv += n;
          stats.lastSeenMs = DateTime.now().millisecondsSinceEpoch;
          try {
            client.add(data);
          } catch (_) {
            if (!done.isCompleted) done.complete();
          }
        },
        onError: (_) {
          if (!done.isCompleted) done.complete();
        },
        onDone: () {
          try {
            client.close();
          } catch (_) {}
          if (!done.isCompleted) done.complete();
        },
        cancelOnError: true,
      );

      await done.future;
    } catch (_) {
      // Upstream unavailable or peer reset; never log payloads.
    } finally {
      await c2u?.cancel();
      await u2c?.cancel();
      if (stats.activeCount > 0) stats.activeCount--;
      stats.lastSeenMs = DateTime.now().millisecondsSinceEpoch;
      if (_activeConnections > 0) _activeConnections--;
      _activeSockets.remove(client);
      if (upstream != null) {
        _activeSockets.remove(upstream);
        try {
          upstream.destroy();
        } catch (_) {}
      }
      try {
        client.destroy();
      } catch (_) {}
    }
  }

  Future<void> _onTick() async {
    if (!_running) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    final elapsed = (now - _prevSampleMs).clamp(1, 60000);
    final sDelta = (_totalSentBytes - _prevSentBytes).clamp(0, 1 << 60);
    final rDelta = (_totalRecvBytes - _prevRecvBytes).clamp(0, 1 << 60);
    _prevSentBytes = _totalSentBytes;
    _prevRecvBytes = _totalRecvBytes;
    _prevSampleMs = now;
    _sentBps = (sDelta * 1000) ~/ elapsed;
    _recvBps = (rDelta * 1000) ~/ elapsed;
    if (_sentBps > _maxSentBps) _maxSentBps = _sentBps;
    if (_recvBps > _maxRecvBps) _maxRecvBps = _recvBps;
    _emit(await _buildSnapshot());
  }

  Future<KaserLanProxyStatus> _buildSnapshot({String? newDeviceIp}) async {
    final devices = _devices.values.toList()
      ..sort((a, b) {
        final byActive = b.activeCount.compareTo(a.activeCount);
        if (byActive != 0) return byActive;
        return b.lastSeenMs.compareTo(a.lastSeenMs);
      });

    return KaserLanProxyStatus(
      running: _running,
      port: _port,
      mixedPort: _mixedPort,
      authRequired: false,
      addresses: await _enumerateLocalIpv4Addresses(),
      activeConnections: _activeConnections,
      totalConnections: _totalConnections,
      sentBps: _sentBps,
      recvBps: _recvBps,
      maxSentBps: _maxSentBps,
      maxRecvBps: _maxRecvBps,
      totalSentBytes: _totalSentBytes,
      totalRecvBytes: _totalRecvBytes,
      connectedDevices: [
        for (final d in devices)
          KaserLanProxyDevice(
            ip: d.ip,
            activeCount: d.activeCount,
            bytesSent: d.bytesSent,
            bytesRecv: d.bytesRecv,
            firstSeenMs: d.firstSeenMs,
            lastSeenMs: d.lastSeenMs,
          ),
      ],
      newDeviceIp: newDeviceIp,
      error: _lastError,
    );
  }

  void _emit(KaserLanProxyStatus status) {
    if (!_controller.isClosed) _controller.add(status);
  }

  Future<List<KaserLanProxyAddress>> _enumerateLocalIpv4Addresses() async {
    final results = <(int, KaserLanProxyAddress)>[];
    try {
      final interfaces = await NetworkInterface.list(
        includeLoopback: false,
        includeLinkLocal: false,
        type: InternetAddressType.IPv4,
      );
      for (final iface in interfaces) {
        final name = iface.name.toLowerCase();
        if (_isExcludedInterface(name)) continue;
        for (final addr in iface.addresses) {
          final ip = addr.address;
          if (addr.isLoopback || addr.isMulticast || ip.startsWith('169.254.') || ip.startsWith('0.')) {
            continue;
          }
          final (kind, label, priority) = _classifyInterface(name, ip);
          results.add((
            priority,
            KaserLanProxyAddress(ip: ip, interfaceName: iface.name, kind: kind, label: label),
          ));
        }
      }
    } catch (_) {
      return const [];
    }
    results.sort((a, b) {
      final byPri = a.$1.compareTo(b.$1);
      if (byPri != 0) return byPri;
      return a.$2.ip.compareTo(b.$2.ip);
    });
    return [for (final item in results) item.$2];
  }

  bool _isExcludedInterface(String name) {
    return name == 'lo' ||
        name.startsWith('tun') ||
        name.startsWith('tap') ||
        name.startsWith('ppp') ||
        name.startsWith('utun') ||
        name.startsWith('wg') ||
        name.startsWith('ipsec') ||
        name.startsWith('tailscale') ||
        name.startsWith('veth') ||
        name.startsWith('docker') ||
        name.contains('wintun') ||
        name.contains('loopback');
  }

  (String, String, int) _classifyInterface(String name, String ip) {
    final isHotspotSubnet = ip.startsWith('192.168.43.') ||
        ip.startsWith('192.168.137.') ||
        ip.startsWith('172.20.10.') ||
        ip.startsWith('192.168.49.');
    if (name.startsWith('ap') ||
        name.startsWith('swlan') ||
        name.startsWith('softap') ||
        name.startsWith('hotspot') ||
        name.startsWith('tether') ||
        name.startsWith('p2p') ||
        name.contains('local area connection*')) {
      return ('hotspot', 'Hotspot', 0);
    }
    if (name.startsWith('wlan') ||
        name.startsWith('wl') ||
        name.startsWith('wifi') ||
        name.contains('wi-fi') ||
        name.contains('wireless') ||
        name == 'en0') {
      if (isHotspotSubnet && name != 'wlan0') {
        return ('hotspot', 'Hotspot', 0);
      }
      return ('wifi', 'Wi-Fi', 1);
    }
    if (name.startsWith('rndis') || name.startsWith('usb') || name.startsWith('ncm') || name.startsWith('enx')) {
      return ('usb', 'USB', 2);
    }
    if (name.startsWith('eth') ||
        name.startsWith('enp') ||
        name.startsWith('ens') ||
        name.startsWith('eno') ||
        name.contains('ethernet')) {
      return ('ethernet', 'Ethernet', 3);
    }
    return isHotspotSubnet ? ('hotspot', 'Hotspot', 0) : ('other', 'LAN', 4);
  }

  Future<void> dispose() async {
    await _stopInternal();
    await _controller.close();
  }
}

final _DesktopLanProxyEngine _desktopEngine = _DesktopLanProxyEngine();

final kaserLanProxyProvider = NotifierProvider<KaserLanProxyController, KaserLanProxyStatus>(
  KaserLanProxyController.new,
);

/// Unified controller for Android (`KaserLanProxy.kt` MethodChannel/EventChannel) and
/// Desktop (pure Dart relay engine).
class KaserLanProxyController extends Notifier<KaserLanProxyStatus> {
  static const MethodChannel _method = MethodChannel(kKaserLanProxyMethodChannel);
  static const EventChannel _events = EventChannel(kKaserLanProxyEventChannel);

  StreamSubscription<Object?>? _androidSub;
  StreamSubscription<KaserLanProxyStatus>? _desktopSub;

  @override
  KaserLanProxyStatus build() {
    ref.onDispose(() {
      _androidSub?.cancel();
      _desktopSub?.cancel();
    });

    // Keep target local mixed port synchronized dynamically without VPN restart.
    ref.listen<int>(ConfigOptions.mixedPort, (_, next) {
      unawaited(_setMixedPort(next));
    });

    // Auto-stop cleanly on desktop when the VPN disconnects (Android handles this natively in BoxService.teardown).
    if (!Platform.isAndroid) {
      ref.listen<bool>(serviceRunningProvider, (previous, next) {
        if (previous == true && next == false && state.running) {
          unawaited(stop());
        }
      });
    }

    if (Platform.isAndroid) {
      _androidSub = _events.receiveBroadcastStream().listen(
        (event) {
          if (event is Map) {
            _applyStatus(KaserLanProxyStatus.fromMap(event));
          }
        },
        onError: (Object err) {
          _log.warning('LAN proxy event stream error: ${err.runtimeType}');
        },
      );
    } else {
      _desktopSub = _desktopEngine.stream.listen(_applyStatus);
    }

    Future.microtask(refresh);
    return const KaserLanProxyStatus();
  }

  void _applyStatus(KaserLanProxyStatus next) {
    final newIp = next.newDeviceIp;
    state = next.copyWith(clearNewDeviceIp: true);
    if (newIp != null && newIp.isNotEmpty) {
      _notifyNewDevice(newIp);
    }
  }

  void _notifyNewDevice(String ip) {
    try {
      final ctx = rootNavKey.currentContext;
      final isAr = ctx != null ? Directionality.of(ctx) == TextDirection.rtl : true;
      final msg = isAr ? 'جهاز جديد متصل بالبروكسي: $ip' : 'New device connected to proxy: $ip';
      ref.read(inAppNotificationControllerProvider).showInfoToast(msg);
    } catch (_) {}
  }

  int _readMixedPort() {
    try {
      return ref.read(ConfigOptions.mixedPort);
    } catch (_) {
      return 12334;
    }
  }

  Future<void> _setMixedPort(int mixedPort) async {
    if (Platform.isAndroid) {
      try {
        await _method.invokeMethod<void>('setMixedPort', {'mixedPort': mixedPort});
      } catch (_) {}
    } else {
      _desktopEngine.setMixedPort(mixedPort);
    }
  }

  Future<void> refresh() async {
    try {
      if (Platform.isAndroid) {
        final raw = await _method.invokeMapMethod<Object?, Object?>('getStatus');
        if (raw != null) _applyStatus(KaserLanProxyStatus.fromMap(raw));
      } else {
        _applyStatus(await _desktopEngine.getStatus(mixedPort: _readMixedPort()));
      }
    } catch (e) {
      _log.debug('LAN proxy status refresh failed: ${e.runtimeType}');
    }
  }

  Future<KaserLanProxyStatus> start({int? port}) async {
    final mixedPort = _readMixedPort();
    try {
      if (Platform.isAndroid) {
        final raw = await _method.invokeMapMethod<Object?, Object?>('start', {
          if (port != null) 'port': port,
          'mixedPort': mixedPort,
        });
        if (raw != null) {
          final status = KaserLanProxyStatus.fromMap(raw);
          _applyStatus(status);
          return status;
        }
      } else {
        final status = await _desktopEngine.start(port: port ?? state.port, mixedPort: mixedPort);
        _applyStatus(status);
        return status;
      }
    } catch (e) {
      _log.warning('LAN proxy start failed: ${e.runtimeType}');
      state = state.copyWith(error: e.runtimeType.toString());
    }
    return state;
  }

  Future<KaserLanProxyStatus> stop() async {
    try {
      if (Platform.isAndroid) {
        final raw = await _method.invokeMapMethod<Object?, Object?>('stop');
        if (raw != null) {
          final status = KaserLanProxyStatus.fromMap(raw);
          _applyStatus(status);
          return status;
        }
      } else {
        final status = await _desktopEngine.stop();
        _applyStatus(status);
        return status;
      }
    } catch (e) {
      _log.warning('LAN proxy stop failed: ${e.runtimeType}');
    }
    return state;
  }

  Future<KaserLanProxyStatus> toggle(bool enabled) => enabled ? start() : stop();

  Future<KaserLanProxyStatus> setPort(int port) async {
    if (!kaserIsValidLanProxyPort(port)) {
      state = state.copyWith(error: 'invalid_port');
      return state;
    }
    final mixedPort = _readMixedPort();
    try {
      if (Platform.isAndroid) {
        final raw = await _method.invokeMapMethod<Object?, Object?>('setPort', {
          'port': port,
          'mixedPort': mixedPort,
        });
        if (raw != null) {
          final status = KaserLanProxyStatus.fromMap(raw);
          _applyStatus(status);
          return status;
        }
      } else {
        final status = await _desktopEngine.setPort(port, mixedPort: mixedPort);
        _applyStatus(status);
        return status;
      }
    } catch (e) {
      _log.warning('LAN proxy setPort failed: ${e.runtimeType}');
      state = state.copyWith(error: e.runtimeType.toString());
    }
    return state;
  }

  Future<void> resetStats() async {
    try {
      if (Platform.isAndroid) {
        final raw = await _method.invokeMapMethod<Object?, Object?>('resetStats');
        if (raw != null) _applyStatus(KaserLanProxyStatus.fromMap(raw));
      } else {
        _applyStatus(await _desktopEngine.resetStats());
      }
    } catch (e) {
      _log.warning('LAN proxy resetStats failed: ${e.runtimeType}');
    }
  }
}
