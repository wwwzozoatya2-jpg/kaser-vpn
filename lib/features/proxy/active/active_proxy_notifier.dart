import 'dart:async';

import 'package:dio/dio.dart';
import 'package:fpdart/fpdart.dart' show unit;
import 'package:hiddify/core/haptic/haptic_service.dart';
import 'package:hiddify/core/localization/locale_preferences.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/model/constants.dart';
import 'package:hiddify/core/notification/in_app_notification_controller.dart';
import 'package:hiddify/core/preferences/general_preferences.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/core/utils/throttler.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/home/widget/kaser_config_groups.dart';
import 'package:hiddify/features/kaser/kaser_strings.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/proxy/data/proxy_data_providers.dart';
import 'package:hiddify/features/proxy/data/proxy_repository.dart';
import 'package:hiddify/features/proxy/model/connection_health.dart';
import 'package:hiddify/features/proxy/model/ip_info_entity.dart';
import 'package:hiddify/features/proxy/model/proxy_entity.dart';
import 'package:hiddify/features/proxy/model/proxy_failure.dart';
import 'package:hiddify/features/proxy/overview/proxies_overview_notifier.dart';
import 'package:hiddify/features/proxy/widget/upload_speed.dart';
import 'package:hiddify/features/settings/data/config_option_repository.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart' hide IpInfo;
import 'package:hiddify/hiddifycore/hiddify_core_service_provider.dart';
import 'package:hiddify/hiddifycore/init_signal.dart';
import 'package:hiddify/singbox/model/singbox_config_enum.dart';

import 'package:hiddify/utils/riverpod_utils.dart';
import 'package:hiddify/utils/utils.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:meta/meta.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:rxdart/rxdart.dart';

part 'active_proxy_notifier.g.dart';

String? _ipinfoUrlFromHeaders(Map<String, dynamic>? headers) {
  final value = headers?['ipinfo-url'];
  if (value is! String) return null;
  final url = value.trim();
  return isUrl(url) ? url : null;
}

@riverpod
class IpInfoNotifier extends _$IpInfoNotifier with AppLogger {
  @override
  Future<IpInfo> build() async {
    ref.disposeDelay(const Duration(seconds: 20));
    final cancelToken = CancelToken();
    Timer? timer;
    ref.onDispose(() {
      loggy.debug("disposing");
      cancelToken.cancel();
      timer?.cancel();
    });

    ref.listen(serviceRunningProvider, (_, next) => _idle = false);

    final autoCheck = ref.watch(Preferences.autoCheckIp);
    final serviceRunning = ref.watch(serviceRunningProvider);
    // loggy.debug(
    //   "idle? [$_idle], forced? [$_forceCheck], connected? [$serviceRunning]",
    // );
    if (!_forceCheck && !serviceRunning) {
      throw const ServiceNotRunning();
    } else if ((_idle && !_forceCheck) || (!_forceCheck && serviceRunning && !autoCheck)) {
      throw const UnknownIp();
    }

    _forceCheck = false;
    final customIpInfoUrl = _ipinfoUrlFromHeaders(ref.watch(activeProfileProvider).valueOrNull?.populatedHeaders);
    final info = await ref
        .watch(proxyRepositoryProvider)
        .getCurrentIpInfo(cancelToken, customIpInfoUrl: customIpInfoUrl)
        .getOrElse((err) {
          loggy.warning("error getting proxy ip info", err, StackTrace.current);
          // throw err; //hiddify: remove exception to be logged
          throw const UnknownIp();
        })
        .run();

    timer = Timer(const Duration(seconds: 10), () {
      loggy.debug("entering idle mode");
      _idle = true;
      ref.invalidateSelf();
    });

    return info;
  }

  bool _idle = false;
  bool _forceCheck = false;

  Future<void> refresh() async {
    if (state.isLoading) return;
    loggy.debug("refreshing");
    state = const AsyncLoading();
    await ref.read(hapticServiceProvider.notifier).lightImpact();
    _forceCheck = true;
    ref.invalidateSelf();
  }
}

