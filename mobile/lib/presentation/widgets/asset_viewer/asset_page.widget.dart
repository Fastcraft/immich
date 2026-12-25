import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:auto_route/auto_route.dart';
import 'package:flutter/gestures.dart' show Drag, kTouchSlop;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/domain/models/events.model.dart';
import 'package:immich_mobile/domain/services/timeline.service.dart';
import 'package:immich_mobile/domain/utils/event_stream.dart';
import 'package:immich_mobile/extensions/build_context_extensions.dart';
import 'package:immich_mobile/extensions/scroll_extensions.dart';
import 'package:immich_mobile/presentation/widgets/asset_viewer/asset_details.widget.dart';
import 'package:immich_mobile/presentation/widgets/asset_viewer/asset_stack.provider.dart';
import 'package:immich_mobile/presentation/widgets/asset_viewer/asset_stack.widget.dart';
import 'package:immich_mobile/presentation/widgets/asset_viewer/ocr_overlay.widget.dart';
import 'package:immich_mobile/presentation/widgets/asset_viewer/video_playback_feedback.widget.dart';
import 'package:immich_mobile/presentation/widgets/asset_viewer/video_viewer.widget.dart';
import 'package:immich_mobile/presentation/widgets/images/image_provider.dart';
import 'package:immich_mobile/presentation/widgets/images/progressive_image.widget.dart';
import 'package:immich_mobile/presentation/widgets/images/thumbnail.widget.dart';
import 'package:immich_mobile/providers/asset_viewer/asset_viewer.provider.dart';
import 'package:immich_mobile/providers/asset_viewer/is_motion_video_playing.provider.dart';
import 'package:immich_mobile/providers/asset_viewer/video_player_provider.dart';
import 'package:immich_mobile/providers/infrastructure/settings.provider.dart';
import 'package:immich_mobile/providers/infrastructure/timeline.provider.dart';
import 'package:immich_mobile/providers/view_intent/view_intent_file_path.provider.dart';
import 'package:immich_mobile/widgets/common/immich_loading_indicator.dart';
import 'package:immich_mobile/widgets/photo_view/photo_view.dart';

enum _DragIntent { none, scroll, dismiss, brightness, volume }

class AssetPage extends ConsumerStatefulWidget {
  final int index;
  final int heroOffset;
  final void Function(int direction)? onTapNavigate;

  const AssetPage({super.key, required this.index, required this.heroOffset, this.onTapNavigate});

  @override
  ConsumerState createState() => _AssetPageState();
}

class _AssetPageState extends ConsumerState<AssetPage> {
  PhotoViewControllerBase? _viewController;
  StreamSubscription? _scaleBoundarySub;
  StreamSubscription? _eventSubscription;

  AssetViewerStateNotifier get _viewer => ref.read(assetViewerProvider.notifier);

  late PhotoViewControllerValue _initialPhotoViewState;

  bool _showingDetails = false;
  bool _isZoomed = false;
  bool _restoreControlsAfterZoom = false;
  // Frozen during dismiss drag + settle to prevent widget tree swap mid-animation.
  bool _wasMotionPlayingAtDismiss = false;
  bool _isDismissAnimating = false;

  final _scrollController = SnapScrollController();
  double _snapOffset = 0.0;
  static const double _maxImagePixelSize = 12.0;

  final _feedbackController = VideoPlaybackFeedbackController();
  bool _isSkipFeedbackActive = false;
  bool _isFastForwarding = false;
  String? _fastForwardingAssetId;
  bool _isLoadingAsset = false;
  Offset? _lastDoubleTapDownPosition;

  static const _viewerControlsChannel = MethodChannel('app.alextran.immich/viewer_controls');

  DragStartDetails? _dragStart;
  _DragIntent _dragIntent = _DragIntent.none;
  Drag? _drag;

  _DragIntent? _hudType;
  double _hudValue = 0.5;
  bool _gestureInitialized = false;
  double _pendingGestureDelta = 0.0;
  double? _lastSentGestureValue;
  Timer? _hudHideTimer;

  BaseAsset? _asset;

