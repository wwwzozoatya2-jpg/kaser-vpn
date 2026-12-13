import 'dart:convert';
import 'dart:io';

import 'package:dartx/dartx_io.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:hiddify/core/directories/directories_provider.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/model/region.dart';
import 'package:hiddify/core/notification/in_app_notification_controller.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/core/router/dialog/dialog_notifier.dart';
import 'package:hiddify/features/route_rules/model/adult_blocklist.dart';
import 'package:hiddify/features/route_rules/model/family_block_level.dart';
import 'package:hiddify/features/settings/data/config_option_repository.dart';
import 'package:hiddify/hiddifycore/generated/v2/config/route_rule.pb.dart';
import 'package:hiddify/utils/utils.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'rules_notifier.g.dart';

const _geoUrl = 'https://raw.githubusercontent.com/hiddify/hiddify-geo/rule-set';
const _geositeUrl = 'https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set';


/// Marks the one-time family-safety migration done in [RulesNotifier.build].
const _kFamilyBlockPref = 'kaser.family_block_v1';

/// Rules the app ships with, in the order a new list starts with. They are always in the list: the user can
/// only switch and move them, and their content comes from here, so an update can change it.
enum BuiltinRule {
  bypassLan(enabledByDefault: true),
  systemDirect(enabledByDefault: false),
  // Kaser family safety: ads/malware and adult blocking ship ON, so a new install is protected
  // with no setup. The switches stay available in the rules list.
  blockAds(enabledByDefault: true),
  blockAdult(enabledByDefault: true),
  bypassRegion(enabledByDefault: true);

  const BuiltinRule({required this.enabledByDefault});

  final bool enabledByDefault;

  /// Saved as the rule's name; the list shows [present] instead.
  String get key => 'builtin:$name';

  /// The names built-in rules were saved under before, each with the rule it is now.
  static const _formerKeys = {'builtin:appleDirect': systemDirect};

  static BuiltinRule? of(Rule rule) =>
      values.where((builtin) => builtin.key == rule.name).firstOrNull ?? _formerKeys[rule.name];

  String present(Translations t, Region region) => switch (this) {
    bypassLan => t.pages.settings.routing.builtinRules.bypassLan,
    systemDirect => switch (defaultTargetPlatform) {
      TargetPlatform.iOS || TargetPlatform.macOS => t.pages.settings.routing.builtinRules.systemDirect.apple,
      TargetPlatform.windows => t.pages.settings.routing.builtinRules.systemDirect.microsoft,
      TargetPlatform.android || TargetPlatform.fuchsia => t.pages.settings.routing.builtinRules.systemDirect.android,
      TargetPlatform.linux => t.pages.settings.routing.builtinRules.systemDirect.linux,
    },
    blockAds => t.pages.settings.routing.builtinRules.blockAds,
    // hardcoded like the Kaser card: the slang files have no key for it and the app is Arabic-first
    blockAdult => 'حظر المواقع الإباحية',
    bypassRegion => t.pages.settings.routing.builtinRules.bypassRegion(region: region.presentName(t)),
  };