/// The core's main proxy list: each group with only the item it selected, and the active chain
/// hop. The active proxy and the home proxy card share this one stream.
@Riverpod(keepAlive: true)
class MainOutboundsNotifier extends _$MainOutboundsNotifier with AppLogger {
  @override
  Stream<OutboundGroupList> build() {
    // ref.disposeDelay(const Duration(seconds: 20));
    final serviceRunning = ref.watch(serviceRunningProvider);
    // The core is set up again when the app comes back from the background, on
    // a new gRPC channel. The stream below lives on the old one, so it has to be
    // opened again; serviceRunning stays true throughout and would not do it.
    ref.watch(coreRestartSignalProvider);
    if (serviceRunning != _lastServiceRunning) {
      _lastServiceRunning = serviceRunning;
      _wasConnectionValid = false;
      _resubscribeDelay = _minResubscribeDelay;
    }
    if (!serviceRunning) {
      // Emit an empty list, so the active proxy becomes an empty outbound (delay 0) and
      // disconnect clears the last ping. Stream.error alone kept the previous AsyncData via
      // copyWithPrevious, so the tray/dock stayed green and the UI still showed the old ms value.
      return Stream.value(OutboundGroupList());
    }
    Timer? resubscribe;
    ref.onDispose(() => resubscribe?.cancel());
    var received = 0;
    return _proxyRepo
        .watchActiveProxies()
        // A failed stream used to become an empty outbound with no delay, which the
        // connection button shows as a yellow "connecting" that never clears. The
        // tunnel itself is fine, so the last known outbound stays and the stream is
        // opened again below.
        .where((event) => event.isRight())
        .map((event) => event.getOrElse((l) => OutboundGroupList()))
        .doOnData((list) {
          // The first event is the core service's cached list, sent even when
          // the call fails; only a later one shows the stream really works.
          if (++received > 1) _resubscribeDelay = _minResubscribeDelay;
          _handleConnectionHaptic(_activeOf(list, ref.read(ConfigOptions.chainStatus)).urlTestDelay);
        })
        .doOnDone(() {
          // gRPC ends the stream when its connection drops, e.g. once iOS suspends
          // the app or the Mac sleeps. Nothing else would ever open it again.
          // While it keeps failing the wait doubles, so a core that stays
          // unreachable is not retried, and logged as an error, every 2 seconds.
          loggy.debug("active proxy stream ended, resubscribing in $_resubscribeDelay");
          resubscribe = Timer(_resubscribeDelay, ref.invalidateSelf);
          final doubled = _resubscribeDelay * 2;
          _resubscribeDelay = doubled < _maxResubscribeDelay ? doubled : _maxResubscribeDelay;
        });
  }

  ProxyRepository get _proxyRepo => ref.read(proxyRepositoryProvider);

  /// Whether the tunnel currently has a valid ping. Tracked so haptics fire only
  /// on real transitions (connect / timeout / recover), not on every ping update.
  bool _wasConnectionValid = false;
  bool? _lastServiceRunning;

  static const _minResubscribeDelay = Duration(seconds: 2);
  static const _maxResubscribeDelay = Duration(seconds: 30);
  Duration _resubscribeDelay = _minResubscribeDelay;

  void _handleConnectionHaptic(int urlTestDelay) {
    final isValid = ConnectionConst.isValidDelay(urlTestDelay);
    if (isValid == _wasConnectionValid) return;
    _wasConnectionValid = isValid;
    final haptic = ref.read(hapticServiceProvider.notifier);
    if (isValid) {
      // connected successfully, or recovered after a timeout
      haptic.heavyImpact();
    } else {
      // still connected but the ping timed out → medium then heavy
      haptic.mediumImpact();
      Future.delayed(const Duration(milliseconds: 150), haptic.heavyImpact);
    }
  }
}

