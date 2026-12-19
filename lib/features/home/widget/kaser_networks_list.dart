import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dartx/dartx.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:gap/gap.dart';
import 'package:hiddify/core/model/constants.dart';
import 'package:hiddify/core/theme/app_theme.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/home/widget/kaser_config_groups.dart';
import 'package:hiddify/features/kaser/kaser_device.dart';
import 'package:hiddify/hiddifycore/hiddify_core_service_provider.dart';
import 'package:hiddify/features/kaser/kaser_strings.dart';
import 'package:hiddify/features/profile/data/profile_data_providers.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/proxy/data/proxy_data_providers.dart';
import 'package:hiddify/features/proxy/overview/proxies_overview_notifier.dart';
import 'package:hiddify/utils/custom_loggers.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Where the pick is kept, also while the service is down: it is applied as soon as the core
/// carries the server, so a manual choice outlives a connection.
const _pickedTagPrefKey = "kaser.home-picked-tag";

/// One server from the profile's saved config.
class KaserNetworkItem {
  const KaserNetworkItem({
    required this.tag,
    required this.display,
    required this.type,
    required this.countries,
    this.host,
    this.port,
    this.password,
    this.uuid,
    this.flow,
    this.tls = false,
    this.reality = false,
    this.sni,
    this.alpn = const [],
    this.transport = 'tcp',
  });

  /// Where the server listens, when the config says (used to test it without connecting).
  final String? host;
  final int? port;

  /// What the probe needs to speak the config's own protocol: the trojan password and the vless uuid,
  /// and the flow, which frames the reply in a way a plain client cannot read.
  final String? password;
  final String? uuid;
  final String? flow;

  /// TLS on the way in, and reality, which answers only a browser's own handshake.
  final bool tls;
  final bool reality;
  final String? sni;
  final List<String> alpn;

  /// The transport under the protocol: tcp, ws, grpc, ...
  final String transport;

  /// The tag exactly as the core knows it. Selection and pings key on this —
  /// never on the display name, which strips the app's §-annotations.
  final String tag;

  /// The name shown: the tag without the `§...` annotations.
  final String display;

  /// The protocol (vless, trojan, ...).
  final String type;

  /// Every flag emoji in the name: a config can carry several countries.
  final List<String> countries;
}

/// A flag emoji is one pair of regional-indicator letters.
final _flagPattern = RegExp(r'[\u{1F1E6}-\u{1F1FF}]{2}', unicode: true);

List<String> _countriesOf(String name) => [for (final m in _flagPattern.allMatches(name)) m[0]!];

/// Parses the profile's raw config into display rows.
///
/// A sing-box JSON config lists its servers in `outbounds`; groups and
/// built-ins are dropped, and so are the `§hide§` markers the app adds to
/// names it does not show elsewhere. A subscription that never became a
/// config is just one link per line: the name is the `#fragment`.
List<KaserNetworkItem> parseKaserNetworkItems(String raw) {
  KaserNetworkItem make(
    String tag,
    String type, {
    String? host,
    int? port,
    String? password,
    String? uuid,
    String? flow,
    bool tls = false,
    bool reality = false,
    String? sni,
    List<String> alpn = const [],
    String transport = 'tcp',
  }) {
    final display = tag.replaceFirst(RegExp(r'§[^]*'), '').trimRight();
    return KaserNetworkItem(
      tag: tag,
      display: display.isEmpty ? tag : display,
      type: type,
      countries: _countriesOf(display),
      host: host,
      port: port,
      password: password,
      uuid: uuid,
      flow: flow,
      tls: tls,
      reality: reality,
      sni: sni,
      alpn: alpn,
      transport: transport,
    );
  }

  final trimmed = raw.trim();
  if (trimmed.startsWith('{')) {
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded case {'outbounds': final List outbounds}) {
        const builtIns = {'selector', 'urltest', 'url-test', 'direct', 'block', 'dns'};
        return [
          for (final o in outbounds)
            if (o case {'tag': final String tag, 'type': final String type})
              if (!builtIns.contains(type) && !tag.contains('§hide§'))
                make(
                  tag,
                  type,
                  host: o['server'] is String ? o['server'] as String : null,
                  port: int.tryParse('${o['server_port'] ?? ''}'),
                  password: o['password'] is String ? o['password'] as String : null,
                  uuid: o['uuid'] is String ? o['uuid'] as String : null,
                  flow: o['flow'] is String ? o['flow'] as String : null,
                  tls: o['tls'] is Map && o['tls']['enabled'] == true,
                  reality: o['tls'] is Map && o['tls']['reality'] is Map && o['tls']['reality']['enabled'] == true,
                  sni: o['tls'] is Map && o['tls']['server_name'] is String ? o['tls']['server_name'] as String : null,
                  alpn: o['tls'] is Map && o['tls']['alpn'] is List
                      ? [for (final a in o['tls']['alpn'] as List) '$a']
                      : const [],
                  transport: o['transport'] is Map && o['transport']['type'] is String
                      ? o['transport']['type'] as String
                      : 'tcp',
                ),
        ];
      }
    } catch (_) {
      // fall through to link parsing
    }
  }
  return [
    for (final line in trimmed.split('\n'))
      if (line.trim() case final l when l.contains('://'))
        if (Uri.tryParse(l) case final uri?)
          make(
            _linkName(l),
            l.split('://').first.toLowerCase(),
            host: _linkHost(l),
            port: _linkPort(l),
            password: _decoded(uri.userInfo),
            uuid: _decoded(uri.userInfo),
            flow: uri.queryParameters['flow'],
            tls: _linkTls(l, uri),
            reality: (uri.queryParameters['security'] ?? '').toLowerCase() == 'reality',
            sni: uri.queryParameters['sni'] ?? uri.queryParameters['host'] ?? (uri.host.isEmpty ? null : uri.host),
            alpn: [
              for (final a in (uri.queryParameters['alpn'] ?? '').split(','))
                if (a.trim().isNotEmpty) a.trim(),
            ],
            transport: (uri.queryParameters['type'] ?? 'tcp').toLowerCase(),
          ),
  ];
}

/// A link's user info as the config means it: trojan's password, vless's uuid.
String? _decoded(String value) {
  if (value.isEmpty) return null;
  try {
    return Uri.decodeComponent(value);
  } catch (_) {
    return value;
  }
}

/// Whether a link's traffic goes in over TLS. Trojan is always TLS unless it says otherwise.
bool _linkTls(String link, Uri uri) {
  final security = (uri.queryParameters['security'] ?? '').toLowerCase();
  if (security == 'none' || security == '') {
    return link.toLowerCase().startsWith('trojan://');
  }
  return security == 'tls' || security == 'reality' || security == 'xtls';
}

String? _linkHost(String link) {
  final host = Uri.tryParse(link.split('#').first)?.host;
  return host == null || host.isEmpty ? null : host;
}

int? _linkPort(String link) {
  final uri = Uri.tryParse(link.split('#').first);
  return uri == null || uri.host.isEmpty || !uri.hasPort ? null : uri.port;
}

/// What the home list shows as a server's ping: the service's own url test while connected, else a
/// real request through the config, else a quick TCP connection to the server, so the list is useful
/// before any connect.
final kaserProbes = ValueNotifier<Map<String, int>>(const {});

/// The tags whose number came from traffic that really went through the config: the service's own
/// test while connected, or the probe's handshake and request. The rest only reached the server.
final kaserThrough = ValueNotifier<Set<String>>(const {});

/// Where the last numbers are kept, so a cold start shows them at first paint instead of an empty
/// column until the first test round finishes.
const _probesKey = "kaser.probe-delays";
bool _probesLoaded = false;

void kaserProbesLoad(SharedPreferences? prefs) {
  if (_probesLoaded || prefs == null) return;
  _probesLoaded = true;
  if (kaserProbes.value.isNotEmpty) return;
  try {
    final raw = prefs.getString(_probesKey);
    if (raw == null) return;
    final decoded = jsonDecode(raw) as Map<String, dynamic>;
    kaserProbes.value = {
      for (final e in decoded.entries)
        if (e.value is int && (e.value as int) > 0) e.key: e.value as int,
    };
  } catch (_) {}
}

Future<void> kaserProbesSave() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_probesKey, jsonEncode(kaserProbes.value));
  } catch (_) {}
}

/// Protocols that do not run over TCP: a TCP connection says nothing about them.
const _udpTypes = {'hysteria', 'hysteria2', 'tuic', 'wireguard'};

/// Where the probe sends its request through a config: the far side answers 204 with no body, which a
/// server falling back to its own web page does not.
const _probeTargets = ['cp.cloudflare.com', 'www.gstatic.com'];
const _probePath = '/generate_204';

/// "HTTP/1." — where an answer starts, also when a protocol puts its own few bytes in front of it.
const _httpPrefix = [0x48, 0x54, 0x54, 0x50, 0x2f, 0x31, 0x2e];