  Rule get rule => switch (this) {
    bypassLan => Rule(
      outbound: Outbound.direct,
      // the ranges sing-box treats as private (ip_is_private)
      ipCidrs: [
        '10.0.0.0/8',
        '172.16.0.0/12',
        '192.168.0.0/16',
        '127.0.0.0/8',
        '169.254.0.0/16',
        '224.0.0.0/4',
        '0.0.0.0/32',
        'fc00::/7',
        'fe80::/10',
        '::1/128',
        'ff00::/8',
        '::/128',
      ],
    ),
    // The system's own services (updates, app store, push, cloud sync) are not filtered and move a lot of
    // data, so they go direct instead of through the proxy. The rule set carries the full list; the suffixes
    // cover the main services until it is downloaded, and if it never is.
    systemDirect => switch (defaultTargetPlatform) {
      TargetPlatform.iOS || TargetPlatform.macOS => Rule(
        outbound: Outbound.direct,
        ruleSets: ['$_geositeUrl/geosite-apple.srs'],
        domainSuffixes: [
          'apple.com',
          'icloud.com',
          'icloud-content.com',
          'apple-dns.net',
          'cdn-apple.com',
          'mzstatic.com',
          'aaplimg.com',
          'itunes.com',
          'apple-cloudkit.com',
          'apple-mapkit.com',
          'testflight.apple.com',
        ],
      ),
      TargetPlatform.windows => Rule(
        outbound: Outbound.direct,
        ruleSets: ['$_geositeUrl/geosite-microsoft.srs'],
        domainSuffixes: [
          'microsoft.com',
          'windows.com',
          'windows.net',
          'windowsupdate.com',
          'msftconnecttest.com',
          'msftncsi.com',
          'live.com',
          'office.com',
          'office.net',
          'microsoftonline.com',
          'onedrive.com',
          'msedge.net',
        ],
      ),
      // Google Play is left out: it refuses some countries' addresses, so it only works through the proxy there.
      TargetPlatform.android || TargetPlatform.fuchsia => Rule(
        outbound: Outbound.direct,
        ruleSets: ['$_geositeUrl/geosite-android.srs', '$_geositeUrl/geosite-googlefcm.srs'],
        domainSuffixes: ['android.com', 'mtalk.google.com'],
      ),
      TargetPlatform.linux => Rule(
        outbound: Outbound.direct,
        ruleSets: [
          '$_geositeUrl/geosite-ubuntu.srs',
          '$_geositeUrl/geosite-debian.srs',
          '$_geositeUrl/geosite-fedora.srs',
          '$_geositeUrl/geosite-archlinux.srs',
        ],
        domainSuffixes: [
          'ubuntu.com',
          'debian.org',
          'fedoraproject.org',
          'archlinux.org',
          'flathub.org',
          'snapcraft.io',
        ],
      ),
    },
    // Kaser: the medium level's form, a moderate ad list, so sites rarely complain
    // about an ad blocker; the full list is the high level's (see ruleAtLevel)
    blockAds => Rule(
      outbound: Outbound.block,
      ruleSets: [
        '$_geositeUrl/geosite-category-ads.srs',
        '$_geoUrl/block/geosite-malware.srs',
        '$_geoUrl/block/geosite-phishing.srs',
        '$_geoUrl/block/geosite-cryptominers.srs',
        '$_geoUrl/block/geoip-malware.srs',
        '$_geoUrl/block/geoip-phishing.srs',
      ],
    ),
    // Kaser: three layers in one rule. The seed and the keywords are inline, so they block on a
    // first launch and with no connection; the two hosted lists are refreshed by the core.
    blockAdult => Rule(
      outbound: Outbound.block,
      domainSuffixes: kAdultSeedSuffixes,
      domainKeywords: kAdultKeywords,
      ruleSets: [kAdultListUrl, kAdultExactListUrl],
    ),
    bypassRegion => Rule(
      outbound: Outbound.direct,
      ruleSets: ['$_geoUrl/country/geosite-{region}.srs', '$_geoUrl/country/geoip-{region}.srs'],
    ),
  }..name = key;

  /// The rule's content at a family protection level: medium is the constant form;
  /// high widens the ad list to the full one and adds a second adult list. Off and
  /// low keep the medium content; the level switches the rules instead.
  Rule ruleAtLevel(FamilyBlockLevel level) {
    if (level != FamilyBlockLevel.high) return rule;
    return switch (this) {
      blockAds => Rule(
        outbound: Outbound.block,
        ruleSets: [
          '$_geoUrl/block/geosite-category-ads-all.srs',
          '$_geoUrl/block/geosite-malware.srs',
          '$_geoUrl/block/geosite-phishing.srs',
          '$_geoUrl/block/geosite-cryptominers.srs',
          '$_geoUrl/block/geoip-malware.srs',
          '$_geoUrl/block/geoip-phishing.srs',
        ],
      )..name = key,
      // the hosted list already carries far more than both upstream lists together
      blockAdult => rule,
      _ => rule,
    };
  }
}

