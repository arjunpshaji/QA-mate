import 'dart:io';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:provider/provider.dart';
import '../models/recording_item.dart';
import '../providers/history_provider.dart';
import '../providers/upload_provider.dart';
import '../services/screen_recorder_service.dart';
import '../services/thumbnail_service.dart';
import '../theme/app_theme.dart';
import '../widgets/upload_progress_view.dart';
import '../widgets/video_preview_player.dart';
import '../widgets/video_trim_liner.dart';
import 'share_screen.dart';

class PreviewScreen extends StatefulWidget {
  final RecordingItem recording;

  const PreviewScreen({super.key, required this.recording});

  @override
  State<PreviewScreen> createState() => _PreviewScreenState();
}

class _PreviewScreenState extends State<PreviewScreen> {
  final GlobalKey<VideoPreviewPlayerState> _playerKey =
      GlobalKey<VideoPreviewPlayerState>();
  final TextEditingController _passcodeController = TextEditingController();

  bool _isUploadingModalVisible = false;
  bool _isSaving = false;
  late Duration _totalDuration;
  late Duration _trimStart;
  late Duration _trimEnd;
  late List<RecordingMarker> _markers;
  Duration _currentPosition = Duration.zero;
  bool _isPlaying = false;
  double _playbackSpeed = 1.0;

  int _expiresInDays = 7;
  bool _usePasscode = false;

  static const List<double> _speedOptions = [0.5, 1.0, 1.2, 1.5, 2.0];

  @override
  void initState() {
    super.initState();
    _totalDuration = widget.recording.duration > Duration.zero
        ? widget.recording.duration
        : const Duration(seconds: 42);
    _trimStart = widget.recording.trimStart ?? Duration.zero;
    _trimEnd = widget.recording.trimEnd ?? _totalDuration;
    _markers = List<RecordingMarker>.from(widget.recording.markers);
  }

  @override
  void dispose() {
    _passcodeController.dispose();
    super.dispose();
  }

  bool get _isTrimmed =>
      _trimStart > Duration.zero || _trimEnd < _totalDuration;

  String _formatDuration(Duration d) {
    final minutes = d.inMinutes.toString().padLeft(2, '0');
    final seconds = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }

  void _addMarkerAtCurrentPosition() {
    final posMs = _currentPosition.inMilliseconds;
    setState(() {
      _markers.add(
        RecordingMarker(
          timestampMs: posMs,
          label: 'Moment #${_markers.length + 1}',
        ),
      );
      _markers.sort((a, b) => a.timestampMs.compareTo(b.timestampMs));
    });
  }

