import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:gal/gal.dart';
import 'package:provider/provider.dart';

import '../l10n/generated/app_localizations.dart';
import '../state/app_state.dart';
import '../storage/local_database.dart';
import '../theme/app_colors.dart';

/// Feature B: renders one attachment message's content inside a chat
/// bubble — image thumbnail, voice waveform+player, or a named file with
/// a download icon. Downloads+decrypts on first display (via
/// AppState.ensureMediaDownloaded) rather than eagerly for every message
/// in history, same "don't fetch until needed" decision as the plan.
class MediaBubbleContent extends StatefulWidget {
  const MediaBubbleContent({super.key, required this.message});

  final ChatMessage message;

  @override
  State<MediaBubbleContent> createState() => _MediaBubbleContentState();
}

class _MediaBubbleContentState extends State<MediaBubbleContent> {
  String? _localPath;
  String? _error;
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    _localPath = widget.message.mediaLocalPath;
    if (_localPath == null && widget.message.mediaType == 'image') {
      // Images auto-load (small, ≤2MB) so the chat reads naturally like a
      // normal photo thread. Voice/file stay tap-to-fetch — see build().
      unawaited(_download());
    }
  }

  Future<void> _download() async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final path = await context.read<AppState>().ensureMediaDownloaded(widget.message);
      if (!mounted) return;
      setState(() => _localPath = path);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    final m = widget.message;

    if (m.mediaType == 'voice' && m.mediaExpired) {
      return Text(loc.chatMediaExpiredNotice,
          style: TextStyle(fontStyle: FontStyle.italic, color: context.colors.textMuted));
    }

    if (_error != null) {
      return _ErrorRetry(error: _error!, onRetry: _download);
    }

    return switch (m.mediaType) {
      'image' => _ImageContent(path: _localPath, loading: _loading, onRetry: _download),
      'voice' => _VoiceContent(
          path: _localPath,
          loading: _loading,
          durationMs: m.mediaDurationMs ?? 0,
          seed: m.mediaId ?? '',
          onDownload: _download,
        ),
      _ => _FileContent(
          fileName: m.mediaFileName ?? 'file',
          localPath: _localPath,
          loading: _loading,
          onTap: _download,
        ),
    };
  }
}

class _ErrorRetry extends StatelessWidget {
  const _ErrorRetry({required this.error, required this.onRetry});
  final String error;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(child: Text(loc.chatMediaDownloadFailed(error))),
        IconButton(
          tooltip: loc.chatMediaRetryTooltip,
          icon: const Icon(Icons.refresh, size: 18),
          onPressed: onRetry,
        ),
      ],
    );
  }
}

class _ImageContent extends StatelessWidget {
  const _ImageContent({required this.path, required this.loading, required this.onRetry});
  final String? path;
  final bool loading;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    if (path == null) {
      return SizedBox(
        width: 160,
        height: 160,
        child: Center(
          child: loading
              ? const CircularProgressIndicator()
              : IconButton(icon: const Icon(Icons.refresh), onPressed: onRetry),
        ),
      );
    }
    return GestureDetector(
      onTap: () => Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => _FullScreenImage(path: path!),
      )),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Image.file(File(path!), width: 220, fit: BoxFit.cover),
      ),
    );
  }
}

class _FullScreenImage extends StatelessWidget {
  const _FullScreenImage({required this.path});
  final String path;

  /// v1.1: saves this already-decrypted local file to the device gallery
  /// (a plain "Amaan" album, alongside the system camera roll) — works
  /// identically for sent and received images since both end up as a
  /// decrypted file at [path] either way (see MediaService). Never
  /// re-uploads or re-encrypts anything; this is purely "copy the bytes
  /// already on disk into Photos."
  Future<void> _save(BuildContext context) async {
    final loc = AppLocalizations.of(context)!;
    try {
      await Gal.putImage(path, album: 'Amaan');
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(loc.chatSavedToGallery)));
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(loc.chatSaveToGalleryFailed(e.toString()))));
      }
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          backgroundColor: Colors.black,
          iconTheme: const IconThemeData(color: Colors.white),
          actions: [
            IconButton(
              tooltip: AppLocalizations.of(context)!.chatSaveToGalleryAction,
              icon: const Icon(Icons.download_outlined),
              onPressed: () => _save(context),
            ),
          ],
        ),
        body: Center(child: InteractiveViewer(child: Image.file(File(path)))),
      );
}

class _VoiceContent extends StatefulWidget {
  const _VoiceContent({
    required this.path,
    required this.loading,
    required this.durationMs,
    required this.seed,
    required this.onDownload,
  });

