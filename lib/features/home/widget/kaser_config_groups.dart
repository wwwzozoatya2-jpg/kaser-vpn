import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hiddify/utils/custom_loggers.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _groupsKey = "kaser.config-groups";

/// Tab label prefix, so a group never clashes with a country tab.
const kaserGroupPrefix = '📁 ';

/// Group name -> tags of the configs in it. Kept in shared preferences.
final ValueNotifier<Map<String, List<String>>> kaserGroups = ValueNotifier(<String, List<String>>{});

/// Config display name -> group, as set in the panel and synced from the worker.
final ValueNotifier<Map<String, String>> kaserPanelGroups = ValueNotifier(<String, String>{});
const _panelKey = "kaser.panel-groups";
bool _groupsLoaded = false;

final _loggy = infraLogger('ConfigGroups');

/// Names already reported as having no group, so a list that redraws does not fill the log.
final _reportedMisses = <String>{};

/// How two names are compared: the panel and the app write the same name differently.
///
/// The panel's name for a config and the name the app shows come from two places, and a
/// difference that looks like nothing to a reader hid a config from its group: a doubled
/// space, a taa marbuta written as a haa, an alef with a hamza, Arabic-Indic digits where
/// the app shows Latin ones. None of that makes it a different config, so none of it
/// decides the group. Diacritics and the tatweel are dropped, the Persian letters a panel
/// may send are folded to their Arabic form, and the result is lower-cased for Latin names.
String kaserGroupNameKey(String value) {
  final buffer = StringBuffer();
  for (final rune in value.runes) {
    if (rune >= 0x064B && rune <= 0x0652) continue; // harakat
    if (rune == 0x0670 || rune == 0x0640) continue; // superscript alef, tatweel
    if (rune >= 0x0660 && rune <= 0x0669) {
      buffer.writeCharCode(0x30 + rune - 0x0660); // Arabic-Indic digits
      continue;
    }
    if (rune >= 0x06F0 && rune <= 0x06F9) {
      buffer.writeCharCode(0x30 + rune - 0x06F0); // Eastern Arabic-Indic digits
      continue;
    }
    buffer.writeCharCode(switch (rune) {
      0x0623 || 0x0625 || 0x0622 => 0x0627, // أ إ آ -> ا
      0x0649 => 0x064A, // ى -> ي
      0x0629 => 0x0647, // ة -> ه
      0x06A9 => 0x0643, // ک -> ك
      0x06CC => 0x064A, // ی -> ي
      _ => rune,
    });
  }
  return buffer.toString().replaceAll(RegExp(r'\s+'), ' ').trim().toLowerCase();
}

/// The words of a name, for matching when the panel wrote it differently: punctuation dropped and
/// the status word the panel appends ignored, so "kaser. 500 ميجا updated" and
/// "kaser 500 ميجا اتصالات" share {kaser, 500, ميجا}. The number stays, which is what keeps two
/// configs of the same service apart.
Set<String> kaserGroupTokens(String value) {
  const status = {'updated', 'update', 'new', 'جديد', 'محدث', 'محدثة', 'تم'};
  final cleaned = kaserGroupNameKey(value).replaceAll(RegExp(r'[.\-_/\\|،,()\[\]]'), ' ');
  return {
    for (final token in cleaned.split(RegExp(r'\s+')))
      if (token.isNotEmpty && !status.contains(token)) token,
  };
}

/// The panel's group for a config, by its displayed name or its tag; null when the panel
/// gave it none the app can be sure of.
///
/// Exact first, then on the compared name ([kaserGroupNameKey]), then, only when exactly
/// one group can match, on a containment match, for a panel name that kept a suffix the
/// app drops. Two groups that both could match are never resolved by guessing: a config
/// filed under the wrong group is worse than one that only shows under "الكل", so it is
/// left out and the pair is logged instead.
String? kaserPanelGroupOf(String tag, String? display) {
  final panel = kaserPanelGroups.value;
  if (panel.isEmpty) return null;
  final name = display ?? tag;
  final direct = panel[name] ?? panel[tag];
  if (direct != null && direct.isNotEmpty) return direct;

  final wanted = kaserGroupNameKey(name);
  final wantedTag = kaserGroupNameKey(tag);
  final exact = <String>{};
  for (final entry in panel.entries) {
    final key = kaserGroupNameKey(entry.key);
    if (key == wanted || key == wantedTag) exact.add(entry.value);
  }
  if (exact.length == 1) return exact.first;
  if (exact.length > 1) {
    _loggy.warning('two panel groups match "$name": $exact');
    return null;
  }

  // The panel and the app name the same config differently: a dot after the service, a status
  // word the panel appends, a word the app carries and the panel drops. Compare the words
  // themselves, the shorter name's all present in the longer one.
  final wantedWords = kaserGroupTokens(name);
  final tagWords = kaserGroupTokens(tag);
  final byWords = <String>{};
  for (final entry in panel.entries) {
    final key = kaserGroupTokens(entry.key);
    if (key.length < 2) continue;
    for (final other in [wantedWords, tagWords]) {
      if (other.length < 2) continue;
      final (small, big) = key.length <= other.length ? (key, other) : (other, key);
      if (small.length < 2) continue;
      if (small.every(big.contains)) byWords.add(entry.value);
    }
  }
  if (byWords.length == 1) return byWords.first;
  if (byWords.length > 1) {
    _loggy.warning('no single panel group for "$name" by its words: $byWords');
    return null;
  }

  final loose = <String>{};
  for (final entry in panel.entries) {
    final key = kaserGroupNameKey(entry.key);
    if (key.length < 4 || wanted.length < 4) continue;
    if (key.contains(wanted) || wanted.contains(key)) loose.add(entry.value);
  }
  if (loose.length == 1) return loose.first;
  if (loose.length > 1) {
    _loggy.warning('no single panel group for "$name": $loose');
    return null;
  }

  if (_reportedMisses.add(wanted)) {
    _loggy.info(
      'no panel group for "$name" (key "$wanted"); the worker sent '
      '${panel.length} names: ${panel.keys.map(kaserGroupNameKey).join(' | ')}',
    );
  }
  return null;
}

