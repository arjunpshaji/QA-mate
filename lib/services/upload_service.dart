import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:http/http.dart' as http;
import '../models/recording_item.dart';

class ServerHealthStatus {
  final bool isOnline;
  final bool isPaused;
  final int? latencyMs;
  final int maxUploadBytes;
  final String? message;

  const ServerHealthStatus({
    required this.isOnline,
    this.isPaused = false,
    this.latencyMs,
    this.maxUploadBytes = PresignedUploadService.maxUploadBytes,
    this.message,
  });

  bool get canUpload => isOnline && !isPaused;
}

class UploadResult {
  final bool isSuccess;
  final String? playerUrl;
  final String? uploadId;
  final String? manageToken;
  final String? thumbnailUrl;
  final DateTime? expiresAt;
  final String? errorMessage;
  final bool isServerDown;
  final int? statusCode;

  const UploadResult.success({
    required this.playerUrl,
    required this.uploadId,
    required this.expiresAt,
    this.manageToken,
    this.thumbnailUrl,
  })  : isSuccess = true,
        isServerDown = false,
        statusCode = 200,
        errorMessage = null;

  const UploadResult.failure({
    required this.errorMessage,
    this.isServerDown = false,
    this.statusCode,
  })  : isSuccess = false,
        playerUrl = null,
        uploadId = null,
        manageToken = null,
        thumbnailUrl = null,
        expiresAt = null;
}

abstract class UploadService {
  Future<UploadResult> uploadRecording({
    required String videoPath,
    required String? thumbnailPath,
    Duration? trimStart,
    Duration? trimEnd,
    String? title,
    List<RecordingMarker> markers = const [],
    int expiresInDays = 30,
    String accessMode = 'anyone',
    String? passcode,
    void Function(double progress, String stage)? onProgress,
  });

  void cancelUpload();

  Future<bool> checkServerHealth();

  Future<ServerHealthStatus> checkServerHealthDetailed();

  Future<bool> revokeShare({
    required String uploadId,
    required String manageToken,
  });

  Future<bool> updateShareSettings({
    required String uploadId,
    required String manageToken,
    int? expiresInDays,
    String? accessMode,
    String? passcode,
  });
}

/// Production implementation connecting to Cloudflare Worker or backend endpoint.
class PresignedUploadService implements UploadService {
  /// Cloudflare Workers proxy caps single-request uploads at 100 MB.
  /// Enforce 95 MB client-side to fail fast before wasting mobile bandwidth.
  static const int maxUploadBytes = 95 * 1024 * 1024;
  static const int maxExpiryDays = 30;

  final String workerEndpoint;
  final http.Client Function() _clientFactory;
  http.Client? _activeClient;
  bool _isCancelled = false;

  PresignedUploadService({
    required this.workerEndpoint,
    http.Client Function()? clientFactory,
  }) : _clientFactory = clientFactory ?? http.Client.new;

