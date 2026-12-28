import 'package:flutter/widgets.dart';
import 'package:hiddify/features/route_rules/model/family_block_level.dart';

/// Kaser: the app's own words, in the language the app is running in.
///
/// The Kaser screens were written in Arabic only. On an English phone that put Arabic tiles next
/// to English ones on the same screen, which is what the redesign asked to stop. Both languages
/// live here and are chosen by the active locale, so a screen is never half Arabic and half
/// English. Anything that already comes from the app's own translations is not repeated here.
class KaserStrings {
  const KaserStrings({
    required this.downloadNow,
    required this.uploadNow,
    required this.totalDownload,
    required this.totalUpload,
    required this.chooseNetwork,
    required this.allServers,
    required this.searchServers,
    required this.networkCount,
    required this.notResponding,
    required this.connectedFor,
    required this.familyProtection,
    required this.familyProtectionHint,
    required this.deviceId,
    required this.deviceIdHint,
    required this.deviceIdShare,
    required this.copy,
    required this.share,
    required this.copied,
    required this.pingLegend,
    required this.fastest,
    required this.newGroupHint,
    required this.done,
    required this.connectOnBoot,
    required this.connectOnBootHint,
    required this.alwaysOnVpnTitle,
    required this.alwaysOnVpnHint,
    required this.batteryOptTitle,
    required this.batteryOptHint,
    required this.refreshSuccess,
    required this.refreshFailed,
    required this.refreshTimeoutOrNetwork,
    required this.refreshForbidden403,
    required this.refreshCoreOrSaveError,
    required this.errDns,
    required this.errTlsCert,
    required this.errTlsReset,
    required this.errTimeout,
    required this.errClockSkew,
    required this.errRateLimit,
    required this.errServerHttp,
    required this.errDecrypt,
    required this.errBadEnvelope,
    required this.errSave,
    required this.loadServers,
    required this.loadServersHint,
    required this.regRegistering,
    required this.regPending,
    required this.regApproved,
    required this.regRetry,
    required this.regErrTlsClock,
    required this.regErrOffline,
    required this.regErrTimeout,
    required this.regErrRateLimit,
    required this.regErrServer,
    required this.regErrStatus,
    required this.switchToFastestNamed,
    required this.switchedToFastest,
    required this.switchNotReady,
    required this.switchFailed,
    required this.familyNames,
    required this.familyDescriptions,
  });

  final String downloadNow;
  final String uploadNow;
  final String totalDownload;
  final String totalUpload;
  final String chooseNetwork;
  final String allServers;
  final String searchServers;

  /// "3 servers": one function, so a language can put the number where it belongs.
  final String Function(int count) networkCount;
  final String notResponding;
  final String connectedFor;
  final String familyProtection;
  final String familyProtectionHint;
  final String deviceId;
  final String deviceIdHint;
  final String Function(String id) deviceIdShare;
  final String copy;
  final String share;
  final String copied;
  final String pingLegend;
  final String fastest;
  final String newGroupHint;
  final String done;
  final String connectOnBoot;
  final String connectOnBootHint;
  final String alwaysOnVpnTitle;
  final String alwaysOnVpnHint;
  final String batteryOptTitle;
  final String batteryOptHint;
  final String refreshSuccess;
  final String refreshFailed;
  final String refreshTimeoutOrNetwork;
  final String refreshForbidden403;
  final String refreshCoreOrSaveError;
  final String errDns;
  final String errTlsCert;
  final String errTlsReset;
  final String errTimeout;
  final String errClockSkew;
  final String errRateLimit;
  final String Function(int code) errServerHttp;
  final String errDecrypt;
  final String errBadEnvelope;
  final String errSave;
  final String loadServers;
  final String loadServersHint;
  final String regRegistering;
  final String regPending;
  final String regApproved;
  final String regRetry;
  final String regErrTlsClock;
  final String regErrOffline;
  final String regErrTimeout;
  final String regErrRateLimit;
  final String Function(int code) regErrServer;
  final String Function(int code) regErrStatus;
  final String Function(String name, int delayMs) switchToFastestNamed;
  final String Function(String name, int delayMs) switchedToFastest;
  final String switchNotReady;
  final String switchFailed;
  final Map<FamilyBlockLevel, String> familyNames;
  final Map<FamilyBlockLevel, String> familyDescriptions;

