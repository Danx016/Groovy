// ignore_for_file: experimental_member_use
import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';
import 'package:uuid/uuid.dart';
import '../models/models.dart';
import 'library_database_service.dart';
import 'recommendation_service.dart';
import 'ytdlp_service.dart';
import 'album_resolver_service.dart';
import 'audio_cache_service.dart';
import 'offline_service.dart';
import '../utils/song_title_utils.dart';

class PingResult {
  final bool success;
  final String? error;
  final String? serverType;
  final String? serverVersion;

  PingResult({
    required this.success,
    this.error,
    this.serverType,
    this.serverVersion,
  });
}

class SearchResult {
  final List<Artist> artists;
  final List<Album> albums;
  final List<Song> songs;
  final List<Song>? youtubeVideos;

  SearchResult({
    required this.artists,
    required this.albums,
    required this.songs,
    this.youtubeVideos,
  });

  bool get isEmpty =>
      artists.isEmpty &&
      albums.isEmpty &&
      songs.isEmpty &&
      (youtubeVideos == null || youtubeVideos!.isEmpty);
}


/// Proxies the YouTube audio stream via Dart's HttpClient to provide matching
/// headers (User-Agent, Range) and completely avoid HTTP 403 on ExoPlayer / Media3.
class _YoutubeStreamAudioSource extends StreamAudioSource {
  final String _videoId;
  final YtDlpService _ytdlp;
  final String? originalSongId;

  static final HttpClient _sharedStreamClient = HttpClient()
    ..connectionTimeout = const Duration(seconds: 15)
    ..idleTimeout = const Duration(seconds: 30)
    ..maxConnectionsPerHost = 64
    ..badCertificateCallback = ((X509Certificate cert, String host, int port) => true);

  _YoutubeStreamAudioSource(this._videoId, this._ytdlp, {this.originalSongId}) : super(tag: _videoId);

  @override
  Future<StreamAudioResponse> request([int? start, int? end]) async {
    final cleanId = _videoId.replaceFirst('ytmusic://', '').replaceFirst('yt_', '').trim();
    final streamInfo = await _ytdlp.resolveStreamInfo(cleanId);
    if (streamInfo.url.isEmpty) {
      throw Exception('Empty stream URL resolved for $cleanId');
    }

    final s = start ?? 0;
    final client = _sharedStreamClient;

    void applyHeaders(HttpClientRequest req, Map<String, String> headers) {
      bool hasUserAgent = false;
      headers.forEach((key, value) {
        final lower = key.toLowerCase();
        if (lower == 'user-agent') hasUserAgent = true;
        if (lower != 'host' &&
            lower != 'content-length' &&
            lower != 'accept-encoding' &&
            lower != 'connection') {
          req.headers.set(key, value);
        }
      });
      if (!hasUserAgent) {
        req.headers.set(
          HttpHeaders.userAgentHeader,
          'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Mobile Safari/537.36',
        );
      }
      req.headers.set(HttpHeaders.acceptHeader, '*/*');
    }

    // Live tee-cache setup: only cache when streaming from byte 0 to completion
    IOSink? cacheSink;
    File? cachePartFile;
    File? cacheTargetFile;
    if (s == 0 && end == null) {
      try {
        final files = await AudioCacheService().getCacheFiles(cleanId);
        if (files != null) {
          cacheTargetFile = files.$1;
          cachePartFile = files.$2;
          if (await cachePartFile.exists()) {
            await cachePartFile.delete().catchError((_) => cachePartFile!);
          }
          cacheSink = cachePartFile.openWrite();
        }
      } catch (_) {
        cacheSink = null;
      }
    }

    try {
      final req = await client.getUrl(Uri.parse(streamInfo.url)).timeout(const Duration(seconds: 12));
      applyHeaders(req, streamInfo.headers);

      if (end != null) {
        req.headers.set('Range', 'bytes=$s-$end');
      } else {
        req.headers.set('Range', 'bytes=$s-');
      }

      final resp = await req.close().timeout(const Duration(seconds: 12));

      if (resp.statusCode == 403 || resp.statusCode == 410 || resp.statusCode == 429) {
        debugPrint('[YouTube] Stream rejected (${resp.statusCode}) for $cleanId, refreshing with forceRefresh...');
        await resp.drain<void>().catchError((_) {});
        try {
          await cacheSink?.close();
          await cachePartFile?.delete();
        } catch (_) {}
        cacheSink = null;

        _ytdlp.invalidateCache(cleanId);
        final freshInfo = await _ytdlp.resolveStreamInfo(cleanId, forceRefresh: true);
        if (freshInfo.url.isEmpty) {
          throw Exception('Fresh stream URL empty for $cleanId');
        }
        final retryReq = await client.getUrl(Uri.parse(freshInfo.url)).timeout(const Duration(seconds: 15));
        applyHeaders(retryReq, freshInfo.headers);
        if (end != null) {
          retryReq.headers.set('Range', 'bytes=$s-$end');
        } else {
          retryReq.headers.set('Range', 'bytes=$s-');
        }
        final retryResp = await retryReq.close().timeout(const Duration(seconds: 15));
        return _buildResponse(retryReq, retryResp, s, freshInfo.ext, null, null, null, cleanId);
      }

      if (resp.statusCode >= 400) {
        await resp.drain<void>().catchError((_) {});
        try {
          await cacheSink?.close();
          await cachePartFile?.delete();
        } catch (_) {}
        throw Exception('GoogleVideo stream error: HTTP ${resp.statusCode}');
      }

      return _buildResponse(req, resp, s, streamInfo.ext, cacheSink, cachePartFile, cacheTargetFile, cleanId);
    } catch (e) {
      try {
        await cacheSink?.close();
        await cachePartFile?.delete();
      } catch (_) {}
      debugPrint('[YouTube] StreamAudioSource request error for $cleanId: $e');
      rethrow;
    }
  }

  StreamAudioResponse _buildResponse(
    HttpClientRequest req,
    HttpClientResponse resp,
    int start,
    String ext,
    IOSink? cacheSink,
    File? cachePartFile,
    File? cacheTargetFile,
    String cleanId,
  ) {
    int? sourceLength;
    final contentRange = resp.headers.value('content-range');
    if (contentRange != null) {
      final slashIndex = contentRange.lastIndexOf('/');
      if (slashIndex != -1) {
        final totalStr = contentRange.substring(slashIndex + 1).trim();
        sourceLength = int.tryParse(totalStr);
      }
    }
    sourceLength ??= resp.contentLength >= 0 ? resp.contentLength + start : null;

    final serverMime = resp.headers.contentType?.mimeType;
    final isWebm = (ext == 'webm' || ext == 'opus');
    final type = (serverMime != null && serverMime.isNotEmpty)
        ? serverMime
        : (isWebm ? 'audio/webm' : 'audio/mp4');

    bool hasSubscribed = false;
    StreamSubscription<List<int>>? responseSubscription;
    late StreamController<List<int>> responseController;
    responseController = StreamController<List<int>>(
      onListen: () {
        hasSubscribed = true;
        responseSubscription = resp.listen(
          (chunk) {
            if (!responseController.isClosed) {
              responseController.add(chunk);
            }
            if (cacheSink != null) {
              try {
                cacheSink.add(chunk);
              } catch (_) {}
            }
          },
          onError: (e, st) {
            try {
              cacheSink?.close();
              cachePartFile?.delete().catchError((_) => cachePartFile);
            } catch (_) {}
            try {
              req.abort();
            } catch (_) {}
            if (!responseController.isClosed) {
              responseController.addError(e, st);
            }
          },
          onDone: () async {
            if (cacheSink != null) {
              try {
                await cacheSink.flush();
                await cacheSink.close();
                if (cachePartFile != null && cacheTargetFile != null && await cachePartFile.exists()) {
                  final len = await cachePartFile.length();
                  if (len >= 100 * 1024) {
                    if (await cacheTargetFile.exists()) {
                      await cacheTargetFile.delete().catchError((_) => cacheTargetFile);
                    }
                    await cachePartFile.rename(cacheTargetFile.path);
                    debugPrint('[AudioCache] ⚡ Live-cached "$cleanId" directly during playback (${(len / (1024 * 1024)).toStringAsFixed(2)} MB)!');

                    // If played from Deezer/custom ID, also link original ID for instant 0ms startup
                    if (originalSongId != null && originalSongId != cleanId) {
                      try {
                        final origFiles = await AudioCacheService().getCacheFiles(originalSongId!);
                        if (origFiles != null && !await origFiles.$1.exists()) {
                          await cacheTargetFile.copy(origFiles.$1.path);
                        }
                      } catch (_) {}
                    }
                  } else {
                    await cachePartFile.delete().catchError((_) => cachePartFile);
                  }
                }
              } catch (err) {
                debugPrint('[AudioCache] Error finalizing live cache: $err');
              }
            }
            if (!responseController.isClosed) {
              responseController.close();
            }
          },
          cancelOnError: true,
        );
      },
      onCancel: () async {
        if (cacheSink != null) {
          try {
            await cacheSink.close();
            if (cachePartFile != null && await cachePartFile.exists()) {
              final len = await cachePartFile.length();
              if (len < 100 * 1024) {
                await cachePartFile.delete().catchError((_) => cachePartFile);
              }
            }
          } catch (_) {}
        }
        if (hasSubscribed && responseSubscription != null) {
          await responseSubscription!.cancel().catchError((_) {});
        } else if (!hasSubscribed) {
          await resp.drain<void>().catchError((_) {});
        }
      },
    );

    return StreamAudioResponse(
      sourceLength: sourceLength,
      contentLength: resp.contentLength >= 0 ? resp.contentLength : null,
      offset: start,
      stream: responseController.stream,
      contentType: type,
    );
  }
}

