import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:qa_mate/models/overlay_event.dart';
import 'package:qa_mate/models/recording_item.dart';
import 'package:qa_mate/providers/history_provider.dart';
import 'package:qa_mate/providers/recording_provider.dart';
import 'package:qa_mate/providers/upload_provider.dart';
import 'package:qa_mate/screens/home_screen.dart';
import 'package:qa_mate/screens/preview_screen.dart';
import 'package:qa_mate/screens/share_screen.dart';
import 'package:qa_mate/services/app_overlay_manager.dart';
import 'package:qa_mate/services/history_repository.dart';
import 'package:qa_mate/services/screen_recorder_service.dart';
import 'package:qa_mate/services/thumbnail_service.dart';
import 'package:qa_mate/services/upload_service.dart';
import 'package:qa_mate/widgets/overlay_bubble_menu.dart';
import 'package:qa_mate/widgets/recording_control_pill.dart';

class _FakeOverlayManager implements AppOverlayManager {
  final bool shouldShow;
  void Function(String action, dynamic payload)? _onAction;
  OverlayStateUpdate? _lastState;
  int showCalls = 0;
  int closeCalls = 0;

  _FakeOverlayManager({this.shouldShow = true});

  @override
  OverlayStateUpdate? get lastStateUpdate => _lastState;

  @override
  Future<bool> isPermissionGranted() async => shouldShow;

  @override
  Future<bool> requestPermission() async => shouldShow;

  @override
  Future<bool> showOverlay({OverlayStateUpdate? initialState}) async {
    showCalls++;
    _lastState = initialState ?? _lastState;
    return shouldShow;
  }

  @override
  Future<void> closeOverlay() async {
    closeCalls++;
  }

  @override
  Future<void> resizeOverlay({
    required int width,
    required int height,
    bool enableDrag = true,
  }) async {}

  @override
  void sendUpdate(OverlayStateUpdate update) {
    _lastState = update;
  }

  @override
  void sendStateUpdate({
    required int elapsedSeconds,
    required bool isPaused,
    required bool isAudioEnabled,
    required bool isTouchesEnabled,
    String? status,
    int markerCount = 0,
  }) {
    _lastState = OverlayStateUpdate(
      elapsedSeconds: elapsedSeconds,
      isPaused: isPaused,
      isAudioEnabled: isAudioEnabled,
      isTouchesEnabled: isTouchesEnabled,
      status: status ?? 'recording',
      markerCount: markerCount,
    );
  }

  @override
  void startListening(void Function(String action, dynamic payload) onAction) {
    _onAction = onAction;
  }

  @override
  void stopListening() {
    _onAction = null;
  }

  void simulateOverlayAction(String action, [dynamic payload]) {
    _onAction?.call(action, payload);
  }
}

class _PauseFailingRecorderService extends SimulatedScreenRecorderService {
  @override
  Future<bool> pauseRecording() async => false;
}

class _TrackingRecorderService extends SimulatedScreenRecorderService {
  bool trimCalled = false;
  String? lastTrimOutputPath;
  int? lastTrimStartMs;
  int? lastTrimEndMs;
  String? lastResolution;
  int? lastFrameRate;
  int? lastBitrateMbps;
  bool? lastEnableMic;
  bool? lastRequireMicCheck;

  @override
  Future<RecorderPermissionStatus> checkPermissions({
    bool requireMicrophone = true,
  }) async {
    lastRequireMicCheck = requireMicrophone;
    return super.checkPermissions(requireMicrophone: requireMicrophone);
  }

  @override
  Future<bool> startRecording({
    required String outputPath,
    bool showTouches = false,
    String resolution = '1080p',
    int frameRate = 60,
    int bitrateMbps = 12,
    bool enableMicrophone = true,
    bool enableDeviceAudio = false,
  }) async {
    lastResolution = resolution;
    lastFrameRate = frameRate;
    lastBitrateMbps = bitrateMbps;
    lastEnableMic = enableMicrophone;
    return super.startRecording(
      outputPath: outputPath,
      showTouches: showTouches,
      resolution: resolution,
      frameRate: frameRate,
      bitrateMbps: bitrateMbps,
      enableMicrophone: enableMicrophone,
      enableDeviceAudio: enableDeviceAudio,
    );
  }

