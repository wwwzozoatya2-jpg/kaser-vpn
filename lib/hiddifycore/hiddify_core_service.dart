import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fixnum/fixnum.dart';
import 'package:flutter/foundation.dart';
import 'package:fpdart/fpdart.dart';
import 'package:grpc/grpc.dart';
import 'package:hiddify/core/directories/directories_provider.dart';
import 'package:hiddify/core/logger/core_logger.dart';
import 'package:hiddify/core/notification/in_app_notification_controller.dart';
import 'package:hiddify/features/connection/model/connection_failure.dart';
import 'package:hiddify/features/kaser/kaser_ssh.dart';
import 'package:hiddify/features/kaser/kaser_ssh_injector.dart';
import 'package:hiddify/features/log/model/log_level.dart' as config_log_level;
import 'package:hiddify/features/profile/data/ssh_tls.dart';
import 'package:hiddify/features/settings/data/config_option_repository.dart';
import 'package:hiddify/hiddifycore/core_interface/core_interface_wrapper_stub.dart'
    if (dart.library.io) 'package:hiddify/hiddifycore/core_interface/core_interface_wrapper.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcommon/common.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore_service.pbgrpc.dart';
import 'package:hiddify/hiddifycore/grpc_errors.dart';
import 'package:hiddify/hiddifycore/grpc_stream_cancel.dart';
import 'package:hiddify/hiddifycore/init_signal.dart';
import 'package:hiddify/singbox/model/core_status.dart';
import 'package:hiddify/singbox/model/singbox_config_option.dart';
import 'package:hiddify/utils/custom_loggers.dart';
import 'package:hiddify/utils/platform_utils.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:logging/logging.dart' as logging;
import 'package:rxdart/rxdart.dart';

/// How many times a stream is re-armed on a fresh channel before a channel loss is reported as it
/// is. Enough to ride out a service that is coming back, few enough that a core which is really gone
/// does not spin.
const _maxChannelRearms = 3;

class HiddifyCoreService with InfraLogger {
  HiddifyCoreService(this.ref);
  final Ref ref;

  // CoreHiddifyCoreService() {}
  final core = getCoreInterface();

  CoreStatus currentState = const CoreStatus.stopped();
  final statusController = BehaviorSubject<CoreStatus>();
  final CallOptions? grpcOptions = null; //CallOptions(timeout: const Duration(milliseconds: 10000));
  final Map<String, StreamSubscription?> subscriptions = {};
  OutboundGroupList latest = OutboundGroupList();

  // Counts the stops the app sent, so a start knows when a stop came after it.
  final _stopRequests = BehaviorSubject<int>.seeded(0);

  // Numbers the status listeners. Setting the core up again (when the app comes back) moves it on
  // before the old channel is closed, so the end of the old listener's stream isn't taken for the
  // core stopping; the new listener reports the core's real state first thing.
  int _statusListener = 0;

  Future<void> init() async {
    await setup()
        .mapLeft((e) {
          loggy.error(e);
          if (PlatformUtils.isIOS) return;
          statusController.add(const CoreStatus.stopped());
          ref.read(inAppNotificationControllerProvider).showErrorToast(e);
        })
        .map((_) {
          loggy.info("Hiddify-core setup done");
          ref.read(coreRestartSignalProvider.notifier).restart();
        })
        .run();
  }

  /// validates config by path and save it
  ///
  /// [path] is used to save validated config
  /// [tempPath] includes base config, possibly invalid
  /// [debug] indicates if debug mode (avoid in prod)

  TaskEither<String, Unit> validateConfigByPath(String path, String tempPath, bool debug) {
    return TaskEither(() async {
      try {
        final response = await core.fgClient.parse(ParseRequest(tempPath: tempPath, configPath: path, debug: false));
        if (response.responseCode != ResponseCode.OK) return left("${response.responseCode} ${response.message}");
      } catch (e) {
        await setup().run();
        final response = await core.fgClient.parse(ParseRequest(tempPath: tempPath, configPath: path, debug: false));
        if (response.responseCode != ResponseCode.OK) return left("${response.responseCode} ${response.message}");
      }
      return right(unit);
    });
  }

  /// Downloads [url] in the core, with the TLS handshake of Chrome; cancel the returned call to
  /// stop it. A status other than 2xx is a response, not an error.
  ResponseFuture<FetchUrlResponse> fetchUrl(String url, {required String userAgent, required Duration timeout}) =>
      core.fgClient.fetchUrl(FetchUrlRequest(url: url, userAgent: userAgent, timeoutMs: timeout.inMilliseconds));

  TaskEither<String, String> generateFullConfigByPath(String path) {
    return TaskEither(() async {
      final response = await core.fgClient.parse(ParseRequest(configPath: path, debug: false));
      if (response.responseCode != ResponseCode.OK) return left("${response.responseCode} ${response.message}");
      return right(response.content);
    });
  }

  TaskEither<String, Unit> setup() {
    return TaskEither(() => _duringTransition(() async {
      // the status listener in place stops counting before its channel is replaced
      _statusListener++;
      try {
        final directories = ref.read(appDirectoriesProvider).requireValue;
        final debug = kDebugMode || ref.read(ConfigOptions.logLevel).isVerbose;
        // 1 = GRPC_NORMAL (mTLS); 3 = GRPC_NORMAL_INSECURE
        final setupResponse = await core.setup(directories, debug, 1);

        if (setupResponse.isNotEmpty) {
          return left(setupResponse);
        }

        await startListeningLogs("fg", core.fgClient);
        if (core.clientChanges != null && !subscriptions.containsKey('managedClients')) {
          subscriptions['managedClients'] = core.clientChanges!.listen((_) async {
            await startListeningLogs('bg', core.bgClient);
            ref.read(coreRestartSignalProvider.notifier).restart();
          });
        }
        // await startListeningStatus("fg", core.fgClient);
        if (!core.isSingleChannel()) {
          await startListeningLogs("bg", core.bgClient);
        }
        // Prefer managedStatus (already seeded from native VPN sync on mobile) over
        // replaying a stale currentState; publishing Stopped here made the home
        // connect button jump on resume from Recent Apps.
        if (core.managedStatus == null) {
          statusController.add(currentState);
        }
        await startListeningStatus("bg", core.bgClient);
        // ref.read(coreRestartSignalProvider.notifier).restart();
        return right(unit);
      } catch (e) {
        return left(e.toString());
      }
    }));
  }

