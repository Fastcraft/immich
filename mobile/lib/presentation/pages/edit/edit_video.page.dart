import 'dart:async';

import 'package:flutter/material.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/extensions/platform_extensions.dart';
import 'package:immich_mobile/providers/infrastructure/asset.provider.dart';
import 'package:immich_mobile/providers/infrastructure/settings.provider.dart';
import 'package:immich_mobile/providers/infrastructure/storage.provider.dart';
import 'package:immich_mobile/services/api.service.dart';
import 'package:immich_mobile/services/video_editor.service.dart';
import 'package:native_video_player/native_video_player.dart';

class EditVideoPage extends ConsumerStatefulWidget {
  final BaseAsset asset;

  const EditVideoPage({super.key, required this.asset});

  @override
  ConsumerState<EditVideoPage> createState() => _EditVideoPageState();
}

class _EditVideoPageState extends ConsumerState<EditVideoPage> {
  static const int _minTrimMs = 500;

  NativeVideoPlayerController? _controller;
  bool _isReady = false;
  bool _isPlaying = false;
  String? _loadError;

  int _durationMs = 0;
  int _positionMs = 0;
  int _startMs = 0;
  int _endMs = 0;
  int _quarterTurns = 0; // clockwise 90° increments: 0, 1, 2, 3

  bool _isExporting = false;
  VideoEditPhase _exportPhase = VideoEditPhase.downloading;
  double _exportProgress = 0.0;

  bool get _hasChanges =>
      _durationMs > 0 && (_startMs > 0 || _endMs < _durationMs || _quarterTurns != 0);

  @override
  void initState() {
    super.initState();
    final initialDuration = widget.asset.durationMs ?? 0;
    if (initialDuration > 0) {
      _durationMs = initialDuration;
      _endMs = initialDuration;
    }
  }

  @override
  void dispose() {
    _removeListeners();
    _controller = null;
    super.dispose();
  }

  void _removeListeners() {
    _controller?.onPlaybackPositionChanged.removeListener(_onPositionChanged);
    _controller?.onPlaybackStatusChanged.removeListener(_onStatusChanged);
    _controller?.onPlaybackReady.removeListener(_onReady);
    _controller?.onPlaybackEnded.removeListener(_onEnded);
  }

  Future<VideoSource?> _createSource() async {
    final asset = widget.asset;
    if (asset.hasLocal) {
      final localId = asset is LocalAsset ? asset.id : (asset as RemoteAsset).localId;
      if (localId != null) {
        final localAsset = await ref.read(assetServiceProvider).getLocalAsset(localId);
        if (localAsset != null) {
          final file = await ref.read(storageRepositoryProvider).getFileForAsset(localAsset.id);
          // ignore: avoid_slow_async_io
          if (file != null && await file.exists()) {
            return VideoSource.init(
              path: CurrentPlatform.isAndroid ? file.uri.toString() : file.path,
              type: VideoSourceType.file,
            );
          }
        }
      }
    }

    if (asset is! RemoteAsset) {
      return null;
    }

    final serverEndpoint = Store.tryGet(StoreKey.serverEndpoint);
    if (serverEndpoint == null || serverEndpoint.isEmpty) {
      return null;
    }

    final isOriginalVideo = ref.read(appConfigProvider).viewer.loadOriginalVideo;
    final postfixUrl = isOriginalVideo ? 'original' : 'video/playback';
    final assetId = asset.livePhotoVideoId ?? asset.id;
    final videoUrl = '$serverEndpoint/assets/$assetId/$postfixUrl';

    return VideoSource.init(
      path: videoUrl,
      type: VideoSourceType.network,
      headers: ApiService.getRequestHeaders(),
    );
  }

  Future<void> _initController(NativeVideoPlayerController controller) async {
    if (_controller != null || !mounted) {
      return;
    }
    _controller = controller;
    controller.onPlaybackPositionChanged.addListener(_onPositionChanged);
    controller.onPlaybackStatusChanged.addListener(_onStatusChanged);
    controller.onPlaybackReady.addListener(_onReady);
    controller.onPlaybackEnded.addListener(_onEnded);

    try {
      final source = await _createSource();
      if (!mounted || _controller != controller) {
        return;
      }
      if (source == null) {
        setState(() => _loadError = '動画ソースを読み込めませんでした');
        return;
      }
      await controller.loadVideoSource(source);
    } catch (e) {
      if (mounted) {
        setState(() => _loadError = '動画の読み込みに失敗しました: $e');
      }
    }
  }

  void _onReady() {
    if (!mounted) {
      return;
    }
    final duration = _controller?.videoInfo?.duration ?? 0;
    setState(() {
      _isReady = true;
      if (duration > 0) {
        final wasUninitialized = _durationMs <= 0 || _endMs >= _durationMs;
        _durationMs = duration;
        if (wasUninitialized) {
          _endMs = duration;
        } else {
          _endMs = _endMs.clamp(_minTrimMs, duration);
        }
        _startMs = _startMs.clamp(0, (_endMs - _minTrimMs).clamp(0, duration));
      }
    });
  }

