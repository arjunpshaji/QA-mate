import 'package:flutter/foundation.dart';
import '../models/recording_item.dart';
import '../services/history_repository.dart';
import '../services/upload_service.dart';

enum UploadStatus {
  idle,
  uploading,
  success,
  error,
}

class UploadProvider extends ChangeNotifier {
  final UploadService uploadService;
  final RecordingHistoryRepository historyRepository;

  UploadProvider({
    required this.uploadService,
    required this.historyRepository,
  });

  UploadStatus _status = UploadStatus.idle;
  UploadStatus get status => _status;
  bool get isUploading => _status == UploadStatus.uploading;
  bool get isSuccess => _status == UploadStatus.success;
  bool get isError => _status == UploadStatus.error;

  double _progress = 0.0;
  double get progress => _progress;
  int get progressPercent => (_progress * 100).toInt();

  String _currentStage = 'Preparing upload...';
  String get currentStage => _currentStage;

  String? _shareUrl;
  String? get shareUrl => _shareUrl;

  String? _uploadId;
  String? get uploadId => _uploadId;

  String? _manageToken;
  String? get manageToken => _manageToken;

  DateTime? _expiresAt;
  DateTime? get expiresAt => _expiresAt;

  String? _errorMessage;
  String? get errorMessage => _errorMessage;

  bool _isServerDown = false;
  bool get isServerDown => _isServerDown;

  int? _serverStatusCode;
  int? get serverStatusCode => _serverStatusCode;

  RecordingItem? _activeItem;
  RecordingItem? get activeItem => _activeItem;

  ServerHealthStatus? _serverHealth;
  ServerHealthStatus? get serverHealth => _serverHealth;

  bool _isCheckingHealth = false;
  bool get isCheckingHealth => _isCheckingHealth;

  int _uploadGeneration = 0;

  Future<bool> checkServerHealth() async {
    final status = await refreshServerHealth();
    return status.canUpload;
  }

  Future<ServerHealthStatus> refreshServerHealth() async {
    _isCheckingHealth = true;
    notifyListeners();
    try {
      final result = await uploadService.checkServerHealthDetailed();
      _serverHealth = result;
      return result;
    } finally {
      _isCheckingHealth = false;
      notifyListeners();
    }
  }

  Future<bool> uploadRecording(
    RecordingItem item, {
    String? filePathOverride,
    int expiresInDays = 30,
    String accessMode = 'anyone',
    String? passcode,
  }) async {
    final generation = ++_uploadGeneration;
    _activeItem = item;
    _status = UploadStatus.uploading;
    _progress = 0.0;
    _currentStage = 'Requesting pre-signed upload authorization...';
    _errorMessage = null;
    _shareUrl = null;
    _uploadId = null;
    _manageToken = null;
    _isServerDown = false;
    _serverStatusCode = null;
    notifyListeners();

    try {
      final result = await uploadService.uploadRecording(
        videoPath: filePathOverride ?? item.filePath,
        thumbnailPath: item.thumbnailPath,
        trimStart: item.trimStart,
        trimEnd: item.trimEnd,
        title: item.fileName,
        markers: item.markers,
        expiresInDays: expiresInDays,
        accessMode: accessMode,
        passcode: passcode,
        onProgress: (p, stage) {
          if (generation != _uploadGeneration) return;
          _progress = p;
          _currentStage = stage;
          notifyListeners();
        },
      );

      // Ignore stale result if upload was cancelled or superseded (BUG M4).
      if (generation != _uploadGeneration) {
        return false;
      }

      if (result.isSuccess && result.playerUrl != null) {
        _status = UploadStatus.success;
        _shareUrl = result.playerUrl;
        _uploadId = result.uploadId;
        _manageToken = result.manageToken;
        _expiresAt =
            result.expiresAt ?? DateTime.now().add(Duration(days: expiresInDays));
        _progress = 1.0;
        _currentStage = 'Streaming player page ready!';
        _isServerDown = false;
        _serverStatusCode = null;

        final updated = item.copyWith(
          shareUrl: _shareUrl,
          uploadId: _uploadId,
          manageToken: _manageToken,
          expiresAt: _expiresAt,
          isPasscodeProtected: accessMode == 'passcode' &&
              passcode != null &&
              passcode.trim().isNotEmpty,
        );
        _activeItem = updated;
        await historyRepository.saveRecording(updated);

        notifyListeners();
        return true;
      } else {
        _status = UploadStatus.error;
        _isServerDown = result.isServerDown;
        _serverStatusCode = result.statusCode;
        _errorMessage = result.errorMessage ??
            'Upload failed. Check your network connection and try again.';
        notifyListeners();
        return false;
      }
    } catch (e) {
      if (generation != _uploadGeneration) return false;
      _status = UploadStatus.error;
      _isServerDown = true;
      _serverStatusCode = 500;
      _errorMessage = 'An unexpected error occurred during upload: $e';
      notifyListeners();
      return false;
    }
  }

  Future<bool> revokeShare(RecordingItem item) async {
    if (item.uploadId == null || item.manageToken == null) {
      final cleared = item.clearShareInfo();
      await historyRepository.saveRecording(cleared);
      return true;
    }
    final ok = await uploadService.revokeShare(
      uploadId: item.uploadId!,
      manageToken: item.manageToken!,
    );
    if (ok) {
      final cleared = item.clearShareInfo();
      await historyRepository.saveRecording(cleared);
      if (_activeItem?.id == item.id) {
        _activeItem = cleared;
      }
      notifyListeners();
    }
    return ok;
  }

  Future<RecordingItem?> updateShareSettings(
    RecordingItem item, {
    int? expiresInDays,
    String? accessMode,
    String? passcode,
  }) async {
    if (item.uploadId == null || item.manageToken == null) return null;
    final ok = await uploadService.updateShareSettings(
      uploadId: item.uploadId!,
      manageToken: item.manageToken!,
      expiresInDays: expiresInDays,
      accessMode: accessMode,
      passcode: passcode,
    );
    if (!ok) return null;

    final updated = item.copyWith(
      expiresAt: expiresInDays != null
          ? DateTime.now().add(Duration(days: expiresInDays.clamp(1, 30)))
          : item.expiresAt,
      isPasscodeProtected: accessMode != null
          ? accessMode == 'passcode'
          : item.isPasscodeProtected,
    );
    await historyRepository.saveRecording(updated);
    if (_activeItem?.id == item.id) {
      _activeItem = updated;
    }
    notifyListeners();
    return updated;
  }

  Future<bool> retry() async {
    if (_activeItem != null) {
      return await uploadRecording(_activeItem!);
    }
    return false;
  }

  void cancel() {
    _uploadGeneration++;
    uploadService.cancelUpload();
    _status = UploadStatus.idle;
    _progress = 0.0;
    _currentStage = 'Cancelled';
    _isServerDown = false;
    _serverStatusCode = null;
    notifyListeners();
  }

  void reset() {
    _uploadGeneration++;
    _status = UploadStatus.idle;
    _progress = 0.0;
    _currentStage = 'Preparing upload...';
    _shareUrl = null;
    _uploadId = null;
    _manageToken = null;
    _expiresAt = null;
    _errorMessage = null;
    _isServerDown = false;
    _serverStatusCode = null;
    _activeItem = null;
    notifyListeners();
  }
}
