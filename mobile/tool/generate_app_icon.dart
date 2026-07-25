// Rasterizes the khatam logo (lib/theme/khatam_logo.dart's KhatamLogoPainter
// — the same painter the app itself uses on the Setup/Incoming-call
// screens) into the two source PNGs flutter_launcher_icons needs:
//   assets/icon/app_icon.png            — logo + solid teal bg baked in,
//                                          used for legacy/mipmap icons.
//   assets/icon/app_icon_foreground.png — logo only, transparent bg, sized
//                                          with safe-zone padding for
//                                          Android's adaptive icon mask.
//
// Not a real test — it uses `flutter test`'s Skia-backed binding purely
// as a way to get a working dart:ui rasterizer outside of a running app
// (plain `dart run` can't rasterize Canvas output). Lives outside test/
// on purpose so the normal `flutter test` sweep never picks it up.
//
// Run:  flutter test tool/generate_app_icon.dart
library;

import 'dart:io';
import 'dart:ui';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:private_messenger/theme/khatam_logo.dart';

const _background = Color(0xFF0E4B45); // light-mode primary teal
const _starTeal = Color(0xFF2A8677); // dark-mode primary — visible against _background
const _starGold = Color(0xFFD4AF37); // dark-mode gold — more vivid at small sizes

Future<void> _renderPng({
  required String path,
  required double canvasSize,
  required double logoSize,
  required bool withBackground,
}) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);

  if (withBackground) {
    canvas.drawRect(
      Rect.fromLTWH(0, 0, canvasSize, canvasSize),
      Paint()..color = _background,
    );
  }

  final offset = (canvasSize - logoSize) / 2;
  canvas.save();
  canvas.translate(offset, offset);
  const KhatamLogoPainter(
    primary: _starTeal,
    gold: _starGold,
    // The painter fakes its cutout by overpainting in this color, not a
    // real alpha punch — so even on the transparent foreground image this
    // must be the opaque teal (not transparent: painting alpha=0 over the
    // already-opaque star fill beneath it is a no-op, leaving no visible
    // cutout at all). It still reads correctly once Android composites
    // this foreground over adaptive_icon_background, which is the same teal.
    keyholeColor: _background,
  ).paint(canvas, Size.square(logoSize));
  canvas.restore();

  final picture = recorder.endRecording();
  final image = await picture.toImage(canvasSize.toInt(), canvasSize.toInt());
  final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
  final file = File(path);
  file.parent.createSync(recursive: true);
  file.writeAsBytesSync(byteData!.buffer.asUint8List());
  // ignore: avoid_print
  print('wrote $path (${canvasSize.toInt()}x${canvasSize.toInt()})');
}

void main() {
  test('generate app icon PNGs', () async {
    const canvasSize = 1024.0;
    // Full icon: logo fills most of the square, modest padding.
    await _renderPng(
      path: 'assets/icon/app_icon.png',
      canvasSize: canvasSize,
      logoSize: canvasSize * 0.82,
      withBackground: true,
    );
    // Adaptive icon foreground: transparent, logo shrunk well inside the
    // ~66% "safe zone" launchers guarantee isn't clipped by mask shapes.
    await _renderPng(
      path: 'assets/icon/app_icon_foreground.png',
      canvasSize: canvasSize,
      logoSize: canvasSize * 0.55,
      withBackground: false,
    );
  });
}