/// The outbound the traffic leaves through, whose ping tells whether the whole path works: with
/// extra security the hop (it dials through the user's pick), else the pick, the main group's only item.
OutboundInfo _activeOf(OutboundGroupList list, ChainStatus chain) => chain.isExtraSecurity() && list.hasChainHop()
    ? list.chainHop
    : list.items.firstOrNull?.items.firstOrNull ?? OutboundInfo();

@Riverpod(keepAlive: true)
class ActiveProxyNotifier extends _$ActiveProxyNotifier with AppLogger {
  // Follows the shared list state for state, loading and error alike, so readers see what
  // they saw when this notifier owned the stream.
  @override
  AsyncValue<OutboundInfo> build() {
    final chain = ref.watch(ConfigOptions.chainStatus);
    return ref.watch(mainOutboundsNotifierProvider).whenData((list) => _activeOf(list, chain));
  }

  final _urlTestThrottler = Throttler(const Duration(seconds: 1));

  Future<void> urlTest(String? groupTag_) async {
    final groupTag = groupTag_ ?? "";
    _urlTestThrottler(() async {
      if (state case AsyncData()) {
        await ref.read(hapticServiceProvider.notifier).lightImpact();
        await ref.read(proxyRepositoryProvider).urlTest(groupTag).getOrElse((err) {
          loggy.warning("error testing group", err);
          throw err;
        }).run();
      }
    });
  }

  /// Tests the upload speed of what the traffic leaves through, as its ping does.
  Future<void> uploadTest() async {
    final bytes = uploadTestBytes(ref);
    await ref.read(hapticServiceProvider.notifier).lightImpact();
    await ref.read(proxyRepositoryProvider).uploadTest("", bytes).getOrElse((err) {
      loggy.warning("error testing upload", err);
      final t = ref.read(translationsProvider).requireValue;
      ref.read(inAppNotificationControllerProvider).showErrorToast(t.pages.proxies.upload.failed);
      return unit;
    }).run();
  }

  /// Tests the download speed of what the traffic leaves through.
  Future<void> downloadTest() async {
    final bytes = uploadTestBytes(ref);
    await ref.read(hapticServiceProvider.notifier).lightImpact();
    await ref.read(proxyRepositoryProvider).downloadTest("", bytes).getOrElse((err) {
      loggy.warning("error testing download", err);
      final t = ref.read(translationsProvider).requireValue;
      ref.read(inAppNotificationControllerProvider).showErrorToast(t.pages.proxies.upload.failed);
      return unit;
    }).run();
  }

  /// Hands [mainGroup]'s choice to the fastest config of the group the pick is in, so the user stays
  /// in the group he chose; the lowest group over every config when the pick is in no group, or
  /// nothing in its group answers.
  Future<void> switchToLowest(String mainGroup) async {
    await ref.read(hapticServiceProvider.notifier).lightImpact();
    final health = ref.read(connectionHealthProvider);
    final chosenInfo = _fastestInfoInPickGroup() ?? health?.fastest;
    final target = chosenInfo?.tag ?? lowestGroupTag;
    final displayName = cleanOutboundName(chosenInfo);
    final delayMs = chosenInfo?.urlTestDelay ?? 0;

    void notifySwitched() {
      if (displayName.isEmpty) return;
      final isAr = ref.read(localePreferencesProvider).languageCode == 'ar';
      final strings = isAr ? KaserStrings.ar : KaserStrings.en;
      ref.read(inAppNotificationControllerProvider).showSuccessToast(
        strings.switchedToFastest(displayName, delayMs),
      );
    }

    // The core says Started while its tunnel is dead, so its state cannot decide this: the path's
    // own reachability can, and it is what the badge he is looking at shows. When his pick is not
    // answering, a select sent at this core waits out its deadline and fails, so the switch is not
    // a select at all: the connection comes back with the new server.
    if (health != null && health.pick == HealthState.failed) {
      loggy.info("the pick is not answering; restarting with [$target] instead of selecting on it");
      await _rememberFastest(chosenInfo?.tag);
      await _restartWithPick(selectIn: mainGroup, selectTag: target, onSwitched: notifySwitched);
      return;
    }
    final result = await ref.read(proxyRepositoryProvider).selectProxy(mainGroup, target).run();
    if (result.isRight()) {
      // the fastest is his newest pick: a reconnect must not bring the old server back
      await _rememberFastest(chosenInfo?.tag);
      notifySwitched();
      return;
    }
    // A select that did not answer says the core could not take the switch, not that the server is
    // bad. Same outcome as above instead of an error and leaving him on the dead one.
    loggy.warning("error switching to fastest: ${result.fold((err) => err, (_) => '')}");
    await _rememberFastest(chosenInfo?.tag);
    await _restartWithPick(selectIn: mainGroup, selectTag: target, onSwitched: notifySwitched);
  }