/// What one test of a config found.
class KaserProbeResult {
  const KaserProbeResult(this.delay, {required this.through});

  /// The round trip in ms, or 0 when there was nothing to test.
  final int delay;

  /// The request went through the config and the far side answered.
  final bool through;
}

abstract class KaserProbe {
  static bool _busy = false;
  static DateTime _last = DateTime.fromMillisecondsSinceEpoch(0);

  /// How long one run may take before the rest waits for the next one.
  static const _budget = Duration(seconds: 45);

  /// How many configs are tested at once.
  static const _workers = 6;

  /// Tests the configs, at most once every [minGap]. The core's own url test does it when it can
  /// ([coreTest]): the engine that connects, so every protocol it speaks is proven end to end.
  /// Failing that, a real request through each config this build can speak ([_through]), and a TCP
  /// connection for the rest. A failure never reaches the service.
  static Future<void> run(
    List<KaserNetworkItem> items, {
    Future<void> Function()? liveTest,
    Future<Map<String, int>> Function()? coreTest,
    Set<String> skip = const <String>{},
    bool trustFailures = true,
    Duration minGap = const Duration(seconds: 30),
  }) async {
    if (_busy || DateTime.now().difference(_last) < minGap) return;
    _busy = true;
    _last = DateTime.now();
    try {
      if (liveTest != null) await liveTest();
      final delays = {...kaserProbes.value};
      final through = {...kaserThrough.value};
      // the core's own test, when it answered: its numbers are the connection's own
      if (coreTest != null) {
        final real = await coreTest();
        if (real.isNotEmpty) {
          for (final e in real.entries) {
            if (!ConnectionConst.isValidDelay(e.value)) continue;
            delays[e.key] = e.value;
            through.add(e.key);
          }
          kaserProbes.value = delays;
          kaserThrough.value = through;
          unawaited(kaserProbesSave());
          return;
        }
      }
      final queue = [
        for (final item in items)
          if (!skip.contains(item.tag)) item,
      ];
      final deadline = DateTime.now().add(_budget);
      var next = 0;
      Future<void> worker() async {
        while (next < queue.length) {
          if (DateTime.now().isAfter(deadline)) return;
          final item = queue[next++];
          final result = await _probe(item);
          // connected, a probe can fail because of the tunnel it went through, not the config:
          // it may add a number, never take one away
          if (!trustFailures && !ConnectionConst.isValidDelay(result.delay)) continue;
          if (result.delay > 0) delays[item.tag] = result.delay;
          if (result.through) {
            through.add(item.tag);
          } else {
            through.remove(item.tag);
          }
        }
      }

      await Future.wait([for (var w = 0; w < _workers; w++) worker()]);
      kaserProbes.value = delays;
      kaserThrough.value = through;
      unawaited(kaserProbesSave());
    } catch (_) {
      // a test that fails leaves the last results as they were
    } finally {
      _busy = false;
    }
  }

  /// One config: the server answers, then the handshake and a request through it.
  static Future<KaserProbeResult> _probe(KaserNetworkItem item) async {
    final host = item.host;
    final port = item.port;
    if (host == null || port == null || _udpTypes.contains(item.type)) {
      return const KaserProbeResult(0, through: false);
    }
    final reachable = await _tcp(host, port);
    if (!ConnectionConst.isValidDelay(reachable)) return KaserProbeResult(reachable, through: false);
    final real = await _through(item);
    // nothing this build can speak, or no answer either way: the reachability number stands
    if (real == null) return KaserProbeResult(reachable, through: false);
    return real.through ? real : const KaserProbeResult(ConnectionConst.maxDelay, through: false);
  }

  static Future<int> _tcp(String host, int port) async {
    try {
      final addresses = await InternetAddress.lookup(host).timeout(const Duration(seconds: 4));
      if (addresses.isEmpty) return ConnectionConst.maxDelay;
      final watch = Stopwatch()..start();
      final socket = await Socket.connect(addresses.first, port, timeout: const Duration(seconds: 4));
      watch.stop();
      socket.destroy();
      return watch.elapsedMilliseconds.clamp(1, ConnectionConst.maxDelay - 1).toInt();
    } catch (_) {
      return ConnectionConst.maxDelay;
    }
  }

  /// The proxy handshake and one request through the config, for what this can speak: trojan and
  /// vless over TCP with plain TLS. Null when the config needs something else, or when the answer
  /// could not be trusted either way.
  static Future<KaserProbeResult?> _through(KaserNetworkItem item) async {
    final secret = switch (item.type) {
      'trojan' => item.password,
      'vless' => item.uuid,
      _ => null,
    };
    final host = item.host;
    final port = item.port;
    if (secret == null || secret.isEmpty || host == null || port == null) return null;
    // reality answers only a browser's own handshake, and vision frames the reply: a plain client
    // gets neither right, and a wrong answer is worse than none
    if (!item.tls || item.reality || item.transport != 'tcp') return null;
    if (item.flow != null && item.flow!.isNotEmpty) return null;
    final uuid = item.type == 'vless' ? _uuidBytes(secret) : null;
    if (item.type == 'vless' && uuid == null) return null;

    for (final target in _probeTargets) {
      Socket? socket;
      SecureSocket? tls;
      try {
        socket = await Socket.connect(host, port, timeout: const Duration(seconds: 5));
        tls = await SecureSocket.secure(
          socket,
          host: item.sni ?? host,
          onBadCertificate: (_) => true,
          supportedProtocols: item.alpn.isEmpty ? null : item.alpn,
        ).timeout(const Duration(seconds: 8));
        final watch = Stopwatch()..start();
        tls.add(item.type == 'trojan' ? _trojanHead(secret, target) : _vlessHead(uuid!, target));
        tls.add(utf8.encode('GET $_probePath HTTP/1.1\r\nHost: $target\r\nConnection: close\r\n\r\n'));
        await tls.flush();
        final status = await _awaitStatus(tls);
        watch.stop();
        if (status == 204) {
          return KaserProbeResult(
            watch.elapsedMilliseconds.clamp(1, ConnectionConst.maxDelay - 1).toInt(),
            through: true,
          );
        }
      } catch (_) {
        // a server that will not take the handshake answers below, if at all
      } finally {
        try {
          tls?.destroy();
        } catch (_) {}
        try {
          socket?.destroy();
        } catch (_) {}
      }
    }
    return const KaserProbeResult(0, through: false);
  }

  /// A trojan request for [target]: the password's hash, then CONNECT to port 80.
  static List<int> _trojanHead(String password, String target) {
    final hash = sha224.convert(utf8.encode(password)).toString();
    return [
      ...utf8.encode('$hash\r\n'),
      0x01, // connect
      0x03, // a domain name
      target.length,
      ...utf8.encode(target),
      0x00, 0x50, // port 80
      0x0d, 0x0a,
    ];
  }

  /// A vless request for [target]: the uuid, then CONNECT to port 80.
  static List<int> _vlessHead(List<int> uuid, String target) => [
    0x00, // version
    ...uuid,
    0x00, // no addons
    0x01, // connect
    0x00, 0x50, // port 80
    0x02, // a domain name
    target.length,
    ...utf8.encode(target),
  ];

  static List<int>? _uuidBytes(String uuid) {
    final hex = uuid.replaceAll('-', '');
    if (hex.length != 32) return null;
    final out = <int>[];
    for (var i = 0; i < 32; i += 2) {
      final byte = int.tryParse(hex.substring(i, i + 2), radix: 16);
      if (byte == null) return null;
      out.add(byte);
    }
    return out;
  }

  /// The status of the first answer, or null when nothing came back in time.
  static Future<int?> _awaitStatus(Socket socket) {
    final buffer = BytesBuilder();
    final done = Completer<int?>();
    late final StreamSubscription<Uint8List> sub;
    final timer = Timer(const Duration(seconds: 6), () {
      if (!done.isCompleted) done.complete(null);
    });
    void finish(int? status) {
      if (done.isCompleted) return;
      done.complete(status);
    }

    sub = socket.listen(
      (chunk) {
        buffer.add(chunk);
        final bytes = buffer.toBytes();
        final at = _indexOf(bytes, _httpPrefix);
        if (at != null) {
          final end = bytes.length < at + 16 ? bytes.length : at + 16;
          final head = String.fromCharCodes(bytes.sublist(at, end));
          final match = RegExp(r'^HTTP/1\.[01] (\d{3})').firstMatch(head);
          finish(match == null ? null : int.tryParse(match.group(1)!));
        } else if (bytes.length > 4096) {
          finish(null);
        }
      },
      onError: (_) => finish(null),
      onDone: () => finish(null),
      cancelOnError: true,
    );
    return done.future.whenComplete(() async {
      timer.cancel();
      await sub.cancel();
    });
  }

  static int? _indexOf(List<int> bytes, List<int> pattern) {
    outer:
    for (var i = 0; i + pattern.length <= bytes.length; i++) {
      for (var j = 0; j < pattern.length; j++) {
        if (bytes[i + j] != pattern[j]) continue outer;
      }
      return i;
    }
    return null;
  }
}