  static String _arNetworkCount(int count) => '$count شبكة';

  static String _enNetworkCount(int count) => count == 1 ? '1 server' : '$count servers';

  static String _arDeviceIdShare(String id) => 'معرّفي في Kaser VPN:\n$id';

  static String _enDeviceIdShare(String id) => 'My Kaser VPN device ID:\n$id';

  static String _arRegErrServer(int code) => 'خطأ في السيرفر ($code).';

  static String _enRegErrServer(int code) => 'Server error ($code).';

  static String _arRegErrStatus(int code) => 'فشل التسجيل (HTTP $code).';

  static String _enRegErrStatus(int code) => 'Registration failed (HTTP $code).';

  static String _arErrServerHttp(int code) => 'خطأ مؤقت من السيرفر ($code)';

  static String _enErrServerHttp(int code) => 'Temporary server error ($code)';

  static String _arSwitchToFastestNamed(String name, int delayMs) =>
      delayMs > 0 && delayMs < 65000 ? 'الأسرع: $name · $delayMs ms' : 'الأسرع: $name';

  static String _enSwitchToFastestNamed(String name, int delayMs) =>
      delayMs > 0 && delayMs < 65000 ? 'Fastest: $name · $delayMs ms' : 'Fastest: $name';

  static String _arSwitchedToFastest(String name, int delayMs) =>
      delayMs > 0 && delayMs < 65000 ? 'تم التبديل إلى الأسرع: $name · $delayMs ms' : 'تم التبديل إلى: $name';

  static String _enSwitchedToFastest(String name, int delayMs) =>
      delayMs > 0 && delayMs < 65000 ? 'Switched to fastest: $name · $delayMs ms' : 'Switched to: $name';