class YoutubeService {
  final YtDlpService _ytdlp = YtDlpService();
  final LibraryDatabaseService _db = LibraryDatabaseService();

  void dispose() {
    _ytdlp.dispose();
  }

  bool get isYoutube => true;
  bool get isConfigured => true;
  dynamic get config => null;

  Future<void> configure(dynamic config) async {}

  static final Map<String, String> _resolvedVideoIdCache = {};

  /// Pre-resolves and warms up stream URLs for the first [count] non-local songs in a list
  /// (Album, Playlist, Home) so tapping any track starts nearly instantaneously.
  void warmUpSongList(Iterable<Song> songs, {int count = 4}) {
    final batchIds = <String>[];
    int warmed = 0;
    for (final s in songs) {
      if (s.isLocal) continue;
      final cleanId = s.id.replaceFirst('ytmusic://', '').replaceFirst('yt_', '').trim();
      if (RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(cleanId)) {
        batchIds.add(cleanId);
        if (warmed < count) {
          _ytdlp.warmUpStreamCache(cleanId);
        }
      } else if (warmed < count) {
        unawaited(resolveVideoIdForSong(s).then((id) {
          if (id.isNotEmpty && RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(id)) {
            _ytdlp.warmUpStreamCache(id);
          }
        }).catchError((_) {}));
      }
      warmed++;
      if (batchIds.length >= 6 && warmed >= count) break;
    }
    if (batchIds.isNotEmpty) {
      _ytdlp.prewarmCloudBatch(batchIds);
    }
  }

  /// Public helper to resolve a valid 11-char YouTube video ID for any track (including Deezer dz_...)
  Future<String> resolveVideoIdForSong(Song song) => _resolvePlayableVideoId(song);

  Future<String> _resolvePlayableVideoId(Song song) async {
    final cleanId = song.id.replaceFirst('ytmusic://', '').replaceFirst('yt_', '');
    if (RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(cleanId)) {
      return cleanId;
    }

    if (_resolvedVideoIdCache.containsKey(song.id)) {
      return _resolvedVideoIdCache[song.id]!;
    }

    // Check persistent SQLite database first for 0ms lookup
    final dbResolved = await _db.getResolvedVideoId(song.id);
    if (dbResolved != null && dbResolved.isNotEmpty) {
      _resolvedVideoIdCache[song.id] = dbResolved;
      return dbResolved;
    }

    void cacheAndPersist(String id) {
      _resolvedVideoIdCache[song.id] = id;
      unawaited(_db.saveResolvedVideoId(song.id, id));
    }

    try {
      // 1. Clean title and artist to strip suffixes like (Remastered...), [Official Audio], etc.
      String cleanTitle = song.title
          .replaceAll(RegExp(r'\s*[\(\[](?:remaster(?:ed)?|deluxe|version|explicit|radio edit|bonus track|official|audio|video|feat\.?|ft\.?).*?[\)\]]', caseSensitive: false), '')
          .replaceAll(RegExp(r'\s+feat\.?\s+.*', caseSensitive: false), '')
          .replaceAll(RegExp(r'\s+ft\.?\s+.*', caseSensitive: false), '')
          .replaceAll(RegExp(r'\s+-\s+(?:single|ep|album)', caseSensitive: false), '')
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim();
      if (cleanTitle.isEmpty) cleanTitle = song.title;

      String cleanArtist = (song.artist != null && song.artist!.isNotEmpty && song.artist != 'Unknown Artist')
          ? song.artist!.replaceAll(RegExp(r'\s*[\(\[].*?[\)\]]'), '').trim()
          : '';

      final q = cleanArtist.isNotEmpty ? '$cleanTitle $cleanArtist' : cleanTitle;
      if (q.trim().isEmpty) return '';
      bool isOriginalCandidate(Map<String, dynamic> item) {
        final t = _normalize(item['title']?.toString() ?? '');
        final a = _normalize(item['artist']?.toString() ?? '');
        final origTitle = _normalize(song.title);
        const blocked = [
          'cover',
          'karaoke',
          'parodia',
          'parody',
          'instrumental',
          '8d',
          'slowed',
          'nightcore',
          'ai cover',
          'ia cover',
        ];
        for (final b in blocked) {
          if (!origTitle.contains(b) && (t.contains(b) || a.contains(b))) {
            return false;
          }
        }
        return true;
      }

      final dual = await _ytdlp.searchDual(q, limit: 5);
      final musicList = dual['music'] ?? [];
      for (final item in musicList) {
        if (!isOriginalCandidate(item)) continue;
        final id = (item['id'] as String? ?? '').replaceFirst('ytmusic://', '').replaceFirst('yt_', '');
        if (RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(id)) {
          cacheAndPersist(id);
          return id;
        }
      }
      final ytList = dual['youtube'] ?? [];
      for (final item in ytList) {
        if (!isOriginalCandidate(item)) continue;
        final id = (item['id'] as String? ?? '').replaceFirst('ytmusic://', '').replaceFirst('yt_', '');
        if (RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(id)) {
          cacheAndPersist(id);
          return id;
        }
      }

      // If initial search with cleaned query didn't match, fallback to raw query
      final rawQ = (song.artist != null && song.artist!.isNotEmpty)
          ? '${song.title} ${song.artist}'
          : song.title;
      if (rawQ.trim().isNotEmpty && rawQ.trim() != q.trim()) {
        final rawDual = await _ytdlp.searchDual(rawQ, limit: 5);
        for (final list in [rawDual['music'] ?? [], rawDual['youtube'] ?? []]) {
          for (final item in list) {
            final id = (item['id'] as String? ?? '').replaceFirst('ytmusic://', '').replaceFirst('yt_', '');
            if (RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(id)) {
              cacheAndPersist(id);
              return id;
            }
          }
        }
      }

      // If dual search did not match, try standard search fallback
      try {
        final directList = await _ytdlp.search(q, limit: 5);
        for (final item in directList) {
          final id = (item['id'] as String? ?? '').replaceFirst('ytmusic://', '').replaceFirst('yt_', '');
          if (RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(id)) {
            cacheAndPersist(id);
            return id;
          }
        }
      } catch (_) {}
    } catch (e) {
      debugPrint('[YouTube] _resolvePlayableVideoId error for "${song.title}": $e');
    }

    // Never return non-11-character cleanId (e.g. dz_12345), return empty string
    return '';
  }

  Future<AudioSource?> getYoutubeAudioSource(Song song) async {
    // 0. Check permanent offline downloads first (instant 0ms playback offline & online)
    final offlinePath = OfflineService().getLocalPath(song.id);
    if (offlinePath != null && File(offlinePath).existsSync()) {
      debugPrint('[YouTube] ⚡ Playing "${song.title}" (${song.id}) directly from offline downloads: $offlinePath');
      return AudioSource.file(
        offlinePath,
        tag: song.id,
      );
    }

    // 1. Check local audio cache next
    final cached = await AudioCacheService().getCachedSongFile(song.id);
    if (cached != null) {
      debugPrint('[YouTube] ⚡ Playing "${song.title}" (${song.id}) directly from local disk cache: ${cached.path}');
      return AudioSource.file(
        cached.path,
        tag: song.id,
      );
    }

    // 2. FAST PATH: Resolve stream info directly (0ms if cached, ~40-125ms on Cloud hit)
    // and hand the direct CDN URI to the native player (libmpv / ExoPlayer / AVPlayer)
    // instead of proxying every byte through Dart's StreamAudioSource.
    final rawCleanId = song.id.replaceFirst('ytmusic://', '').replaceFirst('yt_', '').trim();
    final isDirectYtId = RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(rawCleanId);
    if (song.isLocal != true) {
      try {
        final streamInfo = isDirectYtId
            ? await _ytdlp.resolveStreamInfo(rawCleanId)
            : await _ytdlp.queryCloudStreamEndpoint(
                song.id,
                title: song.title,
                artist: song.artist,
              );
        if (streamInfo != null && streamInfo.url.isNotEmpty) {
          debugPrint('[YouTube] ⚡ Direct native stream for "${song.title}" (${streamInfo.ext})');
          if (!kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
            return AudioSource.uri(
              Uri.parse(streamInfo.url),
              tag: song.id,
            );
          } else {
            return AudioSource.uri(
              Uri.parse(streamInfo.url),
              headers: streamInfo.headers.isNotEmpty ? streamInfo.headers : null,
              tag: song.id,
            );
          }
        }
      } catch (_) {}
    }

    final videoId = await _resolvePlayableVideoId(song);
    if (videoId.isEmpty || !RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(videoId)) return null;

    // Check offline downloads with resolved videoId
    final offlinePathByVideoId = OfflineService().getLocalPath(videoId);
    if (offlinePathByVideoId != null && File(offlinePathByVideoId).existsSync()) {
      debugPrint('[YouTube] ⚡ Playing "${song.title}" ($videoId) directly from offline downloads: $offlinePathByVideoId');
      return AudioSource.file(
        offlinePathByVideoId,
        tag: song.id,
      );
    }

    // Check again with resolved videoId if song.id was a custom ID
    final cachedByVideoId = await AudioCacheService().getCachedSongFile(videoId);
    if (cachedByVideoId != null) {
      debugPrint('[YouTube] ⚡ Playing "${song.title}" ($videoId) directly from local disk cache: ${cachedByVideoId.path}');
      return AudioSource.file(
        cachedByVideoId.path,
        tag: song.id,
      );
    }

    if (!kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
      // Desktop (Windows, Linux, macOS) uses libmpv via just_audio_media_kit.
      // We MUST NOT pass headers to AudioSource.uri on desktop, because just_audio
      // wraps any AudioSource.uri with headers in an internal Dart 127.0.0.1 HTTP proxy server,
      // which libmpv cannot open on Windows/Linux/macOS, causing playback to hang indefinitely.
      // Passing the stream URL directly to AudioSource.uri without headers allows libmpv's native
      // C++ FFmpeg engine to stream directly from Google CDN with full HTTP range support.
      try {
        var streamInfo = await _ytdlp.resolveStreamInfo(videoId);
        if (streamInfo.url.isNotEmpty) {
          debugPrint('[YouTube] Desktop: streaming directly via libmpv for $videoId');
          return AudioSource.uri(
            Uri.parse(streamInfo.url),
            tag: song.id,
          );
        }
      } catch (e) {
        debugPrint('[YouTube] Desktop stream resolve error for $videoId: $e, trying force refresh...');
        try {
          final streamInfo = await _ytdlp.resolveStreamInfo(videoId, forceRefresh: true);
          if (streamInfo.url.isNotEmpty) {
            return AudioSource.uri(
              Uri.parse(streamInfo.url),
              tag: song.id,
            );
          }
        } catch (_) {}
      }
      // Desktop uses just_audio_media_kit (libmpv), which does NOT support StreamAudioSource.
      // We must NEVER return _YoutubeStreamAudioSource on desktop, as it causes an UnsupportedError.
      return null;
    }
    return buildAudioSource(videoId, originalSongId: song.id);
  }

