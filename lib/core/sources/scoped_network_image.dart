import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import 'image_request_headers.dart';
import 'source_identity.dart';

/// A [NetworkImage]-compatible [ImageProvider] whose cache identity includes
/// [cacheScope] (`sourceId` + `sessionRevision` + optional retry attempt) AND
/// enforces per-hop redirect credential isolation (`followRedirects = false`).
///
/// Unlike Flutter's built-in [NetworkImage] (which keys [ImageCache] only by
/// `(url, scale)` and relies on `HttpClient`'s automatic redirect following that
/// forwards `Cookie` / `Authorization` headers across cross-origin, cross-port,
/// or HTTPS -> HTTP redirects), [ScopedNetworkImage] guarantees that:
/// - Switching sources never serves cached protected images from another source
///   sharing the same URL;
/// - Refreshing or clearing a source's session immediately bypasses stale
///   cached images and expired credentials;
/// - Every HTTP redirect hop is resolved manually with strict origin, port,
///   and HTTPS credential sanitization via [ImageRequestHeaders.sanitizeHeadersForHop];
/// - Prefetch, swipe, and bookshelf views with the same URL, scope, and headers
///   still enjoy 100% cache hits.
@immutable
class ScopedNetworkImage extends ImageProvider<ScopedNetworkImage> {
  const ScopedNetworkImage(
    this.url, {
    this.scale = 1.0,
    this.headers,
    this.cacheScope = '',
    this.credentialOrigin,
    this.requireHttpsForCredentials = false,
    this.forbidBasicAuth = false,
  });

  factory ScopedNetworkImage.fromResolved(
    ResolvedImageRequest resolved, {
    double scale = 1.0,
  }) => ScopedNetworkImage(
    resolved.url,
    scale: scale,
    headers: resolved.headers.isEmpty ? null : Map.unmodifiable(resolved.headers),
    cacheScope: resolved.cacheScope,
    credentialOrigin: resolved.credentialOrigin,
    requireHttpsForCredentials: resolved.requireHttpsForCredentials,
    forbidBasicAuth: resolved.forbidBasicAuth,
  );

  final String url;
  final double scale;
  final Map<String, String>? headers;
  final String cacheScope;
  final String? credentialOrigin;
  final bool requireHttpsForCredentials;
  final bool forbidBasicAuth;

  static const int _maxRedirects = 6;

  @override
  Future<ScopedNetworkImage> obtainKey(ImageConfiguration configuration) {
    return SynchronousFuture<ScopedNetworkImage>(this);
  }

  @override
  ImageStreamCompleter loadImage(
    ScopedNetworkImage key,
    ImageDecoderCallback decode,
  ) {
    final chunkEvents = StreamController<ImageChunkEvent>();
    return MultiFrameImageStreamCompleter(
      codec: _loadAsync(key, chunkEvents, decode),
      chunkEvents: chunkEvents.stream,
      scale: key.scale,
      debugLabel: key.url,
      informationCollector: () => <DiagnosticsNode>[
        DiagnosticsProperty<ImageProvider>('Image provider', this),
        DiagnosticsProperty<ScopedNetworkImage>('Image key', key),
      ],
    );
  }