  static const ar = KaserStrings(
    downloadNow: 'تحميل الآن',
    uploadNow: 'رفع الآن',
    totalDownload: 'إجمالي التحميل',
    totalUpload: 'إجمالي الرفع',
    chooseNetwork: 'اختر الشبكة',
    allServers: 'الكل',
    searchServers: 'ابحث باسم الشبكة',
    networkCount: _arNetworkCount,
    notResponding: 'لا يستجيب',
    connectedFor: 'متصل منذ',
    familyProtection: 'حماية العائلة',
    familyProtectionHint: 'حظر الإعلانات والمواقع غير اللائقة على كل أجهزة العائلة',
    deviceId: 'معرّف جهازك',
    deviceIdHint: 'ابعت المعرّف ده للمسؤول عشان يفعّل لك الخدمة، وبعدها افتح التطبيق تاني.',
    deviceIdShare: _arDeviceIdShare,
    copy: 'نسخ',
    share: 'مشاركة',
    copied: 'اتنسخ ✓',
    pingLegend: 'الرقم من غير ~ اتقاس بطلب حقيقي جوه الاتصال. اللي جنبه ~ معناه السيرفر رد بس.',
    fastest: '⚡ الأسرع',
    newGroupHint: 'مجموعة جديدة (مثال: راوتر اتصالات)',
    done: 'تم',
    connectOnBoot: 'اتصال تلقائي عند تشغيل الجهاز',
    connectOnBootHint: 'يوصل لوحده أول ما الموبايل يفتح، بدل ما تفتح التطبيق وتدوس اتصال',
    alwaysOnVpnTitle: 'تشغيل فوري بعد إعادة التشغيل (Always-on VPN)',
    alwaysOnVpnHint: 'فعّل خيار VPN دائم التشغيل من إعدادات أندرويد لبداية فورية',
    batteryOptTitle: 'استثناء من تحسين البطارية',
    batteryOptHint: 'يمنع النظام من تأخير أو إيقاف التشغيل التلقائي',
    refreshSuccess: 'تم تحديث السيرفرات بنجاح',
    refreshFailed: 'تعذّر تحديث السيرفرات. تأكد من الإنترنت وحاول مرة أخرى.',
    refreshTimeoutOrNetwork: 'انتهت المهلة أو تعذّر الوصول للسيرفر. تحقق من الاتصال وحاول مجدداً.',
    refreshForbidden403: 'الجهاز غير مفعّل أو تم رفض الطلب (403).',
    refreshCoreOrSaveError: 'تعذّر حفظ بيانات السيرفرات — جرّب مرة أخرى',
    errDns: 'تعذّر العثور على عنوان السيرفر (DNS). تحقق من الإنترنت أو الـ DNS.',
    errTlsCert: 'فشل التحقق من شهادة الأمان. تأكد من ضبط التاريخ والوقت على الجهاز.',
    errTlsReset: 'تم قطع الاتصال الآمن أثناء المصافحة.',
    errTimeout: 'انتهت مهلة الاتصال بالسيرفر. حاول مرة أخرى.',
    errClockSkew: 'ساعة الجهاز غير مضبوطة. اضبط التاريخ والوقت تلقائياً وأعد المحاولة.',
    errRateLimit: 'محاولات كثيرة. انتظر قليلاً وأعد المحاولة.',
    errServerHttp: _arErrServerHttp,
    errDecrypt: 'تعذّر فك تشفير بيانات السيرفرات.',
    errBadEnvelope: 'استجابة غير صالحة من السيرفر.',
    errSave: 'تعذّر حفظ بيانات السيرفرات — جرّب مرة أخرى',
    loadServers: 'تحميل السيرفرات',
    loadServersHint: 'لم يتم تحميل السيرفرات بعد. اضغط لإعادة المحاولة.',
    regRegistering: 'جاري تسجيل الجهاز...',
    regPending: 'في انتظار تفعيل المسؤول',
    regApproved: 'مفعّل',
    regRetry: 'إعادة محاولة التسجيل',
    regErrTlsClock: 'فشل الاتصال الآمن (TLS). تأكد من ضبط التاريخ والوقت على الجهاز.',
    regErrOffline: 'تعذّر الوصول للسيرفر. تأكد من الإنترنت وأعد المحاولة.',
    regErrTimeout: 'انتهت مهلة الاتصال بالسيرفر.',
    regErrRateLimit: 'محاولات كثيرة. انتظر قليلاً وأعد المحاولة.',
    regErrServer: _arRegErrServer,
    regErrStatus: _arRegErrStatus,
    switchToFastestNamed: _arSwitchToFastestNamed,
    switchedToFastest: _arSwitchedToFastest,
    switchNotReady: 'السيرفر محفوظ وسيتم تطبيقه بمجرد جاهزية الاتصال',
    switchFailed: 'تعذّر التبديل إلى السيرفر المختار. حاول مرة أخرى.',
    familyNames: {
      FamilyBlockLevel.off: 'متوقف',
      FamilyBlockLevel.low: 'منخفض',
      FamilyBlockLevel.medium: 'متوسط',
      FamilyBlockLevel.high: 'عالي',
    },
    familyDescriptions: {
      FamilyBlockLevel.off: 'المواقع الإباحية محظورة دايمًا. ده بس بيوقف قوائم الإعلانات والمواقع الخبيثة.',
      FamilyBlockLevel.low: 'المواقع الإباحية محظورة، من غير قوائم إضافية. مش بيأثر على أي موقع آخر.',
      FamilyBlockLevel.medium: 'يحظر المواقع الإباحية والإعلانات والمواقع الخبيثة. الاختيار المناسب لمعظم الأجهزة.',
      FamilyBlockLevel.high:
          'حظر أوسع: قوائم إضافية للمواقع الإباحية وقائمة الإعلانات الكاملة، وقد يؤثر على بعض المواقع.',
    },
  );