  TaskEither<String, Unit> changeOptions(SingboxConfigOption options) {
    return TaskEither(() async {
      loggy.debug("changing options");
      // latestOptions = options;
      try {
        if (core.managesLifecycle) {
          await core.setOptions(options);
          return right(unit);
        }
        final res = await core.fgClient.changeHiddifySettings(
          ChangeHiddifySettingsRequest(hiddifySettingsJson: jsonEncode(options.toJson())),
        );
        if (res.messageType != MessageType.EMPTY) return left("${res.messageType} ${res.message}");
        try {
          await core.bgClient.changeHiddifySettings(
            ChangeHiddifySettingsRequest(hiddifySettingsJson: jsonEncode(options.toJson())),
            options: CallOptions(timeout: const Duration(seconds: 5)),
          );
        } on GrpcError catch (e) {
          loggy.warning("bgClient changeHiddifySettings skipped while active: ${e.codeName}");
        } catch (e) {
          loggy.warning("bgClient changeHiddifySettings skipped: ${e.runtimeType}");
        }
      } on GrpcError catch (e) {
        if (e.code == StatusCode.unavailable) {
          loggy.debug("background core is not started yet! $e");
        } else {
          rethrow;
        }
      }

      return right(unit);
    });
  }

  /// The config the core is handed: his own file, unless it holds an SSH outbound that has to run
  /// inside TLS and does not say so, or decrypted `kaser-ssh` injector entries that need
  /// private-key substitution / desktop direct bypass rules. Then a copy beside it carries those
  /// patches, and the core is started from the copy; his own file is never rewritten.
  String _configForCore(String path) {
    try {
      final file = File(path);
      if (!file.existsSync()) return path;
      final raw = file.readAsStringSync();
      var current = raw;
      var changed = false;

      try {
        final workingDir = ref.read(appDirectoriesProvider).requireValue.workingDir.path;
        final sshEntries = kaserLoadSshStoreSync(workingDir);
        final sshPatched = kaserPatchSingBoxForSsh(
          current,
          sshEntries,
          addDirectBypass: !Platform.isAndroid,
        );
        if (sshPatched != null) {
          current = sshPatched;
          changed = true;
        }
      } catch (e) {
        loggy.warning("could not apply kaser ssh config patch: ${e.runtimeType}");
      }

      final tlsPatched = kaserSshTlsConfig(current);
      if (tlsPatched != null) {
        current = tlsPatched;
        changed = true;
      }

      if (!changed) return path;
      final copy = File('$path.kaser-ssh.json');
      copy.writeAsStringSync(current);
      loggy.info("core config prepared with encrypted ssh adjustments");
      return copy.path;
    } catch (e) {
      loggy.warning("could not prepare config for core: ${e.runtimeType}");
      return path;
    }
  }

  Future<void> _startDesktopSshInjectorIfNeeded() async {
    if (Platform.isAndroid) return;
    try {
      final workingDir = ref.read(appDirectoriesProvider).requireValue.workingDir.path;
      final sshEntries = kaserLoadSshStoreSync(workingDir);
      await KaserSshInjector.instance.start(sshEntries);
    } catch (e) {
      loggy.warning("could not start desktop ssh injector: ${e.runtimeType}");
    }
  }

  Future<void> _stopDesktopSshInjectorIfNeeded() async {
    if (Platform.isAndroid) return;
    try {
      await KaserSshInjector.instance.stop();
    } catch (e) {
      loggy.warning("could not stop desktop ssh injector: ${e.runtimeType}");
    }
  }

  TaskEither<ConnectionFailure, Unit> start(String path, String name, bool disableMemoryLimit) {
    // One transition at a time: a start runs to its end before a stop asked for while it ran, so a
    // stop can never cancel a start the app itself just made.
    return TaskEither(() => _duringTransition(() async {
      path = _configForCore(path);
      // The platform never confirmed the last stop: its core may still be closing, and a start over
      // it is the state where a select lands on a dying transport. One more bounded stop, then
      // refuse rather than race a core that is still there.
      if (_stopUnconfirmed) {
        final closed = await core.stop().timeout(
          const Duration(seconds: 6),
          onTimeout: () {
            loggy.warning("the previous core is still closing after 6s more");
            return false;
          },
        );
        if (!closed) return left(const ConnectionFailure.unexpected("the previous core is still closing"));
        _stopUnconfirmed = false;
        loggy.info("the previous core closed; starting");
      }
      _setCoreReady(false);
      final stops = _stopRequests.value;
      // the last connection's list, or a new one would first show its proxies and flags
      latest = OutboundGroupList();
      statusController.add(currentState = const CoreStatus.starting());
      loggy.debug("starting");
      await _startDesktopSshInjectorIfNeeded();
      if (core.managesLifecycle) {
        try {
          await core.startManaged(path, name, disableMemoryLimit);
          await startListeningLogs('bg', core.bgClient);
          ref.read(coreRestartSignalProvider.notifier).restart();
          return right(unit);
        } catch (error, stackTrace) {
          final failure = ConnectionFailure.fromError(error, stackTrace);
          statusController.add(currentState = const CoreStatus.stopped());
          return left(failure);
        }
      }
      final background = await core.setupBackground(path, name);
      if (background != const CoreStatus.started()) {
        statusController.add(currentState = const CoreStatus.stopped());
        // the user disconnected while the background core was starting, which stopped it: the start
        // was cancelled, it did not fail
        if (_stopRequests.value != stops) return right(unit);
        return left(background.getCoreAlert() ?? const ConnectionFailure.unexpected("failed to start core"));
      }
      // Armed again on every connect, not only when there are two channels.
      // listenSingle drops a subscription for good when its stream errors, and
      // a gRPC connection being terminated does exactly that, so a listener
      // armed once at setup does not survive the engine restarting. Re-listening
      // is idempotent: listenSingle cancels the previous one for the same key.
      await startListeningLogs("fg", core.fgClient);
      if (!core.isSingleChannel()) await startListeningLogs("bg", core.bgClient);
      // the start's outcome arrives only on the status stream, so it must be listened to
      if (!core.isSingleChannel() || !subscriptions.containsKey("bgStatusListener")) {
        await startListeningStatus("bg", core.bgClient);
      }
      // the user disconnected while the start was being prepared
      if (_stopRequests.value != stops) return right(unit);
      try {
        final outcome = await _startAndWait(
          stops,
          () => core.bgClient.start(
            StartRequest(configPath: path, configName: name, disableMemoryLimit: disableMemoryLimit),
          ),
        );
        ref.read(coreRestartSignalProvider.notifier).restart();
        if (outcome case CoreStopped(alert: _?)) return left(_startFailure(outcome));
      } on GrpcError catch (e) {
        loggy.error("failed to start bg core: $e");
        ref.read(coreRestartSignalProvider.notifier).restart();
        if (e.code == StatusCode.unavailable) {
          return left(const ConnectionFailure.unexpected("background core is not started yet!"));
        }
        return left(ConnectionFailure.unexpected(e.message ?? "failed to start background core"));
      }

      return right(unit);
    }));
  }