  @override
  Future<UploadResult> uploadRecording({
    required String videoPath,
    required String? thumbnailPath,
    Duration? trimStart,
    Duration? trimEnd,
    String? title,
    List<RecordingMarker> markers = const [],
    int expiresInDays = 30,
    String accessMode = 'anyone',
    String? passcode,
    void Function(double progress, String stage)? onProgress,
  }) async {
    _isCancelled = false;
    final client = _clientFactory();
    _activeClient = client;

    try {
      final videoFile = File(videoPath);
      if (!await videoFile.exists()) {
        return const UploadResult.failure(errorMessage: 'Video file not found.');
      }
      final videoSize = await videoFile.length();
      if (videoSize <= 0) {
        return const UploadResult.failure(
          errorMessage: 'Video file is empty and cannot be uploaded.',
        );
      }
      if (videoSize > maxUploadBytes) {
        final mb = (videoSize / (1024 * 1024)).toStringAsFixed(1);
        return UploadResult.failure(
          errorMessage:
              'Recording ($mb MB) exceeds the 95 MB cloud upload limit. Trim the clip or lower bitrate/resolution in Settings.',
          statusCode: 413,
        );
      }

      int thumbSize = 0;
      if (thumbnailPath != null) {
        final thumbFile = File(thumbnailPath);
        if (await thumbFile.exists()) {
          final size = await thumbFile.length();
          // Skip tiny 1x1 dummy stubs (< 200 bytes)
          if (size >= 200) {
            thumbSize = size;
          }
        }
      }

      final clampedExpiryDays = expiresInDays.clamp(1, maxExpiryDays);

      // Step 1: Request upload authorization from backend Worker
      onProgress?.call(0.1, 'Requesting upload authorization...');
      final initBody = <String, dynamic>{
        if (title != null && title.trim().isNotEmpty) 'title': title.trim(),
        'expiresInDays': clampedExpiryDays,
        'accessMode': accessMode,
        if (accessMode == 'passcode' && passcode != null && passcode.isNotEmpty)
          'passcode': passcode,
        if (markers.isNotEmpty)
          'markers': markers.map((m) => m.toMap()).toList(),
        'video': {
          'contentType': 'video/mp4',
          'fileSize': videoSize,
          'trimStartMs': trimStart?.inMilliseconds ?? 0,
          'trimEndMs': trimEnd?.inMilliseconds,
        },
        'thumbnail': {
          'contentType': 'image/jpeg',
          'fileSize': thumbSize,
        },
      };

      final signedUrlResp = await client
          .post(
            Uri.parse(workerEndpoint),
            headers: {'Content-Type': 'application/json'},
            body: json.encode(initBody),
          )
          .timeout(const Duration(seconds: 30));

      if (_isCancelled) {
        return const UploadResult.failure(errorMessage: 'Upload was cancelled.');
      }

      if (signedUrlResp.statusCode != 200 && signedUrlResp.statusCode != 201) {
        final code = signedUrlResp.statusCode;
        final bool isServerIssue = code == 402 || code == 429 || code >= 500;
        String message;
        if (code == 402) {
          message =
              'Cloud storage billing limit reached or subscription paused. Your video is safe locally.';
        } else if (code == 429) {
          message = 'Cloud storage request quota exceeded. Please try again later.';
        } else if (code == 503 || code == 502 || code == 504) {
          message =
              'Cloud storage server is temporarily paused or undergoing maintenance (HTTP $code).';
        } else {
          message =
              'Failed to obtain upload authorization ($code): ${signedUrlResp.body}';
        }

        return UploadResult.failure(
          errorMessage: message,
          isServerDown: isServerIssue,
          statusCode: code,
        );
      }

      final data = json.decode(signedUrlResp.body) as Map<String, dynamic>;
      final String videoUploadUrl = data['videoUploadUrl'] as String;
      final String? thumbUploadUrl = data['thumbnailUploadUrl'] as String?;
      final String playerUrl = data['playerUrl'] as String;
      final String uploadId = data['uploadId'] as String;
      final String? uploadToken = data['uploadToken'] as String?;
      final String? manageToken = data['manageToken'] as String?;
      final String? thumbnailUrl = data['thumbnailUrl'] as String?;
      final DateTime expiresAt = data['expiresAt'] != null
          ? DateTime.parse(data['expiresAt'] as String)
          : DateTime.now().add(Duration(days: clampedExpiryDays));

      // Step 2: Stream video binary directly from disk without buffering entire file in RAM
      onProgress?.call(0.2, 'Streaming video to secure storage...');
      final streamReq = http.StreamedRequest('PUT', Uri.parse(videoUploadUrl));
      streamReq.headers['Content-Type'] = 'video/mp4';
      streamReq.headers['Content-Length'] = videoSize.toString();
      if (uploadToken != null && uploadToken.isNotEmpty) {
        streamReq.headers['X-Upload-Token'] = uploadToken;
      }
      streamReq.contentLength = videoSize;

      final responseFuture = client.send(streamReq);
      var bytesSent = 0;
      await for (final chunk in videoFile.openRead()) {
        if (_isCancelled) {
          streamReq.sink.close();
          return const UploadResult.failure(errorMessage: 'Upload was cancelled.');
        }
        streamReq.sink.add(chunk);
        bytesSent += chunk.length;
        final fraction = (bytesSent / videoSize).clamp(0.0, 1.0);
        final pct = (fraction * 100).toInt();
        onProgress?.call(
          0.2 + (0.6 * fraction),
          'Streaming video upload ($pct%)...',
        );
      }
      await streamReq.sink.close();

      final videoStreamedResp =
          await responseFuture.timeout(const Duration(minutes: 10));
      final videoPutBody = await videoStreamedResp.stream.bytesToString();

      if (_isCancelled) {
        return const UploadResult.failure(errorMessage: 'Upload was cancelled.');
      }

      if (videoStreamedResp.statusCode < 200 ||
          videoStreamedResp.statusCode >= 300) {
        final code = videoStreamedResp.statusCode;
        final isServerIssue = code == 402 || code == 429 || code >= 500;
        return UploadResult.failure(
          errorMessage: isServerIssue
              ? 'Cloud storage rejected payload ($code). Server may be paused or at billing quota.'
              : 'Video PUT upload failed ($code): $videoPutBody',
          isServerDown: isServerIssue,
          statusCode: code,
        );
      }
      onProgress?.call(0.8, 'Video uploaded successfully.');

      // Step 3: HTTP PUT thumbnail binary if valid and present
      String? resolvedThumbnailUrl;
      if (thumbUploadUrl != null && thumbnailPath != null && thumbSize > 0) {
        final thumbFile = File(thumbnailPath);
        if (await thumbFile.exists()) {
          onProgress?.call(0.85, 'Uploading thumbnail...');
          final thumbBytes = await thumbFile.readAsBytes();
          final thumbHeaders = <String, String>{
            'Content-Type': 'image/jpeg',
            'Content-Length': thumbBytes.length.toString(),
          };
          if (uploadToken != null && uploadToken.isNotEmpty) {
            thumbHeaders['X-Upload-Token'] = uploadToken;
          }
          final thumbResp = await client
              .put(
                Uri.parse(thumbUploadUrl),
                headers: thumbHeaders,
                body: thumbBytes,
              )
              .timeout(const Duration(seconds: 30));
          if (thumbResp.statusCode >= 200 && thumbResp.statusCode < 300) {
            resolvedThumbnailUrl = thumbnailUrl;
          }
        }
      }

      onProgress?.call(1.0, 'Streaming player page ready.');
      return UploadResult.success(
        playerUrl: playerUrl,
        uploadId: uploadId,
        manageToken: manageToken,
        thumbnailUrl: resolvedThumbnailUrl,
        expiresAt: expiresAt,
      );
    } catch (e) {
      if (_isCancelled) {
        return const UploadResult.failure(errorMessage: 'Upload was cancelled.');
      }
      final isNetworkOrServer = e is SocketException ||
          e is http.ClientException ||
          e is TimeoutException ||
          e.toString().contains('Failed host lookup') ||
          e.toString().contains('Connection refused') ||
          e.toString().contains('timed out');

      return UploadResult.failure(
        errorMessage: isNetworkOrServer
            ? 'Cannot reach cloud server. Server may be paused, offline, or your device is disconnected.'
            : 'Error during upload: $e',
        isServerDown: isNetworkOrServer,
        statusCode: isNetworkOrServer ? 503 : null,
      );
    } finally {
      if (_activeClient == client) {
        _activeClient = null;
      }
      client.close();
    }
  }