  BaseAsset? _activeDisplayAsset() {
    final base = _asset;
    if (base == null) {
      return null;
    }
    final showAssetStack = ref.read(timelineServiceProvider).origin != TimelineOrigin.trash;
    final stackChildren = showAssetStack ? ref.read(stackChildrenNotifier(base)).valueOrNull : null;
    if (stackChildren != null && stackChildren.isNotEmpty) {
      final stackIndex = ref.read(assetViewerProvider).stackIndex;
      final safeStackIndex = stackIndex.clamp(0, stackChildren.length - 1);
      return stackChildren.elementAt(safeStackIndex);
    }
    return base;
  }

  @override
  void initState() {
    super.initState();
    _feedbackController.onActiveChanged = (active) {
      if (mounted && _isSkipFeedbackActive != active) {
        setState(() => _isSkipFeedbackActive = active);
      }
    };
    _eventSubscription = EventStream.shared.listen(_onEvent);
    _asset = ref.read(timelineServiceProvider).getAssetSafe(widget.index);
    if (_asset == null) {
      unawaited(_loadAssetAsync());
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients) {
        return;
      }
      _scrollController.snapPosition.snapOffset = _snapOffset;
      if (_showingDetails && _snapOffset > 0) {
        _scrollController.jumpTo(_snapOffset);
      }
    });
  }

  @override
  void didUpdateWidget(AssetPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.index != widget.index) {
      _asset = ref.read(timelineServiceProvider).getAssetSafe(widget.index);
      if (_asset == null) {
        unawaited(_loadAssetAsync());
      }
    }
  }

  Future<void> _loadAssetAsync() async {
    if (_isLoadingAsset) {
      return;
    }
    _isLoadingAsset = true;
    try {
      final asset = await ref.read(timelineServiceProvider).getAssetAsync(widget.index);
      if (mounted && asset != null && _asset != asset) {
        setState(() => _asset = asset);
      }
    } finally {
      _isLoadingAsset = false;
    }
  }

  @override
  void dispose() {
    _hudHideTimer?.cancel();
    _feedbackController.onActiveChanged = null;
    final ffAssetId = _fastForwardingAssetId ?? _asset?.id;
    if (_isFastForwarding && ffAssetId != null) {
      try {
        final notifier = ref.read(videoPlayerProvider(ffAssetId).notifier);
        final baseSpeed = ref.read(videoPlayerProvider(ffAssetId)).playbackSpeed;
        unawaited(notifier.setPlaybackSpeed(baseSpeed, temporary: true));
      } catch (_) {}
    }
    _scrollController.dispose();
    unawaited(_scaleBoundarySub?.cancel());
    unawaited(_eventSubscription?.cancel());
    super.dispose();
  }

  void _onEvent(Event event) {
    switch (event) {
      case ViewerShowDetailsEvent():
        _showDetails();
      case TimelineReloadEvent():
        final asset = ref.read(timelineServiceProvider).getAssetSafe(widget.index);
        if (asset != _asset) {
          _isZoomed = false;
          _viewer.setZoomed(false);
          setState(() => _asset = asset);
        } else if (_asset == null) {
          unawaited(_loadAssetAsync());
        }
      default:
    }
  }

  void _showDetails() {
    if (!_scrollController.hasClients || _snapOffset <= 0) {
      return;
    }
    _viewer.setShowingDetails(true);
    unawaited(_scrollController.animateTo(_snapOffset, duration: Durations.medium2, curve: Curves.easeOutCubic));
  }

  bool _willClose(double scrollVelocity) =>
      _scrollController.hasClients &&
      _snapOffset > 0 &&
      _scrollController.position.pixels < _snapOffset &&
      SnapScrollPhysics.target(_scrollController.position, scrollVelocity, _snapOffset) <
          SnapScrollPhysics.minSnapDistance;

  void _syncShowingDetails() {
    final offset = _scrollController.offset;
    if (offset > SnapScrollPhysics.minSnapDistance) {
      _viewer.setShowingDetails(true);
    } else if (offset < SnapScrollPhysics.minSnapDistance - kTouchSlop) {
      _viewer.setShowingDetails(false);
    }
  }

  void _beginDrag(DragStartDetails details) {
    _dragStart = details;

    if (_viewController != null) {
      _initialPhotoViewState = _viewController!.value;
    }

    if (_showingDetails) {
      _dragIntent = _DragIntent.scroll;
      _startProxyDrag();
      return;
    }

    if (!_isZoomed && (_activeDisplayAsset()?.isVideo ?? false) && Platform.isAndroid) {
      final dx = details.globalPosition.dx;
      final width = context.width;
      if (dx < width * 0.25) {
        _dragIntent = _DragIntent.brightness;
        _gestureInitialized = false;
        _pendingGestureDelta = 0.0;
        _lastSentGestureValue = null;
        _hudHideTimer?.cancel();
        unawaited(_initGestureControl(_DragIntent.brightness));
      } else if (dx > width * 0.75) {
        _dragIntent = _DragIntent.volume;
        _gestureInitialized = false;
        _pendingGestureDelta = 0.0;
        _lastSentGestureValue = null;
        _hudHideTimer?.cancel();
        unawaited(_initGestureControl(_DragIntent.volume));
      }
    }
  }

  Future<void> _initGestureControl(_DragIntent intent) async {
    try {
      final method = intent == _DragIntent.brightness ? 'getBrightness' : 'getVolume';
      final result = await _viewerControlsChannel.invokeMethod<num>(method);
      if (mounted && _dragIntent == intent && result != null) {
        final minVal = intent == _DragIntent.brightness ? 0.01 : 0.0;
        final baseValue = result.toDouble().clamp(minVal, 1.0);
        final initial = (baseValue + _pendingGestureDelta).clamp(minVal, 1.0);
        _gestureInitialized = true;
        _pendingGestureDelta = 0.0;
        setState(() {
          _hudType = intent;
          _hudValue = initial;
        });
        if (initial != baseValue) {
          _sendGestureValue(intent, initial);
        }
      }
    } catch (_) {}
  }

  void _sendGestureValue(_DragIntent intent, double value) {
    final threshold = intent == _DragIntent.brightness ? 0.01 : 0.02;
    final last = _lastSentGestureValue;
    if (last != null && (value - last).abs() < threshold && value > 0.02 && value < 0.99) {
      return;
    }
    _lastSentGestureValue = value;
    if (intent == _DragIntent.brightness) {
      unawaited(_viewerControlsChannel.invokeMethod('setBrightness', {'value': value}).catchError((_) {}));
    } else {
      unawaited(_viewerControlsChannel.invokeMethod('setVolume', {'value': value}).catchError((_) {}));
      final asset = _activeDisplayAsset();
      if (value > 0.05 && asset != null && asset.isVideo) {
        if (ref.read(videoPlayerProvider(asset.id)).isMuted) {
          unawaited(ref.read(videoPlayerProvider(asset.id).notifier).toggleMute());
        }
      }
    }
  }

  void _startProxyDrag() {
    if (_scrollController.hasClients && _dragStart != null) {
      _drag = _scrollController.position.drag(_dragStart!, () => _drag = null);
    }
  }

  void _updateDrag(DragUpdateDetails details) {
    if (_dragStart == null) {
      return;
    }

    if (_dragIntent == _DragIntent.none) {
      _dragIntent = switch ((details.globalPosition - _dragStart!.globalPosition).dy) {
        < 0 => _DragIntent.scroll,
        > 0 => _DragIntent.dismiss,
        _ => _DragIntent.none,
      };
      if (_dragIntent == _DragIntent.dismiss) {
        _wasMotionPlayingAtDismiss = ref.read(isPlayingMotionVideoProvider);
      }
    }

    switch (_dragIntent) {
      case _DragIntent.none:
      case _DragIntent.scroll:
        if (_drag == null) {
          _startProxyDrag();
        }
        _drag?.update(details);

        _syncShowingDetails();
      case _DragIntent.dismiss:
        _handleDragDown(context, details.localPosition - _dragStart!.localPosition);
      case _DragIntent.brightness:
      case _DragIntent.volume:
        final delta = -details.delta.dy / (context.height * 0.45);
        if (!_gestureInitialized) {
          _pendingGestureDelta += delta;
          return;
        }
        final minVal = _dragIntent == _DragIntent.brightness ? 0.01 : 0.0;
        final nextValue = (_hudValue + delta).clamp(minVal, 1.0);
        final activeIntent = _dragIntent;
        setState(() {
          _hudType = activeIntent;
          _hudValue = nextValue;
        });
        _sendGestureValue(activeIntent, nextValue);
    }
  }

  void _endDrag(DragEndDetails details) {
    if (_dragStart == null) {
      return;
    }

    final start = _dragStart;
    _dragStart = null;

    final intent = _dragIntent;
    _dragIntent = _DragIntent.none;

    switch (intent) {
      case _DragIntent.none:
      case _DragIntent.scroll:
        final scrollVelocity = -(details.primaryVelocity ?? 0.0);
        _viewer.setShowingDetails(!_willClose(scrollVelocity));

        _drag?.end(details);
        _drag = null;
      case _DragIntent.dismiss:
        const popThreshold = 75.0;
        if (details.localPosition.dy - start!.localPosition.dy > popThreshold) {
          unawaited(context.maybePop());
          return;
        }
        _viewer.setOpacity(1.0);
        _isDismissAnimating = true;
        unawaited(
          _viewController
              ?.animateMultiple(
                position: _initialPhotoViewState.position,
                scale: _viewController?.initialScale ?? _initialPhotoViewState.scale,
                rotation: _initialPhotoViewState.rotation,
              )
              .whenComplete(() {
                if (!mounted) {
                  return;
                }
                setState(() => _isDismissAnimating = false);
              }),
        );
      case _DragIntent.brightness:
      case _DragIntent.volume:
        _gestureInitialized = false;
        _pendingGestureDelta = 0.0;
        _lastSentGestureValue = null;
        _hudHideTimer?.cancel();
        _hudHideTimer = Timer(const Duration(milliseconds: 700), () {
          if (mounted) {
            setState(() => _hudType = null);
          }
        });
    }
  }

  void _onDragStart(
    BuildContext context,
    DragStartDetails details,
    PhotoViewControllerBase controller,
    PhotoViewScaleStateController scaleStateController,
  ) {
    if (!_showingDetails && _isZoomed) {
      return;
    }
    _beginDrag(details);
  }

  void _onDragUpdate(BuildContext context, DragUpdateDetails details, PhotoViewControllerValue _) =>
      _updateDrag(details);

  void _onDragEnd(BuildContext context, DragEndDetails details, PhotoViewControllerValue _) => _endDrag(details);

  void _onDragCancel() => _endDrag(DragEndDetails(primaryVelocity: 0.0));

  void _handleDragDown(BuildContext context, Offset delta) {
    const dragRatio = 0.2;

    final distance = delta.dy.abs();
    final maxScaleDistance = context.height * 0.5;
    final scaleReduction = (distance / maxScaleDistance).clamp(0.0, dragRatio);
    final initialScale = _viewController?.initialScale ?? _initialPhotoViewState.scale;
    final updatedScale = initialScale != null ? initialScale * (1.0 - scaleReduction) : null;

    final opacity = 1.0 - (scaleReduction / dragRatio);

    _viewController?.updateMultiple(position: _initialPhotoViewState.position + delta, scale: updatedScale);
    _viewer.setOpacity(opacity);
  }

  void _onTapUp(BuildContext context, TapUpDetails details, PhotoViewControllerValue controllerValue) {
    if (_showingDetails || _dragStart != null) {
      return;
    }

    _restoreControlsAfterZoom = false;

    final tapToNavigate = ref.read(appConfigProvider).viewer.tapToNavigate;
    if (!tapToNavigate) {
      _viewer.toggleControls();
      return;
    }

    final tapX = details.globalPosition.dx;
    final screenWidth = context.width;

    // Navigate if the user taps in the leftmost or rightmost quarter of the screen
    final tappedLeftSide = tapX < screenWidth / 4;
    final tappedRightSide = tapX > screenWidth * (3 / 4);

    if (tappedLeftSide) {
      widget.onTapNavigate?.call(-1);
    } else if (tappedRightSide) {
      widget.onTapNavigate?.call(1);
    } else {
      _viewer.toggleControls();
    }
  }

  void _onLongPress(BuildContext context, LongPressStartDetails details, PhotoViewControllerValue controllerValue) =>
      ref.read(isPlayingMotionVideoProvider.notifier).playing = true;

  void _onVideoTapUp(
    BuildContext context,
    TapUpDetails details,
    PhotoViewControllerValue controllerValue,
    BaseAsset asset,
  ) {
    if (_showingDetails || _dragStart != null) {
      return;
    }

    if (_feedbackController.isActive && asset.isVideo) {
      final isLeftSide = details.globalPosition.dx < context.width / 2;
      _triggerVideoSkip(asset, isLeftSide: isLeftSide);
      return;
    }

    _onTapUp(context, details, controllerValue);
  }

  void _onVideoDoubleTapDown(TapDownDetails details) {
    _lastDoubleTapDownPosition = details.globalPosition;
  }

  void _onVideoDoubleTap(BaseAsset asset) {
    if (_showingDetails || _dragStart != null) {
      return;
    }

    final pos = _lastDoubleTapDownPosition;
    if (pos == null) {
      return;
    }

    final screenWidth = context.width;
    final isLeftSide = pos.dx < screenWidth / 2;
    _triggerVideoSkip(asset, isLeftSide: isLeftSide);
  }

  void _triggerVideoSkip(BaseAsset asset, {required bool isLeftSide}) {
    final videoState = ref.read(videoPlayerProvider(asset.id));
    final notifier = ref.read(videoPlayerProvider(asset.id).notifier);
    final effectiveDuration = videoState.duration > Duration.zero ? videoState.duration : asset.duration;
    final currentPosition = notifier.effectivePosition;

    // Guard against uninitialized or zero-length video
    if (effectiveDuration <= Duration.zero) {
      return;
    }

    final configuredSkip = ref.read(appConfigProvider).viewer.skipSeconds.clamp(5, 30);
    final skipDuration = Duration(seconds: configuredSkip);
    const startThreshold = Duration(milliseconds: 150);
    final endMargin = effectiveDuration >= skipDuration
        ? const Duration(milliseconds: 1000)
        : const Duration(milliseconds: 250);

    if (effectiveDuration < skipDuration) {
      // For short videos (<skipDuration), jump safely to beginning or near end without crashing
      if (isLeftSide) {
        if (currentPosition <= startThreshold) {
          return;
        }
        final skipSeconds = (currentPosition.inMilliseconds / 1000).ceil().clamp(1, configuredSkip);
        notifier.seekTo(Duration.zero);
        _feedbackController.triggerSkip(SkipDirection.rewind, seconds: skipSeconds);
      } else {
        if (currentPosition >= effectiveDuration - endMargin) {
          return;
        }
        final remaining = effectiveDuration - currentPosition;
        final skipSeconds = (remaining.inMilliseconds / 1000).ceil().clamp(1, configuredSkip);
        final safeEnd = effectiveDuration > endMargin ? effectiveDuration - endMargin : Duration.zero;
        notifier.seekTo(safeEnd);
        _feedbackController.triggerSkip(SkipDirection.forward, seconds: skipSeconds);
      }
    } else {
      // For regular videos (>=skipDuration)
      if (isLeftSide) {
        if (currentPosition <= startThreshold) {
          return;
        }
        notifier.seekRelative(-skipDuration, fallbackDuration: effectiveDuration);
        _feedbackController.triggerSkip(SkipDirection.rewind, seconds: configuredSkip);
      } else {
        if (currentPosition >= effectiveDuration - endMargin) {
          return;
        }
        notifier.seekRelative(skipDuration, fallbackDuration: effectiveDuration);
        _feedbackController.triggerSkip(SkipDirection.forward, seconds: configuredSkip);
      }
    }
    unawaited(HapticFeedback.lightImpact());
  }

  void _onVideoLongPressStart(BaseAsset asset) {
    if (_showingDetails || _dragStart != null) {
      return;
    }
    final status = ref.read(videoPlayerProvider(asset.id)).status;
    if (status != VideoPlaybackStatus.playing && status != VideoPlaybackStatus.buffering) {
      return;
    }
    _fastForwardingAssetId = asset.id;
    setState(() => _isFastForwarding = true);
    unawaited(ref.read(videoPlayerProvider(asset.id).notifier).setPlaybackSpeed(2.0, temporary: true));
    unawaited(HapticFeedback.mediumImpact());
  }

  void _onVideoLongPressEnd(BaseAsset asset) {
    if (!_isFastForwarding) {
      return;
    }
    _fastForwardingAssetId = null;
    setState(() => _isFastForwarding = false);
    final notifier = ref.read(videoPlayerProvider(asset.id).notifier);
    final baseSpeed = ref.read(videoPlayerProvider(asset.id)).playbackSpeed;
    unawaited(notifier.setPlaybackSpeed(baseSpeed, temporary: true));
  }

  void _onVideoLongPressCancel(BaseAsset asset) {
    _onVideoLongPressEnd(asset);
  }

  void _onScaleStateChanged(PhotoViewScaleState scaleState) {
    _isZoomed = scaleState == PhotoViewScaleState.zoomedIn || scaleState == PhotoViewScaleState.covering;
    _viewer.setZoomed(_isZoomed);

    if (scaleState != PhotoViewScaleState.initial) {
      if (_dragStart == null) {
        _restoreControlsAfterZoom |= ref.read(assetViewerProvider).showingControls;
        _viewer.setControls(false);
      }
      return;
    }

    if (!_showingDetails && _restoreControlsAfterZoom) {
      _viewer.setControls(true);
    }

    _restoreControlsAfterZoom = false;
  }

  void _listenForScaleBoundaries(PhotoViewControllerBase? controller) {
    unawaited(_scaleBoundarySub?.cancel());
    _scaleBoundarySub = null;
    if (controller == null || controller.scaleBoundaries != null) {
      return;
    }
    _scaleBoundarySub = controller.outputStateStream.listen((_) {
      if (controller.scaleBoundaries != null) {
        unawaited(_scaleBoundarySub?.cancel());
        _scaleBoundarySub = null;
        if (mounted) {
          setState(() {});
        }
      }
    });
  }

  double _getImageHeight(double maxWidth, double maxHeight, BaseAsset? asset) {
    final sb = _viewController?.scaleBoundaries;
    if (sb != null) {
      return sb.childSize.height * sb.initialScale;
    }

    if (asset == null || asset.width == null || asset.height == null || asset.width! <= 0 || asset.height! <= 0) {
      return maxHeight;
    }

    final r = asset.width! / asset.height!;
    return math.min(maxWidth / r, maxHeight);
  }

  void _onPageBuild(PhotoViewControllerBase controller) {
    _viewController = controller;
    _listenForScaleBoundaries(controller);
  }

  Widget _buildPhotoView({
    required BaseAsset asset,
    required PhotoViewHeroAttributes? heroAttributes,
    required bool isCurrent,
    required bool isPlayingMotionVideo,
    required String? localFilePath,
    required Size? remoteThumbnailSize,
  }) {
    final size = context.sizeData;
    final imageProvider = getFullImageProvider(
      asset,
      size: size,
      localFilePath: localFilePath,
      remoteThumbnailSize: remoteThumbnailSize,
    );

    if (asset.isImage && !isPlayingMotionVideo) {
      return ProgressiveImage(
        provider: imageProvider,
        builder: (context, provider) => PhotoView(
          key: Key(asset.heroTag),
          index: widget.index,
          imageProvider: provider,
          heroAttributes: heroAttributes,
          loadingBuilder: (context, progress, index) => const Center(child: ImmichLoadingIndicator()),
          gaplessPlayback: true,
          filterQuality: FilterQuality.high,
          tightMode: true,
          enablePanAlways: true,
          maxScale: _maxImagePixelSize,
          disableScaleGestures: _showingDetails,
          scaleStateChangedCallback: _onScaleStateChanged,
          onPageBuild: _onPageBuild,
          onDragStart: _onDragStart,
          onDragUpdate: _onDragUpdate,
          onDragEnd: _onDragEnd,
          onDragCancel: _onDragCancel,
          onTapUp: _onTapUp,
          onLongPressStart: asset.isMotionPhoto ? _onLongPress : null,
          errorBuilder: (_, _, _) => SizedBox(
            width: size.width,
            height: size.height,
            child: Thumbnail.fromAsset(asset: asset, fit: BoxFit.contain),
          ),
        ),
      );
    }

    return PhotoView.customChild(
      key: Key(asset.heroTag),
      childSize: asset.width != null && asset.height != null && asset.width! > 0 && asset.height! > 0
          ? Size(asset.width!.toDouble(), asset.height!.toDouble())
          : null,
      onDragStart: _onDragStart,
      onDragUpdate: _onDragUpdate,
      onDragEnd: _onDragEnd,
      onDragCancel: _onDragCancel,
      onTapUp: (ctx, details, val) => _onVideoTapUp(ctx, details, val, asset),
      enableDoubleTapZoom: false,
      onDoubleTapDown: _isSkipFeedbackActive ? null : _onVideoDoubleTapDown,
      onDoubleTap: _isSkipFeedbackActive ? null : () => _onVideoDoubleTap(asset),
      onLongPressStart: (_, _, _) => _onVideoLongPressStart(asset),
      onLongPressEnd: (_) => _onVideoLongPressEnd(asset),
      onLongPressCancel: () => _onVideoLongPressCancel(asset),
      scaleStateChangedCallback: _onScaleStateChanged,
      heroAttributes: heroAttributes,
      filterQuality: FilterQuality.high,
      basePosition: Alignment.center,
      disableScaleGestures: _showingDetails,
      minScale: PhotoViewComputedScale.contained,
      maxScale: _maxImagePixelSize,
      initialScale: PhotoViewComputedScale.contained,
      tightMode: true,
      onPageBuild: _onPageBuild,
      enablePanAlways: true,
      child: NativeVideoViewer(
        key: _NativeVideoViewerKey(asset.heroTag),
        asset: asset,
        localFilePath: localFilePath,
        isCurrent: isCurrent,
        image: Stack(
          fit: StackFit.expand,
          children: [
            Thumbnail.fromAsset(asset: asset, fit: BoxFit.contain),
            Image(
              image: imageProvider,
              fit: BoxFit.contain,
              alignment: Alignment.center,
              errorBuilder: (_, _, _) => const SizedBox.shrink(),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final (currentAsset, thumbnailSize) = ref.watch(
      assetViewerProvider.select((s) => (s.currentAsset, s.thumbnailSize)),
    );
    _showingDetails = ref.watch(assetViewerProvider.select((s) => s.showingDetails));
    final stackIndex = ref.watch(assetViewerProvider.select((s) => s.stackIndex));
    final liveMotionPlaying = ref.watch(isPlayingMotionVideoProvider);
    // Preserve the playback status while dismissing to prevent switching views mid-animation.
    final isPlayingMotionVideo = (_dragIntent == _DragIntent.dismiss || _isDismissAnimating)
        ? _wasMotionPlayingAtDismiss
        : liveMotionPlaying;
    final timelineOrigin = ref.watch(timelineServiceProvider).origin;
    final showingOcr = ref.watch(assetViewerProvider.select((s) => s.showingOcr));

    final asset = _asset;
    if (asset == null) {
      unawaited(_loadAssetAsync());
      return const Center(child: ImmichLoadingIndicator());
    }

    BaseAsset displayAsset = asset;
    final showAssetStack = ref.watch(timelineServiceProvider.select((s) => s.origin != TimelineOrigin.trash));
    final stackChildren = showAssetStack ? ref.watch(stackChildrenNotifier(asset)).valueOrNull : null;
    if (stackChildren != null && stackChildren.isNotEmpty) {
      final safeStackIndex = stackIndex.clamp(0, stackChildren.length - 1);
      displayAsset = stackChildren.elementAt(safeStackIndex);
    }

    final isCurrent = currentAsset != null && currentAsset.refersToSameAsset(displayAsset);

    final viewportWidth = MediaQuery.widthOf(context);
    final viewportHeight = MediaQuery.heightOf(context);
    final imageHeight = _getImageHeight(viewportWidth, viewportHeight, displayAsset);

    final detailsOffset = (viewportHeight + imageHeight - kMinInteractiveDimension) / 2;
    final snapTarget = viewportHeight / 3;

    _snapOffset = detailsOffset - snapTarget;

    if (_scrollController.hasClients) {
      _scrollController.snapPosition.snapOffset = _snapOffset;
    }

    final viewIntentFilePath = timelineOrigin == TimelineOrigin.deepLink ? ref.watch(viewIntentFilePathProvider) : null;

    return Stack(
      children: [
        SingleChildScrollView(
          controller: _scrollController,
          physics: const SnapScrollPhysics(),
          child: ColoredBox(
            color: _showingDetails ? Colors.black : Colors.transparent,
            child: Stack(
              children: [
                SizedBox(
                  width: viewportWidth,
                  height: viewportHeight,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      _buildPhotoView(
                        asset: displayAsset,
                        heroAttributes: isCurrent
                            ? PhotoViewHeroAttributes(tag: '${asset.heroTag}_${widget.heroOffset}')
                            : null,
                        isCurrent: isCurrent,
                        isPlayingMotionVideo: isPlayingMotionVideo,
                        localFilePath: viewIntentFilePath,
                        remoteThumbnailSize: thumbnailSize,
                      ),
                      if (displayAsset.isVideo)
                        Positioned(
                          top: (viewportHeight - imageHeight) / 2,
                          left: 0,
                          width: viewportWidth,
                          height: imageHeight,
                          child: VideoPlaybackFeedback(
                            isFastForwarding: _isFastForwarding,
                            controller: _feedbackController,
                          ),
                        ),
                      if (_hudType != null)
                        IgnorePointer(
                          child: Center(
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
                              decoration: BoxDecoration(
                                color: Colors.black.withValues(alpha: 0.7),
                                borderRadius: BorderRadius.circular(16),
                              ),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    _hudType == _DragIntent.brightness
                                        ? Icons.brightness_6_rounded
                                        : (_hudValue <= 0.001 ? Icons.volume_off_rounded : Icons.volume_up_rounded),
                                    color: Colors.white,
                                    size: 28,
                                  ),
                                  const SizedBox(height: 8),
                                  SizedBox(
                                    width: 120,
                                    child: ClipRRect(
                                      borderRadius: BorderRadius.circular(4),
                                      child: LinearProgressIndicator(
                                        value: _hudValue,
                                        minHeight: 6,
                                        backgroundColor: Colors.white24,
                                        valueColor: const AlwaysStoppedAnimation<Color>(Colors.white),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(height: 6),
                                  Text(
                                    '${(_hudValue * 100).round()}%',
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 13,
                                      fontWeight: FontWeight.w600,
                                      fontFeatures: [FontFeature.tabularFigures()],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                if (showingOcr &&
                    displayAsset.width != null &&
                    displayAsset.height != null &&
                    displayAsset.width! > 0 &&
                    displayAsset.height! > 0)
                  Positioned.fill(
                    child: OcrOverlay(
                      asset: displayAsset,
                      imageSize: Size(displayAsset.width!.toDouble(), displayAsset.height!.toDouble()),
                      viewportSize: Size(viewportWidth, viewportHeight),
                      controller: _viewController,
                    ),
                  ),
                IgnorePointer(
                  ignoring: !_showingDetails,
                  child: Column(
                    children: [
                      SizedBox(height: detailsOffset),
                      GestureDetector(
                        onVerticalDragStart: _beginDrag,
                        onVerticalDragUpdate: _updateDrag,
                        onVerticalDragEnd: _endDrag,
                        onVerticalDragCancel: _onDragCancel,
                        child: AnimatedOpacity(
                          opacity: _showingDetails ? 1.0 : 0.0,
                          duration: Durations.short2,
                          child: _showingDetails
                              ? AssetDetails(asset: displayAsset, minHeight: viewportHeight - snapTarget)
                              : SizedBox(height: viewportHeight - snapTarget),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
        if (stackChildren != null && stackChildren.isNotEmpty)
          Positioned(
            left: 0,
            right: 0,
            bottom: context.padding.bottom,
            child: AssetStackRow(stack: stackChildren),
          ),
      ],
    );
  }
}

// A global key is used for video viewers to prevent them from being
// unnecessarily recreated. They're quite expensive, and maintain internal
// state. This can cause videos to restart multiple times during normal usage,
// like a hero animation.
//
// A plain ValueKey is insufficient, as it does not allow widgets to reparent. A
// GlobalObjectKey is fragile, as it checks if the given objects are identical,
// rather than equal. Hero tags are created with string interpolation, which
// prevents Dart from interning them. As such, hero tags are not identical, even
// if they are equal.
class _NativeVideoViewerKey extends GlobalKey {
  final String value;

  const _NativeVideoViewerKey(this.value) : super.constructor();

  @override
  bool operator ==(Object other) => other is _NativeVideoViewerKey && other.value == value;

  @override
  int get hashCode => value.hashCode;
}
