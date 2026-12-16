import 'dart:async';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:gap/gap.dart';
import 'package:hiddify/features/home/widget/kaser_config_groups.dart';
import 'package:hiddify/features/profile/data/profile_data_providers.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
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

/// How often the app asks the worker whether the configs changed while it runs.
const kKaserVersionPoll = Duration(minutes: 20);

Dio _kaserDio() =>
    Dio(BaseOptions(connectTimeout: const Duration(seconds: 8), receiveTimeout: const Duration(seconds: 8)));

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

/// Reads the last known answer from the device.
Future<void> kaserLoadApproved(WidgetRef ref) async {
  final prefs = await SharedPreferences.getInstance();
  ref.read(kaserApprovedProvider.notifier).state = prefs.getBool(_kApprovedKey);
}

Future<void> _kaserSetApproved(WidgetRef ref, bool value) async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.setBool(_kApprovedKey, value);
  ref.read(kaserApprovedProvider.notifier).state = value;
}

/// The worker answers an unapproved device with 403, and says so in the body.
bool _kaserUnapproved(Object error) => error is DioException && error.response?.statusCode == 403;

/// Registers the device with the worker (idempotent) and makes sure the built-in
/// Kaser profile exists and is refreshed. Failures are swallowed: the last good
/// config stays, and the next launch tries again.
Future<void> kaserEnsureSetup(WidgetRef ref) async {
  try {
    final identity = await ref.read(kaserIdentityProvider.future);
    // enrollment: fire-and-forget, no secrets beyond the device's own id+token
    unawaited(
      Dio(BaseOptions(connectTimeout: const Duration(seconds: 8), receiveTimeout: const Duration(seconds: 8)))
          .post('$kKaserWorkerBase/register', data: {'id': identity.id, 'token': identity.token})
          .catchError((_) => Response(requestOptions: RequestOptions())),
    );

    // The version answer is the cheap call, and it carries the group map: ask it before
    // anything downloads, so a device that is already set up never re-downloads on a launch,
    // and one that is not approved yet learns so at once instead of after a full fetch.
    await kaserCheckVersion(ref);
    // Nothing active at all: a device with no config yet gets the built-in profile now.
    final active = await ref.read(activeProfileProvider.future);
    if (active == null) await _kaserRefresh(ref, identity);
  } catch (_) {
    // offline or worker unreachable — the last good config stays
  }
}

Future<bool> _kaserRefresh(WidgetRef ref, KaserIdentity identity) async {
  final repo = await ref.read(profileRepositoryProvider.future);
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
  final ok = result.isRight();
  if (ok) {
    // the worker served this device: it is approved
    await _kaserSetApproved(ref, true);
    await _kaserStoreCurrentVersion(identity);
  }
  return ok;
}

Future<void> _kaserStoreCurrentVersion(KaserIdentity identity) async {
  try {
    final res = await _kaserDio().get<Map<String, dynamic>>(
      '$kKaserWorkerBase/v',
      queryParameters: {'id': identity.id, 'token': identity.token},
    );
    unawaited(kaserPanelGroupsStore(res.data?['groups']));
    final v = res.data?['v'];
    if (v is int) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_kVersionKey, v);
    }
  } catch (_) {}
}

/// The manual refresh: the config list and the panel's group map come back in one action.
///
/// The version answer is the cheap call and it carries the groups; the subscription is the list
/// itself. Asking for both here, in this order, means a tap on the list refresh redraws the group
/// tabs with the servers instead of a version check landing at some later moment.
Future<void> kaserRefreshList(WidgetRef ref) async {
  try {
    final identity = await ref.read(kaserIdentityProvider.future);
    await kaserCheckVersion(ref);
    await _kaserRefresh(ref, identity);
  } catch (_) {
    // offline: the saved list and the saved groups stay as they are
  }
}