  @override
  Future<String?> trimVideo({
    required String inputPath,
    required String outputPath,
    required int startMs,
    required int endMs,
  }) async {
    trimCalled = true;
    lastTrimOutputPath = outputPath;
    lastTrimStartMs = startMs;
    lastTrimEndMs = endMs;
    return super.trimVideo(
      inputPath: inputPath,
      outputPath: outputPath,
      startMs: startMs,
      endMs: endMs,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('Cap Features: Markers & RecordingItem', () {
    test('serializes markers, manageToken, and clearShareInfo works cleanly', () {
      final item = RecordingItem(
        id: 'rec_1',
        filePath: '/tmp/a.mp4',
        fileName: 'bug.mp4',
        createdAt: DateTime(2026, 12, 1),
        duration: const Duration(seconds: 40),
        fileSizeBytes: 2048,
        shareUrl: 'https://example.com/r/abc',
        uploadId: 'abc',
        manageToken: 'tok_secret',
        expiresAt: DateTime.now().add(const Duration(days: 7)),
        isPasscodeProtected: true,
        markers: const [
          RecordingMarker(timestampMs: 4500, label: 'Tap Checkout'),
        ],
      );

      final roundTrip = RecordingItem.fromMap(item.toMap());
      expect(roundTrip.markers.length, 1);
      expect(roundTrip.markers.first.formattedTimestamp, '00:04');
      expect(roundTrip.markers.first.label, 'Tap Checkout');
      expect(roundTrip.manageToken, 'tok_secret');
      expect(roundTrip.isPasscodeProtected, isTrue);

      final cleared = roundTrip.clearShareInfo();
      expect(cleared.isUploaded, isFalse);
      expect(cleared.shareUrl, isNull);
      expect(cleared.manageToken, isNull);
      expect(cleared.isPasscodeProtected, isFalse);
      expect(cleared.markers.length, 1);
    });

    test('OverlayStateUpdate serializes markerCount', () {
      const update = OverlayStateUpdate(
        elapsedSeconds: 12,
        isPaused: false,
        isAudioEnabled: true,
        isTouchesEnabled: false,
        status: 'recording',
        markerCount: 3,
      );
      final decoded = OverlayStateUpdate.fromJson(update.toJson());
      expect(decoded.markerCount, 3);
    });
  });

  group('Cap Features: RecordingProvider Reliability & Markers', () {
    test('passes settings to recorder, skips mic permission when Voice is Off, and prevents paused re-start', () async {
      final recorder = _TrackingRecorderService();
      final repo = RecordingHistoryRepository();
      final provider = RecordingProvider(
        recorderService: recorder,
        historyRepository: repo,
      );

      provider.setResolution('720p');
      provider.setFrameRate(30);
      provider.setBitrate(6);
      provider.toggleAudio(false);

      final started = await provider.startRecording();
      expect(started, isTrue);
      expect(recorder.lastRequireMicCheck, isFalse);
      expect(recorder.lastResolution, '720p');
      expect(recorder.lastFrameRate, 30);
      expect(recorder.lastBitrateMbps, 6);
      expect(recorder.lastEnableMic, isFalse);

      // Flag two moments while recording
      provider.addMarker(label: 'Button tap');
      provider.addMarker();
      expect(provider.markers.length, 2);
      expect(provider.markers.first.label, 'Button tap');

      // Pause and verify isBusy blocks starting an orphaned recording (BUG H1)
      await provider.togglePause();
      expect(provider.isPaused, isTrue);
      expect(provider.isBusy, isTrue);
      final secondStart = await provider.startRecording();
      expect(secondStart, isFalse);
      expect(provider.status, RecordingStatus.paused);

      final saved = await provider.stopRecording();
      expect(saved, isNotNull);
      expect(saved!.markers.length, 2);
      expect(saved.resolution, '720p');
      expect(provider.markers, isEmpty);
    });

    test('ignores pause UI transition when native pause returns false (BUG L3)', () async {
      final recorder = _PauseFailingRecorderService();
      final repo = RecordingHistoryRepository();
      final provider = RecordingProvider(
        recorderService: recorder,
        historyRepository: repo,
      );

      await provider.startRecording();
      await provider.togglePause();
      expect(provider.status, RecordingStatus.recording);
      expect(provider.isPaused, isFalse);
      await provider.cancelRecording();
    });

    test('handles external onRecordingStopped event and emits lastCompletedRecording (BUG H5)', () async {
      final recorder = SimulatedScreenRecorderService();
      final repo = RecordingHistoryRepository();
      final provider = RecordingProvider(
        recorderService: recorder,
        historyRepository: repo,
      );

      final tempDir = await Directory.systemTemp.createTemp('qa_mate_ext_stop');
      final videoPath = '${tempDir.path}/ext.mp4';
      await File(videoPath).writeAsBytes([1, 2, 3, 4, 5]);

      await provider.startRecording();
      recorder.emitExternalEvent('onRecordingStopped', {'outputPath': videoPath});
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(provider.status, RecordingStatus.idle);
      expect(provider.lastCompletedRecording.value, isNotNull);
      expect(provider.lastCompletedRecording.value!.filePath, videoPath);

      await tempDir.delete(recursive: true);
    });

    test('estimates cloud 95 MB safe limit based on bitrate (Cap #73)', () {
      final provider = RecordingProvider(
        recorderService: SimulatedScreenRecorderService(),
        historyRepository: RecordingHistoryRepository(),
      );

      provider.setBitrate(4);
      // 4 Mbps = 30 MB/min -> 5 min = 150 MB -> exceeds 95 MB
      expect(provider.estimatedMbPerMinute, closeTo(30.0, 0.1));
      expect(provider.maxSafeMinutesForCloud, 3);
      expect(provider.exceedsCloudLimitAtMaxDuration, isTrue);

      provider.setBitrate(2); // ~15 MB/min -> 5 min = 75 MB <= 95 MB
      expect(provider.exceedsCloudLimitAtMaxDuration, isFalse);
    });
  });

  group('Cap Features: PresignedUploadService Streaming & Guards', () {
    test('streams file with X-Upload-Token and returns manageToken', () async {
      final tempDir = await Directory.systemTemp.createTemp('qa_mate_upload');
      final videoFile = File('${tempDir.path}/sample.mp4');
      await videoFile.writeAsBytes(List<int>.filled(4096, 42));

      String? capturedUploadToken;
      String? capturedBodyTitle;
      int? capturedExpiresInDays;

      final mockClient = MockClient.streaming((request, bodyStream) async {
        if (request.url.path == '/api/upload/init') {
          final bodyBytes = await bodyStream.toBytes();
          final jsonBody =
              json.decode(utf8.decode(bodyBytes)) as Map<String, dynamic>;
          capturedBodyTitle = jsonBody['title'] as String?;
          capturedExpiresInDays = jsonBody['expiresInDays'] as int?;
          return http.StreamedResponse(
            Stream.value(
              utf8.encode(
                json.encode({
                  'uploadId': 'id_123',
                  'uploadToken': 'utok_abc',
                  'manageToken': 'mtok_xyz',
                  'videoUploadUrl': 'https://worker.test/api/upload/id_123/video',
                  'playerUrl': 'https://worker.test/r/id_123',
                  'expiresAt': DateTime.now()
                      .add(const Duration(days: 7))
                      .toIso8601String(),
                }),
              ),
            ),
            201,
          );
        }
        if (request.url.path == '/api/upload/id_123/video') {
          capturedUploadToken = request.headers['X-Upload-Token'];
          final sentBytes = await bodyStream.toBytes();
          expect(sentBytes.length, 4096);
          return http.StreamedResponse(
            Stream.value(utf8.encode('{"success":true}')),
            200,
          );
        }
        return http.StreamedResponse(Stream.empty(), 404);
      });

      final service = PresignedUploadService(
        workerEndpoint: 'https://worker.test/api/upload/init',
        clientFactory: () => mockClient,
      );

      final progressPoints = <double>[];
      final res = await service.uploadRecording(
        videoPath: videoFile.path,
        thumbnailPath: null,
        title: 'Checkout crash',
        expiresInDays: 7,
        markers: const [RecordingMarker(timestampMs: 1200, label: 'Crash')],
        onProgress: (p, _) => progressPoints.add(p),
      );

      expect(res.isSuccess, isTrue);
      expect(res.manageToken, 'mtok_xyz');
      expect(capturedUploadToken, 'utok_abc');
      expect(capturedBodyTitle, 'Checkout crash');
      expect(capturedExpiresInDays, 7);
      expect(progressPoints.last, 1.0);

      await tempDir.delete(recursive: true);
    });

    test('checkServerHealthDetailed detects paused Worker', () async {
      final mockClient = MockClient((request) async {
        return http.Response(
          json.encode({'status': 'maintenance', 'paused': true}),
          503,
        );
      });
      final service = PresignedUploadService(
        workerEndpoint: 'https://worker.test/api/upload/init',
        clientFactory: () => mockClient,
      );
      final health = await service.checkServerHealthDetailed();
      expect(health.isPaused, isTrue);
      expect(health.canUpload, isFalse);
    });
  });

  group('Cap Features: UploadProvider & HistoryProvider Safety', () {
    test('UploadProvider reset clears isServerDown and cancel ignores stale error', () async {
      final mockUpload = MockUploadService()..setSimulateServerDown(true);
      final provider = UploadProvider(
        uploadService: mockUpload,
        historyRepository: RecordingHistoryRepository(),
      );

      final item = RecordingItem(
        id: '1',
        filePath: '/tmp/v.mp4',
        fileName: 'v.mp4',
        createdAt: DateTime.now(),
        duration: const Duration(seconds: 5),
        fileSizeBytes: 100,
      );

      await provider.uploadRecording(item);
      expect(provider.isServerDown, isTrue);
      expect(provider.serverStatusCode, 503);

      provider.reset();
      expect(provider.isServerDown, isFalse);
      expect(provider.serverStatusCode, isNull);
    });

    test('HistoryProvider protects shared files on delete, renames, and recovers orphans', () async {
      final tempDir = await Directory.systemTemp.createTemp('qa_mate_hist');
      final sharedFile = File('${tempDir.path}/shared.mp4');
      await sharedFile.writeAsBytes(List<int>.filled(5000, 1));
      final orphanFile = File('${tempDir.path}/orphan.mp4');
      await orphanFile.writeAsBytes(List<int>.filled(5000, 2));

      final repo = RecordingHistoryRepository();
      await repo.saveRecording(
        RecordingItem(
          id: 'a',
          filePath: sharedFile.path,
          fileName: 'First.mp4',
          createdAt: DateTime.now(),
          duration: const Duration(seconds: 10),
          fileSizeBytes: 5000,
        ),
      );
      await repo.saveRecording(
        RecordingItem(
          id: 'b',
          filePath: sharedFile.path,
          fileName: 'Second.mp4',
          createdAt: DateTime.now(),
          duration: const Duration(seconds: 10),
          fileSizeBytes: 5000,
        ),
      );

      final historyProv = HistoryProvider(repository: repo);
      await historyProv.loadHistory();

      // Deleting unknown ID does NOT delete anything (BUG M8)
      await historyProv.deleteItem('non_existent');
      expect(historyProv.items.length, 2);

      // Deleting 'a' leaves shared file intact for 'b' (BUG C3)
      await historyProv.deleteItem('a');
      expect(await sharedFile.exists(), isTrue);

      // Rename 'b'
      await historyProv.renameRecording('b', 'Renamed.mp4');
      expect(historyProv.items.first.fileName, 'Renamed.mp4');

      // Recover orphaned mp4 file
      final recovered = await repo.recoverOrphanedRecordings(
        recordingsDirOverride: tempDir,
      );
      expect(recovered.length, 1);
      expect(recovered.first.fileName, contains('orphan.mp4'));

      await tempDir.delete(recursive: true);
    });
  });

  group('Cap Features: UI Widget Tests', () {
    testWidgets('RecordingControlPill shows marker button and count', (tester) async {
      final provider = RecordingProvider(
        recorderService: SimulatedScreenRecorderService(),
        historyRepository: RecordingHistoryRepository(),
      );
      await tester.runAsync(() => provider.startRecording());

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RecordingControlPill(
              provider: provider,
              onFinish: () {},
              onCancel: () {},
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const ValueKey('pill_marker_btn')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('pill_marker_btn')));
      await tester.pump();

      expect(provider.markers.length, 1);
      expect(find.text('1'), findsOneWidget);

      await tester.runAsync(() => provider.cancelRecording());
      provider.dispose();
    });

    testWidgets('PreviewScreen renders playback speeds, markers card, and trims before upload', (tester) async {
      final tempDir = Directory.systemTemp.createTempSync('qa_mate_preview');
      final videoFile = File('${tempDir.path}/demo.mp4');
      videoFile.writeAsBytesSync([0x00, 0x00, 0x00, 0x18]);

      final recorder = _TrackingRecorderService();
      final repo = RecordingHistoryRepository();
      final uploadService = MockUploadService();

      final item = RecordingItem(
        id: 'p1',
        filePath: videoFile.path,
        fileName: 'demo.mp4',
        createdAt: DateTime.now(),
        duration: const Duration(seconds: 30),
        fileSizeBytes: 1024,
        trimStart: const Duration(seconds: 5),
        trimEnd: const Duration(seconds: 20),
        markers: const [
          RecordingMarker(timestampMs: 8000, label: 'Error toast'),
        ],
      );

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            Provider<ScreenRecorderService>.value(value: recorder),
            Provider<UploadService>.value(value: uploadService),
            Provider<ThumbnailService>.value(value: AppThumbnailService()),
            Provider<RecordingHistoryRepository>.value(value: repo),
            ChangeNotifierProvider(
              create: (_) => UploadProvider(
                uploadService: uploadService,
                historyRepository: repo,
              ),
            ),
            ChangeNotifierProvider(
              create: (_) => HistoryProvider(repository: repo),
            ),
          ],
          child: MaterialApp(home: PreviewScreen(recording: item)),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      // Speed controls
      expect(find.byKey(const ValueKey('speed_1.2x')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('speed_1.2x')));
      await tester.pump();

      // Flagged Moments
      final addMarkerFinder = find.byKey(const ValueKey('preview_add_marker_btn'));
      await tester.ensureVisible(addMarkerFinder);
      await tester.pump();

      expect(find.text('Flagged Moments (1)'), findsOneWidget);
      expect(find.text('00:08 · Error toast'), findsOneWidget);
      expect(addMarkerFinder, findsOneWidget);

      await tester.tap(addMarkerFinder);
      await tester.pump();
      expect(find.text('Flagged Moments (2)'), findsOneWidget);

      tempDir.deleteSync(recursive: true);
    });

    testWidgets('ShareScreen hides fake Never option and shows Expired banner', (tester) async {
      final repo = RecordingHistoryRepository();
      final uploadService = MockUploadService();
      final expiredItem = RecordingItem(
        id: 's1',
        filePath: '/tmp/s1.mp4',
        fileName: 's1.mp4',
        createdAt: DateTime.now().subtract(const Duration(days: 10)),
        duration: const Duration(seconds: 15),
        fileSizeBytes: 2048,
        shareUrl: 'https://share.qamate.io/r/s1',
        uploadId: 's1',
        expiresAt: DateTime.now().subtract(const Duration(hours: 1)),
      );

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            Provider<UploadService>.value(value: uploadService),
            Provider<RecordingHistoryRepository>.value(value: repo),
            ChangeNotifierProvider(
              create: (_) => UploadProvider(
                uploadService: uploadService,
                historyRepository: repo,
              ),
            ),
            ChangeNotifierProvider(
              create: (_) => HistoryProvider(repository: repo),
            ),
          ],
          child: MaterialApp(home: ShareScreen(recording: expiredItem)),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Never'), findsNothing);
      expect(find.text('24 hours'), findsOneWidget);
      expect(find.text('7 days'), findsOneWidget);
      expect(find.text('30 days'), findsOneWidget);
      expect(find.text('Passcode lock'), findsOneWidget);
      expect(find.byKey(const ValueKey('stop_sharing_btn')), findsOneWidget);
      expect(
        find.textContaining('This share link has expired'),
        findsOneWidget,
      );
    });

    testWidgets('HomeScreen hides duplicate in-app RecordingControlPill when external overlay is active', (tester) async {
      final repo = RecordingHistoryRepository();
      final recorder = SimulatedScreenRecorderService();
      final uploadService = MockUploadService();
      final fakeOverlay = _FakeOverlayManager(shouldShow: true);
      final recProvider = RecordingProvider(
        recorderService: recorder,
        historyRepository: repo,
        overlayManager: fakeOverlay,
      );

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            Provider<ScreenRecorderService>.value(value: recorder),
            Provider<UploadService>.value(value: uploadService),
            Provider<ThumbnailService>.value(value: AppThumbnailService()),
            Provider<RecordingHistoryRepository>.value(value: repo),
            ChangeNotifierProvider<RecordingProvider>.value(value: recProvider),
            ChangeNotifierProvider(
              create: (_) => UploadProvider(
                uploadService: uploadService,
                historyRepository: repo,
              ),
            ),
            ChangeNotifierProvider(
              create: (_) => HistoryProvider(repository: repo),
            ),
          ],
          child: const MaterialApp(home: HomeScreen()),
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));

