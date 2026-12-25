import 'dart:async';
import 'dart:math';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/domain/models/album/album.model.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/extensions/build_context_extensions.dart';
import 'package:immich_mobile/generated/translations.g.dart';
import 'package:immich_mobile/providers/infrastructure/album.provider.dart';
import 'package:immich_mobile/providers/infrastructure/asset.provider.dart';
import 'package:immich_mobile/providers/infrastructure/settings.provider.dart';
import 'package:immich_mobile/providers/infrastructure/storage.provider.dart';
import 'package:immich_mobile/providers/theme.provider.dart';
import 'package:immich_mobile/services/api.service.dart';
import 'package:immich_mobile/services/video_editor.service.dart';
import 'package:immich_mobile/theme/theme_data.dart';
import 'package:immich_mobile/widgets/common/immich_toast.dart';
import 'package:immich_ui/immich_ui.dart';

class EditVideoPage extends ConsumerStatefulWidget {
  final BaseAsset asset;
  final RemoteAlbum? currentAlbum;

  const EditVideoPage({super.key, required this.asset, this.currentAlbum});

  @override
  ConsumerState<EditVideoPage> createState() => _EditVideoPageState();
}

class _EditVideoPageState extends ConsumerState<EditVideoPage> with WidgetsBindingObserver {
  static const int _minTrimMs = 500;

  Map<String, dynamic>? _creationParams;
  MethodChannel? _previewChannel;
  Timer? _seekThrottleTimer;
  int? _pendingSeekMs;
  int? _lastDraggedHandleMs;
  bool _isSourceResolving = true;
  bool _isReady = false;
  bool _isPlaying = false;
  String? _loadError;

  int _durationMs = 0;
  final ValueNotifier<int> _positionMsNotifier = ValueNotifier<int>(0);
  int _startMs = 0;
  int _endMs = 0;
  int _rotationDegrees = 0; // clockwise: 0, 90, 180, 270
  bool _flipHorizontal = false;
  bool _flipVertical = false;
  bool _removeAudio = false;
  bool _addToCurrentAlbum = true;

  bool _isExporting = false;
  VideoEditPhase _exportPhase = VideoEditPhase.downloading;
  double _exportProgress = 0.0;

  bool get _hasTransform => _rotationDegrees != 0 || _flipHorizontal || _flipVertical;