  @override
  void cancelUpload() {
    _isCancelled = true;
    _activeClient?.close();
    _activeClient = null;
  }

  @override
  Future<bool> checkServerHealth() async {
    final detailed = await checkServerHealthDetailed();
    return detailed.canUpload;
  }

  @override
  Future<ServerHealthStatus> checkServerHealthDetailed() async {
    final client = _clientFactory();
    final sw = Stopwatch()..start();
    try {
      final baseUri = Uri.parse(workerEndpoint).resolve('/health');
      final response =
          await client.get(baseUri).timeout(const Duration(seconds: 4));
      sw.stop();

      if (response.statusCode == 200) {
        Map<String, dynamic> body = {};
        try {
          body = json.decode(response.body) as Map<String, dynamic>;
        } catch (_) {}
        final paused = body['paused'] == true || body['status'] == 'maintenance';
        return ServerHealthStatus(
          isOnline: true,
          isPaused: paused,
          latencyMs: sw.elapsedMilliseconds,
          maxUploadBytes:
              (body['maxUploadBytes'] as num?)?.toInt() ?? maxUploadBytes,
          message: paused ? 'Cloud service is paused' : 'Cloud ready',
        );
      }
      return ServerHealthStatus(
        isOnline: response.statusCode < 500,
        isPaused: response.statusCode == 503,
        latencyMs: sw.elapsedMilliseconds,
        message: 'Server returned HTTP ${response.statusCode}',
      );
    } catch (_) {
      return const ServerHealthStatus(
        isOnline: false,
        isPaused: false,
        message: 'Cloud unreachable (offline mode active)',
      );
    } finally {
      client.close();
    }
  }