@riverpod
class RulesNotifier extends _$RulesNotifier with AppLogger {
  late File file;

  @override
  List<Rule> build() {
    final directories = ref.watch(appDirectoriesProvider).requireValue;
    file = File('${directories.baseDir.path}/route_rule.proto');
    // the region rule goes with Other and comes back with any other region; a list never saved is still the
    // default one, so it keeps the default order (the intro sets the region on a new install)
    ref.listen(ConfigOptions.region, (_, _) async {
      state = _withBuiltins(file.existsSync() ? state : []);
      await _updateFile();
    });
    // Kaser: the protection level switches the family rules and widens or narrows
    // their lists; the switches stay the user's between level changes
    ref.listen(ConfigOptions.familyBlockLevel, (_, level) async {
      _applyFamilyLevel(level);
      await _updateFile();
    });
    final initial = _withBuiltins(file.existsSync() ? RouteRule.fromBuffer(file.readAsBytesSync()).rules : []);
    // Kaser family safety (1.0.43): phones that saved the list while ads blocking still defaulted
    // to off are switched on once; after that the toggles are the user's again.
    final prefs = ref.read(sharedPreferencesProvider).requireValue;
    if (!(prefs.getBool(_kFamilyBlockPref) ?? false)) {
      prefs.setBool(_kFamilyBlockPref, true);
      for (final rule in initial) {
        if (rule.name == BuiltinRule.blockAds.key || rule.name == BuiltinRule.blockAdult.key) {
          rule.enabled = true;
        }
      }
      Future(() => _updateFile());
    }
    return initial;
  }

  /// Every built-in rule once, with the app's content and the user's switch and place; the ones missing go
  /// first, as in a new list. The region rule does nothing while the region is Other, so it's left out then.
  List<Rule> _withBuiltins(List<Rule> saved) {
    final region = ref.read(ConfigOptions.region);
    final familyLevel = ref.read(ConfigOptions.familyBlockLevel);
    // the built-ins the list needs, in their own order; each one found in the saved list is crossed off
    final missing = {
      for (final builtin in BuiltinRule.values)
        if (builtin != BuiltinRule.bypassRegion || region != Region.other) builtin,
    };
    final rules = <Rule>[];
    for (final rule in saved) {
      final builtin = BuiltinRule.of(rule);
      if (builtin == null) {
        rules.add(rule);
      } else if (missing.remove(builtin)) {
        // the adult block is never off, whatever a list saved before this build says
        rules.add(builtin.ruleAtLevel(familyLevel)..enabled = builtin == BuiltinRule.blockAdult || rule.enabled);
      }
    }
    final ordered = _updateListOrder([
      for (final builtin in missing) builtin.ruleAtLevel(familyLevel)..enabled = _defaultEnabled(builtin, familyLevel),
      ...rules,
    ]);
    // Kaser: the adult block is checked first, whatever position a saved list gave it, so no rule
    // the user placed above it can win over it
    return _updateListOrder([
      ...ordered.where((rule) => BuiltinRule.of(rule) == BuiltinRule.blockAdult),
      ...ordered.where((rule) => BuiltinRule.of(rule) != BuiltinRule.blockAdult),
    ]);
  }

  /// The switch a missing built-in starts with. Adult sites are blocked at every level, so only the
  /// ad rule follows the level.
  bool _defaultEnabled(BuiltinRule builtin, FamilyBlockLevel level) {
    if (builtin == BuiltinRule.blockAds) return level == FamilyBlockLevel.medium || level == FamilyBlockLevel.high;
    if (builtin == BuiltinRule.blockAdult) return true;
    return builtin.enabledByDefault;
  }

