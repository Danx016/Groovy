import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:groovy/services/innertube_pc_sidecar.dart';
import 'package:groovy/services/innertube_stream_resolver.dart';
import 'package:groovy/services/ytdlp_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    // Allow real network requests inside flutter_test
    HttpOverrides.global = null;
  });

  const testVideoId = 'dQw4w9WgXcQ';

  group('InnerTubeStreamResolver (PC / iOS Dart engine)', () {
    test('resolves a valid mp4 stream with probe verification', () async {
      final sw = Stopwatch()..start();
      final info = await InnerTubeStreamResolver.resolve(
        testVideoId,
        preferMp4: true,
      );
      sw.stop();

      expect(info, isNotNull);
      expect(info!.url, startsWith('https://'));
      expect(info.ext, anyOf('mp4', 'webm'));
      expect(info.headers['User-Agent'], isNotEmpty);
      // ignore: avoid_print
      print('InnerTubeStreamResolver (preferMp4=true) took ${sw.elapsedMilliseconds}ms -> ext=${info.ext}');
    });

    test('resolves a valid opus/webm stream when preferMp4=false', () async {
      final sw = Stopwatch()..start();
      final info = await InnerTubeStreamResolver.resolve(
        testVideoId,
        preferMp4: false,
      );
      sw.stop();

      expect(info, isNotNull);
      expect(info!.url, startsWith('https://'));
      expect(info.ext, anyOf('mp4', 'webm'));
      // ignore: avoid_print
      print('InnerTubeStreamResolver (preferMp4=false) took ${sw.elapsedMilliseconds}ms -> ext=${info.ext}');
    });
  });

  group('InnerTubePcSidecar', () {
    test('returns null cleanly when JVM sidecar jar is not present', () async {
      final sw = Stopwatch()..start();
      final info = await InnerTubePcSidecar.resolve(testVideoId);
      sw.stop();

      // Without stream-resolver-all.jar built, it must fail fast without throwing
      expect(info, isNull);
      // ignore: avoid_print
      print('InnerTubePcSidecar fallback check took ${sw.elapsedMilliseconds}ms');
    });
  });

  group('YtDlpService integration', () {
    late YtDlpService service;

    setUp(() {
      service = YtDlpService();
    });

    test('resolveStreamInfo resolves, caches, and coalesces concurrent calls', () async {
      service.invalidateCache(testVideoId);

      final swCold = Stopwatch()..start();
      // Launch two concurrent calls to verify in-flight coalescing
      final results = await Future.wait([
        service.resolveStreamInfo(testVideoId),
        service.resolveStreamInfo(testVideoId),
      ]);
      swCold.stop();

      expect(results[0].url, startsWith('https://'));
      expect(identical(results[0], results[1]), isTrue,
          reason: 'Concurrent resolveStreamInfo calls should share the same in-flight future');

      // Second call must hit in-memory cache immediately
      final swCached = Stopwatch()..start();
      final cached = await service.resolveStreamInfo(testVideoId);
      swCached.stop();

      expect(cached.url, equals(results[0].url));
      expect(swCached.elapsedMilliseconds, lessThan(20));

      // ignore: avoid_print
      print('YtDlpService cold=${swCold.elapsedMilliseconds}ms, cached=${swCached.elapsedMilliseconds}ms');
    });

    test('searchDual works without Chaquopy', () async {
      final dual = await service.searchDual('Daft Punk Get Lucky', limit: 3);
      expect(dual['music'], isNotNull);
      expect(dual['youtube'], isNotNull);
      expect((dual['music']!.isNotEmpty || dual['youtube']!.isNotEmpty), isTrue);
      // ignore: avoid_print
      print('searchDual returned music=${dual['music']!.length}, youtube=${dual['youtube']!.length}');
    });
  });
}
