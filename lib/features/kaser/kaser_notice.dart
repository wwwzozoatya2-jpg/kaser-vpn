import 'dart:io';

import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _kLastNoticeIdKey = 'kaser_last_notice_id';
const _kNotifyChannel = MethodChannel('kaser.vpn/notify');

/// Displays a one-time Android system notification for a broadcast notice returned by `/v`.
/// Uses a dedicated high-importance notification channel distinct from the VPN foreground status.
Future<void> kaserHandleNotice(Object? rawNotice) async {
  if (rawNotice is! Map) return;
  final rawId = rawNotice['id'];
  final id = rawId is num ? rawId.toInt() : int.tryParse(rawId?.toString() ?? '');
  if (id == null || id <= 0) return;

  final title = (rawNotice['title'] ?? '').toString().trim();
  final body = (rawNotice['body'] ?? '').toString().trim();
  if (title.isEmpty && body.isEmpty) return;

  final rawUrl = (rawNotice['url'] ?? '').toString().trim();
  final url = rawUrl.startsWith('https://') ? rawUrl : '';

  try {
    final prefs = await SharedPreferences.getInstance();
    final lastSeenId = prefs.getInt(_kLastNoticeIdKey) ?? 0;
    if (id <= lastSeenId) return;

    if (Platform.isAndroid) {
      await _kNotifyChannel.invokeMethod<void>('showNotice', <String, Object>{
        'id': id,
        'title': title,
        'body': body,
        'url': url,
      });
    }
    await prefs.setInt(_kLastNoticeIdKey, id);
  } catch (_) {
    // Notification denied, unsupported platform, or channel error — never disrupt polling.
  }
}
