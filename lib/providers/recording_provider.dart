import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/overlay_event.dart';
import '../models/recording_item.dart';
import '../services/app_overlay_manager.dart';
import '../services/history_repository.dart';
import '../services/screen_recorder_service.dart';
import '../services/thumbnail_service.dart';
import '../services/upload_service.dart';

enum RecordingStatus {
  idle,
  preparing,
  recording,
  paused,
  finishing,
  error,
}

class RecordingProvider extends ChangeNotifier {
  static const String _prefsResolutionKey = 'qa_mate_pref_resolution';
  static const String _prefsFpsKey = 'qa_mate_pref_fps';
  static const String _prefsBitrateKey = 'qa_mate_pref_bitrate';
  static const String _prefsCountdownKey = 'qa_mate_pref_countdown';
  static const String _prefsMicKey = 'qa_mate_pref_mic';
  static const String _prefsDeviceSoundKey = 'qa_mate_pref_device_sound';

  final ScreenRecorderService recorderService;
  final RecordingHistoryRepository historyRepository;
  final ThumbnailService thumbnailService;
  final AppOverlayManager overlayManager;

  RecordingProvider({
    required this.recorderService,
    required this.historyRepository,
    ThumbnailService? thumbnailService,
    AppOverlayManager? overlayManager,
  })  : thumbnailService = thumbnailService ?? AppThumbnailService(),
        overlayManager = overlayManager ?? AppOverlayManager.instance {
    recorderService.setExternalEventHandler(_handleExternalEvent);
    _init();
  }

  RecordingStatus _status = RecordingStatus.idle;
  RecordingStatus get status => _status;
  bool get isRecording => _status == RecordingStatus.recording;
  bool get isPaused => _status == RecordingStatus.paused;
  bool get isIdle => _status == RecordingStatus.idle;
  bool get isBusy =>
      _status == RecordingStatus.recording ||
      _status == RecordingStatus.paused ||
      _status == RecordingStatus.preparing ||
      _status == RecordingStatus.finishing;

  RecorderPermissionStatus _permissionStatus = RecorderPermissionStatus.unknown;
  RecorderPermissionStatus get permissionStatus => _permissionStatus;
  bool get hasPermission =>
      _permissionStatus == RecorderPermissionStatus.granted;

  Duration _elapsed = Duration.zero;
  Duration get elapsed => _elapsed;

  static const Duration maxDuration = Duration(minutes: 5);
  static const Duration warningThreshold = Duration(minutes: 4);
  static const Duration criticalThreshold = Duration(minutes: 4, seconds: 30);

  bool get isNearLimit => _elapsed >= warningThreshold;
  bool get isCriticalLimit => _elapsed >= criticalThreshold;
  Duration get remainingTime => maxDuration - _elapsed;

  String? _errorMessage;
  String? get errorMessage => _errorMessage;

  bool _isAudioEnabled = true;
  bool get isAudioEnabled => _isAudioEnabled;

  bool _deviceSoundEnabled = false;
  bool get deviceSoundEnabled => _deviceSoundEnabled;

  bool _isShowTouchesEnabled = false;
  bool get isShowTouchesEnabled => _isShowTouchesEnabled;

  String _resolution = '1080p';
  String get resolution => _resolution;

  int _frameRate = 60;
  int get frameRate => _frameRate;

  int _bitrateMbps = 12;
  int get bitrateMbps => _bitrateMbps;

  int _countdownSeconds = 3;
  int get countdownSeconds => _countdownSeconds;

  bool _canWriteSettings = true;
  bool get canWriteSettings => _canWriteSettings;

  bool _isOverlayActive = false;
  bool get isOverlayActive => _isOverlayActive;

  final List<RecordingMarker> _markers = [];
  List<RecordingMarker> get markers => List.unmodifiable(_markers);

  /// Estimated cloud size in MB per minute at the chosen bitrate.
  double get estimatedMbPerMinute => (_bitrateMbps * 60.0) / 8.0;

  /// Estimated max minutes at current bitrate before hitting the 95 MB Worker upload cap.
  int get maxSafeMinutesForCloud =>
      (PresignedUploadService.maxUploadBytes / (1024 * 1024) / estimatedMbPerMinute)
          .floor()
          .clamp(1, maxDuration.inMinutes);

  bool get exceedsCloudLimitAtMaxDuration =>
      (estimatedMbPerMinute * maxDuration.inMinutes) >
      (PresignedUploadService.maxUploadBytes / (1024 * 1024));

