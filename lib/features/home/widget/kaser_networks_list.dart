import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:gap/gap.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/model/constants.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hiddify/features/profile/data/profile_data_providers.dart';
import 'package:hiddify/features/proxy/overview/proxies_overview_notifier.dart';
import 'package:hiddify/utils/custom_loggers.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// Where a tap made while the service is down is kept until it can be applied.
const _pickedTagPrefKey = "kaser.home-picked-tag";

/// One server from the profile's saved config: a name and its protocol.
class KaserNetworkItem {
  const KaserNetworkItem({required this.tag, required this.type});

  final String tag;
  final String type;
}

/// Parses the profile's raw config into display rows.
///
/// A sing-box JSON config lists its servers in `outbounds`; groups and
/// built-ins are dropped, and so are the `§hide§` markers the app adds to
/// names it does not show elsewhere. A subscription that never became a
/// config is just one link per line: the name is the `#fragment`.
List<KaserNetworkItem> parseKaserNetworkItems(String raw) {
  final trimmed = raw.trim();
  if (trimmed.startsWith('{')) {
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded case {'outbounds': final List outbounds}) {
        const builtIns = {'selector', 'urltest', 'url-test', 'direct', 'block', 'dns'};
        return [
          for (final o in outbounds)
            if (o case {'tag': final String tag, 'type': final String type})
              if (!builtIns.contains(type) && !tag.contains('§hide§'))
                KaserNetworkItem(tag: _displayTag(tag), type: type),
        ];
      }
    } catch (_) {
      // fall through to link parsing
    }
  }
  return [
    for (final line in trimmed.split('\n'))
      if (line.trim() case final l when l.contains('://'))
        KaserNetworkItem(tag: _linkName(l), type: l.split('://').first.toLowerCase()),
  ];
}

/// The name without the `§...` annotations the app stores inside tags.
String _displayTag(String tag) => tag.replaceFirst(RegExp(r'§[^]*'), '').trimRight();

String _linkName(String link) {
  final hash = link.lastIndexOf('#');
  if (hash == -1 || hash == link.length - 1) return link;
  try {
    return Uri.decodeComponent(link.substring(hash + 1)).trim();
  } catch (_) {
    return link.substring(hash + 1).trim();
  }
}

/// Kaser: the always-visible networks list on the home screen, under the
/// connect button.
///
/// Rows come from the active profile's saved config, so the list is there
/// before connecting. While the service runs, the live group overlays the
/// selection and the measured pings; a tap switches through it. A tap made
/// while offline is remembered and applied when the service comes up, so the
/// next connection uses the server the user last touched.
class KaserNetworksList extends HookConsumerWidget with InfraLogger {
  const KaserNetworksList({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final t = ref.watch(translationsProvider).requireValue;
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
    final query = useState('');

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
    final filtered = [
      for (final item in items)
        if (query.value.isEmpty || item.tag.toLowerCase().contains(query.value.toLowerCase())) item,
    ];

    Future<void> onTap(KaserNetworkItem item) async {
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
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 10, 12, 2),
                child: Row(
                  children: [
                    Icon(Icons.dns_rounded, size: 18, color: theme.colorScheme.primary),
                    const Gap(8),
                    Expanded(
                      child: Text(
                        t.pages.proxies.title,
                        style: theme.textTheme.titleSmall,
                      ),
                    ),
                    Text(
                      '${items.length}',
                      style: theme.textTheme.labelSmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              if (items.length > 6)
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
                  child: TextField(
                    onChanged: (value) => query.value = value,
                    style: theme.textTheme.labelMedium,
                    cursorHeight: 14,
                    decoration: InputDecoration(
                      isDense: true,
                      filled: true,
                      fillColor: theme.colorScheme.surfaceContainerHighest,
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide.none),
                      hintText: t.common.filter,
                      hintStyle: theme.textTheme.labelMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                      contentPadding: const EdgeInsets.only(right: 10, top: 9, bottom: 9),
                      prefixIcon: Icon(Icons.search_rounded, size: 15, color: theme.colorScheme.onSurfaceVariant),
                      prefixIconConstraints: const BoxConstraints(minWidth: 30),
                    ),
                  ),
                ),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 320),
                child: itemsAsync.hasData
                    ? ListView.separated(
                        shrinkWrap: true,
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        itemCount: filtered.length,
                        separatorBuilder: (_, _) => const Divider(height: 1, indent: 40),
                        itemBuilder: (context, index) {
                          final item = filtered[index];
                          final selected = item.tag == selectedTag;
                          final delay = delayOf[item.tag];
                          return InkWell(
                            onTap: () => onTap(item),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                              child: Row(
                                children: [
                                  Icon(
                                    selected ? Icons.check_circle_rounded : Icons.circle_outlined,
                                    size: 18,
                                    color: selected ? theme.colorScheme.primary : theme.colorScheme.outlineVariant,
                                  ),
                                  const Gap(10),
                                  Expanded(
                                    child: Text(
                                      item.tag,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: theme.textTheme.bodyMedium?.copyWith(
                                        fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                                      ),
                                    ),
                                  ),
                                  const Gap(8),
                                  Text(
                                    _subtitle(item, delay, t),
                                    style: theme.textTheme.labelSmall?.copyWith(
                                      color: delay != null && ConnectionConst.isValidDelay(delay)
                                          ? Colors.lightGreen
                                          : theme.colorScheme.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                      )
                    : const Padding(
                        padding: EdgeInsets.all(20),
                        child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// `vless · 84ms`, or just the protocol while no ping has been measured.
  String _subtitle(KaserNetworkItem item, int? delay, Translations t) {
    if (delay != null && delay > 0) {
      return ConnectionConst.isValidDelay(delay)
          ? '${item.type} · ${delay}ms'
          : '${item.type} · ${t.pages.proxies.notResponding}';
    }
    return item.type;
  }
}
