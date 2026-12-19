import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter_overlay_window/flutter_overlay_window.dart';
import '../models/overlay_event.dart';

/// Service to manage showing, updating, and handling events from the system overlay window across isolates.
class AppOverlayManager {
  static final AppOverlayManager instance = AppOverlayManager._internal();
  AppOverlayManager._internal();

  /// Compact overlay dimensions in logical dp so touches outside the pill pass through to underlying apps.
  static const int collapsedWidthDp = 252;
  static const int collapsedHeightDp = 58;
  static const int expandedWidthDp = 296;
  static const int expandedHeightDp = 148;

  // flutter_overlay_window 0.5.0 exposes a single-subscription StreamController.
  // Wrap it once in a broadcast StreamController per isolate so multiple listeners
  // or repeated start/stop cycles never throw "Stream has already been listened to".
  static final StreamController<dynamic> _broadcastController =
      StreamController<dynamic>.broadcast();
  static bool _nativeListenerAttached = false;

  static Stream<dynamic> get overlayEvents {
    if (!_nativeListenerAttached) {
      _nativeListenerAttached = true;
      FlutterOverlayWindow.overlayListener.listen(
        (event) => _broadcastController.add(event),
        onError: (Object err, StackTrace st) =>
            _broadcastController.addError(err, st),
      );
    }
    return _broadcastController.stream;
  }

  StreamSubscription? _listenerSubscription;
  void Function(String action, dynamic payload)? _onActionReceived;
  OverlayStateUpdate? _lastStateUpdate;

  /// Returns the most recent state broadcasted to the overlay.
  OverlayStateUpdate? get lastStateUpdate => _lastStateUpdate;

  double get _devicePixelRatio {
    try {
      final views = PlatformDispatcher.instance.views;
      if (views.isNotEmpty) {
        return views.first.devicePixelRatio.clamp(1.0, 4.0);
      }
    } catch (_) {}
    return 3.0;
  }

  /// Check if the system alert window permission is granted.
  Future<bool> isPermissionGranted() async {
    if (kIsWeb || !Platform.isAndroid) return false;
    try {
      return await FlutterOverlayWindow.isPermissionGranted();
    } catch (e) {
      debugPrint('Error checking overlay permission: $e');
      return false;
    }
  }

  /// Request SYSTEM_ALERT_WINDOW permission.
  Future<bool> requestPermission() async {
    if (kIsWeb || !Platform.isAndroid) return false;
    try {
      final granted = await FlutterOverlayWindow.requestPermission();
      return granted ?? false;
    } catch (e) {
      debugPrint('Error requesting overlay permission: $e');
      return false;
    }
  }

  /// Show the floating system overlay window.
  /// Returns true if the external overlay window was successfully started.
  Future<bool> showOverlay({
    OverlayStateUpdate? initialState,
  }) async {
    if (kIsWeb || !Platform.isAndroid) return false;

    try {
      final hasPermission = await isPermissionGranted();
      if (!hasPermission) {
        return false;
      }

      final isActive = await FlutterOverlayWindow.isActive();
      if (isActive) {
        await closeOverlay();
      }

      final dpr = _devicePixelRatio;
      final initialWidthPx = (collapsedWidthDp * dpr).round();
      final initialHeightPx = (collapsedHeightDp * dpr).round();

      await FlutterOverlayWindow.showOverlay(
        enableDrag: true,
        overlayTitle: "QA Mate Screen Recorder",
        overlayContent: "Screen recording active",
        flag: OverlayFlag.defaultFlag,
        visibility: NotificationVisibility.visibilityPublic,
        alignment: OverlayAlignment.topCenter,
        positionGravity: PositionGravity.none,
        height: initialHeightPx,
        width: initialWidthPx,
      );

      // Sync initial state immediately and once more after engine resumes.
      final stateToSend = initialState ?? _lastStateUpdate;
      if (stateToSend != null) {
        sendUpdate(stateToSend);
        Future<void>.delayed(const Duration(milliseconds: 250), () {
          if (_lastStateUpdate != null) {
            sendUpdate(_lastStateUpdate!);
          }
        });
      }

      return true;
    } catch (e) {
      debugPrint('Error opening overlay window: $e');
      return false;
    }
  }

  /// Close the overlay window safely without hanging if already inactive.
  Future<void> closeOverlay() async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      final isActive = await FlutterOverlayWindow.isActive();
      if (isActive) {
        await FlutterOverlayWindow.closeOverlay().timeout(
          const Duration(seconds: 2),
          onTimeout: () => false,
        );
      }
    } catch (e) {
      debugPrint('Error closing overlay window: $e');
    }
  }

  /// Resize overlay window (e.g. when menu expands/collapses).
  Future<void> resizeOverlay({
    required int width,
    required int height,
    bool enableDrag = true,
  }) async {
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      await FlutterOverlayWindow.resizeOverlay(width, height, enableDrag);
    } catch (e) {
      debugPrint('Error resizing overlay: $e');
    }
  }

  /// Broadcast a typed state update to the overlay window.
  void sendUpdate(OverlayStateUpdate update) {
    if (kIsWeb || !Platform.isAndroid) return;
    _lastStateUpdate = update;
    try {
      FlutterOverlayWindow.shareData(update.toJson());
    } catch (e) {
      debugPrint('Error sending data to overlay: $e');
    }
  }

  /// Send recording state updates (elapsed time, audio muted, paused, etc.) to overlay.
  void sendStateUpdate({
    required int elapsedSeconds,
    required bool isPaused,
    required bool isAudioEnabled,
    required bool isTouchesEnabled,
    String? status,
    int markerCount = 0,
  }) {
    final update = OverlayStateUpdate(
      elapsedSeconds: elapsedSeconds,
      isPaused: isPaused,
      isAudioEnabled: isAudioEnabled,
      isTouchesEnabled: isTouchesEnabled,
      status: status ?? 'recording',
      markerCount: markerCount,
    );
    sendUpdate(update);
  }

  void _ensureListenerAttached() {
    if (_listenerSubscription != null) return;
    _listenerSubscription = overlayEvents.listen((raw) {
      try {
        if (raw == null) return;
        Map<String, dynamic> data;
        if (raw is String) {
          data = jsonDecode(raw) as Map<String, dynamic>;
        } else if (raw is Map) {
          data = Map<String, dynamic>.from(raw);
        } else {
          return;
        }

        final overlayAction = OverlayAction.fromMap(data);
        if (overlayAction.action.isNotEmpty) {
          if (overlayAction.action == OverlayAction.requestSync &&
              _lastStateUpdate != null) {
            sendUpdate(_lastStateUpdate!);
          }
          _onActionReceived?.call(overlayAction.action, overlayAction.payload);
        }
      } catch (e) {
        debugPrint('Error parsing message from overlay: $e');
      }
    });
  }

  /// Start listening for actions triggered from the overlay window.
  void startListening(void Function(String action, dynamic payload) onAction) {
    if (kIsWeb || !Platform.isAndroid) return;
    _onActionReceived = onAction;
    _ensureListenerAttached();
  }

  void stopListening() {
    _onActionReceived = null;
  }
}
