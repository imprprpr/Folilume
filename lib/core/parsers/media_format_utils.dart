import 'dart:typed_data';

/// Binary magic-byte sniffers for static & animated image formats
/// (GIF87a/GIF89a, Animated WebP, APNG, PNG, JPEG, BMP, AVIF, HEIC).
class MediaFormatUtils {
  const MediaFormatUtils._();

  static const Set<String> imageExtensions = {
    '.jpg',
    '.jpeg',
    '.jfif',
    '.png',
    '.apng',
    '.webp',
    '.gif',
    '.bmp',
    '.avif',
    '.heic',
    '.heif',
  };

  /// Returns true if [bytes] begins with a known image file signature.
  static bool isLikelyImageBytes(Uint8List bytes) {
    if (bytes.length < 12) return false;
    // JPEG
    if (bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF) return true;
    // PNG / APNG
    if (bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      return true;
    }
    // GIF87a / GIF89a
    if (bytes[0] == 0x47 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x38) {
      return true;
    }
    // WebP (RIFF....WEBP)
    if (bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50) {
      return true;
    }
    // BMP
    if (bytes[0] == 0x42 && bytes[1] == 0x4D) return true;
    // ISO BMFF (AVIF / HEIC / HEIF): "ftyp" at offset 4
    if (bytes[4] == 0x66 &&
        bytes[5] == 0x74 &&
        bytes[6] == 0x79 &&
        bytes[7] == 0x70) {
      return true;
    }
    return false;
  }

  /// Accurately detects animated image containers (GIF, Animated WebP, APNG)
  /// so readers skip `cacheWidth` resizing and preserve full-FPS playback.
  static bool isAnimatedImageBytes(Uint8List bytes) {
    if (bytes.length < 12) return false;

    // 1. GIF87a / GIF89a (treat GIF as animated-capable)
    if (bytes[0] == 0x47 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x38) {
      return true;
    }

    // 2. Animated WebP: RIFF....WEBP with VP8X animation flag (bit 1) or ANIM chunk
    if (bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50) {
      if (bytes.length >= 21 &&
          bytes[12] == 0x56 &&
          bytes[13] == 0x50 &&
          bytes[14] == 0x38 &&
          bytes[15] == 0x58) {
        // VP8X chunk payload byte 0, bit 1 (0x02) = Animation flag
        if ((bytes[20] & 0x02) != 0) return true;
      }
      final scanLimit = bytes.length.clamp(0, 128);
      for (int i = 12; i + 4 <= scanLimit; i++) {
        if (bytes[i] == 0x41 &&
            bytes[i + 1] == 0x4E &&
            bytes[i + 2] == 0x49 &&
            bytes[i + 3] == 0x4D) {
          return true; // "ANIM"
        }
      }
      return false;
    }

    // 3. APNG: PNG signature followed by an "acTL" chunk before "IDAT"
    if (bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47 &&
        bytes[4] == 0x0D &&
        bytes[5] == 0x0A &&
        bytes[6] == 0x1A &&
        bytes[7] == 0x0A) {
      final bd = ByteData.sublistView(bytes);
      var pos = 8;
      while (pos + 12 <= bytes.length) {
        final chunkLen = bd.getUint32(pos, Endian.big);
        final c0 = bytes[pos + 4];
        final c1 = bytes[pos + 5];
        final c2 = bytes[pos + 6];
        final c3 = bytes[pos + 7];
        // "acTL"
        if (c0 == 0x61 && c1 == 0x63 && c2 == 0x54 && c3 == 0x4C) {
          return true;
        }
        // "IDAT" — acTL must appear before first IDAT
        if (c0 == 0x49 && c1 == 0x44 && c2 == 0x41 && c3 == 0x54) {
          return false;
        }
        final next = pos + 12 + chunkLen;
        if (next <= pos || next > bytes.length) break;
        pos = next;
      }
    }

    return false;
  }

  /// Fast path check for URLs or file paths that commonly carry animations.
  static bool isLikelyAnimatedPath(String pathOrUrl) {
    final clean = pathOrUrl.toLowerCase().split('?').first.split('#').first;
    return clean.endsWith('.gif') ||
        clean.endsWith('.apng') ||
        clean.endsWith('.webp');
  }

  static String detectImageExtension(Uint8List bytes) {
    if (bytes.length >= 4 &&
        bytes[0] == 0x47 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x38) {
      return 'gif';
    }
    if (bytes.length >= 12 &&
        bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50) {
      return 'webp';
    }
    if (bytes.length >= 4 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      return 'png';
    }
    if (bytes.length >= 2 && bytes[0] == 0x42 && bytes[1] == 0x4D) {
      return 'bmp';
    }
    return 'jpg';
  }

