import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:gap/gap.dart';
import 'package:grpc/grpc.dart' show GrpcError;
import 'package:hiddify/core/notification/in_app_notification_controller.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/home/widget/kaser_config_groups.dart';
import 'package:hiddify/features/kaser/kaser_notice.dart';
import 'package:hiddify/features/kaser/kaser_strings.dart';
import 'package:hiddify/features/profile/data/profile_data_providers.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/settings/data/config_option_repository.dart';
import 'package:hiddify/utils/custom_loggers.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:share_plus/share_plus.dart';

/// Kaser VPN device enrollment.
///
/// The worker URL is public and built in — no per-person links. On first launch the app
/// generates a random device ID (96 bits) and a secret device token (192 bits), stores both
/// on-device only, and registers them with the worker. The worker serves configs only to
/// admin-approved devices presenting their own token.
const String kKaserWorkerBase = 'https://kaser-vpn.www-zozoatya.workers.dev';
const String kKaserWorkerHost = 'kaser-vpn.www-zozoatya.workers.dev';

const _kIdKey = 'kaser_device_id';
const _kTokenKey = 'kaser_device_token';
const _kVersionKey = 'kaser_cfg_version';
const _kApprovedKey = 'kaser_device_approved';
const _kRegisteredKey = 'kaser_device_registered';
const _kSystemChannel = MethodChannel('kaser.vpn/system');

final _log = infraLogger('KaserSync');

bool _networkListenerInstalled = false;

enum KaserRefreshOutcome {
  success,
  timeoutOrNetwork,
  forbidden403,
  coreOrSaveError,
}

/// Shared in-flight lock so concurrent calls (startup, connectivity restore, UI tap)
/// never insert duplicate Kaser VPN managed profiles.
Future<void>? _bootstrapInFlight;
Future<KaserRefreshOutcome>? _refreshInFlight;

/// True while a bootstrap or manual server refresh is running.
final ValueNotifier<bool> kaserSyncing = ValueNotifier<bool>(false);

/// Returns true if [profile] is the built-in Kaser VPN remote subscription.
bool kaserIsManagedProfile(ProfileEntity? profile) =>
    profile is RemoteProfileEntity && profile.url.contains(kKaserWorkerHost);

/// How often the app asks the worker whether the configs changed while it runs.
const kKaserVersionPoll = Duration(minutes: 20);

/// Automatic retry delays when device registration fails.
const kKaserRegisterBackoffs = [
  Duration(seconds: 5),
  Duration(seconds: 15),
  Duration(seconds: 45),
  Duration(seconds: 120),
];

enum KaserRegStatus { idle, registering, pending, approved, error }

enum KaserRegErrorKind { tlsClock, offline, timeout, rateLimit, server, http, unknown }

class KaserRegState {
  const KaserRegState({required this.status, this.errorKind, this.statusCode});

  final KaserRegStatus status;
  final KaserRegErrorKind? errorKind;
  final int? statusCode;

  const KaserRegState.idle() : this(status: KaserRegStatus.idle);
  const KaserRegState.registering() : this(status: KaserRegStatus.registering);
  const KaserRegState.pending() : this(status: KaserRegStatus.pending);
  const KaserRegState.approved() : this(status: KaserRegStatus.approved);
  const KaserRegState.error(KaserRegErrorKind kind, {int? statusCode})
      : this(status: KaserRegStatus.error, errorKind: kind, statusCode: statusCode);
}

String kaserRegStatusText(KaserStrings strings, KaserRegState state, {bool? approved}) {
  if (approved == true || state.status == KaserRegStatus.approved) return strings.regApproved;
  return switch (state.status) {
    KaserRegStatus.registering => strings.regRegistering,
    KaserRegStatus.pending => strings.regPending,
    KaserRegStatus.approved => strings.regApproved,
    KaserRegStatus.error => switch (state.errorKind ?? KaserRegErrorKind.unknown) {
      KaserRegErrorKind.tlsClock => strings.regErrTlsClock,
      KaserRegErrorKind.offline => strings.regErrOffline,
      KaserRegErrorKind.timeout => strings.regErrTimeout,
      KaserRegErrorKind.rateLimit => strings.regErrRateLimit,
      KaserRegErrorKind.server => strings.regErrServer(state.statusCode ?? 500),
      KaserRegErrorKind.http => strings.regErrStatus(state.statusCode ?? 0),
      KaserRegErrorKind.unknown => strings.regErrOffline,
    },
    KaserRegStatus.idle => strings.regPending,
  };
}

