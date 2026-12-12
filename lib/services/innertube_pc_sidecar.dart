import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'ytdlp_service.dart';

/// Connects Groovy on Desktop (Windows/macOS/Linux) to the local BitChord-equivalent
/// JVM StreamResolver sidecar (`tools/stream_resolver`, InnerTubeX + NewPipeExtractor).
/// Falls back immediately (0ms) to pure-Dart InnerTubeStreamResolver if the JAR is not present.
class InnerTubePcSidecar {
  InnerTubePcSidecar._();

  static const int _port = 17890;
  static final HttpClient _http = HttpClient()
    ..connectionTimeout = const Duration(seconds: 2)
    ..idleTimeout = const Duration(seconds: 60);

  static Process? _process;
  static Future<bool>? _startingFuture;
  static bool _unavailable = false;

  static Future<YtStreamInfo?> resolve(
    String videoId, {
    bool forceRefresh = false,
  }) async {
    if (_unavailable) return null;

    final ready = await _ensureRunning();
    if (!ready) return null;

    try {
      final uri = Uri.http('127.0.0.1:$_port', '/resolve', {
        'videoId': videoId,
        if (forceRefresh) 'forceRefresh': '1',
      });
      final req = await _http.getUrl(uri).timeout(const Duration(seconds: 3));
      final resp = await req.close().timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200) {
        await resp.drain<void>();
        return null;
      }
      final body = await resp.transform(utf8.decoder).join();
      final data = jsonDecode(body) as Map<String, dynamic>;
      final url = data['url'] as String? ?? '';
      if (url.isEmpty || !url.startsWith('http')) return null;

      final rawHeaders = data['headers'] as Map<String, dynamic>? ?? {};
      final headers = rawHeaders.map((k, v) => MapEntry(k.toString(), v.toString()));
      final ext = data['ext'] as String? ?? 'mp4';

      debugPrint('[InnerTubeX/PC] ⚡ Resolved $videoId via JVM sidecar');
      return YtStreamInfo(url: url, headers: headers, ext: ext);
    } catch (e) {
      debugPrint('[InnerTubeX/PC] Sidecar resolve failed for $videoId: $e');
      return null;
    }
  }

  static Future<bool> _ensureRunning() {
    final existing = _startingFuture;
    if (existing != null) return existing;

    final future = _doEnsureRunning();
    _startingFuture = future;
    future.whenComplete(() => _startingFuture = null);
    return future;
  }

  static Future<bool> _doEnsureRunning() async {
    if (await _isHealthy()) return true;

    final jarPath = _findSidecarJar();
    if (jarPath == null) {
      _unavailable = true;
      return false;
    }

    try {
      _process ??= await Process.start(
        'java',
        ['-Xmx256m', '-jar', jarPath, '--port=$_port'],
        mode: ProcessStartMode.detachedWithStdio,
      );
      for (int i = 0; i < 25; i++) {
        await Future.delayed(const Duration(milliseconds: 100));
        if (await _isHealthy()) return true;
      }
    } catch (e) {
      debugPrint('[InnerTubeX/PC] Could not launch JVM sidecar: $e');
      _unavailable = true;
    }
    return false;
  }

  static Future<bool> _isHealthy() async {
    try {
      final req = await _http
          .getUrl(Uri.http('127.0.0.1:$_port', '/health'))
          .timeout(const Duration(milliseconds: 350));
      final resp = await req.close().timeout(const Duration(milliseconds: 350));
      await resp.drain<void>();
      return resp.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  static String? _findSidecarJar() {
    final exeDir = p.dirname(Platform.resolvedExecutable);
    final candidates = <String>[
      p.join(exeDir, 'stream-resolver-all.jar'),
      p.join(exeDir, 'data', 'stream-resolver-all.jar'),
      p.join(Directory.current.path, 'tools', 'stream_resolver', 'build', 'libs', 'stream-resolver-all.jar'),
    ];
    for (final path in candidates) {
      if (File(path).existsSync()) return path;
    }
    return null;
  }

  static void dispose() {
    _process?.kill();
    _process = null;
  }
}