  /// Sends a start or restart and returns how it ended. The core answers at once and reports the
  /// outcome only on the status stream: STARTING, then STARTED or STOPPED. A restart stops first,
  /// so a STOPPED before STARTING is not the outcome. A stop the app sends after [stops] ends the
  /// wait as stopped: the core then drops the start, possibly without reporting STARTING.
  Future<CoreStatus> _startAndWait(int stops, Future<CoreInfoResponse> Function() send) async {
    final outcome = Completer<CoreStatus>();
    void complete(CoreStatus status) {
      if (!outcome.isCompleted) outcome.complete(status);
    }

    var starting = false;
    // skips the status the subject replays: it is from before this request
    final statuses = statusController.stream.skip(statusController.hasValue ? 1 : 0).listen((status) {
      if (status is CoreStarting) starting = true;
      // the service is up once it is waiting for a ping; the core goes on to started by itself
      if (status is CoreStarted ||
          status is CoreWaiting ||
          status is CoreNoAvailableProxies ||
          (starting && status is CoreStopped)) {
        complete(status);
      }
    });
    final stopped = _stopRequests.where((n) => n != stops).listen((_) => complete(const CoreStatus.stopped()));
    try {
      final res = await send();
      // the core is started only once it is stopped; the app asks again after it reports STOPPED
      if (res.messageType == MessageType.INSTANCE_NOT_STOPPED) {
        return CoreStatus.stopped(alert: CoreAlert.alreadyStarted, message: res.message);
      }
      if (res.messageType == MessageType.ALREADY_STARTED) {
        if (res.coreState == CoreStates.STARTED) return const CoreStatus.started();
        if (res.coreState == CoreStates.WAITING) return const CoreStatus.waiting();
        if (res.coreState == CoreStates.NO_AVAILABLE_PROXIES) return const CoreStatus.noAvailableProxies();
        // a start queued earlier will report the outcome; its STARTING may have gone already
        starting = true;
      }
      // Bounded: a core that never reports must not hold the transition queue, and with it every
      // stop and start that follows.
      return await outcome.future.timeout(
        const Duration(seconds: 45),
        onTimeout: () {
          loggy.warning("the core did not report the outcome of its start in 45s");
          return const CoreStatus.stopped();
        },
      );
    } finally {
      await statuses.cancel();
      await stopped.cancel();
    }
  }

  /// The failure for a start that ended stopped with an alert.
  ConnectionFailure _startFailure(CoreStopped stopped) {
    final message = stopped.message ?? "";
    // Go words Windows errors in English, so the two texts below match on every system language.
    // Windows refuses the TUN adapter to a process that is not elevated.
    if (message.contains("start inbound/tun[tun-in]: configure tun interface: Access is denied.")) {
      return const ConnectionFailure.missingPrivilege();
    }
    // Another adapter already has the address the core gives its TUN (172.19.0.1).
    if (message.contains(
      "start inbound/tun[tun-in]: configure tun interface: set ipv4 address: The object already exists.",
    )) {
      return const ConnectionFailure.tunAddressInUse();
    }
    final alert = message.contains("denied") ? CoreAlert.requestVPNPermission : stopped.alert;
    return CoreStatus.stopped(alert: alert, message: message).getCoreAlert() ??
        ConnectionFailure.unexpected("failed to start core: $message");
  }

  TaskEither<String, Unit> stop() {
    return TaskEither(() {
      // A stop is always allowed, however early: the counter that ends a start in flight is
      // bumped before the stop waits its turn behind that start, so the start gives up instead
      // of running on into a core that is going down.
      _stopRequests.add(_stopRequests.value + 1);
      return _duringTransition(() async {
        loggy.debug("stopping");
        // Mobile (and macOS) publish status via managedStatus from the platform VPN
        // service. Waiting on gRPC stop *before* the platform stop deadlocks: the
        // EventChannel only emits Stopped after MethodChannel stop runs (#2395).
        if (core.managesLifecycle || core.managedStatus != null) {
          try {
            var confirmed = true;
            // Bound like _stopAndWait: a hung VPN channel must not leave Disconnecting forever.
            await core.stop().timeout(
              const Duration(seconds: 12),
              onTimeout: () {
                loggy.warning("managed core stop timed out after 12s");
                confirmed = false;
                return false;
              },
            );
            // A stop the platform did not confirm leaves its core alive: remember it, so the next
            // start closes it instead of starting over it.
            _stopUnconfirmed = !confirmed;
            await _stopDesktopSshInjectorIfNeeded();
            statusController.add(currentState = const CoreStatus.stopped());
            return right(unit);
          } catch (error) {
            _stopUnconfirmed = true;
            await _stopDesktopSshInjectorIfNeeded();
            statusController.add(currentState = const CoreStatus.stopped());
            return left(error.toString());
          }
        }
        var errMsg = "";
        try {
          await _stopAndWait();
          // The core took the stop: say so now, before the platform's own stop, so the button
          // leaves "connected" the moment the tunnel is on its way down.
          statusController.add(currentState = const CoreStatus.stopped());
        } on GrpcError catch (e) {
          if (e.code == StatusCode.unknown && !(e.message?.contains("HTTP/2") ?? false)) {
            errMsg = e.message ?? "failed to stop core: $e";

            loggy.error("failed to stop bg core: $e");
          }
        } catch (e) {
          loggy.error("failed to stop bg core: $e");
          // left("failed to stop core: $e");
        }
        if (!await core.stop()) {}
        await _stopDesktopSshInjectorIfNeeded();
        _stopUnconfirmed = false;
        statusController.add(currentState = const CoreStatus.stopped());
        if (errMsg.isNotEmpty) return left(errMsg);
        return right(unit);
      });
    });
  }