  /// Instant header-only dimension probe for PNG, GIF, JPEG, WebP, and BMP.
  /// Avoids decoding full image bitmaps during pagination.
  static ({int width, int height})? probeImageSize(Uint8List bytes) {
    if (bytes.length < 10) return null;

    // PNG / APNG: IHDR width @ 16..19, height @ 20..23 (big-endian)
    if (bytes.length >= 24 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      final bd = ByteData.sublistView(bytes);
      final w = bd.getUint32(16, Endian.big);
      final h = bd.getUint32(20, Endian.big);
      if (w > 0 && h > 0) return (width: w, height: h);
      return null;
    }

    // GIF87a / GIF89a: width @ 6..7, height @ 8..9 (little-endian)
    if (bytes[0] == 0x47 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x38) {
      final bd = ByteData.sublistView(bytes);
      final w = bd.getUint16(6, Endian.little);
      final h = bd.getUint16(8, Endian.little);
      if (w > 0 && h > 0) return (width: w, height: h);
      return null;
    }

    // BMP: width @ 18..21, height @ 22..25 (little-endian, signed height)
    if (bytes.length >= 26 && bytes[0] == 0x42 && bytes[1] == 0x4D) {
      final bd = ByteData.sublistView(bytes);
      final w = bd.getInt32(18, Endian.little).abs();
      final h = bd.getInt32(22, Endian.little).abs();
      if (w > 0 && h > 0) return (width: w, height: h);
      return null;
    }

    // WebP (RIFF....WEBP)
    if (bytes.length >= 30 &&
        bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50) {
      final chunk = String.fromCharCodes(bytes.sublist(12, 16));
      if (chunk == 'VP8X' && bytes.length >= 30) {
        final w = 1 + (bytes[24] | (bytes[25] << 8) | (bytes[26] << 16));
        final h = 1 + (bytes[27] | (bytes[28] << 8) | (bytes[29] << 16));
        if (w > 0 && h > 0) return (width: w, height: h);
      } else if (chunk == 'VP8 ' && bytes.length >= 30) {
        final bd = ByteData.sublistView(bytes);
        final w = bd.getUint16(26, Endian.little) & 0x3FFF;
        final h = bd.getUint16(28, Endian.little) & 0x3FFF;
        if (w > 0 && h > 0) return (width: w, height: h);
      } else if (chunk == 'VP8L' && bytes.length >= 25) {
        final bits =
            bytes[21] |
            (bytes[22] << 8) |
            (bytes[23] << 16) |
            (bytes[24] << 24);
        final w = (bits & 0x3FFF) + 1;
        final h = ((bits >> 14) & 0x3FFF) + 1;
        if (w > 0 && h > 0) return (width: w, height: h);
      }
      return null;
    }

    // JPEG: scan SOF markers (0xC0..0xC3, 0xC5..0xC7, 0xC9..0xCB, 0xCD..0xCF)
    if (bytes[0] == 0xFF && bytes[1] == 0xD8) {
      final bd = ByteData.sublistView(bytes);
      var i = 2;
      while (i + 4 <= bytes.length) {
        while (i < bytes.length && bytes[i] != 0xFF) {
          i++;
        }
        while (i < bytes.length && bytes[i] == 0xFF) {
          i++;
        }
        if (i >= bytes.length) break;
        final marker = bytes[i++];
        if (marker == 0xD9 || marker == 0xDA) break; // EOI / SOS
        if (marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7)) continue;
        if (i + 2 > bytes.length) break;
        final segLen = bd.getUint16(i, Endian.big);
        if (segLen < 2 || i + segLen > bytes.length) break;
        final isSof =
            (marker >= 0xC0 && marker <= 0xC3) ||
            (marker >= 0xC5 && marker <= 0xC7) ||
            (marker >= 0xC9 && marker <= 0xCB) ||
            (marker >= 0xCD && marker <= 0xCF);
        if (isSof && segLen >= 7) {
          final h = bd.getUint16(i + 3, Endian.big);
          final w = bd.getUint16(i + 5, Endian.big);
          if (w > 0 && h > 0) return (width: w, height: h);
          return null;
        }
        i += segLen;
      }
    }

    return null;
  }

  /// Filters out noisy placeholder alt-text such as raw image filenames while
  /// keeping meaningful light-novel illustration captions.
  static String? sanitizeCaption(String? raw) {
    if (raw == null) return null;
    final clean = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (clean.isEmpty) return null;
    final lower = clean.toLowerCase();
    if (const {
      'image',
      'img',
      'cover',
      'cover image',
      'illustration',
      'picture',
      'photo',
      'pic',
      '插图',
      '图片',
    }.contains(lower)) {
      return null;
    }
    if (RegExp(
      r'^[a-z0-9_\-\.]+\.(jpe?g|png|webp|gif|bmp|avif|svg)$',
      caseSensitive: false,
    ).hasMatch(clean)) {
      return null;
    }
    if (RegExp(r'^(img|image|pic|p|i)?[-_ ]?\d{1,5}$', caseSensitive: false)
        .hasMatch(clean)) {
      return null;
    }
    return clean;
  }
}
