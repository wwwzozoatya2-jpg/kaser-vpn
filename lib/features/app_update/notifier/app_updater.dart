import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:math' show min;

import 'package:crypto/crypto.dart';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:grpc/grpc.dart';
import 'package:hiddify/core/app_info/app_info_provider.dart';
import 'package:hiddify/core/http_client/http_client_provider.dart';
import 'package:hiddify/core/preferences/general_preferences.dart';
import 'package:hiddify/features/app_update/model/install_kind.dart';
import 'package:hiddify/features/app_update/model/remote_version_entity.dart';
import 'package:hiddify/features/settings/data/config_option_repository.dart';
import 'package:hiddify/features/window/notifier/window_notifier.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcommon/common.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';
import 'package:hiddify/hiddifycore/hiddify_core_service_provider.dart';
import 'package:hiddify/singbox/model/core_status.dart';
import 'package:hiddify/utils/utils.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'app_updater.g.dart';

/// How this copy of the app was installed (InstallKind.detect).
@Riverpod(keepAlive: true)
InstallKind installKind(Ref ref) => InstallKind.detect(ref.watch(appInfoProvider).requireValue.release);

/// Removes the update files a past download left in the cache (Android), once the update they
/// carried is installed or abandoned: the app runs again, so the installer is done with them.
/// The folder the updater downloads into: Android's cache directory, which the system installer
/// reads the APK from (res/xml/update_paths.xml).
Future<Directory> updatesDirectory() async => Directory(p.join((await getTemporaryDirectory()).path, 'updates'));

/// What the app keeps on disk, split the way the settings entry shows it.
typedef StorageBreakdown = ({int updateFiles, int coreLog, int other});

Future<int> _sizeOf(Iterable<FileSystemEntity> entities) async {
  var total = 0;
  for (final entity in entities) {
    try {
      if (entity is File) {
        total += await entity.length();
      } else if (entity is Directory) {
        total += await _sizeOf(await entity.list(recursive: true, followLinks: false).toList());
      }
    } catch (_) {
      // a file that vanished or can not be read is not counted
    }
  }
  return total;
}

/// The update files, the core's log (with its one rotated file) and everything else the app keeps.
Future<StorageBreakdown> readStorageBreakdown(Directory workingDir) async {
  var updateFiles = 0;
  try {
    final updates = await updatesDirectory();
    if (updates.existsSync()) updateFiles = await _sizeOf([updates]);
  } catch (_) {}
  var coreLog = 0;
  for (final name in ['data/box.log', 'data/box.log.1']) {
    try {
      final file = File(p.join(workingDir.path, name));
      if (file.existsSync()) coreLog += await file.length();
    } catch (_) {}
  }
  var total = 0;
  try {
    if (workingDir.existsSync()) total = await _sizeOf([workingDir]);
  } catch (_) {}
  final other = total - coreLog;
  return (updateFiles: updateFiles, coreLog: coreLog, other: other < 0 ? 0 : other);
}

Future<void> deleteDownloadedUpdates() async {
  try {
    final directory = Directory(p.join((await getTemporaryDirectory()).path, 'updates'));
    if (directory.existsSync()) await directory.delete(recursive: true);
  } catch (_) {
    // a file that stays is only wasted space
  }
}

/// Where an update stands once the user asked for it.
sealed class AppUpdaterState {
  const AppUpdaterState();
}

class AppUpdaterIdle extends AppUpdaterState {
  const AppUpdaterIdle();
}

/// Which way the current download attempt goes: through the running tunnel's local port, so the
/// update rides the connection he is paying for, or straight out when that port is closed.
enum UpdateRoute { connection, direct, unavailable }

typedef _DownloadRoute = ({UpdateRoute kind, int? port, String? password});

/// [progress] from 0 to 1; null while the size is not known yet. [route] and [port] say which way
/// the attempt in flight is going, so the dialog can show it instead of leaving him to guess.
class AppUpdaterDownloading extends AppUpdaterState {
  const AppUpdaterDownloading(
    this.progress, {
    this.route,
    this.port,
    this.localPortClosed = false,
    this.fellBack = false,
  });
  final double? progress;
  final UpdateRoute? route;
  final int? port;