/// Shared singleton Dio for direct requests (keep-alive enabled, tight timeouts).
final Dio _kaserDirectDio = () {
  final dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 6),
      sendTimeout: const Duration(seconds: 6),
      receiveTimeout: const Duration(seconds: 8),
      persistentConnection: true,
    ),
  );
  dio.httpClientAdapter = IOHttpClientAdapter(
    createHttpClient: () {
      final client = HttpClient();
      client.idleTimeout = const Duration(seconds: 30);
      client.findProxy = (_) => 'DIRECT';
      return client;
    },
  );
  return dio;
}();

Dio _createProxyDio(WidgetRef ref) {
  final port = ref.read(ConfigOptions.mixedPort);
  final useAuth = ref.read(ConfigOptions.localProxyAuth);
  final secret = useAuth ? ref.read(ConfigOptions.lanSharingPassword) : '';
  final proxyTarget = secret.isEmpty ? '127.0.0.1:$port' : 'hiddify:$secret@127.0.0.1:$port';
  final dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 8),
      sendTimeout: const Duration(seconds: 8),
      receiveTimeout: const Duration(seconds: 10),
    ),
  );
  dio.httpClientAdapter = IOHttpClientAdapter(
    createHttpClient: () {
      final client = HttpClient();
      client.findProxy = (_) => 'PROXY $proxyTarget';
      return client;
    },
  );
  return dio;
}

bool _isVpnConnected(WidgetRef ref) {
  try {
    return ref.read(serviceRunningProvider);
  } catch (_) {
    return false;
  }
}

bool _shouldRetryViaProxy(DioException error) {
  if (error.response?.statusCode == 403) return false;
  if (error.response != null) return false;
  return switch (error.type) {
    DioExceptionType.connectionTimeout ||
    DioExceptionType.sendTimeout ||
    DioExceptionType.receiveTimeout ||
    DioExceptionType.connectionError ||
    DioExceptionType.badCertificate ||
    DioExceptionType.unknown => true,
    _ => false,
  };
}

String _sanitizeErrorLabel(Object error) {
  if (error is DioException) {
    final code = error.response?.statusCode;
    return code != null ? 'DioException(${error.type.name}, HTTP $code)' : 'DioException(${error.type.name})';
  }
  if (error is GrpcError) {
    return 'GrpcError(${error.codeName})';
  }
  return error.runtimeType.toString();
}

void _logSyncFailure(String stage, Object error) {
  _log.warning('$stage failed (<REDACTED>): ${_sanitizeErrorLabel(error)}');
}

KaserRefreshOutcome _classifyRefreshError(Object error) {
  if (error is DioException) {
    if (error.response?.statusCode == 403) return KaserRefreshOutcome.forbidden403;
    return KaserRefreshOutcome.timeoutOrNetwork;
  }
  if (error is SocketException || error is HandshakeException || error is TimeoutException) {
    return KaserRefreshOutcome.timeoutOrNetwork;
  }
  return KaserRefreshOutcome.coreOrSaveError;
}

/// Fetches [path] directly first; if direct fails with a network/timeout/TLS error while
/// the VPN is connected, retries once through sing-box's local mixed proxy.
Future<Response<T>> _kaserGet<T>(
  WidgetRef ref,
  String path, {
  Map<String, dynamic>? queryParameters,
}) async {
  try {
    return await _kaserDirectDio.get<T>('$kKaserWorkerBase$path', queryParameters: queryParameters);
  } on DioException catch (directErr) {
    if (!_shouldRetryViaProxy(directErr) || !_isVpnConnected(ref)) rethrow;
    _log.debug('direct $path failed (${_sanitizeErrorLabel(directErr)}); retrying via local proxy');
    final proxyDio = _createProxyDio(ref);
    try {
      return await proxyDio.get<T>('$kKaserWorkerBase$path', queryParameters: queryParameters);
    } finally {
      proxyDio.close(force: false);
    }
  }
}

