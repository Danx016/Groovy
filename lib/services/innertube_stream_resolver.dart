import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'ytdlp_service.dart';

class _InnerTubeClientProfile {
  final String id;
  final String clientName;
  final String clientVersion;
  final int clientId;
  final String userAgent;
  final String? osName;
  final String? osVersion;
  final String? deviceMake;
  final String? deviceModel;

  const _InnerTubeClientProfile({
    required this.id,
    required this.clientName,
    required this.clientVersion,
    required this.clientId,
    required this.userAgent,
    this.osName,
    this.osVersion,
    this.deviceMake,
    this.deviceModel,
  });
}

/// Fast, persistent-socket InnerTube stream resolver for Desktop (Windows/macOS/Linux) and iOS.
/// Mirrors BitChord's StreamResolver: direct InnerTube client catalog + byte-range probe()
/// without spawning subprocesses or recreating HTTP clients per track.
class InnerTubeStreamResolver {
  InnerTubeStreamResolver._();

  static final HttpClient _http = HttpClient()
    ..connectionTimeout = const Duration(seconds: 6)
    ..idleTimeout = const Duration(seconds: 45)
    ..maxConnectionsPerHost = 12;

  static const List<_InnerTubeClientProfile> _clients = [
    _InnerTubeClientProfile(
      id: 'ANDROID_VR',
      clientName: 'ANDROID_VR',
      clientVersion: '1.60.19',
      clientId: 28,
      userAgent: 'com.google.android.apps.youtube.vr.oculus/1.60.19 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip',
      osName: 'Android',
      osVersion: '12L',
      deviceMake: 'Oculus',
      deviceModel: 'Quest 3',
    ),
    _InnerTubeClientProfile(
      id: 'IOS',
      clientName: 'IOS',
      clientVersion: '20.10.4',
      clientId: 5,
      userAgent: 'com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)',
      osName: 'iPhone',
      osVersion: '18.3.2.22D82',
      deviceMake: 'Apple',
      deviceModel: 'iPhone16,2',
    ),
    _InnerTubeClientProfile(
      id: 'ANDROID',
      clientName: 'ANDROID',
      clientVersion: '20.10.38',
      clientId: 3,
      userAgent: 'com.google.android.youtube/20.10.38 (Linux; U; Android 14) gzip',
      osName: 'Android',
      osVersion: '14',
    ),
    _InnerTubeClientProfile(
      id: 'TVHTML5_SIMPLY',
      clientName: 'TVHTML5_SIMPLY_EMBEDDED_PLAYER',
      clientVersion: '2.0',
      clientId: 85,
      userAgent: 'Mozilla/5.0 (SMART-TV; LINUX; Tizen 6.0) AppleWebKit/538.1 (KHTML, like Gecko) Version/6.0 TV Safari/538.1',
    ),
  ];

  static Future<YtStreamInfo?> resolve(
    String videoId, {
    required bool preferMp4,
  }) async {
    for (final profile in _clients) {
      try {
        final candidate = await _fetchFromClient(videoId, profile, preferMp4: preferMp4);
        if (candidate == null) continue;

        final ok = await _probe(candidate.url, candidate.headers);
        if (ok) {
          debugPrint('[InnerTube/PC] ⚡ Resolved $videoId via ${profile.id}');
          return candidate;
        }
        debugPrint('[InnerTube/PC] Probe refused ${profile.id} for $videoId');
      } catch (e) {
        debugPrint('[InnerTube/PC] ${profile.id} failed for $videoId: $e');
      }
    }
    return null;
  }

