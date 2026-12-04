import 'dart:convert';

import 'package:dartx/dartx.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:gap/gap.dart';
import 'package:hiddify/core/model/constants.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/features/profile/data/profile_data_providers.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/proxy/overview/proxies_overview_notifier.dart';
import 'package:hiddify/utils/custom_loggers.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// Where a tap made while the service is down is kept until it can be applied.
const _pickedTagPrefKey = "kaser.home-picked-tag";

/// One server from the profile's saved config.
class KaserNetworkItem {
  const KaserNetworkItem({
    required this.tag,
    required this.display,
    required this.type,
    required this.countries,
  });

  /// The tag exactly as the core knows it. Selection and pings key on this —
  /// never on the display name, which strips the app's §-annotations.
  final String tag;

  /// The name shown: the tag without the `§...` annotations.
  final String display;

  /// The protocol (vless, trojan, ...).
  final String type;

  /// Every flag emoji in the name: a config can carry several countries.
  final List<String> countries;
}

/// A flag emoji is one pair of regional-indicator letters.
final _flagPattern = RegExp(r'[\u{1F1E6}-\u{1F1FF}]{2}', unicode: true);

List<String> _countriesOf(String name) => [for (final m in _flagPattern.allMatches(name)) m[0]!];

/// Parses the profile's raw config into display rows.
///
/// A sing-box JSON config lists its servers in `outbounds`; groups and
/// built-ins are dropped, and so are the `§hide§` markers the app adds to
/// names it does not show elsewhere. A subscription that never became a
/// config is just one link per line: the name is the `#fragment`.
List<KaserNetworkItem> parseKaserNetworkItems(String raw) {
  KaserNetworkItem make(String tag, String type) {
    final display = tag.replaceFirst(RegExp(r'§[^]*'), '').trimRight();
    return KaserNetworkItem(tag: tag, display: display.isEmpty ? tag : display, type: type, countries: _countriesOf(display));
  }

  final trimmed = raw.trim();
  if (trimmed.startsWith('{')) {
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded case {'outbounds': final List outbounds}) {
        const builtIns = {'selector', 'urltest', 'url-test', 'direct', 'block', 'dns'};
        return [
          for (final o in outbounds)
            if (o case {'tag': final String tag, 'type': final String type})
              if (!builtIns.contains(type) && !tag.contains('§hide§')) make(tag, type),
        ];
      }
    } catch (_) {
      // fall through to link parsing
    }
  }
  return [
    for (final line in trimmed.split('\n'))
      if (line.trim() case final l when l.contains('://')) make(_linkName(l), l.split('://').first.toLowerCase()),
  ];
}

String _linkName(String link) {
  final hash = link.lastIndexOf('#');
  if (hash == -1 || hash == link.length - 1) return link;
  try {
    return Uri.decodeComponent(link.substring(hash + 1)).trim();
  } catch (_) {
    return link.substring(hash + 1).trim();
  }
}

/// Kaser: the compact network selector on the home screen, under the connect
/// button. The card shows the selected network; tapping it opens a sheet with
/// search, a Recommended tab (best pings), and a tab per country, since a
/// config's name can carry several flags.
///
/// Rows come from the active profile's saved config, so the selector is there
/// before connecting. While the service runs, the live group overlays the
/// selection and the measured pings; a tap switches through it. A tap made
/// while offline is remembered and applied when the service comes up.
class KaserNetworksList extends HookConsumerWidget with InfraLogger {
  const KaserNetworksList({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final profileId = ref.watch(activeProfileProvider.select((p) => p.value?.id));
    final liveGroup = ref.watch(proxiesOverviewNotifierProvider).value;

    final prefs = ref.watch(sharedPreferencesProvider).value;
    final picked = useState<String?>(null);
    final prefLoaded = useState(false);
    if (!prefLoaded.value && prefs != null) {
      prefLoaded.value = true;
      picked.value = prefs.getString(_pickedTagPrefKey);
    }

    final itemsAsync = useFuture(
      useMemoized(
        () async {
          final id = profileId;
          if (id == null) return const <KaserNetworkItem>[];
          final repo = await ref.read(profileRepositoryProvider.future);
          final result = await repo.getRawConfig(id).run();
          return result.fold(
            (failure) {
              loggy.warning("could not read profile config for home list", failure);
              return const <KaserNetworkItem>[];
            },
            parseKaserNetworkItems,
          );
        },
        [profileId],
      ),
    );

    final items = itemsAsync.data ?? const <KaserNetworkItem>[];

    // A tap while offline could not reach the core; apply it now that the
    // live group carries the server. Runs after the frame because changeProxy
    // writes provider state.
    useEffect(() {
      final group = liveGroup;
      final wanted = picked.value;
      if (group == null || wanted == null || group.selected == wanted) return null;
      if (!group.items.any((e) => e.tag == wanted)) return null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        ref.read(proxiesOverviewNotifierProvider.notifier).changeProxy(group.tag, wanted);
      });
      return null;
    }, [liveGroup?.selected, picked.value]);

    if (profileId == null || (itemsAsync.hasData && items.isEmpty)) {
      return const SliverToBoxAdapter(child: SizedBox.shrink());
    }

    final selectedTag = liveGroup?.selected ?? picked.value;
    final delayOf = {
      if (liveGroup != null)
        for (final item in liveGroup.items) item.tag: item.urlTestDelay,
    };
    final selected = items.where((i) => i.tag == selectedTag).firstOrNull;

    Future<void> select(KaserNetworkItem item) async {
      picked.value = item.tag;
      await prefs?.setString(_pickedTagPrefKey, item.tag);
      final group = liveGroup;
      if (group != null && group.items.any((e) => e.tag == item.tag)) {
        await ref.read(proxiesOverviewNotifierProvider.notifier).changeProxy(group.tag, item.tag);
      }
    }

