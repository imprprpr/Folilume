import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import 'image_request_headers.dart';

/// A [NetworkImage]-compatible [ImageProvider] whose cache identity includes
/// [cacheScope] (`sourceId` + `sessionRevision` + optional retry attempt).
///
/// Flutter's built-in [NetworkImage] only keys [ImageCache] by `(url, scale)`,
/// ignoring `headers` and source ownership. [ScopedNetworkImage] guarantees
/// that:
/// - Switching sources never serves cached protected images from another source
///   sharing the same URL;
/// - Refreshing or clearing a source's session immediately bypasses stale
///   cached images and expired credentials;
/// - Prefetch, swipe, and bookshelf views with the same URL, scope and headers
///   still enjoy 100% cache hits.
@immutable
class ScopedNetworkImage extends ImageProvider<ScopedNetworkImage> {
  const ScopedNetworkImage(
    this.url, {
    this.scale = 1.0,
    this.headers,
    this.cacheScope = '',
  });

  factory ScopedNetworkImage.fromResolved(
    ResolvedImageRequest resolved, {
    double scale = 1.0,
  }) => ScopedNetworkImage(
    resolved.url,
    scale: scale,
    headers: resolved.headers.isEmpty ? null : Map.unmodifiable(resolved.headers),
    cacheScope: resolved.cacheScope,
  );

  final String url;
  final double scale;
  final Map<String, String>? headers;
  final String cacheScope;

  @override
  Future<ScopedNetworkImage> obtainKey(ImageConfiguration configuration) {
    return SynchronousFuture<ScopedNetworkImage>(this);
  }

  @override
  ImageStreamCompleter loadImage(
    ScopedNetworkImage key,
    ImageDecoderCallback decode,
  ) {
    final delegate = NetworkImage(
      key.url,
      scale: key.scale,
      headers: key.headers,
    );
    return delegate.loadImage(delegate, decode);
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is ScopedNetworkImage &&
        other.url == url &&
        other.scale == scale &&
        other.cacheScope == cacheScope &&
        mapEquals(other.headers, headers);
  }

  @override
  int get hashCode => Object.hash(
    url,
    scale,
    cacheScope,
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