  /// Nothing listens on [port]: in VPN mode the core does not open a local port unless the
  /// local-proxy-in-vpn setting is on, so there is no tunnel route to take.
  final bool localPortClosed;

  /// The attempt before this one went through the connection and failed, so this one is direct.
  final bool fellBack;
}

/// The tunnel is active but has no verified download route. No direct request was made.
class AppUpdaterNoTunnelRoute extends AppUpdaterState {
  const AppUpdaterNoTunnelRoute(this.apkUrl);
  final String apkUrl;
}

class _NoTunnelRoute implements Exception {
  const _NoTunnelRoute();
}

/// The installer runs; on desktop the app quits for it.
class AppUpdaterInstalling extends AppUpdaterState {
  const AppUpdaterInstalling();
}

/// Android asks the user to let this app install apps first; the settings page is open. [file] is
/// the verified download, installed as soon as the user comes back with the permission.
class AppUpdaterNeedsPermission extends AppUpdaterState {
  const AppUpdaterNeedsPermission(this.file);
  final File file;
}

class AppUpdaterFailed extends AppUpdaterState {
  const AppUpdaterFailed(this.error);
  final Object error;
}

/// What a route test found: where it went, how much it got and how fast, or why it failed.
typedef UpdateProbe = ({UpdateRoute route, int? port, bool localPortClosed, int bytes, Duration took, Object? error});

/// Downloads the update for this install and starts its installer: the APK for the device, the
/// Windows setup, the AppImage (which takes the running one's place), the Debian package or the
/// macOS disk image. Other installs, and a release without the file, open the release page.
@Riverpod(keepAlive: true)
class AppUpdater extends _$AppUpdater with AppLogger {
  static const _platform = MethodChannel('com.hiddify.app/platform');

  CancelToken? _cancel;
  AppLifecycleListener? _resumeListener;

  @override
  AppUpdaterState build() {
    ref.onDispose(_stopWaitingForPermission);
    return const AppUpdaterIdle();
  }

  /// Updates to [release]; false when this install can not, and the release page should open.
  Future<bool> update(RemoteVersionEntity release) async {
    if (state is AppUpdaterDownloading || state is AppUpdaterInstalling) return true;
    // the APK is already here: only the installer has to start again
    if (state case AppUpdaterNeedsPermission(:final file) when file.existsSync()) {
      await _retryInstall(file);
      return true;
    }
    final kind = ref.read(installKindProvider);
    final abis = kind == InstallKind.androidApk ? await _supportedAbis() : const <String>[];
    final asset = kind.installsItself
        ? kind.assetIn(release, abis: abis, arm64: Abi.current() == Abi.linuxArm64)
        : null;
    if (asset == null) return false;
    try {
      state = const AppUpdaterDownloading(null);
      final file = await _download(asset);
      state = const AppUpdaterInstalling();
      await _install(kind, file);
      return true;
    } on _NoTunnelRoute {
      state = AppUpdaterNoTunnelRoute(asset.url);
      return true;
    } catch (error, stackTrace) {
      if (error is DioException && CancelToken.isCancel(error)) {
        state = const AppUpdaterIdle();
        return true;
      }
      loggy.warning("could not update to ${release.version}", error, stackTrace);
      state = AppUpdaterFailed(error);
      return true;
    }
  }

  /// How much of the asset a route test fetches before it stops.
  static const probeBytes = 2 * 1024 * 1024;

