import 'package:auto_route/auto_route.dart';
import 'package:flutter/material.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/extensions/build_context_extensions.dart';
import 'package:immich_mobile/generated/translations.g.dart';
import 'package:immich_mobile/presentation/widgets/timeline/timeline.widget.dart';
import 'package:immich_mobile/providers/infrastructure/timeline.provider.dart';
import 'package:immich_mobile/providers/user.provider.dart';
import 'package:immich_mobile/widgets/common/mesmerizing_sliver_app_bar.dart';

@RoutePage()
class RecentlyAddedPage extends ConsumerStatefulWidget {
  const RecentlyAddedPage({super.key});

  @override
  ConsumerState<RecentlyAddedPage> createState() => _RecentlyAddedPageState();
}

class _RecentlyAddedPageState extends ConsumerState<RecentlyAddedPage> {
  AssetType? _typeFilter;

  String get _currentValue => switch (_typeFilter) {
    AssetType.video => 'video',
    AssetType.image => 'image',
    _ => 'all',
  };

  @override
  Widget build(BuildContext context) {
    final title = switch (_typeFilter) {
      AssetType.video => '${context.t.recently_added} (${context.t.videos})',
      AssetType.image => '${context.t.recently_added} (${context.t.photos})',
      _ => context.t.recently_added,
    };

    final filterIcon = switch (_typeFilter) {
      AssetType.video => Icons.videocam_rounded,
      AssetType.image => Icons.image_rounded,
      _ => Icons.filter_list_rounded,
    };

    return ProviderScope(
      key: ValueKey('recently_added_timeline_$_currentValue'),
      overrides: [
        timelineServiceProvider.overrideWith((ref) {
          final user = ref.watch(currentUserProvider);
          if (user == null) {
            throw Exception('User must be logged in to access recently taken');
          }

          final timelineService = ref.watch(timelineFactoryProvider).recentlyAdded(user.id, typeFilter: _typeFilter);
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
              initialValue: _currentValue,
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
          ],
        ),
      ),
    );
  }
}
