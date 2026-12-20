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

class VideoFrameCaptureResult {
  final bool success;
  final int width;
  final int height;
  final String? remoteAssetId;
  final bool usedFallback;
  final String? errorMessage;

  const VideoFrameCaptureResult({
    required this.success,
    this.width = 0,
    this.height = 0,
    this.remoteAssetId,
    this.usedFallback = false,
    this.errorMessage,
  });

  const VideoFrameCaptureResult.failure(String message)
      : success = false,
        width = 0,
        height = 0,
        remoteAssetId = null,
        usedFallback = false,
        errorMessage = message;
}

final videoFrameCaptureServiceProvider = Provider((ref) => VideoFrameCaptureService(ref));

class VideoFrameCaptureService {
  static const _channel = MethodChannel('app.alextran.immich/viewer_controls');
  static final _log = Logger('VideoFrameCaptureService');

  final Ref _ref;

  VideoFrameCaptureService(this._ref);

  Future<VideoFrameCaptureResult> captureAndUpload({
    required BaseAsset asset,
    required Duration position,
  }) async {
    File? tempFile;
    try {
      String? source;
      String? fallbackUrl;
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
          return const VideoFrameCaptureResult.failure('動画ファイルが見つかりません');
        }
        final serverEndpoint = Store.tryGet(StoreKey.serverEndpoint);
        if (serverEndpoint == null || serverEndpoint.isEmpty) {
          return const VideoFrameCaptureResult.failure('サーバー接続情報が見つかりません');
        }
        final assetId = asset.livePhotoVideoId ?? asset.id;
        source = '$serverEndpoint/assets/$assetId/original';
        fallbackUrl = '$serverEndpoint/assets/$assetId/video/playback';
        headers = ApiService.getRequestHeaders();
        isNetwork = true;
      }

      final response = await _channel.invokeMapMethod<String, dynamic>('captureVideoFrame', {
        'source': source,
        'isNetwork': isNetwork,
        'headers': headers,
        'positionMs': position.inMilliseconds,
        'quality': 98,
        'fallbackUrl': fallbackUrl,
      });

      final path = response?['path'] as String?;
      if (path == null || path.isEmpty) {
        return const VideoFrameCaptureResult.failure('フレームの抽出に失敗しました');
      }

      final width = (response?['width'] as num?)?.toInt() ?? 0;
      final height = (response?['height'] as num?)?.toInt() ?? 0;
      final usedFallback = (response?['usedFallback'] as bool?) ?? false;

      tempFile = File(path);
      // ignore: avoid_slow_async_io
      if (!await tempFile.exists()) {
        return const VideoFrameCaptureResult.failure('一時ファイルが見つかりません');
      }

      final baseName = p.basenameWithoutExtension(asset.name).trim();
      final safeBase = baseName.isEmpty ? 'video' : baseName;
      final posLabel = (position.inMilliseconds / 1000.0).toStringAsFixed(1).replaceAll('.', '_');
      final filename = '${safeBase}_frame_${posLabel}s.jpg';

      final originalTime = asset.createdAt.toUtc().toIso8601String();
      final fields = <String, String>{
        'fileCreatedAt': originalTime,
        'fileModifiedAt': originalTime,
        'isFavorite': 'false',
        'duration': '0',
        'filename': filename,
      };

      final uploadResult = await _ref.read(uploadRepositoryProvider).uploadFile(
        file: tempFile,
        originalFileName: filename,
        fields: fields,
        cancelToken: null,
        logContext: 'videoFrameCapture[${asset.id}]',
      );

      if (uploadResult.isSuccess) {
        unawaited(_ref.read(backgroundSyncProvider).syncRemote());
        return VideoFrameCaptureResult(
          success: true,
          width: width,
          height: height,
          remoteAssetId: uploadResult.remoteAssetId,
          usedFallback: usedFallback,
        );
      }

      return VideoFrameCaptureResult.failure(uploadResult.errorMessage ?? 'アップロードに失敗しました');
    } on PlatformException catch (e) {
      _log.warning('Platform error capturing video frame for ${asset.id}: ${e.message}');
      return VideoFrameCaptureResult.failure(e.message ?? e.code);
    } catch (e, stackTrace) {
      _log.warning('Error capturing video frame for ${asset.id}: $e', e, stackTrace);
      return VideoFrameCaptureResult.failure(e.toString());
    } finally {
      if (tempFile != null) {
        try {
          // ignore: avoid_slow_async_io
          if (await tempFile.exists()) {
            await tempFile.delete();
          }
        } catch (_) {}
      }
    }
  }
}