  Future<YtStreamInfo> resolveStreamInfoAsync(Song song, {bool forceRefresh = false}) async {
    // 0. Fast-path: query Oracle Cloud with song title & artist directly
    if (song.isLocal != true) {
      try {
        final cloud = await _ytdlp.queryCloudStreamEndpoint(
          song.id,
          title: song.title,
          artist: song.artist,
          forceRefresh: forceRefresh,
        );
        if (cloud != null && cloud.url.isNotEmpty) {
          return cloud;
        }
      } catch (_) {}
    }

    final videoId = await _resolvePlayableVideoId(song);
    if (videoId.isEmpty || !RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(videoId)) {
      throw Exception('No playable YouTube video found for "${song.title}" (${song.id})');
    }
    return _ytdlp.resolveStreamInfo(videoId, forceRefresh: forceRefresh);
  }

  Future<String> resolveStreamUrlAsync(Song song) async {
    final videoId = await _resolvePlayableVideoId(song);
    if (videoId.isEmpty || !RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(videoId)) {
      throw Exception('No playable YouTube video found for "${song.title}" (${song.id})');
    }
    return _ytdlp.resolveStreamUrl(videoId);
  }

  Future<ArtistInfo?> getArtistInfo(String id) async => null;

  Future<Artist> getArtist(String id) async => Artist(id: id, name: id);

  Future<void> setRating(String id, int rating) async {}

  String getDownloadUrl(String songId) => getStreamUrl(songId);

  Future<Map<String, dynamic>?> getLyricsBySongId(String songId) async => null;

  Future<Map<String, dynamic>?> getLyrics({String? artist, String? title, int? duration}) async => null;

  // ── Connectivity ──────────────────────────────────────────────────────────

