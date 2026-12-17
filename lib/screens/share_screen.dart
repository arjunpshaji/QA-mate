import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';
import '../models/recording_item.dart';
import '../providers/history_provider.dart';
import '../providers/upload_provider.dart';
import '../theme/app_theme.dart';

class ShareScreen extends StatefulWidget {
  final RecordingItem recording;

  const ShareScreen({super.key, required this.recording});

  @override
  State<ShareScreen> createState() => _ShareScreenState();
}

class _ShareScreenState extends State<ShareScreen> {
  late RecordingItem _recording;
  late String _whoCanWatch;
  late String _linkExpires;
  bool _isCopied = false;
  bool _isUpdating = false;

  @override
  void initState() {
    super.initState();
    _recording = widget.recording;
    _whoCanWatch = _recording.isPasscodeProtected
        ? 'Passcode lock'
        : 'Anyone with the link';
    _linkExpires = _inferExpiryLabel(_recording.expiresAt);
  }

  String _inferExpiryLabel(DateTime? expiresAt) {
    if (expiresAt == null) return '30 days';
    final hoursLeft = expiresAt.difference(DateTime.now()).inHours;
    if (hoursLeft <= 26) return '24 hours';
    if (hoursLeft <= 24 * 8) return '7 days';
    return '30 days';
  }

  int _daysFromLabel(String label) {
    switch (label) {
      case '24 hours':
        return 1;
      case '7 days':
        return 7;
      default:
        return 30;
    }
  }

  Future<void> _updateAccessMode(String label) async {
    if (_isUpdating) return;
    if (label == 'Passcode lock') {
      final passcode = await _promptPasscodeDialog();
      if (passcode == null || passcode.trim().isEmpty) return;
      await _applyServerSharePatch(accessMode: 'passcode', passcode: passcode.trim());
      if (mounted) setState(() => _whoCanWatch = label);
    } else {
      await _applyServerSharePatch(accessMode: 'anyone');
      if (mounted) setState(() => _whoCanWatch = label);
    }
  }

  Future<void> _updateExpiry(String label) async {
    if (_isUpdating) return;
    final days = _daysFromLabel(label);
    await _applyServerSharePatch(expiresInDays: days);
    if (mounted) setState(() => _linkExpires = label);
  }

  Future<void> _applyServerSharePatch({
    int? expiresInDays,
    String? accessMode,
    String? passcode,
  }) async {
    setState(() => _isUpdating = true);
    try {
      final uploadProv = context.read<UploadProvider>();
      final historyProv = context.read<HistoryProvider>();
      final updated = await uploadProv.updateShareSettings(
        _recording,
        expiresInDays: expiresInDays,
        accessMode: accessMode,
        passcode: passcode,
      );
      if (updated != null && mounted) {
        setState(() => _recording = updated);
        await historyProv.loadHistory();
      }
    } catch (e) {
      debugPrint('Error updating share settings: $e');
    } finally {
      if (mounted) setState(() => _isUpdating = false);
    }
  }