  /// Sends a stop and waits for the core to report STOPPED; the core answers the call at once.
  /// The wait is bounded, so a core that stops reporting cannot leave the app disconnecting.
  Future<void> _stopAndWait() async {
    final stopped = statusController.stream.skip(statusController.hasValue ? 1 : 0).whereType<CoreStopped>().first;
    final res = await core.bgClient
        .stop(Empty())
        .timeout(
          const Duration(seconds: 4),
          onTimeout: () {
            loggy.warning("gRPC stop timed out after 4s");
            return CoreInfoResponse(messageType: MessageType.EMPTY, coreState: CoreStates.STOPPED);
          },
        );
    // ALREADY_STOPPED while a stop is still running: its STOPPED is yet to come
    if (res.messageType == MessageType.ALREADY_STOPPED && res.coreState == CoreStates.STOPPED) return;
    // The call answering is the core closing the tunnel; its STOPPED is only the announcement. Wait
    // for it briefly, then go on: the platform stop that follows is what ends the tunnel everywhere,
    // and a core that is wedged must not hold the screen for fifteen seconds while it is still up.
    await stopped.timeout(
      const Duration(seconds: 2),
      onTimeout: () {
        loggy.info("the core did not report stopped in 2s; carrying on with the stop");
        return const CoreStopped();
      },
    );
  }

  /// Applies a changed config to the running core: first as a hot reload, which keeps the core
  /// (and its connections) running; when the core cannot hot reload it (e.g. the TUN inbound
  /// changed) or the hot reload fails, the core is restarted instead.
  TaskEither<String, Unit> reload(String path, String name, bool disableMemoryLimit) {
    return TaskEither(() async {
      loggy.debug("hot reloading");
      path = _configForCore(path);
      // a connection in the VPN service or a Network Extension reloads there: their control port
      // refuses the core's own hot reload
      final managed = await core.reloadManaged(path, name, disableMemoryLimit);
      if (managed == true) {
        // as after a restart, but the connection stays up: the listeners on the engine follow the
        // reloaded config (its outbounds, its status)
        _setCoreReady(false);
        await startListeningLogs('bg', core.bgClient);
        ref.read(coreRestartSignalProvider.notifier).restart();
        return right(unit);
      }
      if (managed == null) {
        try {
          final res = await core.bgClient.hotReload(
            StartRequest(configPath: path, configName: name, disableMemoryLimit: disableMemoryLimit),
            options: CallOptions(timeout: const Duration(seconds: 10)),
          );
          if (res.messageType == MessageType.EMPTY) return right(unit);
          loggy.info("hot reload not applied, restarting: ${res.messageType} ${res.message}");
        } on GrpcError catch (e) {
          loggy.warning("hot reload failed, restarting: $e");
        }
      }
      return restart(path, name, disableMemoryLimit).run();
    });
  }

  TaskEither<String, Unit> restart(String path, String name, bool disableMemoryLimit) {
    return TaskEither(() => _duringTransition(() async {
      loggy.debug("restarting");
      path = _configForCore(path);
      // a restarted core is not ready until it answers once
      _setCoreReady(false);
      if (core.managesLifecycle) {
        try {
          // a connection in the VPN service restarts there, without being torn down and installed
          // again; otherwise (or moving out of it) it starts anew
          if (await core.restartManaged(path, name, disableMemoryLimit) != true) {
            await core.startManaged(path, name, disableMemoryLimit);
          }
          await startListeningLogs('bg', core.bgClient);
          ref.read(coreRestartSignalProvider.notifier).restart();
          return right(unit);
        } catch (error) {
          statusController.add(currentState = CoreStatus.stopped(message: error.toString()));
          return left(error.toString());
        }
      }
      // if (!await core.restart(path, name)) {
      try {
        final outcome = await _startAndWait(
          _stopRequests.value,
          () => core.bgClient.restart(
            StartRequest(configPath: path, configName: name, disableMemoryLimit: disableMemoryLimit, delayStart: true),
          ),
        );
        if (outcome case CoreStopped(alert: _?, :final message)) return left(message ?? "failed to restart core");
      } on GrpcError catch (e) {
        loggy.error("failed to restart bg core: $e");
        if (e.code == StatusCode.unknown && !(e.message?.contains("HTTP/2 error") ?? false)) {
          return left("${e.message}");
        }
      }

      return right(unit);
      // await stop().run();
      // return await start(path, name, disableMemoryLimit).run();
      // }
      // if (!core.isSingleChannel()) {
      //   await startListeningStatus("bg", core.bgClient);
      //   await startListeningLogs("bg", core.bgClient);
      // }
      // return right(unit);
    }));
  }

  TaskEither<String, Unit> resetTunnel() {
    return TaskEither(() async {
      if (!PlatformUtils.isIOS && !PlatformUtils.isMacOS) {
        throw UnimplementedError("reset tunnel function unavailable on platform");
      }

      // loggy.debug("resetting tunnel");
      final res = await core.resetTunnel();
      if (res) {
        return right(unit);
      }
      return left("failed to reset tunnel");
    });
  }

  // Stream<List<OutboundGroup>> watchGroups() async* {
  //   loggy.debug("watching groups");
  //   yield* core.bgClient.outboundsInfo(Empty()).map((event) => event.items);
  //   // res?.cancel();
  // }

  Stream<OutboundGroup?> watchGroup() async* {
    loggy.debug("watching group");
    // interrupt managed by core

    if (!core.isInitialized()) {
      loggy.debug("core is not initialized, returning empty group stream");
      return;
    }
    // A channel that died is not the end of the stream: it is re-armed on a fresh one, a few times,
    // so the page keeps the group it had and picks up again instead of staying empty until the next
    // resume.
    for (var attempt = 0; ; attempt++) {
      try {
        yield* core.bgClient
            .outboundsInfo(Empty())
            .cancelOnUnsubscribe
            .map((event) {
              _setCoreReady(true);
              return event.items.isEmpty ? null : event.items.first;
            });
        return;
      } catch (e) {
        if (!isCoreGoneError(e) || attempt >= _maxChannelRearms) {
          loggy.error("error watching group: $e");
          rethrow;
        }
        loggy.warning('the group stream lost the core channel; re-arming on a new one: $e');
        _channelDead = true;
        if (!await _rebuildChannel()) rethrow;
        await Future<void>.delayed(const Duration(seconds: 1));
      }
    }
    // //emitting first event immediately
    // yield* core.bgClient.outboundsInfo(Empty()).take(1).map((event) => event.items.isEmpty ? null : event.items.first);
    // //emitting other event after every 4 seconds(latest event)
    // yield* core.bgClient.outboundsInfo(Empty()).throttleTime(const Duration(seconds: 4), leading: false, trailing: true).map((event) => event.items.isEmpty ? null : event.items.first);
  }

