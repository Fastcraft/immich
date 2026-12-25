import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:auto_route/auto_route.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:immich_mobile/domain/models/album/album.model.dart';
import 'package:immich_mobile/extensions/build_context_extensions.dart';
import 'package:immich_mobile/generated/translations.g.dart';
import 'package:immich_mobile/models/upload/share_intent_attachment.model.dart';
import 'package:immich_mobile/pages/common/large_leading_tile.dart';
import 'package:immich_mobile/presentation/widgets/album/new_album_name_modal.widget.dart';
import 'package:immich_mobile/providers/asset_viewer/share_intent_upload.provider.dart';
import 'package:immich_mobile/providers/background_sync.provider.dart';
import 'package:immich_mobile/providers/infrastructure/album.provider.dart';
import 'package:immich_mobile/providers/infrastructure/remote_album.provider.dart';
import 'package:immich_mobile/routing/router.dart';
import 'package:immich_mobile/utils/bytes_units.dart';
import 'package:immich_mobile/utils/url_helper.dart';
import 'package:immich_mobile/widgets/common/immich_toast.dart';

@RoutePage()
class ShareIntentPage extends ConsumerStatefulWidget {
  const ShareIntentPage({super.key, required this.attachments});

  final List<ShareIntentAttachment> attachments;

  @override
  ConsumerState<ShareIntentPage> createState() => _ShareIntentPageState();
}

class _ShareIntentPageState extends ConsumerState<ShareIntentPage> {
  List<RemoteAlbum> _selectedAlbums = [];
  RemoteAlbum? _completedAlbum;
  String? _newAlbumTitle;
  String? _newAlbumDescription;

  static List<String> _lastUsedAlbumIds = const [];

  Future<File> _lastAlbumFile() async {
    final dir = await getApplicationSupportDirectory();
    return File('${dir.path}${Platform.pathSeparator}last_share_albums.json');
  }

