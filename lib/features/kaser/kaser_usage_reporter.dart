import 'dart:async';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/kaser/kaser_device.dart';
import 'package:hiddify/features/proxy/overview/proxies_overview_notifier.dart';
import 'package:hiddify/features/stats/notifier/stats_notifier.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hiddify/utils/custom_loggers.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// Kaser: usage reporting to the panel.
///
/// The admin panel shows how many devices are active and how much they move, and it can
/// only know what the app tells it. This sends that: one report when a connection starts,
/// one every [kKaserUsageInterval] while the service runs, and one final report when it
/// stops.
///
/// Nothing here can slow or break a connection. Every send is fire-and-forget behind a
/// timeout, every failure is swallowed, and a 403 (the admin revoked this device) stops
/// reporting for the rest of the run without telling the user anything.
const kKaserUsageInterval = Duration(minutes: 15);

/// A report that has not finished in this long is abandoned: the next one carries the totals.
const _kRequestTimeout = Duration(seconds: 10);

final _loggy = infraLogger('UsageReporter');

/// One connection's numbers, from the same totals the traffic row shows.
class _Session {
  _Session({required this.id, required this.config, required this.upBase, required this.downBase});

  /// New on every connect and on every config change, so the worker can tell two stretches
  /// of one connection apart and never counts the same bytes twice.
  final String id;

  /// The config's name as the app shows it. Empty until the live group says which one runs.
  String config;

  /// The core's counters when this session started; a negative value means "not seen yet",
  /// and the first stats event of the session fills it in. Reports are relative to these, so
  /// a switch mid-connection starts the new session at zero instead of repeating what the
  /// previous one already reported.
  int upBase;
  int downBase;
}

class KaserUsageReporter {
  KaserUsageReporter(this._ref);

  final Ref _ref;

  final _dio = Dio(
    BaseOptions(
      connectTimeout: _kRequestTimeout,
      receiveTimeout: _kRequestTimeout,
      sendTimeout: _kRequestTimeout,
    ),
  );

  ProviderSubscription<bool>? _running;
  ProviderSubscription<AsyncValue<SystemInfo>>? _stats;
  ProviderSubscription<AsyncValue<OutboundGroup?>>? _group;
  Timer? _timer;

  /// Sends go one at a time and in order: the worker reads a report as the session's new total.
  Future<void> _queue = Future.value();

  _Session? _session;
  int _up = 0;
  int _down = 0;
  String? _config;
  bool _revoked = false;
  bool _started = false;

  void start() {
    if (_started) return;
    _started = true;
    _running = _ref.listen<bool>(
      serviceRunningProvider,
      (_, running) => _onRunning(running),
      fireImmediately: true,
    );
  }

  void dispose() {
    _running?.close();
    _running = null;
    _timer?.cancel();
    _timer = null;
    _stats?.close();
    _stats = null;
    _group?.close();
    _group = null;
    _session = null;
  }

  void _onRunning(bool running) {
    if (_revoked) return;
    if (!running) {
      _endSession();
      return;
    }
    // A new connection: the core's counters start over, so this session's baseline is the
    // first stats event it sees.
    _session = _Session(id: _newId(), config: _config ?? '', upBase: -1, downBase: -1);
    _stats ??= _ref.listen<AsyncValue<SystemInfo>>(
      statsNotifierProvider,
      (_, next) {
        final stats = next.asData?.value;
        if (stats == null) return;
        final up = stats.uplinkTotal.toInt();
        final down = stats.downlinkTotal.toInt();
        // the provider drops to zeros when the service stops; that is not traffic going back
        if (up == 0 && down == 0 && (_up > 0 || _down > 0)) return;
        _up = up;
        _down = down;
        final session = _session;
        if (session != null && session.upBase < 0) {
          session.upBase = up;
          session.downBase = down;
        }
      },
      fireImmediately: true,
    );
    _group ??= _ref.listen<AsyncValue<OutboundGroup?>>(
      proxiesOverviewNotifierProvider,
      (_, next) {
        final tag = next.value?.selected;
        if (tag == null || tag.isEmpty) return;
        _onConfig(_configOf(tag));
      },
      fireImmediately: true,
    );
    _timer ??= Timer.periodic(kKaserUsageInterval, (_) => _report());
    // at connect, before any bytes move: it is what makes the device show as active
    _report();
  }

  void _endSession() {
    final session = _session;
    _session = null;
    _timer?.cancel();
    _timer = null;
    _stats?.close();
    _stats = null;
    _group?.close();
    _group = null;
    // the last numbers this session saw, so a stop loses at most the moment it happened
    if (session != null) _send(session, last: true);
  }

  void _onConfig(String config) {
    final session = _session;
    if (session == null) {
      // offline: remember which config the next connection will use
      _config = config;
      return;
    }
    if (session.config == config) {
      _config = config;
      return;
    }
    if (session.config.isEmpty) {
      // the live group arrived just after the connect report: same session, better label
      session.config = config;
      _config = config;
      _report();
      return;
    }
    // a real switch mid-connection: close this stretch, then open a new one, so the bytes
    // counted before the switch are never counted again under the new config
    _send(session, last: true);
    _config = config;
    _session = _Session(id: _newId(), config: config, upBase: _up, downBase: _down);
    _report();
  }

  void _report() {
    final session = _session;
    if (session == null || _revoked) return;
    _send(session, last: false);
  }

  void _send(_Session session, {required bool last}) {
    final up = session.upBase < 0 ? 0 : _up - session.upBase;
    final down = session.downBase < 0 ? 0 : _down - session.downBase;
    final body = <String, Object?>{
      'sessionId': session.id,
      'config': session.config,
      'upTotal': up < 0 ? 0 : up,
      'downTotal': down < 0 ? 0 : down,
      if (last) 'final': true,
    };
    _queue = _queue.then((_) => _post(body)).catchError((_) {});
  }

  Future<void> _post(Map<String, Object?> body) async {
    if (_revoked) return;
    try {
      final identity = await _ref.read(kaserIdentityProvider.future);
      await _dio.post<Map<String, dynamic>>(
        '$kKaserWorkerBase/usage',
        data: {'id': identity.id, 'token': identity.token, ...body},
      );
    } on DioException catch (error) {
      if (error.response?.statusCode == 403) {
        // the admin revoked this device: reporting stops, and the user is told nothing
        _stop();
      } else {
        _loggy.debug('usage report failed: ${error.type.name} ${error.response?.statusCode ?? ''}');
      }
    } catch (error) {
      _loggy.debug('usage report failed: $error');
    }
  }

  void _stop() {
    _revoked = true;
    _timer?.cancel();
    _timer = null;
    _stats?.close();
    _stats = null;
    _group?.close();
    _group = null;
    _session = null;
  }

  /// The name the app shows for a config: the core's tag without the `§...` annotations.
  static String _configOf(String tag) {
    final name = tag.replaceFirst(RegExp('§[^]*'), '').trimRight();
    return name.isEmpty ? tag : name;
  }

  static final _rng = Random.secure();

  static String _newId() =>
      List.generate(16, (_) => _rng.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
}

/// Lives as long as the app, started once from [App] so moving between pages never
/// interrupts a session. Nothing is sent until the service runs.
final kaserUsageReporterProvider = Provider<KaserUsageReporter>((ref) {
  final reporter = KaserUsageReporter(ref);
  ref.onDispose(reporter.dispose);
  reporter.start();
  return reporter;
});
