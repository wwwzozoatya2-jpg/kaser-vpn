import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _groupsKey = "kaser.config-groups";

/// Tab label prefix, so a group never clashes with a country tab.
const kaserGroupPrefix = '📁 ';

/// Group name -> tags of the configs in it. Kept in shared preferences.
final ValueNotifier<Map<String, List<String>>> kaserGroups = ValueNotifier(<String, List<String>>{});
bool _groupsLoaded = false;

void kaserGroupsLoad(SharedPreferences? prefs) {
  if (_groupsLoaded || prefs == null) return;
  _groupsLoaded = true;
  try {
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
bool kaserTabHasTag(Map<String, List<String>> groups, String tab, String tag) {
  if (!tab.startsWith(kaserGroupPrefix)) return false;
  return groups[tab.substring(kaserGroupPrefix.length)]?.contains(tag) ?? false;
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