  /// The fastest is his newest pick: a reconnect must not bring the old server back.
  /// Never store internal group tags like `lowest` or `balance` as a server pick.
  Future<void> _rememberFastest(String? tag) async {
    final prefs = ref.read(sharedPreferencesProvider).value;
    if (prefs == null) return;
    if (tag == null || tag.isEmpty || tag == lowestGroupTag || tag == balanceGroupTag) {
      await prefs.remove(kaserPickedTagPrefKey);
      return;
    }
    await prefs.setString(kaserPickedTagPrefKey, tag);
  }

  /// Brings the connection back with the pick he just made: the next connection applies it, which
  /// is the same road a switch away from a dead config takes. With [selectTag], the pick is then
  /// handed to the restarted core, once that core answers: a select sent before it does comes back
  /// "service not ready" and leaves him with nothing at all.
  Future<void> _restartWithPick({String? selectIn, String? selectTag, void Function()? onSwitched}) async {
    final profile = await ref.read(activeProfileProvider.future);
    if (profile == null) return;
    final connection = ref.read(connectionNotifierProvider.notifier);
    if (ref.read(connectionNotifierProvider).valueOrNull?.isRunning ?? false) {
      await connection.reconnect(profile);
    } else {
      await connection.mayConnect();
    }
    if (selectTag == null || selectIn == null) return;
    final ok = await _selectWhenReady(selectIn, selectTag);
    if (ok) onSwitched?.call();
  }

