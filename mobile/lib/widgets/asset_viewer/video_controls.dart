import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:async/async.dart';
import 'package:flutter/material.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/constants/colors.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/domain/models/settings_key.dart';
import 'package:immich_mobile/extensions/duration_extensions.dart';
import 'package:immich_mobile/models/cast/cast_manager_state.dart';
import 'package:immich_mobile/providers/asset_viewer/asset_viewer.provider.dart';
import 'package:immich_mobile/providers/asset_viewer/video_player_provider.dart';
import 'package:immich_mobile/providers/cast.provider.dart';
import 'package:immich_mobile/providers/infrastructure/album.provider.dart';
import 'package:immich_mobile/providers/infrastructure/current_album.provider.dart';
import 'package:immich_mobile/providers/infrastructure/settings.provider.dart';
import 'package:immich_mobile/services/video_frame_capture.service.dart';
import 'package:immich_mobile/widgets/asset_viewer/animated_play_pause.dart';

class VideoControls extends ConsumerStatefulWidget {
  final String videoPlayerName;
  final BaseAsset? asset;

  static const List<Shadow> _controlShadows = [Shadow(color: Colors.black87, blurRadius: 6, offset: Offset(0, 1))];

  const VideoControls({super.key, required this.videoPlayerName, this.asset});

  @override
  ConsumerState<VideoControls> createState() => _VideoControlsState();
}

class _VideoControlsState extends ConsumerState<VideoControls> {
  late final RestartableTimer _hideTimer;
  bool _isCapturing = false;

  AutoDisposeStateNotifierProvider<VideoPlayerNotifier, VideoPlayerState> get _provider =>
      videoPlayerProvider(widget.videoPlayerName);

  @override
  void initState() {
    super.initState();
    _hideTimer = RestartableTimer(const Duration(seconds: 5), _onHideTimer);
  }

