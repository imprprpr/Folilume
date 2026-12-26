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
}
