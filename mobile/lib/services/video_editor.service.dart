import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:immich_mobile/domain/models/asset/base_asset.model.dart';
import 'package:immich_mobile/domain/models/store.model.dart';
import 'package:immich_mobile/entities/store.entity.dart';
import 'package:immich_mobile/providers/background_sync.provider.dart';
import 'package:immich_mobile/providers/infrastructure/storage.provider.dart';
import 'package:immich_mobile/repositories/upload.repository.dart';
import 'package:immich_mobile/services/api.service.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

enum VideoEditPhase { downloading, processing, uploading }

class VideoEditProgress {
  final VideoEditPhase phase;
  final double progress;

  const VideoEditProgress({required this.phase, required this.progress});
}

class VideoEditResult {
  final bool success;
  final String? remoteAssetId;
  final String? errorMessage;
  final bool cancelled;

  const VideoEditResult({
    required this.success,
    this.remoteAssetId,
    this.errorMessage,
    this.cancelled = false,
  });

  const VideoEditResult.failure(String message)
      : success = false,
        remoteAssetId = null,
        errorMessage = message,
        cancelled = false;

  const VideoEditResult.cancelled()
      : success = false,
        remoteAssetId = null,
        errorMessage = null,
        cancelled = true;
}

final videoEditorServiceProvider = Provider((ref) => VideoEditorService(ref));

class VideoEditorService {
  static const _channel = MethodChannel('app.alextran.immich/video_editor');
  static final _log = Logger('VideoEditorService');

  final Ref _ref;
  Completer<void>? _uploadCancelToken;
  bool _isCancelled = false;

  VideoEditorService(this._ref);

  Future<VideoEditResult> exportAndUpload({
    required BaseAsset asset,
    required int startMs,
    required int endMs,
    required int rotationDegrees,
    int totalDurationMs = 0,
    bool flipHorizontal = false,
    bool flipVertical = false,
    bool removeAudio = false,
    void Function(VideoEditProgress progress)? onProgress,
  }) async {
    _isCancelled = false;
    _uploadCancelToken = Completer<void>();
    File? outputFile;

    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onProgress' && onProgress != null) {
        final args = call.arguments as Map<dynamic, dynamic>?;
        final phaseStr = args?['phase'] as String?;
        final prog = (args?['progress'] as num?)?.toDouble() ?? 0.0;
        final phase = switch (phaseStr) {
          'downloading' => VideoEditPhase.downloading,
          'processing' => VideoEditPhase.processing,
          _ => VideoEditPhase.processing,
        };
        onProgress(VideoEditProgress(phase: phase, progress: prog.clamp(0.0, 1.0)));
      }
    });

    try {
      String? source;
      bool isNetwork = false;
      Map<String, String> headers = const {};

      if (asset.hasLocal) {
        final localId = asset is LocalAsset ? asset.id : (asset as RemoteAsset).localId;
        if (localId != null) {
          final localFile = await _ref.read(storageRepositoryProvider).getFileForAsset(localId);
          // ignore: avoid_slow_async_io
          if (localFile != null && await localFile.exists()) {
            source = localFile.path;
            isNetwork = false;
          }
        }
      }

      if (source == null) {
        if (asset is! RemoteAsset) {
          return const VideoEditResult.failure('動画ファイルが見つかりません');
        }
        final serverEndpoint = Store.tryGet(StoreKey.serverEndpoint);
        if (serverEndpoint == null || serverEndpoint.isEmpty) {
          return const VideoEditResult.failure('サーバー接続情報が見つかりません');
        }
        final assetId = asset.livePhotoVideoId ?? asset.id;
        source = '$serverEndpoint/assets/$assetId/original';
        headers = ApiService.getRequestHeaders();
        isNetwork = true;
      }

      final response = await _channel.invokeMapMethod<String, dynamic>('exportVideo', {
        'source': source,
        'isNetwork': isNetwork,
        'headers': headers,
        'startMs': startMs,
        'endMs': endMs,
        'totalDurationMs': totalDurationMs,
        'rotationDegrees': rotationDegrees,
        'flipHorizontal': flipHorizontal,
        'flipVertical': flipVertical,
        'removeAudio': removeAudio,
      });

      if (_isCancelled) {
        return const VideoEditResult.cancelled();
      }

      final outPath = response?['path'] as String?;
      if (outPath == null || outPath.isEmpty) {
        return const VideoEditResult.failure('動画の変換に失敗しました');
      }

      outputFile = File(outPath);
      // ignore: avoid_slow_async_io
      if (!await outputFile.exists()) {
        return const VideoEditResult.failure('出力ファイルが見つかりません');
      }

      onProgress?.call(const VideoEditProgress(phase: VideoEditPhase.uploading, progress: 0.0));

      final baseName = p.basenameWithoutExtension(asset.name).trim();
      final safeBase = baseName.isEmpty ? 'video' : baseName;
      final filename = '${safeBase}_edited_${DateTime.now().millisecondsSinceEpoch}.mp4';
      final originalTime = asset.createdAt.toUtc().toIso8601String();

      final fields = <String, String>{
        'fileCreatedAt': originalTime,
        'fileModifiedAt': originalTime,
        'isFavorite': 'false',
        'duration': '0',
        'filename': filename,
      };

      final uploadResult = await _ref.read(uploadRepositoryProvider).uploadFile(
        file: outputFile,
        originalFileName: filename,
        fields: fields,
        cancelToken: _uploadCancelToken,
        onProgress: (bytes, totalBytes) {
          if (totalBytes > 0) {
            onProgress?.call(
              VideoEditProgress(
                phase: VideoEditPhase.uploading,
                progress: (bytes / totalBytes).clamp(0.0, 1.0),
              ),
            );
          }
        },
        logContext: 'videoEditor[${asset.id}]',
      );

      if (_isCancelled || uploadResult.isCancelled) {
        return const VideoEditResult.cancelled();
      }

      if (uploadResult.isSuccess) {
        unawaited(_ref.read(backgroundSyncProvider).syncRemote());
        return VideoEditResult(success: true, remoteAssetId: uploadResult.remoteAssetId);
      }

      return VideoEditResult.failure(uploadResult.errorMessage ?? 'アップロードに失敗しました');
    } on PlatformException catch (e) {
      if (e.code == 'CANCELLED' || _isCancelled) {
        return const VideoEditResult.cancelled();
      }
      _log.warning('Platform error editing video ${asset.id}: ${e.code} ${e.message}');
      return VideoEditResult.failure(e.message ?? e.code);
    } catch (e, stackTrace) {
      if (_isCancelled) {
        return const VideoEditResult.cancelled();
      }
      _log.warning('Error editing video ${asset.id}: $e', e, stackTrace);
      return VideoEditResult.failure(e.toString());
    } finally {
      _channel.setMethodCallHandler(null);
      _uploadCancelToken = null;
      if (outputFile != null) {
        try {
          // ignore: avoid_slow_async_io
          if (await outputFile.exists()) {
            await outputFile.delete();
          }
        } catch (_) {}
      }
    }
  }

  Future<void> cancel() async {
    _isCancelled = true;
    final token = _uploadCancelToken;
    if (token != null && !token.isCompleted) {
      token.complete();
    }
    try {
      await _channel.invokeMethod('cancelEdit');
    } catch (_) {}
  }
}
