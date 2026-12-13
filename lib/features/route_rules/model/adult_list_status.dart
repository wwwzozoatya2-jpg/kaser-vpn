import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:hiddify/features/route_rules/model/adult_blocklist.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// What the app itself knows about the hosted adult list: whether it reached the file, and when
/// that file last changed on the host. It cannot see the core's own copy of the list, so it says
/// only this and never claims protection it cannot see.
class AdultListStatus {
  const AdultListStatus({this.checkedAt, this.changedAt, this.reached = false});

  final DateTime? checkedAt;
  final DateTime? changedAt;
  final bool reached;

  /// The list has been reached at least once, so it is the one in force.
  bool get hasList => changedAt != null;
}

const _kCheckedAt = 'kaser.adult_list_checked_at';
const _kChangedAt = 'kaser.adult_list_changed_at';
const _kEtag = 'kaser.adult_list_etag';
const _kReached = 'kaser.adult_list_reached';

/// Checks the hosted list at most once a day, with a conditional request: when nothing changed the
/// answer is a 304 and no body, so it costs a few hundred bytes and never wakes the radio for a
/// transfer. It runs when the family settings are built and does nothing the rest of the time.
final adultListStatusProvider = FutureProvider<AdultListStatus>((ref) async {
  final prefs = await SharedPreferences.getInstance();
  final now = DateTime.now();
  final checkedAt = prefs.getInt(_kCheckedAt);
  final changedAt = prefs.getInt(_kChangedAt);
  final reached = prefs.getBool(_kReached) ?? false;
  if (checkedAt != null &&
      now.difference(DateTime.fromMillisecondsSinceEpoch(checkedAt)) < const Duration(hours: 24)) {
    return AdultListStatus(
      checkedAt: DateTime.fromMillisecondsSinceEpoch(checkedAt),
      changedAt: changedAt == null ? null : DateTime.fromMillisecondsSinceEpoch(changedAt),
      reached: reached,
    );
  }

  final etag = prefs.getString(_kEtag);
  var newReached = false;
  var newChangedAt = changedAt;
  try {
    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 6),
        receiveTimeout: const Duration(seconds: 6),
        followRedirects: true,
        maxRedirects: 5,
        validateStatus: (status) => status != null && (status < 400 || status == 304),
      ),
    );
    final response = await dio.head<void>(
      kAdultListUrl,
      options: Options(headers: {if (etag != null) 'If-None-Match': etag}),
    );
    newReached = true;
    final newEtag = response.headers.value('etag');
    if (response.statusCode != 304 && newEtag != null && newEtag != etag) {
      await prefs.setString(_kEtag, newEtag);
      newChangedAt = now.millisecondsSinceEpoch;
    }
  } catch (_) {
    // offline, or the host is unreachable: the copy already on the device stays in force, and the
    // line says the check did not get through instead of pretending it did
    newReached = false;
  }
  await prefs.setInt(_kCheckedAt, now.millisecondsSinceEpoch);
  await prefs.setBool(_kReached, newReached);
  return AdultListStatus(
    checkedAt: now,
    changedAt: newChangedAt == null ? null : DateTime.fromMillisecondsSinceEpoch(newChangedAt),
    reached: newReached,
  );
});