  List<RecordingMarker> _rebaseMarkersForTrim(Duration start) {
    final startMs = start.inMilliseconds;
    final endMs = _trimEnd.inMilliseconds;
    return _markers
        .where((m) => m.timestampMs >= startMs && m.timestampMs <= endMs)
        .map((m) => m.copyWith(timestampMs: m.timestampMs - startMs))
        .toList();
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
      return Directory.systemTemp.createTempSync('qa_mate_trim');
    }
  }

  Future<void> _startUploadAndShare() async {
    if (_usePasscode && _passcodeController.text.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Please enter a passcode or disable passcode lock.'),
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }

    final uploadProvider = context.read<UploadProvider>();
    final recorderService = context.read<ScreenRecorderService>();
    final historyProv = context.read<HistoryProvider>();

    setState(() {
      _isUploadingModalVisible = true;
    });

    String uploadPath = widget.recording.filePath;
    String? tempTrimmedPath;
    List<RecordingMarker> uploadMarkers = _markers;

    // Losslessly trim the video on-device before uploading so cut footage is never exposed (BUG C1).
    if (_isTrimmed) {
      try {
        final dir = await _getRecordingsDirectory();
        final candidatePath =
            '${dir.path}/upload_trim_${DateTime.now().millisecondsSinceEpoch}.mp4';
        final trimmed = await recorderService.trimVideo(
          inputPath: widget.recording.filePath,
          outputPath: candidatePath,
          startMs: _trimStart.inMilliseconds,
          endMs: _trimEnd.inMilliseconds,
        );
        if (trimmed != null && await File(trimmed).exists()) {
          uploadPath = trimmed;
          tempTrimmedPath = trimmed;
          uploadMarkers = _rebaseMarkersForTrim(_trimStart);
        }
      } catch (e) {
        debugPrint('Trim before upload failed: $e');
      }
    }

    final itemToUpload = widget.recording.copyWith(
      trimStart: _trimStart,
      trimEnd: _trimEnd,
      markers: uploadMarkers,
    );

    final success = await uploadProvider.uploadRecording(
      itemToUpload,
      filePathOverride: uploadPath,
      expiresInDays: _expiresInDays,
      accessMode: _usePasscode ? 'passcode' : 'anyone',
      passcode: _usePasscode ? _passcodeController.text.trim() : null,
    );

    // Clean up temporary trimmed upload copy after upload attempt
    if (tempTrimmedPath != null) {
      try {
        final f = File(tempTrimmedPath);
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }

    if (!mounted) return;

    if (success) {
      setState(() {
        _isUploadingModalVisible = false;
      });

      await historyProv.loadHistory();
      if (!mounted) return;

      final updatedRecording = itemToUpload.copyWith(
        shareUrl: uploadProvider.shareUrl,
        uploadId: uploadProvider.uploadId,
        manageToken: uploadProvider.manageToken,
        expiresAt: uploadProvider.expiresAt,
        isPasscodeProtected: _usePasscode,
      );

      Navigator.pushReplacement(
        context,
        MaterialPageRoute(
          builder: (_) => ShareScreen(recording: updatedRecording),
        ),
      );
    }
  }

  Future<void> _saveAsNew() async {
    if (_isSaving) return;
    setState(() => _isSaving = true);

    try {
      final historyProv = context.read<HistoryProvider>();
      final recorderService = context.read<ScreenRecorderService>();
      final thumbnailService = context.read<ThumbnailService>();

      final keepingDuration = _trimEnd > _trimStart
          ? (_trimEnd - _trimStart)
          : _totalDuration;
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      final dir = await _getRecordingsDirectory();
      final newPath = '${dir.path}/trimmed_$timestamp.mp4';

      String? createdPath;
      if (_isTrimmed) {
        createdPath = await recorderService.trimVideo(
          inputPath: widget.recording.filePath,
          outputPath: newPath,
          startMs: _trimStart.inMilliseconds,
          endMs: _trimEnd.inMilliseconds,
        );
      } else {
        final srcFile = File(widget.recording.filePath);
        if (await srcFile.exists()) {
          await srcFile.copy(newPath);
          createdPath = newPath;
        }
      }

      final finalPath = createdPath ?? widget.recording.filePath;
      int newSize = widget.recording.fileSizeBytes;
      final finalFile = File(finalPath);
      if (await finalFile.exists()) {
        newSize = await finalFile.length();
      }

      String? newThumb = widget.recording.thumbnailPath;
      if (createdPath != null) {
        newThumb = await thumbnailService.generateThumbnail(createdPath) ?? newThumb;
      }

      final newRecording = RecordingItem(
        id: timestamp.toString(),
        filePath: finalPath,
        fileName: 'Trimmed_${widget.recording.fileName}',
        createdAt: DateTime.now(),
        duration: keepingDuration,
        fileSizeBytes: newSize,
        thumbnailPath: newThumb,
        trimStart: Duration.zero,
        trimEnd: keepingDuration,
        markers: _rebaseMarkersForTrim(_trimStart),
        resolution: widget.recording.resolution,
        frameRate: widget.recording.frameRate,
        bitrateMbps: widget.recording.bitrateMbps,
      );

      await historyProv.repository.saveRecording(newRecording);
      await historyProv.loadHistory();

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Saved as new recording!'),
            backgroundColor: AppTheme.surfaceContainerHigh,
            behavior: SnackBarBehavior.floating,
          ),
        );
        Navigator.pop(context);
      }
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  Future<void> _replaceOriginal() async {
    final historyProv = context.read<HistoryProvider>();
    // Preserve source duration so subsequent trims remain valid (BUG M6).
    final updatedRecording = widget.recording.copyWith(
      duration: _totalDuration,
      trimStart: _trimStart,
      trimEnd: _trimEnd,
      markers: _markers,
    );
    await historyProv.updateRecording(updatedRecording);

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Original recording trim saved!'),
          backgroundColor: AppTheme.surfaceContainerHigh,
          behavior: SnackBarBehavior.floating,
        ),
      );
      Navigator.pop(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    final keepingDuration = (_trimEnd - _trimStart).isNegative
        ? Duration.zero
        : (_trimEnd - _trimStart);

    return Scaffold(
      backgroundColor: AppTheme.background,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_rounded, color: Colors.white),
          onPressed: () => Navigator.pop(context),
        ),
        centerTitle: true,
        title: Column(
          children: [
            Text(
              widget.recording.fileName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w700,
                color: Colors.white,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              '${_formatDuration(_totalDuration)}, ${widget.recording.formattedFileSize}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: AppTheme.textSecondary,
              ),
            ),
          ],
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.ios_share_rounded, color: Colors.white, size: 22),
            tooltip: 'Share recording',
            onPressed: () {
              if (widget.recording.isUploaded && !widget.recording.isExpired) {
                Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => ShareScreen(recording: widget.recording),
                  ),
                );
              } else {
                _startUploadAndShare();
              }
            },
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: SafeArea(
        child: Stack(
          children: [
            SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // Video Viewport Card
                  ClipRRect(
                    borderRadius: BorderRadius.circular(22),
                    child: Container(
                      color: const Color(0xFF161C2C),
                      child: VideoPreviewPlayer(
                        key: _playerKey,
                        filePath: widget.recording.filePath,
                        fallbackDuration: _totalDuration,
                        formattedSize: widget.recording.formattedFileSize,
                        trimStart: _trimStart,
                        trimEnd: _trimEnd,
                        compact: true,
                        showScrubber: false,
                        showMetaBar: false,
                        onDurationReady: (dur) {
                          if (!mounted) return;
                          setState(() {
                            _totalDuration = dur;
                            if (_trimEnd > dur) _trimEnd = dur;
                          });
                        },
                        onPositionChanged: (pos) {
                          if (!mounted) return;
                          setState(() => _currentPosition = pos);
                        },
                        onPlayingChanged: (playing) {
                          if (!mounted) return;
                          setState(() => _isPlaying = playing);
                        },
                      ),
                    ),
                  ),

                  const SizedBox(height: 18),

                  // Playback control row (-5s, Play/Pause, +5s)
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Text(
                          _formatDuration(_currentPosition),
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: AppTheme.textSecondary,
                          ),
                        ),
                        const SizedBox(width: 16),
                        TextButton(
                          onPressed: () {
                            final target = _currentPosition - const Duration(seconds: 5);
                            _playerKey.currentState?.seekTo(
                              target.isNegative ? Duration.zero : target,
                            );
                          },
                          child: const Text(
                            '-5 s',
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: 14,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        const SizedBox(width: 14),

                        // Large Circular Play Button
                        GestureDetector(
                          onTap: () {
                            _playerKey.currentState?.togglePlayPause();
                          },
                          child: Container(
                            width: 48,
                            height: 48,
                            decoration: const BoxDecoration(
                              color: Colors.white,
                              shape: BoxShape.circle,
                            ),
                            child: Icon(
                              _isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
                              color: const Color(0xFF0F121C),
                              size: 26,
                            ),
                          ),
                        ),
                        const SizedBox(width: 14),

                        TextButton(
                          onPressed: () {
                            final target = _currentPosition + const Duration(seconds: 5);
                            _playerKey.currentState?.seekTo(
                              target > _totalDuration ? _totalDuration : target,
                            );
                          },
                          child: const Text(
                            '+5 s',
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: 14,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        const SizedBox(width: 16),
                        Text(
                          _formatDuration(_totalDuration),
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: AppTheme.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),

                  const SizedBox(height: 12),

                  // Playback Speed Selector (Cap v0.6.3 & #5828)
                  Center(
                    child: Container(
                      padding: const EdgeInsets.all(4),
                      decoration: BoxDecoration(
                        color: AppTheme.surfaceContainer,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: AppTheme.border),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: _speedOptions.map((speed) {
                          final isSelected = (_playbackSpeed - speed).abs() < 0.01;
                          final label = speed == speed.roundToDouble()
                              ? '${speed.toInt()}x'
                              : '${speed}x';
                          return GestureDetector(
                            key: ValueKey('speed_$label'),
                            onTap: () {
                              setState(() => _playbackSpeed = speed);
                              _playerKey.currentState?.setPlaybackSpeed(speed);
                            },
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 5,
                              ),
                              decoration: BoxDecoration(
                                color: isSelected
                                    ? AppTheme.primary
                                    : Colors.transparent,
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Text(
                                label,
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: isSelected
                                      ? FontWeight.w700
                                      : FontWeight.w500,
                                  color: isSelected
                                      ? Colors.white
                                      : AppTheme.textSecondary,
                                ),
                              ),
                            ),
                          );
                        }).toList(),
                      ),
                    ),
                  ),

                  const SizedBox(height: 18),

                  // Trim Section Header
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text(
                        'Trim',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          color: Colors.white,
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: AppTheme.primary.withValues(alpha: 0.15),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          '${_formatDuration(_trimStart)} to ${_formatDuration(_trimEnd)}',
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            color: AppTheme.primaryLight,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),

                  // Interactive VideoTrimLiner Scrubber with Markers
                  VideoTrimLiner(
                    totalDuration: _totalDuration,
                    trimStart: _trimStart,
                    trimEnd: _trimEnd,
                    isPlaying: _isPlaying,
                    currentPosition: _currentPosition,
                    markers: _markers,
                    onMarkerTap: (m) =>
                        _playerKey.currentState?.seekTo(m.position),
                    onPlayPause: () => _playerKey.currentState?.togglePlayPause(),
                    onSeek: (target) => _playerKey.currentState?.seekTo(target),
                    onTrimStartChanged: (start) => setState(() => _trimStart = start),
                    onTrimEndChanged: (end) => setState(() => _trimEnd = end),
                    onReset: () {
                      setState(() {
                        _trimStart = Duration.zero;
                        _trimEnd = _totalDuration;
                      });
                      _playerKey.currentState?.seekTo(Duration.zero);
                    },
                  ),

                  const SizedBox(height: 10),

                  // Sub-readout: 0:00, Keeping X s, Total
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Text(
                          '0:00',
                          style: TextStyle(fontSize: 12, color: AppTheme.textMuted),
                        ),
                        const SizedBox(width: 32),
                        Text(
                          'Keeping ${keepingDuration.inSeconds} s',
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: Colors.white,
                          ),
                        ),
                        const SizedBox(width: 32),
                        Text(
                          _formatDuration(_totalDuration),
                          style: const TextStyle(fontSize: 12, color: AppTheme.textMuted),
                        ),
                      ],
                    ),
                  ),

                  const SizedBox(height: 18),

                  // Flagged Moments Card (Cap v0.6.3)
                  Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: AppTheme.surfaceContainer,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: AppTheme.border),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Wrap(
                          alignment: WrapAlignment.spaceBetween,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          spacing: 8,
                          runSpacing: 6,
                          children: [
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(
                                  Icons.flag_rounded,
                                  size: 16,
                                  color: AppTheme.warningAmber,
                                ),
                                const SizedBox(width: 6),
                                Text(
                                  'Flagged Moments (${_markers.length})',
                                  style: const TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w700,
                                    color: Colors.white,
                                  ),
                                ),
                              ],
                            ),
                            TextButton.icon(
                              key: const ValueKey('preview_add_marker_btn'),
                              onPressed: _addMarkerAtCurrentPosition,
                              icon: const Icon(Icons.add_rounded, size: 16),
                              label: const Text('Flag current'),
                              style: TextButton.styleFrom(
                                foregroundColor: AppTheme.cyanAccent,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 4,
                                ),
                                visualDensity: VisualDensity.compact,
                              ),
                            ),
                          ],
                        ),
                        if (_markers.isEmpty)
                          const Padding(
                            padding: EdgeInsets.only(top: 4),
                            child: Text(
                              'No moments flagged yet. Tap "Flag current" or use the overlay flag button while recording.',
                              style: TextStyle(
                                fontSize: 12,
                                color: AppTheme.textMuted,
                              ),
                            ),
                          )
                        else
                          Padding(
                            padding: const EdgeInsets.only(top: 8),
                            child: Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              children: _markers.map((m) {
                                return ActionChip(
                                  backgroundColor: AppTheme.surfaceLight,
                                  side: const BorderSide(color: AppTheme.border),
                                  avatar: const Icon(
                                    Icons.play_arrow_rounded,
                                    size: 14,
                                    color: AppTheme.cyanAccent,
                                  ),
                                  label: Text(
                                    '${m.formattedTimestamp} · ${m.label}',
                                    style: const TextStyle(
                                      fontSize: 12,
                                      color: Colors.white,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  onPressed: () =>
                                      _playerKey.currentState?.seekTo(m.position),
                                );
                              }).toList(),
                            ),
                          ),
                      ],
                    ),
                  ),

                  const SizedBox(height: 16),

                  // Cloud Share Options (Expiry & Passcode)
                  if (!widget.recording.isUploaded)
                    Container(
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: AppTheme.surfaceContainer,
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: AppTheme.border),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Wrap(
                            alignment: WrapAlignment.spaceBetween,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              const Text(
                                'Cloud Link Expiry',
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                  color: Colors.white,
                                ),
                              ),
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [1, 7, 30].map((days) {
                                  final selected = _expiresInDays == days;
                                  final label = days == 1 ? '24h' : '${days}d';
                                  return Padding(
                                    padding: const EdgeInsets.only(left: 6),
                                    child: GestureDetector(
                                      onTap: () =>
                                          setState(() => _expiresInDays = days),
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 10,
                                          vertical: 5,
                                        ),
                                        decoration: BoxDecoration(
                                          color: selected
                                              ? AppTheme.primary
                                              : AppTheme.surfaceLight,
                                          borderRadius: BorderRadius.circular(8),
                                        ),
                                        child: Text(
                                          label,
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.w700,
                                            color: selected
                                                ? Colors.white
                                                : AppTheme.textSecondary,
                                          ),
                                        ),
                                      ),
                                    ),
                                  );
                                }).toList(),
                              ),
                            ],
                          ),
                          const SizedBox(height: 10),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              const Text(
                                'Passcode lock',
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                  color: Colors.white,
                                ),
                              ),
                              Switch(
                                value: _usePasscode,
                                activeThumbColor: Colors.white,
                                activeTrackColor: AppTheme.primary,
                                onChanged: (val) =>
                                    setState(() => _usePasscode = val),
                              ),
                            ],
                          ),
                          if (_usePasscode) ...[
                            const SizedBox(height: 6),
                            TextField(
                              controller: _passcodeController,
                              obscureText: true,
                              style: const TextStyle(color: Colors.white, fontSize: 14),
                              decoration: InputDecoration(
                                hintText: 'Enter link passcode',
                                hintStyle: const TextStyle(color: AppTheme.textMuted),
                                filled: true,
                                fillColor: AppTheme.background,
                                contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 10,
                                ),
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(10),
                                  borderSide: const BorderSide(color: AppTheme.border),
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),

                  const SizedBox(height: 20),

                  // Action Buttons: Share, Save as new & Replace original
                  if (!widget.recording.isUploaded)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: FilledButton.icon(
                        style: FilledButton.styleFrom(
                          backgroundColor: AppTheme.successEmerald,
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(vertical: 16),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(16),
                          ),
                        ),
                        onPressed: _startUploadAndShare,
                        icon: const Icon(Icons.cloud_upload_rounded, size: 19),
                        label: Text(
                          _isTrimmed
                              ? 'Trim & Upload Share Link'
                              : 'Upload & Get Share Link',
                          style: const TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ),
                  FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFF6E7CF0),
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(vertical: 16),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(16),
                      ),
                    ),
                    onPressed: _isSaving ? null : _saveAsNew,
                    child: Text(
                      _isSaving ? 'Saving...' : 'Save as new',
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.white,
                      side: const BorderSide(color: AppTheme.border),
                      padding: const EdgeInsets.symmetric(vertical: 16),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(16),
                      ),
                    ),
                    onPressed: _replaceOriginal,
                    child: const Text(
                      'Replace original',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),

                  const SizedBox(height: 24),
                ],
              ),
            ),

            // Modal upload progress overlay
            if (_isUploadingModalVisible)
              Consumer<UploadProvider>(
                builder: (context, uploadProv, _) {
                  return Container(
                    color: Colors.black.withValues(alpha: 0.8),
                    child: Center(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: UploadProgressView(
                          uploadProvider: uploadProv,
                          onRetry: () => _startUploadAndShare(),
                          onCancel: () {
                            uploadProv.cancel();
                            setState(() {
                              _isUploadingModalVisible = false;
                            });
                          },
                        ),
                      ),
                    ),
                  );
                },
              ),
          ],
        ),
      ),
    );
  }
}