  Stream<OutboundGroupList> watchActiveGroups() async* {
    loggy.info("watching active groups");

    if (!core.isInitialized()) {
      loggy.debug("core is not initialized, returning empty group stream");
      return;
    }

    for (var attempt = 0; ; attempt++) {
      try {
        yield* core.bgClient
            .mainOutboundsInfo(Empty())
            .cancelOnUnsubscribe
            .map((event) {
              _setCoreReady(true);
              return latest = event;
            })
            .startWith(latest);
        return;
      } catch (e) {
        if (!isCoreGoneError(e) || attempt >= _maxChannelRearms) {
          loggy.error("error watching active groups: $e");
          rethrow;
        }
        loggy.warning('the group stream lost the core channel; re-arming on a new one: $e');
        _channelDead = true;
        if (!await _rebuildChannel()) rethrow;
        await Future<void>.delayed(const Duration(seconds: 1));
      }
    }
  }

  //
  // Stream<SingboxStatus> watchStatus() => _status;

  Stream<SystemInfo> watchStats() {
    loggy.debug("watching stats");
    // On desktop the engine runs in the foreground core, and the background client is the same one
    // or the elevated service's. Before either exists, asking the background client threw and the
    // stats stream ended without a line saying why, which left the home card at zero on Linux.
    try {
      // The core that owns the engine is the only one that counts traffic. On desktop that is the
      // engine's own process, which is not the client the app talks to for everything else.
      final engine = core.statsClient;
      final client = engine ?? (core.isInitialized() ? core.bgClient : core.fgClient);
      loggy.debug("stats from the ${engine != null ? "engine" : "background"} client");
      return client.getSystemInfoStream(Empty()).cancelOnUnsubscribe;
    } catch (e) {
      loggy.error("error watching stats: $e");
      rethrow;
    }
  }

  /// A channel rebuild already on its way: every stream and call notices the same loss at once,
  /// and rebuilding once is enough for all of them.
  Future<bool>? _rebuilding;

  /// Whether the last call or stream on this channel failed because the transport went away: the
  /// next call rebuilds before it asks, instead of spending itself on a channel that is dead.
  bool _channelDead = false;

  Future<bool> _rebuildChannel() {
    final pending = _rebuilding;
    if (pending != null) return pending;
    final future = core.rebuildClients();
    _rebuilding = future;
    return future.then((rebuilt) {
      if (identical(_rebuilding, future)) _rebuilding = null;
      if (rebuilt) _channelDead = false;
      return rebuilt;
    });
  }

  /// Runs [call] on the core's channel, and when the channel itself went away (a transport that
  /// closed under us, which a weak network does to the service's gRPC server) rebuilds it and runs
  /// [call] once more. Without this, one dropped transport made every later call fail until the app
  /// was resumed, and each failure looked like a failure of the thing he asked for.
  Future<T> _withChannel<T>(Future<T> Function() call) async {
    // A channel that failed this way is dead until it is replaced: replace it before asking, so the
    // call is not spent on a transport that is already gone.
    if (_channelDead) await _rebuildChannel();
    try {
      final answer = await call();
      _setCoreReady(true);
      return answer;
    } catch (error) {
      if (!isCoreGoneError(error) || coreUnavailable) rethrow;
      _channelDead = true;
      loggy.warning('the core channel went away; rebuilding it and trying once more: $error');
      if (!await _rebuildChannel()) rethrow;
      return await call();
    }
  }

  /// How many transitions (a stop, a start, a restart, a setup) are in progress. A core on its way
  /// down or up cannot take a switch, a test or an outbound call: the call fails on a transport that
  /// is closing and the failure reads as his mistake, so those calls are dropped while it is set.
  int _transitions = 0;

  bool get coreTransitioning => _transitions > 0;

  /// How many outbound switches are currently in flight. Automated probes and panel refreshes read
  /// this so they do not contend with a manual switch on the core.
  int _activeSwitches = 0;

  bool get isSwitchingOutbound => _activeSwitches > 0;

  void beginOutboundSwitch() {
    _activeSwitches++;
  }

  void endOutboundSwitch() {
    if (_activeSwitches > 0) _activeSwitches--;
  }

  /// Whether the core has answered once since the last start, restart or hot reload. A core that
  /// has just been restarted says "started" before its channel is usable, and a call sent in that
  /// gap is the call that fails or hangs. Exposed as a [ValueNotifier] so UI widgets react as soon
  /// as the core becomes ready.
  final coreReadyNotifier = ValueNotifier<bool>(false);

  bool get coreReady => coreReadyNotifier.value;

  void _setCoreReady(bool value) {
    if (coreReadyNotifier.value != value) coreReadyNotifier.value = value;
  }

  /// Tracks in-flight live urlTest calls so a manual outbound switch can briefly yield instead of
  /// colliding head-on with a heavy group test inside the core.
  int _activeUrlTests = 0;
  Completer<void>? _urlTestIdle;

  /// A stop the platform never confirmed: the app shows the connection as down while the service's
  /// core may still be closing. Starting a new connection over it is the state where a select
  /// landed on a dying transport.
  bool _stopUnconfirmed = false;

  bool get stopUnconfirmed => _stopUnconfirmed;

  /// The core cannot take a switch or a test right now: it is stopping, stopped, or in the middle
  /// of a stop, a start or a restart.
  bool get coreUnavailable =>
      coreTransitioning || _stopUnconfirmed || currentState is CoreStopping || currentState is CoreStopped;

  /// The transition in flight, or the one queued behind it. A start and a stop that cross on the
  /// wire are what makes the core drop a start it had already begun ("start cancelled: stop
  /// requested"), so they run one after the other, in the order they were asked for, never at once.
  Future<void> _transitionQueue = Future<void>.value();

  Future<T> _duringTransition<T>(Future<T> Function() body) async {
    final previous = _transitionQueue;
    final done = Completer<void>();
    _transitionQueue = done.future;
    await previous;
    _transitions++;
    try {
      return await body();
    } finally {
      _transitions--;
      done.complete();
    }
  }

  bool get _cannotRunOfflineTest =>
      isSwitchingOutbound ||
      coreTransitioning ||
      _stopUnconfirmed ||
      currentState is CoreStarting ||
      currentState is CoreStarted ||
      currentState is CoreWaiting ||
      currentState is CoreNoAvailableProxies;