/// POSTs to [path] directly first; falls back to local mixed proxy while VPN is connected.
Future<Response<T>> _kaserPost<T>(
  WidgetRef ref,
  String path, {
  Object? data,
}) async {
  try {
    return await _kaserDirectDio.post<T>('$kKaserWorkerBase$path', data: data);
  } on DioException catch (directErr) {
    if (!_shouldRetryViaProxy(directErr) || !_isVpnConnected(ref)) rethrow;
    _log.debug('direct POST $path failed (${_sanitizeErrorLabel(directErr)}); retrying via local proxy');
    final proxyDio = _createProxyDio(ref);
    try {
      return await proxyDio.post<T>('$kKaserWorkerBase$path', data: data);
    } finally {
      proxyDio.close(force: false);
    }
  }
}

String _randomHex(int bytes) {
  final rng = Random.secure();
  return List.generate(bytes, (_) => rng.nextInt(256)).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}

typedef KaserIdentity = ({String id, String token});

/// Loads the stored identity or creates one on first launch. Never leaves the device
/// except in the enrollment call and the subscription URL's query, both over HTTPS.
/// A plain keep-alive provider: no code generation needed.
final kaserIdentityProvider = FutureProvider<KaserIdentity>((ref) async {
  final prefs = await SharedPreferences.getInstance();
  var id = prefs.getString(_kIdKey);
  var token = prefs.getString(_kTokenKey);
  if (id == null || token == null || id.length != 24 || token.length != 48) {
    id = _randomHex(12); // 24 hex chars
    token = _randomHex(24); // 48 hex chars
    await prefs.setString(_kIdKey, id);
    await prefs.setString(_kTokenKey, token);
  }
  return (id: id, token: token);
});

String kaserSubUrl(KaserIdentity identity) => '$kKaserWorkerBase/sub?id=${identity.id}&token=${identity.token}';

/// Whether the worker serves this device, i.e. the admin has approved it. null until the
/// stored answer is read. This, not which profile happens to be active, decides the
/// "معرّفك" card: a device that is approved stays approved when the user runs his own
/// external config, so the card has no business coming back.
final kaserApprovedProvider = StateProvider<bool?>((ref) => null);

/// True once the stored approval flag has been read from SharedPreferences.
final kaserApprovedLoadedProvider = StateProvider<bool>((ref) => false);

/// Current enrollment status against `/register` and `/v`, surfaced in Home and Settings.
final kaserRegStateProvider = StateProvider<KaserRegState>((ref) => const KaserRegState.idle());

bool _kaserRegisterInFlight = false;

/// Reads the last known answer from the device.
Future<void> kaserLoadApproved(WidgetRef ref) async {
  final prefs = await SharedPreferences.getInstance();
  final stored = prefs.getBool(_kApprovedKey);
  ref.read(kaserApprovedProvider.notifier).state = stored;
  if (stored == true) {
    ref.read(kaserRegStateProvider.notifier).state = const KaserRegState.approved();
  } else if (prefs.getBool(_kRegisteredKey) == true &&
      ref.read(kaserRegStateProvider).status == KaserRegStatus.idle) {
    ref.read(kaserRegStateProvider.notifier).state = const KaserRegState.pending();
  }
  ref.read(kaserApprovedLoadedProvider.notifier).state = true;
}

Future<void> _kaserSetApproved(WidgetRef ref, bool value) async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.setBool(_kApprovedKey, value);
  ref.read(kaserApprovedProvider.notifier).state = value;
  ref.read(kaserApprovedLoadedProvider.notifier).state = true;
  if (value) {
    await prefs.setBool(_kRegisteredKey, true);
    ref.read(kaserRegStateProvider.notifier).state = const KaserRegState.approved();
  }
}

/// The worker answers an unapproved device with 403, and says so in the body.
bool _kaserUnapproved(Object error) => error is DioException && error.response?.statusCode == 403;