  /// The family rules' switches and content at [level]: adult sites are always blocked, medium adds
  /// moderate ad blocking, high widens the ad list.
  void _applyFamilyLevel(FamilyBlockLevel level) {
    final adsOn = level == FamilyBlockLevel.medium || level == FamilyBlockLevel.high;
    // never off: the level only decides how much more is blocked
    const adultOn = true;
    state = [
      for (final rule in state)
        if (BuiltinRule.of(rule) == BuiltinRule.blockAds)
          BuiltinRule.blockAds.ruleAtLevel(level)
            ..enabled = adsOn
            ..listOrder = rule.listOrder
        else if (BuiltinRule.of(rule) == BuiltinRule.blockAdult)
          BuiltinRule.blockAdult.ruleAtLevel(level)
            ..enabled = adultOn
            ..listOrder = rule.listOrder
        else
          rule,
    ];
  }

  /// A new rule goes first, so it's checked before every other rule.
  Future<void> addRule(Rule rule) async {
    assert(rule.hasName() && rule.hasOutbound());
    rule.enabled = true;
    state = _updateListOrder([rule, ...state]);
    await _updateFile();
  }

  /// A copy of a rule, placed right after the original and open to any change: the way to tailor a
  /// built-in rule, which itself cannot be edited. Returns the copy's list order.
  Future<int> duplicateRule(int listOrder) async {
    final current = state;
    final index = current.indexWhere((element) => element.listOrder == listOrder);
    if (index == -1) return listOrder;
    final source = current[index];
    final builtin = BuiltinRule.of(source);
    final copy = source.deepCopy()
      ..name = builtin == null ? '${source.name} (2)' : builtin.name
      ..enabled = false;
    state = _updateListOrder([...current.sublist(0, index + 1), copy, ...current.sublist(index + 1)]);
    await _updateFile();
    return index + 1;
  }

  Future<void> updateRule(Rule rule) async {
    final current = state;
    final index = current.indexWhere((element) => element.listOrder == rule.listOrder);
    if (index == -1) return;
    current[index] = rule;
    state = current.toList();
    await _updateFile();
  }

  Future<void> deleteRule(int listOrder) async {
    final current = state;
    state = _updateListOrder(current.where((element) => element.listOrder != listOrder).toList());
    await _updateFile();
  }

  Future<void> reorder(int oldIndex, int newIndex) async {
    final current = state;
    final rule = current.removeAt(oldIndex);
    current.insert(oldIndex < newIndex ? newIndex - 1 : newIndex, rule);
    state = _updateListOrder(current).toList();
    await _updateFile();
  }

  Future<void> updateEnabled(bool enabled, int listOrder) async {
    final current = state;
    current.firstWhere((rule) => rule.listOrder == listOrder).enabled = enabled;
    state = current.toList();
    await _updateFile();
  }

  //export Clipboard
  Future<bool> exportJsonToClipboard() async {
    final t = ref.read(translationsProvider).requireValue;
    try {
      final routeRules = RouteRule(rules: state);
      final base64Data = base64.encode(utf8.encode(jsonEncode(routeRules.writeToJson())));
      await Clipboard.setData(ClipboardData(text: 'hiddify:///settings/routing-options?routeRule=$base64Data'));
      ref.read(inAppNotificationControllerProvider).showSuccessToast(t.common.msg.export.clipboard.success);
      return true;
    } on PlatformException {
      ref.read(inAppNotificationControllerProvider).showInfoToast(t.common.msg.export.clipboard.contentTooLarge);
      return false;
    } catch (e, st) {
      loggy.warning("error exporting route rules to clipboard", e, st);
      ref.read(inAppNotificationControllerProvider).showErrorToast(t.common.msg.export.clipboard.failure);
      return false;
    }
  }

  //import clipboard
  Future<bool> importRulesFromClipboard() async {
    final t = ref.read(translationsProvider).requireValue;
    try {
      final clipboardData = await Clipboard.getData(Clipboard.kTextPlain).then((value) => value?.text);
      if (clipboardData == null) return false;
      final encodedBase64 = Uri.parse(clipboardData).queryParameters['routeRule'];
      if (encodedBase64 == null) return false;
      return await importRules(encodedBase64);
    } catch (e, st) {
      loggy.warning("error importing route rules from clipboard", e, st);
      ref.read(inAppNotificationControllerProvider).showErrorToast(t.common.msg.import.failure);
      return false;
    }
  }