  /// Fetches the first [probeBytes] of the file the update would download, through the same client and
  /// the same route choice as [update], and reports where it went and how fast. Nothing is written to
  /// disk, nothing is installed and the updater state is untouched: a route can be tested in seconds
  /// instead of a whole 65 MB file, and it proves nothing about a route the real download would not take.
  Future<UpdateProbe> probe(RemoteVersionEntity release) async {
    final client = ref.read(httpClientProvider);
    final kind = ref.read(installKindProvider);
    final abis = kind == InstallKind.androidApk ? await _supportedAbis() : const <String>[];
    final asset = kind.installsItself
        ? kind.assetIn(release, abis: abis, arm64: Abi.current() == Abi.linuxArm64)
        : null;
    if (asset == null) {
      return (
        route: UpdateRoute.direct,
        port: client.port,
        localPortClosed: false,
        bytes: 0,
        took: Duration.zero,
        error: StateError("this install has no downloadable file for the update"),
      );
    }
    final selected = await _route(attempt: 0);
    final route = selected.kind;
    if (route == UpdateRoute.unavailable) {
      return (
        route: route,
        port: selected.port,
        localPortClosed: true,
        bytes: 0,
        took: Duration.zero,
        error: const _NoTunnelRoute(),
      );
    }
    loggy.debug('update probe: ${route.name}${selected.port == null ? '' : ' :${selected.port}'}');
    final watch = Stopwatch()..start();
    var got = 0;
    try {
      final response = await _updateDio(selected).get<ResponseBody>(
        asset.url,
        options: Options(
          responseType: ResponseType.stream,
          headers: {'Range': 'bytes=0-${probeBytes - 1}'},
          validateStatus: (status) => status == 200 || status == 206,
        ),
      );
      await for (final chunk in response.data!.stream) {
        got += chunk.length;
        if (got >= probeBytes) break;
      }
    } catch (error) {
      watch.stop();
      return (route: route, port: selected.port, localPortClosed: false, bytes: got, took: watch.elapsed, error: error);
    }
    watch.stop();
    return (route: route, port: selected.port, localPortClosed: false, bytes: got, took: watch.elapsed, error: null);
  }

  void cancel() => _cancel?.cancel();

  void reset() {
    _stopWaitingForPermission();
    state = const AppUpdaterIdle();
  }

  Future<void> _retryInstall(File file) async {
    try {
      state = const AppUpdaterInstalling();
      await _install(InstallKind.androidApk, file);
    } catch (error, stackTrace) {
      loggy.warning("could not start the installer", error, stackTrace);
      state = AppUpdaterFailed(error);
    }
  }

  /// Back from the settings page with the permission given, the installer starts by itself.
  void _waitForPermission(File file) {
    _stopWaitingForPermission();
    _resumeListener = AppLifecycleListener(
      onResume: () async {
        if (state is! AppUpdaterNeedsPermission) return _stopWaitingForPermission();
        final allowed = await _platform.invokeMethod<bool>('can_install_apks').catchError((_) => false);
        if (allowed != true || state is! AppUpdaterNeedsPermission) return;
        _stopWaitingForPermission();
        await _retryInstall(file);
      },
    );
  }

  void _stopWaitingForPermission() {
    _resumeListener?.dispose();
    _resumeListener = null;
  }

  Future<File> _download(ReleaseAsset asset) async {
    final digest = asset.digest;
    if (digest == null || digest.length != 71 || !RegExp(r'^sha256:[0-9a-fA-F]{64}$').hasMatch(digest)) {
      throw StateError('${asset.name}: the release has no valid SHA-256 digest; the update was not downloaded.');
    }
    // on Android the cache, which the installer may read (res/xml/update_paths.xml)
    final directory = Directory(p.join((await getTemporaryDirectory()).path, 'updates'));
    await directory.create(recursive: true);
    final file = File(p.join(directory.path, asset.name));
    final part = File('${file.path}.part');
    // only this download may take space: other releases' APKs and abandoned parts go now
    for (final entity in directory.listSync()) {
      if (entity.path == file.path || entity.path == part.path) continue;
      try {
        await entity.delete(recursive: true);
      } catch (_) {}
    }
    if (file.existsSync()) {
      // a download the installer did not take yet, e.g. while the user gave the permission
      if (await _matches(file, asset.size, digest)) return file;
      await file.delete();
    }
    _cancel = CancelToken();
    // The download goes to a .part file that a dropped connection resumes, and only a file whose
    // size and SHA-256 match the release is moved into place for the installer.
    for (var round = 0; round < 2; round++) {
      try {
        await _fetch(asset, part);
      } catch (_) {
        // a cancelled or failed attempt leaves nothing behind to resume from by accident
        if (_cancel?.cancelError != null && part.existsSync()) await part.delete();
        rethrow;
      }
      if (_cancel?.cancelError case final cancellation?) throw cancellation;
      // Stream the artifact so verifying an AppImage/APK does not load it all into memory.
      if (await _matches(part, asset.size, digest)) {
        await part.rename(file.path);
        return file;
      }
      // a corrupt copy is thrown away and fetched once more from the start
      if (part.existsSync()) await part.delete();
    }
    throw StateError('${asset.name}: SHA-256 verification failed; the update was not installed.');
  }