    return SliverToBoxAdapter(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Card(
          margin: EdgeInsets.zero,
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => showModalBottomSheet<void>(
              context: context,
              isScrollControlled: true,
              showDragHandle: true,
              builder: (_) => KaserNetworkSheet(
                items: items,
                delayOf: delayOf,
                selectedTag: selectedTag,
                onSelect: (item) async {
                  await select(item);
                  if (context.mounted) Navigator.of(context).pop();
                },
              ),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              child: Row(
                children: [
                  Icon(Icons.public_rounded, size: 20, color: theme.colorScheme.primary),
                  const Gap(10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          selected == null ? 'اختر الشبكة' : selected.display,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                        ),
                        const Gap(2),
                        Text(
                          selected == null
                              ? '${items.length} شبكة'
                              : _subtitle(selected, delayOf[selected.tag]),
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: selected != null && ConnectionConst.isValidDelay(delayOf[selected.tag] ?? 0)
                                ? Colors.lightGreen
                                : theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Icon(Icons.unfold_more_rounded, size: 18, color: theme.colorScheme.onSurfaceVariant),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// `🇺🇸 vless · 84ms` — flags, protocol, and the ping once measured.
  static String _subtitle(KaserNetworkItem item, int? delay) {
    final flags = item.countries.isEmpty ? '' : '${item.countries.join(' ')} ';
    if (delay != null && delay > 0) {
      return ConnectionConst.isValidDelay(delay) ? '$flags${item.type} · ${delay}ms' : '$flags${item.type} · لا يستجيب';
    }
    return '$flags${item.type}';
  }
}

/// The sheet behind the selector card: search, a Recommended tab (best
/// measured pings, or the first entries before any test), an All tab, and one
/// tab per country found in the names. Rows show flags, name, protocol and
/// ping; the selected row is highlighted.
class KaserNetworkSheet extends HookConsumerWidget {
  const KaserNetworkSheet({
    super.key,
    required this.items,
    required this.delayOf,
    required this.selectedTag,
    required this.onSelect,
  });

  final List<KaserNetworkItem> items;
  final Map<String, int> delayOf;
  final String? selectedTag;
  final ValueChanged<KaserNetworkItem> onSelect;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final query = useState('');
    final tab = useState('⭐');

    final countries = <String>{
      for (final item in items) ...item.countries,
    }.toList();
    final tabs = ['⭐', 'الكل', ...countries];

    final filtered = [
      for (final item in items)
        if (query.value.isEmpty || item.display.toLowerCase().contains(query.value.toLowerCase()))
          if (tab.value == 'الكل' ||
              (tab.value == '⭐' && _isRecommended(item, items, delayOf)) ||
              (tab.value != '⭐' && tab.value != 'الكل' && item.countries.contains(tab.value)))
            item,
    ];

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.7,
      maxChildSize: 0.95,
      builder: (context, scrollController) => Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: TextField(
              autofocus: false,
              onChanged: (value) => query.value = value,
              style: theme.textTheme.labelMedium,
              cursorHeight: 14,
              decoration: InputDecoration(
                isDense: true,
                filled: true,
                fillColor: theme.colorScheme.surfaceContainerHighest,
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide.none),
                hintText: 'ابحث باسم الشبكة',
                hintStyle: theme.textTheme.labelMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                contentPadding: const EdgeInsets.only(right: 10, top: 9, bottom: 9),
                prefixIcon: Icon(Icons.search_rounded, size: 15, color: theme.colorScheme.onSurfaceVariant),
                prefixIconConstraints: const BoxConstraints(minWidth: 30),
              ),
            ),
          ),
          SizedBox(
            height: 40,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              children: [
                for (final t in tabs)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 3),
                    child: ChoiceChip(
                      label: Text(t),
                      selected: tab.value == t,
                      onSelected: (_) => tab.value = t,
                      visualDensity: VisualDensity.compact,
                    ),
                  ),
              ],
            ),
          ),
          const Divider(height: 8),
          Expanded(
            child: ListView.separated(
              controller: scrollController,
              padding: const EdgeInsets.symmetric(vertical: 4),
              itemCount: filtered.length,
              separatorBuilder: (_, _) => const Divider(height: 1, indent: 44),
              itemBuilder: (context, index) {
                final item = filtered[index];
                final selected = item.tag == selectedTag;
                final delay = delayOf[item.tag];
                return InkWell(
                  onTap: () => onSelect(item),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                    child: Row(
                      children: [
                        Icon(
                          selected ? Icons.radio_button_checked : Icons.radio_button_off,
                          size: 18,
                          color: selected ? theme.colorScheme.primary : theme.colorScheme.onSurfaceVariant,
                        ),
                        const Gap(10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                item.display,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                                ),
                              ),
                              const Gap(2),
                              Text(
                                KaserNetworksList._subtitle(item, delay),
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: delay != null && ConnectionConst.isValidDelay(delay)
                                      ? Colors.lightGreen
                                      : theme.colorScheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  /// Recommended: the ten best measured pings; before any test, the first ten.
  static bool _isRecommended(KaserNetworkItem item, List<KaserNetworkItem> items, Map<String, int> delayOf) {
    final measured = items.where((i) => ConnectionConst.isValidDelay(delayOf[i.tag] ?? 0)).toList()
      ..sort((a, b) => delayOf[a.tag]!.compareTo(delayOf[b.tag]!));
    if (measured.isNotEmpty) return measured.take(10).contains(item);
    return items.take(10).contains(item);
  }
}
