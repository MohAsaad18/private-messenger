import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// App-wide debug log: an in-memory ring buffer plus a persisted file, so
/// a call failure on a device with no adb/computer access nearby (the
/// original reason this exists — see webrtc_service.dart's ICE/TURN
/// logging and call_manager.dart's call-lifecycle logging) can still be
/// inspected on-device: Settings -> Debug logs shows this content, with a
/// copy-to-clipboard action, so it can be screenshotted or pasted and
/// sent back for diagnosis.
///
/// Deliberately not a general logging framework — just enough to capture
/// what already gets logged, somewhere visible without a connected
/// computer. Every [log] call also still calls [debugPrint], so `adb
/// logcat` keeps working exactly as before for whoever does have that.
///
/// Persisted to a file (not just kept in memory) so it survives an app
/// restart or crash immediately after the failure being diagnosed — the
/// exact moment you'd otherwise lose the log you actually needed.
class DebugLog {
  DebugLog._();

  static const _maxLines = 500;
  static const _maxFileBytes = 512 * 1024;

  static final Queue<String> _buffer = Queue<String>();
  static File? _file;

  /// Call once at startup (see main.dart). Best-effort — logging still
  /// works in-memory even if file persistence never initializes (e.g. a
  /// host running tests, or a filesystem error).
  static Future<void> init() async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final file = File(p.join(dir.path, 'debug_log.txt'));
      if (await file.exists()) {
        // Cap growth across the file's whole lifetime, not just this
        // session's — an unbounded append-only file would otherwise grow
        // forever over months of use. Trim to the tail, not delete
        // outright, so history from just before a crash survives.
        final stat = await file.stat();
        if (stat.size > _maxFileBytes) {
          final content = await file.readAsString();
          final lines = content.split('\n');
          final trimmed = lines.length > _maxLines
              ? lines.sublist(lines.length - _maxLines)
              : lines;
          await file.writeAsString(trimmed.join('\n'));
        }
        final existing = (await file.readAsString())
            .split('\n')
            .where((l) => l.isNotEmpty);
        _buffer.addAll(existing);
        while (_buffer.length > _maxLines) {
          _buffer.removeFirst();
        }
      }
      _file = file;
    } catch (e) {
      debugPrint('DebugLog.init: file persistence unavailable: $e');
    }
  }

  static void log(String message) {
    debugPrint(message);
    final line = '${DateTime.now().toIso8601String()}  $message';
    _buffer.addLast(line);
    while (_buffer.length > _maxLines) {
      _buffer.removeFirst();
    }
    final file = _file;
    if (file != null) {
      // Fire-and-forget — logging itself must never throw or block the
      // caller (webrtc_service.dart logs from inside real-time ICE
      // callbacks).
      unawaited(_appendToFile(file, line));
    }
  }

  static Future<void> _appendToFile(File file, String line) async {
    try {
      await file.writeAsString('$line\n', mode: FileMode.append);
    } catch (_) {
      // Best-effort.
    }
  }

  static List<String> get lines => _buffer.toList();

  static Future<void> clear() async {
    _buffer.clear();
    final file = _file;
    if (file != null) {
      try {
        await file.writeAsString('');
      } catch (_) {
        // Best-effort.
      }
    }
  }
}