  Future<PingResult> pingWithError() async {
    try {
      final client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
      final req = await client.getUrl(
        Uri.parse('https://music.youtube.com/'),
      );
      req.headers.set('User-Agent', 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36');
      final res = await req.close();
      await res.drain<void>();
      client.close();
      return PingResult(
        success: true,
        serverType: 'YT Stream (yt-dlp)',
        serverVersion: '1.0',
      );
    } catch (_) {
      // Even if the web ping fails or is restricted, allow entering YT Stream mode
      return PingResult(
        success: true,
        serverType: 'YT Stream (yt-dlp)',
        serverVersion: '1.0',
      );
    }
  }

  // ── Cover art & stream ────────────────────────────────────────────────────

  String getCoverArtUrl(String? id, {int size = 800}) {
    if (id == null || id.isEmpty) return '';
    if (id.startsWith('file://') || id.startsWith('/') || (id.length > 2 && id[1] == ':')) {
      return id;
    }
    if (id.startsWith('http://') || id.startsWith('https://')) {
      var url = id;
      // Upgrade Google User Content / YouTube Music album artwork to requested size
      final targetSize = size.clamp(120, 1200);
      url = url.replaceAll(RegExp(r'=(w\d+-h\d+|s\d+)[^/]*'), '=w$targetSize-h$targetSize-c-l90-rj');
      // Ensure we use hqdefault.jpg which is guaranteed to exist on YouTube CDN
      // (sddefault.jpg 404s for many music tracks and video uploads)
      url = url.replaceAll('/sddefault.jpg', '/hqdefault.jpg');
      url = url.replaceAll('/mqdefault.jpg', '/hqdefault.jpg');
      url = url.replaceAll('/default.jpg', '/hqdefault.jpg');
      return url;
    }
    final cleanId = id.replaceFirst('ytmusic://', '').replaceFirst('yt_', '');
    if (RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(cleanId)) {
      return 'https://i.ytimg.com/vi/$cleanId/hqdefault.jpg';
    }
    return '';
  }

  /// Returns a lightweight valid stream URL synchronously.
  String getStreamUrl(String videoId, {int? maxBitRate, String? format}) {
    final cleanId = videoId.replaceFirst('ytmusic://', '').replaceFirst('yt_', '');
    if (RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(cleanId)) {
      return 'https://www.youtube.com/watch?v=$cleanId';
    }
    return '';
  }

  /// Resolves the actual direct audio stream URL via yt-dlp / Python process.
  Future<String> resolveStreamUrl(String videoId) async {
    final cleanId = videoId.replaceFirst('ytmusic://', '');
    return await _ytdlp.resolveStreamUrl(cleanId);
  }

  /// Builds a [StreamAudioSource] that proxies audio through Dart's HttpClient
  /// with standard browser headers to prevent HTTP 403 on ExoPlayer / Media3.
  Future<StreamAudioSource> buildAudioSource(String videoId, {String? originalSongId}) async {
    final cleanId = videoId.replaceFirst('ytmusic://', '').replaceFirst('yt_', '').trim();
    return _YoutubeStreamAudioSource(cleanId, _ytdlp, originalSongId: originalSongId);
  }

  // ── Model mappers ─────────────────────────────────────────────────────────

  Song _mapDictToSong(Map<String, dynamic> d) {
    final id = d['id']?.toString() ?? '';
    final thumb = d['thumbnailUrl']?.toString();
    var artistName = d['artist']?.toString() ?? 'Unknown Artist';
    // Clean up " - Topic" from official artist channels
    if (artistName.endsWith(' - Topic')) {
      artistName = artistName.substring(0, artistName.length - 8).trim();
    }
    final rawDuration = d['duration'];
    final duration = (rawDuration is num)
        ? rawDuration.toInt()
        : (rawDuration != null ? int.tryParse(rawDuration.toString()) : null);

    return Song(
      id: id,
      title: d['title']?.toString() ?? 'Unknown Title',
      artist: artistName,
      album: d['album']?.toString(),
      duration: duration,
      coverArt: (thumb != null && thumb.isNotEmpty) ? thumb : (d['coverArt']?.toString() ?? id),
    );
  }

  // ── Artists / Albums ──────────────────────────────────────────────────────

  Future<List<Artist>> getArtists() async {
    try {
      final songs = await _db.getAllSongs();
      final artistNames = <String>{};
      final artists = <Artist>[];

      for (final s in songs) {
        if (s.artist != null && s.artist!.isNotEmpty && !artistNames.contains(s.artist)) {
          artistNames.add(s.artist!);
          artists.add(Artist(
            id: s.artistId ?? s.artist!,
            name: s.artist!,
            coverArt: s.coverArt,
          ));
        }
      }
      return artists;
    } catch (e) {
      debugPrint('[YouTube] getArtists error: $e');
      return [];
    }
  }

  Future<List<Album>> getAlbumList({
    String type = 'recent',
    int size = 20,
    int offset = 0,
  }) async {
    try {
      final albums = await _db.getAllAlbums();
      final nonLocalAlbums = albums.where((a) => !a.isLocal && !a.id.startsWith('local_')).toList();
      if (nonLocalAlbums.isNotEmpty) {
        return nonLocalAlbums.skip(offset).take(size).toList();
      }

      // If local albums table has no online albums, generate album groupings from saved online songs
      final songs = await _db.getAllSongs();
      final albumMap = <String, Album>{};
      for (final s in songs) {
        if (!s.isLocal && !s.id.startsWith('local_') && s.album != null && s.album!.isNotEmpty && !albumMap.containsKey(s.album)) {
          albumMap[s.album!] = Album(
            id: s.albumId ?? s.album!,
            name: s.album!,
            artist: s.artist,
            coverArt: s.coverArt,
          );
        }
      }
      if (albumMap.isNotEmpty) {
        return albumMap.values.skip(offset).take(size).toList();
      }

      // If no online albums in SQLite, fetch popular albums from YouTube Music Innertube
      final rawAlbums = await _ytdlp.searchYtAlbumsInnertube('top albumes exitos', limit: size);
      if (rawAlbums.isNotEmpty) {
        return rawAlbums.map((a) => Album(
          id: a['id'] as String,
          name: a['title'] as String? ?? 'Álbum',
          artist: a['artist'] as String?,
          year: a['year'] as int?,
          coverArt: a['coverArt'] as String?,
        )).toList();
      }

      return [];
    } catch (e) {
      debugPrint('[YouTube] getAlbumList error: $e');
      return [];
    }
  }

  Future<Album?> getAlbum(String playlistOrAlbumId) async {
    try {
      final songs = await getAlbumSongs(playlistOrAlbumId);
      if (songs.isNotEmpty) {
        final firstSong = songs.first;
        final cleanAlbum = (firstSong.album != null &&
                firstSong.album!.isNotEmpty &&
                firstSong.album != 'Album' &&
                firstSong.album != 'Álbum')
            ? firstSong.album!
            : playlistOrAlbumId;
        return Album(
          id: playlistOrAlbumId,
          name: cleanAlbum,
          artist: firstSong.artist,
          coverArt: firstSong.coverArt ?? playlistOrAlbumId,
          songCount: songs.length,
        );
      }
      return null;
    } catch (e) {
      debugPrint('[YouTube] getAlbum error: $e');
      return null;
    }
  }

  Future<List<Song>> getAlbumSongs(String albumId) async {
    try {
      // Check if it's a playlist or album in SQLite
      final songs = await _db.getAllSongs();
      final matching = songs.where((s) => s.albumId == albumId || s.album == albumId).toList();
      if (matching.isNotEmpty) return matching;

      // Try AlbumResolverService (which handles MPREb_, Deezer, and YTM browse endpoints)
      try {
        final resolved = await AlbumResolverService().resolveAlbum(albumId: albumId);
        if (resolved != null && resolved.songs.isNotEmpty) {
          return resolved.songs;
        }
      } catch (_) {}

      // Otherwise fetch online via yt-dlp
      final videos = await _ytdlp.getPlaylistVideos(albumId);
      return videos.map(_mapDictToSong).toList();
    } catch (e) {
      debugPrint('[YouTube] getAlbumSongs error: $e');
      return [];
    }
  }

  Future<List<Album>> getArtistAlbums(String channelOrArtistId) async {
    try {
      final songs = await _db.getAllSongs();
      final artistSongs = songs.where((s) => s.artistId == channelOrArtistId || s.artist == channelOrArtistId).toList();
      final albumMap = <String, Album>{};
      for (final s in artistSongs) {
        if (s.album != null && s.album!.isNotEmpty && !albumMap.containsKey(s.album)) {
          albumMap[s.album!] = Album(
            id: s.albumId ?? s.album!,
            name: s.album!,
            artist: s.artist,
            coverArt: s.coverArt,
          );
        }
      }
      if (albumMap.isNotEmpty) return albumMap.values.toList();

      // If no local albums, fetch official artist albums from YouTube Music Innertube
      final rawAlbums = await _ytdlp.searchYtAlbumsInnertube(channelOrArtistId, limit: 30);
      if (rawAlbums.isNotEmpty) {
        final cleanTarget = channelOrArtistId.toLowerCase().trim();
        final mapped = rawAlbums.map((a) => Album(
          id: a['id'] as String,
          name: a['title'] as String? ?? 'Álbum',
          artist: a['artist'] as String?,
          year: a['year'] as int?,
          coverArt: a['coverArt'] as String?,
        )).toList();

        // If an artist name was passed, filter to albums actually matching this artist
        if (!channelOrArtistId.startsWith('UC') && !channelOrArtistId.startsWith('FE')) {
          final filtered = mapped.where((alb) {
            final a = alb.artist?.toLowerCase().trim();
            if (a == null || a.isEmpty) return true;
            return a.contains(cleanTarget) || cleanTarget.contains(a);
          }).toList();
          return filtered.isNotEmpty ? filtered : mapped;
        }
        return mapped;
      }

      return [];
    } catch (e) {
      debugPrint('[YouTube] getArtistAlbums error: $e');
      return [];
    }
  }

  // ── Playlists (Locally Saved in SQLite) ───────────────────────────────────

  Future<List<Playlist>> getPlaylists() async {
    try {
      return await _db.getAllPlaylists();
    } catch (e) {
      debugPrint('[YouTube] getPlaylists error: $e');
      return [];
    }
  }

  Future<Playlist> getPlaylist(String id) async {
    try {
      final local = await _db.getPlaylist(id);
      if (local != null) return local;

      // Online YouTube playlist fallback
      final items = await _ytdlp.getPlaylistVideos(id);
      final songs = items.map(_mapDictToSong).toList();
      return Playlist(
        id: id,
        name: 'YouTube Playlist',
        songCount: songs.length,
        songs: songs,
      );
    } catch (e) {
      debugPrint('[YouTube] getPlaylist error: $e');
      return Playlist(id: id, name: 'Playlist');
    }
  }

  Future<void> createPlaylist({
    required String name,
    String? comment,
    List<String>? songIds,
  }) async {
    try {
      final newId = const Uuid().v4();
      List<Song>? songs;
      if (songIds != null && songIds.isNotEmpty) {
        songs = await _db.getSongs(songIds);
      }

      final playlist = Playlist(
        id: newId,
        name: name,
        comment: comment,
        owner: 'Local',
        songCount: songs?.length ?? songIds?.length ?? 0,
        created: DateTime.now(),
        changed: DateTime.now(),
        coverArt: songs?.isNotEmpty == true ? songs!.first.coverArt : null,
        songs: songs,
      );

      await _db.insertOrUpdatePlaylist(playlist);
      debugPrint('[YouTube] Created local playlist: $name (id: $newId)');
    } catch (e) {
      debugPrint('[YouTube] createPlaylist error: $e');
      rethrow;
    }
  }

  Future<void> updatePlaylist({
    required String playlistId,
    String? name,
    String? comment,
    List<String>? songIdsToAdd,
    List<int>? songIndexesToRemove,
  }) async {
    try {
      final existing = await _db.getPlaylist(playlistId);
      if (existing == null) {
        throw Exception('Playlist $playlistId not found in local library');
      }

      final currentSongs = List<Song>.from(existing.songs ?? []);

      // Remove songs by index if specified (descending order)
      if (songIndexesToRemove != null && songIndexesToRemove.isNotEmpty) {
        final sortedIndices = List<int>.from(songIndexesToRemove)..sort((a, b) => b.compareTo(a));
        for (final idx in sortedIndices) {
          if (idx >= 0 && idx < currentSongs.length) {
            currentSongs.removeAt(idx);
          }
        }
      }

      // Add songs if specified
      if (songIdsToAdd != null && songIdsToAdd.isNotEmpty) {
        for (final sid in songIdsToAdd) {
          final s = await _db.getSong(sid);
          if (s != null) {
            currentSongs.add(s);
          } else {
            // Fetch info online if not already in DB
            final info = await _ytdlp.getVideoInfo(sid);
            final newSong = info != null
                ? _mapDictToSong(info)
                : Song(id: sid, title: 'YouTube Track');
            await _db.insertOrUpdateSong(newSong);
            currentSongs.add(newSong);
          }
        }
      }

      final updated = existing.copyWith(
        name: name ?? existing.name,
        comment: comment ?? existing.comment,
        changed: DateTime.now(),
        songCount: currentSongs.length,
        coverArt: currentSongs.isNotEmpty ? currentSongs.first.coverArt : existing.coverArt,
        songs: currentSongs,
      );

      await _db.insertOrUpdatePlaylist(updated);
      debugPrint('[YouTube] Updated local playlist $playlistId (now ${currentSongs.length} songs)');
    } catch (e) {
      debugPrint('[YouTube] updatePlaylist error: $e');
      rethrow;
    }
  }

  Future<void> deletePlaylist(String id) async {
    try {
      await _db.deletePlaylist(id);
      debugPrint('[YouTube] Deleted local playlist: $id');
    } catch (e) {
      debugPrint('[YouTube] deletePlaylist error: $e');
      rethrow;
    }
  }

  // ── Search ────────────────────────────────────────────────────────────────

  static final RegExp _reA = RegExp(r'[áàäâ]');
  static final RegExp _reE = RegExp(r'[éèëê]');
  static final RegExp _reI = RegExp(r'[íìïî]');
  static final RegExp _reO = RegExp(r'[óòöô]');
  static final RegExp _reU = RegExp(r'[úùüû]');
  static final RegExp _reN = RegExp(r'[ñ]');
  static final RegExp _reNonWord = RegExp(r'[^\w\s]');
  static final RegExp _reSpaces = RegExp(r'\s+');
  static final RegExp _reParensTags = RegExp(r'\((official|video|audio|lyrics|letra|videoclip|hd|4k|visualizer|en vivo|live)[^)]*\)', caseSensitive: false);
  static final RegExp _reBracketsTags = RegExp(r'\[(official|video|audio|lyrics|letra|videoclip|hd|4k|visualizer|en vivo|live)[^\]]*\]', caseSensitive: false);
  static final RegExp _reFeatTags = RegExp(r'(\bft\.?|\bfeat\.?).*$', caseSensitive: false);

  static String _normalize(String input) {
    var s = input.toLowerCase().trim();
    s = s
        .replaceAll(_reA, 'a')
        .replaceAll(_reE, 'e')
        .replaceAll(_reI, 'i')
        .replaceAll(_reO, 'o')
        .replaceAll(_reU, 'u')
        .replaceAll(_reN, 'n');
    s = s.replaceAll(_reNonWord, ' ');
    return s.replaceAll(_reSpaces, ' ').trim();
  }

  // Tracks IDs confirmed to come from official YouTube Music Innertube catalog
  static final Set<String> _officialYtmIds = {};

  static void _recordOfficialYtmIds(Iterable<Song> songs) {
    if (_officialYtmIds.length > 2000) {
      _officialYtmIds.clear();
    }
    for (final s in songs) {
      if (s.id.isNotEmpty) _officialYtmIds.add(s.id);
    }
  }

  static String _stripTitleTags(String title) {
    return _normalize(
      title
          .replaceAll(_reParensTags, '')
          .replaceAll(_reBracketsTags, '')
          .replaceAll(_reFeatTags, ''),
    );
  }

  static String _songFingerprint(Song song) {
    final cleanTitle = _stripTitleTags(song.title);
    final cleanArtist = _normalize(song.artist ?? '');
    return '$cleanTitle::$cleanArtist';
  }

  /// Lightweight Damerau/Levenshtein distance check for typo-tolerant search scoring.
  static bool _isFuzzyWordMatch(String queryWord, String targetWord) {
    if (queryWord == targetWord) return true;
    if (queryWord.length < 4 || targetWord.length < 4) return false;
    if (targetWord.startsWith(queryWord) || queryWord.startsWith(targetWord)) return true;
    final maxDist = queryWord.length >= 7 ? 2 : 1;
    if ((queryWord.length - targetWord.length).abs() > maxDist) return false;

    final m = queryWord.length;
    final n = targetWord.length;
    var prev = List<int>.generate(n + 1, (j) => j);
    var curr = List<int>.filled(n + 1, 0);
    for (int i = 1; i <= m; i++) {
      curr[0] = i;
      int rowMin = curr[0];
      for (int j = 1; j <= n; j++) {
        final cost = queryWord.codeUnitAt(i - 1) == targetWord.codeUnitAt(j - 1) ? 0 : 1;
        final del = prev[j] + 1;
        final ins = curr[j - 1] + 1;
        final sub = prev[j - 1] + cost;
        final val = del < ins ? (del < sub ? del : sub) : (ins < sub ? ins : sub);
        curr[j] = val;
        if (val < rowMin) rowMin = val;
      }
      if (rowMin > maxDist) return false;
      final tmp = prev;
      prev = curr;
      curr = tmp;
    }
    return prev[n] <= maxDist;
  }

  static const Map<String, List<String>> genreSynonyms = {
    'reggaeton': ['reggaeton', 'regueton', 'urbano', 'dembow', 'perreo', 'latino', 'mambo'],
    'trap': ['trap', 'drill', 'trap latino', 'latin trap'],
    'rap': ['rap', 'hip hop', 'hiphop', 'boom bap', 'freestyle', 'cypher'],
    'rock': ['rock', 'hard rock', 'grunge', 'punk', 'metal', 'heavy metal', 'rock en espanol', 'rock en español'],
    'pop': ['pop', 'electropop', 'dance pop', 'synthpop', 'kpop', 'k-pop'],
    'salsa': ['salsa', 'timba', 'guaguanco', 'son cubano'],
    'bachata': ['bachata', 'amargue'],
    'cumbia': ['cumbia', 'cumbion', 'cumbia villera', 'cumbia sonidera'],
    'vallenato': ['vallenato', 'acordeon'],
    'regional': ['corridos', 'corrido', 'corridos tumbados', 'regional mexicano', 'banda', 'norteno', 'norteño', 'ranchera'],
    'electronica': ['electronica', 'electronic', 'edm', 'house', 'techno', 'tech house', 'phonk', 'trance', 'darksynth', 'synthwave'],
    'lofi': ['lofi', 'lo-fi', 'chillhop', 'ambient', 'chill'],
    'rnb': ['r&b', 'rnb', 'soul', 'blues'],
    'indie': ['indie', 'indie rock', 'indie pop', 'shoegaze'],
    'jazz': ['jazz', 'bossa nova', 'bossa'],
    'balada': ['balada', 'baladas', 'acustico', 'acústico', 'bolero', 'romantica'],
  };

  static String? detectGenreInQuery(String query) {
    final q = _normalize(query);
    for (final entry in genreSynonyms.entries) {
      for (final syn in entry.value) {
        final synNorm = _normalize(syn);
        if (q == synNorm || q.startsWith('$synNorm ') || q.endsWith(' $synNorm') || q.contains(' $synNorm ')) {
          return entry.key;
        }
      }
    }
    return null;
  }

  static int scoreArtistRelevance(Artist artist, String query) {
    int score = 0;
    final q = _normalize(query);
    final name = _normalize(artist.name);
    if (name.isEmpty || q.isEmpty) return 0;

    if (name == q) {
      score += 1000;
    } else if (name.startsWith(q)) {
      score += 750;
    } else if (q.startsWith(name)) {
      score += 650;
    } else if (name.contains(q)) {
      score += 450;
    } else if (q.contains(name)) {
      score += 400;
    }

    final topArtists = RecommendationService().getTopArtists(10);
    if (topArtists.any((a) => _normalize(a) == name)) {
      score += 120;
    }
    return score;
  }

  static int scoreAlbumRelevance(Album album, String query) {
    int score = 0;
    final q = _normalize(query);
    final name = _normalize(album.name);
    final artist = _normalize(album.artist ?? '');
    if (name.isEmpty || q.isEmpty) return 0;

    if (name == q) {
      score += 1000;
    } else if (name.startsWith(q)) {
      score += 750;
    } else if (name.contains(q)) {
      score += 450;
    } else if (q.contains(name)) {
      score += 400;
    }

    if (artist == q) {
      score += 500;
    } else if (q.contains(artist)) {
      score += 350;
    }
    return score;
  }

  /// Calculates multidimensional relevance score connecting Song Name, Artist/Singer, Album, and Musical Genre.
  int scoreSongRelevance(Song song, String query, {int originalIndex = 0}) {
    int score = 0;
    final qClean = _normalize(query);
    if (qClean.isEmpty) return 0;

    final titleClean = _normalize(song.title);
    final titleCore = _stripTitleTags(song.title);
    final artistClean = _normalize(song.artist ?? '');
    final albumClean = _normalize(song.album ?? '');
    final genreClean = _normalize(song.genre ?? '');
    final combinedClean = '$titleClean $artistClean';
    final combinedWords = combinedClean.split(' ').where((w) => w.length > 1).toList();

    const stopWords = {'de', 'del', 'la', 'el', 'los', 'las', 'by', 'cancion', 'tema', 'musica', 'song', 'music'};
    final qWordsAll = qClean.split(' ').where((w) => w.length > 1).toList();
    final qIntentWords = qWordsAll.where((w) => !stopWords.contains(w)).toList();
    final qWords = qIntentWords.isNotEmpty ? qIntentWords : qWordsAll;
    final qIntentClean = qWords.join(' ');

    final bool isOfficialYtm = _officialYtmIds.contains(song.id) || song.isLocal;

    // 0. FUENTE OFICIAL: Canción del catálogo oficial de YouTube Music (o biblioteca local)
    if (isOfficialYtm) {
      score += 750;
    }

    // 1. GÉNERO MUSICAL: Detectar y relacionar el género buscado
    final detectedGenre = detectGenreInQuery(query);
    if (detectedGenre != null) {
      final syns = genreSynonyms[detectedGenre] ?? [detectedGenre];
      bool matchGenre = false;
      for (final syn in syns) {
        final sn = _normalize(syn);
        if (genreClean.contains(sn) || titleClean.contains(sn) || albumClean.contains(sn) || artistClean.contains(sn)) {
          matchGenre = true;
          break;
        }
      }
      if (matchGenre) {
        score += 360; // Gran impulso para canciones que encajan con el género pedido
      }
    }

    // 2. CANTANTE / ARTISTA: Relacionar y priorizar si el usuario busca por nombre de cantante
    if (artistClean.isNotEmpty) {
      if (artistClean == qClean || artistClean == qIntentClean) {
        score += 550; // La búsqueda es exactamente este cantante
      } else if ((qClean.contains(artistClean) || qIntentClean.contains(artistClean)) && artistClean.length >= 3) {
        score += 450; // La búsqueda incluye a este cantante

        // Cross-match: ¿El resto de la búsqueda coincide con el nombre de la canción?
        final remainder = _normalize(qIntentClean.replaceAll(artistClean, ''));
        if (remainder.isNotEmpty) {
          if (titleCore == remainder || titleClean == remainder) {
            score += 650; // COINCIDENCIA PERFECTA: Cantante + Canción (ej. "feid luna" -> Luna de Feid)
          } else if (titleCore.startsWith(remainder) || remainder.startsWith(titleCore)) {
            score += 450;
          } else if (titleCore.contains(remainder) || titleClean.contains(remainder)) {
            score += 300;
          }
        }
      } else if (artistClean.contains(qIntentClean) && qIntentClean.length >= 3) {
        score += 380;
      } else {
        // Coincidencia por palabras del artista
        final aWords = artistClean.split(' ').where((w) => w.length > 2).toList();
        if (aWords.isNotEmpty && aWords.every((w) => qIntentClean.contains(w))) {
          score += 340;
        }
      }
    }

    // 3. ÁLBUM: Relacionar canciones que pertenecen al álbum buscado
    if (albumClean.isNotEmpty && albumClean != 'album' && albumClean != 'álbum' && albumClean != 'single') {
      if (albumClean == qClean || albumClean == qIntentClean) {
        score += 460; // Canción que pertenece exactamente al álbum buscado (ej. "Un Verano Sin Ti")
      } else if (qIntentClean.contains(albumClean) && albumClean.length >= 4) {
        score += 360;
      } else if (albumClean.contains(qIntentClean) && qIntentClean.length >= 4) {
        score += 260;
      }
    }

    // 4. NOMBRE DE CANCIÓN
    if (titleCore == qClean || titleCore == qIntentClean || titleClean == qClean) {
      score += 520; // Búsqueda exacta del título de la canción
    } else if (titleCore.startsWith(qIntentClean) || titleClean.startsWith(qClean)) {
      score += 340;
    } else if (qIntentClean.startsWith(titleCore) && titleCore.length >= 3) {
      score += 280;
    } else if (titleCore.contains(qIntentClean) || titleClean.contains(qClean)) {
      score += 220;
    }

    // 5. Coincidencia token por token (con tolerancia a errores de tipeo) en Title + Artist + Album
    if (qWords.isNotEmpty) {
      double matchedTokens = 0;
      for (final w in qWords) {
        if (combinedClean.contains(w) || albumClean.contains(w) || genreClean.contains(w)) {
          matchedTokens += 1.0;
        } else if (combinedWords.any((cw) => _isFuzzyWordMatch(w, cw))) {
          matchedTokens += 0.85;
        }
      }
      final ratio = matchedTokens / qWords.length;
      if (ratio >= 0.95) {
        score += 320;
      } else if (ratio >= 0.65) {
        score += 170;
      }
    }

    // 6. Bonus por ranking original de streaming / popularidad
    if (originalIndex >= 0 && originalIndex < 30) {
      score += (30 - originalIndex) * 4;
    }

    // 7. CANCIÓN ORIGINAL: Canal oficial de artista / Audio oficial / Topic / Álbum de estudio
    final bool isTopicOrOfficialArtist = artistClean.contains('topic') ||
        artistClean.contains('official') ||
        artistClean.contains('vevo');
    if (isTopicOrOfficialArtist) {
      score += 450;
    }

    final bool hasOfficialTag = titleClean.contains('official audio') ||
        titleClean.contains('audio oficial') ||
        titleClean.contains('official video') ||
        titleClean.contains('video oficial') ||
        titleClean.contains('official music video');
    if (hasOfficialTag) {
      if (isOfficialYtm || isTopicOrOfficialArtist) {
        score += 250;
      } else {
        // Canales de resubidas falsas suelen poner "(Official Audio)" en el título
        score -= 150;
      }
    }

    // Álbum de estudio oficial
    if (albumClean.isNotEmpty &&
        albumClean != 'album' &&
        albumClean != 'álbum' &&
        albumClean != 'single') {
      score += 300;
    }

    // Título limpio de estudio (canciones originales no tienen etiquetas parasitarias en el título)
    if (!song.title.contains('(') && !song.title.contains('[')) {
      score += 250;
    }

    // 8. Penalizaciones contundentes a grabaciones no oficiales, parodias, covers, karaoke, loops y remixes no pedidos
    // A. Covers, tributos, tutoriales, reacciones
    const severePenalties = [
      'cover',
      'tributo',
      'tribute',
      'parodia',
      'parody',
      'tutorial',
      'como tocar',
      'guitar lesson',
      'piano tutorial',
      'clase',
      'reaccion',
      'reaction',
      'review',
      '10 hours',
      '1 hour',
    ];
    for (final p in severePenalties) {
      if (!qClean.contains(p)) {
        if (titleClean.contains(p)) score -= 900;
        if (artistClean.contains(p)) score -= 900;
      }
    }

    // B. Karaoke, instrumentales, pistas, playback
    const karaokePenalties = [
      'karaoke',
      'instrumental',
      'pista',
      'backing track',
      'play along',
      'sin voz',
      'playback',
      'acapella',
      'a capella',
    ];
    for (final p in karaokePenalties) {
      if (!qClean.contains(p)) {
        if (titleClean.contains(p)) score -= 850;
        if (artistClean.contains(p)) score -= 850;
      }
    }

    // C. Remixes, edits, sped up, bass boosted, mezclas
    const remixPenalties = [
      'remix',
      'vip mix',
      'club mix',
      'extended mix',
      'dub mix',
      'rework',
      'slowed',
      'reverb',
      'sped up',
      'speed up',
      'nightcore',
      'bass boosted',
      '8d audio',
      '8d',
      'mashup',
      'amv',
      'edit audio',
      'tiktok',
      'tik tok',
      'enganchado',
      'dj set',
      'mega mix',
    ];
    for (final p in remixPenalties) {
      if (!qClean.contains(p)) {
        if (titleClean.contains(p)) score -= 650;
        if (artistClean.contains(p)) score -= 650;
      }
    }

    // D. En vivo / Concierto / Live (cuando no se busca en vivo)
    const livePenalties = [
      'en vivo',
      'live',
      'live at',
      'live from',
      'concierto',
      'en directo',
      'acustico',
      'acústico',
      'unplugged',
      'sesion',
      'session',
    ];
    for (final p in livePenalties) {
      if (!qClean.contains(p)) {
        if (titleClean.contains(p)) score -= 550;
        if (artistClean.contains(p)) score -= 550;
      }
    }

    // E. Videos con letra de fans o canales de resubidas falsas (suelen tener audio degradado o no ser originales)
    const lyricPenalties = [
      'video con letra',
      'con letra',
      'lyrics',
      'lyric video',
      'subtitulado',
      'subtitulada',
      'sub español',
      'sub espanol',
      'ai cover',
      'ia cover',
      'fan made',
      'full album',
    ];
    for (final p in lyricPenalties) {
      if (!qClean.contains(p)) {
        if (titleClean.contains(p)) score -= 450;
        if (artistClean.contains(p)) score -= 450;
      }
    }

    // F. Canales genéricos de YouTube que resuben canciones (si no es pista oficial de YTM)
    if (!isOfficialYtm && !isTopicOrOfficialArtist) {
      const fakeChannelPenalties = [
        'letra',
        'letras',
        'lyrics',
        'channel',
        'music tv',
        'top hits',
        'exitos',
        'musica',
      ];
      for (final p in fakeChannelPenalties) {
        if (!qClean.contains(p) && artistClean.contains(p)) {
          score -= 400;
        }
      }
    }

    // 9. Duración normal de estudio (entre 1:30 y 7:00 minutos)
    if (song.duration != null && song.duration! > 0) {
      if (song.duration! < 50 || song.duration! > 720) {
        score -= 250;
      } else if (song.duration! >= 90 && song.duration! <= 360) {
        score += 80;
      }
    }

    // 10. Adaptación personalizada según gustos, artistas escuchados y búsquedas previas
    score += RecommendationService()
        .getPersonalizationBoost(
          title: song.title,
          artist: song.artist,
          genre: song.genre,
        )
        .round();

    return score;
  }

  // In-memory LRU search cache for instant (0ms) response on repeated / typing queries
  final Map<String, SearchResult> _searchResultCache = {};

  // ── Search ────────────────────────────────────────────────────────────────

  Future<SearchResult> search(
    String query, {
    int artistCount = 30,
    int albumCount = 30,
    int songCount = 100,
  }) async {
    final cleanQuery = query.trim().toLowerCase();
    if (_searchResultCache.containsKey(cleanQuery)) {
      return _searchResultCache[cleanQuery]!;
    }

    try {
      // 1. Concurrently query songs, official albums, and official artists via YouTube Music Innertube
      final futures = await Future.wait([
        _ytdlp.searchDual(query, limit: songCount),
        _ytdlp.searchYtAlbumsInnertube(query, limit: albumCount),
        _ytdlp.searchYtArtistsInnertube(query, limit: artistCount),
      ]);

      final dualResults = futures[0] as Map<String, List<Map<String, dynamic>>>;
      final rawAlbums = futures[1] as List<Map<String, dynamic>>;
      final rawArtists = futures[2] as List<Map<String, dynamic>>;

      final musicSongs = (dualResults['music'] ?? []).map(_mapDictToSong).toList();
      final youtubeVideos = (dualResults['youtube'] ?? []).map(_mapDictToSong).toList();
      _recordOfficialYtmIds(musicSongs);

      // 2. Query local matching songs
      final localSongs = await _db.searchSongs(query, limit: songCount);

      // 3. Intelligently merge and deduplicate YouTube Music, YouTube Video, and local songs
      final candidateSongs = <Song>[];
      final seenIds = <String>{};
      final seenFingerprints = <String>{};
      final seenTitleKeys = <String>{};

      // Local matches added first to check
      for (final ls in localSongs) {
        if (seenIds.add(ls.id)) {
          final fp = _songFingerprint(ls);
          if (fp.isNotEmpty) seenFingerprints.add(fp);
          final tk = _stripTitleTags(ls.title);
          if (tk.isNotEmpty) seenTitleKeys.add(tk);
          candidateSongs.add(ls);
        }
      }

      // Add ALL YouTube Music official tracks FIRST so they claim fingerprints and top slots
      for (final s in musicSongs) {
        final fp = _songFingerprint(s);
        if (seenIds.add(s.id) && (fp.isEmpty || seenFingerprints.add(fp))) {
          final tk = _stripTitleTags(s.title);
          if (tk.isNotEmpty) seenTitleKeys.add(tk);
          candidateSongs.add(s);
        }
      }

      // Supplement with general YouTube results when official YouTube Music
      // returned fewer than 30 unique tracks, deduplicating by title key as well
      // so random reupload channels don't slip through with a different channel name.
      if (candidateSongs.length < 30) {
        for (final s in youtubeVideos) {
          final fp = _songFingerprint(s);
          final tk = _stripTitleTags(s.title);
          if (tk.isNotEmpty && seenTitleKeys.contains(tk)) continue;
          if (seenIds.add(s.id) && (fp.isEmpty || seenFingerprints.add(fp))) {
            if (tk.isNotEmpty) seenTitleKeys.add(tk);
            candidateSongs.add(s);
          }
        }
      }

      // 4. Process official YouTube Music artists and albums
      final artists = <Artist>[];
      final albums = <Album>[];
      final seenArtists = <String>{};
      final seenAlbums = <String>{};

      for (final art in rawArtists) {
        final name = art['name'] as String? ?? '';
        final id = art['id'] as String? ?? name;
        if (name.isNotEmpty && !seenArtists.contains(name.toLowerCase())) {
          seenArtists.add(name.toLowerCase());
          artists.add(Artist(
            id: id,
            name: name,
            coverArt: art['coverArt'] as String?,
            artistImageUrl: art['artistImageUrl'] as String?,
          ));
        }
      }

      for (final alb in rawAlbums) {
        final title = alb['title']?.toString() ?? '';
        final id = alb['id']?.toString() ?? title;
        final rawYear = alb['year'];
        final year = (rawYear is num)
            ? rawYear.toInt()
            : (rawYear != null ? int.tryParse(rawYear.toString()) : null);
        if (title.isNotEmpty && !seenAlbums.contains(title.toLowerCase())) {
          seenAlbums.add(title.toLowerCase());
          albums.add(Album(
            id: id,
            name: title,
            artist: alb['artist']?.toString(),
            year: year,
            coverArt: alb['coverArt']?.toString(),
          ));
        }
      }

      // 5. Supplement with any additional unique artists and albums ONLY from local & official YouTube Music songs
      // (never from general YouTube video uploads, which pollute Artists with channel names).
      for (final s in [...localSongs, ...musicSongs]) {
        final artistName = s.artist?.trim();
        if (artistName != null &&
            artistName.isNotEmpty &&
            !seenArtists.contains(artistName.toLowerCase()) &&
            !artistName.toLowerCase().endsWith('vevo') &&
            !artistName.toLowerCase().contains('topic')) {
          seenArtists.add(artistName.toLowerCase());
          artists.add(Artist(
            id: s.artistId ?? artistName,
            name: artistName,
            coverArt: s.coverArt,
          ));
        }
        final albumName = s.album?.trim();
        if (albumName != null &&
            albumName.isNotEmpty &&
            !seenAlbums.contains(albumName.toLowerCase()) &&
            albumName.toLowerCase() != 'album' &&
            albumName.toLowerCase() != 'álbum') {
          seenAlbums.add(albumName.toLowerCase());
          albums.add(Album(
            id: s.albumId ?? albumName,
            name: albumName,
            artist: s.artist,
            coverArt: s.coverArt,
          ));
        }
      }

      // 6. Rank candidate songs by comprehensive relevance score
      final songScoreMap = <String, int>{};
      for (int i = 0; i < candidateSongs.length; i++) {
        final s = candidateSongs[i];
        songScoreMap[s.id] = scoreSongRelevance(s, query, originalIndex: i);
      }

      candidateSongs.sort((a, b) {
        final scoreA = songScoreMap[a.id] ?? 0;
        final scoreB = songScoreMap[b.id] ?? 0;
        return scoreB.compareTo(scoreA);
      });

      // Prioritize artists and albums by relevance to user query
      artists.sort((a, b) => scoreArtistRelevance(b, query).compareTo(scoreArtistRelevance(a, query)));
      albums.sort((a, b) => scoreAlbumRelevance(b, query).compareTo(scoreAlbumRelevance(a, query)));

      final filteredCandidates = _filterOriginalTracks(candidateSongs, query: query);
      final finalSongs = filteredCandidates.take(songCount).toList();
      if (finalSongs.isNotEmpty) {
        _ytdlp.prewarmCloudBatch(finalSongs.take(6).map((s) => s.id).toList());
      }

      final res = SearchResult(
        artists: artists.take(artistCount).toList(),
        albums: albums.take(albumCount).toList(),
        songs: finalSongs,
        youtubeVideos: finalSongs,
      );

      if (cleanQuery.isNotEmpty && finalSongs.isNotEmpty) {
        if (_searchResultCache.length > 80) {
          _searchResultCache.remove(_searchResultCache.keys.first);
        }
        _searchResultCache[cleanQuery] = res;
      }

      return res;
    } catch (e) {
      debugPrint('[YouTube] search error: $e');
      return SearchResult(artists: [], albums: [], songs: []);
    }
  }

  static const List<String> _nonOriginalWholeWords = [
    'cover',
    'tributo',
    'tribute',
    'parodia',
    'parody',
    'karaoke',
    'instrumental',
    'pista',
    'backing track',
    'sin voz',
    'playback',
    'acapella',
    'a capella',
    'slowed',
    'reverb',
    'sped up',
    'speed up',
    'nightcore',
    'bass boosted',
    '8d audio',
    '8d',
    'mashup',
    'amv',
    'edit audio',
    'tiktok',
    'tik tok',
    'enganchado',
    'dj set',
    'mega mix',
    'en vivo',
    'concierto',
    'en directo',
    'unplugged',
    'live at',
    'live from',
    'live session',
    'lyric video',
    'video con letra',
    'con letra',
    'ai cover',
    'ia cover',
    'fan made',
    'tutorial',
    'reaccion',
    'reaction',
    '10 hours',
    '1 hour',
    'full album',
  ];

  static const List<String> _nonOriginalPrefixes = [
    'subtitulad',
  ];

  /// Returns true if [song] looks like an original studio track rather than a
  /// cover, karaoke, live recording, slowed/reverb, lyric video, or long mix,
  /// unless [query] explicitly requests that variant.
  static bool isOriginalTrack(Song song, {String query = ''}) {
    final normQuery = _normalize(query);
    final normTitle = _normalize(song.title);
    final normArtist = _normalize(song.artist ?? '');
    final combined = '$normTitle $normArtist';

    for (final kw in _nonOriginalWholeWords) {
      if (normQuery.contains(kw)) continue;
      if (RegExp(r'\b' + RegExp.escape(kw) + r'\b').hasMatch(combined)) {
        return false;
      }
    }

    for (final prefix in _nonOriginalPrefixes) {
      if (normQuery.contains(prefix)) continue;
      if (RegExp(r'\b' + RegExp.escape(prefix)).hasMatch(combined)) {
        return false;
      }
    }

    final duration = song.duration;
    if (duration != null && duration > 0) {
      final allowsLongMix = normQuery.contains('1 hour') ||
          normQuery.contains('10 hours') ||
          normQuery.contains('full album') ||
          normQuery.contains('dj set') ||
          normQuery.contains('mega mix') ||
          normQuery.contains('enganchado');
      if (duration < 45 || (!allowsLongMix && duration > 720)) {
        return false;
      }
    }

    return true;
  }

  static List<Song> _filterOriginalTracks(List<Song> songs, {String query = ''}) {
    final original = songs.where((s) => isOriginalTrack(s, query: query)).toList();
    return original.isNotEmpty ? original : songs;
  }

  // ── Random / Trending songs ───────────────────────────────────────────────

  Future<List<Song>> getRandomSongs({int size = 20, String? genre}) async {
    try {
      String query;
      if (genre != null && genre.isNotEmpty) {
        query = '$genre canciones exitos';
      } else {
        final topArtists = RecommendationService().getTopArtists(3);
        if (topArtists.isNotEmpty) {
          query = '${topArtists.first} mix canciones';
        } else {
          query = 'grandes exitos musica latina';
        }
      }
      var rawResults = await _ytdlp.search(query, limit: size);
      if (rawResults.isEmpty && query != 'grandes exitos musica latina') {
        rawResults = await _ytdlp.search('grandes exitos musica latina', limit: size);
      }
      final songs = rawResults.map(_mapDictToSong).toList();
      return _filterOriginalTracks(songs, query: query);
    } catch (e) {
      debugPrint('[YouTube] getRandomSongs error: $e');
      return [];
    }
  }

  // ── Favorites (Saved in SQLite) ───────────────────────────────────────────

  Future<void> star({String? id, String? albumId, String? artistId}) async {
    try {
      if (id != null) {
        await _db.setSongStarred(id, true);
        final existing = await _db.getSong(id);
        if (existing == null) {
          final info = await _ytdlp.getVideoInfo(id);
          if (info != null) {
            await _db.insertOrUpdateSong(_mapDictToSong(info).copyWith(starred: true));
          }
        }
        debugPrint('[YouTube] Starred song $id locally');
      }
      if (albumId != null) {
        await _db.setAlbumStarred(albumId, true);
      }
    } catch (e) {
      debugPrint('[YouTube] star error: $e');
    }
  }

  Future<void> unstar({String? id, String? albumId, String? artistId}) async {
    try {
      if (id != null) {
        await _db.setSongStarred(id, false);
        debugPrint('[YouTube] Unstarred song $id locally');
      }
      if (albumId != null) {
        await _db.setAlbumStarred(albumId, false);
      }
    } catch (e) {
      debugPrint('[YouTube] unstar error: $e');
    }
  }

  Future<void> scrobble(String id, {bool submission = true}) async {
    // Record to local playback history
    debugPrint('[YouTube] Scrobble song $id (submission=$submission)');
  }

  Future<SearchResult> getStarred() async {
    try {
      final songs = await _db.getStarredSongs();
      final albums = await _db.getStarredAlbums();
      return SearchResult(artists: [], albums: albums, songs: songs);
    } catch (e) {
      debugPrint('[YouTube] getStarred error: $e');
      return SearchResult(artists: [], albums: [], songs: []);
    }
  }

  // ── Genres ────────────────────────────────────────────────────────────────

  Future<List<Genre>> getGenres() async {
    return [
      Genre(value: 'Pop', songCount: 50, albumCount: 10),
      Genre(value: 'Rock', songCount: 50, albumCount: 10),
      Genre(value: 'Hip-Hop / Rap', songCount: 50, albumCount: 10),
      Genre(value: 'R&B / Soul', songCount: 50, albumCount: 10),
      Genre(value: 'Electronic / Dance', songCount: 50, albumCount: 10),
      Genre(value: 'Indie / Alternative', songCount: 50, albumCount: 10),
      Genre(value: 'Classical', songCount: 50, albumCount: 10),
      Genre(value: 'Jazz', songCount: 50, albumCount: 10),
      Genre(value: 'Italian / Sanremo', songCount: 50, albumCount: 10),
      Genre(value: 'Acoustic / Lo-Fi', songCount: 50, albumCount: 10),
    ];
  }

  Future<List<Song>> getSongsByGenre(
    String genre, {
    int? size,
    int? count,
    int offset = 0,
  }) async {
    final limit = count ?? size ?? 50;
    try {
      final rawResults = await _ytdlp.search('$genre music hits', limit: limit + offset);
      final songs = _filterOriginalTracks(
        rawResults.map(_mapDictToSong).toList(),
        query: genre,
      );
      return songs.skip(offset).take(limit).toList();
    } catch (e) {
      debugPrint('[YouTube] getSongsByGenre error: $e');
      return [];
    }
  }

  Future<List<Album>> getAlbumsByGenre(
    String genre, {
    int? size,
    int? count,
    int offset = 0,
  }) async =>
      [];

  // ── Related / Top songs ───────────────────────────────────────────────────

  Future<List<Song>> getSimilarSongs(
    String videoId, {
    String? artist,
    String? title,
    String? genre,
    int count = 50,
  }) async {
    try {
      var cleanId = videoId.replaceFirst('ytmusic://', '').replaceFirst('yt_', '').trim();
      if (!RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(cleanId)) {
        final cached = _resolvedVideoIdCache[videoId];
        if (cached != null && RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(cached)) {
          cleanId = cached;
        } else {
          final dbResolved = await _db.getResolvedVideoId(videoId);
          if (dbResolved != null && RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(dbResolved)) {
            cleanId = dbResolved;
          }
        }
      }

      // Detect genre from explicit parameter, or from title/artist keywords
      final effectiveGenre = (genre != null && genre.trim().isNotEmpty)
          ? genre.trim()
          : detectGenreInQuery('${title ?? ''} ${artist ?? ''}');

      final seenTitles = <String>{};
      if (title != null && title.trim().isNotEmpty) {
        final normOrig = SongTitleUtils.normalizeTitle(title);
        if (normOrig.isNotEmpty) seenTitles.add(normOrig);
      }

      bool isGenreCompatible(Song s) {
        if (effectiveGenre == null) return true;
        final targetGenreKey = detectGenreInQuery(effectiveGenre) ?? _normalize(effectiveGenre);
        final songGenreKey = detectGenreInQuery('${s.genre ?? ''} ${s.title} ${s.album ?? ''}');
        // If the candidate explicitly matches a DIFFERENT genre, exclude it
        if (songGenreKey != null && songGenreKey != targetGenreKey) {
          return false;
        }
        return true;
      }

      List<Song> filterSongs(List<Song> raw) {
        return raw.where((s) {
          if (s.id == cleanId || s.id == videoId) return false;
          if (!isOriginalTrack(s, query: title ?? '')) return false;
          if (!isGenreCompatible(s)) return false;
          final norm = SongTitleUtils.normalizeTitle(s.title);
          return norm.isNotEmpty && seenTitles.add(norm);
        }).toList();
      }

      // 1. If a specific genre is active (e.g. Salsa, Vallenato, Reggaeton),
      // anchor recommendations to that genre + artist so playback never drifts to Electronica/Rock.
      if (effectiveGenre != null) {
        final cleanArtist = (artist != null &&
                artist.trim().isNotEmpty &&
                artist != 'Unknown Artist')
            ? artist.trim()
            : '';
        final genreSongsFuture = getSongsByGenre(effectiveGenre, count: count);
        final artistSongsFuture = cleanArtist.isNotEmpty
            ? _ytdlp.search('$cleanArtist $effectiveGenre', limit: (count / 2).ceil())
            : Future.value(<Map<String, dynamic>>[]);
        final radioFuture = RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(cleanId)
            ? _ytdlp.getRadioTracks(cleanId, limit: (count / 2).ceil())
            : Future.value(<Map<String, dynamic>>[]);

        final genreSongs = await genreSongsFuture;
        final artistRaw = await artistSongsFuture;
        final radioRaw = await radioFuture;
        final combined = <Song>[
          ...artistRaw.map(_mapDictToSong),
          ...genreSongs,
          ...radioRaw.map(_mapDictToSong),
        ];
        final filtered = filterSongs(combined);
        if (filtered.isNotEmpty) {
          return filtered.take(count).toList();
        }
      }

      // 2. YouTube Music Radio (RDAMVM) seeded by videoId
      if (RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(cleanId)) {
        final radioRaw = await _ytdlp.getRadioTracks(cleanId, limit: count);
        if (radioRaw.isNotEmpty) {
          final filtered = filterSongs(radioRaw.map(_mapDictToSong).toList());
          if (filtered.isNotEmpty) return filtered;
        }
      }

      // 3. Fallback: Search by artist's top songs (using passed artist first, then getVideoInfo)
      String? artistName = (artist != null &&
              artist.trim().isNotEmpty &&
              artist != 'Unknown Artist')
          ? artist.trim()
          : null;
      if (artistName == null && RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(cleanId)) {
        final info = await _ytdlp.getVideoInfo(cleanId);
        final rawArtist = info?['artist'] ?? info?['uploader'];
        if (rawArtist != null &&
            rawArtist.toString().trim().isNotEmpty &&
            rawArtist != 'Unknown Artist') {
          artistName = rawArtist.toString().trim();
        }
        final infoTitleNorm = SongTitleUtils.normalizeTitle(info?['title']);
        if (infoTitleNorm.isNotEmpty) seenTitles.add(infoTitleNorm);
      }

      final query = artistName != null
          ? '$artistName exitos'
          : (effectiveGenre != null ? '$effectiveGenre exitos' : 'top canciones recomendadas');

      final rawResults = await _ytdlp.search(query, limit: count);
      return filterSongs(rawResults.map(_mapDictToSong).toList());
    } catch (e) {
      debugPrint('[YouTube] getSimilarSongs error: $e');
      return [];
    }
  }

  Future<List<Song>> getArtistTopSongs(
    String channelIdOrArtistName, {
    int count = 50,
  }) async {
    try {
      final isChannelId = channelIdOrArtistName.startsWith('UC') || channelIdOrArtistName.startsWith('FE');
      final query = isChannelId ? channelIdOrArtistName : '$channelIdOrArtistName top songs';
      final rawResults = await _ytdlp.search(query, limit: count);
      final songs = _filterOriginalTracks(
        rawResults.map(_mapDictToSong).toList(),
        query: channelIdOrArtistName,
      );

      if (!isChannelId) {
        final cleanTarget = channelIdOrArtistName.toLowerCase().trim();
        final filtered = songs.where((s) {
          final a = s.artist?.toLowerCase().trim();
          if (a == null || a.isEmpty) return false;
          return a.contains(cleanTarget) || cleanTarget.contains(a);
        }).toList();
        return filtered.isNotEmpty ? filtered : songs;
      }
      return songs;
    } catch (e) {
      debugPrint('[YouTube] getArtistTopSongs error: $e');
      return [];
    }
  }
}