bool _looksLikeTlsError(Object? error) {
  final text = error?.toString().toLowerCase() ?? '';
  return text.contains('handshakeexception') ||
      text.contains('certificate_verify_failed') ||
      text.contains('tlsexception') ||
      text.contains('bad certificate') ||
      text.contains('certificate') ||
      text.contains('not yet valid') ||
      text.contains('expired');
}

KaserRegState _classifyDioError(DioException error) {
  final code = error.response?.statusCode;
  if (code == 429) return const KaserRegState.error(KaserRegErrorKind.rateLimit, statusCode: 429);
  if (code != null && code >= 500) return KaserRegState.error(KaserRegErrorKind.server, statusCode: code);
  if (code != null) return KaserRegState.error(KaserRegErrorKind.http, statusCode: code);
  if (error.type == DioExceptionType.connectionTimeout ||
      error.type == DioExceptionType.sendTimeout ||
      error.type == DioExceptionType.receiveTimeout) {
    return const KaserRegState.error(KaserRegErrorKind.timeout);
  }
  if (error.type == DioExceptionType.badCertificate ||
      _looksLikeTlsError(error.error) ||
      _looksLikeTlsError(error.message)) {
    return const KaserRegState.error(KaserRegErrorKind.tlsClock);
  }
  return const KaserRegState.error(KaserRegErrorKind.offline);
}

/// Explicitly registers the device with the worker and updates [kaserRegStateProvider].
/// Returns true when the server confirmed registration (HTTP 200 with ok=true).
Future<bool> kaserRegister(WidgetRef ref) async {
  if (_kaserRegisterInFlight) return false;
  _kaserRegisterInFlight = true;
  ref.read(kaserRegStateProvider.notifier).state = const KaserRegState.registering();
  try {
    final identity = await ref.read(kaserIdentityProvider.future);
    final res = await _kaserPost<Map<String, dynamic>>(
      ref,
      '/register',
      data: {'id': identity.id, 'token': identity.token},
    );
    final data = res.data;
    if (res.statusCode == 200 && data != null && data['ok'] == true) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_kRegisteredKey, true);
      if (data['approved'] == true) {
        await _kaserSetApproved(ref, true);
      } else {
        await _kaserSetApproved(ref, false);
        ref.read(kaserRegStateProvider.notifier).state = const KaserRegState.pending();
      }
      return true;
    }
    ref.read(kaserRegStateProvider.notifier).state = KaserRegState.error(
      KaserRegErrorKind.http,
      statusCode: res.statusCode,
    );
    return false;
  } on DioException catch (e) {
    ref.read(kaserRegStateProvider.notifier).state = _classifyDioError(e);
    return false;
  } catch (e) {
    ref.read(kaserRegStateProvider.notifier).state = _looksLikeTlsError(e)
        ? const KaserRegState.error(KaserRegErrorKind.tlsClock)
        : const KaserRegState.error(KaserRegErrorKind.offline);
    return false;
  } finally {
    _kaserRegisterInFlight = false;
  }
}

/// Keeps only the single best Family remote subscription (active > exact URL > newest)
/// and removes any duplicate rows without ever touching user-added external profiles.
Future<RemoteProfileEntity?> _kaserDeduplicateProfiles(WidgetRef ref, KaserIdentity identity) async {
  final repo = await ref.read(profileRepositoryProvider.future);
  final listEither = await repo.watchAll().first;
  final profiles = listEither.fold((_) => const <ProfileEntity>[], (items) => items);
  final exactUrl = kaserSubUrl(identity);
  final managed = [
    for (final p in profiles)
      if (p is RemoteProfileEntity && p.url.contains(kKaserWorkerHost)) p,
  ];
  if (managed.isEmpty) return null;
  if (managed.length == 1) return managed.first;

  managed.sort((a, b) {
    if (a.active != b.active) return a.active ? -1 : 1;
    final aExact = a.url == exactUrl;
    final bExact = b.url == exactUrl;
    if (aExact != bExact) return aExact ? -1 : 1;
    return b.lastUpdate.compareTo(a.lastUpdate);
  });

  final winner = managed.first;
  final dupes = managed.skip(1).toList();
  final anyDupeActive = dupes.any((d) => d.active);
  if (anyDupeActive && !winner.active) {
    try {
      await repo.setAsActive(winner.id).run();
    } catch (_) {}
  }
  for (final dup in dupes) {
    try {
      await repo.deleteById(dup.id, false).run();
    } catch (_) {}
  }
  return winner;
}