  @override
  Future<bool> revokeShare({
    required String uploadId,
    required String manageToken,
  }) async {
    final client = _clientFactory();
    try {
      final deleteUri =
          Uri.parse(workerEndpoint).resolve('/api/recordings/$uploadId');
      final response = await client
          .delete(
            deleteUri,
            headers: {'X-Manage-Token': manageToken},
          )
          .timeout(const Duration(seconds: 15));
      return response.statusCode >= 200 && response.statusCode < 300;
    } catch (_) {
      return false;
    } finally {
      client.close();
    }
  }

  @override
  Future<bool> updateShareSettings({
    required String uploadId,
    required String manageToken,
    int? expiresInDays,
    String? accessMode,
    String? passcode,
  }) async {
    final client = _clientFactory();
    try {
      final patchUri =
          Uri.parse(workerEndpoint).resolve('/api/recordings/$uploadId');
      final payload = <String, dynamic>{
        if (expiresInDays != null)
          'expiresInDays': expiresInDays.clamp(1, maxExpiryDays),
        'accessMode': ?accessMode,
        'passcode': ?passcode,
      };
      final response = await client
          .patch(
            patchUri,
            headers: {
              'Content-Type': 'application/json',
              'X-Manage-Token': manageToken,
            },
            body: json.encode(payload),
          )
          .timeout(const Duration(seconds: 15));
      return response.statusCode >= 200 && response.statusCode < 300;
    } catch (_) {
      return false;
    } finally {
      client.close();
    }
  }
}

/// Mock upload service simulating pre-signed URL request, video PUT, thumbnail PUT,
/// and streaming player URL generation.
class MockUploadService implements UploadService {
  bool _isCancelled = false;
  bool _simulateFailure = false;
  bool _simulateServerDown = false;

  void setSimulateFailure(bool fail) {
    _simulateFailure = fail;
  }

  void setSimulateServerDown(bool down) {
    _simulateServerDown = down;
  }

  bool get willFail => _simulateFailure;
  bool get willSimulateServerDown => _simulateServerDown;

  @override
  Future<bool> checkServerHealth() async {
    await Future.delayed(const Duration(milliseconds: 50));
    return !_simulateServerDown;
  }