  /// Android has a separate VPN service and deliberately excludes this app from its TUN.
  /// Treat an unknown or changing session as unavailable rather than bypassing it.
  Future<_DownloadRoute> _route({required int attempt}) async {
    final client = ref.read(httpClientProvider);
    if (!Platform.isAndroid) {
      final open = await client.isPortOpen('127.0.0.1', client.port);
      return open && attempt.isEven
          ? (kind: UpdateRoute.connection, port: client.port, password: client.secret)
          : (kind: UpdateRoute.direct, port: client.port, password: null);
    }
    final service = ref.read(hiddifyCoreServiceProvider);
    const unavailable = (kind: UpdateRoute.unavailable, port: null, password: null);
    final status = service.statusController.valueOrNull;
    if (status is CoreStopped) return (kind: UpdateRoute.direct, port: null, password: null);
    if (status is! CoreStarted &&
        status is! CoreWaiting &&
        status is! CoreNoAvailableProxies &&
        status is! CoreHotReloading) {
      return unavailable;
    }
    try {
      final report = await service.core.bgClient
          .coreInfoListener(Empty(), options: CallOptions(timeout: const Duration(seconds: 2)))
          .first;
      final valid =
          report.localProxyStatusSupported &&
          report.localProxyPort > 0 &&
          report.localProxyPort <= 65535 &&
          (report.coreState == CoreStates.STARTED ||
              report.coreState == CoreStates.WAITING ||
              report.coreState == CoreStates.NO_AVAILABLE_PROXIES ||
              report.coreState == CoreStates.HOT_RELOADING);
      if (!valid) return unavailable;
      final password = report.localProxyAuthRequired ? ref.read(ConfigOptions.lanSharingPassword) : null;
      if (password != null && password.isEmpty) return unavailable;
      return (kind: UpdateRoute.connection, port: report.localProxyPort, password: password);
    } catch (error) {
      loggy.debug('update core proxy status unavailable: ${error.runtimeType}');
      return unavailable;
    }
  }