/// Registers the device with the worker (idempotent, awaited with visible status), deduplicates
/// any duplicate managed profiles, and makes sure the built-in Kaser profile exists and is refreshed.
/// Serialized with [_bootstrapInFlight].
Future<void> kaserEnsureSetup(WidgetRef ref) {
  final existing = _bootstrapInFlight;
  if (existing != null) return existing;
  final future = _kaserEnsureSetupImpl(ref).whenComplete(() => _bootstrapInFlight = null);
  _bootstrapInFlight = future;
  return future;
}

Future<void> _kaserEnsureSetupImpl(WidgetRef ref) async {
  try {
    final identity = await ref.read(kaserIdentityProvider.future);
    await _kaserDeduplicateProfiles(ref, identity);
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(_kRegisteredKey) != true) {
      await kaserRegister(ref);
    }

    // The version answer is the cheap call, and it carries the group map: ask it before
    // anything downloads, so a device that is already set up never re-downloads on a launch,
    // and one that is not approved yet learns so at once instead of after a full fetch.
    await kaserCheckVersion(ref);
    if (ref.read(kaserApprovedProvider) != true) return;
    // Nothing active at all: a device with no config yet gets the built-in profile now.
    final active = await ref.read(activeProfileProvider.future);
    if (active == null) await _kaserRefresh(ref, identity);
  } catch (e) {
    _logSyncFailure('ensureSetup', e);
    // offline or worker unreachable — state is surfaced via kaserRegStateProvider
  }
}

Future<KaserRefreshOutcome> _kaserRefresh(WidgetRef ref, KaserIdentity identity) {
  final inFlight = _refreshInFlight;
  if (inFlight != null) return inFlight;
  kaserSyncing.value = true;
  final future = _kaserRefreshImpl(ref, identity).whenComplete(() {
    _refreshInFlight = null;
    kaserSyncing.value = false;
  });
  _refreshInFlight = future;
  return future;
}

Future<KaserRefreshOutcome> _kaserRefreshImpl(WidgetRef ref, KaserIdentity identity) async {
  final repo = await ref.read(profileRepositoryProvider.future);
  await _kaserDeduplicateProfiles(ref, identity);
  final active = await ref.read(activeProfileProvider.future);
  final alreadyActive = switch (active) {
    RemoteProfileEntity(:final url) => url.contains(kKaserWorkerHost),
    _ => false,
  };
  // upsert: adds the built-in profile on first run, refreshes it on later opens.
  // Activate it only when nothing else is active, so a manually pasted profile is never hijacked.
  final result = await repo
      .upsertRemote(
        kaserSubUrl(identity),
        userOverride: const UserOverride(name: 'Kaser VPN', updateInterval: 6),
        activate: active == null || alreadyActive,
        cancelToken: CancelToken(),
      )
      .run();
  if (result.isRight()) {
    // the worker served this device: it is approved
    await _kaserSetApproved(ref, true);
    await _kaserStoreCurrentVersion(ref, identity);
    return KaserRefreshOutcome.success;
  }
  final failure = result.fold((f) => f, (_) => null);
  final msg = failure?.toString().toLowerCase() ?? '';
  if (msg.contains('403') || msg.contains('forbidden')) {
    await _kaserSetApproved(ref, false);
    return KaserRefreshOutcome.forbidden403;
  }
  if (msg.contains('timeout') || msg.contains('network') || msg.contains('connection') || msg.contains('socket')) {
    return KaserRefreshOutcome.timeoutOrNetwork;
  }
  return KaserRefreshOutcome.coreOrSaveError;
}

Future<void> _kaserStoreCurrentVersion(WidgetRef ref, KaserIdentity identity) async {
  try {
    final res = await _kaserGet<Map<String, dynamic>>(
      ref,
      '/v',
      queryParameters: {'id': identity.id, 'token': identity.token},
    );
    unawaited(kaserPanelGroupsStore(res.data?['groups']));
    unawaited(kaserHandleNotice(res.data?['notice']));
    final v = res.data?['v'];
    if (v is int) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_kVersionKey, v);
    }
  } catch (e) {
    _logSyncFailure('storeCurrentVersion', e);
  }
}