/// The version check: asks the worker whether the config version moved, and only then
/// re-downloads. Disabled/unapproved devices get 403 and keep their last good config.
Future<void> kaserCheckVersion(WidgetRef ref) async {
  try {
    final identity = await ref.read(kaserIdentityProvider.future);
    final res = await _kaserDio().get<Map<String, dynamic>>(
      '$kKaserWorkerBase/v',
      queryParameters: {'id': identity.id, 'token': identity.token},
    );
    final data = res.data;
    if (data == null || data['ok'] != true) return;
    await _kaserSetApproved(ref, true);
    unawaited(kaserPanelGroupsStore(data['groups']));
    final v = data['v'];
    if (v is! int) return;
    final prefs = await SharedPreferences.getInstance();
    final seen = prefs.getInt(_kVersionKey) ?? 0;
    if (v > seen) {
      if (await _kaserRefresh(ref, identity)) await prefs.setInt(_kVersionKey, v);
    }
  } catch (e) {
    // offline — next poll tries again; a 403 means the admin revoked this device, so the
    // card comes back and he can send the ID again
    if (_kaserUnapproved(e)) await _kaserSetApproved(ref, false);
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
    final identity = ref.watch(kaserIdentityProvider);

    useEffect(() {
      final ref2 = ref;
      Future.microtask(() => kaserLoadApproved(ref2));
      Future.microtask(() => kaserEnsureSetup(ref2));
      // fast propagation: re-check the config version while the app runs and every
      // time it comes back to the foreground; the download only happens on a change
      final timer = Timer.periodic(kKaserVersionPoll, (_) => kaserCheckVersion(ref2));
      final lifecycle = AppLifecycleListener(
        onStateChange: (state) {
          if (state == AppLifecycleState.resumed) kaserCheckVersion(ref2);
        },
      );
      return () {
        timer.cancel();
        lifecycle.dispose();
      };
    }, const []);

    // Approved: clean home, no card, whatever profile he runs. The hooks above already ran,
    // so enrollment and version polling keep working while nothing is rendered. Unknown
    // until the stored answer is read: render nothing rather than flash the card at a
    // device that is already approved.
    final approved = ref.watch(kaserApprovedProvider);
    // A device the panel has not approved yet has nothing to download, so it is waiting on a
    // person: ask often enough that approving him shows up on its own, without a restart.
    useEffect(() {
      if (approved != false) return null;
      final timer = Timer.periodic(const Duration(seconds: 20), (_) => kaserCheckVersion(ref));
      return timer.cancel;
    }, [approved == false]);
    if (approved != false) return const SizedBox.shrink();

    return Directionality(
      textDirection: TextDirection.rtl,
      child: Card(
        margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Icon(Icons.verified_user_rounded, color: theme.colorScheme.primary, size: 20),
                  const Gap(8),
                  Text('معرّف جهازك', style: theme.textTheme.titleMedium),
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
              Text(
                'ابعت المعرّف ده للمسؤول عشان يفعّل لك الخدمة، وبعدها افتح التطبيق تاني.',
                style: theme.textTheme.bodySmall,
              ),
              const Gap(10),
              Row(
                children: [
                  Expanded(
                    child: FilledButton.tonalIcon(
                      onPressed: switch (identity) {
                        AsyncData(:final value) => () {
                            Clipboard.setData(ClipboardData(text: value.id));
                            ScaffoldMessenger.of(context)
                                .showSnackBar(const SnackBar(content: Text('اتنسخ ✓'), duration: Duration(seconds: 1)));
                          },
                        _ => null,
                      },
                      icon: const Icon(Icons.copy_rounded, size: 18),
                      label: const Text('نسخ'),
                    ),
                  ),
                  const Gap(8),
                  Expanded(
                    child: FilledButton.tonalIcon(
                      onPressed: switch (identity) {
                        AsyncData(:final value) => () => Share.share('معرّفي في Kaser VPN:\n${value.id}'),
                        _ => null,
                      },
                      icon: const Icon(Icons.share_rounded, size: 18),
                      label: const Text('مشاركة'),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