  static Future<YtStreamInfo?> _fetchFromClient(
    String videoId,
    _InnerTubeClientProfile profile, {
    required bool preferMp4,
  }) async {
    final uri = Uri.parse('https://www.youtube.com/youtubei/v1/player?prettyPrint=false');
    final req = await _http.postUrl(uri).timeout(const Duration(seconds: 5));
    req.headers.set('Content-Type', 'application/json');
    req.headers.set('User-Agent', profile.userAgent);
    req.headers.set('X-YouTube-Client-Name', profile.clientId.toString());
    req.headers.set('X-YouTube-Client-Version', profile.clientVersion);
    req.headers.set('Origin', 'https://www.youtube.com');

    final clientObj = <String, dynamic>{
      'clientName': profile.clientName,
      'clientVersion': profile.clientVersion,
      'hl': 'en',
      'gl': 'US',
      if (profile.osName != null) 'osName': profile.osName,
      if (profile.osVersion != null) 'osVersion': profile.osVersion,
      if (profile.deviceMake != null) 'deviceMake': profile.deviceMake,
      if (profile.deviceModel != null) 'deviceModel': profile.deviceModel,
    };

    final body = jsonEncode({
      'context': {
        'client': clientObj,
        if (profile.id == 'TVHTML5_SIMPLY')
          'thirdParty': {'embedUrl': 'https://www.youtube.com/'},
      },
      'videoId': videoId,
      'contentCheckOk': true,
      'racyCheckOk': true,
    });

    req.add(utf8.encode(body));
    final resp = await req.close().timeout(const Duration(seconds: 6));
    if (resp.statusCode != 200) {
      await resp.drain<void>();
      return null;
    }

    final raw = await resp.transform(utf8.decoder).join();
    final json = jsonDecode(raw) as Map<String, dynamic>;

    final playability = json['playabilityStatus'] as Map<String, dynamic>?;
    if (playability?['status'] != 'OK') return null;

    final streamingData = json['streamingData'] as Map<String, dynamic>?;
    if (streamingData == null) return null;

    final formats = (streamingData['adaptiveFormats'] as List<dynamic>? ?? [])
        .whereType<Map<String, dynamic>>()
        .where((f) {
          final mime = (f['mimeType'] as String? ?? '').toLowerCase();
          final url = f['url'] as String? ?? '';
          return mime.startsWith('audio/') && url.isNotEmpty;
        })
        .toList();

    if (formats.isEmpty) return null;

    formats.sort((a, b) {
      final aMime = (a['mimeType'] as String? ?? '').toLowerCase();
      final bMime = (b['mimeType'] as String? ?? '').toLowerCase();
      if (preferMp4) {
        final aIsMp4 = aMime.contains('mp4') ? 1 : 0;
        final bIsMp4 = bMime.contains('mp4') ? 1 : 0;
        if (aIsMp4 != bIsMp4) return bIsMp4.compareTo(aIsMp4);
      } else {
        final aIsOpus = aMime.contains('opus') || aMime.contains('webm') ? 1 : 0;
        final bIsOpus = bMime.contains('opus') || bMime.contains('webm') ? 1 : 0;
        if (aIsOpus != bIsOpus) return bIsOpus.compareTo(aIsOpus);
      }
      final aBitrate = (a['bitrate'] as num?)?.toInt() ?? 0;
      final bBitrate = (b['bitrate'] as num?)?.toInt() ?? 0;
      return bBitrate.compareTo(aBitrate);
    });

    final best = formats.first;
    final url = best['url'] as String;
    final mime = (best['mimeType'] as String? ?? '').toLowerCase();
    final ext = mime.contains('webm') || mime.contains('opus') ? 'webm' : 'mp4';

    return YtStreamInfo(
      url: url,
      headers: {
        'User-Agent': profile.userAgent,
        'Origin': 'https://www.youtube.com',
        'Referer': 'https://www.youtube.com/',
      },
      ext: ext,
    );
  }

  static Future<bool> _probe(String url, Map<String, String> headers) async {
    try {
      final uri = Uri.parse(url);
      final req = await _http.getUrl(uri).timeout(const Duration(seconds: 4));
      headers.forEach((k, v) => req.headers.set(k, v));
      req.headers.set('Range', 'bytes=0-16383');

      final resp = await req.close().timeout(const Duration(seconds: 4));
      final contentType = resp.headers.value(HttpHeaders.contentTypeHeader) ?? '';
      final ok = (resp.statusCode >= 200 && resp.statusCode < 300) &&
          contentType.toLowerCase().startsWith('audio/');
      if (ok) {
        await resp.first.timeout(const Duration(seconds: 3));
      } else {
        await resp.drain<void>();
      }
      return ok;
    } catch (_) {
      return false;
    }
  }
}