  @override
  void didUpdateWidget(covariant VideoControls oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.videoPlayerName != widget.videoPlayerName) {
      _hideTimer.reset();
    }
  }

  @override
  void dispose() {
    _hideTimer.cancel();
    super.dispose();
  }

  void _onHideTimer() {
    if (!mounted) {
      return;
    }
    if (ref.read(_provider).status == VideoPlaybackStatus.playing) {
      ref.read(assetViewerProvider.notifier).setControls(false);
    }
  }

  void _toggle(bool isCasting) {
    if (isCasting) {
      ref.read(castProvider.notifier).toggle();
      return;
    }

    ref.read(_provider.notifier).toggle();
  }

  void _onSeek(bool isCasting, double value) {
    final seekTo = Duration(microseconds: value.toInt());

    if (isCasting) {
      ref.read(castProvider.notifier).seekTo(seekTo);
      return;
    }

    ref.read(_provider.notifier).seekTo(seekTo);
  }

  Future<void> _captureFrame() async {
    final asset = widget.asset;
    if (_isCapturing || asset == null) {
      return;
    }

    _hideTimer.reset();
    setState(() => _isCapturing = true);

    final VideoFrameCaptureResult result;
    try {
      final position = ref.read(_provider.notifier).effectivePosition;
      result = await ref.read(videoFrameCaptureServiceProvider).captureAndUpload(
        asset: asset,
        position: position,
      );
    } finally {
      if (mounted) {
        setState(() => _isCapturing = false);
      }
    }

    if (!mounted) {
      return;
    }

    _hideTimer.reset();
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger != null) {
      final currentAlbum = ref.read(currentRemoteAlbumProvider);
      final remoteAssetId = result.remoteAssetId;
      final canAddToAlbum = result.success && currentAlbum != null && remoteAssetId != null;
      final remoteAlbumNotifier = canAddToAlbum ? ref.read(remoteAlbumProvider.notifier) : null;
      final message = result.success
          ? 'フレームを保存しました (${result.width}x${result.height})${result.usedFallback ? ' ※再生用画質' : ''}'
          : 'フレームの保存に失敗しました: ${result.errorMessage ?? ''}';
      messenger.showSnackBar(
        SnackBar(
          content: Text(message),
          duration: Duration(seconds: canAddToAlbum ? 5 : 3),
          action: canAddToAlbum && remoteAlbumNotifier != null
              ? SnackBarAction(
                  label: 'アルバムに追加',
                  onPressed: () {
                    unawaited(
                      remoteAlbumNotifier
                          .addAssets(currentAlbum.id, [remoteAssetId])
                          .then((_) {})
                          .catchError((_) {}),
                    );
                  },
                )
              : null,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final isCasting = ref.watch(castProvider.select((c) => c.isCasting));
    final castState = isCasting ? ref.watch(castProvider.select((c) => c.castState)) : CastState.idle;

    final (position, duration) = isCasting
        ? ref.watch(castProvider.select((c) => (c.currentTime, c.duration)))
        : ref.watch(_provider.select((v) => (v.position, v.duration)));

    final videoStatus = ref.watch(_provider.select((v) => v.status));
    final playbackSpeed = ref.watch(_provider.select((v) => v.playbackSpeed));
    final isMuted = ref.watch(_provider.select((v) => v.isMuted));
    final skipSeconds = ref.watch(appConfigProvider.select((c) => c.viewer.skipSeconds));
    final isPlaying = isCasting
        ? castState == CastState.playing
        : videoStatus == VideoPlaybackStatus.playing || videoStatus == VideoPlaybackStatus.buffering;
    final isFinished = !isCasting && videoStatus == VideoPlaybackStatus.completed;

    final speedLabel = playbackSpeed == playbackSpeed.roundToDouble()
        ? '${playbackSpeed.toStringAsFixed(0)}x'
        : '${playbackSpeed}x';

    ref.listen(assetViewerProvider.select((v) => v.showingControls), (prev, showing) {
      if (showing && prev != showing) {
        _hideTimer.reset();
      }
    });
    ref.listen(_provider.select((v) => v.status), (_, _) => _hideTimer.reset());

    final notifier = ref.watch(_provider.notifier);
    final isLoaded = duration != Duration.zero;
    final maxDuration = max(duration.inMicroseconds.toDouble(), 1.0);
    final sliderValue = position.inMicroseconds.toDouble().clamp(0.0, maxDuration);

    return Padding(
      padding: const EdgeInsets.only(left: 12, right: 12, bottom: 12),
      child: Column(
        spacing: 4,
        children: [
          if (!isCasting && !isPlaying && isLoaded && Platform.isAndroid && widget.asset != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 2),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: () {
                      _hideTimer.reset();
                      notifier.seekRelative(const Duration(milliseconds: -100), fallbackDuration: duration);
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.5),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: Colors.white.withValues(alpha: 0.3), width: 0.8),
                      ),
                      child: const Text(
                        '-0.1s',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          fontFeatures: [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  InkWell(
                    borderRadius: BorderRadius.circular(10),
                    onTap: () {
                      _hideTimer.reset();
                      notifier.seekRelative(const Duration(milliseconds: 100), fallbackDuration: duration);
                    },
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.5),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: Colors.white.withValues(alpha: 0.3), width: 0.8),
                      ),
                      child: const Text(
                        '+0.1s',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          fontFeatures: [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          Row(
            children: [
              IconButton(
                iconSize: 30,
                padding: const EdgeInsets.all(6),
                constraints: const BoxConstraints(),
                style: IconButton.styleFrom(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                icon: isFinished
                    ? const Icon(Icons.replay, color: Colors.white, shadows: VideoControls._controlShadows)
                    : AnimatedPlayPause(
                        color: Colors.white,
                        playing: isPlaying,
                        shadows: VideoControls._controlShadows,
                      ),
                onPressed: () => _toggle(isCasting),
              ),
              if (!isCasting) ...[
                IconButton(
                  iconSize: 22,
                  padding: const EdgeInsets.all(5),
                  constraints: const BoxConstraints(),
                  style: IconButton.styleFrom(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                  icon: Icon(
                    isMuted ? Icons.volume_off_rounded : Icons.volume_up_rounded,
                    color: Colors.white,
                    shadows: VideoControls._controlShadows,
                  ),
                  onPressed: () {
                    _hideTimer.reset();
                    unawaited(notifier.toggleMute());
                  },
                ),
                const SizedBox(width: 4),
                PopupMenuButton<double>(
                  initialValue: playbackSpeed,
                  padding: EdgeInsets.zero,
                  onOpened: _hideTimer.reset,
                  onSelected: (speed) {
                    _hideTimer.reset();
                    unawaited(notifier.setPlaybackSpeed(speed));
                  },
                  itemBuilder: (context) => const [0.5, 1.0, 1.25, 1.5, 2.0]
                      .map(
                        (speed) => PopupMenuItem<double>(
                          value: speed,
                          child: Text(
                            speed == speed.roundToDouble() ? '${speed.toStringAsFixed(0)}.0x' : '${speed}x',
                            style: TextStyle(fontWeight: playbackSpeed == speed ? FontWeight.bold : FontWeight.normal),
                          ),
                        ),
                      )
                      .toList(growable: false),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.45),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: Colors.white.withValues(alpha: 0.3), width: 0.8),
                    ),
                    child: Text(
                      speedLabel,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                PopupMenuButton<int>(
                  initialValue: skipSeconds,
                  padding: EdgeInsets.zero,
                  onOpened: _hideTimer.reset,
                  onSelected: (seconds) {
                    _hideTimer.reset();
                    unawaited(ref.read(settingsProvider).write(SettingsKey.viewerSkipSeconds, seconds));
                  },
                  itemBuilder: (context) => const [5, 10, 15, 30]
                      .map(
                        (seconds) => PopupMenuItem<int>(
                          value: seconds,
                          child: Text(
                            '±${seconds}s',
                            style: TextStyle(fontWeight: skipSeconds == seconds ? FontWeight.bold : FontWeight.normal),
                          ),
                        ),
                      )
                      .toList(growable: false),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.45),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: Colors.white.withValues(alpha: 0.3), width: 0.8),
                    ),
                    child: Text(
                      '±${skipSeconds}s',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ),
                if (Platform.isAndroid && widget.asset != null) ...[
                  const SizedBox(width: 4),
                  IconButton(
                    iconSize: 22,
                    padding: const EdgeInsets.all(6),
                    constraints: const BoxConstraints(),
                    style: IconButton.styleFrom(tapTargetSize: MaterialTapTargetSize.shrinkWrap),
                    tooltip: 'フレームを画像として保存',
                    icon: _isCapturing
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                          )
                        : const Icon(
                            Icons.photo_camera_outlined,
                            color: Colors.white,
                            shadows: VideoControls._controlShadows,
                          ),
                    onPressed: _isCapturing ? null : _captureFrame,
                  ),
                ],
              ],
              const SizedBox(width: 6),
              Expanded(
                child: Align(
                  alignment: Alignment.centerRight,
                  child: IgnorePointer(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerRight,
                      child: Text(
                        "${position.format()} / ${duration.format()}",
                        style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.w500,
                          fontFeatures: [FontFeature.tabularFigures()],
                          shadows: VideoControls._controlShadows,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
          Slider(
            value: sliderValue,
            min: 0,
            max: maxDuration,
            thumbColor: Colors.white,
            activeColor: Colors.white,
            inactiveColor: whiteOpacity75,
            padding: EdgeInsets.zero,
            onChangeStart: (_) {
              _hideTimer.reset();
              notifier.hold();
            },
            onChangeEnd: (_) {
              _hideTimer.reset();
              notifier.release();
            },
            onChanged: isLoaded
                ? (value) {
                    _hideTimer.reset();
                    _onSeek(isCasting, value);
                  }
                : null,
          ),
        ],
      ),
    );
  }
}