/// The manual refresh: the config list and the panel's group map come back in one action.
/// Sets [kaserSyncing] synchronously before any await so the UI spinner appears instantaneously.
Future<KaserRefreshOutcome> kaserRefreshList(WidgetRef ref) async {
  if (_refreshInFlight != null) return _refreshInFlight!;
  kaserSyncing.value = true;
  try {
    final identity = await ref.read(kaserIdentityProvider.future);
    await kaserCheckVersion(ref);
    if (ref.read(kaserApprovedProvider) == false) {
      return KaserRefreshOutcome.forbidden403;
    }
    return await _kaserRefresh(ref, identity);
  } catch (e) {
    _logSyncFailure('refreshList', e);
    return _classifyRefreshError(e);
  } finally {
    if (_refreshInFlight == null) {
      kaserSyncing.value = false;
    }
  }
}

/// UI-facing refresh with double-tap guard, instant spinner state ([kaserSyncing]), and toast feedback.
Future<void> kaserRefreshWithFeedback(BuildContext context, WidgetRef ref) async {
  if (kaserSyncing.value) return;
  kaserSyncing.value = true;
  final strings = KaserStrings.of(context);
  final notifications = ref.read(inAppNotificationControllerProvider);
  final outcome = await kaserRefreshList(ref);
  switch (outcome) {
    case KaserRefreshOutcome.success:
      notifications.showSuccessToast(strings.refreshSuccess);
    case KaserRefreshOutcome.timeoutOrNetwork:
      notifications.showErrorToast(strings.refreshTimeoutOrNetwork);
    case KaserRefreshOutcome.forbidden403:
      notifications.showErrorToast(strings.refreshForbidden403);
    case KaserRefreshOutcome.coreOrSaveError:
      notifications.showErrorToast(strings.refreshCoreOrSaveError);
  }
}

/// The version check: asks the worker whether the config version moved, and only then
/// re-downloads. Disabled/unapproved devices get 403 and keep their last good config.
Future<void> kaserCheckVersion(WidgetRef ref) async {
  try {
    final identity = await ref.read(kaserIdentityProvider.future);
    final res = await _kaserGet<Map<String, dynamic>>(
      ref,
      '/v',
      queryParameters: {'id': identity.id, 'token': identity.token},
    );
    final data = res.data;
    if (data == null || data['ok'] != true) return;
    await _kaserSetApproved(ref, true);
    unawaited(kaserPanelGroupsStore(data['groups']));
    unawaited(kaserHandleNotice(data['notice']));
    final v = data['v'];
    if (v is! int) return;
    final prefs = await SharedPreferences.getInstance();
    final seen = prefs.getInt(_kVersionKey) ?? 0;
    if (v > seen) {
      final outcome = await _kaserRefresh(ref, identity);
      if (outcome == KaserRefreshOutcome.success) await prefs.setInt(_kVersionKey, v);
    }
  } catch (e) {
    // A 403 means the admin revoked or has not approved this device yet.
    if (_kaserUnapproved(e)) {
      await _kaserSetApproved(ref, false);
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getBool(_kRegisteredKey) != true) {
        await kaserRegister(ref);
      } else {
        ref.read(kaserRegStateProvider.notifier).state = const KaserRegState.pending();
      }
      return;
    }
    // If registration never succeeded yet, surface the failure and let retries re-run /register.
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(_kRegisteredKey) != true) {
      ref.read(kaserRegStateProvider.notifier).state = e is DioException
          ? _classifyDioError(e)
          : (_looksLikeTlsError(e)
                ? const KaserRegState.error(KaserRegErrorKind.tlsClock)
                : const KaserRegState.error(KaserRegErrorKind.offline));
    }
  }
}