  TaskEither<String, Unit> selectOutbound(String groupTag, String outboundTag) {
    return TaskEither(() async {
      if (coreUnavailable) {
        loggy.info("not switching to [$outboundTag]: the core is not taking calls right now");
        return left("the core is stopping");
      }
      loggy.debug("selecting outbound");
      beginOutboundSwitch();
      core.notifyManualSwitch();
      try {
        final pendingTest = _urlTestIdle?.future;
        if (pendingTest != null) {
          await pendingTest.timeout(const Duration(milliseconds: 1500), onTimeout: () {});
        }
        final res = await _withChannel(
          () => core.bgClient.selectOutbound(
            SelectOutboundRequest(groupTag: groupTag, outboundTag: outboundTag),
            // The core swaps the selection first, then closes every connection the group carries
            // before it answers. Give it enough headroom on busy mobile links without hanging forever.
            options: CallOptions(timeout: const Duration(seconds: 12)),
          ),
        );
        if (res.code != ResponseCode.OK) return left("${res.code} ${res.message}");

        return right(unit);
      } catch (e) {
        loggy.error("error selecting outbound: $e");
        rethrow;
      } finally {
        endOutboundSwitch();
      }
    });
  }

  /// Tests [tag] (a proxy, or a group: the proxies it uses), or, when given, the proxies [tags]:
  /// a few at a time, also the ones keep top left at rest.
  TaskEither<String, Unit> urlTest(String tag, {List<String> tags = const []}) {
    return TaskEither(() async {
      if (coreUnavailable || isSwitchingOutbound) {
        loggy.info("not testing [$tag]: the core is not taking calls right now");
        return left(isSwitchingOutbound ? "the core is switching" : "the core is stopping");
      }
      loggy.debug("url test");
      final isGroupTest = tag.isEmpty || tag == 'select' || tags.length > 1;
      final timeout = isGroupTest ? const Duration(seconds: 60) : const Duration(seconds: 15);
      _activeUrlTests++;
      _urlTestIdle ??= Completer<void>();
      try {
        final res = await _withChannel(
          () => core.bgClient.urlTest(
            UrlTestRequest(tag: tag, tags: tags),
            options: CallOptions(timeout: timeout),
          ),
        );
        if (res.code != ResponseCode.OK) return left("${res.code} ${res.message}");

        return right(unit);
      } catch (e) {
        if (isCoreGoneError(e)) {
          loggy.debug("url test aborted because the core is stopping or gone: $e");
          return left("the core is stopping");
        }
        loggy.error("error in url test: $e");
        rethrow;
      } finally {
        if (_activeUrlTests > 0) _activeUrlTests--;
        if (_activeUrlTests == 0) {
          final done = _urlTestIdle;
          _urlTestIdle = null;
          if (done != null && !done.isCompleted) done.complete();
        }
      }
    });
  }

  /// Tests [tags] of [config] with the core's own url test while the service is not running: a
  /// throwaway instance on the foreground core, the same engine that connects, with no tunnel and no
  /// inbound, stopped as soon as the test ends. Every tag it answers for was proven end to end, so
  /// reality, vision, ws and grpc are tested the way the connection tests them. Empty when the core
  /// could not be asked, or another instance already runs: the caller keeps its own numbers then.
  Future<Map<String, int>> urlTestWithoutService(String config, List<String> tags) async {
    if (tags.isEmpty) return const {};
    // The throwaway instance is a start on the same engine, so it is a transition of its own: it
    // waits for a start, stop or restart in flight, and the app's next start waits for it. Asked in
    // the gap a restart opens it answers "service not ready", and the stop that closes it lands on
    // the core the app is bringing up.
    if (_cannotRunOfflineTest) {
      loggy.info("not testing without a connection: the core is busy or running");
      return const {};
    }
    if (!await core.isActiveFg()) {
      loggy.info("not testing without a connection: the foreground core is not listening");
      return const {};
    }
    return _duringTransition(() => _urlTestOnAThrowawayInstance(config, tags));
  }

  Future<Map<String, int>> _urlTestOnAThrowawayInstance(String config, List<String> tags) async {
    // Re-check inside the transition queue: a connection or pause may have run while waiting.
    if (_transitions > 1 ||
        isSwitchingOutbound ||
        _stopUnconfirmed ||
        currentState is CoreStarting ||
        currentState is CoreStarted ||
        currentState is CoreWaiting ||
        currentState is CoreNoAvailableProxies) {
      loggy.info("not testing without a connection: the core became busy while waiting");
      return const {};
    }
    if (!await core.isActiveFg()) {
      loggy.info("not testing without a connection: the foreground core is not listening");
      return const {};
    }
    final client = core.fgClient;
    final delays = <String, int>{};
    StreamSubscription<OutboundGroupList>? stream;
    var started = false;
    try {
      stream = client.outboundsInfo(Empty()).listen((list) {
        for (final group in list.items) {
          for (final item in group.items) {
            final delay = item.urlTestDelay;
            if (delay > 0 && delay < 65000) delays[item.tag] = delay;
          }
        }
      });
      final res = await client
          .start(StartRequest(configContent: config, configName: 'kaser-test', enableRawConfig: true))
          .timeout(const Duration(seconds: 20));
      // another instance already runs: leave it alone and let the caller use its own numbers
      if (res.messageType == MessageType.ALREADY_STARTED || res.messageType == MessageType.INSTANCE_NOT_STOPPED) {
        loggy.info("core is busy, no test without a connection");
        return const {};
      }
      started = true;
      await client.urlTest(UrlTestRequest(tags: tags)).timeout(const Duration(seconds: 10));
      final deadline = DateTime.now().add(const Duration(seconds: 12));
      while (DateTime.now().isBefore(deadline) && tags.any((t) => !delays.containsKey(t))) {
        await Future.delayed(const Duration(milliseconds: 250));
      }
      loggy.info("tested ${delays.length} of ${tags.length} configs on the core itself");
      return {...delays};
    } catch (e) {
      loggy.warning("test without a connection failed: $e");
      return const {};
    } finally {
      await stream?.cancel();
      // Only the instance this call started, and only while the app's own core is not the one up: a
      // stop sent here after the app started a connection cancels that start.
      final appRunning =
          currentState is CoreStarting ||
          currentState is CoreStarted ||
          currentState is CoreWaiting ||
          currentState is CoreNoAvailableProxies;
      if (started && !appRunning) {
        try {
          await client.stop(Empty()).timeout(const Duration(seconds: 5));
        } catch (e) {
          loggy.warning("could not stop the test instance: $e");
        }
      }
    }
  }

  /// Starts a deep search on [tag], a proxy whose search for a way through (WARP endpoint
  /// scanner, Psiphon CDN edge scanner) found nothing in its time (deepSearchAvailable): it
  /// searches on with no time limit and more workers, possibly for hours.
  TaskEither<String, Unit> startDeepSearch(String tag) {
    return TaskEither(() async {
      loggy.debug("starting deep search");
      try {
        final res = await core.bgClient.startDeepSearch(DeepSearchRequest(tag: tag));
        if (res.code != ResponseCode.OK) return left("${res.code} ${res.message}");

        return right(unit);
      } catch (e) {
        loggy.error("error starting deep search: $e");
        rethrow;
      }
    });
  }

