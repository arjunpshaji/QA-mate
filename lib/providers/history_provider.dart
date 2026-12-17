import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';
import '../models/recording_item.dart';
import '../services/history_repository.dart';

class HistoryProvider extends ChangeNotifier {
  final RecordingHistoryRepository repository;

  HistoryProvider({required this.repository}) {
    loadHistory();
  }

  List<RecordingItem> _items = [];
  List<RecordingItem> get items => _items;

  bool _isLoading = false;
  bool get isLoading => _isLoading;

  int get totalLocalBytes => repository.calculateLocalStorageBytes(_items);

  String get formattedTotalLocalSize {
    final bytes = totalLocalBytes;
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  int get uploadedCount => _items.where((i) => i.isUploaded).length;

  Future<void> loadHistory({bool recoverOrphans = false}) async {
    _isLoading = true;
    notifyListeners();
    try {
      if (recoverOrphans) {
        await repository.recoverOrphanedRecordings();
      }
      _items = await repository.getRecordings();
    } catch (e) {
      debugPrint('Error loading history: $e');
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  Future<void> deleteItem(String id) async {
    final idx = _items.indexWhere((i) => i.id == id);
    if (idx == -1) return;
    final item = _items[idx];

    await repository.deleteRecording(id);
    _items.removeWhere((i) => i.id == id);
    notifyListeners();

    // Only delete the underlying media file if no other history entry references it (BUG C3).
    try {
      final isShared = await repository.isFilePathShared(
        item.filePath,
        excludeId: id,
      );
      if (!isShared) {
        final file = File(item.filePath);
        if (await file.exists()) {
          await file.delete();
        }
      }
      if (item.thumbnailPath != null &&
          !_items.any((i) => i.thumbnailPath == item.thumbnailPath)) {
        final thumb = File(item.thumbnailPath!);
        if (await thumb.exists()) {
          await thumb.delete();
        }
      }
    } catch (_) {}
  }

  Future<void> deleteItems(Set<String> ids) async {
    for (final id in ids.toList()) {
      await deleteItem(id);
    }
  }

  Future<void> deleteRecording(String id) => deleteItem(id);

  Future<void> updateRecording(RecordingItem item) async {
    await repository.saveRecording(item);
    final index = _items.indexWhere((i) => i.id == item.id);
    if (index != -1) {
      _items[index] = item;
    } else {
      _items.insert(0, item);
    }
    notifyListeners();
  }

  Future<void> renameRecording(String id, String newFileName) async {
    final trimmed = newFileName.trim();
    if (trimmed.isEmpty) return;
    final idx = _items.indexWhere((i) => i.id == id);
    if (idx == -1) return;
    final updated = _items[idx].copyWith(fileName: trimmed);
    await updateRecording(updated);
  }

  Future<void> copyLink(BuildContext context, String url) async {
    await Clipboard.setData(ClipboardData(text: url));
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Row(
            children: [
              Icon(Icons.check_circle, color: Colors.greenAccent, size: 20),
              SizedBox(width: 10),
              Text('Share link copied to clipboard!'),
            ],
          ),
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          backgroundColor: const Color(0xFF1E293B),
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }

  Future<void> shareNative(String url, {String? title}) async {
    try {
      // ignore: deprecated_member_use
      await Share.share(
        'Check out this screen recording: $url',
        subject: title ?? 'QA Mate Screen Recording',
      );
    } catch (e) {
      debugPrint('Error triggering native share: $e');
    }
  }
}