/// The live service's ping where it measured one, else the last probe's number.
Map<String, int> kaserDelays(Map<String, int> probes, dynamic liveGroup) {
  final out = {...probes};
  if (liveGroup != null) {
    for (final item in liveGroup.items as List) {
      final int delay = item.urlTestDelay as int;
      if (delay > 0) out[item.tag as String] = delay;
    }
  }
  return out;
}

/// The tags whose number came from real traffic: the probe's, and the service's own while connected.
Set<String> kaserThroughTags(dynamic liveGroup) {
  final out = {...kaserThrough.value};
  if (liveGroup != null) {
    for (final item in liveGroup.items as List) {
      final int delay = item.urlTestDelay as int;
      if (ConnectionConst.isValidDelay(delay)) out.add(item.tag as String);
    }
  }
  return out;
}

int _rank(int? delay, bool through) {
  if (delay == null || delay == 0) return 2; // not tested yet
  if (!ConnectionConst.isValidDelay(delay)) return 3; // did not answer
  return through ? 0 : 1; // through the config, or only reachable
}

/// Answering configs first, the ones proven through the config ahead of the ones only reachable, the
/// lowest ping first, then the untested, then the ones that did not answer.
List<KaserNetworkItem> kaserSortedByDelay(
  List<KaserNetworkItem> items,
  Map<String, int> delayOf, {
  Set<String> through = const {},
}) {
  final index = {for (var i = 0; i < items.length; i++) items[i].tag: i};
  return [...items]..sort((a, b) {
    final ra = _rank(delayOf[a.tag], through.contains(a.tag));
    final rb = _rank(delayOf[b.tag], through.contains(b.tag));
    if (ra != rb) return ra.compareTo(rb);
    if (ra <= 1) {
      final byDelay = delayOf[a.tag]!.compareTo(delayOf[b.tag]!);
      if (byDelay != 0) return byDelay;
    }
    return index[a.tag]!.compareTo(index[b.tag]!);
  });
}

/// The fastest config the probe got through, else the fastest that answered at all.
KaserNetworkItem? kaserFastest(
  List<KaserNetworkItem> items,
  Map<String, int> delayOf, {
  Set<String> through = const {},
}) {
  final sorted = kaserSortedByDelay(items, delayOf, through: through);
  return sorted.isNotEmpty && ConnectionConst.isValidDelay(delayOf[sorted.first.tag] ?? 0) ? sorted.first : null;
}

/// A config the core can run for its own url test with no connection: the profile's own outbounds,
/// a direct way out, and no inbound at all, so nothing is tunnelled and no port is taken. Null when
/// the profile is a list of links, which only this app can read.
String? kaserTestConfig(String raw) {
  final trimmed = raw.trim();
  if (!trimmed.startsWith('{')) return null;
  try {
    final decoded = jsonDecode(trimmed);
    if (decoded is! Map) return null;
    final outbounds = <Map>[
      for (final o in (decoded['outbounds'] as List? ?? const []))
        if (o is Map && o['tag'] is String && o['type'] is String) o,
    ];
    if (outbounds.isEmpty) return null;
    if (!outbounds.any((o) => o['tag'] == 'direct')) outbounds.add({'type': 'direct', 'tag': 'direct'});
    return jsonEncode({
      'log': {'disabled': true},
      'inbounds': const <Object>[],
      'outbounds': outbounds,
      'route': {'final': 'direct'},
    });
  } catch (_) {
    return null;
  }
}

String _linkName(String link) {
  final hash = link.lastIndexOf('#');
  if (hash == -1 || hash == link.length - 1) return link;
  try {
    return Uri.decodeComponent(link.substring(hash + 1)).trim();
  } catch (_) {
    return link.substring(hash + 1).trim();
  }
}