  /// Notifies when a recording was completed (from overlay, max limit, or external stop).
  final ValueNotifier<RecordingItem?> lastCompletedRecording = ValueNotifier(null);

  void setResolution(String res) {
    _resolution = res;
    _savePrefString(_prefsResolutionKey, res);
    notifyListeners();
  }

  void setFrameRate(int fps) {
    _frameRate = fps;
    _savePrefInt(_prefsFpsKey, fps);
    notifyListeners();
  }

  void setBitrate(int bitrate) {
    _bitrateMbps = bitrate;
    _savePrefInt(_prefsBitrateKey, bitrate);
    notifyListeners();
  }

  void setCountdownSeconds(int seconds) {
    _countdownSeconds = seconds;
    _savePrefInt(_prefsCountdownKey, seconds);
    notifyListeners();
  }

  void toggleDeviceSound(bool enabled) {
    _deviceSoundEnabled = enabled;
    _savePrefBool(_prefsDeviceSoundKey, enabled);
    notifyListeners();
  }

  RecordingItem? _currentRecording;
  RecordingItem? get currentRecording => _currentRecording;

  Timer? _tickerTimer;
  DateTime? _recordingStartTime;
  String? _activeRecordingPath;

  Future<void> _init() async {
    await _loadPreferences();
    await checkPermissions();
    await _initShowTouches();
  }