/// Panel groups arrive with the version check; keep the last good copy for offline.
Future<void> kaserPanelGroupsStore(Object? raw) async {
  if (raw is! Map) return;
  final next = <String, String>{
    for (final e in raw.entries)
      if (e.value is String && (e.value as String).isNotEmpty) e.key.toString(): e.value as String,
  };
  // An answer with no groups is not news: it used to wipe the saved map, and the tabs with it,
  // until the next good answer arrived.
  if (next.isEmpty && kaserPanelGroups.value.isNotEmpty) return;
  kaserPanelGroups.value = next;
  _reportedMisses.clear();
  if (next.isNotEmpty) {
    _loggy.info('panel groups: ${next.length} names, ${next.values.toSet().length} groups');
  }
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_panelKey, jsonEncode(next));
  } catch (_) {}
}

/// Group tab names: the panel's first, then the ones made on the phone.
List<String> kaserGroupNames(Map<String, List<String>> local, Map<String, String> panel) =>
    {...panel.values, ...local.keys}.toList();

/// The group [tag] sits in: the panel's name for it, else a group made on the phone; null when it is
/// in none. [display] is the name the config shows, which is what the panel's groups key on.
String? kaserGroupOf(String tag, String? display) {
  final fromPanel = kaserPanelGroupOf(tag, display);
  if (fromPanel != null && fromPanel.isNotEmpty) return fromPanel;
  for (final e in kaserGroups.value.entries) {
    if (e.value.contains(tag)) return e.key;
  }
  return null;
}

void kaserGroupsLoad(SharedPreferences? prefs) {
  if (_groupsLoaded || prefs == null) return;
  _groupsLoaded = true;
  try {
    final panelRaw = prefs.getString(_panelKey);
    if (panelRaw != null && kaserPanelGroups.value.isEmpty) {
      final p = jsonDecode(panelRaw) as Map<String, dynamic>;
      kaserPanelGroups.value = {for (final e in p.entries) e.key: e.value.toString()};
    }
    final raw = prefs.getString(_groupsKey);
    if (raw == null) return;
    final decoded = jsonDecode(raw) as Map<String, dynamic>;
    kaserGroups.value = {
      for (final e in decoded.entries) e.key: [for (final t in (e.value as List)) t.toString()],
    };
  } catch (_) {}
}

Future<void> kaserGroupsSet(SharedPreferences? prefs, Map<String, List<String>> next) async {
  kaserGroups.value = next;
  await prefs?.setString(_groupsKey, jsonEncode(next));
}

/// True when [tab] is a group tab holding [tag].
bool kaserTabHasTag(Map<String, List<String>> groups, String tab, String tag, {String? display}) {
  if (!tab.startsWith(kaserGroupPrefix)) return false;
  final name = tab.substring(kaserGroupPrefix.length);
  if (groups[name]?.contains(tag) ?? false) return true;
  final key = kaserGroupNameKey(name);
  for (final e in groups.entries) {
    if (kaserGroupNameKey(e.key) == key && e.value.contains(tag)) return true;
  }
  final panelGroup = kaserPanelGroupOf(tag, display);
  return panelGroup != null && kaserGroupNameKey(panelGroup) == key;
}

Future<void> kaserGroupsDialog(BuildContext context, SharedPreferences? prefs, String tag, String title) {
  return showDialog<void>(
    context: context,
    builder: (ctx) => _GroupsDialog(prefs: prefs, tag: tag, title: title),
  );
}

class _GroupsDialog extends HookWidget {
  const _GroupsDialog({required this.prefs, required this.tag, required this.title});

  final SharedPreferences? prefs;
  final String tag;
  final String title;

  @override
  Widget build(BuildContext context) {
    final groups = useValueListenable(kaserGroups);
    final controller = useTextEditingController();

    void add() {
      final name = controller.text.trim();
      if (name.isEmpty || groups.containsKey(name)) return;
      controller.clear();
      kaserGroupsSet(prefs, {...groups, name: [tag]});
    }

    return AlertDialog(
      title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
      content: SizedBox(
        width: double.maxFinite,
        child: ListView(
          shrinkWrap: true,
          children: [
            for (final e in groups.entries)
              CheckboxListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                value: e.value.contains(tag),
                title: Text(e.key),
                secondary: IconButton(
                  icon: const Icon(Icons.delete_outline, size: 20),
                  onPressed: () => kaserGroupsSet(prefs, {...groups}..remove(e.key)),
                ),
                onChanged: (checked) {
                  final list = [...e.value]..remove(tag);
                  if (checked ?? false) list.add(tag);
                  kaserGroupsSet(prefs, {...groups, e.key: list});
                },
              ),
            TextField(
              controller: controller,
              onSubmitted: (_) => add(),
              decoration: InputDecoration(
                hintText: 'مجموعة جديدة (مثال: راوتر اتصالات)',
                suffixIcon: IconButton(icon: const Icon(Icons.add_rounded), onPressed: add),
              ),
            ),
          ],
        ),
      ),
      actions: [TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('تم'))],
    );
  }
}
