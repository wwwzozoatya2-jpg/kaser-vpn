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