  /// Measures the upload ([download] false) or download speed of [tag], a proxy or each proxy of a
  /// group, moving [bytes] through each; the speeds come with the proxies (upload_speed,
  /// download_speed). No tag: the proxy the selection uses.
  /// Forgets every speed test result, of this run and the earlier ones the core kept.
  TaskEither<String, Unit> clearSpeedTests() {
    return TaskEither(() async {
      final res = await core.bgClient.clearSpeedTests(Empty());
      if (res.code != ResponseCode.OK) return left("${res.code} ${res.message}");
      return right(unit);
    });
  }

  TaskEither<String, Unit> speedTest(String tag, int bytes, {required bool download}) {
    return TaskEither(() async {
      try {
        final request = SpeedTestRequest(tag: tag, size: Int64(bytes));
        final res = await (download ? core.bgClient.downloadTest(request) : core.bgClient.uploadTest(request));
        if (res.code != ResponseCode.OK) return left("${res.code} ${res.message}");
        return right(unit);
      } catch (e) {
        loggy.error("error in speed test: $e");
        rethrow;
      }
    });
  }

  // The 300-message buffer and its BehaviorSubject are gone. They existed so
  // the logs page could show history when it opened, and only ever held the
  // engine's lines. The in-memory ring in core/logger does that for every
  // category, so the page reads it instead.

  // TaskEither<String, WarpResponse> generateWarpConfig({
  //   required String licenseKey,
  //   required String previousAccountId,
  //   required String previousAccessToken,
  // }) {
  //   return TaskEither(() async {
  //     loggy.debug("generating warp config");
  //     final warpConfig = await core.fgClient.generateWarpConfig(
  //       GenerateWarpConfigRequest(
  //         licenseKey: licenseKey,
  //         accountId: previousAccountId,
  //         accessToken: previousAccessToken,
  //       ),
  //     );
  //     // if (warpConfig.code != ResponseCode.OK) return left("${warpConfig.code} ${warpConfig.message}");
  //     final WarpResponse warp = (
  //       log: warpConfig.log,
  //       accountId: warpConfig.account.accountId,
  //       accessToken: warpConfig.account.accessToken,
  //       wireguardConfig: jsonEncode(warpConfig.config.toProto3Json()),
  //     );
  //     return right(warp);
  //   });
  // }

  Stream<CoreStatus> watchStatus() async* {
    await startListeningStatus("bg", core.bgClient);
    yield* statusController.stream;
    // .endWith(const CoreStatus.stopped());
  }

  Future<void> startListeningStatus(String key, CoreClient cc) async {
    if (core.managedStatus != null) {
      if (subscriptions.containsKey('managedStatus')) return;
      subscriptions['managedStatus'] = core.managedStatus!.listen((status) {
        final wasStarted = _platformStatus is CoreStarted;
        _platformStatus = status;
        if (status is CoreStarted) {
          // The platform knows only that its service is up; the core is starting until it says
          // otherwise, then waiting for a ping, and so on. The core reports a state when it
          // changes, so a stream that was open across a gap in the platform's status (the app
          // coming back to the foreground re-reads the VPN) has nothing to tell: a new one
          // answers with the state at once.
          if (!wasStarted) {
            _stopFollowingCore();
            _coreFailure = null;
          }
          _followCoreWhilePlatformStarted();
          status = _coreReported ?? const CoreStatus.starting();
        } else {
          _coreReported = null;
          _stopFollowingCore();
          // the service stopped because the core failed: the failure is why, not a plain stop
          if (_coreFailure case final failure? when status is CoreStopped && status.alert == null) {
            status = failure;
          }
          if (status is CoreStopped) _coreFailure = null;
        }
        statusController.add(currentState = status);
      });
      return;
    }
    final listener = ++_statusListener;
    await listenSingle<CoreStatus>(
      "${key}StatusListener",
      () => cc
          .coreInfoListener(Empty(), options: grpcOptions)
          .cancelOnUnsubscribe
          .doOnCancel(() => loggy.debug("status listener cancelled"))
          .doOnData((event) => loggy.debug("status", event))
          .doOnDone(() => loggy.debug("status stream ended"))
          // the core ending the stream means it stopped
          .endWith(CoreInfoResponse(coreState: CoreStates.STOPPED))
          // ...unless the stream belongs to a listener set up again since: its channel was closed
          // and replaced, which says nothing about the core
          .where((_) => listener == _statusListener)
          .map((event) {
            currentState = CoreStatus.fromCoreInfo(event);
            statusController.add(currentState);
            return currentState;
          }),
      // .endWith(const CoreStatus.stopped())
      onError: (error) {
        // expected when the app comes back and the old channel is closed
        loggy.debug("Stream error in ${key}StatusListener: $error");

        // currentState = const CoreStatus.stopped();
        // statusController.add(currentState);

        // startListeningStatus(key, cc);
      },
    );
  }

  /// What the platform says about the VPN it manages.
  CoreStatus _platformStatus = const CoreStatus.stopped();

  /// The last state the core reported while the platform said its service is up.
  CoreStatus? _coreReported;

  /// The core stopped with an error while the platform's service was up: it failed to start, or
  /// failed later. Reported in place of the plain stop of the service that follows.
  CoreStopped? _coreFailure;
  StreamSubscription<CoreInfoResponse>? _coreInfoSubscription;

