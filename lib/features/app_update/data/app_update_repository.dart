import 'dart:async';

import 'package:fpdart/fpdart.dart';
import 'package:hiddify/core/http_client/dio_http_client.dart';
import 'package:hiddify/core/model/constants.dart';
import 'package:hiddify/core/model/environment.dart';
import 'package:hiddify/core/utils/exception_handler.dart';
import 'package:hiddify/features/app_update/data/github_release_parser.dart';
import 'package:hiddify/features/app_update/model/app_update_failure.dart';
import 'package:hiddify/features/app_update/model/remote_version_entity.dart';
import 'package:hiddify/utils/utils.dart';
import 'package:version/version.dart';

abstract interface class AppUpdateRepository {
  TaskEither<AppUpdateFailure, RemoteVersionEntity> getLatestVersion({
    bool includePreReleases = false,
    Release release = Release.general,
  });
}

class AppUpdateRepositoryImpl with ExceptionHandler, InfraLogger implements AppUpdateRepository {
  AppUpdateRepositoryImpl({required this.httpClient});

  final DioHttpClient httpClient;

  @override
  TaskEither<AppUpdateFailure, RemoteVersionEntity> getLatestVersion({
    bool includePreReleases = false,
    Release release = Release.general,
  }) {
    return exceptionHandler(() async {
      if (!release.allowCustomUpdateChecker) {
        throw Exception("custom update checkers are not supported");
      }
      final fetched = await _fetchReleases();
      if (fetched.rateLimited) return left(const AppUpdateFailure.rateLimited());
      final data = fetched.releases;
      if (data == null) {
        loggy.warning("failed to fetch latest version info");
        return left(const AppUpdateFailure.unexpected());
      }

      final releases = [
        for (final json in data)
          if (GithubReleaseParser.parse((json as Map).cast<String, dynamic>()) case final parsed?)
            if (includePreReleases || !parsed.preRelease) parsed,
      ];
      if (releases.isEmpty) return left(const AppUpdateFailure.unexpected());
      // the newest by version, not by the order GitHub lists them in
      final latest = releases.reduce((a, b) => _version(b) > _version(a) ? b : a);
      return right(latest);
    }, AppUpdateFailure.unexpected);
  }

  /// How long one attempt may take. Two of them, and the check still ends inside the window the
  /// About screen waits for.
  static const attemptDeadline = Duration(seconds: 8);

  String? _etag;
  List<dynamic>? _lastReleases;

  /// The release feed: through the tunnel first, because on a phone with no data allowance the
  /// tunnel is the only route there is, then straight out once.
  ///
  /// The second attempt exists because of a hang the first one cannot be rescued from: dart:io
  /// only moves to the next proxy in the list when connecting to the proxy *fails*. A proxy that
  /// accepts the connection and then never answers (the core holding a CONNECT open while its own
  /// dial or DNS hangs) parks the request with no timer at all: dio's connect timeout covers the
  /// socket to the proxy, which succeeds, and its receive timeout only starts once a response
  /// begins, which never happens. So each attempt gets its own deadline here.
  Future<({List<dynamic>? releases, bool rateLimited})> _fetchReleases() async {
    var rateLimited = false;
    for (final directOnly in const [false, true]) {
      final route = directOnly ? "direct" : "tunnel";
      try {
        final response = await httpClient
            .get<List>(
              Constants.githubReleasesApiUrl,
              directOnly: directOnly,
              // a repeat check inside GitHub's window answers 304 instead of the whole list
              headers: {if (_etag != null) 'If-None-Match': _etag!},
            )
            .timeout(attemptDeadline);
        if (response.statusCode == 403) {
          loggy.warning("update check [$route]: rate limited by GitHub");
          rateLimited = true;
          continue;
        }
        if (response.statusCode == 304 && _lastReleases != null) {
          loggy.info("update check [$route]: not modified");
          return (releases: _lastReleases, rateLimited: false);
        }
        if (response.statusCode == 200 && response.data != null) {
          _etag = response.headers.value('etag');
          _lastReleases = response.data!.cast();
          loggy.info("update check [$route]: ${_lastReleases!.length} releases");
          return (releases: _lastReleases, rateLimited: false);
        }
        loggy.warning("update check [$route]: HTTP ${response.statusCode}");
      } on TimeoutException {
        loggy.warning("update check [$route]: no answer in ${attemptDeadline.inSeconds}s");
      } catch (error) {
        loggy.warning("update check [$route] failed", error);
      }
    }
    return (releases: null, rateLimited: rateLimited);
  }

  static Version _version(RemoteVersionEntity release) => Version.parse(release.version);
}