  Future<void> _loadLastUsedAlbums() async {
    if (_lastUsedAlbumIds.isNotEmpty) {
      return;
    }
    try {
      final file = await _lastAlbumFile();
      // ignore: avoid_slow_async_io
      if (!await file.exists()) {
        return;
      }
      final raw = await file.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        final ids = decoded.whereType<String>().where((id) => id.isNotEmpty).toList(growable: false);
        if (ids.isNotEmpty && _lastUsedAlbumIds.isEmpty && mounted) {
          setState(() => _lastUsedAlbumIds = ids);
        }
      }
    } catch (_) {}
  }

  Future<void> _saveLastUsedAlbums(List<String> albumIds) async {
    if (albumIds.isEmpty) {
      return;
    }
    _lastUsedAlbumIds = List<String>.unmodifiable(albumIds);
    try {
      final file = await _lastAlbumFile();
      await file.writeAsString(jsonEncode(albumIds));
    } catch (_) {}
  }

  @override
  void initState() {
    super.initState();
    unawaited(_loadLastUsedAlbums());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(ref.read(remoteAlbumProvider.notifier).refresh());
    });
  }

  Future<void> _openAlbumPicker() async {
    final albums = ref.read(remoteAlbumProvider).albums;

    final result = await showModalBottomSheet<dynamic>(
      context: context,
      isScrollControlled: true,
      backgroundColor: context.colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetContext) {
        return _ShareIntentAlbumPickerSheet(
          albums: albums,
          currentSelectedAlbumIds: _selectedAlbums.map((a) => a.id).toSet(),
          currentNewAlbumTitle: _newAlbumTitle,
          currentNewAlbumDescription: _newAlbumDescription,
        );
      },
    );

    if (!mounted || result == null) {
      return;
    }

    if (result == '__NONE__') {
      setState(() {
        _selectedAlbums = [];
        _newAlbumTitle = null;
        _newAlbumDescription = null;
      });
    } else if (result is List<RemoteAlbum>) {
      setState(() {
        _selectedAlbums = result;
        _newAlbumTitle = null;
        _newAlbumDescription = null;
      });
    } else if (result is RemoteAlbum) {
      setState(() {
        _selectedAlbums = [result];
        _newAlbumTitle = null;
        _newAlbumDescription = null;
      });
    } else if (result is NewAlbumModalResult) {
      setState(() {
        _newAlbumTitle = result.title;
        _newAlbumDescription = result.description;
        _selectedAlbums = [];
      });
    } else if (result is String) {
      setState(() {
        _newAlbumTitle = result;
        _newAlbumDescription = null;
        _selectedAlbums = [];
      });
    }
  }

  Widget _buildAlbumSelectorCard(BuildContext context, bool disabled) {
    final String albumText;
    final bool hasSelection = _selectedAlbums.isNotEmpty || _newAlbumTitle != null;

    if (_selectedAlbums.length == 1) {
      albumText = _selectedAlbums.first.name;
    } else if (_selectedAlbums.length > 1) {
      albumText = '${_selectedAlbums.first.name} (+${_selectedAlbums.length - 1})';
    } else if (_newAlbumTitle != null) {
      if (_newAlbumDescription != null && _newAlbumDescription!.isNotEmpty) {
        albumText = '${_newAlbumTitle!} (${_newAlbumDescription!})';
      } else {
        albumText = '${_newAlbumTitle!} (${context.t.create_album})';
      }
    } else {
      albumText = context.t.none;
    }

    return Material(
      color: context.colorScheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(12),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: disabled ? null : _openAlbumPicker,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14.0, vertical: 10.0),
          child: Row(
            children: [
              Icon(
                hasSelection ? Icons.photo_album_rounded : Icons.photo_album_outlined,
                color: hasSelection ? context.primaryColor : context.colorScheme.onSurfaceVariant,
                size: 22,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      context.t.add_to_album,
                      style: context.textTheme.labelSmall?.copyWith(
                        color: context.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      albumText,
                      style: context.textTheme.bodyMedium?.copyWith(
                        fontWeight: hasSelection ? FontWeight.w600 : FontWeight.normal,
                        color: hasSelection ? context.colorScheme.onSurface : context.colorScheme.onSurfaceVariant,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              if (hasSelection && !disabled)
                IconButton(
                  icon: const Icon(Icons.close_rounded, size: 18),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(),
                  splashRadius: 16,
                  onPressed: () {
                    setState(() {
                      _selectedAlbums = [];
                      _newAlbumTitle = null;
                      _newAlbumDescription = null;
                    });
                  },
                )
              else
                Icon(
                  Icons.arrow_drop_down_rounded,
                  color: context.colorScheme.onSurfaceVariant,
                ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final currentEndpoint = getServerUrl() ?? '--';
    final candidates = ref.watch(shareIntentUploadProvider);

    final isUploading = candidates.any((candidate) => candidate.status == UploadStatus.running);
    final hasFailed = candidates.any((candidate) => candidate.status == UploadStatus.failed);
    final allCompleted =
        candidates.isNotEmpty && candidates.every((candidate) => candidate.status == UploadStatus.complete);
    final totalBytes = candidates.fold<int>(0, (sum, c) => sum + c.fileLength);
    final subtitleText = candidates.isNotEmpty && totalBytes > 0
        ? '$currentEndpoint • ${formatHumanReadableBytes(totalBytes, 1)}'
        : currentEndpoint;

    void removeAttachment(ShareIntentAttachment attachment) {
      ref.read(shareIntentUploadProvider.notifier).removeAttachment(attachment);
    }

    void addAttachments(List<ShareIntentAttachment> attachments) {
      ref.read(shareIntentUploadProvider.notifier).addAttachments(attachments);
    }

    Future<void> upload() async {
      final filesToUpload = candidates
          .where((candidate) => candidate.status != UploadStatus.complete)
          .map((candidate) => candidate.file)
          .toList(growable: false);
      if (filesToUpload.isEmpty) {
        return;
      }

      final uploadNotifier = ref.read(shareIntentUploadProvider.notifier);
      final remoteAlbumNotifier = ref.read(remoteAlbumProvider.notifier);
      final backgroundSync = ref.read(backgroundSyncProvider);
      final selectedAlbums = List<RemoteAlbum>.of(_selectedAlbums);
      final newAlbumTitle = _newAlbumTitle;
      final newAlbumDescription = _newAlbumDescription;

      final uploadedIds = await uploadNotifier.uploadAll(filesToUpload);

      if (uploadedIds.isNotEmpty) {
        if (selectedAlbums.isNotEmpty) {
          RemoteAlbum? firstAdded;
          var addedCount = 0;
          for (final album in selectedAlbums) {
            try {
              await remoteAlbumNotifier.addAssets(album.id, uploadedIds);
              firstAdded ??= album;
              addedCount++;
            } catch (_) {
              // Error handling handled by provider
            }
          }
          if (mounted && firstAdded != null) {
            unawaited(_saveLastUsedAlbums(selectedAlbums.map((a) => a.id).toList(growable: false)));
            setState(() => _completedAlbum = firstAdded);
            final msg = addedCount == 1
                ? context.t.add_to_album_bottom_sheet_added(album: firstAdded.name)
                : context.t.add_to_album_bottom_sheet_added(album: '${firstAdded.name} (+${addedCount - 1})');
            ImmichToast.show(context: context, msg: msg);
          }
        } else if (newAlbumTitle != null && newAlbumTitle.isNotEmpty) {
          try {
            final album = await remoteAlbumNotifier.createAlbum(
              title: newAlbumTitle,
              description: newAlbumDescription,
              assetIds: uploadedIds,
            );
            if (mounted && album != null) {
              unawaited(_saveLastUsedAlbums([album.id]));
              setState(() {
                _selectedAlbums = [album];
                _newAlbumTitle = null;
                _newAlbumDescription = null;
                _completedAlbum = album;
              });
              ImmichToast.show(
                context: context,
                msg: context.t.add_to_album_bottom_sheet_added(album: album.name),
              );
            }
          } catch (_) {
            // Error handling handled by provider
          }
        }
        unawaited(remoteAlbumNotifier.refresh());
        unawaited(backgroundSync.syncRemote());
      }
    }

    final candidateById = <int, ShareIntentAttachment>{
      for (final candidate in candidates) candidate.id: candidate,
    };

    bool isSelected(ShareIntentAttachment attachment) {
      return candidateById.containsKey(attachment.id);
    }

    void toggleSelection(ShareIntentAttachment attachment) {
      if (isSelected(attachment)) {
        removeAttachment(attachment);
      } else {
        addAttachments([attachment]);
      }
    }

    return Scaffold(
      appBar: AppBar(
        title: Column(
          children: [
            Text(context.t.upload_to_immich(count: candidates.length)),
            Text(
              subtitleText,
              style: context.textTheme.labelMedium?.copyWith(color: context.colorScheme.onSurface.withAlpha(200)),
            ),
          ],
        ),
        leading: IconButton(
          onPressed: () {
            unawaited(context.navigateTo(const TabShellRoute()));
          },
          icon: const Icon(Icons.arrow_back),
        ),
      ),
      body: ListView.builder(
        itemCount: widget.attachments.length,
        itemBuilder: (context, index) {
          final attachment = widget.attachments[index];
          final target = candidateById[attachment.id] ?? attachment;
          final selected = candidateById.containsKey(attachment.id);

          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 4.0, horizontal: 16),
            child: LargeLeadingTile(
              onTap: () => toggleSelection(attachment),
              disabled: isUploading || allCompleted,
              selected: selected,
              leading: Stack(
                children: [
                  ClipRRect(
                    borderRadius: const BorderRadius.all(Radius.circular(16)),
                    child: attachment.isImage
                        ? Image.file(attachment.file, width: 64, height: 64, cacheWidth: 192, fit: BoxFit.cover)
                        : _ShareVideoThumbnail(path: attachment.path),
                  ),
                  if (attachment.isImage)
                    const Positioned(
                      top: 8,
                      right: 8,
                      child: Icon(
                        Icons.image,
                        color: Colors.white,
                        size: 20,
                        shadows: [Shadow(offset: Offset.zero, blurRadius: 8.0, color: Colors.black45)],
                      ),
                    ),
                ],
              ),
              title: Text(attachment.fileName, style: context.textTheme.titleSmall),
              subtitle: Text(attachment.fileSize, style: context.textTheme.labelLarge),
              trailing: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16.0),
                child: UploadStatusIcon(
                  selected: selected,
                  status: target.status,
                  progress: target.uploadProgress,
                ),
              ),
            ),
          );
        },
      ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16.0),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildAlbumSelectorCard(context, isUploading || allCompleted),
              if (_selectedAlbums.isEmpty &&
                  _newAlbumTitle == null &&
                  !isUploading &&
                  !allCompleted &&
                  _lastUsedAlbumIds.isNotEmpty)
                Builder(
                  builder: (context) {
                    final allAlbums = ref.watch(remoteAlbumProvider.select((s) => s.albums));
                    final albumMap = {for (final a in allAlbums) a.id: a};
                    final matched = _lastUsedAlbumIds.map((id) => albumMap[id]).whereType<RemoteAlbum>().toList();
                    if (matched.isEmpty) {
                      return const SizedBox.shrink();
                    }
                    final label = matched.length == 1
                        ? '前回: ${matched.first.name}'
                        : '前回: ${matched.first.name} (+${matched.length - 1})';
                    return Padding(
                      padding: const EdgeInsets.only(top: 8.0),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: ActionChip(
                          avatar: const Icon(Icons.history_rounded, size: 16),
                          label: Text(
                            label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          visualDensity: VisualDensity.compact,
                          onPressed: () => setState(() {
                            _selectedAlbums = matched;
                            _newAlbumTitle = null;
                            _newAlbumDescription = null;
                          }),
                        ),
                      ),
                    );
                  },
                ),
              const SizedBox(height: 12),
              if (allCompleted && _completedAlbum != null) ...[
                SizedBox(
                  height: 44,
                  child: OutlinedButton.icon(
                    onPressed: () {
                      final targetAlbum = _completedAlbum!;
                      unawaited(
                        context.router.replaceAll([const TabShellRoute(), RemoteAlbumRoute(album: targetAlbum)]),
                      );
                    },
                    icon: const Icon(Icons.photo_album_rounded, size: 20),
                    label: Text(context.t.view_album),
                  ),
                ),
                const SizedBox(height: 8),
              ],
              SizedBox(
                height: 48,
                child: ElevatedButton(
                  onPressed: (isUploading || allCompleted || candidates.isEmpty) ? null : upload,
                  child: (isUploading || allCompleted)
                      ? UploadingText(candidates: candidates)
                      : Text(hasFailed ? context.t.retry : context.t.upload),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ShareIntentAlbumPickerSheet extends StatefulWidget {
  final List<RemoteAlbum> albums;
  final Set<String> currentSelectedAlbumIds;
  final String? currentNewAlbumTitle;
  final String? currentNewAlbumDescription;

  const _ShareIntentAlbumPickerSheet({
    required this.albums,
    this.currentSelectedAlbumIds = const {},
    this.currentNewAlbumTitle,
    this.currentNewAlbumDescription,
  });

  @override
  State<_ShareIntentAlbumPickerSheet> createState() => _ShareIntentAlbumPickerSheetState();
}

class _ShareIntentAlbumPickerSheetState extends State<_ShareIntentAlbumPickerSheet> {
  String _searchQuery = '';
  late Set<String> _selectedIds;

  @override
  void initState() {
    super.initState();
    _selectedIds = Set<String>.from(widget.currentSelectedAlbumIds);
  }

  void _confirmSelection() {
    if (_selectedIds.isEmpty) {
      Navigator.of(context).pop('__NONE__');
      return;
    }
    final selected = widget.albums.where((album) => _selectedIds.contains(album.id)).toList(growable: false);
    Navigator.of(context).pop(selected);
  }

  @override
  Widget build(BuildContext context) {
    final queryLower = _searchQuery.toLowerCase();
    final filteredAlbums = queryLower.isEmpty
        ? widget.albums
        : widget.albums.where((album) => album.name.toLowerCase().contains(queryLower)).toList(growable: false);

    return DraggableScrollableSheet(
      initialChildSize: 0.65,
      minChildSize: 0.4,
      maxChildSize: 0.9,
      expand: false,
      builder: (context, scrollController) {
        return SafeArea(
          child: Column(
            children: [
              const SizedBox(height: 12),
              Center(
                child: Container(
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(
                    color: context.colorScheme.onSurfaceVariant.withAlpha(100),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 8.0),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        context.t.add_to_album,
                        style: context.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    TextButton.icon(
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: () async {
                        final result = await showDialog<dynamic>(
                          context: context,
                          builder: (context) => NewAlbumNameModal(
                            withDescription: true,
                            initialTitle: widget.currentNewAlbumTitle,
                            initialDescription: widget.currentNewAlbumDescription,
                          ),
                        );
                        if (result != null && context.mounted) {
                          if (result is NewAlbumModalResult && result.title.isNotEmpty) {
                            Navigator.of(context).pop(result);
                          } else if (result is String && result.isNotEmpty) {
                            Navigator.of(context).pop(result);
                          }
                        }
                      },
                      icon: Icon(Icons.add, color: context.primaryColor, size: 18),
                      label: Text(
                        context.t.common_create_new_album,
                        style: TextStyle(color: context.primaryColor, fontWeight: FontWeight.bold, fontSize: 13),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      style: FilledButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: _confirmSelection,
                      child: Text(
                        _selectedIds.isEmpty ? context.t.done : '${context.t.done} (${_selectedIds.length})',
                        style: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold),
                      ),
                    ),
                  ],
                ),
              ),
              if (widget.albums.length > 5)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 4.0),
                  child: TextField(
                    decoration: InputDecoration(
                      hintText: context.t.search,
                      prefixIcon: const Icon(Icons.search, size: 20),
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(vertical: 10, horizontal: 12),
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                    ),
                    onChanged: (value) {
                      setState(() {
                        _searchQuery = value.trim();
                      });
                    },
                  ),
                ),
              const Divider(height: 16),
              Expanded(
                child: ListView.builder(
                  controller: scrollController,
                  itemCount: filteredAlbums.length + 1,
                  itemBuilder: (context, index) {
                    if (index == 0) {
                      final isSelected = _selectedIds.isEmpty && widget.currentNewAlbumTitle == null;
                      return ListTile(
                        leading: Container(
                          width: 44,
                          height: 44,
                          decoration: BoxDecoration(
                            color: context.colorScheme.surfaceContainerHigh,
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Icon(Icons.photo_library_outlined, color: context.colorScheme.primary),
                        ),
                        title: Text(context.t.none),
                        subtitle: Text(context.t.photos),
                        trailing: isSelected ? Icon(Icons.check_rounded, color: context.primaryColor) : null,
                        onTap: () {
                          setState(() => _selectedIds.clear());
                          Navigator.of(context).pop('__NONE__');
                        },
                      );
                    }

                    final album = filteredAlbums[index - 1];
                    final isSelected = _selectedIds.contains(album.id);

                    return ListTile(
                      leading: Container(
                        width: 44,
                        height: 44,
                        decoration: BoxDecoration(
                          color: context.colorScheme.surfaceContainerHigh,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Icon(
                          album.isShared ? Icons.folder_shared_outlined : Icons.folder_outlined,
                          color: context.colorScheme.primary,
                        ),
                      ),
                      title: Text(
                        album.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontWeight: isSelected ? FontWeight.bold : FontWeight.normal),
                      ),
                      subtitle: Text(context.t.items_count(count: album.assetCount)),
                      trailing: Icon(
                        isSelected ? Icons.check_box_rounded : Icons.check_box_outline_blank_rounded,
                        color: isSelected ? context.primaryColor : context.colorScheme.onSurfaceVariant,
                      ),
                      onTap: () {
                        setState(() {
                          if (!_selectedIds.add(album.id)) {
                            _selectedIds.remove(album.id);
                          }
                        });
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class UploadingText extends StatelessWidget {
  const UploadingText({super.key, required this.candidates});
  final List<ShareIntentAttachment> candidates;

  @override
  Widget build(BuildContext context) {
    final uploadedCount = candidates.where((element) {
      return element.status == UploadStatus.complete;
    }).length;

    return Text(context.t.shared_intent_upload_button_progress_text(current: uploadedCount, total: candidates.length));
  }
}

class UploadStatusIcon extends StatelessWidget {
  const UploadStatusIcon({super.key, required this.status, required this.selected, this.progress = 0});

  final UploadStatus status;
  final double progress;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    if (!selected) {
      return Icon(
        Icons.check_circle_outline_rounded,
        color: context.colorScheme.onSurface.withAlpha(100),
        semanticLabel: context.t.not_selected,
      );
    }

    final statusIcon = switch (status) {
      UploadStatus.enqueued => Icon(
        Icons.check_circle_rounded,
        color: context.primaryColor,
        semanticLabel: context.t.enqueued,
      ),
      UploadStatus.running => Stack(
        alignment: AlignmentDirectional.center,
        children: [
          SizedBox(
            width: 40,
            height: 40,
            child: TweenAnimationBuilder(
              tween: Tween<double>(begin: 0.0, end: progress),
              duration: const Duration(milliseconds: 500),
              builder: (context, value, _) => CircularProgressIndicator(
                backgroundColor: context.colorScheme.surfaceContainerLow,
                strokeWidth: 3,
                value: value,
                semanticsLabel: context.t.uploading,
              ),
            ),
          ),
          Text(
            (progress * 100).toStringAsFixed(0),
            style: context.textTheme.labelSmall?.copyWith(fontWeight: FontWeight.bold),
          ),
        ],
      ),
      UploadStatus.complete => Icon(
        Icons.check_circle_rounded,
        color: Colors.green,
        semanticLabel: context.t.completed,
      ),
      UploadStatus.failed => Icon(Icons.error_rounded, color: Colors.red, semanticLabel: context.t.failed),
    };

    return statusIcon;
  }
}

class _ShareVideoThumbnail extends StatefulWidget {
  const _ShareVideoThumbnail({required this.path});

  final String path;

  @override
  State<_ShareVideoThumbnail> createState() => _ShareVideoThumbnailState();
}

class _ShareVideoThumbnailState extends State<_ShareVideoThumbnail> {
  static const _channel = MethodChannel('com.shoutsocial.share_handler/video_thumbnail');
  static const _maxCacheEntries = 30;
  static final _cache = LinkedHashMap<String, Uint8List?>();

  Uint8List? _bytes;
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    _loadThumbnail();
  }

  @override
  void didUpdateWidget(covariant _ShareVideoThumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path) {
      _bytes = null;
      _loaded = false;
      _loadThumbnail();
    }
  }

  Future<void> _loadThumbnail() async {
    if (!Platform.isAndroid) {
      return;
    }
    if (_cache.containsKey(widget.path)) {
      final cached = _cache.remove(widget.path);
      _cache[widget.path] = cached;
      if (mounted) {
        setState(() {
          _bytes = cached;
          _loaded = true;
        });
      }
      return;
    }

    try {
      final result = await _channel.invokeMethod<Uint8List>('getVideoThumbnail', {'path': widget.path});
      _cache[widget.path] = result;
      while (_cache.length > _maxCacheEntries) {
        _cache.remove(_cache.keys.first);
      }
      if (mounted) {
        setState(() {
          _bytes = result;
          _loaded = true;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() => _loaded = true);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final bytes = _bytes;
    return SizedBox(
      width: 64,
      height: 64,
      child: Stack(
        fit: StackFit.expand,
        children: [
          if (bytes != null && bytes.isNotEmpty)
            Image.memory(bytes, width: 64, height: 64, cacheWidth: 192, fit: BoxFit.cover)
          else
            ColoredBox(
              color: Colors.black26,
              child: Center(
                child: Icon(_loaded ? Icons.videocam : Icons.videocam_outlined, color: Colors.white),
              ),
            ),
          if (bytes != null && bytes.isNotEmpty)
            Positioned(
              right: 4,
              bottom: 4,
              child: Container(
                padding: const EdgeInsets.all(2),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.6),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: const Icon(Icons.play_arrow_rounded, color: Colors.white, size: 16),
              ),
            ),
        ],
      ),
    );
  }
}