/// The friendly "معرّفك" card shown on the home page: the device ID with copy/share,
/// so the user sends it to the admin once. Shown only while the worker does not serve
/// this device yet (owner decision, v1.0.41), which is the admin's answer about the
/// device, not which profile is active: once approved the home screen stays clean even
/// when the user switches to his own external config, and the ID stays reachable under
/// Settings > General. The widget stays mounted either way so its setup/version-polling
/// hooks keep running.
class KaserDeviceCard extends HookConsumerWidget {
  const KaserDeviceCard({super.key});

  static String groupedId(String id) =>
      [for (var i = 0; i < id.length; i += 4) id.substring(i, i + 4)].join('-');

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final strings = KaserStrings.of(context);
    final identity = ref.watch(kaserIdentityProvider);
    final hasAnyProfile = ref.watch(hasAnyProfileProvider).value ?? false;

    useEffect(() {
      final ref2 = ref;
      Future.microtask(() async {
        await kaserLoadApproved(ref2);
        await kaserEnsureSetup(ref2);
      });
      // fast propagation: re-check the config version while the app runs and every
      // time it comes back to the foreground; the download only happens on a change
      final timer = Timer.periodic(kKaserVersionPoll, (_) => kaserCheckVersion(ref2));
      final lifecycle = AppLifecycleListener(
        onStateChange: (state) {
          if (state == AppLifecycleState.resumed) {
            unawaited(() async {
              final prefs = await SharedPreferences.getInstance();
              if (prefs.getBool(_kRegisteredKey) != true) {
                await kaserRegister(ref2);
              }
              await kaserCheckVersion(ref2);
            }());
          }
        },
      );
      if (!_networkListenerInstalled) {
        _networkListenerInstalled = true;
        _kSystemChannel.setMethodCallHandler((call) async {
          if (call.method == 'onNetworkAvailable') {
            final any = ref2.read(hasAnyProfileProvider).value ?? false;
            if (!any) {
              unawaited(kaserEnsureSetup(ref2));
            }
          }
        });
      }
      return () {
        timer.cancel();
        lifecycle.dispose();
        if (_networkListenerInstalled) {
          _kSystemChannel.setMethodCallHandler(null);
          _networkListenerInstalled = false;
        }
      };
    }, const []);

    // Approved: clean home, no card, whatever profile he runs. The hooks above already ran,
    // so enrollment and version polling keep working while nothing is rendered. Wait until the
    // stored approval flag is read so already-approved devices do not flash the card on startup.
    final approved = ref.watch(kaserApprovedProvider);
    final loaded = ref.watch(kaserApprovedLoadedProvider);
    final regState = ref.watch(kaserRegStateProvider);
    final retryAttempt = useRef(0);

    // Fallback periodic retry when 0 profiles are loaded for an approved device (e.g. offline first launch).
    useEffect(() {
      if (hasAnyProfile || approved != true) return null;
      final retryTimer = Timer.periodic(const Duration(seconds: 15), (_) {
        if (!kaserSyncing.value) {
          unawaited(kaserEnsureSetup(ref));
        }
      });
      return retryTimer.cancel;
    }, [hasAnyProfile, approved == true]);

    useEffect(() {
      if (approved == true ||
          regState.status == KaserRegStatus.pending ||
          regState.status == KaserRegStatus.approved) {
        retryAttempt.value = 0;
        return null;
      }
      if (regState.status != KaserRegStatus.error) return null;
      final index = min(retryAttempt.value, kKaserRegisterBackoffs.length - 1);
      final delay = kKaserRegisterBackoffs[index];
      retryAttempt.value = min(retryAttempt.value + 1, kKaserRegisterBackoffs.length - 1);
      final timer = Timer(delay, () => kaserRegister(ref));
      return timer.cancel;
    }, [regState.status, approved == true]);

    // A device pending approval has nothing to download yet: poll often enough that approving
    // it shows up on its own, without a restart.
    useEffect(() {
      if (approved != false) return null;
      final timer = Timer.periodic(const Duration(seconds: 20), (_) => kaserCheckVersion(ref));
      return timer.cancel;
    }, [approved == false]);

    if (!loaded || approved == true) return const SizedBox.shrink();