  final String? path;
  final bool loading;
  final int durationMs;
  final String seed;
  final VoidCallback onDownload;

  @override
  State<_VoiceContent> createState() => _VoiceContentState();
}

class _VoiceContentState extends State<_VoiceContent> {
  final _player = AudioPlayer();
  bool _playing = false;
  Duration _position = Duration.zero;

  @override
  void initState() {
    super.initState();
    _player.onPlayerStateChanged.listen((state) {
      if (mounted) setState(() => _playing = state == PlayerState.playing);
    });
    _player.onPositionChanged.listen((pos) {
      if (mounted) setState(() => _position = pos);
    });
    _player.onPlayerComplete.listen((_) {
      if (mounted) setState(() => _position = Duration.zero);
    });
  }

  @override
  void dispose() {
    _player.dispose();
    super.dispose();
  }

  Future<void> _toggle() async {
    final path = widget.path;
    if (path == null) {
      widget.onDownload();
      return;
    }
    if (_playing) {
      await _player.pause();
    } else {
      await _player.play(DeviceFileSource(path));
    }
  }

  String _formatDuration(Duration d) {
    final m = d.inMinutes.remainder(60).toString().padLeft(1, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final total = Duration(milliseconds: widget.durationMs);
    final progress = total.inMilliseconds == 0
        ? 0.0
        : (_position.inMilliseconds / total.inMilliseconds).clamp(0.0, 1.0);

    return SizedBox(
      width: 200,
      child: Row(
        children: [
          IconButton(
            padding: EdgeInsets.zero,
            icon: widget.loading
                ? const SizedBox(
                    width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                : Icon(_playing ? Icons.pause_circle_filled : Icons.play_circle_fill, size: 32),
            onPressed: widget.loading ? null : _toggle,
          ),
          Expanded(
            child: SizedBox(
              height: 28,
              child: CustomPaint(
                painter: _WaveformPainter(seed: widget.seed, progress: progress),
                size: const Size(double.infinity, 28),
              ),
            ),
          ),
          const SizedBox(width: 6),
          Text(_formatDuration(_playing || _position > Duration.zero ? _position : total),
              style: const TextStyle(fontSize: 11)),
        ],
      ),
    );
  }
}

/// Deterministic pseudo-waveform derived from the attachment's own id —
/// consistent for a given message (not random per rebuild) and visually
/// distinct between messages, without needing real per-sample amplitude
/// data to be captured, stored, and transmitted for every voice message
/// (a materially bigger wire-protocol change than this feature's scope —
/// see the Features B+C plan). [progress] (0..1) fills bars up to the
/// current playback position in the accent color.
class _WaveformPainter extends CustomPainter {
  _WaveformPainter({required this.seed, required this.progress});
  final String seed;
  final double progress;

  @override
  void paint(Canvas canvas, Size size) {
    final rng = Random(seed.hashCode);
    const barCount = 28;
    final barWidth = size.width / (barCount * 1.6);
    final playedBars = (barCount * progress).round();
    for (var i = 0; i < barCount; i++) {
      final heightFraction = 0.25 + rng.nextDouble() * 0.75;
      final barHeight = size.height * heightFraction;
      final x = i * (size.width / barCount);
      final paint = Paint()
        ..color = (i < playedBars ? const Color(0xFF0E4B45) : const Color(0xFFBFC7C5))
        ..strokeWidth = barWidth
        ..strokeCap = StrokeCap.round;
      canvas.drawLine(
        Offset(x, size.height / 2 - barHeight / 2),
        Offset(x, size.height / 2 + barHeight / 2),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _WaveformPainter oldDelegate) =>
      oldDelegate.progress != progress || oldDelegate.seed != seed;
}

class _FileContent extends StatelessWidget {
  const _FileContent({
    required this.fileName,
    required this.localPath,
    required this.loading,
    required this.onTap,
  });

  final String fileName;
  final String? localPath;
  final bool loading;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    return InkWell(
      onTap: loading
          ? null
          : () {
              if (localPath == null) {
                onTap();
              } else {
                ScaffoldMessenger.of(context)
                    .showSnackBar(SnackBar(content: Text(loc.chatMediaSavedSnackbar(localPath!))));
              }
            },
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(localPath == null ? Icons.download_outlined : Icons.insert_drive_file_outlined,
              size: 22),
          const SizedBox(width: 8),
          Flexible(
            child: Text(fileName, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
          if (loading) ...[
            const SizedBox(width: 8),
            const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)),
          ],
        ],
      ),
    );
  }
}