  @override
  Future<ServerHealthStatus> checkServerHealthDetailed() async {
    await Future.delayed(const Duration(milliseconds: 50));
    if (_simulateServerDown) {
      return const ServerHealthStatus(
        isOnline: false,
        isPaused: true,
        latencyMs: 50,
        message: 'Simulated server paused',
      );
    }
    return const ServerHealthStatus(
      isOnline: true,
      isPaused: false,
      latencyMs: 42,
      message: 'Local simulator ready',
    );
  }

  @override
  Future<UploadResult> uploadRecording({
    required String videoPath,
    required String? thumbnailPath,
    Duration? trimStart,
    Duration? trimEnd,
    String? title,
    List<RecordingMarker> markers = const [],
    int expiresInDays = 30,
    String accessMode = 'anyone',
    String? passcode,
    void Function(double progress, String stage)? onProgress,
  }) async {
    _isCancelled = false;

    // Step 1: Simulate signed-URL negotiation
    onProgress?.call(0.1, 'Requesting pre-signed upload URLs...');
    await Future.delayed(const Duration(milliseconds: 300));

    if (_isCancelled) {
      return const UploadResult.failure(errorMessage: 'Upload was cancelled.');
    }

    if (_simulateServerDown) {
      return const UploadResult.failure(
        errorMessage:
            'Cloud storage server is temporarily paused or at billing quota (Simulated HTTP 503).',
        isServerDown: true,
        statusCode: 503,
      );
    }

    if (_simulateFailure) {
      _simulateFailure = false; // Reset so retry works
      return const UploadResult.failure(
        errorMessage:
            'Backend Worker error: Unable to generate pre-signed upload URL. Please retry.',
      );
    }

    // Step 2: Simulate streaming video PUT (progress 0.15 -> 0.8)
    for (int step = 2; step <= 8; step++) {
      if (_isCancelled) {
        return const UploadResult.failure(errorMessage: 'Upload was cancelled.');
      }
      await Future.delayed(const Duration(milliseconds: 140));
      final progress = step / 10.0;
      final pct = (progress * 100).toInt();
      onProgress?.call(progress, 'Streaming video upload ($pct%)...');
    }

    // Step 3: Simulate thumbnail PUT (progress 0.85 -> 0.95)
    onProgress?.call(0.88, 'Uploading video thumbnail...');
    await Future.delayed(const Duration(milliseconds: 250));

    onProgress?.call(0.95, 'Finalizing streaming player page...');
    await Future.delayed(const Duration(milliseconds: 250));

    if (_isCancelled) {
      return const UploadResult.failure(errorMessage: 'Upload was cancelled.');
    }

    final uploadId = _generateRandomString(10);
    final manageToken = _generateRandomString(24);
    final playerUrl = 'https://share.qamate.io/r/$uploadId';
    final expiryDate = DateTime.now().add(Duration(days: expiresInDays.clamp(1, 30)));

    onProgress?.call(1.0, 'Streaming player page ready.');
    return UploadResult.success(
      playerUrl: playerUrl,
      uploadId: uploadId,
      manageToken: manageToken,
      expiresAt: expiryDate,
      thumbnailUrl: 'https://share.qamate.io/thumbs/$uploadId.jpg',
    );
  }

  @override
  void cancelUpload() {
    _isCancelled = true;
  }

  @override
  Future<bool> revokeShare({
    required String uploadId,
    required String manageToken,
  }) async {
    await Future.delayed(const Duration(milliseconds: 80));
    return true;
  }

  @override
  Future<bool> updateShareSettings({
    required String uploadId,
    required String manageToken,
    int? expiresInDays,
    String? accessMode,
    String? passcode,
  }) async {
    await Future.delayed(const Duration(milliseconds: 80));
    return true;
  }

  String _generateRandomString(int length) {
    const chars = 'abcdefghijklmnopqrstuvwxyz0123456789';
    final rnd = Random();
    return String.fromCharCodes(
      Iterable.generate(
        length,
        (_) => chars.codeUnitAt(rnd.nextInt(chars.length)),
      ),
    );
  }
}