  Future<ui.Codec> _loadAsync(
    ScopedNetworkImage key,
    StreamController<ImageChunkEvent> chunkEvents,
    ImageDecoderCallback decode,
  ) async {
    assert(key == this);
    final client = HttpClient()..autoUncompress = true;
    try {
      var currentUri = Uri.base.resolve(key.url);
      var strippedByRedirect = false;
      HttpClientResponse? finalResponse;

      for (var hop = 0; ; hop++) {
        final hopScheme = currentUri.scheme.toLowerCase();
        if (hopScheme != 'http' && hopScheme != 'https') {
          throw StateError('Unsupported image URI scheme: $hopScheme');
        }
        final hopHeaders = ImageRequestHeaders.sanitizeHeadersForHop(
          headers: key.headers,
          initialUrl: key.url,
          hopUri: currentUri,
          credentialOrigin: key.credentialOrigin,
          requireHttpsForCredentials: key.requireHttpsForCredentials,
          forbidBasicAuth: key.forbidBasicAuth,
          stripCredentials: strippedByRedirect,
        );

        final request = await client.getUrl(currentUri);
        request.followRedirects = false;
        hopHeaders.forEach((name, value) {
          request.headers.set(name, value);
        });

        final response = await request.close();
        final code = response.statusCode;
        final location = response.headers.value(HttpHeaders.locationHeader)?.trim();
        final isRedirect =
            code == HttpStatus.movedPermanently ||
            code == HttpStatus.found ||
            code == HttpStatus.seeOther ||
            code == HttpStatus.temporaryRedirect ||
            code == HttpStatus.permanentRedirect;

        if (isRedirect &&
            location != null &&
            location.isNotEmpty &&
            hop < _maxRedirects) {
          await response.drain<void>();
          final nextUri = currentUri.resolve(location);
          final nextScheme = nextUri.scheme.toLowerCase();
          if (nextScheme != 'http' && nextScheme != 'https') {
            throw StateError('Unsupported redirect scheme: $nextScheme');
          }
          if (!SourceIdentity.hasSameOriginHost(
                currentUri.toString(),
                nextUri.toString(),
              ) ||
              (hopScheme == 'https' && nextScheme != 'https')) {
            strippedByRedirect = true;
          }
          currentUri = nextUri;
          continue;
        }

        finalResponse = response;
        break;
      }

      if (finalResponse.statusCode != HttpStatus.ok) {
        await finalResponse.drain<void>();
        throw NetworkImageLoadException(
          statusCode: finalResponse.statusCode,
          uri: currentUri,
        );
      }

      final bytes = await consolidateHttpClientResponseBytes(
        finalResponse,
        onBytesReceived: (int cumulative, int? total) {
          chunkEvents.add(
            ImageChunkEvent(
              cumulativeBytesLoaded: cumulative,
              expectedTotalBytes: total,
            ),
          );
        },
      );
      if (bytes.lengthInBytes == 0) {
        throw StateError('ScopedNetworkImage is an empty file: $currentUri');
      }

      final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      return await decode(buffer);
    } catch (_) {
      scheduleMicrotask(() {
        PaintingBinding.instance.imageCache.evict(key);
      });
      rethrow;
    } finally {
      client.close(force: false);
      await chunkEvents.close();
    }
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is ScopedNetworkImage &&
        other.url == url &&
        other.scale == scale &&
        other.cacheScope == cacheScope &&
        other.credentialOrigin == credentialOrigin &&
        other.requireHttpsForCredentials == requireHttpsForCredentials &&
        other.forbidBasicAuth == forbidBasicAuth &&
        mapEquals(other.headers, headers);
  }

  @override
  int get hashCode => Object.hash(
    url,
    scale,
    cacheScope,
    credentialOrigin,
    requireHttpsForCredentials,
    forbidBasicAuth,
    Object.hashAllUnordered(
      headers?.entries.map((e) => Object.hash(e.key, e.value)) ?? const <int>[],
    ),
  );

  @override
  String toString() =>
      '${objectRuntimeType(this, 'ScopedNetworkImage')}("$url", scale: $scale, scope: "$cacheScope")';
}

/// Convenience helper returning either a [ResizeImage]-wrapped
/// [ScopedNetworkImage] or the raw [ScopedNetworkImage] when [cacheWidth] is null.
ImageProvider<Object> buildScopedImageProvider(
  ResolvedImageRequest resolved, {
  int? cacheWidth,
  int? cacheHeight,
}) {
  final base = ScopedNetworkImage.fromResolved(resolved);
  return ResizeImage.resizeIfNeeded(cacheWidth, cacheHeight, base);
}
