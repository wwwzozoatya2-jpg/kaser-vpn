import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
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

/// Panel groups arrive with the version check; keep the last good copy for offline.
Future<void> kaserPanelGroupsStore(Object? raw) async {
  if (raw is! Map) return;
  final next = <String, String>{
    for (final e in raw.entries)
      if (e.value is String && (e.value as String).isNotEmpty) e.key.toString(): e.value as String,
  };
  kaserPanelGroups.value = next;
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
  final panel = kaserPanelGroups.value;
  final fromPanel = panel[display ?? tag] ?? panel[tag];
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
  final panel = kaserPanelGroups.value;
  return panel[display ?? tag] == name || panel[tag] == name;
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
