import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/recording_item.dart';

class RecordingHistoryRepository {
  static const String _storageKey = 'qa_mate_recordings_history';

  // Serializes read-modify-write mutations on SharedPreferences to prevent lost updates.
  Future<void> _writeQueue = Future<void>.value();

  Future<T> _enqueueWrite<T>(Future<T> Function() action) {
    final completer = _writeQueue.then((_) => action());
    _writeQueue = completer.then((_) {}, onError: (_) {});
    return completer;
  }

  Future<List<RecordingItem>> getRecordings() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final String? jsonStr = prefs.getString(_storageKey);
      if (jsonStr == null || jsonStr.isEmpty) {
        return [];
      }

      final List<dynamic> list = json.decode(jsonStr) as List<dynamic>;
      return list
          .map((item) => RecordingItem.fromMap(item as Map<String, dynamic>))
          .toList()
        ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    } catch (e) {
      debugPrint('Error loading recordings history: $e');
      return [];
    }
  }

  Future<void> saveRecording(RecordingItem item) {
    return _enqueueWrite(() async {
      try {
        final recordings = await getRecordings();
        final index = recordings.indexWhere((r) => r.id == item.id);
        if (index >= 0) {
          recordings[index] = item;
        } else {
          recordings.insert(0, item);
        }
        await _persistList(recordings);
      } catch (e) {
        debugPrint('Error saving recording item: $e');
      }
    });
  }

  Future<void> deleteRecording(String id) {
    return _enqueueWrite(() async {
      try {
        final recordings = await getRecordings();
        recordings.removeWhere((r) => r.id == id);
        await _persistList(recordings);
      } catch (e) {
        debugPrint('Error deleting recording item: $e');
      }
    });
  }

  Future<void> updateShareUrl(
    String id,
    String shareUrl,
    DateTime expiresAt,
  ) {
    return _enqueueWrite(() async {
      try {
        final recordings = await getRecordings();
        final index = recordings.indexWhere((r) => r.id == id);
        if (index >= 0) {
          recordings[index] = recordings[index].copyWith(
            shareUrl: shareUrl,
            expiresAt: expiresAt,
          );
          await _persistList(recordings);
        }
      } catch (e) {
        debugPrint('Error updating share url: $e');
      }
    });
  }

  /// Checks whether another recording in history references [filePath].
  Future<bool> isFilePathShared(String filePath, {String? excludeId}) async {
    final recordings = await getRecordings();
    return recordings.any((r) => r.id != excludeId && r.filePath == filePath);
  }

  /// Scans the recordings directory for valid `.mp4` files missing from history
  /// (e.g., after an unexpected crash or OS kill) and recovers them.
  Future<List<RecordingItem>> recoverOrphanedRecordings({
    Directory? recordingsDirOverride,
  }) async {
    try {
      final Directory recordingsDir;
      if (recordingsDirOverride != null) {
        recordingsDir = recordingsDirOverride;
      } else {
        final docsDir = await getApplicationDocumentsDirectory();
        recordingsDir = Directory('${docsDir.path}/recordings');
      }
      if (!await recordingsDir.exists()) return [];

      final existing = await getRecordings();
      final knownPaths = existing.map((e) => e.filePath).toSet();
      final recovered = <RecordingItem>[];

      await for (final entity in recordingsDir.list()) {
        if (entity is! File || !entity.path.toLowerCase().endsWith('.mp4')) {
          continue;
        }
        if (knownPaths.contains(entity.path)) continue;
        final stat = await entity.stat();
        // Skip tiny/empty stubs (< 4 KB)
        if (stat.size < 4096) continue;

        final fileName = entity.path.split(Platform.pathSeparator).last;
        final item = RecordingItem(
          id: 'rec_${stat.modified.millisecondsSinceEpoch}_${fileName.hashCode.abs()}',
          filePath: entity.path,
          fileName: 'Recovered_$fileName',
          createdAt: stat.modified,
          duration: Duration.zero,
          fileSizeBytes: stat.size,
        );
        await saveRecording(item);
        recovered.add(item);
      }

      return recovered;
    } catch (e) {
      debugPrint('Error recovering orphaned recordings: $e');
      return [];
    }
  }

  /// Computes total bytes occupied by unique local recording files in [items].
  int calculateLocalStorageBytes(List<RecordingItem> items) {
    final seenPaths = <String>{};
    var total = 0;
    for (final item in items) {
      if (seenPaths.add(item.filePath)) {
        total += item.fileSizeBytes;
      }
    }
    return total;
  }

  Future<void> clearAll() {
    return _enqueueWrite(() async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_storageKey);
    });
  }

  Future<void> _persistList(List<RecordingItem> list) async {
    final prefs = await SharedPreferences.getInstance();
    final jsonStr = json.encode(list.map((r) => r.toMap()).toList());
    await prefs.setString(_storageKey, jsonStr);
  }
}
