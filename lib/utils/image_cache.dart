import 'dart:io' show Platform;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:cached_network_image/cached_network_image.dart';

class ImageCacheConfig {
  static void configure() {
    if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
      // Mobile: 250 images & 120 MB for smooth 120Hz scrolling without re-decoding covers
      PaintingBinding.instance.imageCache.maximumSize = 250;
      PaintingBinding.instance.imageCache.maximumSizeBytes = 120 << 20; // 120 MB
    } else {
      // Desktop: 600 images & 200 MB
      PaintingBinding.instance.imageCache.maximumSize = 600;
      PaintingBinding.instance.imageCache.maximumSizeBytes = 200 << 20; // 200 MB
    }
  }
}

class ImagePreloader {

  static Future<void> preloadImages(
    BuildContext context,
    List<String> imageUrls,
  ) async {
    for (final url in imageUrls) {
      if (url.isNotEmpty) {
        try {
          await precacheImage(CachedNetworkImageProvider(url), context);
        } catch (_) {
          
        }
      }
    }
  }

  static Future<void> preloadImage(
    BuildContext context,
    String imageUrl,
  ) async {
    if (imageUrl.isEmpty) return;

    try {
      await precacheImage(CachedNetworkImageProvider(imageUrl), context);
    } catch (_) {
      
    }
  }
}