  void _onStatusChanged() {
    if (!mounted) {
      return;
    }
    final status = _controller?.playbackInfo?.status;
    setState(() {
      _isPlaying = status == PlaybackStatus.playing;
    });
  }

  void _onPositionChanged() {
    if (!mounted) {
      return;
    }
    final pos = _controller?.playbackInfo?.position ?? 0;
    if (_isPlaying && _endMs > _startMs && pos >= _endMs) {
      unawaited(_controller?.seekTo(_startMs));
      return;
    }
    setState(() => _positionMs = pos);
  }

  void _onEnded() {
    if (!mounted) {
      return;
    }
    unawaited(_controller?.seekTo(_startMs));
    setState(() => _isPlaying = false);
  }

  Future<void> _togglePlay() async {
    final c = _controller;
    if (c == null || !_isReady) {
      return;
    }
    if (_isPlaying) {
      await c.pause();
    } else {
      if (_positionMs < _startMs || _positionMs >= _endMs - 100) {
        await c.seekTo(_startMs);
      }
      await c.play();
    }
  }

  void _rotateLeft() {
    setState(() => _quarterTurns = (_quarterTurns + 3) % 4);
  }

  void _rotateRight() {
    setState(() => _quarterTurns = (_quarterTurns + 1) % 4);
  }

  void _resetRotation() {
    setState(() => _quarterTurns = 0);
  }

  void _adjustStart(int deltaMs) {
    if (_durationMs <= 0) {
      return;
    }
    final maxStart = (_endMs - _minTrimMs).clamp(0, _durationMs);
    final next = (_startMs + deltaMs).clamp(0, maxStart);
    setState(() => _startMs = next);
    unawaited(_controller?.seekTo(next));
  }

  void _adjustEnd(int deltaMs) {
    if (_durationMs <= 0) {
      return;
    }
    final minEnd = (_startMs + _minTrimMs).clamp(0, _durationMs);
    final next = (_endMs + deltaMs).clamp(minEnd, _durationMs);
    setState(() => _endMs = next);
    unawaited(_controller?.seekTo(next));
  }

  Future<void> _onExport() async {
    if (!_hasChanges || _isExporting || _durationMs <= 0) {
      return;
    }

    await _controller?.pause();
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
      rotationDegrees: _quarterTurns * 90,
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

    setState(() => _isExporting = false);

    if (result.cancelled) {
      return;
    }

    if (result.success) {
      Navigator.of(context).pop(true);
      return;
    }

    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        content: Text('保存に失敗しました: ${result.errorMessage ?? ''}'),
        duration: const Duration(seconds: 4),
      ),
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
    final trimDurationMs = (_endMs - _startMs).clamp(0, _durationMs);
    final maxSlider = _durationMs > _minTrimMs ? _durationMs.toDouble() : _minTrimMs.toDouble();
    final startSlider = _startMs.toDouble().clamp(0.0, maxSlider);
    final endSlider = _endMs.toDouble().clamp(startSlider, maxSlider);

