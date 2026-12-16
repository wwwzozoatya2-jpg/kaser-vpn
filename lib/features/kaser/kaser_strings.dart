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
    required this.deviceId,
    required this.copied,
    required this.connectOnBoot,
    required this.connectOnBootHint,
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
  final String deviceId;
  final String copied;
  final String connectOnBoot;
  final String connectOnBootHint;
  final Map<FamilyBlockLevel, String> familyNames;
  final Map<FamilyBlockLevel, String> familyDescriptions;

  static String _arNetworkCount(int count) => '$count شبكة';

  static String _enNetworkCount(int count) => count == 1 ? '1 server' : '$count servers';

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
    deviceId: 'معرّف جهازك',
    copied: 'اتنسخ ✓',
    connectOnBoot: 'اتصال تلقائي عند تشغيل الجهاز',
    connectOnBootHint: 'يوصل لوحده أول ما الموبايل يفتح، بدل ما تفتح التطبيق وتدوس اتصال',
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
    deviceId: 'Your device ID',
    copied: 'Copied ✓',
    connectOnBoot: 'Connect when the phone starts',
    connectOnBootHint: 'Connects by itself after a reboot, instead of opening the app and pressing connect',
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