  bool get _hasChanges =>
      _hasTransform ||
      _removeAudio ||
      (_durationMs > 0 && (_startMs > 0 || _endMs < _durationMs));

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final initialDuration = widget.asset.durationMs ?? 0;
    if (initialDuration > 0) {
      _durationMs = initialDuration;
      _endMs = initialDuration;
    }
    unawaited(_resolveCreationParams());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _seekThrottleTimer?.cancel();
    _seekThrottleTimer = null;
    if (_isExporting) {
      unawaited(ref.read(videoEditorServiceProvider).cancel());
    }
    _positionMsNotifier.dispose();
    _previewChannel?.setMethodCallHandler(null);
    _previewChannel = null;
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.inactive) {
      unawaited(_pausePreview());
    }
  }

  void _schedulePreviewSeek(int positionMs, {bool exact = false}) {
    _pendingSeekMs = positionMs;
    if (_seekThrottleTimer?.isActive ?? false) {
      return;
    }
    _seekThrottleTimer = Timer(const Duration(milliseconds: 80), () {
      final target = _pendingSeekMs;
      _pendingSeekMs = null;
      if (target != null && mounted) {
        unawaited(_seekPreview(target, exact: exact));
      }
    });
  }

  Future<void> _resolveCreationParams() async {
    try {
      final asset = widget.asset;
      if (asset.hasLocal) {
        final localId = asset is LocalAsset ? asset.id : (asset as RemoteAsset).localId;
        if (localId != null) {
          final localAsset = await ref.read(assetServiceProvider).getLocalAsset(localId);
          if (localAsset != null) {
            final file = await ref.read(storageRepositoryProvider).getFileForAsset(localAsset.id);
            // ignore: avoid_slow_async_io
            if (file != null && await file.exists()) {
              if (!mounted) return;
              setState(() {
                _creationParams = {
                  'source': file.path,
                  'isNetwork': false,
                  'headers': const <String, String>{},
                };
                _isSourceResolving = false;
              });
              return;
            }
          }
        }
      }

      if (asset is! RemoteAsset) {
        if (!mounted) return;
        setState(() {
          _loadError = '動画ソースを読み込めませんでした';
          _isSourceResolving = false;
        });
        return;
      }

      final serverEndpoint = Store.tryGet(StoreKey.serverEndpoint);
      if (serverEndpoint == null || serverEndpoint.isEmpty) {
        if (!mounted) return;
        setState(() {
          _loadError = 'サーバー接続情報が見つかりません';
          _isSourceResolving = false;
        });
        return;
      }

      final isOriginalVideo = ref.read(appConfigProvider).viewer.loadOriginalVideo;
      final postfixUrl = isOriginalVideo ? 'original' : 'video/playback';
      final assetId = asset.livePhotoVideoId ?? asset.id;
      final videoUrl = '$serverEndpoint/assets/$assetId/$postfixUrl';

      if (!mounted) return;
      setState(() {
        _creationParams = {
          'source': videoUrl,
          'isNetwork': true,
          'headers': ApiService.getRequestHeaders(),
        };
        _isSourceResolving = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadError = '動画の読み込みに失敗しました: $e';
        _isSourceResolving = false;
      });
    }
  }

  void _onPreviewCreated(int viewId) {
    final channel = MethodChannel('app.alextran.immich/video_editor_preview_$viewId');
    _previewChannel = channel;
    channel.setMethodCallHandler((call) async {
      if (!mounted) return;
      final args = call.arguments as Map<dynamic, dynamic>?;
      switch (call.method) {
        case 'onReady':
          final duration = (args?['durationMs'] as num?)?.toInt() ?? 0;
          setState(() {
            _isReady = true;
            if (duration > 0) {
              final effectiveMinTrim = duration < _minTrimMs ? duration : _minTrimMs;
              final wasUninitialized = _durationMs <= 0 || _endMs >= _durationMs;
              _durationMs = duration;
              if (wasUninitialized) {
                _endMs = duration;
              } else {
                _endMs = _endMs.clamp(effectiveMinTrim, duration);
              }
              _startMs = _startMs.clamp(0, (_endMs - effectiveMinTrim).clamp(0, duration));
            }
          });
          unawaited(_syncTrimRange());
          unawaited(_syncPreviewTransform());
          unawaited(_syncPreviewMuted());
        case 'onPosition':
          final pos = (args?['positionMs'] as num?)?.toInt() ?? 0;
          _positionMsNotifier.value = pos;
        case 'onPlayingChanged':
          final playing = (args?['isPlaying'] as bool?) ?? false;
          setState(() => _isPlaying = playing);
        case 'onError':
          final msg = (args?['message'] as String?) ?? '再生エラー';
          setState(() => _loadError = msg);
      }
    });
    unawaited(channel.invokeMethod('prepare').catchError((_) {}));
  }

  Future<void> _syncPreviewTransform() async {
    try {
      await _previewChannel?.invokeMethod('setTransform', {
        'rotationDegrees': _rotationDegrees,
        'flipHorizontal': _flipHorizontal,
        'flipVertical': _flipVertical,
      });
    } catch (_) {}
  }

  Future<void> _syncTrimRange() async {
    try {
      await _previewChannel?.invokeMethod('setTrimRange', {
        'startMs': _startMs,
        'endMs': _endMs,
      });
    } catch (_) {}
  }

  Future<void> _seekPreview(int positionMs, {bool exact = true}) async {
    try {
      await _previewChannel?.invokeMethod('seekTo', {'positionMs': positionMs, 'exact': exact});
    } catch (_) {}
  }

  Future<void> _pausePreview() async {
    try {
      await _previewChannel?.invokeMethod('pause');
    } catch (_) {}
  }

  Future<void> _togglePlay() async {
    if (!_isReady || _previewChannel == null || _isExporting) {
      return;
    }
    try {
      if (_isPlaying) {
        await _previewChannel?.invokeMethod('pause');
      } else {
        final pos = _positionMsNotifier.value;
        if (pos < _startMs || (_endMs > _startMs && pos >= _endMs - 100)) {
          await _seekPreview(_startMs, exact: true);
        }
        await _previewChannel?.invokeMethod('play');
      }
    } catch (_) {}
  }

  void _rotateCCW() {
    setState(() {
      _rotationDegrees = (_rotationDegrees - 90 + 360) % 360;
    });
    unawaited(_syncPreviewTransform());
  }

  void _rotateCW() {
    setState(() {
      _rotationDegrees = (_rotationDegrees + 90) % 360;
    });
    unawaited(_syncPreviewTransform());
  }

  void _flipHorizontally() {
    setState(() {
      if (_rotationDegrees % 180 != 0) {
        // When rotated 90 or 270 degrees, flipping horizontally is equivalent to flipping vertically
        _flipVertical = !_flipVertical;
      } else {
        _flipHorizontal = !_flipHorizontal;
      }
    });
    unawaited(_syncPreviewTransform());
  }

  void _flipVertically() {
    setState(() {
      if (_rotationDegrees % 180 != 0) {
        // When rotated 90 or 270 degrees, flipping vertically is equivalent to flipping horizontally
        _flipHorizontal = !_flipHorizontal;
      } else {
        _flipVertical = !_flipVertical;
      }
    });
    unawaited(_syncPreviewTransform());
  }

  Future<void> _syncPreviewMuted() async {
    try {
      await _previewChannel?.invokeMethod('setMuted', {'muted': _removeAudio});
    } catch (_) {}
  }

  void _toggleRemoveAudio() {
    setState(() => _removeAudio = !_removeAudio);
    unawaited(_syncPreviewMuted());
  }

  void _resetAll() {
    setState(() {
      _rotationDegrees = 0;
      _flipHorizontal = false;
      _flipVertical = false;
      _removeAudio = false;
      _startMs = 0;
      _endMs = _durationMs;
    });
    unawaited(_syncPreviewTransform());
    unawaited(_syncPreviewMuted());
    unawaited(_syncTrimRange());
    unawaited(_seekPreview(0));
  }

  void _adjustStart(int deltaMs) {
    if (_durationMs <= 0) {
      return;
    }
    final maxStart = (_endMs - _minTrimMs).clamp(0, _durationMs);
    final next = (_startMs + deltaMs).clamp(0, maxStart);
    setState(() => _startMs = next);
    unawaited(_syncTrimRange());
    unawaited(_seekPreview(next));
  }

  void _adjustEnd(int deltaMs) {
    if (_durationMs <= 0) {
      return;
    }
    final minEnd = (_startMs + _minTrimMs).clamp(0, _durationMs);
    final next = (_endMs + deltaMs).clamp(minEnd, _durationMs);
    setState(() => _endMs = next);
    unawaited(_syncTrimRange());
    unawaited(_seekPreview(next));
  }

  Future<bool?> _showDiscardChangesDialog() {
    return showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(context.t.editor_discard_edits_title),
        content: Text(context.t.editor_discard_edits_prompt),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            style: ButtonStyle(
              foregroundColor: WidgetStateProperty.all(context.themeData.colorScheme.onSurfaceVariant),
            ),
            child: Text(context.t.cancel),
          ),
          TextButton(onPressed: () => Navigator.of(context).pop(true), child: Text(context.t.confirm)),
        ],
      ),
    );
  }

  Future<void> _onExport() async {
    if (!_hasChanges || _isExporting || _durationMs <= 0) {
      return;
    }

    await _pausePreview();
    if (!mounted) {
      return;
    }

    setState(() {
      _isExporting = true;
      _exportPhase = VideoEditPhase.downloading;
      _exportProgress = 0.0;
    });

    final result = await ref.read(videoEditorServiceProvider).exportAndUpload(
      asset: widget.asset,
      startMs: _startMs,
      endMs: _endMs,
      totalDurationMs: _durationMs,
      rotationDegrees: _rotationDegrees,
      flipHorizontal: _flipHorizontal,
      flipVertical: _flipVertical,
      removeAudio: _removeAudio,
      onProgress: (p) {
        if (mounted) {
          setState(() {
            _exportPhase = p.phase;
            _exportProgress = p.progress;
          });
        }
      },
    );

    if (!mounted) {
      return;
    }

    if (result.cancelled) {
      setState(() => _isExporting = false);
      return;
    }

    if (result.success) {
      final album = widget.currentAlbum;
      final newAssetId = result.remoteAssetId;
      if (_addToCurrentAlbum && album != null && newAssetId != null) {
        try {
          await ref.read(remoteAlbumProvider.notifier).addAssets(album.id, [newAssetId]);
        } catch (_) {}
      }
      if (!mounted) {
        return;
      }
      setState(() => _isExporting = false);
      ImmichToast.show(context: context, msg: context.t.success, toastType: ToastType.success);
      Navigator.of(context).pop(true);
      return;
    }

    setState(() => _isExporting = false);

    ImmichToast.show(
      context: context,
      msg: '${context.t.error_title}: ${result.errorMessage ?? ''}',
      toastType: ToastType.error,
    );
  }

  Future<void> _cancelExport() async {
    await ref.read(videoEditorServiceProvider).cancel();
  }

  String _formatMs(int ms) {
    final totalSeconds = (ms / 1000).floor().clamp(0, 999999);
    final hours = totalSeconds ~/ 3600;
    final minutes = (totalSeconds % 3600) ~/ 60;
    final seconds = totalSeconds % 60;
    if (hours > 0) {
      return '${hours.toString()}:${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
    }
    return '${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
  }

  String _phaseLabel(VideoEditPhase phase) {
    return switch (phase) {
      VideoEditPhase.downloading => '元動画をダウンロード中...',
      VideoEditPhase.processing => '動画を変換中...',
      VideoEditPhase.uploading => 'Immich に保存中...',
    };
  }

  @override
  Widget build(BuildContext context) {
    final darkScheme = ref.watch(immichThemeProvider).dark;
    final trimDurationMs = (_endMs - _startMs).clamp(0, _durationMs);
    final maxSlider = _durationMs > _minTrimMs ? _durationMs.toDouble() : _minTrimMs.toDouble();
    final startSlider = _startMs.toDouble().clamp(0.0, maxSlider);
    final endSlider = _endMs.toDouble().clamp(startSlider, maxSlider);

    return PopScope(
      canPop: !_hasChanges && !_isExporting,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) {
          return;
        }
        if (_isExporting) {
          await _cancelExport();
          return;
        }
        final shouldDiscard = await _showDiscardChangesDialog() ?? false;
        if (shouldDiscard && context.mounted) {
          Navigator.of(context).pop(false);
        }
      },
      child: Theme(
        data: getThemeData(colorScheme: darkScheme, locale: context.locale),
        child: Builder(
          builder: (context) => Scaffold(
            appBar: AppBar(
              backgroundColor: Colors.black,
              title: Text(context.t.edit),
              leading: ImmichCloseButton(
                onPressed: _isExporting ? _cancelExport : () => Navigator.of(context).maybePop(),
              ),
              actions: [
                _isExporting
                    ? const Padding(
                        padding: EdgeInsets.all(8.0),
                        child: SizedBox(width: 28, height: 28, child: CircularProgressIndicator(strokeWidth: 2.5)),
                      )
                    : ImmichIconButton(
                        icon: Icons.done_rounded,
                        color: ImmichColor.primary,
                        variant: ImmichVariant.ghost,
                        disabled: !_hasChanges || _durationMs <= 0,
                        onPressed: _onExport,
                      ),
              ],
            ),
            backgroundColor: Colors.black,
            body: Stack(
              children: [
                SafeArea(
                  bottom: false,
                  child: Column(
                    children: [
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                          child: Center(
                            child: _loadError != null
                                ? Padding(
                                    padding: const EdgeInsets.all(24),
                                    child: Text(
                                      _loadError!,
                                      style: const TextStyle(color: Colors.white70),
                                      textAlign: TextAlign.center,
                                    ),
                                  )
                                : _isSourceResolving || _creationParams == null
                                    ? const CircularProgressIndicator(color: Colors.white)
                                    : Stack(
                                        alignment: Alignment.center,
                                        children: [
                                          AndroidView(
                                            viewType: 'app.alextran.immich/video_editor_preview',
                                            creationParams: _creationParams,
                                            creationParamsCodec: const StandardMessageCodec(),
                                            onPlatformViewCreated: _onPreviewCreated,
                                          ),
                                          Positioned.fill(
                                            child: GestureDetector(
                                              behavior: HitTestBehavior.translucent,
                                              onTap: _togglePlay,
                                            ),
                                          ),
                                          if (!_isReady)
                                            const IgnorePointer(
                                              child: CircularProgressIndicator(color: Colors.white),
                                            )
                                          else if (!_isPlaying)
                                            IgnorePointer(
                                              child: Container(
                                                padding: const EdgeInsets.all(14),
                                                decoration: BoxDecoration(
                                                  color: Colors.black.withValues(alpha: 0.45),
                                                  shape: BoxShape.circle,
                                                ),
                                                child: const Icon(
                                                  Icons.play_arrow_rounded,
                                                  color: Colors.white,
                                                  size: 42,
                                                ),
                                              ),
                                            ),
                                        ],
                                      ),
                          ),
                        ),
                      ),
                      AnimatedSize(
                        duration: const Duration(milliseconds: 250),
                        curve: Curves.easeInOut,
                        alignment: Alignment.bottomCenter,
                        clipBehavior: Clip.none,
                        child: Container(
                          width: double.infinity,
                          decoration: BoxDecoration(
                            color: darkScheme.surface,
                            borderRadius: const BorderRadius.only(
                              topLeft: Radius.circular(20),
                              topRight: Radius.circular(20),
                            ),
                          ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Padding(
                                padding: const EdgeInsets.only(left: 20, right: 20, top: 20, bottom: 10),
                                child: Row(
                                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                  children: [
                                    Row(
                                      children: [
                                        ImmichIconButton(
                                          icon: Icons.rotate_left,
                                          variant: ImmichVariant.ghost,
                                          color: ImmichColor.secondary,
                                          disabled: _isExporting,
                                          onPressed: _rotateCCW,
                                        ),
                                        const SizedBox(width: 8),
                                        ImmichIconButton(
                                          icon: Icons.rotate_right,
                                          variant: ImmichVariant.ghost,
                                          color: ImmichColor.secondary,
                                          disabled: _isExporting,
                                          onPressed: _rotateCW,
                                        ),
                                      ],
                                    ),
                                    ImmichIconButton(
                                      icon: _removeAudio ? Icons.volume_off_rounded : Icons.volume_up_rounded,
                                      variant: ImmichVariant.ghost,
                                      color: _removeAudio ? ImmichColor.primary : ImmichColor.secondary,
                                      disabled: _isExporting,
                                      onPressed: _toggleRemoveAudio,
                                    ),
                                    Row(
                                      children: [
                                        ImmichIconButton(
                                          icon: Icons.flip,
                                          variant: ImmichVariant.ghost,
                                          color: ImmichColor.secondary,
                                          disabled: _isExporting,
                                          onPressed: _flipHorizontally,
                                        ),
                                        const SizedBox(width: 8),
                                        Transform.rotate(
                                          angle: pi / 2,
                                          child: ImmichIconButton(
                                            icon: Icons.flip,
                                            variant: ImmichVariant.ghost,
                                            color: ImmichColor.secondary,
                                            disabled: _isExporting,
                                            onPressed: _flipVertically,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                              Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 20),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Row(
                                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                      children: [
                                        Text(
                                          '開始 ${_formatMs(_startMs)}',
                                          style: TextStyle(
                                            color: darkScheme.onSurfaceVariant,
                                            fontSize: 12,
                                            fontFeatures: const [FontFeature.tabularFigures()],
                                          ),
                                        ),
                                        Text(
                                          '長さ ${_formatMs(trimDurationMs)}',
                                          style: TextStyle(
                                            color: darkScheme.onSurface,
                                            fontSize: 13,
                                            fontWeight: FontWeight.w600,
                                            fontFeatures: const [FontFeature.tabularFigures()],
                                          ),
                                        ),
                                        Text(
                                          '終了 ${_formatMs(_endMs)}',
                                          style: TextStyle(
                                            color: darkScheme.onSurfaceVariant,
                                            fontSize: 12,
                                            fontFeatures: const [FontFeature.tabularFigures()],
                                          ),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 6),
                                    if (_durationMs > 0)
                                      ValueListenableBuilder<int>(
                                        valueListenable: _positionMsNotifier,
                                        builder: (context, posMs, _) {
                                          final startFrac = (_startMs / _durationMs).clamp(0.0, 1.0);
                                          final endFrac = (_endMs / _durationMs).clamp(startFrac, 1.0);
                                          final posFrac = (posMs / _durationMs).clamp(0.0, 1.0);
                                          return Padding(
                                            padding: const EdgeInsets.symmetric(horizontal: 20),
                                            child: SizedBox(
                                              height: 10,
                                              child: LayoutBuilder(
                                                builder: (context, constraints) {
                                                  final w = constraints.maxWidth;
                                                  final headX = (posFrac * w - 1.5).clamp(0.0, (w - 3.0).clamp(0.0, w));
                                                  return Stack(
                                                    alignment: Alignment.centerLeft,
                                                    children: [
                                                      Container(
                                                        height: 3,
                                                        width: w,
                                                        decoration: BoxDecoration(
                                                          color: darkScheme.onSurface.withValues(alpha: 0.15),
                                                          borderRadius: BorderRadius.circular(2),
                                                        ),
                                                      ),
                                                      Positioned(
                                                        left: startFrac * w,
                                                        width: ((endFrac - startFrac) * w).clamp(0.0, w),
                                                        child: Container(
                                                          height: 3,
                                                          decoration: BoxDecoration(
                                                            color: context.primaryColor.withValues(alpha: 0.65),
                                                            borderRadius: BorderRadius.circular(2),
                                                          ),
                                                        ),
                                                      ),
                                                      Positioned(
                                                        left: headX,
                                                        child: Container(
                                                          width: 3,
                                                          height: 10,
                                                          decoration: BoxDecoration(
                                                            color: Colors.white,
                                                            borderRadius: BorderRadius.circular(2),
                                                          ),
                                                        ),
                                                      ),
                                                    ],
                                                  );
                                                },
                                              ),
                                            ),
                                          );
                                        },
                                      ),
                                    RangeSlider(
                                      values: RangeValues(startSlider, endSlider),
                                      min: 0.0,
                                      max: maxSlider,
                                      activeColor: context.primaryColor,
                                      inactiveColor: darkScheme.onSurface.withValues(alpha: 0.2),
                                      onChanged: (_durationMs > _minTrimMs && !_isExporting)
                                          ? (values) {
                                              final newStart = values.start.round();
                                              final newEnd = values.end.round();
                                              if (newEnd - newStart < _minTrimMs) {
                                                return;
                                              }
                                              if (newStart == _startMs && newEnd == _endMs) {
                                                return;
                                              }
                                              final movedStart = newStart != _startMs;
                                              final target = movedStart ? newStart : newEnd;
                                              _lastDraggedHandleMs = target;
                                              setState(() {
                                                _startMs = newStart;
                                                _endMs = newEnd;
                                              });
                                              if (_isPlaying) {
                                                unawaited(_pausePreview());
                                              }
                                              unawaited(_syncTrimRange());
                                              _schedulePreviewSeek(target, exact: false);
                                            }
                                          : null,
                                      onChangeEnd: (_durationMs > _minTrimMs && !_isExporting)
                                          ? (_) {
                                              _seekThrottleTimer?.cancel();
                                              _pendingSeekMs = null;
                                              final target = _lastDraggedHandleMs;
                                              _lastDraggedHandleMs = null;
                                              if (target != null) {
                                                unawaited(_seekPreview(target, exact: true));
                                              }
                                            }
                                          : null,
                                    ),
                                    Row(
                                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                      children: [
                                        Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            _FineTuneChip(
                                              label: '-1s',
                                              onTap: (_durationMs > 0 && !_isExporting)
                                                  ? () => _adjustStart(-1000)
                                                  : null,
                                            ),
                                            const SizedBox(width: 6),
                                            _FineTuneChip(
                                              label: '+1s',
                                              onTap: (_durationMs > 0 && !_isExporting)
                                                  ? () => _adjustStart(1000)
                                                  : null,
                                            ),
                                          ],
                                        ),
                                        Flexible(
                                          child: Padding(
                                            padding: const EdgeInsets.symmetric(horizontal: 6),
                                            child: Text(
                                              (!_hasTransform &&
                                                      !_removeAudio &&
                                                      _durationMs > 0 &&
                                                      (_startMs > 0 || _endMs < _durationMs))
                                                  ? '高速カット'
                                                  : '$_rotationDegrees°${(_flipHorizontal || _flipVertical) ? '・反転' : ''}${_removeAudio ? '・無音' : ''}',
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              textAlign: TextAlign.center,
                                              style: TextStyle(
                                                color: darkScheme.onSurfaceVariant,
                                                fontSize: 12,
                                                fontFeatures: const [FontFeature.tabularFigures()],
                                              ),
                                            ),
                                          ),
                                        ),
                                        Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            _FineTuneChip(
                                              label: '-1s',
                                              onTap: (_durationMs > 0 && !_isExporting)
                                                  ? () => _adjustEnd(-1000)
                                                  : null,
                                            ),
                                            const SizedBox(width: 6),
                                            _FineTuneChip(
                                              label: '+1s',
                                              onTap: (_durationMs > 0 && !_isExporting)
                                                  ? () => _adjustEnd(1000)
                                                  : null,
                                            ),
                                          ],
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                              Padding(
                                padding: const EdgeInsets.only(bottom: 36, left: 24, right: 24, top: 8),
                                child: Row(
                                  children: [
                                    if (widget.currentAlbum != null)
                                      Expanded(
                                        child: Align(
                                          alignment: Alignment.centerLeft,
                                          child: InkWell(
                                            onTap: _isExporting
                                                ? null
                                                : () => setState(() => _addToCurrentAlbum = !_addToCurrentAlbum),
                                            borderRadius: BorderRadius.circular(8),
                                            child: Padding(
                                              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                                              child: Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  Icon(
                                                    _addToCurrentAlbum
                                                        ? Icons.check_box_rounded
                                                        : Icons.check_box_outline_blank_rounded,
                                                    size: 20,
                                                    color: _addToCurrentAlbum
                                                        ? context.primaryColor
                                                        : darkScheme.onSurfaceVariant,
                                                  ),
                                                  const SizedBox(width: 6),
                                                  Flexible(
                                                    child: Text(
                                                      '「${widget.currentAlbum!.name}」に追加',
                                                      maxLines: 1,
                                                      overflow: TextOverflow.ellipsis,
                                                      style: TextStyle(
                                                        color: darkScheme.onSurfaceVariant,
                                                        fontSize: 12,
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ),
                                        ),
                                      )
                                    else
                                      const Spacer(),
                                    const SizedBox(width: 8),
                                    ImmichTextButton(
                                      labelText: context.t.reset,
                                      onPressed: _resetAll,
                                      variant: ImmichVariant.ghost,
                                      expanded: false,
                                      disabled: !_hasChanges || _isExporting,
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                if (_isExporting)
                  Positioned.fill(
                    child: ColoredBox(
                      color: Colors.black.withValues(alpha: 0.72),
                      child: Center(
                        child: Container(
                          margin: const EdgeInsets.symmetric(horizontal: 32),
                          padding: const EdgeInsets.all(24),
                          decoration: BoxDecoration(
                            color: darkScheme.surface,
                            borderRadius: BorderRadius.circular(16),
                          ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                _phaseLabel(_exportPhase),
                                style: TextStyle(
                                  color: darkScheme.onSurface,
                                  fontSize: 15,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              const SizedBox(height: 16),
                              LinearProgressIndicator(
                                value: _exportProgress > 0 ? _exportProgress : null,
                                color: context.primaryColor,
                                backgroundColor: darkScheme.onSurface.withValues(alpha: 0.15),
                              ),
                              const SizedBox(height: 10),
                              Text(
                                '${(_exportProgress * 100).round()}%',
                                style: TextStyle(
                                  color: darkScheme.onSurfaceVariant,
                                  fontSize: 13,
                                  fontFeatures: const [FontFeature.tabularFigures()],
                                ),
                              ),
                              const SizedBox(height: 14),
                              ImmichTextButton(
                                labelText: context.t.cancel,
                                onPressed: _cancelExport,
                                variant: ImmichVariant.ghost,
                                expanded: false,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _FineTuneChip extends StatelessWidget {
  final String label;
  final VoidCallback? onTap;

  const _FineTuneChip({required this.label, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null;
    final colorScheme = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: colorScheme.onSurface.withValues(alpha: 0.1),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: enabled ? colorScheme.onSurface : colorScheme.onSurface.withValues(alpha: 0.35),
            fontSize: 12,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ),
    );
  }
}