/// Kaser: the compact network selector on the home screen, under the connect
/// button. The card shows the selected network; tapping it opens a sheet with
/// search, a Recommended tab (best pings), and a tab per country, since a
/// config's name can carry several flags.
///
/// Rows come from the active profile's saved config, so the selector is there
/// before connecting. While the service runs, the live group overlays the
/// selection and the measured pings; a tap switches through it. A tap made
/// while offline is remembered and applied when the service comes up.
class KaserNetworksList extends HookConsumerWidget with InfraLogger {
  const KaserNetworksList({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final strings = KaserStrings.of(context);
    final profileId = ref.watch(activeProfileProvider.select((p) => p.value?.id));
    // A subscription refresh rewrites the config under the same id: re-read it when it lands.
    final profileStamp = ref.watch(activeProfileProvider.select((p) => p.value?.lastUpdate.millisecondsSinceEpoch));
    final liveGroup = ref.watch(proxiesOverviewNotifierProvider).value;

    final prefs = ref.watch(sharedPreferencesProvider).value;
    final picked = useState<String?>(null);
    final prefLoaded = useState(false);
    // a tap made while the service was down, still waiting for the core to take it
    final pendingPick = useState(false);
    if (!prefLoaded.value && prefs != null) {
      prefLoaded.value = true;
      picked.value = prefs.getString(_pickedTagPrefKey);
    }

    final configAsync = useFuture(
      useMemoized(() async {
        final id = profileId;
        if (id == null) return const (raw: '', items: <KaserNetworkItem>[]);
        final repo = await ref.read(profileRepositoryProvider.future);
        final result = await repo.getRawConfig(id).run();
        return result.fold((failure) {
          loggy.warning("could not read profile config for home list", failure);
          return const (raw: '', items: <KaserNetworkItem>[]);
        }, (raw) => (raw: raw, items: parseKaserNetworkItems(raw)));
      }, [profileId, profileStamp]),
    );

    final items = configAsync.data?.items ?? const <KaserNetworkItem>[];
    final testConfig = kaserTestConfig(configAsync.data?.raw ?? '');
    final probes = useValueListenable(kaserProbes);
    final serviceRunning = ref.watch(serviceRunningProvider);

    // The list he sees is the worker's config list, so the panel's group map is asked for with it:
    // every reload of the list also brings the groups, and the tabs are drawn with the servers.
    useEffect(() {
      unawaited(kaserCheckVersion(ref));
      return null;
    }, [profileId, profileStamp]);

    Future<void> testNow({bool force = false}) => KaserProbe.run(
      items,
      minGap: force ? const Duration(seconds: 30) : const Duration(minutes: 2),
      // connected, the core's own test is the number that counts: it dials each config the way the
      // connection does. The probe only fills in what the core left unmeasured, and its failures (a
      // tunnel in the way) never mark a config dead.
      liveTest: serviceRunning
          ? () async {
              final group = ref.read(proxiesOverviewNotifierProvider).value;
              if (group != null) await ref.read(proxyRepositoryProvider).urlTest(group.tag).run();
            }
          : null,
      skip: serviceRunning
          ? {if (ref.read(proxiesOverviewNotifierProvider).value?.selected case final tag?) tag}
          : const <String>{},
      trustFailures: !serviceRunning,
      // offline, the core itself tests every config: the same engine that connects, so reality,
      // vision, ws and grpc are tested too. It answers nothing when it cannot, and the probe stands
      // in.
      coreTest: !serviceRunning && testConfig != null
          ? () => ref.read(hiddifyCoreServiceProvider).urlTestWithoutService(testConfig, [
              for (final item in items) item.tag,
            ])
          : null,
    );

    // The list tests itself: when it shows, when the app comes back, then every three minutes while
    // the app is open, so a number is never old. Not in the background, so it costs no battery then.
    useEffect(() {
      if (items.isEmpty) return null;
      testNow(force: true);
      final timer = Timer.periodic(const Duration(minutes: 3), (_) {
        if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) testNow();
      });
      final listener = AppLifecycleListener(onResume: testNow);
      return () {
        timer.cancel();
        listener.dispose();
      };
    }, [items.length, profileId, serviceRunning]);

    // His pick wins. Once the live group carries the servers, select the one he chose, also when he
    // chose it while the service was down. Once per connection: after that, a switch made anywhere
    // else (the proxy list, "fastest") is his newest pick and is never undone here. The pick is
    // dropped when the config no longer holds that server, as a refresh can rewrite it.
    // Runs after the frame because changeProxy writes provider state.
    final appliedFor = useState<String?>(null);
    // A group arriving is not the same as a connection that can take a switch: after a restart the
    // group comes back while the core is still settling, and a select sent then lands on a dying
    // transport. Wait for a settled connection and a core that has answered once.
    final connection = ref.watch(connectionNotifierProvider).valueOrNull;
    final settled = connection != null && connection.isRunning && !connection.isSwitching;
    final coreReady = ref.watch(hiddifyCoreServiceProvider).coreReady;
    useEffect(() {
      final group = liveGroup;
      final wanted = picked.value;
      if (!settled || !coreReady) return null;
      if (group == null) {
        // a new connection starts over
        appliedFor.value = null;
        return null;
      }
      if (appliedFor.value == group.tag && !pendingPick.value) return null;
      final member = wanted != null && group.items.any((e) => e.tag == wanted);
      if (wanted != null && !member) {
        picked.value = null;
        pendingPick.value = false;
        appliedFor.value = group.tag;
        final store = prefs;
        if (store != null) unawaited(store.remove(_pickedTagPrefKey));
        return null;
      }
      appliedFor.value = group.tag;
      pendingPick.value = false;
      if (!member || group.selected == wanted) return null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        ref.read(proxiesOverviewNotifierProvider.notifier).changeProxy(group.tag, wanted);
      });
      return null;
    }, [liveGroup?.tag, liveGroup?.selected, liveGroup?.items.length, picked.value, pendingPick.value, settled, coreReady]);

    if (profileId == null || (configAsync.hasData && items.isEmpty)) {
      return const SliverToBoxAdapter(child: SizedBox.shrink());
    }

    final selectedTag = liveGroup?.selected ?? picked.value;
    final delayOf = kaserDelays(probes, liveGroup);
    final throughOf = kaserThroughTags(liveGroup);
    final selected = items.where((i) => i.tag == selectedTag).firstOrNull;

    Future<void> select(KaserNetworkItem item) async {
      picked.value = item.tag;
      await prefs?.setString(_pickedTagPrefKey, item.tag);
      final group = liveGroup;
      final inGroup = group != null && group.items.any((e) => e.tag == item.tag);
      // The card answers this tap itself. Leaving the pick pending made the next update of the
      // group ask the core for the same switch again, on top of the one still in flight. A pick
      // made with no connection is the one that waits for the next one.
      pendingPick.value = !inGroup;
      appliedFor.value = group?.tag;
      if (inGroup) {
        await ref.read(proxiesOverviewNotifierProvider.notifier).changeProxy(group.tag, item.tag);
      }
    }

    return SliverToBoxAdapter(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Card(
          margin: EdgeInsets.zero,
          clipBehavior: Clip.antiAlias,
          // Kaser: the selector floats over the starfield like the traffic card above it.
          color: KaserPalette.glass,
          child: InkWell(
            onTap: () => showModalBottomSheet<void>(
              context: context,
              isScrollControlled: true,
              showDragHandle: true,
              builder: (_) => KaserNetworkSheet(
                items: items,
                selectedTag: selectedTag,
                onOpen: () => testNow(force: true),
                onSelect: (item) async {
                  await select(item);
                  if (context.mounted) Navigator.of(context).pop();
                },
              ),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              child: Row(
                children: [
                  Icon(Icons.public_rounded, size: 20, color: theme.colorScheme.primary),
                  const Gap(10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          selected == null ? strings.chooseNetwork : selected.display,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                        ),
                        const Gap(2),
                        Text(
                          selected == null
                              ? strings.networkCount(items.length)
                              : _subtitle(
                                  selected,
                                  delayOf[selected.tag],
                                  strings: strings,
                                  through: throughOf.contains(selected.tag),
                                ),
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: selected != null && ConnectionConst.isValidDelay(delayOf[selected.tag] ?? 0)
                                ? Colors.lightGreen
                                : theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Icon(Icons.unfold_more_rounded, size: 18, color: theme.colorScheme.onSurfaceVariant),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// `🇺🇸 vless · 84ms` — flags, protocol, and the ping once measured. A number that only reached the
  /// server is marked with `~`, so it never reads as one that went through the config.
  static String _subtitle(KaserNetworkItem item, int? delay, {required KaserStrings strings, bool through = false}) {
    final flags = item.countries.isEmpty ? '' : '${item.countries.join(' ')} ';
    if (delay != null && delay > 0) {
      if (!ConnectionConst.isValidDelay(delay)) return '$flags${item.type} · ${strings.notResponding}';
      final mark = through ? '' : '~';
      return '$flags${item.type} · $mark$delay ms';
    }
    return '$flags${item.type}';
  }
}

/// The sheet behind the selector card: search, a Recommended tab (best
/// measured pings, or the first entries before any test), an All tab, and one
/// tab per country found in the names. Rows show flags, name, protocol and
/// ping; the selected row is highlighted.
class KaserNetworkSheet extends HookConsumerWidget {
  const KaserNetworkSheet({
    super.key,
    required this.items,
    required this.selectedTag,
    required this.onSelect,
    this.onOpen,
  });

  final List<KaserNetworkItem> items;
  final String? selectedTag;
  final VoidCallback? onOpen;
  final ValueChanged<KaserNetworkItem> onSelect;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final query = useState('');
    final strings = KaserStrings.of(context);
    final tab = useState(strings.allServers);
    final prefs = ref.watch(sharedPreferencesProvider).value;
    final groups = useValueListenable(kaserGroups);
    final panelGroups = useValueListenable(kaserPanelGroups);
    useEffect(() {
      Future.microtask(() => kaserGroupsLoad(prefs));
      return null;
    }, [prefs != null]);
    final probes = useValueListenable(kaserProbes);
    useValueListenable(kaserThrough);
    final liveGroup = ref.watch(proxiesOverviewNotifierProvider).value;
    final delayOf = kaserDelays(probes, liveGroup);
    final throughOf = kaserThroughTags(liveGroup);
    final fastest = kaserFastest(items, delayOf, through: throughOf);
    useEffect(() {
      onOpen?.call();
      // Opening the sheet is the refresh he taps: the config list and the panel's groups come back
      // in the same action, so the tabs are there when it finishes.
      unawaited(kaserRefreshList(ref));
      return null;
    }, const []);

    final countries = <String>{for (final item in items) ...item.countries}.toList();
    final tabs = [
      strings.allServers,
      for (final g in kaserGroupNames(groups, panelGroups)) '$kaserGroupPrefix$g',
      ...countries,
    ];

    final filtered = [
      for (final item in kaserSortedByDelay(items, delayOf, through: throughOf))
        if (query.value.isEmpty || item.display.toLowerCase().contains(query.value.toLowerCase()))
          if (tab.value == strings.allServers ||
              kaserTabHasTag(groups, tab.value, item.tag, display: item.display) ||
              (tab.value != strings.allServers &&
                  !tab.value.startsWith(kaserGroupPrefix) &&
                  item.countries.contains(tab.value)))
            item,
    ];

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.7,
      maxChildSize: 0.95,
      builder: (context, scrollController) => Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: TextField(
              autofocus: false,
              onChanged: (value) => query.value = value,
              style: theme.textTheme.labelMedium,
              cursorHeight: 14,
              decoration: InputDecoration(
                isDense: true,
                filled: true,
                fillColor: theme.colorScheme.surfaceContainerHighest,
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide.none),
                hintText: strings.searchServers,
                hintStyle: theme.textTheme.labelMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                contentPadding: const EdgeInsets.only(right: 10, top: 9, bottom: 9),
                prefixIcon: Icon(Icons.search_rounded, size: 15, color: theme.colorScheme.onSurfaceVariant),
                prefixIconConstraints: const BoxConstraints(minWidth: 30),
              ),
            ),
          ),
          SizedBox(
            height: 40,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              children: [
                for (final t in tabs)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 3),
                    child: ChoiceChip(
                      label: Text(t),
                      selected: tab.value == t,
                      onSelected: (_) => tab.value = t,
                      visualDensity: VisualDensity.compact,
                    ),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
            child: Text(
              'الرقم من غير ~ اتقاس بطلب حقيقي جوه الاتصال. اللي جنبه ~ معناه السيرفر رد بس.',
              style: theme.textTheme.labelSmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
          ),
          const Divider(height: 8),
          Expanded(
            child: ListView.separated(
              controller: scrollController,
              padding: const EdgeInsets.symmetric(vertical: 4),
              itemCount: filtered.length,
              separatorBuilder: (_, _) => const Divider(height: 1, indent: 44),
              itemBuilder: (context, index) {
                final item = filtered[index];
                final selected = item.tag == selectedTag;
                final delay = delayOf[item.tag];
                return InkWell(
                  onTap: () => onSelect(item),
                  onLongPress: () => kaserGroupsDialog(context, prefs, item.tag, item.display),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                    child: Row(
                      children: [
                        Icon(
                          selected ? Icons.radio_button_checked : Icons.radio_button_off,
                          size: 18,
                          color: selected ? theme.colorScheme.primary : theme.colorScheme.onSurfaceVariant,
                        ),
                        const Gap(10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                item.display,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                                ),
                              ),
                              const Gap(2),
                              Text(
                                KaserNetworksList._subtitle(
                                  item,
                                  delay,
                                  strings: strings,
                                  through: throughOf.contains(item.tag),
                                ),
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: delay != null && ConnectionConst.isValidDelay(delay)
                                      ? Colors.lightGreen
                                      : theme.colorScheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (item.tag == fastest?.tag)
                          Text(
                            '⚡ الأسرع',
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: theme.colorScheme.primary,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        InkWell(
                          onTap: () => kaserGroupsDialog(context, prefs, item.tag, item.display),
                          child: Padding(
                            padding: const EdgeInsets.all(6),
                            child: Icon(Icons.folder_open_rounded, size: 18, color: theme.colorScheme.onSurfaceVariant),
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dartx/dartx.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:gap/gap.dart';
import 'package:hiddify/core/model/constants.dart';
import 'package:hiddify/core/theme/app_theme.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/home/widget/kaser_config_groups.dart';
import 'package:hiddify/features/kaser/kaser_device.dart';
import 'package:hiddify/features/kaser/kaser_strings.dart';
import 'package:hiddify/features/profile/data/profile_data_providers.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/hiddifycore/hiddify_core_service_provider.dart';
import 'package:hiddify/features/proxy/data/proxy_data_providers.dart';
import 'package:hiddify/features/proxy/overview/proxies_overview_notifier.dart';
import 'package:hiddify/utils/custom_loggers.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Where the pick is kept, also while the service is down: it is applied as soon as the core
/// carries the server, so a manual choice outlives a connection.
const _pickedTagPrefKey = "kaser.home-picked-tag";

/// One server from the profile's saved config.
class KaserNetworkItem {
  const KaserNetworkItem({
    required this.tag,
    required this.display,
    required this.type,
    required this.countries,
    this.host,
    this.port,
    this.password,
    this.uuid,
    this.flow,
    this.tls = false,
    this.reality = false,
    this.sni,
    this.alpn = const [],
    this.transport = 'tcp',
  });

  /// Where the server listens, when the config says (used to test it without connecting).
  final String? host;
  final int? port;

  /// What the probe needs to speak the config's own protocol: the trojan password and the vless uuid,
  /// and the flow, which frames the reply in a way a plain client cannot read.
  final String? password;
  final String? uuid;
  final String? flow;

  /// TLS on the way in, and reality, which answers only a browser's own handshake.
  final bool tls;
  final bool reality;
  final String? sni;
  final List<String> alpn;

  /// The transport under the protocol: tcp, ws, grpc, ...
  final String transport;

  /// The tag exactly as the core knows it. Selection and pings key on this —
  /// never on the display name, which strips the app's §-annotations.
  final String tag;

  /// The name shown: the tag without the `§...` annotations.
  final String display;

  /// The protocol (vless, trojan, ...).
  final String type;

  /// Every flag emoji in the name: a config can carry several countries.
  final List<String> countries;
}

/// A flag emoji is one pair of regional-indicator letters.
final _flagPattern = RegExp(r'[\u{1F1E6}-\u{1F1FF}]{2}', unicode: true);

List<String> _countriesOf(String name) => [for (final m in _flagPattern.allMatches(name)) m[0]!];

/// Parses the profile's raw config into display rows.
///
/// A sing-box JSON config lists its servers in `outbounds`; groups and
/// built-ins are dropped, and so are the `§hide§` markers the app adds to
/// names it does not show elsewhere. A subscription that never became a
/// config is just one link per line: the name is the `#fragment`.
List<KaserNetworkItem> parseKaserNetworkItems(String raw) {
  KaserNetworkItem make(
    String tag,
    String type, {
    String? host,
    int? port,
    String? password,
    String? uuid,
    String? flow,
    bool tls = false,
    bool reality = false,
    String? sni,
    List<String> alpn = const [],
    String transport = 'tcp',
  }) {
    final display = tag.replaceFirst(RegExp(r'§[^]*'), '').trimRight();
    return KaserNetworkItem(
      tag: tag,
      display: display.isEmpty ? tag : display,
      type: type,
      countries: _countriesOf(display),
      host: host,
      port: port,
      password: password,
      uuid: uuid,
      flow: flow,
      tls: tls,
      reality: reality,
      sni: sni,
      alpn: alpn,
      transport: transport,
    );
  }

  final trimmed = raw.trim();
  if (trimmed.startsWith('{')) {
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded case {'outbounds': final List outbounds}) {
        const builtIns = {'selector', 'urltest', 'url-test', 'direct', 'block', 'dns'};
        return [
          for (final o in outbounds)
            if (o case {'tag': final String tag, 'type': final String type})
              if (!builtIns.contains(type) && !tag.contains('§hide§'))
                make(
                  tag,
                  type,
                  host: o['server'] is String ? o['server'] as String : null,
                  port: int.tryParse('${o['server_port'] ?? ''}'),
                  password: o['password'] is String ? o['password'] as String : null,
                  uuid: o['uuid'] is String ? o['uuid'] as String : null,
                  flow: o['flow'] is String ? o['flow'] as String : null,
                  tls: o['tls'] is Map && o['tls']['enabled'] == true,
                  reality: o['tls'] is Map && o['tls']['reality'] is Map && o['tls']['reality']['enabled'] == true,
                  sni: o['tls'] is Map && o['tls']['server_name'] is String ? o['tls']['server_name'] as String : null,
                  alpn: o['tls'] is Map && o['tls']['alpn'] is List
                      ? [for (final a in o['tls']['alpn'] as List) '$a']
                      : const [],
                  transport: o['transport'] is Map && o['transport']['type'] is String
                      ? o['transport']['type'] as String
                      : 'tcp',
                ),
        ];
      }
    } catch (_) {
      // fall through to link parsing
    }
  }
  return [
    for (final line in trimmed.split('\n'))
      if (line.trim() case final l when l.contains('://'))
        if (Uri.tryParse(l) case final uri?)
          make(
            _linkName(l),
            l.split('://').first.toLowerCase(),
            host: _linkHost(l),
            port: _linkPort(l),
            password: _decoded(uri.userInfo),
            uuid: _decoded(uri.userInfo),
            flow: uri.queryParameters['flow'],
            tls: _linkTls(l, uri),
            reality: (uri.queryParameters['security'] ?? '').toLowerCase() == 'reality',
            sni: uri.queryParameters['sni'] ?? uri.queryParameters['host'] ?? (uri.host.isEmpty ? null : uri.host),
            alpn: [
              for (final a in (uri.queryParameters['alpn'] ?? '').split(','))
                if (a.trim().isNotEmpty) a.trim(),
            ],
            transport: (uri.queryParameters['type'] ?? 'tcp').toLowerCase(),
          ),
  ];
}

/// A link's user info as the config means it: trojan's password, vless's uuid.
String? _decoded(String value) {
  if (value.isEmpty) return null;
  try {
    return Uri.decodeComponent(value);
  } catch (_) {
    return value;
  }
}

/// Whether a link's traffic goes in over TLS. Trojan is always TLS unless it says otherwise.
bool _linkTls(String link, Uri uri) {
  final security = (uri.queryParameters['security'] ?? '').toLowerCase();
  if (security == 'none' || security == '') {
    return link.toLowerCase().startsWith('trojan://');
  }
  return security == 'tls' || security == 'reality' || security == 'xtls';
}

String? _linkHost(String link) {
  final host = Uri.tryParse(link.split('#').first)?.host;
  return host == null || host.isEmpty ? null : host;
}

int? _linkPort(String link) {
  final uri = Uri.tryParse(link.split('#').first);
  return uri == null || uri.host.isEmpty || !uri.hasPort ? null : uri.port;
}

/// What the home list shows as a server's ping: the service's own url test while connected, else a
/// real request through the config, else a quick TCP connection to the server, so the list is useful
/// before any connect.
final kaserProbes = ValueNotifier<Map<String, int>>(const {});

/// The tags whose number came from traffic that really went through the config: the service's own
/// test while connected, or the probe's handshake and request. The rest only reached the server.
final kaserThrough = ValueNotifier<Set<String>>(const {});

/// Where the last numbers are kept, so a cold start shows them at first paint instead of an empty
/// column until the first test round finishes.
const _probesKey = "kaser.probe-delays";
bool _probesLoaded = false;

void kaserProbesLoad(SharedPreferences? prefs) {
  if (_probesLoaded || prefs == null) return;
  _probesLoaded = true;
  if (kaserProbes.value.isNotEmpty) return;
  try {
    final raw = prefs.getString(_probesKey);
    if (raw == null) return;
    final decoded = jsonDecode(raw) as Map<String, dynamic>;
    kaserProbes.value = {
      for (final e in decoded.entries)
        if (e.value is int && (e.value as int) > 0) e.key: e.value as int,
    };
  } catch (_) {}
}

Future<void> kaserProbesSave() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_probesKey, jsonEncode(kaserProbes.value));
  } catch (_) {}
}

/// Protocols that do not run over TCP: a TCP connection says nothing about them.
const _udpTypes = {'hysteria', 'hysteria2', 'tuic', 'wireguard'};

/// Where the probe sends its request through a config: the far side answers 204 with no body, which a
/// server falling back to its own web page does not.
const _probeTargets = ['cp.cloudflare.com', 'www.gstatic.com'];
const _probePath = '/generate_204';

/// "HTTP/1." — where an answer starts, also when a protocol puts its own few bytes in front of it.
const _httpPrefix = [0x48, 0x54, 0x54, 0x50, 0x2f, 0x31, 0x2e];

/// What one test of a config found.
class KaserProbeResult {
  const KaserProbeResult(this.delay, {required this.through});

  /// The round trip in ms, or 0 when there was nothing to test.
  final int delay;

  /// The request went through the config and the far side answered.
  final bool through;
}

abstract class KaserProbe {
  static bool _busy = false;
  static DateTime _last = DateTime.fromMillisecondsSinceEpoch(0);

  /// How long one run may take before the rest waits for the next one.
  static const _budget = Duration(seconds: 45);

  /// How many configs are tested at once.
  static const _workers = 6;

  /// Tests the configs, at most once every [minGap]. The core's own url test does it when it can
  /// ([coreTest]): the engine that connects, so every protocol it speaks is proven end to end.
  /// Failing that, a real request through each config this build can speak ([_through]), and a TCP
  /// connection for the rest. A failure never reaches the service.
  static Future<void> run(
    List<KaserNetworkItem> items, {
    Future<void> Function()? liveTest,
    Future<Map<String, int>> Function()? coreTest,
    Set<String> skip = const <String>{},
    bool trustFailures = true,
    Duration minGap = const Duration(seconds: 30),
  }) async {
    if (_busy || DateTime.now().difference(_last) < minGap) return;
    _busy = true;
    _last = DateTime.now();
    try {
      if (liveTest != null) await liveTest();
      final delays = {...kaserProbes.value};
      final through = {...kaserThrough.value};
      // the core's own test, when it answered: its numbers are the connection's own
      if (coreTest != null) {
        final real = await coreTest();
        if (real.isNotEmpty) {
          for (final e in real.entries) {
            if (!ConnectionConst.isValidDelay(e.value)) continue;
            delays[e.key] = e.value;
            through.add(e.key);
          }
          kaserProbes.value = delays;
          kaserThrough.value = through;
          unawaited(kaserProbesSave());
          return;
        }
      }
      final queue = [
        for (final item in items)
          if (!skip.contains(item.tag)) item,
      ];
      final deadline = DateTime.now().add(_budget);
      var next = 0;
      Future<void> worker() async {
        while (next < queue.length) {
          if (DateTime.now().isAfter(deadline)) return;
          final item = queue[next++];
          final result = await _probe(item);
          // connected, a probe can fail because of the tunnel it went through, not the config:
          // it may add a number, never take one away
          if (!trustFailures && !ConnectionConst.isValidDelay(result.delay)) continue;
          if (result.delay > 0) delays[item.tag] = result.delay;
          if (result.through) {
            through.add(item.tag);
          } else {
            through.remove(item.tag);
          }
        }
      }

      await Future.wait([for (var w = 0; w < _workers; w++) worker()]);
      kaserProbes.value = delays;
      kaserThrough.value = through;
      unawaited(kaserProbesSave());
    } catch (_) {
      // a test that fails leaves the last results as they were
    } finally {
      _busy = false;
    }
  }

  /// One config: the server answers, then the handshake and a request through it.
  static Future<KaserProbeResult> _probe(KaserNetworkItem item) async {
    final host = item.host;
    final port = item.port;
    if (host == null || port == null || _udpTypes.contains(item.type)) {
      return const KaserProbeResult(0, through: false);
    }
    final reachable = await _tcp(host, port);
    if (!ConnectionConst.isValidDelay(reachable)) return KaserProbeResult(reachable, through: false);
    final real = await _through(item);
    // nothing this build can speak, or no answer either way: the reachability number stands
    if (real == null) return KaserProbeResult(reachable, through: false);
    return real.through ? real : const KaserProbeResult(ConnectionConst.maxDelay, through: false);
  }

  static Future<int> _tcp(String host, int port) async {
    try {
      final addresses = await InternetAddress.lookup(host).timeout(const Duration(seconds: 4));
      if (addresses.isEmpty) return ConnectionConst.maxDelay;
      final watch = Stopwatch()..start();
      final socket = await Socket.connect(addresses.first, port, timeout: const Duration(seconds: 4));
      watch.stop();
      socket.destroy();
      return watch.elapsedMilliseconds.clamp(1, ConnectionConst.maxDelay - 1).toInt();
    } catch (_) {
      return ConnectionConst.maxDelay;
    }
  }

  /// The proxy handshake and one request through the config, for what this can speak: trojan and
  /// vless over TCP with plain TLS. Null when the config needs something else, or when the answer
  /// could not be trusted either way.
  static Future<KaserProbeResult?> _through(KaserNetworkItem item) async {
    final secret = switch (item.type) {
      'trojan' => item.password,
      'vless' => item.uuid,
      _ => null,
    };
    final host = item.host;
    final port = item.port;
    if (secret == null || secret.isEmpty || host == null || port == null) return null;
    // reality answers only a browser's own handshake, and vision frames the reply: a plain client
    // gets neither right, and a wrong answer is worse than none
    if (!item.tls || item.reality || item.transport != 'tcp') return null;
    if (item.flow != null && item.flow!.isNotEmpty) return null;
    final uuid = item.type == 'vless' ? _uuidBytes(secret) : null;
    if (item.type == 'vless' && uuid == null) return null;

    for (final target in _probeTargets) {
      Socket? socket;
      SecureSocket? tls;
      try {
        socket = await Socket.connect(host, port, timeout: const Duration(seconds: 5));
        tls = await SecureSocket.secure(
          socket,
          host: item.sni ?? host,
          onBadCertificate: (_) => true,
          supportedProtocols: item.alpn.isEmpty ? null : item.alpn,
        ).timeout(const Duration(seconds: 8));
        final watch = Stopwatch()..start();
        tls.add(item.type == 'trojan' ? _trojanHead(secret, target) : _vlessHead(uuid!, target));
        tls.add(utf8.encode('GET $_probePath HTTP/1.1\r\nHost: $target\r\nConnection: close\r\n\r\n'));
        await tls.flush();
        final status = await _awaitStatus(tls);
        watch.stop();
        if (status == 204) {
          return KaserProbeResult(
            watch.elapsedMilliseconds.clamp(1, ConnectionConst.maxDelay - 1).toInt(),
            through: true,
          );
        }
      } catch (_) {
        // a server that will not take the handshake answers below, if at all
      } finally {
        try {
          tls?.destroy();
        } catch (_) {}
        try {
          socket?.destroy();
        } catch (_) {}
      }
    }
    return const KaserProbeResult(0, through: false);
  }

  /// A trojan request for [target]: the password's hash, then CONNECT to port 80.
  static List<int> _trojanHead(String password, String target) {
    final hash = sha224.convert(utf8.encode(password)).toString();
    return [
      ...utf8.encode('$hash\r\n'),
      0x01, // connect
      0x03, // a domain name
      target.length,
      ...utf8.encode(target),
      0x00, 0x50, // port 80
      0x0d, 0x0a,
    ];
  }

  /// A vless request for [target]: the uuid, then CONNECT to port 80.
  static List<int> _vlessHead(List<int> uuid, String target) => [
    0x00, // version
    ...uuid,
    0x00, // no addons
    0x01, // connect
    0x00, 0x50, // port 80
    0x02, // a domain name
    target.length,
    ...utf8.encode(target),
  ];

  static List<int>? _uuidBytes(String uuid) {
    final hex = uuid.replaceAll('-', '');
    if (hex.length != 32) return null;
    final out = <int>[];
    for (var i = 0; i < 32; i += 2) {
      final byte = int.tryParse(hex.substring(i, i + 2), radix: 16);
      if (byte == null) return null;
      out.add(byte);
    }
    return out;
  }

  /// The status of the first answer, or null when nothing came back in time.
  static Future<int?> _awaitStatus(Socket socket) {
    final buffer = BytesBuilder();
    final done = Completer<int?>();
    late final StreamSubscription<Uint8List> sub;
    final timer = Timer(const Duration(seconds: 6), () {
      if (!done.isCompleted) done.complete(null);
    });
    void finish(int? status) {
      if (done.isCompleted) return;
      done.complete(status);
    }

    sub = socket.listen(
      (chunk) {
        buffer.add(chunk);
        final bytes = buffer.toBytes();
        final at = _indexOf(bytes, _httpPrefix);
        if (at != null) {
          final end = bytes.length < at + 16 ? bytes.length : at + 16;
          final head = String.fromCharCodes(bytes.sublist(at, end));
          final match = RegExp(r'^HTTP/1\.[01] (\d{3})').firstMatch(head);
          finish(match == null ? null : int.tryParse(match.group(1)!));
        } else if (bytes.length > 4096) {
          finish(null);
        }
      },
      onError: (_) => finish(null),
      onDone: () => finish(null),
      cancelOnError: true,
    );
    return done.future.whenComplete(() async {
      timer.cancel();
      await sub.cancel();
    });
  }

  static int? _indexOf(List<int> bytes, List<int> pattern) {
    outer:
    for (var i = 0; i + pattern.length <= bytes.length; i++) {
      for (var j = 0; j < pattern.length; j++) {
        if (bytes[i + j] != pattern[j]) continue outer;
      }
      return i;
    }
    return null;
  }
}

/// The live service's ping where it measured one, else the last probe's number.
Map<String, int> kaserDelays(Map<String, int> probes, dynamic liveGroup) {
  final out = {...probes};
  if (liveGroup != null) {
    for (final item in liveGroup.items as List) {
      final int delay = item.urlTestDelay as int;
      if (delay > 0) out[item.tag as String] = delay;
    }
  }
  return out;
}

/// The tags whose number came from real traffic: the probe's, and the service's own while connected.
Set<String> kaserThroughTags(dynamic liveGroup) {
  final out = {...kaserThrough.value};
  if (liveGroup != null) {
    for (final item in liveGroup.items as List) {
      final int delay = item.urlTestDelay as int;
      if (ConnectionConst.isValidDelay(delay)) out.add(item.tag as String);
    }
  }
  return out;
}

int _rank(int? delay, bool through) {
  if (delay == null || delay == 0) return 2; // not tested yet
  if (!ConnectionConst.isValidDelay(delay)) return 3; // did not answer
  return through ? 0 : 1; // through the config, or only reachable
}

/// Answering configs first, the ones proven through the config ahead of the ones only reachable, the
/// lowest ping first, then the untested, then the ones that did not answer.
List<KaserNetworkItem> kaserSortedByDelay(
  List<KaserNetworkItem> items,
  Map<String, int> delayOf, {
  Set<String> through = const {},
}) {
  final index = {for (var i = 0; i < items.length; i++) items[i].tag: i};
  return [...items]..sort((a, b) {
    final ra = _rank(delayOf[a.tag], through.contains(a.tag));
    final rb = _rank(delayOf[b.tag], through.contains(b.tag));
    if (ra != rb) return ra.compareTo(rb);
    if (ra <= 1) {
      final byDelay = delayOf[a.tag]!.compareTo(delayOf[b.tag]!);
      if (byDelay != 0) return byDelay;
    }
    return index[a.tag]!.compareTo(index[b.tag]!);
  });
}

/// The fastest config the probe got through, else the fastest that answered at all.
KaserNetworkItem? kaserFastest(
  List<KaserNetworkItem> items,
  Map<String, int> delayOf, {
  Set<String> through = const {},
}) {
  final sorted = kaserSortedByDelay(items, delayOf, through: through);
  return sorted.isNotEmpty && ConnectionConst.isValidDelay(delayOf[sorted.first.tag] ?? 0) ? sorted.first : null;
}

/// A config the core can run for its own url test with no connection: the profile's own outbounds,
/// a direct way out, and no inbound at all, so nothing is tunnelled and no port is taken. Null when
/// the profile is a list of links, which only this app can read.
String? kaserTestConfig(String raw) {
  final trimmed = raw.trim();
  if (!trimmed.startsWith('{')) return null;
  try {
    final decoded = jsonDecode(trimmed);
    if (decoded is! Map) return null;
    final outbounds = <Map>[
      for (final o in (decoded['outbounds'] as List? ?? const []))
        if (o is Map && o['tag'] is String && o['type'] is String) o,
    ];
    if (outbounds.isEmpty) return null;
    if (!outbounds.any((o) => o['tag'] == 'direct')) outbounds.add({'type': 'direct', 'tag': 'direct'});
    return jsonEncode({
      'log': {'disabled': true},
      'inbounds': const <Object>[],
      'outbounds': outbounds,
      'route': {'final': 'direct'},
    });
  } catch (_) {
    return null;
  }
}

String _linkName(String link) {
  final hash = link.lastIndexOf('#');
  if (hash == -1 || hash == link.length - 1) return link;
  try {
    return Uri.decodeComponent(link.substring(hash + 1)).trim();
  } catch (_) {
    return link.substring(hash + 1).trim();
  }
}

/// Kaser: the compact network selector on the home screen, under the connect
/// button. The card shows the selected network; tapping it opens a sheet with
/// search, a Recommended tab (best pings), and a tab per country, since a
/// config's name can carry several flags.
///
/// Rows come from the active profile's saved config, so the selector is there
/// before connecting. While the service runs, the live group overlays the
/// selection and the measured pings; a tap switches through it. A tap made
/// while offline is remembered and applied when the service comes up.
class KaserNetworksList extends HookConsumerWidget with InfraLogger {
  const KaserNetworksList({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final strings = KaserStrings.of(context);
    final profileId = ref.watch(activeProfileProvider.select((p) => p.value?.id));
    // A subscription refresh rewrites the config under the same id: re-read it when it lands.
    final profileStamp = ref.watch(activeProfileProvider.select((p) => p.value?.lastUpdate.millisecondsSinceEpoch));
    final liveGroup = ref.watch(proxiesOverviewNotifierProvider).value;

    final prefs = ref.watch(sharedPreferencesProvider).value;
    final picked = useState<String?>(null);
    final prefLoaded = useState(false);
    // a tap made while the service was down, still waiting for the core to take it
    final pendingPick = useState(false);
    if (!prefLoaded.value && prefs != null) {
      prefLoaded.value = true;
      picked.value = prefs.getString(_pickedTagPrefKey);
    }

    final configAsync = useFuture(
      useMemoized(() async {
        final id = profileId;
        if (id == null) return const (raw: '', items: <KaserNetworkItem>[]);
        final repo = await ref.read(profileRepositoryProvider.future);
        final result = await repo.getRawConfig(id).run();
        return result.fold((failure) {
          loggy.warning("could not read profile config for home list", failure);
          return const (raw: '', items: <KaserNetworkItem>[]);
        }, (raw) => (raw: raw, items: parseKaserNetworkItems(raw)));
      }, [profileId, profileStamp]),
    );

    final items = configAsync.data?.items ?? const <KaserNetworkItem>[];
    final testConfig = kaserTestConfig(configAsync.data?.raw ?? '');
    final probes = useValueListenable(kaserProbes);
    final serviceRunning = ref.watch(serviceRunningProvider);

    // The list he sees is the worker's config list, so the panel's group map is asked for with it:
    // every reload of the list also brings the groups, and the tabs are drawn with the servers.
    useEffect(() {
      unawaited(kaserCheckVersion(ref));
      return null;
    }, [profileId, profileStamp]);

    Future<void> testNow({bool force = false}) => KaserProbe.run(
      items,
      minGap: force ? const Duration(seconds: 30) : const Duration(minutes: 2),
      // connected, the core's own test is the number that counts: it dials each config the way the
      // connection does. The probe only fills in what the core left unmeasured, and its failures (a
      // tunnel in the way) never mark a config dead.
      liveTest: serviceRunning
          ? () async {
              final group = ref.read(proxiesOverviewNotifierProvider).value;
              if (group != null) await ref.read(proxyRepositoryProvider).urlTest(group.tag).run();
            }
          : null,
      skip: serviceRunning
          ? {if (ref.read(proxiesOverviewNotifierProvider).value?.selected case final tag?) tag}
          : const <String>{},
      trustFailures: !serviceRunning,
      // offline, the core itself tests every config: the same engine that connects, so reality,
      // vision, ws and grpc are tested too. It answers nothing when it cannot, and the probe stands
      // in.
      coreTest: !serviceRunning && testConfig != null
          ? () => ref.read(hiddifyCoreServiceProvider).urlTestWithoutService(testConfig, [
              for (final item in items) item.tag,
            ])
          : null,
    );

    // The list tests itself: when it shows, when the app comes back, then every three minutes while
    // the app is open, so a number is never old. Not in the background, so it costs no battery then.
    useEffect(() {
      if (items.isEmpty) return null;
      testNow(force: true);
      final timer = Timer.periodic(const Duration(minutes: 3), (_) {
        if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) testNow();
      });
      final listener = AppLifecycleListener(onResume: testNow);
      return () {
        timer.cancel();
        listener.dispose();
      };
    }, [items.length, profileId, serviceRunning]);

    // His pick wins. Once the live group carries the servers, select the one he chose, also when he
    // chose it while the service was down. Once per connection: after that, a switch made anywhere
    // else (the proxy list, "fastest") is his newest pick and is never undone here. The pick is
    // dropped when the config no longer holds that server, as a refresh can rewrite it.
    // Runs after the frame because changeProxy writes provider state.
    final appliedFor = useState<String?>(null);
    useEffect(() {
      final group = liveGroup;
      final wanted = picked.value;
      if (group == null) {
        // a new connection starts over
        appliedFor.value = null;
        return null;
      }
      if (appliedFor.value == group.tag && !pendingPick.value) return null;
      final member = wanted != null && group.items.any((e) => e.tag == wanted);
      if (wanted != null && !member) {
        picked.value = null;
        pendingPick.value = false;
        appliedFor.value = group.tag;
        final store = prefs;
        if (store != null) unawaited(store.remove(_pickedTagPrefKey));
        return null;
      }
      appliedFor.value = group.tag;
      pendingPick.value = false;
      if (!member || group.selected == wanted) return null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        ref.read(proxiesOverviewNotifierProvider.notifier).changeProxy(group.tag, wanted);
      });
      return null;
    }, [liveGroup?.tag, liveGroup?.selected, liveGroup?.items.length, picked.value, pendingPick.value]);

    if (profileId == null || (configAsync.hasData && items.isEmpty)) {
      return const SliverToBoxAdapter(child: SizedBox.shrink());
    }

    final selectedTag = liveGroup?.selected ?? picked.value;
    final delayOf = kaserDelays(probes, liveGroup);
    final throughOf = kaserThroughTags(liveGroup);
    final selected = items.where((i) => i.tag == selectedTag).firstOrNull;

    Future<void> select(KaserNetworkItem item) async {
      picked.value = item.tag;
      await prefs?.setString(_pickedTagPrefKey, item.tag);
      final group = liveGroup;
      final inGroup = group != null && group.items.any((e) => e.tag == item.tag);
      // The card answers this tap itself. Leaving the pick pending made the next update of the
      // group ask the core for the same switch again, on top of the one still in flight. A pick
      // made with no connection is the one that waits for the next one.
      pendingPick.value = !inGroup;
      appliedFor.value = group?.tag;
      if (inGroup) {
        await ref.read(proxiesOverviewNotifierProvider.notifier).changeProxy(group.tag, item.tag);
      }
    }

    return SliverToBoxAdapter(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Card(
          margin: EdgeInsets.zero,
          clipBehavior: Clip.antiAlias,
          // Kaser: the selector floats over the starfield like the traffic card above it.
          color: KaserPalette.glass,
          child: InkWell(
            onTap: () => showModalBottomSheet<void>(
              context: context,
              isScrollControlled: true,
              showDragHandle: true,
              builder: (_) => KaserNetworkSheet(
                items: items,
                selectedTag: selectedTag,
                onOpen: () => testNow(force: true),
                onSelect: (item) async {
                  await select(item);
                  if (context.mounted) Navigator.of(context).pop();
                },
              ),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              child: Row(
                children: [
                  Icon(Icons.public_rounded, size: 20, color: theme.colorScheme.primary),
                  const Gap(10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          selected == null ? strings.chooseNetwork : selected.display,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                        ),
                        const Gap(2),
                        Text(
                          selected == null
                              ? strings.networkCount(items.length)
                              : _subtitle(
                                  selected,
                                  delayOf[selected.tag],
                                  strings: strings,
                                  through: throughOf.contains(selected.tag),
                                ),
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: selected != null && ConnectionConst.isValidDelay(delayOf[selected.tag] ?? 0)
                                ? Colors.lightGreen
                                : theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Icon(Icons.unfold_more_rounded, size: 18, color: theme.colorScheme.onSurfaceVariant),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// `🇺🇸 vless · 84ms` — flags, protocol, and the ping once measured. A number that only reached the
  /// server is marked with `~`, so it never reads as one that went through the config.
  static String _subtitle(KaserNetworkItem item, int? delay, {required KaserStrings strings, bool through = false}) {
    final flags = item.countries.isEmpty ? '' : '${item.countries.join(' ')} ';
    if (delay != null && delay > 0) {
      if (!ConnectionConst.isValidDelay(delay)) return '$flags${item.type} · ${strings.notResponding}';
      final mark = through ? '' : '~';
      return '$flags${item.type} · $mark$delay ms';
    }
    return '$flags${item.type}';
  }
}

/// The sheet behind the selector card: search, a Recommended tab (best
/// measured pings, or the first entries before any test), an All tab, and one
/// tab per country found in the names. Rows show flags, name, protocol and
/// ping; the selected row is highlighted.
class KaserNetworkSheet extends HookConsumerWidget {
  const KaserNetworkSheet({
    super.key,
    required this.items,
    required this.selectedTag,
    required this.onSelect,
    this.onOpen,
  });

  final List<KaserNetworkItem> items;
  final String? selectedTag;
  final VoidCallback? onOpen;
  final ValueChanged<KaserNetworkItem> onSelect;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final query = useState('');
    final strings = KaserStrings.of(context);
    final tab = useState(strings.allServers);
    final prefs = ref.watch(sharedPreferencesProvider).value;
    final groups = useValueListenable(kaserGroups);
    final panelGroups = useValueListenable(kaserPanelGroups);
    useEffect(() {
      Future.microtask(() => kaserGroupsLoad(prefs));
      return null;
    }, [prefs != null]);
    final probes = useValueListenable(kaserProbes);
    useValueListenable(kaserThrough);
    final liveGroup = ref.watch(proxiesOverviewNotifierProvider).value;
    final delayOf = kaserDelays(probes, liveGroup);
    final throughOf = kaserThroughTags(liveGroup);
    final fastest = kaserFastest(items, delayOf, through: throughOf);
    useEffect(() {
      onOpen?.call();
      // Opening the sheet is the refresh he taps: the config list and the panel's groups come back
      // in the same action, so the tabs are there when it finishes.
      unawaited(kaserRefreshList(ref));
      return null;
    }, const []);

    final countries = <String>{for (final item in items) ...item.countries}.toList();
    final tabs = [
      strings.allServers,
      for (final g in kaserGroupNames(groups, panelGroups)) '$kaserGroupPrefix$g',
      ...countries,
    ];

    final filtered = [
      for (final item in kaserSortedByDelay(items, delayOf, through: throughOf))
        if (query.value.isEmpty || item.display.toLowerCase().contains(query.value.toLowerCase()))
          if (tab.value == strings.allServers ||
              kaserTabHasTag(groups, tab.value, item.tag, display: item.display) ||
              (tab.value != strings.allServers &&
                  !tab.value.startsWith(kaserGroupPrefix) &&
                  item.countries.contains(tab.value)))
            item,
    ];

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.7,
      maxChildSize: 0.95,
      builder: (context, scrollController) => Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: TextField(
              autofocus: false,
              onChanged: (value) => query.value = value,
              style: theme.textTheme.labelMedium,
              cursorHeight: 14,
              decoration: InputDecoration(
                isDense: true,
                filled: true,
                fillColor: theme.colorScheme.surfaceContainerHighest,
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide.none),
                hintText: strings.searchServers,
                hintStyle: theme.textTheme.labelMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                contentPadding: const EdgeInsets.only(right: 10, top: 9, bottom: 9),
                prefixIcon: Icon(Icons.search_rounded, size: 15, color: theme.colorScheme.onSurfaceVariant),
                prefixIconConstraints: const BoxConstraints(minWidth: 30),
              ),
            ),
          ),
          SizedBox(
            height: 40,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              children: [
                for (final t in tabs)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 3),
                    child: ChoiceChip(
                      label: Text(t),
                      selected: tab.value == t,
                      onSelected: (_) => tab.value = t,
                      visualDensity: VisualDensity.compact,
                    ),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
            child: Text(
              'الرقم من غير ~ اتقاس بطلب حقيقي جوه الاتصال. اللي جنبه ~ معناه السيرفر رد بس.',
              style: theme.textTheme.labelSmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
          ),
          const Divider(height: 8),
          Expanded(
            child: ListView.separated(
              controller: scrollController,
              padding: const EdgeInsets.symmetric(vertical: 4),
              itemCount: filtered.length,
              separatorBuilder: (_, _) => const Divider(height: 1, indent: 44),
              itemBuilder: (context, index) {
                final item = filtered[index];
                final selected = item.tag == selectedTag;
                final delay = delayOf[item.tag];
                return InkWell(
                  onTap: () => onSelect(item),
                  onLongPress: () => kaserGroupsDialog(context, prefs, item.tag, item.display),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                    child: Row(
                      children: [
                        Icon(
                          selected ? Icons.radio_button_checked : Icons.radio_button_off,
                          size: 18,
                          color: selected ? theme.colorScheme.primary : theme.colorScheme.onSurfaceVariant,
                        ),
                        const Gap(10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                item.display,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                                ),
                              ),
                              const Gap(2),
                              Text(
                                KaserNetworksList._subtitle(
                                  item,
                                  delay,
                                  strings: strings,
                                  through: throughOf.contains(item.tag),
                                ),
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: delay != null && ConnectionConst.isValidDelay(delay)
                                      ? Colors.lightGreen
                                      : theme.colorScheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (item.tag == fastest?.tag)
                          Text(
                            '⚡ الأسرع',
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: theme.colorScheme.primary,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        InkWell(
                          onTap: () => kaserGroupsDialog(context, prefs, item.tag, item.display),
                          child: Padding(
                            padding: const EdgeInsets.all(6),
                            child: Icon(Icons.folder_open_rounded, size: 18, color: theme.colorScheme.onSurfaceVariant),
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