  /// The platform reports the tunnel up; waiting and started come from the core's own status
  /// stream. It is opened again while the tunnel stays up, since the core may not listen yet, or
  /// the client may be replaced.
  void _followCoreWhilePlatformStarted() {
    if (_coreInfoSubscription != null) return;
    late final StreamSubscription<CoreInfoResponse> subscription;
    void retry() {
      // a stream that was replaced or stopped on purpose must not clear the one that replaced it
      if (!identical(_coreInfoSubscription, subscription)) return;
      _coreInfoSubscription = null;
      if (_platformStatus is CoreStarted) Future.delayed(const Duration(seconds: 1), _followCoreWhilePlatformStarted);
    }

    _coreInfoSubscription = subscription = core.bgClient
        .coreInfoListener(Empty(), options: grpcOptions)
        .cancelOnUnsubscribe
        .listen(
          (event) {
            if (_platformStatus is! CoreStarted) return;
            switch (event.coreState) {
              case CoreStates.STARTING:
                statusController.add(currentState = _coreReported = const CoreStatus.starting());
              case CoreStates.WAITING ||
                  CoreStates.STARTED ||
                  CoreStates.NO_AVAILABLE_PROXIES ||
                  CoreStates.HOT_RELOADING:
                statusController.add(currentState = _coreReported = CoreStatus.fromCoreInfo(event));
              default:
                // stopped and stopping are the platform's to report, but the platform's service
                // stays up when the core fails (a profile it can not start): the core's error is
                // the outcome, and the service, carrying nothing, is taken down
                if (CoreStatus.fromCoreInfo(event) case final CoreStopped failed when failed.alert != null) {
                  loggy.warning("core stopped with an error while its service is up: ${failed.message}");
                  _coreFailure = failed;
                  statusController.add(currentState = failed);
                  // the failure stays the status: a stop that fails too is only logged, not
                  // left as an unhandled error (reported as an app crash)
                  unawaited(
                    core.stop().then<void>(
                      (_) {},
                      onError: (Object error) => loggy.warning("stopping the service of a failed core: $error"),
                    ),
                  );
                }
            }
          },
          onError: (Object error) {
            loggy.debug("core status stream error: $error");
            retry();
          },
          onDone: retry,
        );
  }

  void _stopFollowingCore() {
    unawaited(_coreInfoSubscription?.cancel());
    _coreInfoSubscription = null;
  }

  Future<void> startListeningLogs(String key, CoreClient cc) async {
    final logLevel = ref.read(ConfigOptions.logLevel);
    final coreLogLevel = getCoreLogLevel(logLevel);
    final listenKey = "${key}LogListener";
    // In macOS proxy mode the background client is the foreground one, and on Android both
    // channels reach the one core process; a second listener only received and logged every
    // core line twice.
    if (key == "bg" && (identical(cc, core.fgClient) || core.coreSharesProcess)) {
      await stopListenSingle(listenKey);
      return;
    }
    await listenSingle<LogMessage>(listenKey, () {
      return cc.logListener(LogRequest(level: coreLogLevel), options: grpcOptions).cancelOnUnsubscribe.map((event) {
        // Handle incoming event
        // One message becomes one record. The old code split on newlines
        // first, but the engine already sends one line per message, so the
        // split only allocated a list and multiplied the work per burst.
        coreLogFor(event.type).log(getLogLevel(event.level), event.message);
        return event;
      });
    });
  }

  Future<void> stopListenSingle(String key) async {
    // Collect keys to remove first
    final keysToRemove = subscriptions.entries
        .where((entry) => entry.key.startsWith(key))
        .map((entry) => entry.key)
        .toList();

    // Cancel and remove
    for (final k in keysToRemove) {
      final sub = subscriptions[k];
      await sub?.cancel(); // cancel the subscription

      subscriptions.remove(k);
    }
  }

  Future<StreamSubscription<T>?> listenSingle<T>(
    String key,
    Stream<T> Function() stream, {
    Function(dynamic error)? onError,
  }) async {
    if (subscriptions.containsKey(key)) {
      // return subscriptions[key] as StreamSubscription<T>?;
      await stopListenSingle(key);
    }
    subscriptions[key] = null;
    late final StreamSubscription<T> subscription;
    subscriptions[key] = subscription = stream().listen(
      (event) {
        // loggy.debug(event);
      },
      // an ended stream is not listened to anymore, so the next listenSingle arms it again
      onDone: () {
        if (identical(subscriptions[key], subscription)) subscriptions.remove(key);
      },
      cancelOnError: true,
      onError: (error) {
        // a core that is not running (the VPN is off) refuses the connection, and one that stops
        // (every reconnect) closes it under the stream; neither is an error of the app
        if (isCoreGoneError(error)) {
          loggy.debug('Stream closed, the core is not reachable: ${(error as GrpcError).message}');
        } else {
          loggy.error('Stream error: $error');
        }
        onError?.call(error);
        subscriptions[key]?.cancel();
        subscriptions.remove(key);
      },
    );
    return subscriptions[key] as StreamSubscription<T>?;
  }

  /// Six engine levels onto six logging levels, nothing merged.
  ///
  /// TRACE used to have no case here and fell into the default, so trace lines
  /// arrived looking as important as info and could not be filtered out. FATAL
  /// used to collapse into error because loggy had nothing above it.
  logging.Level getLogLevel(LogLevel level) {
    return switch (level) {
      LogLevel.TRACE => logging.Level.FINEST,
      LogLevel.DEBUG => logging.Level.FINE,
      LogLevel.INFO => logging.Level.INFO,
      LogLevel.WARNING => logging.Level.WARNING,
      LogLevel.ERROR => logging.Level.SEVERE,
      LogLevel.FATAL => logging.Level.SHOUT,
      // the proto enum is a generated class, so a default is unavoidable
      _ => logging.Level.INFO,
    };
  }

  LogLevel getCoreLogLevel(config_log_level.LogLevel level) {
    return switch (level) {
      config_log_level.LogLevel.trace => LogLevel.TRACE,
      config_log_level.LogLevel.debug => LogLevel.DEBUG,
      config_log_level.LogLevel.info => LogLevel.INFO,
      config_log_level.LogLevel.warn => LogLevel.WARNING,
      config_log_level.LogLevel.error => LogLevel.ERROR,
      config_log_level.LogLevel.fatal => LogLevel.FATAL,
      config_log_level.LogLevel.panic => LogLevel.FATAL,
    };
  }

  Future<void> closeFront() async {
    if (!core.isInitialized()) {
      return;
    }
    if (!core.isSingleChannel()) {
      await stopListenSingle("fg");
      await stopListenSingle("bg");
      // Only one of the two modes matches how the channel was opened, so the
      // other one always throws. Both are attempted and the failure is logged.
      try {
        await core.fgClient.close(CloseRequest(mode: SetupMode.GRPC_NORMAL_INSECURE));
      } catch (e) {
        loggy.debug("closing fg client in insecure mode failed: $e");
      }
      try {
        await core.fgClient.close(CloseRequest(mode: SetupMode.GRPC_NORMAL));
      } catch (e) {
        loggy.debug("closing fg client in normal mode failed: $e");
      }
    }
  }

  TaskEither<String, LANIPResponse> getLANIP() {
    return TaskEither(() async {
      try {
        final response = await core.fgClient.getLANIP(Empty());
        return right(response);
      } catch (e) {
        loggy.error("failed to get LAN IP: $e");
        return left(e.toString());
      }
    });
  }
}