    final isError = regState.status == KaserRegStatus.error;
    final isRegistering = regState.status == KaserRegStatus.registering;
    final statusColor = isError ? theme.colorScheme.error : theme.colorScheme.primary;
    final statusText = kaserRegStatusText(strings, regState, approved: approved);
    final compact = MediaQuery.sizeOf(context).height < 550;

    VoidCallback? copyAction = switch (identity) {
      AsyncData(:final value) => () {
        Clipboard.setData(ClipboardData(text: value.id));
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(strings.copied), duration: const Duration(seconds: 1)),
        );
      },
      _ => null,
    };
    VoidCallback? shareAction = switch (identity) {
      AsyncData(:final value) => () => Share.share(strings.deviceIdShare(value.id)),
      _ => null,
    };
    void retryAction() {
      retryAttempt.value = 0;
      unawaited(() async {
        final ok = await kaserRegister(ref);
        if (ok) await kaserCheckVersion(ref);
      }());
    }

    if (compact) {
      return Card(
        margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            children: [
              Icon(
                isError ? Icons.error_outline_rounded : Icons.verified_user_rounded,
                color: statusColor,
                size: 18,
              ),
              const Gap(8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Text(strings.deviceId, style: theme.textTheme.labelLarge),
                        const Gap(8),
                        if (identity case AsyncData(:final value))
                          Flexible(
                            child: SelectableText(
                              groupedId(value.id),
                              textDirection: TextDirection.ltr,
                              maxLines: 1,
                              style: theme.textTheme.labelMedium?.copyWith(fontFamily: 'monospace', letterSpacing: 0.6),
                            ),
                          ),
                      ],
                    ),
                    const Gap(2),
                    Text(
                      statusText,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall?.copyWith(color: statusColor),
                    ),
                  ],
                ),
              ),
              const Gap(8),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  FilledButton.tonalIcon(
                    onPressed: copyAction,
                    style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
                    icon: const Icon(Icons.copy_rounded, size: 16),
                    label: Text(strings.copy),
                  ),
                  OutlinedButton.icon(
                    onPressed: isRegistering ? null : retryAction,
                    style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
                    icon: isRegistering
                        ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.refresh_rounded, size: 16),
                    label: Text(strings.regRetry),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    }

    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Icon(
                  isError ? Icons.error_outline_rounded : Icons.verified_user_rounded,
                  color: statusColor,
                  size: 20,
                ),
                const Gap(8),
                Text(strings.deviceId, style: theme.textTheme.titleMedium),
                const Spacer(),
              ],
            ),
            const Gap(10),
            switch (identity) {
              AsyncData(:final value) => Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: SelectableText(
                    groupedId(value.id),
                    textAlign: TextAlign.center,
                    textDirection: TextDirection.ltr,
                    style: theme.textTheme.titleSmall?.copyWith(fontFamily: 'monospace', letterSpacing: 1),
                  ),
                ),
              _ => const Center(child: SizedBox(height: 20, width: 20, child: CircularProgressIndicator(strokeWidth: 2))),
            },
            const Gap(8),
            Row(
              children: [
                if (isRegistering) ...[
                  const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)),
                  const Gap(8),
                ],
                Expanded(
                  child: Text(
                    statusText,
                    style: theme.textTheme.bodySmall?.copyWith(color: statusColor, fontWeight: FontWeight.w600),
                  ),
                ),
              ],
            ),
            const Gap(4),
            Text(
              strings.deviceIdHint,
              style: theme.textTheme.bodySmall,
            ),
            const Gap(10),
            Row(
              children: [
                Expanded(
                  child: FilledButton.tonalIcon(
                    onPressed: copyAction,
                    icon: const Icon(Icons.copy_rounded, size: 18),
                    label: Text(strings.copy),
                  ),
                ),
                const Gap(8),
                Expanded(
                  child: FilledButton.tonalIcon(
                    onPressed: shareAction,
                    icon: const Icon(Icons.share_rounded, size: 18),
                    label: Text(strings.share),
                  ),
                ),
              ],
            ),
            const Gap(8),
            OutlinedButton.icon(
              onPressed: isRegistering ? null : retryAction,
              icon: isRegistering
                  ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.refresh_rounded, size: 18),
              label: Text(strings.regRetry),
            ),
          ],
        ),
      ),
    );
  }
}
