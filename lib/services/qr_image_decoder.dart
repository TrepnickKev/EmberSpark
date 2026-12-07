import 'dart:io';

import 'package:flutter_zxing/core.dart';

/// Decodes the first QR code in the image file at [path] (e.g. a screenshot
/// picked from the gallery). Returns null when none is found or the file can't
/// be read. Uses zxing-cpp, so no proprietary Google code is involved.
Future<String?> decodeQrFromImage(String path) async {
  try {
    // The image is read at full resolution, which dense LNURL/BOLT11 codes
    // need; the default options already try harder and inverted codes.
    const reader = BarcodeReader(formats: {BarcodeFormat.qrCode});
    final code = await reader.read(await File(path).readAsBytes());
    final text = code?.text;
    return text != null && text.isNotEmpty ? text : null;
  } catch (_) {
    return null;
  }
}