  /// Waits for the restarted core to answer, then hands it [tag] in [groupTag]. Bounded, and a pick
  /// the core never took ends in a plain message rather than silence.
  Future<bool> _selectWhenReady(String groupTag, String tag) async {
    final core = ref.read(hiddifyCoreServiceProvider);
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    var ready = false;
    while (DateTime.now().isBefore(deadline)) {
      final status = ref.read(connectionNotifierProvider).valueOrNull;
      // The group list arriving is the core answering: a select sent before it lands is the one
      // that comes back "service not ready".
      final answered = core.coreReady || ref.read(mainOutboundsNotifierProvider).valueOrNull != null;
      if (status != null && status.isRunning && !status.isSwitching && answered) {
        ready = true;
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    if (!ready) {
      loggy.warning("the restarted core never answered; [$tag] was not selected");
      _tellSwitchFailed();
      return false;
    }
    final answered = await ref
        .read(proxyRepositoryProvider)
        .selectProxy(groupTag, tag)
        .map((_) => true)
        .getOrElse((err) {
          loggy.warning("error selecting [$tag] after the restart", err);
          return false;
        })
        .run();
    if (answered) return true;
    // A call that did not answer is not a switch that failed: ask the group what it selected.
    final until = DateTime.now().add(const Duration(seconds: 3));
    while (DateTime.now().isBefore(until)) {
      final list = ref.read(mainOutboundsNotifierProvider).valueOrNull;
      final group = list?.items.where((g) => g.tag == groupTag).firstOrNull;
      if (group?.selected == tag) return true;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    loggy.warning("the core did not take [$tag] after the restart");
    _tellSwitchFailed();
    return false;
  }

  void _tellSwitchFailed() {
    final t = ref.read(translationsProvider).requireValue;
    ref.read(inAppNotificationControllerProvider).showErrorToast(t.pages.proxies.switchFailed);
  }

  /// The answering config with the lowest ping in the same group as the picked one; null when the pick
  /// is a group itself, is in no group, or nothing in its group answers.
  OutboundInfo? _fastestInfoInPickGroup() {
    final list = ref.read(mainOutboundsNotifierProvider).valueOrNull;
    final main = list == null || list.items.isEmpty ? null : list.items.first;
    final picked = main == null || main.items.isEmpty ? null : main.items.first;
    if (list == null || picked == null || picked.isGroup) return null;
    final group = _groupOf(picked);
    if (group == null) return null;
    final lowest = list.items.where((g) => g.tag == lowestGroupTag).firstOrNull;
    final members = [
      for (final item in lowest?.items ?? const <OutboundInfo>[])
        if (!item.isGroup &&
            ConnectionConst.isValidDelay(item.urlTestDelay) &&
            _groupOf(item) == group)
          item,
    ];
    if (members.isEmpty) return null;
    members.sort((a, b) => a.urlTestDelay.compareTo(b.urlTestDelay));
    return members.first;
  }

  /// The group an outbound sits in. The panel names a config by what the list shows and the core
  /// sends that as tagDisplay; the tag is the fallback for a config the panel does not name, and for
  /// the groups made on the phone, which hold tags.
  String? _groupOf(OutboundInfo outbound) =>
      kaserGroupOf(outbound.tag, outbound.tagDisplay) ?? kaserGroupOf(outbound.tag, outbound.name);
}

/// What the home proxy card shows; null until the core has sent a message.
@Riverpod(keepAlive: true)
class ActiveProxyCard extends _$ActiveProxyCard {
  /// The chain and mode whose hop is connecting, and since when.
  ({String hop, DateTime since})? _connecting;

  @visibleForTesting
  DateTime now() => DateTime.now();

  @override
  ActiveProxyCardData? build() {
    final list = ref.watch(mainOutboundsNotifierProvider).valueOrNull;
    if (list == null) return null;
    final chain = ref.watch(ConfigOptions.chainStatus);
    final card = ActiveProxyCardData.from(
      list,
      chain: chain,
      hopMode: ref.watch(chain.isUnblocker() ? ConfigOptions.unblockerMode : ConfigOptions.extraSecurityMode),
    );
    if (card == null || card.hopStatus != StepStatus.connecting) {
      _connecting = null;
      return card;
    }
    // Another chain or mode is another hop: its wait starts over.
    final hop = '${chain.name}/${card.hopMode.name}';
    if (_connecting?.hop != hop) _connecting = (hop: hop, since: now());
    final waited = now().difference(_connecting!.since);
    // build again when the hop turns slow, then failed
    final next = [
      ActiveProxyCardData.hopSlowAfter,
      ActiveProxyCardData.hopFailAfter,
    ].where((d) => d > waited).firstOrNull;
    if (next != null) {
      final timer = Timer(next - waited, ref.invalidateSelf);
      ref.onDispose(timer.cancel);
    }
    return card.hopWaited(waited);
  }
}

/// Each step of the path the traffic takes; null while the core is not running or has not sent
/// its list yet.
@Riverpod(keepAlive: true)
ConnectionHealth? connectionHealth(Ref ref) {
  final status = ref.watch(connectionNotifierProvider).valueOrNull;
  if (status == null || !status.isRunning) return null;
  final list = ref.watch(mainOutboundsNotifierProvider).valueOrNull;
  if (list == null) return null;
  return ConnectionHealth.from(status, list, ref.watch(ConfigOptions.chainStatus));
}