    return PopScope(
      canPop: !_isExporting,
      onPopInvokedWithResult: (didPop, _) async {
        if (!didPop && _isExporting) {
          await _cancelExport();
        }
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          backgroundColor: Colors.black,
          foregroundColor: Colors.white,
          title: const Text('動画を編集'),
          leading: IconButton(
            icon: const Icon(Icons.close_rounded),
            onPressed: _isExporting ? _cancelExport : () => Navigator.of(context).pop(false),
          ),
          actions: [
            TextButton(
              onPressed: (_hasChanges && !_isExporting && _durationMs > 0) ? _onExport : null,
              child: Text(
                '保存',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: (_hasChanges && !_isExporting && _durationMs > 0)
                      ? Colors.lightBlueAccent
                      : Colors.white38,
                ),
              ),
            ),
            const SizedBox(width: 4),
          ],
        ),
        body: Stack(
          children: [
            Column(
              children: [
                Expanded(
                  child: GestureDetector(
                    onTap: _togglePlay,
                    behavior: HitTestBehavior.opaque,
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
                          : Stack(
                              alignment: Alignment.center,
                              children: [
                                RotatedBox(
                                  quarterTurns: _quarterTurns,
                                  child: NativeVideoPlayerView(onViewReady: _initController),
                                ),
                                if (!_isReady)
                                  const CircularProgressIndicator(color: Colors.white)
                                else if (!_isPlaying)
                                  Container(
                                    padding: const EdgeInsets.all(14),
                                    decoration: BoxDecoration(
                                      color: Colors.black.withValues(alpha: 0.45),
                                      shape: BoxShape.circle,
                                    ),
                                    child: const Icon(Icons.play_arrow_rounded, color: Colors.white, size: 42),
                                  ),
                              ],
                            ),
                    ),
                  ),
                ),
                Container(
                  color: const Color(0xFF141414),
                  child: SafeArea(
                    top: false,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          // Rotation controls
                          Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              IconButton(
                                onPressed: _isExporting ? null : _rotateLeft,
                                icon: const Icon(Icons.rotate_left_rounded, color: Colors.white),
                                tooltip: '左に90°回転',
                              ),
                              const SizedBox(width: 8),
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                                decoration: BoxDecoration(
                                  color: Colors.white12,
                                  borderRadius: BorderRadius.circular(14),
                                ),
                                child: Text(
                                  '${_quarterTurns * 90}°',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontWeight: FontWeight.w600,
                                    fontFeatures: [FontFeature.tabularFigures()],
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              IconButton(
                                onPressed: _isExporting ? null : _rotateRight,
                                icon: const Icon(Icons.rotate_right_rounded, color: Colors.white),
                                tooltip: '右に90°回転',
                              ),
                              if (_quarterTurns != 0) ...[
                                const SizedBox(width: 4),
                                TextButton(
                                  onPressed: _isExporting ? null : _resetRotation,
                                  child: const Text('リセット', style: TextStyle(color: Colors.white70)),
                                ),
                              ],
                            ],
                          ),
                          const Divider(color: Colors.white12, height: 18),
                          // Trim time summary
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Text(
                                '開始 ${_formatMs(_startMs)}',
                                style: const TextStyle(
                                  color: Colors.white70,
                                  fontSize: 13,
                                  fontFeatures: [FontFeature.tabularFigures()],
                                ),
                              ),
                              Text(
                                '長さ ${_formatMs(trimDurationMs)}',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600,
                                  fontFeatures: [FontFeature.tabularFigures()],
                                ),
                              ),
                              Text(
                                '終了 ${_formatMs(_endMs)}',
                                style: const TextStyle(
                                  color: Colors.white70,
                                  fontSize: 13,
                                  fontFeatures: [FontFeature.tabularFigures()],
                                ),
                              ),
                            ],
                          ),
                          RangeSlider(
                            values: RangeValues(startSlider, endSlider),
                            min: 0.0,
                            max: maxSlider,
                            activeColor: Colors.lightBlueAccent,
                            inactiveColor: Colors.white24,
                            onChanged: (_durationMs > _minTrimMs && !_isExporting)
                                ? (values) {
                                    final newStart = values.start.round();
                                    final newEnd = values.end.round();
                                    if (newEnd - newStart < _minTrimMs) {
                                      return;
                                    }
                                    final movedStart = newStart != _startMs;
                                    setState(() {
                                      _startMs = newStart;
                                      _endMs = newEnd;
                                    });
                                    if (_isPlaying) {
                                      unawaited(_controller?.pause());
                                    }
                                    unawaited(_controller?.seekTo(movedStart ? newStart : newEnd));
                                  }
                                : null,
                          ),
                          // Fine-tune +/- 1s buttons
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  _FineTuneChip(
                                    label: '-1s',
                                    onTap: _durationMs > 0 ? () => _adjustStart(-1000) : null,
                                  ),
                                  const SizedBox(width: 6),
                                  _FineTuneChip(
                                    label: '+1s',
                                    onTap: _durationMs > 0 ? () => _adjustStart(1000) : null,
                                  ),
                                ],
                              ),
                              const Text(
                                '元の日時を引き継いで新規保存',
                                style: TextStyle(color: Colors.white54, fontSize: 11),
                              ),
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  _FineTuneChip(
                                    label: '-1s',
                                    onTap: _durationMs > 0 ? () => _adjustEnd(-1000) : null,
                                  ),
                                  const SizedBox(width: 6),
                                  _FineTuneChip(
                                    label: '+1s',
                                    onTap: _durationMs > 0 ? () => _adjustEnd(1000) : null,
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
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
                        color: const Color(0xFF1F1F1F),
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            _phaseLabel(_exportPhase),
                            style: const TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w600),
                          ),
                          const SizedBox(height: 16),
                          LinearProgressIndicator(
                            value: _exportProgress > 0 ? _exportProgress : null,
                            color: Colors.lightBlueAccent,
                            backgroundColor: Colors.white24,
                          ),
                          const SizedBox(height: 10),
                          Text(
                            '${(_exportProgress * 100).round()}%',
                            style: const TextStyle(
                              color: Colors.white70,
                              fontSize: 13,
                              fontFeatures: [FontFeature.tabularFigures()],
                            ),
                          ),
                          const SizedBox(height: 14),
                          TextButton(
                            onPressed: _cancelExport,
                            child: const Text('キャンセル', style: TextStyle(color: Colors.white70)),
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
    );
  }
}

class _FineTuneChip extends StatelessWidget {
  final String label;
  final VoidCallback? onTap;

  const _FineTuneChip({required this.label, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: Colors.white12,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: onTap != null ? Colors.white : Colors.white38,
            fontSize: 12,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ),
    );
  }
}