  Dio _updateDio(_DownloadRoute route) {
    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 20),
        receiveTimeout: const Duration(seconds: 60),
        headers: {'User-Agent': ref.read(httpClientProvider).userAgent},
      ),
    );
    dio.httpClientAdapter = IOHttpClientAdapter(
      createHttpClient: () {
        final http = HttpClient();
        if (route.kind == UpdateRoute.connection) {
          final port = route.port!;
          const host = '127.0.0.1';
          final proxy = 'PROXY $host:$port';
          http.findProxy = (_) => Platform.isAndroid ? proxy : '$proxy; DIRECT';
          if (route.password case final password? when password.isNotEmpty) {
            http.authenticateProxy = (host, port, scheme, realm) async {
              http.addProxyCredentials(host, port, realm ?? '', HttpClientBasicCredentials('hiddify', password));
              return true;
            };
          }
        } else {
          http.findProxy = (_) => 'DIRECT';
        }
        return http;
      },
    );
    return dio;
  }

  /// Fills [part] with the asset, resuming from what it already holds after each failure, up to
  /// eight attempts with a growing pause. Throws the last error when none gets it whole.
  Future<void> _fetch(ReleaseAsset asset, File part) async {
    final total = asset.size;
    Object? lastError;
    var shown = -1.0;
    var previousViaProxy = false;
    for (var attempt = 0; attempt < 8; attempt++) {
      var have = part.existsSync() ? await part.length() : 0;
      if (total > 0 && have > total) {
        await part.delete();
        have = 0;
      }
      if (total > 0 && have == total) return;
      final selected = await _route(attempt: attempt);
      final route = selected.kind;
      if (route == UpdateRoute.unavailable) {
        loggy.debug('update: tunnel active or changing, no verified download route');
        throw const _NoTunnelRoute();
      }
      final viaProxy = route == UpdateRoute.connection;
      final fellBack = !viaProxy && previousViaProxy && attempt > 0;
      loggy.debug(
        'update attempt ${attempt + 1}: ${route.name}${selected.port == null ? '' : ' :${selected.port}'}'
        '${fellBack ? ' (fell back)' : ''}',
      );
      state = AppUpdaterDownloading(
        total > 0 ? (have / total).clamp(0.0, 1.0) : null,
        route: route,
        port: selected.port,
        fellBack: fellBack,
      );
      try {
        final response = await _updateDio(selected).get<ResponseBody>(
          asset.url,
          cancelToken: _cancel,
          options: Options(
            responseType: ResponseType.stream,
            headers: {if (have > 0) 'Range': 'bytes=$have-'},
            validateStatus: (status) => status == 200 || status == 206,
          ),
        );
        // a server that ignored the range sends the whole file again
        final resumed = response.statusCode == 206 && have > 0;
        if (!resumed) have = 0;
        final sink = part.openWrite(mode: resumed ? FileMode.append : FileMode.write);
        try {
          await for (final chunk in response.data!.stream) {
            sink.add(chunk);
            have += chunk.length;
            final progress = total > 0 ? (have / total).clamp(0.0, 1.0) : 0.0;
            if (total > 0 && progress - shown >= 0.005) {
              shown = progress;
              state = AppUpdaterDownloading(progress, route: route, port: selected.port, fellBack: fellBack);
            }
          }
        } finally {
          await sink.close();
        }
        if (total <= 0 || have >= total) return;
        lastError = Exception("${asset.name}: got $have of $total bytes");
      } on DioException catch (error) {
        if (CancelToken.isCancel(error)) rethrow;
        lastError = error;
      } on FileSystemException {
        rethrow;
      } catch (error) {
        lastError = error;
      }
      previousViaProxy = viaProxy;
      loggy.warning("update download attempt ${attempt + 1} failed", lastError);
      await Future<void>.delayed(Duration(seconds: min(2 * (attempt + 1), 10)));
    }
    throw lastError ?? Exception("${asset.name}: the download failed");
  }

  static Future<bool> _matches(File file, int size, String digest) async {
    try {
      if (size > 0 && await file.length() != size) return false;
      final actual = await sha256.bind(file.openRead()).first;
      return actual.toString() == digest.substring(7).toLowerCase();
    } on FileSystemException {
      return false;
    }
  }

  Future<void> _install(InstallKind kind, File file) async {
    switch (kind) {
      case InstallKind.androidApk:
        final started = await _platform.invokeMethod<String>('install_apk', file.path);
        if (started == 'store') throw StateError("Google Play installed this copy; it updates it.");
        if (started == 'permission') {
          state = AppUpdaterNeedsPermission(file);
          _waitForPermission(file);
        } else {
          state = const AppUpdaterIdle();
          // the installer has the file: it is 68 MB that nothing else needs
          if (ref.read(Preferences.deleteApkAfterInstall)) {
            try {
              if (file.existsSync()) await file.delete();
            } catch (_) {}
          }
        }
      case InstallKind.windowsSetup:
        // the setup closes the app itself (CloseApplications=force) and installs over it
        await Process.start(file.path, const [], mode: ProcessStartMode.detached);
        await _quit();
      case InstallKind.linuxAppImage:
        final running = Platform.environment['APPIMAGE']!;
        // next to the running AppImage, so taking its place is a rename on one file system
        final next = File('$running.new');
        await file.copy(next.path);
        await Process.run('chmod', ['755', next.path]);
        await next.rename(running);
        await Process.start(running, const [], mode: ProcessStartMode.detached);
        await _quit();
      case InstallKind.linuxDeb:
        await Process.start('xdg-open', [file.path], mode: ProcessStartMode.detached);
        state = const AppUpdaterIdle();
      case InstallKind.macOS:
        await Process.start('open', [file.path], mode: ProcessStartMode.detached);
        state = const AppUpdaterIdle();
      case InstallKind.store || InstallKind.windowsPortable || InstallKind.linuxOther:
        throw StateError("$kind does not install itself");
    }
  }

  Future<List<String>> _supportedAbis() async {
    try {
      return await _platform.invokeListMethod<String>('supported_abis') ?? const [];
    } on PlatformException {
      return const [];
    }
  }

  Future<void> _quit() => ref.read(windowNotifierProvider.notifier).exit();
}
