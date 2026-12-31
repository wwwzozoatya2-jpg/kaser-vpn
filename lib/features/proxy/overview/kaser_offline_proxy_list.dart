import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hiddify/core/directories/directories_provider.dart';
import 'package:hiddify/core/model/constants.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
import 'package:hiddify/core/theme/app_theme.dart';
import 'package:hiddify/features/home/widget/kaser_config_groups.dart';
import 'package:hiddify/features/home/widget/kaser_networks_list.dart';
import 'package:hiddify/features/kaser/kaser_custom_ssh_sheet.dart';
import 'package:hiddify/features/kaser/kaser_device.dart';
import 'package:hiddify/features/kaser/kaser_ssh.dart';
import 'package:hiddify/features/kaser/kaser_strings.dart';
import 'package:hiddify/features/profile/data/profile_data_providers.dart';
import 'package:hiddify/features/profile/notifier/active_profile_notifier.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// Same key the home selector uses: a pick made here is applied when the service comes up.
const _pickedKey = "kaser.home-picked-tag";

/// The Proxy tab's list when the core gives no group (not connected): the servers of the active
/// profile's saved config, pinged by a quick connection test, with the pick kept for the next
/// connect. Pull down to test again.
class KaserOfflineProxyList extends HookConsumerWidget {
  const KaserOfflineProxyList({super.key, required this.fallback});

  /// Shown when the profile has no servers to list.
  final Widget fallback;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final strings = KaserStrings.of(context);
    final profileId = ref.watch(activeProfileProvider.select((p) => p.value?.id));
    // A subscription refresh rewrites the config under the same id: re-read it when it lands.
    final profileStamp = ref.watch(activeProfileProvider.select((p) => p.value?.lastUpdate.millisecondsSinceEpoch));
    final prefs = ref.watch(sharedPreferencesProvider).value;
    final picked = useState<String?>(null);
    final loaded = useState(false);
    final tab = useState<String?>(null);
    final groups = useValueListenable(kaserGroups);
    final panelGroups = useValueListenable(kaserPanelGroups);
    final customSshViews = useState<Map<String, KaserSshCustomView>>(const <String, KaserSshCustomView>{});
    final isMounted = useIsMounted();
    Future<void> refreshCustomSshViews() async {
      try {
        final dirs = await ref.read(appDirectoriesProvider.future);
        final list = await kaserListCustomSshViews(dirs.workingDir.path);
        if (!isMounted()) return;
        customSshViews.value = <String, KaserSshCustomView>{
          for (final v in list)
            if (v.allowCustom) v.key: v,
        };
      } catch (_) {}
    }
    useEffect(() {
      Future.microtask(refreshCustomSshViews);
      return null;
    }, [profileId, profileStamp]);
    useEffect(() {
      if (prefs != null) {
        Future.microtask(() {
          kaserGroupsLoad(prefs);
          kaserProbesLoad(prefs);
        });
      }
      return null;
    }, [prefs != null]);
    if (!loaded.value && prefs != null) {
      loaded.value = true;
      picked.value = prefs.getString(_pickedKey);
    }

    final itemsAsync = useFuture(
      useMemoized(() async {
        final id = profileId;
        if (id == null) return const <KaserNetworkItem>[];
        final repo = await ref.read(profileRepositoryProvider.future);
        final result = await repo.getRawConfig(id).run();
        return result.fold((failure) => const <KaserNetworkItem>[], parseKaserNetworkItems);
      }, [profileId, profileStamp]),
    );
    final items = itemsAsync.data ?? const <KaserNetworkItem>[];
    final probes = useValueListenable(kaserProbes);

    useEffect(() {
      if (items.isNotEmpty) {
        KaserProbe.run(items, minGap: const Duration(seconds: 30));
      }
      return null;
    }, [items.length, profileId]);

    if (!itemsAsync.hasData) return const Center(child: CircularProgressIndicator());
    if (items.isEmpty) return fallback;

    final selectedTab = tab.value ?? strings.allServers;
    final delayOf = kaserDelays(probes, null);
    final sorted = [
      for (final item in kaserSortedByDelay(items, delayOf))
        if (tab.value == null || kaserTabHasTag(groups, selectedTab, item.tag, display: item.display)) item,
    ];
    final tabs = [strings.allServers, for (final g in kaserGroupNames(groups, panelGroups)) '$kaserGroupPrefix$g'];

    final list = RefreshIndicator(
      // Pulling down re-tests the servers and asks the worker for the panel's groups in the
      // same action, so a config added to a group in the panel shows under its tab at once
      // instead of at the next version check.
      onRefresh: () async {
        await kaserRefreshList(ref);
        await KaserProbe.run(items, minGap: Duration.zero);
      },
      child: ListView.separated(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.only(bottom: 24),
        itemCount: sorted.length,
        separatorBuilder: (context, index) => const Divider(height: 1, indent: 52),
        itemBuilder: (context, index) {
          final item = sorted[index];
          final selected = item.tag == picked.value;
          final delay = delayOf[item.tag];
          final answers = delay != null && ConnectionConst.isValidDelay(delay);
          final flags = item.countries.isEmpty ? '' : '${item.countries.join(' ')} ';
          final sshView =
              customSshViews.value[kaserSshOverrideKey(item.tag)] ??
              customSshViews.value[kaserSshOverrideKey(item.display)];
          return ListTile(
            leading: Icon(
              selected ? Icons.radio_button_checked : Icons.radio_button_off,
              color: selected ? theme.colorScheme.primary : theme.colorScheme.onSurfaceVariant,
            ),
            title: Text(item.display, maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle: Text('$flags${item.type}'),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (delay != null && delay > 0)
                  Text(
                    answers ? '${delay}ms' : 'X',
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: answers ? Colors.lightGreen : theme.colorScheme.error,
                    ),
                  ),
                if (sshView != null)
                  IconButton(
                    tooltip: 'تخصيص SSH',
                    icon: Icon(
                      Icons.tune_rounded,
                      size: 20,
                      color: sshView.hasCustomOverride
                          ? KaserPalette.cyan
                          : theme.colorScheme.onSurfaceVariant,
                    ),
                    onPressed: () async {
                      await showKaserCustomSshSheet(context, initialServerKey: sshView.key);
                      await refreshCustomSshViews();
                    },
                  ),
                IconButton(
                  icon: Icon(Icons.folder_open_rounded, size: 20, color: theme.colorScheme.onSurfaceVariant),
                  onPressed: () => kaserGroupsDialog(context, prefs, item.tag, item.display),
                ),
              ],
            ),
            onLongPress: () => kaserGroupsDialog(context, prefs, item.tag, item.display),
            onTap: () async {
              picked.value = item.tag;
              await prefs?.setString(_pickedKey, item.tag);
            },
          );
        },
      ),
    );

    return Column(
      children: [
        if (tabs.length > 1)
          SizedBox(
            height: 44,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
              children: [
                for (final t in tabs)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 3),
                    child: ChoiceChip(
                      label: Text(t),
                      selected: selectedTab == t,
                      onSelected: (_) => tab.value = t == strings.allServers ? null : t,
                      visualDensity: VisualDensity.compact,
                    ),
                  ),
              ],
            ),
          ),
        Expanded(child: list),
      ],
    );
  }
}