  //import deep link
  Future<bool> importRulesFromDeepLink(String encodedBase64) async {
    final t = ref.read(translationsProvider).requireValue;
    try {
      final isConfirmed = await ref
          .read(dialogNotifierProvider.notifier)
          .showConfirmation(
            title: t.dialogs.confirmation.importRouteRuleByDeepLinkWarning.title,
            message: t.dialogs.confirmation.importRouteRuleByDeepLinkWarning.message,
          );
      if (isConfirmed) {
        return await importRules(encodedBase64);
      }
      return false;
    } catch (e, st) {
      loggy.warning("error importing route rules from deep link", e, st);
      ref.read(inAppNotificationControllerProvider).showErrorToast(t.common.msg.import.failure);
      return false;
    }
  }

  //import
  Future<bool> importRules(String encodedBase64) async {
    final t = ref.read(translationsProvider).requireValue;
    final base64Content = base64.decode(encodedBase64);
    final routeRules = RouteRule.fromJson(jsonDecode(utf8.decode(base64Content)) as String);
    state = _withBuiltins(routeRules.rules);
    await _updateFile();
    ref.read(inAppNotificationControllerProvider).showSuccessToast(t.common.msg.import.success);
    return true;
  }

  //export JSON
  Future<bool> saveRulesAsJsonFile() async {
    final t = ref.read(translationsProvider).requireValue;
    try {
      final bytes = utf8.encode(RouteRule(rules: state).writeToJson());
      final outputFile = await FilePicker.platform.saveFile(
        fileName: 'route_rules.json',
        type: FileType.custom,
        allowedExtensions: ['json'],
        bytes: bytes,
      );
      if (outputFile == null) return false;
      if (PlatformUtils.isDesktop) {
        final file = File(outputFile);
        if (file.extension != '.json') return false;
        if (!await file.exists()) await file.parent.create(recursive: true);
        await file.writeAsBytes(bytes);
      }
      ref.read(inAppNotificationControllerProvider).showSuccessToast(t.common.msg.export.file.success);
      return true;
    } catch (e, st) {
      loggy.warning("error exporting route rules to json file", e, st);
      ref.read(inAppNotificationControllerProvider).showErrorToast(t.common.msg.export.file.failure);
      return false;
    }
  }

  //import JSON
  Future<bool> importRulesFromJsonFile() async {
    final t = ref.read(translationsProvider).requireValue;
    try {
      final result = await FilePicker.platform.pickFiles(type: FileType.custom, allowedExtensions: ['json']);
      if (result == null) return false;
      final file = File(result.files.single.path!);
      if (!await file.exists()) return false;
      final bytes = await file.readAsBytes();
      final routeRules = RouteRule.fromJson(utf8.decode(bytes));
      state = _withBuiltins(routeRules.rules);
      await _updateFile();
      ref.read(inAppNotificationControllerProvider).showSuccessToast(t.common.msg.import.success);
      return true;
    } catch (e, st) {
      loggy.warning("error importing route rules from json file", e, st);
      ref.read(inAppNotificationControllerProvider).showErrorToast(t.common.msg.import.failure);
      return false;
    }
  }

  Future<void> resetRules() async {
    if (await file.exists()) {
      await file.delete(recursive: true);
      state = _withBuiltins([]);
    }
  }

  /// The list is always in its order: every change renumbers it or keeps each rule's place.
  Future<void> _updateFile() async {
    await file.parent.create(recursive: true);
    await file.writeAsBytes(RouteRule(rules: state).writeToBuffer());
  }

  List<Rule> _updateListOrder(List<Rule> rules) {
    for (var i = 0; i < rules.length; i++) {
      rules[i].listOrder = i;
    }
    return rules;
  }
}