  Future<void> _loadPreferences() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _resolution = prefs.getString(_prefsResolutionKey) ?? _resolution;
      _frameRate = prefs.getInt(_prefsFpsKey) ?? _frameRate;
      _bitrateMbps = prefs.getInt(_prefsBitrateKey) ?? _bitrateMbps;
      _countdownSeconds = prefs.getInt(_prefsCountdownKey) ?? _countdownSeconds;
      _isAudioEnabled = prefs.getBool(_prefsMicKey) ?? _isAudioEnabled;
      _deviceSoundEnabled =
          prefs.getBool(_prefsDeviceSoundKey) ?? _deviceSoundEnabled;
      notifyListeners();
    } catch (_) {}
  }

  Future<void> _savePrefString(String key, String value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(key, value);
    } catch (_) {}
  }

  Future<void> _savePrefInt(String key, int value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(key, value);
    } catch (_) {}
  }

  Future<void> _savePrefBool(String key, bool value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(key, value);
    } catch (_) {}
  }

  Future<void> _initShowTouches() async {
    try {
      _canWriteSettings = await recorderService.canWriteSettings();
      final systemVal = await recorderService.getShowTouches();
      _isShowTouchesEnabled = systemVal;
      notifyListeners();
    } catch (e) {
      debugPrint('Error initializing show touches: $e');
    }
  }

  void _syncOverlayState({String? status}) {
    overlayManager.sendStateUpdate(
      elapsedSeconds: _elapsed.inSeconds,
      isPaused: _status == RecordingStatus.paused,
      isAudioEnabled: _isAudioEnabled,
      isTouchesEnabled: _isShowTouchesEnabled,
      status: status ?? _status.name,
      markerCount: _markers.length,
    );
  }

  void toggleAudio(bool enabled) {
    _isAudioEnabled = enabled;
    _savePrefBool(_prefsMicKey, enabled);
    notifyListeners();
    _syncOverlayState();
  }

  /// Adds a timestamped marker at the current elapsed recording position (Cap v0.6.3).
  void addMarker({String? label}) {
    if (_status != RecordingStatus.recording &&
        _status != RecordingStatus.paused) {
      return;
    }
    final currentElapsed = _computeCurrentElapsed();
    final trimmed = label?.trim();
    final markerLabel = (trimmed != null && trimmed.isNotEmpty)
        ? trimmed
        : 'Moment #${_markers.length + 1}';
    _markers.add(
      RecordingMarker(
        timestampMs: currentElapsed.inMilliseconds,
        label: markerLabel,
      ),
    );
    notifyListeners();
    _syncOverlayState();
  }

  Duration _computeCurrentElapsed() {
    if (_status == RecordingStatus.recording && _recordingStartTime != null) {
      return DateTime.now().difference(_recordingStartTime!);
    }
    return _elapsed;
  }

  Future<void> togglePause() async {
    if (_status == RecordingStatus.recording) {
      final ok = await recorderService.pauseRecording();
      if (!ok) {
        debugPrint('Native pause failed or unsupported on this device');
        return;
      }
      _elapsed = _computeCurrentElapsed();
      _status = RecordingStatus.paused;
      _tickerTimer?.cancel();
      notifyListeners();
      _syncOverlayState(status: 'paused');
    } else if (_status == RecordingStatus.paused) {
      final ok = await recorderService.resumeRecording();
      if (!ok) {
        debugPrint('Native resume failed');
        return;
      }
      _status = RecordingStatus.recording;
      _recordingStartTime = DateTime.now().subtract(_elapsed);
      _startTimer();
      notifyListeners();
      _syncOverlayState(status: 'recording');
    }
  }

  Future<bool> toggleShowTouches(bool enabled) async {
    _canWriteSettings = await recorderService.canWriteSettings();
    final systemVal = await recorderService.getShowTouches();

    if (enabled) {
      if (systemVal) {
        _isShowTouchesEnabled = true;
        notifyListeners();
        _syncOverlayState();
        return true;
      }

      if (_canWriteSettings) {
        try {
          final ok = await recorderService.setShowTouches(true);
          _isShowTouchesEnabled = ok;
          notifyListeners();
          _syncOverlayState();
          return ok;
        } catch (e) {
          debugPrint('Error enabling show touches: $e');
          _isShowTouchesEnabled = false;
          notifyListeners();
          _syncOverlayState();
          return false;
        }
      } else {
        _isShowTouchesEnabled = false;
        notifyListeners();
        _syncOverlayState();
        return false;
      }
    } else {
      if (_canWriteSettings) {
        try {
          await recorderService.setShowTouches(false);
        } catch (e) {
          debugPrint('Error disabling show touches: $e');
        }
      }
      _isShowTouchesEnabled = false;
      notifyListeners();
      _syncOverlayState();
      return true;
    }
  }

  Future<bool> openWriteSettings() async {
    final res = await recorderService.openWriteSettings();
    await refreshShowTouches();
    return res;
  }

  Future<bool> openDeveloperSettings() async {
    return await recorderService.openDeveloperSettings();
  }

  Future<void> refreshShowTouches() async {
    try {
      _canWriteSettings = await recorderService.canWriteSettings();
      final systemVal = await recorderService.getShowTouches();
      _isShowTouchesEnabled = systemVal;
      notifyListeners();
    } catch (e) {
      debugPrint('Error refreshing show touches: $e');
    }
  }

  Future<void> checkPermissions() async {
    try {
      _permissionStatus = await recorderService.checkPermissions(
        requireMicrophone: _isAudioEnabled,
      );
      notifyListeners();
    } catch (e) {
      debugPrint('Error checking permissions: $e');
    }
  }

  Future<bool> requestPermissions() async {
    try {
      _permissionStatus = await recorderService.requestPermissions(
        requireMicrophone: _isAudioEnabled,
      );
      notifyListeners();
      return _permissionStatus == RecorderPermissionStatus.granted;
    } catch (e) {
      debugPrint('Error requesting permissions: $e');
      _errorMessage = 'Could not request permissions: $e';
      notifyListeners();
      return false;
    }
  }

  Future<void> openSettings() async {
    await recorderService.openSettings();
    await checkPermissions();
  }

  Future<bool> startRecording() async {
    if (isBusy) {
      return false;
    }

    _errorMessage = null;
    _status = RecordingStatus.preparing;
    _markers.clear();
    notifyListeners();

    try {
      // 1. Verify permissions (only requiring mic when Voice is On - Cap #5790)
      final currentPerm = await recorderService.checkPermissions(
        requireMicrophone: _isAudioEnabled,
      );
      _permissionStatus = currentPerm;
      if (_permissionStatus != RecorderPermissionStatus.granted) {
        final granted = await requestPermissions();
        if (!granted) {
          _status = RecordingStatus.error;
          _errorMessage =
              _permissionStatus == RecorderPermissionStatus.permanentlyDenied
                  ? 'Permission is permanently denied. Please enable required permissions in system settings.'
                  : 'Permission is required to capture audio and notify during screen recording.';
          notifyListeners();
          return false;
        }
      }

      // 2. Request overlay permission BEFORE starting capture so we don't jump to Settings mid-recording
      try {
        final hasOverlayPermission =
            await overlayManager.isPermissionGranted();
        if (!hasOverlayPermission) {
          await overlayManager.requestPermission();
        }
      } catch (e) {
        debugPrint('Overlay permission pre-check error: $e');
      }

      // 3. Prepare output file path in app documents directory
      final dir = await _getRecordingsDirectory();
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      final fileName = 'rec_$timestamp.mp4';
      final outputPath = '${dir.path}/$fileName';
      _activeRecordingPath = outputPath;

      // 4. Trigger native recorder with real settings
      final started = await recorderService.startRecording(
        outputPath: outputPath,
        showTouches: _isShowTouchesEnabled,
        resolution: _resolution,
        frameRate: _frameRate,
        bitrateMbps: _bitrateMbps,
        enableMicrophone: _isAudioEnabled,
        enableDeviceAudio: _deviceSoundEnabled,
      );
      if (!started) {
        _activeRecordingPath = null;
        _status = RecordingStatus.error;
        _errorMessage = 'Failed to start native screen capture.';
        notifyListeners();
        return false;
      }

      // 5. Start elapsed timer
      _elapsed = Duration.zero;
      _recordingStartTime = DateTime.now();
      _status = RecordingStatus.recording;
      _startTimer();

      // 6. Attach overlay action listener BEFORE showing overlay so requestSync is never missed.
      try {
        overlayManager.startListening((action, payload) async {
          switch (action) {
            case OverlayAction.stop:
              final item = await stopRecording();
              await recorderService.bringAppToForeground();
              if (item != null) {
                lastCompletedRecording.value = item;
              }
              break;
            case OverlayAction.pauseResume:
              await togglePause();
              break;
            case OverlayAction.toggleMic:
              toggleAudio(!_isAudioEnabled);
              break;
            case OverlayAction.toggleTouches:
              await toggleShowTouches(!_isShowTouchesEnabled);
              break;
            case OverlayAction.addMarker:
              addMarker(label: payload is String ? payload : null);
              break;
            case OverlayAction.discard:
              await cancelRecording();
              await recorderService.bringAppToForeground();
              break;
            case OverlayAction.openApp:
              await recorderService.bringAppToForeground();
              break;
            case OverlayAction.requestSync:
              _syncOverlayState();
              break;
          }
        });
        _isOverlayActive = await overlayManager.showOverlay(
          initialState: OverlayStateUpdate(
            elapsedSeconds: 0,
            isPaused: false,
            isAudioEnabled: _isAudioEnabled,
            isTouchesEnabled: _isShowTouchesEnabled,
            status: 'recording',
            markerCount: 0,
          ),
        );
      } catch (e) {
        _isOverlayActive = false;
        debugPrint('Overlay setup error: $e');
      }

      notifyListeners();
      return true;
    } catch (e) {
      _activeRecordingPath = null;
      _status = RecordingStatus.error;
      _errorMessage = e.toString();
      _stopTimer();
      notifyListeners();
      return false;
    }
  }

  Future<RecordingItem?> stopRecording() async {
    if (_status != RecordingStatus.recording &&
        _status != RecordingStatus.paused) {
      return null;
    }

    final accurateDuration = _computeCurrentElapsed();
    _status = RecordingStatus.finishing;
    _stopTimer();
    _isOverlayActive = false;
    _syncOverlayState(status: 'idle');
    overlayManager.stopListening();
    await overlayManager.closeOverlay();
    notifyListeners();

    try {
      final String? outputPath = await recorderService.stopRecording();
      if (outputPath == null) {
        _activeRecordingPath = null;
        _status = RecordingStatus.error;
        _errorMessage = 'Could not retrieve recording output path.';
        notifyListeners();
        return null;
      }

      return await _finalizeCompletedFile(outputPath, accurateDuration);
    } catch (e) {
      _activeRecordingPath = null;
      _status = RecordingStatus.error;
      _errorMessage = 'Error saving recording: $e';
      notifyListeners();
      return null;
    }
  }

  Future<RecordingItem> _finalizeCompletedFile(
    String outputPath,
    Duration duration,
  ) async {
    final file = File(outputPath);
    int size = 0;
    if (await file.exists()) {
      size = await file.length();
    }

    String? thumbPath;
    try {
      thumbPath = await thumbnailService.generateThumbnail(outputPath);
    } catch (e) {
      debugPrint('Thumbnail generation error: $e');
    }

    final capturedMarkers = List<RecordingMarker>.from(_markers);
    _markers.clear();
    _activeRecordingPath = null;

    final recording = RecordingItem(
      id: DateTime.now().millisecondsSinceEpoch.toString(),
      filePath: outputPath,
      fileName: outputPath.split(Platform.pathSeparator).last,
      createdAt: DateTime.now(),
      duration: duration,
      fileSizeBytes: size,
      thumbnailPath: thumbPath,
      trimStart: Duration.zero,
      trimEnd: duration,
      markers: capturedMarkers,
      resolution: _resolution,
      frameRate: _frameRate,
      bitrateMbps: _bitrateMbps,
    );

    _currentRecording = recording;
    await historyRepository.saveRecording(recording);

    _status = RecordingStatus.idle;
    _elapsed = Duration.zero;
    notifyListeners();
    return recording;
  }

  Future<void> _handleExternalEvent(
    String event,
    Map<String, dynamic>? data,
  ) async {
    if (event == 'onRecordingStopped') {
      if (_status != RecordingStatus.recording &&
          _status != RecordingStatus.paused) {
        return;
      }
      final accurateDuration = _computeCurrentElapsed();
      _status = RecordingStatus.finishing;
      _stopTimer();
      _isOverlayActive = false;
      _syncOverlayState(status: 'idle');
      overlayManager.stopListening();
      await overlayManager.closeOverlay();
      notifyListeners();

      final path = (data?['outputPath'] as String?) ?? _activeRecordingPath;
      if (path != null && path.isNotEmpty) {
        try {
          final item = await _finalizeCompletedFile(path, accurateDuration);
          lastCompletedRecording.value = item;
        } catch (e) {
          _status = RecordingStatus.error;
          _errorMessage = 'Error saving stopped recording: $e';
          notifyListeners();
        }
      } else {
        _status = RecordingStatus.idle;
        _elapsed = Duration.zero;
        notifyListeners();
      }
    } else if (event == 'onRecordingError') {
      _stopTimer();
      _isOverlayActive = false;
      _syncOverlayState(status: 'idle');
      overlayManager.stopListening();
      await overlayManager.closeOverlay();
      _status = RecordingStatus.error;
      _errorMessage =
          (data?['message'] as String?) ?? 'Native recording interrupted.';
      notifyListeners();
    }
  }

  Future<void> cancelRecording() async {
    _stopTimer();
    _markers.clear();
    _activeRecordingPath = null;
    _isOverlayActive = false;
    _syncOverlayState(status: 'idle');
    overlayManager.stopListening();
    await overlayManager.closeOverlay();
    await recorderService.cancelRecording();
    _status = RecordingStatus.idle;
    _elapsed = Duration.zero;
    notifyListeners();
  }

  Future<void> discardCurrentRecording() async {
    if (_currentRecording != null) {
      try {
        final isShared = await historyRepository.isFilePathShared(
          _currentRecording!.filePath,
          excludeId: _currentRecording!.id,
        );
        if (!isShared) {
          final file = File(_currentRecording!.filePath);
          if (await file.exists()) {
            await file.delete();
          }
        }
        await historyRepository.deleteRecording(_currentRecording!.id);
      } catch (e) {
        debugPrint('Error deleting discarded recording: $e');
      }
      _currentRecording = null;
      notifyListeners();
    }
  }

  void setCurrentRecording(RecordingItem item) {
    _currentRecording = item;
    notifyListeners();
  }

  void clearError() {
    _errorMessage = null;
    if (_status == RecordingStatus.error) {
      _status = RecordingStatus.idle;
    }
    notifyListeners();
  }

  void _startTimer() {
    _tickerTimer?.cancel();
    _tickerTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (_recordingStartTime != null) {
        _elapsed = DateTime.now().difference(_recordingStartTime!);
      } else {
        _elapsed += const Duration(seconds: 1);
      }

      overlayManager.sendStateUpdate(
        elapsedSeconds: _elapsed.inSeconds,
        isPaused: _status == RecordingStatus.paused,
        isAudioEnabled: _isAudioEnabled,
        isTouchesEnabled: _isShowTouchesEnabled,
        status: _status.name,
        markerCount: _markers.length,
      );

      // Enforce max 5-minute duration and navigate to preview on completion (BUG M1).
      if (_elapsed >= maxDuration) {
        _elapsed = maxDuration;
        stopRecording().then((item) {
          if (item != null) {
            lastCompletedRecording.value = item;
          }
        });
      } else {
        notifyListeners();
      }
    });
  }

  void _stopTimer() {
    _tickerTimer?.cancel();
    _tickerTimer = null;
    _recordingStartTime = null;
  }

  Future<Directory> _getRecordingsDirectory() async {
    try {
      final docsDir = await getApplicationDocumentsDirectory();
      final recordingsDir = Directory('${docsDir.path}/recordings');
      if (!await recordingsDir.exists()) {
        await recordingsDir.create(recursive: true);
      }
      return recordingsDir;
    } catch (_) {
      return Directory.systemTemp.createTempSync('qa_mate_rec');
    }
  }

  @override
  void dispose() {
    _stopTimer();
    recorderService.setExternalEventHandler(null);
    lastCompletedRecording.dispose();
    super.dispose();
  }
}