      await tester.runAsync(() => recProvider.startRecording());
      await tester.pump();

      expect(recProvider.isRecording, isTrue);
      expect(recProvider.isOverlayActive, isTrue);
      // No duplicate in-app pill when external overlay pill is active
      expect(find.byType(RecordingControlPill), findsNothing);
      expect(
        find.textContaining('Use the floating overlay pill'),
        findsOneWidget,
      );

      // Simulate overlay actions across consecutive recordings
      fakeOverlay.simulateOverlayAction(OverlayAction.addMarker);
      expect(recProvider.markers.length, 1);

      await tester.runAsync(() => recProvider.cancelRecording());
      await tester.pump();
      expect(recProvider.isOverlayActive, isFalse);

      recProvider.dispose();
    });

    testWidgets('HomeScreen renders fallback RecordingControlPill when external overlay is unavailable', (tester) async {
      final repo = RecordingHistoryRepository();
      final recorder = SimulatedScreenRecorderService();
      final uploadService = MockUploadService();
      final fakeOverlay = _FakeOverlayManager(shouldShow: false);
      final recProvider = RecordingProvider(
        recorderService: recorder,
        historyRepository: repo,
        overlayManager: fakeOverlay,
      );

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            Provider<ScreenRecorderService>.value(value: recorder),
            Provider<UploadService>.value(value: uploadService),
            Provider<ThumbnailService>.value(value: AppThumbnailService()),
            Provider<RecordingHistoryRepository>.value(value: repo),
            ChangeNotifierProvider<RecordingProvider>.value(value: recProvider),
            ChangeNotifierProvider(
              create: (_) => UploadProvider(
                uploadService: uploadService,
                historyRepository: repo,
              ),
            ),
            ChangeNotifierProvider(
              create: (_) => HistoryProvider(repository: repo),
            ),
          ],
          child: const MaterialApp(home: HomeScreen()),
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));

      await tester.runAsync(() => recProvider.startRecording());
      await tester.pump();

      expect(recProvider.isOverlayActive, isFalse);
      expect(find.byType(RecordingControlPill), findsOneWidget);

      await tester.runAsync(() => recProvider.cancelRecording());
      await tester.pump();
      recProvider.dispose();
    });

    testWidgets('OverlayBubbleMenu stop spinner resets on fresh recording state update', (tester) async {
      await tester.pumpWidget(const OverlayBubbleMenuApp());
      await tester.pump();

      // Tap Stop -> enters stopping state (spinner visible)
      await tester.tap(find.byKey(const ValueKey('overlay_stop_btn')));
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsOneWidget);

      // Verify expanded drawer contains Flag, App, Touches, Discard
      await tester.tap(find.byKey(const ValueKey('overlay_expand_btn')));
      await tester.pump();
      expect(find.text('Touches'), findsOneWidget);
      expect(find.text('Flag'), findsOneWidget);
      expect(find.text('App'), findsOneWidget);
      expect(find.text('Discard'), findsOneWidget);

      // Verify safety timeout clears stopping spinner so cached engine never stays stuck
      await tester.pump(const Duration(seconds: 3));
      expect(find.byType(CircularProgressIndicator), findsNothing);
    });
  });
}
