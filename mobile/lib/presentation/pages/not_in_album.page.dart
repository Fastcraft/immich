import 'dart:async';

import 'package:auto_route/auto_route.dart';
import 'package:flutter/material.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/domain/models/settings_key.dart';
import 'package:immich_mobile/domain/models/timeline.model.dart';
import 'package:immich_mobile/extensions/build_context_extensions.dart';
import 'package:immich_mobile/generated/translations.g.dart';
import 'package:immich_mobile/presentation/widgets/timeline/timeline.widget.dart';
import 'package:immich_mobile/providers/infrastructure/settings.provider.dart';
import 'package:immich_mobile/providers/infrastructure/timeline.provider.dart';
import 'package:immich_mobile/providers/user.provider.dart';
import 'package:immich_mobile/widgets/common/mesmerizing_sliver_app_bar.dart';

@RoutePage()
class NotInAlbumPage extends ConsumerStatefulWidget {
  const NotInAlbumPage({super.key});

  @override
  ConsumerState<NotInAlbumPage> createState() => _NotInAlbumPageState();
}

class _NotInAlbumPageState extends ConsumerState<NotInAlbumPage> {
  AssetType? _typeFilter;

  String get _currentFilterValue => switch (_typeFilter) {
    AssetType.video => 'video',
    AssetType.image => 'image',
    _ => 'all',
  };

  @override
  Widget build(BuildContext context) {
    final sortBy = ref.watch(appConfigProvider.select((c) => c.timeline.notInAlbumSortBy));

    final title = switch (_typeFilter) {
      AssetType.video => '${context.t.not_in_any_album} (${context.t.videos})',
      AssetType.image => '${context.t.not_in_any_album} (${context.t.photos})',
      _ => context.t.not_in_any_album,
    };

    final filterIcon = switch (_typeFilter) {
      AssetType.video => Icons.videocam_rounded,
      AssetType.image => Icons.image_rounded,
      _ => Icons.filter_list_rounded,
    };

    return ProviderScope(
      key: ValueKey('not_in_album_timeline_${_currentFilterValue}_${sortBy.name}'),
      overrides: [
        timelineServiceProvider.overrideWith((ref) {
          final user = ref.watch(currentUserProvider);
          if (user == null) {
            throw Exception('User must be logged in to access not in album');
          }

          final timelineService = ref
              .watch(timelineFactoryProvider)
              .notInAlbum(user.id, typeFilter: _typeFilter, sortBy: sortBy);
          ref.onDispose(timelineService.dispose);
          return timelineService;
        }),
      ],
      child: Timeline(
        appBar: MesmerizingSliverAppBar(
          title: title,
          actionsBuilder: (context, actionIconColor, actionIconShadows) => [
            PopupMenuButton<String>(
              icon: Icon(filterIcon, color: actionIconColor, shadows: actionIconShadows),
              initialValue: _currentFilterValue,
              onSelected: (value) {
                final nextFilter = switch (value) {
                  'video' => AssetType.video,
                  'image' => AssetType.image,
                  _ => null,
                };
                if (_typeFilter != nextFilter) {
                  setState(() => _typeFilter = nextFilter);
                }
              },
              itemBuilder: (context) => [
                PopupMenuItem(
                  value: 'all',
                  child: Row(
                    children: [
                      Icon(
                        Icons.perm_media_outlined,
                        size: 20,
                        color: _typeFilter == null ? context.primaryColor : null,
                      ),
                      const SizedBox(width: 12),
                      Text(
                        context.t.all,
                        style: TextStyle(
                          fontWeight: _typeFilter == null ? FontWeight.bold : FontWeight.normal,
                          color: _typeFilter == null ? context.primaryColor : null,
                        ),
                      ),
                      if (_typeFilter == null) ...[
                        const Spacer(),
                        Icon(Icons.check, size: 20, color: context.primaryColor),
                      ],
                    ],
                  ),
                ),
                PopupMenuItem(
                  value: 'video',
                  child: Row(
                    children: [
                      Icon(
                        Icons.videocam_outlined,
                        size: 20,
                        color: _typeFilter == AssetType.video ? context.primaryColor : null,
                      ),
                      const SizedBox(width: 12),
                      Text(
                        context.t.videos,
                        style: TextStyle(
                          fontWeight: _typeFilter == AssetType.video ? FontWeight.bold : FontWeight.normal,
                          color: _typeFilter == AssetType.video ? context.primaryColor : null,
                        ),
                      ),
                      if (_typeFilter == AssetType.video) ...[
                        const Spacer(),
                        Icon(Icons.check, size: 20, color: context.primaryColor),
                      ],
                    ],
                  ),
                ),
                PopupMenuItem(
                  value: 'image',
                  child: Row(
                    children: [
                      Icon(
                        Icons.image_outlined,
                        size: 20,
                        color: _typeFilter == AssetType.image ? context.primaryColor : null,
                      ),
                      const SizedBox(width: 12),
                      Text(
                        context.t.photos,
                        style: TextStyle(
                          fontWeight: _typeFilter == AssetType.image ? FontWeight.bold : FontWeight.normal,
                          color: _typeFilter == AssetType.image ? context.primaryColor : null,
                        ),
                      ),
                      if (_typeFilter == AssetType.image) ...[
                        const Spacer(),
                        Icon(Icons.check, size: 20, color: context.primaryColor),
                      ],
                    ],
                  ),
                ),
              ],
            ),
            PopupMenuButton<SortAssetsBy>(
              icon: Icon(
                sortBy == SortAssetsBy.uploaded ? Icons.history_rounded : Icons.swap_vert_rounded,
                color: actionIconColor,
                shadows: actionIconShadows,
              ),
              tooltip: context.t.sort_recent,
              initialValue: sortBy,
              onSelected: (SortAssetsBy value) {
                if (sortBy != value) {
                  unawaited(ref.read(settingsProvider).write(SettingsKey.timelineNotInAlbumSortBy, value));
                }
              },
              itemBuilder: (context) => [
                PopupMenuItem(
                  value: SortAssetsBy.uploaded,
                  child: Row(
                    children: [
                      Icon(
                        Icons.history_rounded,
                        size: 20,
                        color: sortBy == SortAssetsBy.uploaded ? context.primaryColor : null,
                      ),
                      const SizedBox(width: 12),
                      Text(
                        context.t.recently_added,
                        style: TextStyle(
                          fontWeight: sortBy == SortAssetsBy.uploaded ? FontWeight.bold : FontWeight.normal,
                          color: sortBy == SortAssetsBy.uploaded ? context.primaryColor : null,
                        ),
                      ),
                      if (sortBy == SortAssetsBy.uploaded) ...[
                        const Spacer(),
                        Icon(Icons.check, size: 20, color: context.primaryColor),
                      ],
                    ],
                  ),
                ),
                PopupMenuItem(
                  value: SortAssetsBy.taken,
                  child: Row(
                    children: [
                      Icon(
                        Icons.calendar_today_outlined,
                        size: 20,
                        color: sortBy == SortAssetsBy.taken ? context.primaryColor : null,
                      ),
                      const SizedBox(width: 12),
                      Text(
                        context.t.sort_created,
                        style: TextStyle(
                          fontWeight: sortBy == SortAssetsBy.taken ? FontWeight.bold : FontWeight.normal,
                          color: sortBy == SortAssetsBy.taken ? context.primaryColor : null,
                        ),
                      ),
                      if (sortBy == SortAssetsBy.taken) ...[
                        const Spacer(),
                        Icon(Icons.check, size: 20, color: context.primaryColor),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