  static const en = KaserStrings(
    downloadNow: 'Download',
    uploadNow: 'Upload',
    totalDownload: 'Total download',
    totalUpload: 'Total upload',
    chooseNetwork: 'Choose a server',
    allServers: 'All',
    searchServers: 'Search servers',
    networkCount: _enNetworkCount,
    notResponding: 'not responding',
    connectedFor: 'Connected for',
    familyProtection: 'Family protection',
    familyProtectionHint: 'Block ads and adult sites across every family device',
    deviceId: 'Your device ID',
    deviceIdHint: 'Send this ID to the admin to activate your access, then reopen the app.',
    deviceIdShare: _enDeviceIdShare,
    copy: 'Copy',
    share: 'Share',
    copied: 'Copied ✓',
    pingLegend: 'Numbers without ~ were measured by a real request through the config. Numbers with ~ mean only the server responded.',
    fastest: '⚡ Fastest',
    newGroupHint: 'New group (e.g. Home router)',
    done: 'Done',
    connectOnBoot: 'Connect when the phone starts',
    connectOnBootHint: 'Connects by itself after a reboot, instead of opening the app and pressing connect',
    alwaysOnVpnTitle: 'Instant start after reboot (Always-on VPN)',
    alwaysOnVpnHint: 'Enable "Always-on VPN" in Android settings for instant start after reboot',
    batteryOptTitle: 'Exclude from battery optimization',
    batteryOptHint: 'Prevents the OS from delaying or stopping auto-start',
    refreshSuccess: 'Servers updated successfully',
    refreshFailed: 'Could not update servers. Check internet and try again.',
    refreshTimeoutOrNetwork: 'Request timed out or server unreachable. Check your connection and retry.',
    refreshForbidden403: 'Device is not approved or request was refused (403).',
    refreshCoreOrSaveError: 'Could not save server data — please try again.',
    errDns: 'Could not resolve server address (DNS). Check internet or DNS.',
    errTlsCert: 'TLS certificate verification failed. Check device date and time.',
    errTlsReset: 'Secure connection was reset during handshake.',
    errTimeout: 'Server request timed out. Please try again.',
    errClockSkew: 'Device clock is out of sync. Enable automatic date & time and retry.',
    errRateLimit: 'Too many attempts. Please wait and retry.',
    errServerHttp: _enErrServerHttp,
    errDecrypt: 'Could not decrypt server data.',
    errBadEnvelope: 'Invalid response received from server.',
    errSave: 'Could not save server data — please try again.',
    loadServers: 'Load servers',
    loadServersHint: 'Servers have not loaded yet. Tap to retry.',
    regRegistering: 'Registering device...',
    regPending: 'Waiting for admin approval',
    regApproved: 'Approved',
    regRetry: 'Retry registration',
    regErrTlsClock: 'Secure connection (TLS) failed. Check the device date and time.',
    regErrOffline: 'Could not reach the server. Check internet and retry.',
    regErrTimeout: 'Server request timed out.',
    regErrRateLimit: 'Too many attempts. Please wait and retry.',
    regErrServer: _enRegErrServer,
    regErrStatus: _enRegErrStatus,
    switchToFastestNamed: _enSwitchToFastestNamed,
    switchedToFastest: _enSwitchedToFastest,
    switchNotReady: 'Server saved and will apply once the connection is ready',
    switchFailed: 'Could not switch to the selected server. Please try again.',
    familyNames: {
      FamilyBlockLevel.off: 'Off',
      FamilyBlockLevel.low: 'Low',
      FamilyBlockLevel.medium: 'Medium',
      FamilyBlockLevel.high: 'High',
    },
    familyDescriptions: {
      FamilyBlockLevel.off: 'Adult sites are always blocked. This only turns the ad and malware lists off.',
      FamilyBlockLevel.low: 'Adult sites are blocked, with no extra lists. Nothing else is affected.',
      FamilyBlockLevel.medium: 'Blocks adult sites, ads and malware. The right choice for most devices.',
      FamilyBlockLevel.high: 'The widest block: extra adult lists and the full ad list. It can affect some sites.',
    },
  );

  String familyName(FamilyBlockLevel level) => familyNames[level] ?? level.name;

  String familyDescription(FamilyBlockLevel level) => familyDescriptions[level] ?? '';

  static KaserStrings of(BuildContext context) => Localizations.localeOf(context).languageCode == 'ar' ? ar : en;
}