  Future<String?> _promptPasscodeDialog() {
    final controller = TextEditingController();
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppTheme.surfaceContainer,
        title: const Text(
          'Set Link Passcode',
          style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
        ),
        content: TextField(
          controller: controller,
          obscureText: true,
          autofocus: true,
          style: const TextStyle(color: Colors.white),
          decoration: const InputDecoration(
            hintText: 'Enter passcode',
            hintStyle: TextStyle(color: AppTheme.textMuted),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, controller.text),
            child: const Text('Save'),
          ),
        ],
      ),
    );
  }

  Future<void> _confirmStopSharing() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppTheme.surfaceContainer,
        title: const Text(
          'Stop sharing?',
          style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
        ),
        content: const Text(
          'This removes the cloud video and invalidates the share link immediately. Your local copy on this device stays safe.',
          style: TextStyle(color: AppTheme.textSecondary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Keep link'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppTheme.recordRed),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Stop sharing'),
          ),
        ],
      ),
    );

    if (confirmed != true || !mounted) return;

    setState(() => _isUpdating = true);
    final uploadProv = context.read<UploadProvider>();
    final historyProv = context.read<HistoryProvider>();
    final ok = await uploadProv.revokeShare(_recording);
    await historyProv.loadHistory();
    if (!mounted) return;
    setState(() => _isUpdating = false);

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          ok
              ? 'Share link revoked and cloud media deleted.'
              : 'Could not reach server, local share metadata cleared.',
        ),
        behavior: SnackBarBehavior.floating,
      ),
    );
    Navigator.pop(context);
  }

  Future<void> _triggerSystemShare(String shareUrl) async {
    try {
      // ignore: deprecated_member_use
      await Share.share(
        'Watch this QA Mate screen recording: $shareUrl',
        subject: _recording.fileName,
      );
    } catch (e) {
      debugPrint('Native share error: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final shareUrl = _recording.shareUrl ??
        'https://share.qamate.io/r/${_recording.uploadId ?? _recording.id}';

    return Scaffold(
      backgroundColor: AppTheme.background,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.close_rounded, color: Colors.white),
          onPressed: () => Navigator.pop(context),
        ),
        title: const Text(
          'Share recording',
          style: TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.w700,
            color: Colors.white,
          ),
        ),
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Expired Banner (BUG L7)
              if (_recording.isExpired)
                Container(
                  margin: const EdgeInsets.only(bottom: 16),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: AppTheme.warningAmber.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: AppTheme.warningAmber.withValues(alpha: 0.4),
                    ),
                  ),
                  child: const Row(
                    children: [
                      Icon(Icons.timer_off_rounded, color: AppTheme.warningAmber),
                      SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          'This share link has expired. Re-upload from preview to generate a fresh link.',
                          style: TextStyle(
                            fontSize: 12.5,
                            color: AppTheme.warningAmber,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),

              // Summary card
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: AppTheme.surfaceContainer,
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(color: AppTheme.border),
                ),
                child: Row(
                  children: [
                    Container(
                      width: 48,
                      height: 48,
                      decoration: BoxDecoration(
                        color: AppTheme.primary.withValues(alpha: 0.18),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: const Icon(
                        Icons.videocam_rounded,
                        color: AppTheme.primaryLight,
                        size: 26,
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _recording.fileName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                              color: Colors.white,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            '${_recording.effectiveDuration.inSeconds} s · ${_recording.formattedFileSize}',
                            style: const TextStyle(
                              fontSize: 12,
                              color: AppTheme.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 5,
                      ),
                      decoration: BoxDecoration(
                        color: (_recording.isExpired
                                ? AppTheme.warningAmber
                                : AppTheme.successEmerald)
                            .withValues(alpha: 0.15),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            _recording.isExpired
                                ? Icons.timer_off_rounded
                                : Icons.cloud_done_rounded,
                            size: 13,
                            color: _recording.isExpired
                                ? AppTheme.warningAmber
                                : AppTheme.successEmerald,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            _recording.isExpired ? 'Expired' : 'Uploaded',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: _recording.isExpired
                                  ? AppTheme.warningAmber
                                  : AppTheme.successEmerald,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),

              const SizedBox(height: 24),

              // Section: Link to your video
              const Text(
                'Link to your video',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  color: AppTheme.textSecondary,
                ),
              ),
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                decoration: BoxDecoration(
                  color: AppTheme.surfaceContainer,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: AppTheme.border),
                ),
                child: Row(
                  children: [
                    const Icon(
                      Icons.link_rounded,
                      color: AppTheme.textMuted,
                      size: 20,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        shareUrl,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: Colors.white,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: _isCopied
                            ? AppTheme.successEmerald
                            : const Color(0xFF6E7CF0),
                        foregroundColor: Colors.white,
                        elevation: 0,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 9,
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                      onPressed: () {
                        Clipboard.setData(ClipboardData(text: shareUrl));
                        setState(() => _isCopied = true);
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: const Text('Link copied to clipboard!'),
                            duration: const Duration(seconds: 2),
                            backgroundColor: AppTheme.surfaceContainerHigh,
                            behavior: SnackBarBehavior.floating,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                        );
                        Future.delayed(const Duration(seconds: 3), () {
                          if (mounted) setState(() => _isCopied = false);
                        });
                      },
                      child: Text(
                        _isCopied ? 'Copied' : 'Copy link',
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ],
                ),
              ),

              const SizedBox(height: 24),

              // Section: Link settings (real Server-backed TTL & Passcode)
              const Text(
                'Link settings',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  color: AppTheme.textSecondary,
                ),
              ),
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: AppTheme.surfaceContainer,
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(color: AppTheme.border),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Who can watch',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: Colors.white,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Container(
                      padding: const EdgeInsets.all(4),
                      decoration: BoxDecoration(
                        color: AppTheme.background,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: _buildSegmentButton(
                              'Anyone with the link',
                              _whoCanWatch == 'Anyone with the link',
                              () => _updateAccessMode('Anyone with the link'),
                            ),
                          ),
                          Expanded(
                            child: _buildSegmentButton(
                              'Passcode lock',
                              _whoCanWatch == 'Passcode lock',
                              () => _updateAccessMode('Passcode lock'),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text(
                          'Link expires (max 30d)',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: Colors.white,
                          ),
                        ),
                        Text(
                          _recording.formattedExpiryCountdown,
                          style: const TextStyle(
                            fontSize: 11.5,
                            color: AppTheme.textMuted,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Container(
                      padding: const EdgeInsets.all(4),
                      decoration: BoxDecoration(
                        color: AppTheme.background,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Row(
                        children: ['24 hours', '7 days', '30 days'].map((exp) {
                          return Expanded(
                            child: _buildSegmentButton(
                              exp,
                              _linkExpires == exp,
                              () => _updateExpiry(exp),
                            ),
                          );
                        }).toList(),
                      ),
                    ),
                  ],
                ),
              ),

              const SizedBox(height: 24),

              // Section: Send it
              const Text(
                'Send it',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  color: AppTheme.textSecondary,
                ),
              ),
              const SizedBox(height: 12),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceAround,
                children: [
                  _buildShareShortcut(
                    icon: Icons.chat_bubble_outline_rounded,
                    label: 'Messages',
                    onTap: () => _triggerSystemShare(shareUrl),
                  ),
                  _buildShareShortcut(
                    icon: Icons.mail_outline_rounded,
                    label: 'Email',
                    onTap: () => _triggerSystemShare(shareUrl),
                  ),
                  _buildShareShortcut(
                    icon: Icons.copy_rounded,
                    label: 'Copy URL',
                    onTap: () {
                      Clipboard.setData(ClipboardData(text: shareUrl));
                      setState(() => _isCopied = true);
                    },
                  ),
                  _buildShareShortcut(
                    icon: Icons.more_horiz_rounded,
                    label: 'More',
                    onTap: () => _triggerSystemShare(shareUrl),
                  ),
                ],
              ),

              const SizedBox(height: 28),

              // Danger: Stop sharing (real R2 + KV deletion)
              Center(
                child: TextButton(
                  key: const ValueKey('stop_sharing_btn'),
                  onPressed: _isUpdating ? null : _confirmStopSharing,
                  child: Text(
                    _isUpdating ? 'Updating...' : 'Stop sharing',
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      color: AppTheme.recordRed,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 12),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSegmentButton(
    String text,
    bool isSelected,
    VoidCallback onTap,
  ) {
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.symmetric(vertical: 8),
        decoration: BoxDecoration(
          color: isSelected ? AppTheme.surfaceContainerHigh : Colors.transparent,
          borderRadius: BorderRadius.circular(9),
        ),
        alignment: Alignment.center,
        child: Text(
          text,
          style: TextStyle(
            fontSize: 12,
            fontWeight: isSelected ? FontWeight.w700 : FontWeight.w500,
            color: isSelected ? Colors.white : AppTheme.textSecondary,
          ),
        ),
      ),
    );
  }

  Widget _buildShareShortcut({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Column(
        children: [
          Container(
            width: 52,
            height: 52,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: AppTheme.surfaceContainer,
              border: Border.all(color: AppTheme.border),
            ),
            child: Icon(icon, color: Colors.white, size: 20),
          ),
          const SizedBox(height: 6),
          Text(
            label,
            style: const TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w500,
              color: AppTheme.textSecondary,
            ),
          ),
        ],
      ),
    );
  }
}
