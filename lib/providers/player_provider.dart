import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show Random, min;

import 'package:audio_session/audio_session.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'package:just_audio/just_audio.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:cached_network_image/cached_network_image.dart';
import '../models/models.dart';
import '../services/youtube_service.dart';
import '../services/offline_service.dart';
import '../services/windows_system_service.dart';
import '../services/recommendation_service.dart';
import '../services/replay_gain_service.dart';
import '../services/auto_dj_service.dart';
import '../services/ytdlp_service.dart';
import '../services/lrclib_service.dart';
import '../services/palette_service.dart';
import '../services/audio_cache_service.dart';

import '../services/storage_service.dart';
import '../services/groovy_api_service.dart';
import '../services/cast_service.dart';
import '../services/upnp_service.dart';
import '../services/audio_handler.dart';

import '../services/transcoding_service.dart';
import '../services/groovy_connect_service.dart';
import '../services/local_media_stream_service.dart';
import '../providers/library_provider.dart';
import 'package:volume_controller/volume_controller.dart';
import '../utils/song_title_utils.dart';

enum RepeatMode { off, all, one }

class PlayerProvider extends ChangeNotifier with WidgetsBindingObserver {
  final YoutubeService _youtubeService;
  late final StorageService _storageService;
  final GroovyAudioHandler _audioHandler;
  // Convenience getter — use this everywhere just_audio is accessed directly.
  AudioPlayer get _audioPlayer => _audioHandler.player;
  final OfflineService _offlineService = OfflineService();
  final WindowsSystemService _windowsService = WindowsSystemService();
  final ReplayGainService _replayGainService = ReplayGainService();
  final AutoDjService _autoDjService = AutoDjService();
  final AudioCacheService _audioCacheService = AudioCacheService();

  final CastService _castService;
  late final UpnpService _upnpService;
  final LocalMediaStreamService _localMediaStreamService = LocalMediaStreamService();

  LibraryProvider? _libraryProvider;
  RecommendationService? _recommendationService;

  List<Song> _queue = [];
  int _currentIndex = -1;
  bool _isPlaying = false;
  bool _isLoading = false;
  bool _shuffleEnabled = false;
  bool _gaplessEnabled = true;
  final List<String> _shuffleHistory = [];
  final List<String> _shuffleForwardHistory = [];

  void _replaceIdInShuffleHistory(String oldId, String newId) {
    if (oldId.isEmpty || newId.isEmpty || oldId == newId) return;
    for (int i = 0; i < _shuffleHistory.length; i++) {
      if (_shuffleHistory[i] == oldId) _shuffleHistory[i] = newId;
    }
    for (int i = 0; i < _shuffleForwardHistory.length; i++) {
      if (_shuffleForwardHistory[i] == oldId) _shuffleForwardHistory[i] = newId;
    }
  }
  List<Song> _playbackHistory = [];
  RepeatMode _repeatMode = RepeatMode.off;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  Song? _currentSong;
  String? _activeAudioSongId;
  double _volume = 1.0;

  /// True only while audio is actually being rendered on a remote device.
  /// Distinct from isConnected: if the user plays a radio station while a
  /// UPnP renderer is connected, the audio is still local, so this stays false.
  bool _isRenderingRemotely = false;
  Timer? _remotePositionTickerTimer;
  Duration _remoteAnchorPosition = Duration.zero;
  DateTime? _remoteAnchorTime;
  int _lastRemoteNotifiedSecond = -1;
  String? _optimisticRemoteSongId;
  DateTime? _optimisticRemoteSongUntil;
  DateTime? _optimisticRemotePlayPauseUntil;
  bool? _optimisticRemotePlayPauseState;
  DateTime? _lastRemoteSeekTime;
  DateTime? _lastRemoteVolumeChangeTime;
  double? _optimisticRemoteVolume;
  Timer? _remoteVolumeDebounceTimer;
  String? _recentlySkippedOldSongId;
  String? _recentlySkippedOldSongTitle;
  DateTime? _recentlySkippedOldSongUntil;
  Timer? _loadingWatchdogTimer;

  String? _resolvedArtworkUrl;
  String? _resolvedArtworkSongId;
  String? get resolvedArtworkSongId => _resolvedArtworkSongId;
  String? get resolvedArtworkUrl {
    if (_currentSong == null || _resolvedArtworkSongId != _currentSong!.id) {
      return null;
    }
    return _resolvedArtworkUrl;
  }

  RadioStation? _currentRadioStation;
  bool _isPlayingRadio = false;

  bool _hasPlayedOnce = false;

  SharedPreferences? _prefs;
  Timer? _persistDebounceTimer;
  Timer? _skipDebounceTimer;
  static const String _keyQueue = 'persistent_queue';
  static const String _keyQueueIndex = 'persistent_queue_index';
  static const String _keyQueueSongId = 'persistent_queue_song_id';
  static const String _keyQueuePosition = 'persistent_queue_position_ms';

  final bool _reactivatingSession = false;
  DateTime? _lastUserPauseTime;
  String? _lastCompletedSongId;
  DateTime? _lastManualSkipTime;
  DateTime? _lastPreviousPressTime;
  static const Duration _skipDebounceDuration = Duration(milliseconds: 120);

  /// Last playback error message, set when a song fails to load after all retries.
  /// Cleared automatically when a new song starts successfully.
  String? _lastPlaybackError;
  String? get lastPlaybackError => _lastPlaybackError;

  /// Optional callback invoked (in addition to notifyListeners) when playback
  /// fails definitively — useful for showing a SnackBar from a widget.
  void Function(String message)? onPlaybackError;

  bool _isDisposed = false;
  bool get isDisposed => _isDisposed;

  @override
  void notifyListeners() {
    if (_isDisposed) return;
    super.notifyListeners();
  }

  Timer? _sleepTimer;
  DateTime? _sleepTimerEnd;
  bool _sleepTimerEndCurrentSong = false;
  bool _sleepTimerFadeOut = false;
  int _sleepTimerFadeDurationSeconds = 30;
  Timer? _sleepTimerFadeTimer;
  Timer? _sleepTimerFadePeriodicTimer;

  Timer? _telemetryTimer;
  DateTime? _optimisticLocalPlayPauseTime;
  bool? _optimisticLocalPlayPauseState;
  bool _togglePending = false; // prevents re-entrant double-tap desync

  void _startTelemetryHeartbeat() {
    _telemetryTimer?.cancel();
    final interval = const Duration(milliseconds: 1500);
    _telemetryTimer = Timer.periodic(interval, (_) {
      if (_isPlaying) {
        _sendTelemetryHeartbeat();
      }
    });
  }

  String? _cachedUserToken;

  void _sendTelemetryHeartbeat({bool? overridePlaying, Song? overrideSong}) {
    final song = overrideSong ?? _currentSong;
    if (song == null) return;
    final isPl = overridePlaying ?? _isPlaying;
    final posMs = _position.inMilliseconds;

    void sendWithToken(String token) {
      GroovyApiService().reportPlaybackState(
        token: token,
        song: song,
        isPlaying: isPl,
        position: _position.inSeconds,
        positionMs: posMs,
        listenDeltaSeconds: isPl ? 2 : 0,
        deviceId: _groovyConnectService?.localDeviceId,
        volume: _volume,
        localIp: _groovyConnectService?.localIp,
        localPort: _groovyConnectService?.httpPort,
      );
    }

    final token = _cachedUserToken ?? _groovyConnectService?.cachedAuthToken;
    if (token != null && token.isNotEmpty) {
      sendWithToken(token);
    } else {
      StorageService().getUserToken().then((tok) {
        if (tok != null && tok.isNotEmpty) {
          _cachedUserToken = tok;
          sendWithToken(tok);
        }
      }).catchError((_) {});
    }
  }

  void sendTelemetryHeartbeatNow({bool? overridePlaying, Song? overrideSong}) {
    _sendTelemetryHeartbeat(
        overridePlaying: overridePlaying, overrideSong: overrideSong);
  }

  final TranscodingService _transcodingService;

  double _playbackSpeed = 1.0;
  double _pitch = 1.0;
  bool _pitchCorrection = true;
  bool _hasRetriedCurrentPlay = false;
  int _consecutiveAutoSkipFailures = 0;
  int _playGeneration = 0;
  int _skipGeneration =
      0; // incremented on every skip to cancel in-flight skips when user skips rapidly
  bool _isTransitioningSong = false;

  PlayerProvider(
    this._youtubeService,
    StorageService storageService,
    this._castService,
    this._upnpService,
    this._audioHandler,
    this._transcodingService,
  ) {
    _storageService = storageService;

    _castService.addListener(_onCastStateChanged);
    _upnpService.addListener(_onUpnpStateChanged);
    _upnpService.onRendererLost = _onUpnpRendererLost;
    _initializePlayer();
    try {
      _initializeAndroidAuto();
    } catch (_) {}
    try {
      _initializeSystemServices();
    } catch (_) {}
    _initializeAutoDj();
    _wireAudioHandlerCallbacks();

    _restoreQueueState();

    // Register app lifecycle observer to save state on iOS when app goes to background
    WidgetsBinding.instance.addObserver(this);
  }

  /// Handle app lifecycle changes - save queue state and handle disconnects
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      debugPrint(
          '[Player] App lifecycle state: $state - saving queue state immediately');
      _saveQueueStateImmediate();
    } else if (state == AppLifecycleState.detached) {
      debugPrint('[Player] App lifecycle state: detached');
      // If controlling remotely, do NOT pause or disconnect the remote playback.
      // Let the remote device continue playing uninterrupted!
      if (!_isRenderingRemotely && _isPlaying) {
        _isPlaying = false;
        _sendTelemetryHeartbeat(overridePlaying: false);
      }
    } else if (state == AppLifecycleState.resumed) {
      if (_groovyConnectService?.isConnected == true) {
        _groovyConnectService?.discover();
      } else if (!_isRenderingRemotely && _audioPlayer.playing) {
        _position = _audioPlayer.position;
        _positionController.add(_position);
        notifyListeners();
      }
    }
  }

  /// Connect [GroovyAudioHandler] lock-screen commands back to this provider.
  /// On iOS these come via [audio_service] instead of [iOSSystemPlugin].
  void _wireAudioHandlerCallbacks() {
    _audioHandler.onPlay = play;
    _audioHandler.onPause = pause;
    _audioHandler.onStop = stop;
    _audioHandler.onSkipNext = skipNext;
    _audioHandler.onSkipPrevious = skipPrevious;
    _audioHandler.onSeekTo = seek;
    _audioHandler.onTogglePlayPause = togglePlayPause;
  }

  // ── Persistent Queue ───────────────────────────────────────────────────────

  void _saveQueueState() {
    _persistDebounceTimer?.cancel();
    _persistDebounceTimer = Timer(const Duration(milliseconds: 200), () async {
      await _saveQueueStateImmediate();
    });
  }

  Future<void> _saveQueueStateImmediate() async {
    try {
      _prefs ??= await SharedPreferences.getInstance();
      if (_prefs == null) return;
      final queueJson = _queue.map((s) => s.toJson()).toList();
      final encodedQueue = queueJson.length > 20
          ? await compute(jsonEncode, queueJson)
          : jsonEncode(queueJson);
      await _prefs!.setString(_keyQueue, encodedQueue);
      await _prefs!.setInt(_keyQueueIndex, _currentIndex);
      await _prefs!.setString(_keyQueueSongId, _currentSong?.id ?? '');
      await _prefs!.setInt(_keyQueuePosition, _position.inMilliseconds);
      debugPrint(
          'Queue state saved: index $_currentIndex, position $_position');
    } catch (e) {
      debugPrint('Error saving queue state: $e');
    }
  }

  Future<void> _restoreQueueState() async {
    try {
      _prefs ??= await SharedPreferences.getInstance();
      if (_prefs == null) return;

      final queueRaw = _prefs!.getString(_keyQueue);
      if (queueRaw == null || queueRaw.isEmpty) return;

      final queueJson = jsonDecode(queueRaw) as List<dynamic>;
      if (queueJson.isEmpty) return;

      final restoredSongs = queueJson
          .map((j) => Song.fromJson(j as Map<String, dynamic>))
          .where((s) {
        // Validate local files still exist.
        if (s.isLocal && s.path != null) {
          return File(s.path!).existsSync();
        }
        return true;
      }).toList();

      if (restoredSongs.isEmpty) return;

      final savedIndex = _prefs!.getInt(_keyQueueIndex) ?? 0;
      final savedSongId = _prefs!.getString(_keyQueueSongId);
      final savedPositionMs = _prefs!.getInt(_keyQueuePosition) ?? 0;

      var targetIndex = savedIndex.clamp(0, restoredSongs.length - 1);
      if (savedSongId != null && savedSongId.isNotEmpty) {
        final idIndex = restoredSongs.indexWhere((s) => s.id == savedSongId);
        if (idIndex != -1) targetIndex = idIndex;
      }

      _queue = restoredSongs;
      _currentIndex = targetIndex;
      _currentSong = restoredSongs[targetIndex];
      _position = Duration(milliseconds: savedPositionMs);
      final songDurationSecs = restoredSongs[targetIndex].duration;
      if (songDurationSecs != null && songDurationSecs > 0) {
        _duration = Duration(seconds: songDurationSecs);
      }
      notifyListeners();
      debugPrint(
          'Restored persistent queue: ${restoredSongs.length} songs, index $targetIndex, position $_position');

      // Pre-warm lyrics cache immediately on cold start so opening Fullscreen or Lyrics has a 0ms instant cache hit
      if (_currentSong != null && _currentSong!.title.isNotEmpty) {
        LrcLibService()
            .searchLyrics(
              artist: _currentSong!.artist,
              title: _currentSong!.title,
              durationSeconds: _currentSong!.duration,
              songId: _currentSong!.id,
            )
            .catchError((_) => null);
      }

      _prepareCurrentSong().catchError((e) {
        debugPrint('Error preparing restored song: $e');
      });
    } catch (e) {
      debugPrint('Error restoring queue state: $e');
    }
  }

  void _clearPersistedQueue() {
    _persistDebounceTimer?.cancel();
    try {
      SharedPreferences.getInstance().then((p) {
        p.remove(_keyQueue);
        p.remove(_keyQueueIndex);
        p.remove(_keyQueueSongId);
      });
    } catch (_) {}
  }

  GroovyConnectService? _groovyConnectService;

  void setGroovyConnectService(GroovyConnectService service) {
    _groovyConnectService?.removeListener(_onGroovyConnectChanged);
    _groovyConnectService = service;
    _groovyConnectService?.addListener(_onGroovyConnectChanged);
    _groovyConnectService?.onRemoteStatusUpdated =
        onGroovyConnectRemoteStatusUpdated;
    StorageService().getUserToken().then((token) {
      if (token != null && token.isNotEmpty) {
        _groovyConnectService?.updateAuthToken(token);
      }
    }).catchError((_) {});
  }

  void _onGroovyConnectChanged() {
    final isConnected = _groovyConnectService?.isConnected == true;
    _startTelemetryHeartbeat();
    if (isConnected) {
      if (_audioPlayer.playing) {
        _audioPlayer.stop();
      }
      _isRenderingRemotely = true;
      _remoteAnchorPosition = _position;
      _remoteAnchorTime = _isPlaying ? DateTime.now() : null;
      _manageRemotePositionTicker();
      _audioHandler.setRemotePlayback(
        isRemote: true,
        volume: (_volume * 100).round(),
      );
      notifyListeners();
      _updateAllServices();
    } else if (_isRenderingRemotely &&
        !_castService.isConnected &&
        !_upnpService.isConnected) {
      _isRenderingRemotely = false;
      _isPlaying = false;
      _remotePositionTickerTimer?.cancel();
      _remotePositionTickerTimer = null;
      _remoteAnchorTime = null;
      _audioHandler.setRemotePlayback(isRemote: false);
      notifyListeners();
      _updateAllServices();
    }
  }

  void enableGroovyConnectRemote(
    GroovyRemoteDevice device, {
    Song? transferredSong,
    bool? isPlaying,
    Duration? position,
  }) {
    try {
      _audioPlayer.pause();
      _audioPlayer.stop();
    } catch (_) {}
    _isRenderingRemotely = true;
    _lastRemoteSeekTime = null;

    if (transferredSong != null) {
      _currentSong = transferredSong;
      _isPlaying = isPlaying ?? true;
      _position = position ?? Duration.zero;
      _duration = transferredSong.duration != null
          ? Duration(seconds: transferredSong.duration!)
          : Duration.zero;
      _optimisticRemoteSongId = transferredSong.id;
      _optimisticRemoteSongUntil =
          DateTime.now().add(const Duration(milliseconds: 12000));
      _optimisticRemotePlayPauseState = _isPlaying;
      _optimisticRemotePlayPauseUntil =
          DateTime.now().add(const Duration(milliseconds: 3000));
      _refreshArtworkUrl().catchError((_) {});
    } else if (device.currentSong != null &&
        (_currentSong == null || device.isPlaying)) {
      _currentSong = device.currentSong;
      _isPlaying = device.isPlaying;
      _duration = device.currentSong!.duration != null
          ? Duration(seconds: device.currentSong!.duration!)
          : Duration.zero;
      _refreshArtworkUrl().catchError((_) {});
    }

    _remoteAnchorPosition = _position;
    _remoteAnchorTime = _isPlaying ? DateTime.now() : null;
    _manageRemotePositionTicker();
    _audioHandler.setRemotePlayback(
      isRemote: true,
      volume: (_volume * 100).round(),
    );
    notifyListeners();
    _updateAllServices();
    _updateAndroidAuto();
  }

  void disableGroovyConnectRemote() {
    _isRenderingRemotely = false;
    _lastRemoteSeekTime = null;
    _lastRemoteVolumeChangeTime = null;
    _optimisticRemoteVolume = null;
    _remoteVolumeDebounceTimer?.cancel();
    _remoteVolumeDebounceTimer = null;
    _optimisticRemoteSongId = null;
    _optimisticRemoteSongUntil = null;
    _optimisticRemotePlayPauseState = null;
    _optimisticRemotePlayPauseUntil = null;
    _recentlySkippedOldSongId = null;
    _recentlySkippedOldSongTitle = null;
    _recentlySkippedOldSongUntil = null;
    _remotePositionTickerTimer?.cancel();
    _remotePositionTickerTimer = null;
    _remoteAnchorTime = null;
    _audioHandler.setRemotePlayback(isRemote: false);
    notifyListeners();
    _updateAllServices();
    _updateAndroidAuto();
  }

  void onGroovyConnectRemoteStatusUpdated({
    Song? song,
    required Duration position,
    required Duration duration,
    required bool isPlaying,
    required double volume,
  }) {
    final bool isRemote =
        _isRenderingRemotely || _groovyConnectService?.isConnected == true;
    if (!isRemote) return;

    // Gate 1: If the reported song is the old song we recently skipped away from, reject it
    if (_recentlySkippedOldSongUntil != null) {
      if (DateTime.now().isBefore(_recentlySkippedOldSongUntil!)) {
        final matchesOldId = song != null &&
            _recentlySkippedOldSongId != null &&
            song.id == _recentlySkippedOldSongId;
        final matchesOldTitle = song != null &&
            _recentlySkippedOldSongTitle != null &&
            song.title.trim().toLowerCase() ==
                _recentlySkippedOldSongTitle!.trim().toLowerCase();
        if (matchesOldId || matchesOldTitle) {
          // Stale status report of the song we just skipped away from — ignore it!
          return;
        }
      } else {
        _recentlySkippedOldSongId = null;
        _recentlySkippedOldSongTitle = null;
        _recentlySkippedOldSongUntil = null;
      }
    }

    // Gate 2: If we recently initiated an optimistic song change, check for acknowledgment
    if (_optimisticRemoteSongUntil != null &&
        DateTime.now().isBefore(_optimisticRemoteSongUntil!)) {
      final isExactMatch = song != null && song.id == _optimisticRemoteSongId;
      final isTitleMatch = song != null &&
          _currentSong != null &&
          song.title.trim().toLowerCase() ==
              _currentSong!.title.trim().toLowerCase();
      final remoteActuallyPlaying = isPlaying;
      final remoteLoadedButPaused = !isPlaying &&
          DateTime.now().isAfter(
              _optimisticRemoteSongUntil!.subtract(const Duration(seconds: 4)));

      final songMatchesOptimistic = isExactMatch || isTitleMatch;
      final remoteConfirmedPlayback = remoteActuallyPlaying &&
          songMatchesOptimistic &&
          (position.inMilliseconds > 0 || isExactMatch || isTitleMatch);

      if (isExactMatch ||
          isTitleMatch ||
          remoteConfirmedPlayback ||
          (remoteLoadedButPaused && songMatchesOptimistic)) {
        // The remote device acknowledged the new song — keep a short grace period (1.5s)
        // rather than nulling immediately, so any subsequent in-flight stale packets are swallowed.
        _optimisticRemoteSongId = null;
        _optimisticRemoteSongUntil =
            DateTime.now().add(const Duration(milliseconds: 1500));
        _isLoading = false;
        _isPlaying = isPlaying;
        _remoteAnchorPosition = position;
        _remoteAnchorTime = isPlaying ? DateTime.now() : null;
        _position = position;
        _positionController.add(position);
      } else {
        // Remote device is still transitioning or reporting another song;
        // ignore stale data to prevent flickering/reverting
        return;
      }
    }

    bool changed = false;

    // Ensure loading spinner on controller is dismissed as soon as remote device reports active playback
    if (_isLoading && (isPlaying || position.inMilliseconds > 0)) {
      _isLoading = false;
      changed = true;
    }
    if (song != null && _currentSong?.id != song.id) {
      // Guard against late reverting to recently skipped song
      if (_recentlySkippedOldSongUntil != null &&
          DateTime.now().isBefore(_recentlySkippedOldSongUntil!)) {
        final matchesOld = (song.id == _recentlySkippedOldSongId) ||
            (_recentlySkippedOldSongTitle != null &&
                song.title.trim().toLowerCase() ==
                    _recentlySkippedOldSongTitle!.trim().toLowerCase());
        if (matchesOld) return;
      }

      _currentSong = song;
      // Sync queue index if this song exists in our local queue (by id or title)
      var qIndex = _queue.indexWhere((s) => s.id == song.id);
      if (qIndex == -1) {
        qIndex = _queue.indexWhere((s) =>
            s.title.trim().toLowerCase() == song.title.trim().toLowerCase());
      }
      if (qIndex != -1) {
        _currentIndex = qIndex;
      }
      _refreshArtworkUrl().catchError((_) {});
      _audioHandler.updateNowPlaying(
        id: song.id,
        title: song.title,
        artist: song.artist,
        album: song.album,
        artworkUrl: _resolveArtworkUrl(),
        duration: duration,
      );
      // Only accept the remote position as the anchor if the device is actually playing.
      // If it just changed songs and reports position=0 while still loading, keep our
      // local dead-reckoning estimate rather than resetting back to 0:00.
      if (isPlaying || position.inMilliseconds > 0) {
        _remoteAnchorPosition = position;
        _remoteAnchorTime = isPlaying ? DateTime.now() : null;
        _position = position;
        _positionController.add(position);
      }
      changed = true;
    }

    if (duration > Duration.zero && _duration != duration) {
      _duration = duration;
      changed = true;
    }

    final bool isOptimisticActive = _optimisticRemoteSongUntil != null &&
        DateTime.now().isBefore(_optimisticRemoteSongUntil!);

    final bool isOptimisticPlayPauseActive =
        _optimisticRemotePlayPauseUntil != null &&
            DateTime.now().isBefore(_optimisticRemotePlayPauseUntil!);

    if (isOptimisticPlayPauseActive) {
      if (_optimisticRemotePlayPauseState == isPlaying) {
        _optimisticRemotePlayPauseUntil = null;
        _optimisticRemotePlayPauseState = null;
      }
    } else if (!isOptimisticActive) {
      if (_isPlaying != isPlaying) {
        _isPlaying = isPlaying;
        _remoteAnchorPosition = position;
        _remoteAnchorTime = isPlaying ? DateTime.now() : null;
        _position = position;
        _positionController.add(position);
        changed = true;
      }
    }

    // Reconcile extrapolated position with actual remote reported position
    final currentExtrapolated = _remoteAnchorTime != null && _isPlaying
        ? _remoteAnchorPosition + DateTime.now().difference(_remoteAnchorTime!)
        : _position;

    // Ignore remote reported positions for 4 seconds after an intentional seek on controller
    final bool isRecentSeek = _lastRemoteSeekTime != null &&
        DateTime.now().difference(_lastRemoteSeekTime!) <
            const Duration(seconds: 4);

    if (!isRecentSeek && !isOptimisticActive) {
      if (!_isPlaying) {
        _remoteAnchorPosition = position;
        _remoteAnchorTime = null;
        _position = position;
        _positionController.add(position);
        changed = true;
      } else {
        final diffMs =
            position.inMilliseconds - currentExtrapolated.inMilliseconds;
        // Use a larger threshold (-8000ms instead of -4000ms) to avoid treating
        // transient loading resets (positionMs=0 while buffering) as intentional seeks.
        if (diffMs < -8000) {
          // Significant backward seek on the remote device (>8s)
          _remoteAnchorPosition = position;
          _remoteAnchorTime = isPlaying ? DateTime.now() : null;
          _position = position;
          _positionController.add(position);
          changed = true;
        } else if (diffMs < -1500 &&
            position.inMilliseconds <= 1500 &&
            currentExtrapolated.inMilliseconds > 3000) {
          // Remote is reporting near-zero while we extrapolated past 3s: device is loading.
          // Do NOT reset — let dead-reckoning continue.
          // (no-op: skip the anchor update)
        } else if (diffMs > 150) {
          // Remote report is ahead; catch up immediately so playback & lyrics stay tightly 'en vivo'
          _remoteAnchorPosition = position;
          _remoteAnchorTime = isPlaying ? DateTime.now() : null;
          _position = position;
          _positionController.add(position);
          changed = true;
        }
        // Small lag (diffMs between -8000 and 0) is ignored so dead reckoning extrapolation continues smoothly without jumping backward
      }
    }

    final bool isRecentVolumeChange = (_optimisticRemoteVolume != null ||
            _lastRemoteVolumeChangeTime != null) &&
        _lastRemoteVolumeChangeTime != null &&
        DateTime.now().difference(_lastRemoteVolumeChangeTime!) <
            const Duration(seconds: 4);

    if (!isRecentVolumeChange) {
      _optimisticRemoteVolume = null;
      if ((_volume - volume).abs() > 0.05) {
        _volume = volume;
        _audioHandler.updateRemoteVolume((_volume * 100).round());
        changed = true;
      }
    }

    _manageRemotePositionTicker();

    if (changed) {
      _audioHandler.updateRemotePlaybackState(
        playing: _isPlaying,
        position: _position,
      );
      notifyListeners();
      _updateAllServices();
      _updateAndroidAuto();
    }
  }

  void _manageRemotePositionTicker() {
    final bool isRemote =
        _isRenderingRemotely || _groovyConnectService?.isConnected == true;
    if (isRemote && _isPlaying) {
      if (_remotePositionTickerTimer == null ||
          !_remotePositionTickerTimer!.isActive) {
        _remotePositionTickerTimer?.cancel();
        _remotePositionTickerTimer = Timer.periodic(
          const Duration(milliseconds: 50),
          (_) => _tickRemotePosition(),
        );
      }
    } else {
      _remotePositionTickerTimer?.cancel();
      _remotePositionTickerTimer = null;
    }
  }

  void _tickRemotePosition() {
    final bool isRemote =
        _isRenderingRemotely || _groovyConnectService?.isConnected == true;
    if (!isRemote || !_isPlaying || _remoteAnchorTime == null) {
      _remotePositionTickerTimer?.cancel();
      _remotePositionTickerTimer = null;
      return;
    }

    final elapsed = DateTime.now().difference(_remoteAnchorTime!);
    var est = _remoteAnchorPosition + elapsed;
    if (_duration > Duration.zero && est > _duration) {
      est = _duration;
    }

    _position = est;
    _positionController.add(est);

    // Notify listeners every full second so widgets like DesktopPlayerBar text and slider update live
    if (est.inSeconds != _lastRemoteNotifiedSecond) {
      _lastRemoteNotifiedSecond = est.inSeconds;
      notifyListeners();
    }
  }

  void setLibraryProvider(LibraryProvider libraryProvider) {
    _libraryProvider?.removeListener(_onLibraryChanged);
    _libraryProvider = libraryProvider;
    _libraryProvider?.addListener(_onLibraryChanged);
  }

  void _onLibraryChanged() {
    if (_currentSong != null && _libraryProvider != null) {
      final libStarred = _libraryProvider!.isSongStarred(_currentSong!.id);
      if (_currentSong!.starred != libStarred) {
        _currentSong = _currentSong!.copyWith(starred: libStarred);
        notifyListeners();
      }
    }
  }

  void updateSongStarred(String songId, bool isStarred) {
    if (_currentSong != null && _currentSong!.id == songId) {
      if (_currentSong!.starred != isStarred) {
        _currentSong = _currentSong!.copyWith(starred: isStarred);
        notifyListeners();
      }
    }
  }

  void setRecommendationService(RecommendationService recommendationService) {
    _recommendationService = recommendationService;
    _autoDjService.setServices(_youtubeService, recommendationService);
  }

  AutoDjService get autoDjService => _autoDjService;

  Future<void> _initializeAutoDj() async {
    await _autoDjService.initialize();
    _autoDjService.setServices(_youtubeService, _recommendationService);
  }

  Future<void> _initializeSystemServices() async {
    await _windowsService.initialize();
    _windowsService.onPlay = () {
      if (_isPlaying) {
        pause();
      } else {
        play();
      }
    };
    _windowsService.onPause = () {
      if (_isPlaying) {
        pause();
      } else {
        play();
      }
    };
    _windowsService.onStop = stop;
    _windowsService.onSkipNext = skipNext;
    _windowsService.onSkipPrevious = skipPrevious;
    _windowsService.onSeekTo = seek;
    _windowsService.onTogglePlayPause = togglePlayPause;
  }

  void _initializeAndroidAuto() {
    // Song-level browse data, search and playback for Android Auto are
    // served through the audio_service handler (see GroovyAudioHandler).
    _audioHandler.onGetAlbumSongs = _getAlbumSongsForAndroidAuto;
    _audioHandler.onGetArtistAlbums = _getArtistAlbumsForAndroidAuto;
    _audioHandler.onGetPlaylistSongs = _getPlaylistSongsForAndroidAuto;
    _audioHandler.onSearch = _searchForAndroidAuto;
    _audioHandler.onPlayFromMediaId = _playFromMediaId;
    _audioHandler.onPlayFromSearch = _playFromSearchForAndroidAuto;
    _audioHandler.onSetRemoteVolume = _onRemoteVolumeChange;
  }

  Future<List<Map<String, String>>> _getAlbumSongsForAndroidAuto(
    String albumId,
  ) async {
    if (_offlineService.isOfflineMode && _libraryProvider != null) {
      await _offlineService.initialize();
      final downloadedIds = _offlineService.getDownloadedSongIds().toSet();
      final offlineSongs = _libraryProvider!.cachedAllSongs
          .where((s) => s.albumId == albumId && downloadedIds.contains(s.id))
          .toList();
      if (offlineSongs.isNotEmpty) {
        return offlineSongs
            .map(
              (song) => {
                'id': song.id,
                'title': song.title,
                'artist': song.artist ?? '',
                'album': song.album ?? '',
                'artworkUrl': _offlineService.getLocalCoverArtPath(song.id) !=
                        null
                    ? Uri.file(_offlineService.getLocalCoverArtPath(song.id)!)
                        .toString()
                    : _youtubeService.getCoverArtUrl(song.coverArt, size: 300),
                'duration': (song.duration ?? 0).toString(),
              },
            )
            .toList();
      }
    }
    try {
      final songs = await _youtubeService.getAlbumSongs(albumId);
      return songs
          .map(
            (song) => {
              'id': song.id,
              'title': song.title,
              'artist': song.artist ?? '',
              'album': song.album ?? '',
              'artworkUrl': _youtubeService.getCoverArtUrl(
                song.coverArt,
                size: 300,
              ),
              'duration': (song.duration ?? 0).toString(),
            },
          )
          .toList();
    } catch (e) {
      debugPrint('Error getting album songs for Android Auto: $e');
      return [];
    }
  }

  Future<List<Map<String, String>>> _getArtistAlbumsForAndroidAuto(
    String artistId,
  ) async {
    if (_offlineService.isOfflineMode && _libraryProvider != null) {
      await _offlineService.initialize();
      final downloadedIds = _offlineService.getDownloadedSongIds().toSet();
      final albumIdsWithDownloads = _libraryProvider!.cachedAllSongs
          .where((s) => s.artistId == artistId && downloadedIds.contains(s.id))
          .map((s) => s.albumId)
          .whereType<String>()
          .toSet();
      final offlineAlbums = _libraryProvider!.cachedAllAlbums
          .where((a) => albumIdsWithDownloads.contains(a.id))
          .toList();
      if (offlineAlbums.isNotEmpty) {
        return offlineAlbums
            .map(
              (album) => {
                'id': album.id,
                'name': album.name,
                'artist': album.artist ?? '',
                'artworkUrl': _youtubeService.getCoverArtUrl(
                  album.coverArt,
                  size: 300,
                ),
              },
            )
            .toList();
      }
    }
    try {
      final albums = await _youtubeService.getArtistAlbums(artistId);
      return albums
          .map(
            (album) => {
              'id': album.id,
              'name': album.name,
              'artist': album.artist ?? '',
              'artworkUrl': _youtubeService.getCoverArtUrl(
                album.coverArt,
                size: 300,
              ),
            },
          )
          .toList();
    } catch (e) {
      debugPrint('Error getting artist albums for Android Auto: $e');
      return [];
    }
  }

  Future<List<Map<String, String>>> _getPlaylistSongsForAndroidAuto(
    String playlistId,
  ) async {
    if (_offlineService.isOfflineMode && _libraryProvider != null) {
      await _offlineService.initialize();
      final downloadedIds = _offlineService.getDownloadedSongIds().toSet();
      final cachedPlaylist = _libraryProvider!.playlists
          .where((p) => p.id == playlistId)
          .firstOrNull;
      if (cachedPlaylist?.songs != null && cachedPlaylist!.songs!.isNotEmpty) {
        final offlineSongs = cachedPlaylist.songs!
            .where((s) => downloadedIds.contains(s.id))
            .toList();
        if (offlineSongs.isNotEmpty) {
          return offlineSongs
              .map(
                (song) => {
                  'id': song.id,
                  'title': song.title,
                  'artist': song.artist ?? '',
                  'album': song.album ?? '',
                  'artworkUrl': _offlineService.getLocalCoverArtPath(song.id) !=
                          null
                      ? Uri.file(_offlineService.getLocalCoverArtPath(song.id)!)
                          .toString()
                      : _youtubeService.getCoverArtUrl(song.coverArt,
                          size: 300),
                  'duration': (song.duration ?? 0).toString(),
                },
              )
              .toList();
        }
      }
    }
    try {
      final playlist = await _youtubeService.getPlaylist(playlistId);
      final songs = playlist.songs ?? [];
      return songs
          .map(
            (song) => {
              'id': song.id,
              'title': song.title,
              'artist': song.artist ?? '',
              'album': song.album ?? '',
              'artworkUrl': _youtubeService.getCoverArtUrl(
                song.coverArt,
                size: 300,
              ),
              'duration': (song.duration ?? 0).toString(),
            },
          )
          .toList();
    } catch (e) {
      debugPrint('Error getting playlist songs for Android Auto: $e');
      return [];
    }
  }

  Future<List<Map<String, String>>> _searchForAndroidAuto(
    String query,
  ) async {
    debugPrint(
        'PlayerProvider: _searchForAndroidAuto called with query="$query"');
    debugPrint(
        'PlayerProvider: isOfflineMode=${_offlineService.isOfflineMode}, libraryProvider=$_libraryProvider');

    if (_offlineService.isOfflineMode && _libraryProvider != null) {
      await _offlineService.initialize();
      final downloadedIds = _offlineService.getDownloadedSongIds().toSet();
      final lowerQuery = query.toLowerCase();
      final offlineResults = _libraryProvider!.cachedAllSongs
          .where(
            (s) =>
                downloadedIds.contains(s.id) &&
                (s.title.toLowerCase().contains(lowerQuery) ||
                    (s.artist?.toLowerCase().contains(lowerQuery) ?? false) ||
                    (s.album?.toLowerCase().contains(lowerQuery) ?? false)),
          )
          .take(20)
          .toList();
      return offlineResults
          .map(
            (song) => {
              'id': song.id,
              'title': song.title,
              'artist': song.artist ?? '',
              'album': song.album ?? '',
              'artworkUrl': _offlineService.getLocalCoverArtPath(song.id) !=
                      null
                  ? Uri.file(_offlineService.getLocalCoverArtPath(song.id)!)
                      .toString()
                  : _youtubeService.getCoverArtUrl(song.coverArt, size: 300),
              'duration': (song.duration ?? 0).toString(),
            },
          )
          .toList();
    }

    // For YT Stream, also do a fast local-DB search on already-cached songs
    // before hitting the network, to make Auto browsing feel snappier.
    if (_youtubeService.isYoutube && _libraryProvider != null) {
      final lowerQuery = query.toLowerCase();
      final localHits = _libraryProvider!.cachedAllSongs
          .where(
            (s) =>
                s.title.toLowerCase().contains(lowerQuery) ||
                (s.artist?.toLowerCase().contains(lowerQuery) ?? false),
          )
          .take(20)
          .toList();
      if (localHits.isNotEmpty) {
        return localHits
            .map(
              (song) => {
                'id': song.id,
                'title': song.title,
                'artist': song.artist ?? '',
                'album': song.album ?? '',
                // YouTube songs store the thumbnail URL directly in coverArt
                'artworkUrl': song.coverArt ?? '',
                'duration': (song.duration ?? 0).toString(),
              },
            )
            .toList();
      }
    }

    try {
      debugPrint(
          'PlayerProvider: Calling youtubeService.search with query="$query"');
      final results = await _youtubeService.search(
        query,
        songCount: 20,
        albumCount: 0,
        artistCount: 0,
      );
      debugPrint(
          'PlayerProvider: Search returned ${results.songs.length} songs');
      return results.songs
          .map(
            (song) => {
              'id': song.id,
              'title': song.title,
              'artist': song.artist ?? '',
              'album': song.album ?? '',
              'artworkUrl': _youtubeService.isYoutube
                  ? (song.coverArt ?? '')
                  : _youtubeService.getCoverArtUrl(song.coverArt, size: 300),
              'duration': (song.duration ?? 0).toString(),
            },
          )
          .toList();
    } catch (e, stackTrace) {
      debugPrint('PlayerProvider: Android Auto search error: $e');
      debugPrint('PlayerProvider: Stack trace: $stackTrace');
      return [];
    }
  }

  Future<void> _playFromSearchForAndroidAuto(String query) async {
    debugPrint('Android Auto: playFromSearch called with query: "$query"');
    try {
      if (query.trim().isEmpty) {
        if (_currentSong != null) {
          await play();
          return;
        }
        // In YT Stream mode play from cached songs when no query is given.
        if (_youtubeService.isYoutube &&
            _libraryProvider != null &&
            _libraryProvider!.cachedAllSongs.isNotEmpty) {
          final songs = _libraryProvider!.cachedAllSongs;
          await playSong(songs.first, playlist: songs, startIndex: 0);
          return;
        }
        if (_libraryProvider != null &&
            _libraryProvider!.randomSongs.isNotEmpty) {
          final songs = _libraryProvider!.randomSongs;
          await playSong(songs.first, playlist: songs, startIndex: 0);
        }
        return;
      }

      final results = await _youtubeService.search(
        query,
        songCount: 20,
        albumCount: 0,
        artistCount: 0,
      );
      if (results.songs.isNotEmpty) {
        await playSong(
          results.songs.first,
          playlist: results.songs,
          startIndex: 0,
        );
      } else {
        debugPrint('Android Auto: no search results for "$query"');
      }
    } catch (e) {
      debugPrint('Android Auto: playFromSearch error: $e');
    }
  }

  Future<void> _playFromMediaId(String mediaId) async {
    debugPrint('Android Auto: playFromMediaId called with: $mediaId');

    // 1. Check the current queue first (works for all server types).
    final queueIndex = _queue.indexWhere((song) => song.id == mediaId);
    if (queueIndex != -1) {
      await skipToIndex(queueIndex);
      return;
    }

    // 2. Check the in-memory library
    if (_libraryProvider != null) {
      final allSongs = _youtubeService.isYoutube
          ? _libraryProvider!.cachedAllSongs
          : _libraryProvider!.randomSongs;
      final songIndex = allSongs.indexWhere((song) => song.id == mediaId);
      if (songIndex != -1) {
        await playSong(
          allSongs[songIndex],
          playlist: allSongs,
          startIndex: songIndex,
        );
        return;
      }
    }

    // 3. In YT Stream mode the mediaId IS the YouTube video ID – play it
    //    directly without a round-trip search.
    if (_youtubeService.isYoutube) {
      try {
        // Build a minimal Song object so playSong can resolve the stream.
        final tempSong = Song(
          id: mediaId,
          title: mediaId,
          artist: 'YouTube',
        );
        await playSong(tempSong);
        return;
      } catch (e) {
        debugPrint('Direct YouTube ID play error: $e');
      }
      return;
    }

    // 4. Fallback: search by ID.
    try {
      final searchResults = await _youtubeService.search(
        mediaId,
        songCount: 5,
      );
      if (searchResults.songs.isNotEmpty) {
        final song = searchResults.songs.firstWhere(
          (s) => s.id == mediaId,
          orElse: () => searchResults.songs.first,
        );
        await playSong(song);
        return;
      }

      debugPrint('Android Auto: Could not find song with id: $mediaId');
    } catch (e) {
      debugPrint('Android Auto: Error fetching song: $e');
    }
  }

  String? _resolveArtworkUrl() {
    if (_currentSong == null) return null;
    if (_resolvedArtworkSongId == _currentSong!.id &&
        _resolvedArtworkUrl != null &&
        _resolvedArtworkUrl!.isNotEmpty) {
      return _resolvedArtworkUrl;
    }
    if (_currentSong!.isLocal && _currentSong!.coverArt != null) {
      return _currentSong!.coverArt!;
    }
    final raw =
        (_currentSong!.coverArt != null && _currentSong!.coverArt!.isNotEmpty)
            ? _currentSong!.coverArt!
            : _currentSong!.id;
    if (raw.startsWith('http://') || raw.startsWith('https://')) {
      return raw;
    }
    return _youtubeService.getCoverArtUrl(raw, size: 800);
  }

  Future<void> _refreshArtworkUrl() async {
    final song = _currentSong;
    if (song == null) {
      _resolvedArtworkUrl = null;
      _resolvedArtworkSongId = null;
      return;
    }
    if (song.isLocal && song.coverArt != null) {
      _resolvedArtworkUrl = song.coverArt!;
      _resolvedArtworkSongId = song.id;
      if (_currentSong?.id == song.id) {
        _updateAndroidAuto();
        notifyListeners();
      }
      return;
    }

    await _offlineService.initialize();

    final localPath = _offlineService.getLocalCoverArtPath(song.id);
    if (localPath != null && File(localPath).existsSync()) {
      _resolvedArtworkUrl = localPath;
      _resolvedArtworkSongId = song.id;
      if (_currentSong?.id == song.id) {
        _updateAndroidAuto();
        notifyListeners();
      }
      return;
    }

    final rawArt = (song.coverArt != null && song.coverArt!.isNotEmpty)
        ? song.coverArt!
        : song.id;

    final directUrl = _youtubeService.getCoverArtUrl(rawArt, size: 800);

    if (directUrl.isNotEmpty) {
      _resolvedArtworkUrl = directUrl;
      _resolvedArtworkSongId = song.id;
      if (_currentSong?.id == song.id) {
        _updateAndroidAuto();
        notifyListeners();
      }

      final songId = song.id;
      final isLocal = song.isLocal ||
          directUrl.startsWith('file://') ||
          directUrl.startsWith('/') ||
          (directUrl.length > 2 && directUrl[1] == ':');

      if (isLocal) {
        try {
          final filePath = directUrl.startsWith('file://')
              ? Uri.parse(directUrl).toFilePath()
              : directUrl;
          final f = File(filePath);
          if (f.existsSync() &&
              PaletteService.getCachedColors(songId) == null) {
            PaletteService.extractColors(FileImage(f), songId)
                .catchError((_) => <Color>[]);
          }
        } catch (_) {}
      } else {
        // Pre-warm background palette cache immediately in parallel so entering NowPlayingScreen has a 0ms instant cache hit
        if (PaletteService.getCachedColors(songId) == null) {
          final ImageProvider imgProvider =
              CachedNetworkImageProvider(directUrl);
          PaletteService.extractColors(imgProvider, songId)
              .catchError((_) => <Color>[]);
        }

        // Cache the image file locally in background so Android notification / lock screen loads it from disk without blocking!
        unawaited(
          DefaultCacheManager().getSingleFile(directUrl).then((file) {
            if (file.existsSync() && _currentSong?.id == songId) {
              _resolvedArtworkUrl = file.path; // Store direct filesystem path
              _resolvedArtworkSongId = songId;
              _updateAndroidAuto();
              notifyListeners();
            }
          }).catchError((e) {
            debugPrint('[Artwork] Cache file download note: $e');
          }),
        );
      }
    }
  }

  void _updateAndroidAuto() {
    if (_currentSong == null) return;

    final artworkUrl = _resolveArtworkUrl();

    final effectiveDuration = _duration.inMilliseconds > 0
        ? _duration
        : Duration(seconds: _currentSong!.duration ?? 0);

    // Update the audio_service handler so lock screen / Control Center /
    // Android Auto Now Playing info stays accurate regardless of the UI
    // lifecycle.
    _audioHandler.updateNowPlaying(
      id: _currentSong!.id,
      title: _currentSong!.title,
      artist: _currentSong!.artist,
      album: _currentSong!.album,
      artworkUrl: artworkUrl,
      duration: effectiveDuration,
    );

    // While rendering on a remote target the local just_audio player is
    // paused, so push the real playback state to the media session manually.
    if (_isRenderingRemotely) {
      _audioHandler.updateRemotePlaybackState(
        playing: _isPlaying,
        position: _position,
      );
    }

    _updateAllServices();
  }

  void _updateAllServices() {
    if (_currentSong == null) return;

    final artworkUrl = _resolveArtworkUrl();

    final effectiveDuration = _duration.inMilliseconds > 0
        ? _duration
        : Duration(seconds: _currentSong!.duration ?? 0);

    _windowsService.updateSongInfo(_currentSong);
    _windowsService.updatePlaybackState(
      song: _currentSong!,
      artworkUrl: artworkUrl,
      duration: effectiveDuration,
      position: _position,
      isPlaying: _isPlaying,
    );
  }

  List<Song> get queue => _queue;
  int get currentIndex => _currentIndex;
  bool get isPlaying => _isPlaying;
  bool get isLoading => _isLoading;

  /// True when audio is playing on a remote renderer (UPnP or Cast) rather
  /// than locally.  Used to suppress audio-focus and noisy-event handling that
  /// would incorrectly pause the remote device, and to route UI volume changes
  /// to the renderer instead of the Android system volume.
  bool get isRemotePlayback =>
      _isRenderingRemotely || _groovyConnectService?.isConnected == true;
  bool get shuffleEnabled => _shuffleEnabled;
  bool get gaplessEnabled => _gaplessEnabled;
  RepeatMode get repeatMode => _repeatMode;
  Duration get position => _position;
  Duration get duration => _duration;
  Song? get currentSong => _currentSong;
  List<Song> get playbackHistory => List.unmodifiable(_playbackHistory);
  bool get hasNext =>
      _queue.isNotEmpty &&
      (_currentIndex < _queue.length - 1 ||
          _repeatMode == RepeatMode.all ||
          (_shuffleEnabled && _queue.length > 1));
  bool get hasPrevious =>
      _queue.isNotEmpty &&
      (_currentIndex > 0 ||
          _repeatMode == RepeatMode.all ||
          (_shuffleEnabled && _shuffleHistory.isNotEmpty) ||
          _currentSong != null);
  double get volume => _volume;

  RadioStation? get currentRadioStation => _currentRadioStation;
  bool get isPlayingRadio => _isPlayingRadio;

  void clearUpcomingQueue() {
    if (_queue.isEmpty || _currentIndex < 0) return;
    if (_currentIndex < _queue.length - 1) {
      _queue = _queue.sublist(0, _currentIndex + 1);
      _saveQueueState();
      notifyListeners();
    }
  }

  // Unified position stream: fed by the local audio player in normal mode, or
  // by UPnP/Cast polling in remote-playback mode.  The UI subscribes to this
  // instead of directly to _audioPlayer.positionStream so that the progress
  // bar animates correctly regardless of which playback path is active.
  final _positionController = StreamController<Duration>.broadcast();
  Stream<Duration> get positionStream => _positionController.stream;

  Duration _bufferedPosition = Duration.zero;
  Duration get bufferedPosition => _bufferedPosition;
  final _bufferedPositionController = StreamController<Duration>.broadcast();
  Stream<Duration> get bufferedPositionStream => _bufferedPositionController.stream;
  StreamSubscription<Duration>? _bufferedPositionSub;
  bool get isBuffering =>
      _isLoading ||
      _audioPlayer.processingState == ProcessingState.buffering ||
      _audioPlayer.processingState == ProcessingState.loading;

  final _bufferingController = StreamController<bool>.broadcast();
  bool? _lastEmittedBuffering;
  Stream<bool> get isBufferingStream => _bufferingController.stream;

  void _checkAndEmitBuffering() {
    if (_isDisposed) return;
    final cur = isBuffering;
    if (_lastEmittedBuffering != cur) {
      _lastEmittedBuffering = cur;
      if (!_bufferingController.isClosed) {
        scheduleMicrotask(() {
          if (!_isDisposed && !_bufferingController.isClosed) {
            _bufferingController.add(cur);
          }
        });
      }
    }
  }

  // Subscriptions stored so they can be cancelled before dispose closes the
  // StreamController, preventing a late just_audio tick from calling add() on
  // a closed controller.
  StreamSubscription<PlayerState>? _playerStateSub;
  StreamSubscription<Duration>? _positionSub;
  StreamSubscription<Duration?>? _durationSub;
  StreamSubscription<int?>? _currentIndexSub;

  ConcatenatingAudioSource? _concatenatingSource;

  // Fallback timer for Windows/Linux where positionStream may not emit reliably
  Timer? _windowsPositionTimer;
  Duration? _lastPolledPosition;

  bool _isSameSongId(String? a, String? b) {
    if (a == null || b == null) return false;
    if (a == b) return true;
    final cleanA = a.replaceFirst('ytmusic://', '').replaceFirst('yt_', '').trim();
    final cleanB = b.replaceFirst('ytmusic://', '').replaceFirst('yt_', '').trim();
    if (cleanA.isNotEmpty && cleanA == cleanB) return true;
    if (cleanA.isNotEmpty && cleanB.isNotEmpty) {
      if (cleanA.contains(cleanB) || cleanB.contains(cleanA)) return true;
    }
    return false;
  }

  void _manageDesktopPositionTimer() {
    if (!Platform.isWindows && !Platform.isLinux) return;
    if (_isRenderingRemotely || !_isPlaying) {
      _windowsPositionTimer?.cancel();
      _windowsPositionTimer = null;
      _lastPolledPosition = null;
      return;
    }
    if (_windowsPositionTimer != null && _windowsPositionTimer!.isActive) {
      return;
    }
    _lastPolledPosition = null;
    Duration? lastSystemUpdate;
    _windowsPositionTimer = Timer.periodic(
      const Duration(milliseconds: 50),
      (_) {
        if (!_isPlaying || _isRenderingRemotely) {
          _windowsPositionTimer?.cancel();
          _windowsPositionTimer = null;
          _lastPolledPosition = null;
          return;
        }
        final pos = _audioPlayer.position;
        if (_lastPolledPosition == null ||
            pos.inMilliseconds != _lastPolledPosition!.inMilliseconds) {
          _lastPolledPosition = pos;
          if (_currentSong == null ||
              _activeAudioSongId == null ||
              !_isSameSongId(_activeAudioSongId, _currentSong!.id)) {
            return;
          }
          _position = pos;
          _positionController.add(pos);
          _checkAndPreloadNextSong(pos);
          final effDur = _duration.inMilliseconds > 0
              ? _duration
              : (_currentSong?.duration != null
                  ? Duration(seconds: _currentSong!.duration!)
                  : Duration.zero);
          if (!_isRenderingRemotely &&
              _isPlaying &&
              !_isTransitioningSong &&
              _currentSong != null &&
              _isSameSongId(_activeAudioSongId, _currentSong!.id) &&
              effDur > const Duration(seconds: 5) &&
              pos >= effDur - const Duration(milliseconds: 300)) {
            final recentPause = _lastUserPauseTime != null &&
                DateTime.now().difference(_lastUserPauseTime!) <
                    const Duration(milliseconds: 2000);
            if (!recentPause &&
                _currentSong != null &&
                _lastCompletedSongId != _currentSong!.id) {
              _lastCompletedSongId = _currentSong!.id;
              debugPrint(
                  '[Player Desktop] ✓ Position reached end of track: "${_currentSong?.title}" — advancing automatically');
              _onSongComplete().catchError((e) =>
                  debugPrint('[Player] _onSongComplete error: $e'));
            }
          }
          if (lastSystemUpdate == null ||
              (pos.inMilliseconds - lastSystemUpdate!.inMilliseconds).abs() >
                  1000) {
            lastSystemUpdate = pos;
            _updateAllServices();
          }
        }
      },
    );
  }

  // Preloading state: tracks the last preloaded song ID to avoid redundant work
  String? _lastPreloadedSongId;
  DateTime? _lastPreloadCheckTime;

  /// Checks if the currently playing song is nearing its end, and if so,
  /// triggers background preloading for the next song in the queue.
  void _checkAndPreloadNextSong(Duration position) {
    if (_queue.isEmpty || _currentSong == null || _isRenderingRemotely) return;

    final now = DateTime.now();
    if (_lastPreloadCheckTime != null &&
        now.difference(_lastPreloadCheckTime!) < const Duration(milliseconds: 1000)) {
      return;
    }
    _lastPreloadCheckTime = now;

    final totalSeconds = _duration.inSeconds > 0
        ? _duration.inSeconds
        : (_currentSong?.duration ?? 0);
    if (totalSeconds <= 5) return;

    final secondsRemaining = totalSeconds - position.inSeconds;
    final progressRatio = position.inSeconds / totalSeconds;

    // Start preloading early (after 2 seconds of playback so initial buffering isn't contested)
    // or when nearing end of the song
    final shouldPreload = position.inSeconds >= 1 ||
        (secondsRemaining <= 35 && secondsRemaining > 0) ||
        (progressRatio >= 0.70 && position.inSeconds >= 3);

    if (!shouldPreload) return;

    final nextSong = _getNextSongToPreload();
    if (nextSong == null ||
        nextSong.id == _lastPreloadedSongId ||
        nextSong.id == _currentSong?.id) {
      return;
    }

    _lastPreloadedSongId = nextSong.id;
    _preloadSong(nextSong);
  }

  int? _nextShuffledIndex;

  Song? _getNextSongToPreload() {
    if (_queue.isEmpty || _currentIndex < 0) return null;
    if (_repeatMode == RepeatMode.one) return _currentSong;
    if (_shuffleEnabled && _queue.length > 1) {
      if (_nextShuffledIndex == null ||
          _nextShuffledIndex == _currentIndex ||
          _nextShuffledIndex! >= _queue.length) {
        int next;
        do {
          next = Random().nextInt(_queue.length);
        } while (next == _currentIndex);
        _nextShuffledIndex = next;
      }
      return _queue[_nextShuffledIndex!];
    }
    if (_currentIndex < _queue.length - 1) {
      return _queue[_currentIndex + 1];
    }
    if (_repeatMode == RepeatMode.all && _queue.isNotEmpty) {
      return _queue[0];
    }
    return null;
  }

  Future<void> _preloadSong(Song nextSong) async {
    debugPrint(
      '[Player Preload] ⚡ Pre-buffering next song: "${nextSong.title}" (${nextSong.id})',
    );

    // 1. Preload audio stream & warm up stream info for instant 0ms startup
    if (nextSong.isLocal != true) {
      unawaited(() async {
        try {
          String videoId = nextSong.id
              .replaceFirst('ytmusic://', '')
              .replaceFirst('yt_', '')
              .trim();
          Song songToPreload = nextSong;
          if (!RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(videoId)) {
            videoId = await _youtubeService.resolveVideoIdForSong(nextSong);
            if (videoId.isNotEmpty &&
                RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(videoId)) {
              final updated = nextSong.copyWith(
                id: videoId,
                coverArt: (_queue.any((s) => s.id == nextSong.id) &&
                        _queue.firstWhere((s) => s.id == nextSong.id).coverArt != null &&
                        _queue.firstWhere((s) => s.id == nextSong.id).coverArt!.isNotEmpty)
                    ? _queue.firstWhere((s) => s.id == nextSong.id).coverArt
                    : videoId,
              );
              songToPreload = updated;
              final qIdx = _queue.indexWhere((s) => s.id == nextSong.id);
              if (qIdx != -1) {
                _queue[qIdx] = updated;
              }
              _replaceIdInShuffleHistory(nextSong.id, videoId);
            }
          }
          if (RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(videoId)) {
            YtDlpService().warmUpStreamCache(videoId);
          }
          await _audioCacheService.preloadSong(songToPreload, _youtubeService);
        } catch (e) {
          debugPrint('[Player Preload] Audio preload error (harmless): $e');
        }
      }());
    }

    // 2. Preload synced lyrics in cache
    if (nextSong.title.isNotEmpty) {
      LrcLibService()
          .searchLyrics(
            artist: nextSong.artist,
            title: nextSong.title,
            durationSeconds: nextSong.duration,
            songId: nextSong.id,
          )
          .catchError((_) => null);
    }

    // 3. Preload cover artwork into Flutter image cache
    if (nextSong.coverArt != null) {
      final coverUrl =
          _youtubeService.getCoverArtUrl(nextSong.coverArt, size: 800);
      if (coverUrl.isNotEmpty) {
        try {
          CachedNetworkImageProvider(coverUrl)
              .resolve(ImageConfiguration.empty);
        } catch (_) {}
      }
    }

    // 4. Preload next YouTube radio tracks if near queue end
    if (_youtubeService.isYoutube &&
        _currentIndex >= _queue.length - 2 &&
        _currentSong != null) {
      _fetchAndQueueRadioTracks(_currentSong!).catchError((_) {});
    }
    if (_autoDjService.shouldAddSongs(_currentIndex + 1, _queue.length)) {
      _addAutoDjSongs().catchError((_) {});
    }
  }

  bool _isPreResolvingQueue = false;

  /// Proactively resolves upcoming tracks in the active queue so when the user
  /// skips or taps an upcoming song, it plays in < 400ms without search latency.
  void _preResolveUpcomingQueue() {
    if (_queue.length <= 1 || _isPreResolvingQueue) return;
    _isPreResolvingQueue = true;
    unawaited(() async {
      try {
        final startIndex = (_currentIndex + 1).clamp(0, _queue.length);
        final upcoming = _queue.skip(startIndex).take(3).toList();
        for (final queuedSong in upcoming) {
          if (queuedSong.isLocal == true) continue;
          final cleanId = queuedSong.id
              .replaceFirst('ytmusic://', '')
              .replaceFirst('yt_', '')
              .trim();
          if (RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(cleanId)) {
            // Direct YouTube ID: warm up stream info cache in background
            YtDlpService().warmUpStreamCache(cleanId);
          } else {
            // Non-YouTube ID: warm up via cloud directly with title and artist
            unawaited(YtDlpService().queryCloudStreamEndpoint(
              queuedSong.id,
              title: queuedSong.title,
              artist: queuedSong.artist,
            ));
          }
          // Yield generously so UI and playback threads remain 100% responsive
          await Future.delayed(const Duration(milliseconds: 250));
        }
      } finally {
        _isPreResolvingQueue = false;
      }
    }());
  }

  double get progress {
    if (_duration.inMilliseconds == 0) return 0;
    return _position.inMilliseconds / _duration.inMilliseconds;
  }

  double get playbackSpeed => _playbackSpeed;

  double get pitch => _pitch;

  bool get pitchCorrection => _pitchCorrection;

  Future<void> setPlaybackSpeed(double speed) async {
    _playbackSpeed = speed.clamp(0.25, 4.0);

    final targetPitch = _pitchCorrection ? 1.0 : _playbackSpeed;
    _pitch = targetPitch.clamp(0.5, 2.0);

    final success = await _audioHandler.setPlaybackParameters(
      _playbackSpeed,
      _pitch,
    );
    if (!success) {
      // Fallback to just_audio native setSpeed when pitch plugin is unavailable.
      await _audioPlayer.setSpeed(_playbackSpeed);
    }

    notifyListeners();
  }

  Future<void> setPitch(double pitch) async {
    _pitch = pitch.clamp(0.5, 2.0);

    final success = await _audioHandler.setPlaybackParameters(
      _playbackSpeed,
      _pitch,
    );
    if (!success) {
      await _audioPlayer.setSpeed(_playbackSpeed);
    }

    notifyListeners();
  }

  Future<void> togglePitchCorrection() async {
    _pitchCorrection = !_pitchCorrection;
    final targetPitch = _pitchCorrection ? 1.0 : _playbackSpeed;
    _pitch = targetPitch.clamp(0.5, 2.0);

    final success = await _audioHandler.setPlaybackParameters(
      _playbackSpeed,
      _pitch,
    );
    if (!success) {
      await _audioPlayer.setSpeed(_playbackSpeed);
    }

    notifyListeners();
  }

  bool get hasSleepTimer => _sleepTimer != null;
  bool get sleepTimerEndCurrentSong => _sleepTimerEndCurrentSong;
  bool get sleepTimerFadeOut => _sleepTimerFadeOut;
  int get sleepTimerFadeDurationSeconds => _sleepTimerFadeDurationSeconds;

  Duration? get sleepTimerRemaining {
    if (_sleepTimerEnd == null) return null;
    final remaining = _sleepTimerEnd!.difference(DateTime.now());
    return remaining.isNegative ? Duration.zero : remaining;
  }

  void setSleepTimer(
    Duration duration, {
    bool endCurrentSong = false,
    bool fadeOut = false,
    int fadeDurationSeconds = 30,
  }) {
    _sleepTimer?.cancel();
    _sleepTimerFadeTimer?.cancel();
    _sleepTimerFadePeriodicTimer?.cancel();
    _sleepTimerFadePeriodicTimer = null;
    _sleepTimer = null;
    _sleepTimerEnd = null;
    _sleepTimerEndCurrentSong = endCurrentSong;
    _sleepTimerFadeOut = fadeOut;
    _sleepTimerFadeDurationSeconds = fadeDurationSeconds;

    if (duration > Duration.zero) {
      _sleepTimerEnd = DateTime.now().add(duration);

      if (fadeOut) {
        final fadeStart = duration - Duration(seconds: fadeDurationSeconds);
        if (fadeStart > Duration.zero) {
          _sleepTimerFadeTimer =
              Timer(fadeStart, () => _startFadeOut(fadeDurationSeconds));
        } else {
          _startFadeOut(fadeDurationSeconds);
        }
      }

      _sleepTimer = Timer(duration, () {
        if (endCurrentSong) {
          _sleepTimerEndCurrentSong = true;
          _sleepTimer = null;
          _sleepTimerEnd = null;
          notifyListeners();
        } else {
          _doSleepTimerStop();
        }
      });
    }
    notifyListeners();
  }

  void cancelSleepTimer() {
    setSleepTimer(Duration.zero);
  }

  void _startFadeOut([int fadeDurationSeconds = 30]) {
    _sleepTimerFadePeriodicTimer?.cancel();
    final steps = fadeDurationSeconds.clamp(5, 300);
    const stepDuration = Duration(seconds: 1);
    final originalVolume = _volume;
    int step = 0;
    _sleepTimerFadePeriodicTimer = Timer.periodic(stepDuration, (t) {
      step++;
      final newVolume = originalVolume * (1.0 - step / steps);
      _audioPlayer.setVolume(newVolume.clamp(0.0, 1.0));
      if (step >= steps) {
        t.cancel();
        _sleepTimerFadePeriodicTimer = null;
      }
    });
  }

  void _doSleepTimerStop() {
    _sleepTimerFadePeriodicTimer?.cancel();
    _sleepTimerFadePeriodicTimer = null;
    _audioPlayer.setVolume(_volume);
    pause();
    _sleepTimer = null;
    _sleepTimerEnd = null;
    _sleepTimerFadeOut = false;
    _sleepTimerFadeDurationSeconds = 30;
    _sleepTimerEndCurrentSong = false;
    notifyListeners();
  }

  Future<void> _cleanOldStreamCache() async {
    try {
      final cacheDir = await getTemporaryDirectory();
      final entities = cacheDir.listSync();
      final now = DateTime.now();
      for (final e in entities) {
        final name =
            e.uri.pathSegments.isNotEmpty ? e.uri.pathSegments.last : '';
        if (e is File &&
            name.startsWith('groovy_stream_') &&
            name.endsWith('.tmp')) {
          try {
            final stat = e.statSync();
            if (now.difference(stat.modified).inDays > 2) {
              e.deleteSync();
            }
          } catch (_) {}
        }
      }
      await _audioCacheService.cleanOldCacheFiles();
    } catch (_) {}
  }

  void _initializePlayer() {
    _configureAudioSession();

    _storageService.getVolume().then((savedVolume) {
      if (_isDisposed) return;
      _volume = savedVolume;
      _audioPlayer.setVolume(_volume);
      notifyListeners();
    });

    _storageService.getShuffleMode().then((saved) {
      if (_isDisposed) return;
      _shuffleEnabled = saved;
      notifyListeners();
    });

    // Resume any playlists that were queued for download but interrupted
    _offlineService.initialize().then((_) {
      if (_isDisposed) return;
      _offlineService.resumeIncompleteDownloads(_youtubeService);
    });

    _cleanOldStreamCache().catchError((_) {});
    _startTelemetryHeartbeat();

    _storageService.getRepeatMode().then((saved) {
      if (_isDisposed) return;
      _repeatMode =
          RepeatMode.values[saved.clamp(0, RepeatMode.values.length - 1)];
      notifyListeners();
    });

    _storageService.getGaplessPlayback().then((saved) {
      if (_isDisposed) return;
      _gaplessEnabled = saved;
      notifyListeners();
    });

    _storageService.getPlaybackHistory().then((history) {
      if (_isDisposed) return;
      _playbackHistory = history;
      notifyListeners();
    });

    _playerStateSub = _audioPlayer.playerStateStream.listen(
      (state) {
        // In remote-playback mode the local player is stopped/paused; ignore
        // its state so it doesn't overwrite the UPnP/Cast-managed values.
        if (_isRenderingRemotely) return;
        _checkAndEmitBuffering();

        final wasPlaying = _isPlaying;
        final bool isOptimisticLocalActive =
            _optimisticLocalPlayPauseState != null &&
                _optimisticLocalPlayPauseTime != null &&
                DateTime.now().difference(_optimisticLocalPlayPauseTime!) <
                    const Duration(milliseconds: 2500);

        if (isOptimisticLocalActive) {
          if (state.playing == _optimisticLocalPlayPauseState) {
            _isPlaying = state.playing;
            _optimisticLocalPlayPauseTime = null;
            _optimisticLocalPlayPauseState = null;
          }
          // While optimistic local play/pause is active and state.playing has not
          // caught up to the desired state yet (stale native events), do NOT revert _isPlaying!
        } else {
          final bool recentUserPause = _lastUserPauseTime != null &&
              DateTime.now().difference(_lastUserPauseTime!) <
                  const Duration(milliseconds: 1500);
          if (recentUserPause && state.playing) {
            // User explicitly requested pause; ignore stale native playing events
            // and enforce audio pause on the underlying player
            _isPlaying = false;
            _audioPlayer.pause().catchError((_) {});
            return; // skip notifyListeners — already done optimistically
          } else {
            // While a new track is loading (_isLoading == true), the native player
            // prepares the audio source and temporarily emits state.playing == false.
            // DO NOT flip _isPlaying to false during loading, as that would wrongly
            // mark playback as paused before play() is invoked!
            if (!_isLoading || state.playing) {
              _isPlaying = state.playing;
            }
            _optimisticLocalPlayPauseTime = null;
            _optimisticLocalPlayPauseState = null;
          }
        }

        if (state.playing || state.processingState == ProcessingState.ready) {
          _isLoading = false;
          _consecutiveAutoSkipFailures = 0;
        }

        if (wasPlaying != _isPlaying && !_reactivatingSession) {
          debugPrint(
              '[Player] ${_isPlaying ? '▶ Playing' : '⏸ Paused'} — "${_currentSong?.title ?? 'unknown'}" (${state.processingState.name})');
          _sendTelemetryHeartbeat(overridePlaying: _isPlaying);
        }

        // Manage desktop position polling timer (Windows and Linux)
        _manageDesktopPositionTimer();

        final bool userExplicitlyPaused = _lastUserPauseTime != null &&
            DateTime.now().difference(_lastUserPauseTime!) <
                const Duration(seconds: 3);

        final effDur = _duration.inMilliseconds > 0
            ? _duration
            : (_currentSong?.duration != null
                ? Duration(seconds: _currentSong!.duration!)
                : Duration.zero);

        final bool hasValidDuration = effDur > const Duration(seconds: 5);
        final bool isNearTrackEnd = hasValidDuration &&
            _position >= effDur - const Duration(milliseconds: 900) &&
            _position > const Duration(seconds: 2);

        final bool naturalTrackEnd = (wasPlaying &&
            !state.playing &&
            isNearTrackEnd &&
            !userExplicitlyPaused);

        final bool songMatches = _currentSong != null &&
            (_activeAudioSongId == null ||
             _isSameSongId(_activeAudioSongId, _currentSong!.id));

        final bool isGenuineTrackEnd = hasValidDuration
            ? (_position >= effDur - const Duration(seconds: 12) ||
               _position.inMilliseconds >= (effDur.inMilliseconds * 0.80))
            : (_position > const Duration(seconds: 15));

        if (songMatches &&
            ((state.processingState == ProcessingState.completed &&
                isGenuineTrackEnd) ||
            naturalTrackEnd)) {
          if (_currentSong != null &&
              _lastCompletedSongId != _currentSong!.id) {
            _lastCompletedSongId = _currentSong!.id;
            debugPrint(
                '[Player] ✓ Song completed (${naturalTrackEnd ? 'natural end of stream' : 'state.completed'}): "${_currentSong?.title ?? 'unknown'}"');
            _onSongComplete().catchError(
                (e) => debugPrint('[Player] _onSongComplete error: $e'));
          }
        } else if (state.processingState == ProcessingState.completed &&
            !isGenuineTrackEnd &&
            _currentSong != null &&
            !userExplicitlyPaused &&
            _isPlaying &&
            wasPlaying &&
            !_hasRetriedCurrentPlay &&
            _position > const Duration(seconds: 5)) {
          _hasRetriedCurrentPlay = true;
          // Premature EOF due to network/proxy chunk boundary in middle of track: auto-recover once without looping
          debugPrint(
              '[Player] ⚠️ Premature stream EOF at $_position of $effDur for "${_currentSong?.title}". Auto-recovering playback once...');
          final resumePos = _position;
          final songToResume = _currentSong;
          Future.microtask(() async {
            if (_isPlaying && !userExplicitlyPaused && _currentSong?.id == songToResume?.id) {
              try {
                await seek(resumePos);
                await play();
              } catch (e) {
                debugPrint(
                    '[Player] Standard resume failed ($e), reloading stream at position...');
                if (_isPlaying && !userExplicitlyPaused && _currentSong?.id == songToResume?.id && songToResume != null) {
                  await playSong(songToResume, initialPosition: resumePos, forcePlay: true);
                }
              }
            }
          });
        } else if (state.processingState == ProcessingState.completed && songMatches) {
          // Fallback: If completed and retry was already attempted or position didn't trigger above,
          // advance to next song instead of getting trapped in a restart loop!
          if (_currentSong != null && _lastCompletedSongId != _currentSong!.id) {
            _lastCompletedSongId = _currentSong!.id;
            debugPrint(
                '[Player] ✓ Song completed (fallback completion): "${_currentSong?.title ?? 'unknown'}"');
            _onSongComplete().catchError(
                (e) => debugPrint('[Player] _onSongComplete error: $e'));
          }
        }

        if (state.processingState == ProcessingState.buffering && !wasPlaying) {
          debugPrint(
              '[Player] ⟳ Buffering: "${_currentSong?.title ?? 'unknown'}"');
        }

        if (wasPlaying != _isPlaying && !_reactivatingSession) {
          notifyListeners();
          _updateAndroidAuto();
        }
      },
      onError: (error) {
        debugPrint('[Player] State stream error (usually harmless): $error');
      },
    );

    Duration? lastSystemUpdate;
    _positionSub = _audioPlayer
        .createPositionStream(
      minPeriod: const Duration(milliseconds: 50),
      maxPeriod: const Duration(milliseconds: 80),
    )
        .listen(
      (position) {
        // In remote-playback mode the local player sits idle at position zero;
        // ignore its ticks so they don't overwrite the UPnP/Cast position.
        if (_isRenderingRemotely) return;
        if (_currentSong == null ||
            _activeAudioSongId == null ||
            !_isSameSongId(_activeAudioSongId, _currentSong!.id)) {
          return;
        }

        _position = position;
        _positionController.add(position);
        _checkAndPreloadNextSong(position);

        final effDur = _duration.inMilliseconds > 0
            ? _duration
            : (_currentSong?.duration != null
                ? Duration(seconds: _currentSong!.duration!)
                : Duration.zero);
        if (!_isRenderingRemotely &&
            _isPlaying &&
            !_isTransitioningSong &&
            _currentSong != null &&
            _isSameSongId(_activeAudioSongId, _currentSong!.id) &&
            effDur > const Duration(seconds: 5) &&
            position >= effDur - const Duration(milliseconds: 300)) {
          if (_currentSong != null &&
              _lastCompletedSongId != _currentSong!.id) {
            _lastCompletedSongId = _currentSong!.id;
            debugPrint(
                '[Player Mobile] ✓ Position stream reached end of track: "${_currentSong?.title}" — advancing automatically');
            _onSongComplete().catchError(
                (e) => debugPrint('[Player] _onSongComplete error: $e'));
          }
        }

        if (lastSystemUpdate == null ||
            (position.inMilliseconds - lastSystemUpdate!.inMilliseconds).abs() >
                1000) {
          lastSystemUpdate = position;
          _updateAllServices();
        }
      },
      onError: (error) {
        debugPrint('Position stream error (can be ignored): $error');
      },
    );

    _bufferedPositionSub = _audioPlayer.bufferedPositionStream.listen(
      (buf) {
        if (_isRenderingRemotely) return;
        if (_currentSong == null ||
            _activeAudioSongId == null ||
            !_isSameSongId(_activeAudioSongId, _currentSong!.id)) {
          return;
        }
        _bufferedPosition = buf;
        _bufferedPositionController.add(buf);
      },
      onError: (_) {},
    );

    _durationSub = _audioPlayer.durationStream.listen(
      (duration) {
        // In remote-playback mode the local player has no loaded track; ignore
        // its duration so it doesn't zero out the UPnP/Cast duration.
        if (_isRenderingRemotely) return;

        if (duration != null && duration > Duration.zero) {
          _duration = duration;
        } else if (_currentSong?.duration != null &&
            _currentSong!.duration! > 0) {
          _duration = Duration(seconds: _currentSong!.duration!);
        } else {
          _duration = duration ?? Duration.zero;
        }
        notifyListeners();
        _updateAndroidAuto();
      },
      onError: (error) {
        debugPrint('Duration stream error (can be ignored): $error');
      },
    );

    _currentIndexSub = _audioPlayer.currentIndexStream.listen(
      (index) {
        if (index != null &&
            index != _currentIndex &&
            !_isRenderingRemotely &&
            _concatenatingSource != null) {
          _onCurrentIndexChanged(index).catchError((e) {
            debugPrint('[Player] _onCurrentIndexChanged error: $e');
          });
        }
      },
      onError: (error) {
        debugPrint('Current index stream error (can be ignored): $error');
      },
    );
  }

  StreamSubscription<void>? _becomingNoisySubscription;
  StreamSubscription<AudioInterruptionEvent>? _interruptionSubscription;
  StreamSubscription<AudioDevicesChangedEvent>? _devicesChangedSubscription;
  bool _wasPlayingBeforeInterruption = false;

  /// Configures AudioSession for mobile and desktop, enabling automatic pause
  /// on headphone disconnect (becoming noisy), resume on headphone reconnect,
  /// audio interruption handling (calls/alarms), and headset media controls.
  Future<void> _configureAudioSession() async {
    if (kIsWeb || (!Platform.isAndroid && !Platform.isIOS && !Platform.isMacOS)) {
      return;
    }
    try {
      final session = await AudioSession.instance;
      await session.configure(const AudioSessionConfiguration.music());
      debugPrint('[Player] AudioSession configured for music playback');

      // 1. Headphone disconnection ("Becoming Noisy"):
      // Automatically pause when wired/bluetooth headphones are unplugged or turned off
      await _becomingNoisySubscription?.cancel();
      _becomingNoisySubscription = session.becomingNoisyEventStream.listen((_) {
        debugPrint(
            '[AudioSession] Headset disconnected (becoming noisy) -> pausing');
        if (_isPlaying) {
          pause();
        }
      });

      // 2. Audio Interruption (calls, navigation ducking):
      await _interruptionSubscription?.cancel();
      _interruptionSubscription =
          session.interruptionEventStream.listen((event) {
        debugPrint(
            '[AudioSession] Interruption event: begin=${event.begin}, type=${event.type}');
        if (event.begin) {
          switch (event.type) {
            case AudioInterruptionType.duck:
              _audioPlayer.setVolume(_effectiveVolume * 0.3);
              break;
            case AudioInterruptionType.pause:
            case AudioInterruptionType.unknown:
              if (_isPlaying) {
                _wasPlayingBeforeInterruption = true;
                pause();
              }
              break;
          }
        } else {
          switch (event.type) {
            case AudioInterruptionType.duck:
              _audioPlayer.setVolume(_effectiveVolume);
              break;
            case AudioInterruptionType.pause:
              if (_wasPlayingBeforeInterruption) {
                _wasPlayingBeforeInterruption = false;
                play();
              }
              break;
            case AudioInterruptionType.unknown:
              break;
          }
        }
      });

      // 3. Audio devices changed (headphones connected):
      // When headphones are plugged in or Bluetooth audio connects, prime session
      await _devicesChangedSubscription?.cancel();
      _devicesChangedSubscription =
          session.devicesChangedEventStream.listen((event) {
        debugPrint(
            '[AudioSession] Audio devices changed. Added: ${event.devicesAdded.map((d) => d.name).toList()}');
        session.setActive(true).catchError((_) => false);
      });
    } catch (e) {
      debugPrint('[Player] AudioSession configuration failed: $e');
    }
  }

  final bool _audioFocusDenied = false;
  bool get audioFocusDenied => _audioFocusDenied;

  VoidCallback? onAudioFocusDenied;

  Future<void> _ensureAudioFocus(Future<void> Function() onGranted) async {
    try {
      if (!kIsWeb &&
          (Platform.isAndroid || Platform.isIOS || Platform.isMacOS)) {
        final session = await AudioSession.instance;
        await session.setActive(true);
      }
    } catch (_) {}
    await onGranted();
  }

  Future<void> _onSongComplete() async {
    if (_isTransitioningSong) return;
    _isTransitioningSong = true;

    try {
      final completedSong = _currentSong;
      debugPrint(
          '[Player] ✓ Song completed: "${completedSong?.title ?? 'unknown'}"');

      if (completedSong != null && completedSong.isLocal != true) {
        _youtubeService
            .scrobble(completedSong.id, submission: true)
            .catchError((e) {
          _offlineService.queueScrobble(completedSong.id, submission: true);
        });
      }

      if (completedSong != null && _recommendationService != null) {
        _recommendationService!.trackSongPlay(
          completedSong,
          durationPlayed: _duration.inSeconds,
          completed: true,
        );
      }

      if (_sleepTimerEndCurrentSong) {
        _doSleepTimerStop();
        return;
      }

      if (_concatenatingSource != null) {
        await _handleEndOfQueue();
        return;
      }

      if (_repeatMode == RepeatMode.one) {
        await seek(Duration.zero);
        await play();
      } else if (_currentIndex < _queue.length - 1 ||
          _repeatMode == RepeatMode.all ||
          _shuffleEnabled) {
        if (_youtubeService.isYoutube &&
            _currentIndex >= _queue.length - 2 &&
            completedSong != null) {
          _fetchAndQueueRadioTracks(completedSong).catchError((_) {});
        }
        await _playNextSongAutomatic();
      } else if (_youtubeService.isYoutube && completedSong != null) {
        List<Song> moreSimilar = [];
        try {
          moreSimilar = await _youtubeService
              .getSimilarSongs(completedSong.id, count: 20)
              .timeout(const Duration(seconds: 5), onTimeout: () => []);
        } catch (_) {}
        final existingIds = _queue.map((s) => s.id).toSet();
        final existingTitles =
            _queue.map((s) => SongTitleUtils.normalizeTitle(s.title)).toSet();
        existingTitles.add(SongTitleUtils.normalizeTitle(completedSong.title));

        final toAdd = <Song>[];
        for (final s in moreSimilar) {
          if (existingIds.contains(s.id)) continue;
          final norm = SongTitleUtils.normalizeTitle(s.title);
          if (norm.isNotEmpty && existingTitles.contains(norm)) continue;
          if (norm.isNotEmpty) existingTitles.add(norm);
          existingIds.add(s.id);
          toAdd.add(s);
        }

        if (toAdd.isNotEmpty) {
          _queue.addAll(toAdd);
          notifyListeners();
          _saveQueueState();
          await _playNextSongAutomatic();
        } else {
          await _handleEndOfQueue();
        }
      } else {
        await _handleEndOfQueue();
      }
    } finally {
      _isTransitioningSong = false;
    }
  }

  Future<void> _playNextSongAutomatic() async {
    if (_queue.isEmpty) {
      await _handleEndOfQueue();
      return;
    }

    int nextIndex = -1;

    if (_shuffleEnabled && _queue.length > 1) {
      _shuffleHistory.add(_currentSong?.id ?? '');
      if (_shuffleHistory.length > 50) _shuffleHistory.removeAt(0);
      int next = _nextShuffledIndex ?? -1;
      if (next < 0 || next == _currentIndex || next >= _queue.length) {
        do {
          next = Random().nextInt(_queue.length);
        } while (next == _currentIndex);
      }
      _nextShuffledIndex = null;
      nextIndex = next;
    } else if (_currentIndex < _queue.length - 1) {
      nextIndex = _currentIndex + 1;
    } else if (_repeatMode == RepeatMode.all && _queue.isNotEmpty) {
      nextIndex = 0;
    }

    // Skip over any consecutive tracks in queue that have the same song title as currentSong
    while (nextIndex >= 0 &&
        nextIndex < _queue.length &&
        _currentSong != null &&
        SongTitleUtils.areTitlesSame(_queue[nextIndex].title, _currentSong!.title)) {
      debugPrint('[Player] Skipping duplicate title track in queue: "${_queue[nextIndex].title}"');
      nextIndex++;
    }

    if (_repeatMode == RepeatMode.all && nextIndex >= _queue.length && _queue.isNotEmpty) {
      nextIndex = 0;
    }

    if (nextIndex >= 0 && nextIndex < _queue.length) {
      final nextSong = _queue[nextIndex];
      _currentIndex = nextIndex;
      _currentSong = nextSong;
      _activeAudioSongId = nextSong.id;
      _position = Duration.zero;
      _positionController.add(Duration.zero);
      _bufferedPosition = Duration.zero;
      _bufferedPositionController.add(Duration.zero);
      _duration = nextSong.duration != null
          ? Duration(seconds: nextSong.duration!)
          : Duration.zero;
      _isLoading = true;
      _lastPlaybackError = null;
      notifyListeners();
      _refreshArtworkUrl().catchError((_) {});
      _updateAndroidAuto();

      if (_youtubeService.isYoutube && nextIndex >= _queue.length - 2) {
        _fetchAndQueueRadioTracks(nextSong).catchError((_) {});
      }

      // Detach active audio song ID before stopping so any trailing idle/complete events from the previous track are safely ignored
      _activeAudioSongId = null;
      try {
        await _audioPlayer.stop();
      } catch (_) {}
      // Brief delay to allow native libmpv/audio pipeline to cleanly tear down old track
      await Future.delayed(const Duration(milliseconds: 150));

      await playSong(nextSong, startIndex: nextIndex, forcePlay: true);
    } else {
      await _handleEndOfQueue();
    }
  }

  Future<void> _handleEndOfQueue() async {
    if (_autoDjService.isEnabled) {
      await _addAutoDjSongs();

      if (_currentIndex < _queue.length - 1) {
        await _playNextSongAutomatic();
        return;
      }
    }
    _isPlaying = false;
    _isLoading = false;
    notifyListeners();
  }

  /// Plays a single song immediately and automatically populates the queue with similar / radio songs in the background.
  Future<void> playSongWithRadio(Song song, {bool forcePlay = true}) async {
    await playSong(song, forcePlay: forcePlay);

    _fetchAndQueueRadioTracks(song).catchError((e) {
      debugPrint('[Player] _fetchAndQueueRadioTracks error: $e');
    });
  }

  String? _inferGenreForSong(Song song) {
    if (song.genre != null && song.genre!.trim().isNotEmpty) {
      return song.genre!.trim();
    }
    for (final s in _queue) {
      if (s.genre != null && s.genre!.trim().isNotEmpty) {
        return s.genre!.trim();
      }
    }
    return YoutubeService.detectGenreInQuery('${song.title} ${song.artist ?? ''}');
  }

  Future<void> _fetchAndQueueRadioTracks(Song song) async {
    if (_currentSong?.id != song.id) return;
    try {
      final inferredGenre = _inferGenreForSong(song);
      final similar = await _youtubeService.getSimilarSongs(
        song.id,
        artist: song.artist,
        title: song.title,
        genre: inferredGenre,
        count: 25,
      );
      if (similar.isNotEmpty && _currentSong?.id == song.id) {
        final existingIds = _queue.map((s) => s.id).toSet();
        final existingTitles =
            _queue.map((s) => SongTitleUtils.normalizeTitle(s.title)).toSet();
        existingTitles.add(SongTitleUtils.normalizeTitle(song.title));

        final toAdd = <Song>[];
        for (final s in similar) {
          if (existingIds.contains(s.id)) continue;
          final norm = SongTitleUtils.normalizeTitle(s.title);
          if (norm.isNotEmpty && existingTitles.contains(norm)) continue;
          if (norm.isNotEmpty) existingTitles.add(norm);
          existingIds.add(s.id);
          toAdd.add(s);
        }

        if (toAdd.isNotEmpty) {
          _queue.addAll(toAdd);
          notifyListeners();
          _saveQueueState();
          debugPrint(
              '[Player] Radio queue populated with ${toAdd.length} distinct similar songs for "${song.title}"');
        }
      }
    } catch (e) {
      debugPrint('[Player] _fetchAndQueueRadioTracks failed: $e');
    }
  }

  void clearHistory() {
    _playbackHistory.clear();
    _storageService.clearPlaybackHistory();
    notifyListeners();
  }

  void _recordSongPlayback(Song song) {
    // 1. Maintain reactive in-memory playback history for 0ms UI update
    _playbackHistory.removeWhere((s) => s.id == song.id);
    _playbackHistory.insert(0, song);
    if (_playbackHistory.length > 200) {
      _playbackHistory = _playbackHistory.sublist(0, 200);
    }
    notifyListeners();

    if (_recommendationService != null) {
      _recommendationService!.trackSongPlay(
        song,
        durationPlayed: 0,
        completed: false,
      );
    }

    _storageService.addSongToHistory(song).catchError((e) {
      debugPrint('[Player] Error adding song to history: $e');
    });

    _storageService.getUserToken().then((token) {
      if (token != null && token.isNotEmpty) {
        GroovyApiService().recordHistory(token, song);
      }
      GroovyApiService().reportPlaybackState(
        token: token ?? '',
        song: song,
        isPlaying: true,
        position: _position.inSeconds,
        listenDeltaSeconds: 0,
        deviceId: _groovyConnectService?.localDeviceId,
      );
      _startTelemetryHeartbeat();
    }).catchError((_) {});
  }

  Future<void> playSong(
    Song song, {
    List<Song>? playlist,
    int? startIndex,
    Duration? initialPosition,
    bool forcePlay = false,
    bool isRetry = false,
  }) async {
    final currentGen = ++_playGeneration;
    final playStartTime = DateTime.now();

    final bool hasValidLoadedSource = _audioPlayer.audioSource != null &&
        _audioPlayer.processingState != ProcessingState.idle &&
        _lastPlaybackError == null;
    if (!forcePlay &&
        _activeAudioSongId == song.id &&
        !_isPlayingRadio &&
        initialPosition == null &&
        hasValidLoadedSource) {
      if (!_isPlaying) {
        await play();
      }
      return;
    }

    _isPlayingRadio = false;
    _currentRadioStation = null;

    // Groovy Connect mode: route playback directly to connected device (Spotify Connect style)
    if (_groovyConnectService?.isConnected == true) {
      final List<Song> targetPlaylist;
      final int targetIndex;
      if (playlist != null && playlist.isNotEmpty) {
        targetPlaylist = List.from(playlist);
        targetIndex =
            startIndex ?? targetPlaylist.indexWhere((s) => s.id == song.id);
      } else if (_queue.any((s) => s.id == song.id)) {
        targetPlaylist = List.from(_queue);
        targetIndex = startIndex ?? _queue.indexWhere((s) => s.id == song.id);
      } else {
        targetPlaylist = [song];
        targetIndex = 0;
      }

      final safeIndex = targetIndex >= 0 ? targetIndex : 0;
      _queue = targetPlaylist;
      _currentIndex = safeIndex;
      _currentSong = song;
      _position = initialPosition ?? Duration.zero;
      _duration = song.duration != null
          ? Duration(seconds: song.duration!)
          : Duration.zero;
      _remoteAnchorPosition = _position;
      _remoteAnchorTime = null;
      _optimisticRemoteSongId = song.id;
      _optimisticRemoteSongUntil =
          DateTime.now().add(const Duration(milliseconds: 12000));
      _isRenderingRemotely = true;
      _activeAudioSongId = song.id;
      _isPlaying = true;
      _isLoading = true;
      _audioHandler.setRemotePlayback(
        isRemote: true,
        volume: (_volume * 100).round(),
      );
      if (_audioPlayer.playing) {
        await _audioPlayer.stop();
      }
      _manageRemotePositionTicker();
      notifyListeners();
      _updateAndroidAuto();
      _updateAllServices();
      unawaited(() async {
        Song songToSend = song;
        if (song.isLocal != true &&
            (song.id.startsWith('dz_') ||
                !RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(song.id
                    .replaceFirst('ytmusic://', '')
                    .replaceFirst('yt_', '')))) {
          try {
            final resolvedYtId =
                await _youtubeService.resolveVideoIdForSong(song);
            if (resolvedYtId.isNotEmpty &&
                RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(resolvedYtId)) {
              songToSend = song.copyWith(
                id: resolvedYtId,
                coverArt: (song.coverArt == null || song.coverArt!.isEmpty)
                    ? resolvedYtId
                    : song.coverArt,
              );
            }
          } catch (_) {}
        }
        await _groovyConnectService!.sendPlaySong(
          songToSend,
          positionMs: initialPosition?.inMilliseconds ?? 0,
          queue: _queue,
          queueIndex: _currentIndex,
        );
      }());
      return;
    }

    debugPrint(
        '[Player] ▶ playSong: "${song.title}" by ${song.artist ?? 'unknown'} (id=${song.id} local=${song.isLocal})');

    // Instantly update queue, currentIndex, currentSong and UI synchronously before any async operations
    if (playlist != null) {
      _queue = List.from(playlist);
      _currentIndex = startIndex ?? playlist.indexWhere((s) => s.id == song.id);
      if (_currentIndex == -1) _currentIndex = 0;
      _shuffleHistory.clear();
      _shuffleForwardHistory.clear();
    } else if (_queue.isEmpty || !_queue.any((s) => s.id == song.id)) {
      _queue = [song];
      _currentIndex = 0;
      _shuffleHistory.clear();
      _shuffleForwardHistory.clear();
    } else {
      _currentIndex = startIndex ?? _queue.indexWhere((s) => s.id == song.id);
    }

    _currentSong = song;
    _activeAudioSongId = song.id;
    _lastCompletedSongId = null;
    _lastPreloadedSongId = null;
    _resolvedArtworkUrl = null;
    _resolvedArtworkSongId = null;
    _position = initialPosition ?? Duration.zero;
    _positionController.add(_position);
    _bufferedPosition = Duration.zero;
    _bufferedPositionController.add(Duration.zero);
    _manageDesktopPositionTimer();
    if (song.duration != null && song.duration! > 0) {
      _duration = Duration(seconds: song.duration!);
    } else {
      _duration = Duration.zero;
    }
    _isPlaying = true;
    _isLoading = true;
    _lastPlaybackError = null; // clear previous error on new play attempt
    _lastUserPauseTime = null; // clear pause intent on new song play
    _consecutiveAutoSkipFailures = 0; // reset consecutive failure counter on manual track play
    _lastManualSkipTime = DateTime.now();
    if (!isRetry) {
      _hasRetriedCurrentPlay = false;
    }
    notifyListeners();
    // Defer DB/storage writes slightly so transition animation frames stay completely smooth
    Future.delayed(const Duration(milliseconds: 350), () {
      if (currentGen == _playGeneration && !_isDisposed) {
        _recordSongPlayback(song);
        _saveQueueState();
      }
    });

    // Arm self-healing watchdog timer to ensure player never hangs in loading state
    _loadingWatchdogTimer?.cancel();
    _loadingWatchdogTimer = Timer(const Duration(seconds: 14), () {
      final bool userPaused = !_isPlaying ||
          (_lastUserPauseTime != null &&
              DateTime.now().difference(_lastUserPauseTime!) < const Duration(seconds: 30));
      if (currentGen == _playGeneration && _isLoading && !userPaused) {
        debugPrint('[Player Watchdog] ⚠️ Playback stalled in loading state for 14s. Auto-recovering...');
        _isLoading = false;
        notifyListeners();
        if (_queue.isNotEmpty && hasNext) {
          skipNext();
        } else {
          _isPlaying = false;
          _activeAudioSongId = null;
          notifyListeners();
        }
      }
    });

    // Cancel any previous stream extraction so old processes do not waste CPU or starve UI
    YtDlpService().cancelCurrentExtraction();

    // Fast-start: immediately launch background stream resolution
    // so network and extraction run in parallel while Flutter stops previous audio and prepares playback
    Future<String>? earlyResolutionFuture;
    if (song.isLocal != true) {
      final cleanId =
          song.id.replaceFirst('ytmusic://', '').replaceFirst('yt_', '').trim();
      if (RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(cleanId)) {
        YtDlpService().warmUpStreamCache(cleanId);
      } else {
        earlyResolutionFuture = _youtubeService.resolveVideoIdForSong(song).then((id) {
          if (id.isNotEmpty && RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(id)) {
            YtDlpService().warmUpStreamCache(id);
          }
          return id;
        }).catchError((_) => '');
      }
    }

    // Immediately report live playback presence to backend
    _startTelemetryHeartbeat();
    _sendTelemetryHeartbeat(overridePlaying: true);

    // Immediately publish song info to lockscreen / notification widget
    _updateAndroidAuto();
    _refreshArtworkUrl().catchError((_) {});

    // Silence previous audio cleanly before loading next source so rapid skips
    // never race a trailing pause() against the new track's play().
    try {
      if (_audioPlayer.playing) {
        await _audioPlayer
            .pause()
            .timeout(const Duration(milliseconds: 120))
            .catchError((_) {});
      }
    } catch (_) {}
    if (currentGen != _playGeneration) return;

    try {
      // If song has a non-YouTube ID (e.g. from Deezer dz_...), resolve real YouTube ID early
      if (song.isLocal != true &&
          (song.id.startsWith('dz_') ||
              !RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(song.id
                  .replaceFirst('ytmusic://', '')
                  .replaceFirst('yt_', '')))) {
        try {
          final resolvedYtId = (earlyResolutionFuture != null)
              ? await earlyResolutionFuture
              : await _youtubeService.resolveVideoIdForSong(song);
          if (resolvedYtId.isNotEmpty &&
              RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(resolvedYtId)) {
            YtDlpService().warmUpStreamCache(resolvedYtId);
            final updatedSong = song.copyWith(
              id: resolvedYtId,
              coverArt: (song.coverArt == null || song.coverArt!.isEmpty)
                  ? resolvedYtId
                  : song.coverArt,
            );
            final oldId = song.id;
            final qIdx = _queue.indexWhere((s) => s.id == oldId);
            if (qIdx != -1) {
              _queue[qIdx] = updatedSong;
            }
            _replaceIdInShuffleHistory(oldId, resolvedYtId);
            song = updatedSong;
            if (_currentSong?.id == oldId || _currentSong?.id == updatedSong.id) {
              _currentSong = updatedSong;
              _activeAudioSongId = updatedSong.id;
              notifyListeners();
            }
          }
        } catch (_) {}
      }
      if (currentGen != _playGeneration) return;

      if (_castService.isConnected) {
        if (_audioPlayer.playing) await _audioPlayer.stop();

        String playUrl;
        try {
          playUrl = await _localMediaStreamService.getPlaybackUrlForTv(song);
        } catch (e) {
          debugPrint('Cast: fallback to direct stream resolution: $e');
          playUrl = song.isLocal == true && song.path != null
              ? Uri.file(song.path!).toString()
              : await _youtubeService.resolveStreamUrlAsync(song);
        }
        if (currentGen != _playGeneration) return;

        final coverUrl = _localMediaStreamService.getCoverArtUrlForTv(song) ??
            (song.isLocal == true && song.coverArt != null
                ? song.coverArt!
                : _youtubeService.getCoverArtUrl(song.coverArt ?? song.id));

        await _castService.loadMedia(
          url: playUrl,
          title: song.title,
          artist: song.artist ?? 'Unknown Artist',
          imageUrl: coverUrl,
          albumName: song.album,
          trackNumber: song.track,
          duration:
              song.duration != null ? Duration(seconds: song.duration!) : null,
          autoPlay: true,
        );
        if (currentGen != _playGeneration) return;
        _isRenderingRemotely = true;
        _activeAudioSongId = song.id;
        _isPlaying = true;
      } else if (_upnpService.isConnected) {
        _upnpWasPlaying = false;
        debugPrint(
          'UPnP: playSong() taking UPnP branch, isConnected=${_upnpService.isConnected}',
        );
        if (_audioPlayer.playing) await _audioPlayer.stop();

        String playUrl;
        try {
          playUrl = await _localMediaStreamService.getPlaybackUrlForTv(song);
        } catch (e) {
          debugPrint('UPnP: fallback to direct stream resolution: $e');
          playUrl = song.isLocal == true && song.path != null
              ? Uri.file(song.path!).toString()
              : await _youtubeService.resolveStreamUrlAsync(song);
        }
        if (currentGen != _playGeneration) return;

        try {
          final mimeType = _localMediaStreamService.getMimeTypeForTv(song);
          final coverArt = _localMediaStreamService.getCoverArtUrlForTv(song) ??
              (song.coverArt != null
                  ? _youtubeService.getCoverArtUrl(song.coverArt, size: 0)
                  : null);

          final success = await _upnpService.loadAndPlay(
            url: playUrl,
            title: song.title,
            artist: song.artist ?? 'Unknown Artist',
            album: song.album,
            albumArtUrl: coverArt,
            durationSecs: song.duration,
            contentType: mimeType,
          );
          if (!success) {
            _upnpService.disconnect();
            debugPrint(
                'UPnP playback failed (retries exhausted), disconnected');
            return;
          }
        } catch (e) {
          _upnpService.disconnect();
          debugPrint('UPnP playback failed, disconnected: $e');
          rethrow;
        }
        if (currentGen != _playGeneration) return;
        _isRenderingRemotely = true;
        _activeAudioSongId = song.id;
        _isPlaying = true;
      } else {
        _isRenderingRemotely = false;

        var youtubeSource = song.isLocal != true
            ? await _youtubeService.getYoutubeAudioSource(song)
            : null;

        if (youtubeSource == null &&
            !kIsWeb &&
            (Platform.isWindows || Platform.isLinux || Platform.isMacOS) &&
            song.isLocal != true) {
          // If initial desktop resolution was null (e.g. yt-dlp binary was just completing download), retry
          await Future.delayed(const Duration(milliseconds: 500));
          if (currentGen != _playGeneration) return;
          youtubeSource = await _youtubeService.getYoutubeAudioSource(song);
        }

        if (currentGen != _playGeneration) {
          debugPrint(
              '[Player] Aborting superseded play request for "${song.title}"');
          return;
        }

        bool loadedSuccessfully = false;
        if (youtubeSource != null) {
          _concatenatingSource = null;
          unawaited(_ensureAudioFocus(() async {}));
          try {
            await _audioPlayer
                .setAudioSource(
                  youtubeSource,
                  initialPosition: initialPosition ?? Duration.zero,
                )
                .timeout(const Duration(seconds: 18));
            loadedSuccessfully = true;
          } catch (sourceErr) {
            debugPrint('[Player] Primary youtubeSource error ($sourceErr), invalidating cache & trying fresh stream fallback...');
            YtDlpService().invalidateCache(song.id);
            if (currentGen != _playGeneration) return;
          }
        }

        if (loadedSuccessfully) {
          if (currentGen != _playGeneration) return;
          final pausedAfterStart = _lastUserPauseTime != null &&
              _lastUserPauseTime!.isAfter(playStartTime);
          if (pausedAfterStart) {
            debugPrint('[Player] User explicitly paused while loading "${song.title}". Leaving paused.');
            _isPlaying = false;
            _isLoading = false;
            _loadingWatchdogTimer?.cancel();
            notifyListeners();
            return;
          }

          // Guard against stale native playing=false events while engine starts playback
          _optimisticLocalPlayPauseState = true;
          _optimisticLocalPlayPauseTime = DateTime.now();
          unawaited(_audioPlayer.setVolume(_effectiveVolume));
          unawaited(_applyReplayGain(song));

          // just_audio's play() Future may stay pending until pause/completion on Android,
          // so never block _isLoading=false or recovery checks behind awaiting play().
          unawaited(_audioPlayer.play().catchError((e) {
            debugPrint('[Player] Error during play(): $e');
          }));
          if (currentGen != _playGeneration) return;
          if (_lastUserPauseTime != null && _lastUserPauseTime!.isAfter(playStartTime)) {
            _isPlaying = false;
            _isLoading = false;
            _checkAndEmitBuffering();
            _loadingWatchdogTimer?.cancel();
            unawaited(_audioPlayer.pause().catchError((_) {}));
            notifyListeners();
            return;
          }
          _isPlaying = true;
          _isLoading = false;
          _checkAndEmitBuffering();
          _loadingWatchdogTimer?.cancel();
          _manageDesktopPositionTimer();
          notifyListeners();

          // Safety check: if native player stayed paused/ready/idle after play(), re-trigger play()
          // so the user never has to manually press Pause -> Play.
          Future.delayed(const Duration(milliseconds: 180), () {
            if (currentGen == _playGeneration &&
                _isPlaying &&
                !_audioPlayer.playing &&
                _lastUserPauseTime == null) {
              _audioPlayer.play().catchError((_) {});
            }
          });
          Future.delayed(const Duration(milliseconds: 700), () async {
            if (currentGen == _playGeneration &&
                _isPlaying &&
                !_audioPlayer.playing &&
                _lastUserPauseTime == null) {
              if (_audioPlayer.processingState == ProcessingState.idle) {
                debugPrint('[Player] Auto-recovering silent idle state after play()...');
                await _prepareCurrentSong();
              }
              if (currentGen == _playGeneration && _isPlaying && _lastUserPauseTime == null) {
                unawaited(_audioPlayer.play().catchError((_) {}));
              }
            }
          });

          // Instant Preload: batch-warm next 6 queue tracks & prepare next track immediately after playback starts
          if (_queue.length > 1) {
            final batchIds = _queue
                .skip((_currentIndex + 1).clamp(0, _queue.length))
                .take(6)
                .where((s) => s.isLocal != true)
                .map((s) => s.id)
                .toList();
            if (batchIds.isNotEmpty) {
              YtDlpService().prewarmCloudBatch(batchIds);
            }
          }
          Future.delayed(const Duration(milliseconds: 600), () {
            if (currentGen != _playGeneration || !_isPlaying || _isDisposed) return;
            final nextSongToPreload = _getNextSongToPreload();
            if (nextSongToPreload != null && nextSongToPreload.id != _currentSong?.id) {
              _lastPreloadedSongId = nextSongToPreload.id;
              _preloadSong(nextSongToPreload);
            }
            _preResolveUpcomingQueue();
          });

          // Background auto-cache on Desktop for subsequent 0ms instant plays from disk.
          // Defer by 3s so initial libmpv audio buffering gets full network bandwidth.
          if (!kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
            if (song.isLocal != true && _audioCacheService.getCachedSongFileSync(song.id) == null) {
              Future.delayed(const Duration(seconds: 3), () {
                if (currentGen == _playGeneration && _isPlaying) {
                  unawaited(_audioCacheService.preloadSong(song, _youtubeService));
                }
              });
            }
          }

          // Re-enforce volume shortly after play begins so libmpv/audio device never remains at volume 0
          Future.delayed(const Duration(milliseconds: 60), () {
            if (currentGen == _playGeneration && _isPlaying) {
              _audioPlayer.setVolume(_effectiveVolume).catchError((_) {});
            }
          });
        } else if (_youtubeService.isYoutube) {
          _concatenatingSource = null;
          final String playUrl;
          Map<String, String>? headers;
          if (song.isLocal == true && song.path != null) {
            playUrl = Uri.file(song.path!).toString();
          } else {
            final offlinePath = _offlineService.getLocalPath(song.id);
            if (offlinePath != null) {
              playUrl = 'file://$offlinePath';
            } else {
              final streamInfo = await _youtubeService.resolveStreamInfoAsync(song, forceRefresh: true);
              playUrl = streamInfo.url;
              headers = streamInfo.headers;
            }
          }
          if (currentGen != _playGeneration) return;
          unawaited(_ensureAudioFocus(() async {}));
          final isDesktop = !kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS);
          if (headers != null && headers.isNotEmpty && !isDesktop) {
            await _audioPlayer
                .setAudioSource(
                  AudioSource.uri(
                    Uri.parse(playUrl),
                    headers: headers,
                    tag: song.id,
                  ),
                  initialPosition: initialPosition ?? Duration.zero,
                )
                .timeout(const Duration(seconds: 18));
          } else {
            await _audioPlayer
                .setUrl(
                  playUrl,
                  initialPosition: initialPosition ?? Duration.zero,
                )
                .timeout(const Duration(seconds: 18));
          }
          if (currentGen != _playGeneration) return;

          if (_lastUserPauseTime != null && _lastUserPauseTime!.isAfter(playStartTime)) {
            debugPrint('[Player] User explicitly paused while loading "${song.title}". Leaving paused.');
            _isPlaying = false;
            _isLoading = false;
            _loadingWatchdogTimer?.cancel();
            notifyListeners();
            return;
          }

          // Await ReplayGain and restore effective volume on the newly loaded audio stream
          await _applyReplayGain(song);
          await _audioPlayer.setVolume(_effectiveVolume);

          unawaited(_audioPlayer.play().catchError((e) {
            debugPrint('[Player] Error during play(): $e');
          }));
          _isPlaying = true;
          _isLoading = false;
          _checkAndEmitBuffering();
          _loadingWatchdogTimer?.cancel();
          _manageDesktopPositionTimer();
          notifyListeners();

          // Re-enforce volume shortly after play begins
          Future.delayed(const Duration(milliseconds: 60), () {
            if (currentGen == _playGeneration && _isPlaying) {
              _audioPlayer.setVolume(_effectiveVolume).catchError((_) {});
            }
          });
        } else if (_gaplessEnabled) {
          try {
            await _buildAndSetConcatenatingSource(
              initialIndex: _currentIndex,
              initialPosition: initialPosition ?? Duration.zero,
              playGeneration: currentGen,
            ).timeout(const Duration(seconds: 18));
          } catch (e) {
            if (!_hasPlayedOnce) {
              debugPrint(
                'First playback failed (Android 16 Media3 issue), retrying: $e',
              );
              await Future.delayed(const Duration(milliseconds: 100));
              await _buildAndSetConcatenatingSource(
                initialIndex: _currentIndex,
                initialPosition: initialPosition ?? Duration.zero,
                playGeneration: currentGen,
              ).timeout(const Duration(seconds: 18));
              _hasPlayedOnce = true;
            } else {
              rethrow;
            }
          }
          if (currentGen != _playGeneration) return;
          await _audioPlayer.seek(initialPosition ?? Duration.zero);
          await _applyReplayGain(song);
          await _ensureAudioFocus(() async {
            unawaited(_audioPlayer.play().catchError((e) {
              debugPrint('[Player] Error during play(): $e');
            }));
          });
        } else {
          final String playUrl;
          if (song.isLocal == true && song.path != null) {
            playUrl = Uri.file(song.path!).toString();
          } else {
            final offlinePath = _offlineService.getLocalPath(song.id);
            if (offlinePath != null) {
              playUrl = 'file://$offlinePath';
            } else {
              final maxBitRate = _transcodingService.enabled
                  ? _transcodingService.currentBitRate
                  : null;
              final format = _transcodingService.enabled
                  ? _transcodingService.format
                  : null;
              playUrl = _youtubeService.getStreamUrl(song.id,
                  maxBitRate: maxBitRate, format: format);
            }
          }
          if (currentGen != _playGeneration) return;
          if (song.isLocal == true ||
              _offlineService.getLocalPath(song.id) != null ||
              (!kIsWeb &&
                  (Platform.isWindows ||
                      Platform.isLinux ||
                      Platform.isMacOS))) {
            await _audioPlayer
                .setUrl(
                  playUrl,
                  initialPosition: initialPosition ?? Duration.zero,
                )
                .timeout(const Duration(seconds: 18));
          } else {
            final cacheDir = await getTemporaryDirectory();
            final cacheFile = File(
              '${cacheDir.path}/groovy_stream_${song.id.hashCode}.tmp',
            );
            // ignore: experimental_member_use
            await _audioPlayer
                .setAudioSource(
                  // ignore: experimental_member_use
                  LockCachingAudioSource(
                    Uri.parse(playUrl),
                    cacheFile: cacheFile,
                    tag: song.id,
                  ),
                  initialPosition: initialPosition ?? Duration.zero,
                )
                .timeout(const Duration(seconds: 18));
          }
          if (currentGen != _playGeneration) return;
          await _applyReplayGain(song);
          await _ensureAudioFocus(() async {
            unawaited(_audioPlayer.play().catchError((e) {
              debugPrint('[Player] Error during play(): $e');
            }));
          });
        }
      }

      if (currentGen != _playGeneration) return;

      if (song.isLocal != true) {
        if (_offlineService.isOfflineMode) {
          _offlineService.queueScrobble(song.id, submission: false);
        } else {
          _youtubeService.scrobble(song.id, submission: false).catchError((e) {
            _offlineService.queueScrobble(song.id, submission: false);
          });

          _offlineService
              .flushPendingScrobbles(_youtubeService)
              .catchError((e) {
            debugPrint('Scrobble flush failed: $e');
          });
        }
      }

      _recordSongPlayback(song);
      _activeAudioSongId = song.id;

      _hasRetriedCurrentPlay = false;
      _consecutiveAutoSkipFailures = 0;
      _updateAndroidAuto();

      // Preload next track in background for instantaneous (0ms) transition
      final nextSongToPreload = _getNextSongToPreload();
      if (nextSongToPreload != null &&
          nextSongToPreload.id != _currentSong?.id) {
        _lastPreloadedSongId = nextSongToPreload.id;
        _preloadSong(nextSongToPreload);
      }
    } catch (e) {
      // If this playSong call has been superseded by a newer play request (e.g. user passed/returned tracks),
      // do NOT report error, do NOT retry, and do NOT stop the audio player.
      if (currentGen != _playGeneration) {
        debugPrint(
            '[Player] Ignoring error for superseded play request "${song.title}": $e');
        return;
      }

      // Ignore normal audio cancellation/abort/interruption exceptions caused by rapid skipping or stopping
      final errorStr = e.toString().toLowerCase();
      final isInterrupted = errorStr.contains('abort') ||
          errorStr.contains('interrupted') ||
          errorStr.contains('cancelled') ||
          errorStr.contains('canceled') ||
          errorStr.contains('superseded') ||
          errorStr.contains('busy') ||
          errorStr.contains('stopped') ||
          errorStr.contains('loading') ||
          errorStr.contains('bad state') ||
          errorStr.contains('idle');
      if (isInterrupted) {
        debugPrint(
            '[Player] Audio interruption/transition error for "${song.title}": $e');
        if (currentGen == _playGeneration) {
          if (!_hasRetriedCurrentPlay) {
            _hasRetriedCurrentPlay = true;
            debugPrint('[Player] Player engine was busy during rapid transition. Re-arming and retrying "${song.title}"...');
            await Future.delayed(const Duration(milliseconds: 250));
            if (currentGen != _playGeneration) return;
            try {
              await _audioPlayer.stop().timeout(const Duration(milliseconds: 200));
            } catch (_) {}
            if (currentGen != _playGeneration) return;
            await playSong(song, playlist: playlist, startIndex: startIndex, forcePlay: true, isRetry: true);
            return;
          }
          _isLoading = false;
          _loadingWatchdogTimer?.cancel();
          notifyListeners();
        }
        return;
      }

      debugPrint('[Player] ✗ Error playing song "${song.title}": $e');
      if (song.isLocal != true && !_hasRetriedCurrentPlay) {
        _hasRetriedCurrentPlay = true;
        final cleanId = song.id.replaceFirst('ytmusic://', '').replaceFirst('yt_', '').trim();
        YtDlpService().invalidateCache(cleanId);
        final resolvedId = await _youtubeService.resolveVideoIdForSong(song).catchError((_) => '');
        if (resolvedId.isNotEmpty) {
          YtDlpService().invalidateCache(resolvedId);
        }
        debugPrint(
            '[Player] Retrying playSong for "${song.title}" once with fresh cache...');
        await Future.delayed(const Duration(milliseconds: 300));
        if (currentGen != _playGeneration) return;
        await playSong(song, playlist: playlist, startIndex: startIndex, isRetry: true);
        return;
      }
      _hasRetriedCurrentPlay = false;
      _isPlaying = false;
      _isLoading = false;
      _loadingWatchdogTimer?.cancel();
      _activeAudioSongId = null;
      _position = Duration.zero;
      notifyListeners();
      // Expose the error to the UI so a SnackBar / toast can be shown.
      _lastPlaybackError =
          'No se pudo reproducir "${song.title}". Verifica tu conexión a internet.';
      onPlaybackError?.call(_lastPlaybackError!);
      try {
        await _audioPlayer.stop().timeout(const Duration(milliseconds: 500));
      } catch (_) {}
      _updateAndroidAuto();

      // Graceful queue auto-recovery: advance to next track in queue so playback never freezes dead.
      _consecutiveAutoSkipFailures++;
      final wasRecentlySkippedManually = _lastManualSkipTime != null &&
          DateTime.now().difference(_lastManualSkipTime!) < const Duration(seconds: 2);
      if (!wasRecentlySkippedManually &&
          _queue.isNotEmpty &&
          hasNext) {
        final maxAutoSkips = min(8, _queue.length);
        if (_consecutiveAutoSkipFailures <= maxAutoSkips) {
          debugPrint(
              '[Player] Song "${song.title}" unplayable (failure #$_consecutiveAutoSkipFailures). Auto-skipping to next track...');
          Future.delayed(const Duration(milliseconds: 500), () {
            final bool userExplicitlyPaused = _lastUserPauseTime != null &&
                DateTime.now().difference(_lastUserPauseTime!) < const Duration(seconds: 3);
            if (currentGen == _playGeneration && !userExplicitlyPaused && !wasRecentlySkippedManually) {
              skipNext();
            }
          });
        } else {
          debugPrint(
              '[Player] Halting auto-skip after $_consecutiveAutoSkipFailures consecutive failures.');
          _isLoading = false;
          _isPlaying = false;
          _consecutiveAutoSkipFailures = 0;
          _activeAudioSongId = null;
          try {
            await _audioPlayer.stop().timeout(const Duration(milliseconds: 500));
          } catch (_) {}
          notifyListeners();
        }
      } else if (wasRecentlySkippedManually) {
        _consecutiveAutoSkipFailures = 0;
        _isLoading = false;
        _isPlaying = false;
        notifyListeners();
      }
    } finally {
      if (currentGen == _playGeneration) {
        _loadingWatchdogTimer?.cancel();
        _isLoading = false;
        notifyListeners();
      }
    }
  }

  Future<void> playRadioStation(RadioStation station) async {
    if (_isPlayingRadio && _currentRadioStation?.id == station.id) {
      await togglePlayPause();
      return;
    }

    _isLoading = true;
    notifyListeners();

    try {
      _currentSong = null;
      _queue = [];
      _currentIndex = -1;
      _isPlayingRadio = true;
      _isRenderingRemotely = false; // radio always plays locally
      _currentRadioStation = station;
      _position = Duration.zero;
      _duration = Duration.zero;

      try {
        await _audioPlayer.setUrl(station.streamUrl);
      } catch (e) {
        if (!_hasPlayedOnce) {
          debugPrint(
            'First radio playback failed (Android 16 Media3 issue), retrying: $e',
          );
          await Future.delayed(const Duration(milliseconds: 100));
          await _audioPlayer.setUrl(station.streamUrl);
          _hasPlayedOnce = true;
        } else {
          rethrow;
        }
      }

      await _audioPlayer.setVolume(_volume);

      await _ensureAudioFocus(() async {
        unawaited(_audioPlayer.play().catchError((e) {
          debugPrint('[Player] Error playing radio: $e');
        }));
      });

      _updateSystemServicesForRadio(station);
    } catch (e) {
      debugPrint('Error playing radio station: $e');
      _isPlaying = false;
      _isPlayingRadio = false;
      _currentRadioStation = null;
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  void stopRadio() {
    if (_isPlayingRadio) {
      _audioPlayer.stop();
      _isPlayingRadio = false;
      _currentRadioStation = null;
      _activeAudioSongId = null;
      _isPlaying = false;

      notifyListeners();
    }
  }

  void _updateSystemServicesForRadio(RadioStation station) {
    _windowsService.updatePlaybackState(
      song: null,
      isPlaying: true,
      position: Duration.zero,
      duration: Duration.zero,
      artworkUrl: null,
    );
  }

  Future<void> play() async {
    // 1. Clear pause timestamp so stream listener never re-pauses playback
    _lastUserPauseTime = null;

    // 2. Instant optimistic UI toggle (0ms latency)
    _isPlaying = true;
    _optimisticLocalPlayPauseState = true;
    _optimisticLocalPlayPauseTime = DateTime.now();
    notifyListeners();
    _updateAndroidAuto();
    _startTelemetryHeartbeat();
    _sendTelemetryHeartbeat(overridePlaying: true);

    if (_groovyConnectService?.isConnected == true) {
      final connected = _groovyConnectService!.connectedDevice;
      if (connected == null) {
        debugPrint(
            '[PlayerProvider] Remote device is disconnected or unreachable. Falling back to local playback.');
        _groovyConnectService!.disconnect();
        disableGroovyConnectRemote();
      } else {
        _isRenderingRemotely = true;
        _optimisticRemotePlayPauseState = true;
        _optimisticRemotePlayPauseUntil =
            DateTime.now().add(const Duration(milliseconds: 3000));
        _remoteAnchorPosition = _position;
        _remoteAnchorTime = DateTime.now();
        _manageRemotePositionTicker();
        unawaited(_groovyConnectService!.sendControl('play'));
        return;
      }
    }
    if (_castService.isConnected) {
      await _castService.play();
    } else if (_upnpService.isConnected) {
      await _upnpService.play();
    } else {
      // If no song is selected yet but queue has songs, start first/saved queue song
      if (_currentSong == null && _queue.isNotEmpty) {
        final targetIndex =
            (_currentIndex >= 0 && _currentIndex < _queue.length)
                ? _currentIndex
                : 0;
        await playSong(_queue[targetIndex],
            playlist: _queue, startIndex: targetIndex);
        return;
      }

      if (_currentSong == null && _audioPlayer.audioSource == null) {
        _isPlaying = false;
        notifyListeners();
        return;
      }

      // After app restart, or if playback stalled/disconnected while paused,
      // prepare the audio source if missing, idle, or completed.
      final state = _audioPlayer.playerState.processingState;
      if (_currentSong != null &&
          (_audioPlayer.audioSource == null ||
              state == ProcessingState.idle ||
              state == ProcessingState.completed)) {
        await _prepareCurrentSong();
      }
      await _ensureAudioFocus(() async {
        // Ensure volume is properly restored to effective volume before playing
        await _audioPlayer.setVolume(_effectiveVolume);
        unawaited(_audioPlayer.play().catchError((e) {
          debugPrint('[Player] Error during play(): $e');
        }));
      });
      _manageDesktopPositionTimer();
    }
  }

  Future<void> pause() async {
    // 1. Instant optimistic UI toggle (0ms latency)
    _isPlaying = false;
    _isLoading = false;
    _loadingWatchdogTimer?.cancel();
    _loadingWatchdogTimer = null;
    _wasPlayingBeforeInterruption = false;
    _lastUserPauseTime = DateTime.now();
    _optimisticLocalPlayPauseState = false;
    _optimisticLocalPlayPauseTime = DateTime.now();
    _windowsPositionTimer?.cancel();
    _windowsPositionTimer = null;
    _lastPolledPosition = null;
    notifyListeners();
    _updateAndroidAuto();
    _telemetryTimer?.cancel();
    _sendTelemetryHeartbeat(overridePlaying: false);

    if (_isRenderingRemotely || _groovyConnectService?.isConnected == true) {
      final connected = _groovyConnectService?.connectedDevice;
      if (connected == null) {
        debugPrint(
            '[PlayerProvider] Remote device is disconnected or unreachable. Falling back to local playback.');
        _groovyConnectService?.disconnect();
        disableGroovyConnectRemote();
      } else {
        _isRenderingRemotely = true;
        _optimisticRemotePlayPauseState = false;
        _optimisticRemotePlayPauseUntil =
            DateTime.now().add(const Duration(milliseconds: 3000));
        _remoteAnchorPosition = _position;
        _remoteAnchorTime = null;
        _manageRemotePositionTicker();
        unawaited(_groovyConnectService!.sendControl('pause'));
        return;
      }
    }

    if (_castService.isConnected) {
      await _castService.pause();
    } else if (_upnpService.isConnected) {
      await _upnpService.pause();
    } else {
      try {
        await _audioPlayer.pause();
      } catch (e) {
        debugPrint('[Player] Error pausing local audio: $e');
      }
    }
  }

  Future<void> stop() async {
    if (_groovyConnectService?.isConnected == true) {
      _isRenderingRemotely = true;
      _isPlaying = false;
      notifyListeners();
      _updateAndroidAuto();
      unawaited(_groovyConnectService!.sendControl('pause'));
      return;
    }
    _telemetryTimer?.cancel();
    _sendTelemetryHeartbeat(overridePlaying: false);
    _isLoading = false;
    _loadingWatchdogTimer?.cancel();
    _loadingWatchdogTimer = null;
    _wasPlayingBeforeInterruption = false;
    _activeAudioSongId = null;
    if (_castService.isConnected) {
      await _castService.stop();
    } else if (_upnpService.isConnected) {
      _upnpWasPlaying = false; // prevent poll from misreading the STOPPED state
      await _upnpService.stop();
    } else {
      await _audioPlayer.stop();
      await _audioPlayer.setVolume(_effectiveVolume);
    }

    _isPlaying = false;
    _position = Duration.zero;
    notifyListeners();
    _updateAndroidAuto();
  }

  Future<void> togglePlayPause() async {
    // Guard against rapid re-entrant double-taps
    if (_togglePending) return;
    _togglePending = true;
    try {
      if (_isPlaying || (!_isRenderingRemotely && _audioPlayer.playing)) {
        await pause();
      } else {
        await play();
      }
    } finally {
      // Release debounce quickly so controls feel instantaneous and never get stuck
      Future.delayed(const Duration(milliseconds: 150), () {
        _togglePending = false;
      });
    }
  }

  Future<void> seek(Duration position) async {
    _position = position;
    _positionController.add(position);
    notifyListeners();
    if (_groovyConnectService?.isConnected == true) {
      _isRenderingRemotely = true;
      _lastRemoteSeekTime = DateTime.now();
      _remoteAnchorPosition = position;
      _remoteAnchorTime = _isPlaying ? DateTime.now() : null;
      _updateAndroidAuto();
      unawaited(
          _groovyConnectService!.sendControl('seek', position.inMilliseconds));
      return;
    }
    if (_castService.isConnected) {
      await _castService.seek(position);
    } else if (_upnpService.isConnected) {
      await _upnpService.seek(position);
    } else {
      await _audioPlayer.seek(position);
    }
    _sendTelemetryHeartbeat();
    _updateAndroidAuto();
  }

  Future<void> seekToProgress(double progress) async {
    final position = Duration(
      milliseconds: (progress * _duration.inMilliseconds).round(),
    );
    await seek(position);
  }

  void _sendRemotePlaySong(Song song, List<Song> queue, int queueIndex) {
    _skipDebounceTimer?.cancel();
    unawaited(() async {
      Song songToSend = song;
      if (songToSend.isLocal != true &&
          (songToSend.id.startsWith('dz_') ||
              !RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(songToSend.id
                  .replaceFirst('ytmusic://', '')
                  .replaceFirst('yt_', '')))) {
        try {
          final resolvedYtId =
              await _youtubeService.resolveVideoIdForSong(songToSend);
          if (resolvedYtId.isNotEmpty &&
              RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(resolvedYtId)) {
            songToSend = songToSend.copyWith(
              id: resolvedYtId,
              coverArt:
                  (songToSend.coverArt == null || songToSend.coverArt!.isEmpty)
                      ? resolvedYtId
                      : songToSend.coverArt,
            );
          }
        } catch (_) {}
      }
      await _groovyConnectService?.sendPlaySong(
        songToSend,
        queue: queue,
        queueIndex: queueIndex,
      );
    }());
  }

  Future<void> skipNext() async {
    _hasRetriedCurrentPlay = false;
    _consecutiveAutoSkipFailures = 0;
    _isTransitioningSong =
        false; // Bug 5 fix: manual skip wins over concurrent auto-transition
    final skipGen = ++_skipGeneration; // capture before any await

    if (_currentSong != null && _recommendationService != null) {
      final played = _position.inSeconds;
      final total = _duration.inSeconds;
      if (total > 0 && played < total * 0.8) {
        _recommendationService!.trackSkip(_currentSong!);
      } else if (played > 0) {
        _recommendationService!.trackSongPlay(
          _currentSong!,
          durationPlayed: played,
          completed: played >= total * 0.8,
        );
      }
    }

    if (_groovyConnectService?.isConnected == true) {
      if (_currentSong != null) {
        _recentlySkippedOldSongId = _currentSong!.id;
        _recentlySkippedOldSongTitle = _currentSong!.title;
        _recentlySkippedOldSongUntil =
            DateTime.now().add(const Duration(milliseconds: 10000));
      }
      _isRenderingRemotely = true;
      _lastRemoteSeekTime = DateTime.now();
      _position = Duration.zero;
      _remoteAnchorPosition = Duration.zero;
      _remoteAnchorTime = null;
      _isLoading = true;
      _positionController.add(Duration.zero);
      if (_queue.isNotEmpty && _currentIndex < _queue.length - 1) {
        _currentIndex++;
        _currentSong = _queue[_currentIndex];
        _duration = _currentSong!.duration != null
            ? Duration(seconds: _currentSong!.duration!)
            : Duration.zero;
        _optimisticRemoteSongId = _currentSong?.id;
        _optimisticRemoteSongUntil =
            DateTime.now().add(const Duration(milliseconds: 12000));
        _refreshArtworkUrl().catchError((_) {});
        _manageRemotePositionTicker();
        notifyListeners();
        _sendRemotePlaySong(_currentSong!, _queue, _currentIndex);
        return;
      } else if (_currentSong != null) {
        try {
          final moreSimilar = await _youtubeService
              .getSimilarSongs(_currentSong!.id, count: 20);
          if (skipGen != _skipGeneration) return; // another skip came in
          final existingIds = _queue.map((s) => s.id).toSet();
          final existingTitles =
              _queue.map((s) => SongTitleUtils.normalizeTitle(s.title)).toSet();
          if (_currentSong != null) {
            existingTitles.add(SongTitleUtils.normalizeTitle(_currentSong!.title));
          }
          final toAdd = <Song>[];
          for (final s in moreSimilar) {
            if (existingIds.contains(s.id)) continue;
            final norm = SongTitleUtils.normalizeTitle(s.title);
            if (norm.isNotEmpty && existingTitles.contains(norm)) continue;
            if (norm.isNotEmpty) existingTitles.add(norm);
            existingIds.add(s.id);
            toAdd.add(s);
          }
          if (toAdd.isNotEmpty) {
            _queue.addAll(toAdd);
            _currentIndex++;
            _currentSong = _queue[_currentIndex];
            _duration = _currentSong!.duration != null
                ? Duration(seconds: _currentSong!.duration!)
                : Duration.zero;
            _optimisticRemoteSongId = _currentSong?.id;
            _optimisticRemoteSongUntil =
                DateTime.now().add(const Duration(milliseconds: 12000));
            _refreshArtworkUrl().catchError((_) {});
            _manageRemotePositionTicker();
            notifyListeners();
            _saveQueueState();
            _sendRemotePlaySong(_currentSong!, _queue, _currentIndex);
            return;
          }
        } catch (_) {}
      }
      if (_repeatMode == RepeatMode.all && _queue.isNotEmpty) {
        _currentIndex = 0;
        _currentSong = _queue[0];
        _duration = _currentSong!.duration != null
            ? Duration(seconds: _currentSong!.duration!)
            : Duration.zero;
        _optimisticRemoteSongId = _currentSong?.id;
        _optimisticRemoteSongUntil =
            DateTime.now().add(const Duration(milliseconds: 12000));
        _refreshArtworkUrl().catchError((_) {});
        _manageRemotePositionTicker();
        notifyListeners();
        _sendRemotePlaySong(_currentSong!, _queue, 0);
        return;
      }
      _optimisticRemoteSongUntil =
          DateTime.now().add(const Duration(milliseconds: 8000));
      _manageRemotePositionTicker();
      notifyListeners();
      unawaited(_groovyConnectService!.sendControl('skipNext'));
      return;
    }

    if (_autoDjService.shouldAddSongs(_currentIndex, _queue.length)) {
      unawaited(_addAutoDjSongs());
    }

    _activeAudioSongId = null;
    _lastManualSkipTime = DateTime.now();
    _consecutiveAutoSkipFailures = 0;
    YtDlpService().cancelCurrentExtraction();

    if (_shuffleEnabled && _queue.length > 1) {
      if (_currentSong != null && _currentSong!.id.isNotEmpty) {
        _shuffleHistory.add(_currentSong!.id);
        if (_shuffleHistory.length > 50) _shuffleHistory.removeAt(0);
      }
      int next = -1;
      while (_shuffleForwardHistory.isNotEmpty && next == -1) {
        final forwardId = _shuffleForwardHistory.removeLast();
        final idx = _queue.indexWhere((s) => s.id == forwardId);
        if (idx != -1 && idx != _currentIndex) {
          next = idx;
        }
      }
      if (next == -1) {
        if (_nextShuffledIndex != null &&
            _nextShuffledIndex != _currentIndex &&
            _nextShuffledIndex! < _queue.length) {
          next = _nextShuffledIndex!;
          _nextShuffledIndex = null;
        } else {
          do {
            next = Random().nextInt(_queue.length);
          } while (next == _currentIndex);
        }
      }
      _currentIndex = next;
      _currentSong = _queue[next];
      _position = Duration.zero;
      _positionController.add(Duration.zero);
      _bufferedPosition = Duration.zero;
      _bufferedPositionController.add(Duration.zero);
      _duration = _currentSong!.duration != null
          ? Duration(seconds: _currentSong!.duration!)
          : Duration.zero;
      _isLoading = true;
      _lastPlaybackError = null;
      _isPlaying = true;
      notifyListeners();

      if (_audioPlayer.playing) {
        unawaited(_audioPlayer.pause().catchError((_) {}));
      }

      _skipDebounceTimer?.cancel();
      _skipDebounceTimer = Timer(_skipDebounceDuration, () {
        if (skipGen != _skipGeneration) return;
        skipToIndex(next, skipGen: skipGen);
      });
    } else if (_currentIndex < _queue.length - 1) {
      final nextIndex = _currentIndex + 1;
      _currentIndex = nextIndex;
      _currentSong = _queue[nextIndex];
      _position = Duration.zero;
      _positionController.add(Duration.zero);
      _bufferedPosition = Duration.zero;
      _bufferedPositionController.add(Duration.zero);
      _duration = _currentSong!.duration != null
          ? Duration(seconds: _currentSong!.duration!)
          : Duration.zero;
      _isLoading = true;
      _isPlaying = true;
      _lastPlaybackError = null;
      notifyListeners();

      if (_audioPlayer.playing) {
        unawaited(_audioPlayer.pause().catchError((_) {}));
      }

      if (_youtubeService.isYoutube &&
          nextIndex >= _queue.length - 2 &&
          _currentSong != null) {
        _fetchAndQueueRadioTracks(_currentSong!).catchError((_) {});
      }
      _skipDebounceTimer?.cancel();
      _skipDebounceTimer = Timer(_skipDebounceDuration, () {
        if (skipGen != _skipGeneration) return;
        skipToIndex(nextIndex, skipGen: skipGen);
      });
    } else if (_repeatMode == RepeatMode.all && _queue.isNotEmpty) {
      if (_queue.length == 1) {
        await seek(Duration.zero);
        await play();
      } else {
        _currentIndex = 0;
        _currentSong = _queue[0];
        _position = Duration.zero;
        _duration = _currentSong!.duration != null
            ? Duration(seconds: _currentSong!.duration!)
            : Duration.zero;
        _isLoading = true;
        _isPlaying = true;
        _lastPlaybackError = null;
        notifyListeners();

        if (_audioPlayer.playing) {
          unawaited(_audioPlayer.pause().catchError((_) {}));
        }

        _skipDebounceTimer?.cancel();
        _skipDebounceTimer = Timer(_skipDebounceDuration, () {
          if (skipGen != _skipGeneration) return;
          skipToIndex(0, skipGen: skipGen);
        });
      }
    } else if (_youtubeService.isYoutube && _currentSong != null) {
      // Near end of queue or single track: show loading state immediately and fetch similar tracks without blocking UI
      _isLoading = true;
      notifyListeners();
      unawaited(() async {
        try {
          final moreSimilar = await _youtubeService
              .getSimilarSongs(
                _currentSong!.id,
                artist: _currentSong!.artist,
                title: _currentSong!.title,
                genre: _inferGenreForSong(_currentSong!),
                count: 20,
              )
              .timeout(const Duration(seconds: 5), onTimeout: () => []);
          if (skipGen != _skipGeneration) return;
          final existingIds = _queue.map((s) => s.id).toSet();
          final existingTitles =
              _queue.map((s) => SongTitleUtils.normalizeTitle(s.title)).toSet();
          if (_currentSong != null) {
            existingTitles.add(SongTitleUtils.normalizeTitle(_currentSong!.title));
          }
          final toAdd = <Song>[];
          for (final s in moreSimilar) {
            if (existingIds.contains(s.id)) continue;
            final norm = SongTitleUtils.normalizeTitle(s.title);
            if (norm.isNotEmpty && existingTitles.contains(norm)) continue;
            if (norm.isNotEmpty) existingTitles.add(norm);
            existingIds.add(s.id);
            toAdd.add(s);
          }
          if (toAdd.isNotEmpty) {
            _queue.addAll(toAdd);
            final nextIndex = _currentIndex + 1;
            if (nextIndex < _queue.length) {
              _currentIndex = nextIndex;
              _currentSong = _queue[nextIndex];
              _position = Duration.zero;
              _duration = _currentSong!.duration != null
                  ? Duration(seconds: _currentSong!.duration!)
                  : Duration.zero;
              _isLoading = true;
              _lastPlaybackError = null;
              notifyListeners();
              _saveQueueState();
              _refreshArtworkUrl().catchError((_) {});
              _updateAndroidAuto();
              skipToIndex(nextIndex, skipGen: skipGen);
              return;
            }
          }
          _isLoading = false;
          notifyListeners();
        } catch (_) {
          if (skipGen == _skipGeneration) {
            _isLoading = false;
            notifyListeners();
          }
        }
      }());
    }
  }

  Future<void> _addAutoDjSongs() async {
    if (!_autoDjService.isEnabled) return;

    try {
      final songsToAdd = await _autoDjService.getSongsToQueue(
        currentSong: _currentSong,
        currentQueue: _queue,
        availableSongs: _libraryProvider?.cachedAllSongs,
      );

      if (songsToAdd.isNotEmpty) {
        _queue.addAll(songsToAdd);
        notifyListeners();
        _saveQueueState();
        debugPrint('Auto DJ added ${songsToAdd.length} songs to queue');
      }
    } catch (e) {
      debugPrint('Auto DJ error: $e');
    }
  }

  Future<void> skipPrevious() async {
    _hasRetriedCurrentPlay = false;
    _consecutiveAutoSkipFailures = 0;
    _isTransitioningSong =
        false; // Bug 5 fix: manual skip wins over concurrent auto-transition
    final skipGen = ++_skipGeneration; // capture before any await

    if (_queue.isEmpty || _currentSong == null) return;

    final now = DateTime.now();
    final isDoublePress = _lastPreviousPressTime != null &&
        now.difference(_lastPreviousPressTime!) < const Duration(seconds: 3);

    // Standard player behavior: if song has been playing for more than 3 seconds,
    // rewinding restarts the current song from the beginning.
    // A subsequent press within 3 seconds navigates to the previous song.
    if (!isDoublePress && _position > const Duration(seconds: 3)) {
      _lastPreviousPressTime = now;
      _position = Duration.zero;
      _positionController.add(Duration.zero);
      _bufferedPosition = Duration.zero;
      _bufferedPositionController.add(Duration.zero);
      unawaited(seek(Duration.zero));
      return;
    }
    _lastPreviousPressTime = now;

    if (_groovyConnectService?.isConnected == true) {
      if (_currentSong != null) {
        _recentlySkippedOldSongId = _currentSong!.id;
        _recentlySkippedOldSongTitle = _currentSong!.title;
        _recentlySkippedOldSongUntil =
            DateTime.now().add(const Duration(milliseconds: 10000));
      }
      _isRenderingRemotely = true;
      _lastRemoteSeekTime = DateTime.now();
      _position = Duration.zero;
      _remoteAnchorPosition = Duration.zero;
      _remoteAnchorTime = null;
      _isLoading = true;
      _positionController.add(Duration.zero);

      if (_shuffleEnabled && _shuffleHistory.isNotEmpty) {
        final prevId = _shuffleHistory.removeLast();
        final prev = _queue.indexWhere((s) => s.id == prevId);
        if (prev != -1) {
          _currentIndex = prev;
          _currentSong = _queue[prev];
          _duration = _currentSong!.duration != null
              ? Duration(seconds: _currentSong!.duration!)
              : Duration.zero;
          _optimisticRemoteSongId = _currentSong?.id;
          _optimisticRemoteSongUntil =
              DateTime.now().add(const Duration(milliseconds: 12000));
          _refreshArtworkUrl().catchError((_) {});
          _manageRemotePositionTicker();
          notifyListeners();
          _sendRemotePlaySong(_currentSong!, _queue, _currentIndex);
          return;
        }
      }

      if (_queue.isNotEmpty && _currentIndex > 0) {
        _currentIndex--;
        _currentSong = _queue[_currentIndex];
        _duration = _currentSong!.duration != null
            ? Duration(seconds: _currentSong!.duration!)
            : Duration.zero;
        _optimisticRemoteSongId = _currentSong?.id;
        _optimisticRemoteSongUntil =
            DateTime.now().add(const Duration(milliseconds: 12000));
        _refreshArtworkUrl().catchError((_) {});
        _manageRemotePositionTicker();
        notifyListeners();
        _sendRemotePlaySong(_currentSong!, _queue, _currentIndex);
        return;
      } else if (_repeatMode == RepeatMode.all && _queue.isNotEmpty) {
        final lastIndex = _queue.length - 1;
        _currentIndex = lastIndex;
        _currentSong = _queue[lastIndex];
        _duration = _currentSong!.duration != null
            ? Duration(seconds: _currentSong!.duration!)
            : Duration.zero;
        _optimisticRemoteSongId = _currentSong?.id;
        _optimisticRemoteSongUntil =
            DateTime.now().add(const Duration(milliseconds: 12000));
        _refreshArtworkUrl().catchError((_) {});
        _manageRemotePositionTicker();
        notifyListeners();
        _sendRemotePlaySong(_currentSong!, _queue, _currentIndex);
        return;
      }
      _optimisticRemoteSongUntil =
          DateTime.now().add(const Duration(milliseconds: 8000));
      _manageRemotePositionTicker();
      notifyListeners();
      unawaited(_groovyConnectService!.sendControl('skipPrevious'));
      return;
    }

    if (_queue.isEmpty) return;

    _activeAudioSongId = null;
    _lastManualSkipTime = DateTime.now();
    _consecutiveAutoSkipFailures = 0;
    YtDlpService().cancelCurrentExtraction();

    if (_shuffleEnabled && _shuffleHistory.isNotEmpty) {
      final prevId = _shuffleHistory.removeLast();
      final prev = _queue.indexWhere((s) => s.id == prevId);
      if (prev != -1) {
        if (_currentSong != null && _currentSong!.id.isNotEmpty) {
          _shuffleForwardHistory.add(_currentSong!.id);
          if (_shuffleForwardHistory.length > 50) {
            _shuffleForwardHistory.removeAt(0);
          }
        }
        _currentIndex = prev;
        _currentSong = _queue[prev];
        _position = Duration.zero;
        _positionController.add(Duration.zero);
        _duration = _currentSong!.duration != null
            ? Duration(seconds: _currentSong!.duration!)
            : Duration.zero;
        _isLoading = true;
        _isPlaying = true;
        _lastPlaybackError = null;
        notifyListeners();

        if (_audioPlayer.playing) {
          unawaited(_audioPlayer.pause().catchError((_) {}));
        }

        _skipDebounceTimer?.cancel();
        _skipDebounceTimer = Timer(_skipDebounceDuration, () {
          if (skipGen != _skipGeneration) return;
          skipToIndex(prev, skipGen: skipGen);
        });
        return;
      }
    }
    if (_currentIndex > 0) {
      final prevIndex = _currentIndex - 1;
      _currentIndex = prevIndex;
      _currentSong = _queue[prevIndex];
      _position = Duration.zero;
      _positionController.add(Duration.zero);
      _bufferedPosition = Duration.zero;
      _bufferedPositionController.add(Duration.zero);
      _duration = _currentSong!.duration != null
          ? Duration(seconds: _currentSong!.duration!)
          : Duration.zero;
      _isLoading = true;
      _isPlaying = true;
      _lastPlaybackError = null;
      notifyListeners();

      if (_audioPlayer.playing) {
        unawaited(_audioPlayer.pause().catchError((_) {}));
      }

      _skipDebounceTimer?.cancel();
      _skipDebounceTimer = Timer(_skipDebounceDuration, () {
        if (skipGen != _skipGeneration) return;
        skipToIndex(prevIndex, skipGen: skipGen);
      });
    } else if (_repeatMode == RepeatMode.all && _queue.isNotEmpty) {
      if (_queue.length == 1) {
        await seek(Duration.zero);
        await play();
      } else {
        final lastIndex = _queue.length - 1;
        _currentIndex = lastIndex;
        _currentSong = _queue[lastIndex];
        _position = Duration.zero;
        _duration = _currentSong!.duration != null
            ? Duration(seconds: _currentSong!.duration!)
            : Duration.zero;
        _isLoading = true;
        _isPlaying = true;
        _lastPlaybackError = null;
        notifyListeners();

        if (_audioPlayer.playing) {
          unawaited(_audioPlayer.pause().catchError((_) {}));
        }

        _skipDebounceTimer?.cancel();
        _skipDebounceTimer = Timer(_skipDebounceDuration, () {
          if (skipGen != _skipGeneration) return;
          skipToIndex(lastIndex, skipGen: skipGen);
        });
      }
    } else {
      await seek(Duration.zero);
    }
  }

  Future<void> skipToIndex(int index,
      {int? skipGen, bool forcePlay = true}) async {
    // If a skipGen was passed, abort if another skip superseded this one
    if (skipGen != null && skipGen != _skipGeneration) return;
    if (index >= 0 && index < _queue.length) {
      await playSong(_queue[index], startIndex: index, forcePlay: forcePlay);
    }
  }

  void toggleShuffle() {
    _shuffleEnabled = !_shuffleEnabled;
    _shuffleHistory.clear();
    _shuffleForwardHistory.clear();
    if (_shuffleEnabled && _queue.length > 1 && _currentSong != null) {
      final currentSong = _currentSong!;
      _queue.shuffle();
      _queue.remove(currentSong);
      _queue.insert(0, currentSong);
      _currentIndex = 0;
      if (_concatenatingSource != null) {
        _buildAndSetConcatenatingSource(initialIndex: 0).catchError((e) {
          debugPrint('Error rebuilding concatenating source after shuffle: $e');
        });
      }
      _saveQueueState();
    }
    _storageService.saveShuffleMode(_shuffleEnabled);
    notifyListeners();
  }

  void toggleRepeat() {
    switch (_repeatMode) {
      case RepeatMode.off:
        _repeatMode = RepeatMode.all;
        _audioPlayer.setLoopMode(LoopMode.all);
        break;
      case RepeatMode.all:
        _repeatMode = RepeatMode.one;
        _audioPlayer.setLoopMode(LoopMode.one);
        break;
      case RepeatMode.one:
        _repeatMode = RepeatMode.off;
        _audioPlayer.setLoopMode(LoopMode.off);
        break;
    }
    _storageService.saveRepeatMode(_repeatMode.index);
    notifyListeners();
  }

  void toggleGaplessPlayback() {
    _gaplessEnabled = !_gaplessEnabled;
    _storageService.saveGaplessPlayback(_gaplessEnabled);
    notifyListeners();
  }

  void addToQueue(Song song) {
    _queue.add(song);
    notifyListeners();
  }

  Future<void> addToQueueNext(Song song) async {
    final insertIndex = _currentIndex + 1;
    if (insertIndex < _queue.length) {
      _queue.insert(insertIndex, song);
    } else {
      _queue.add(song);
    }
    if (_concatenatingSource != null) {
      try {
        final audioSource = await _buildAudioSourceForSong(song);
        if (insertIndex < _concatenatingSource!.length) {
          _concatenatingSource!.insert(insertIndex, audioSource);
        } else {
          _concatenatingSource!.add(audioSource);
        }
      } catch (e) {
        debugPrint('Error adding to concatenating source: $e');
      }
    }
    notifyListeners();
  }

  Future<void> addAllToQueue(Iterable<Song> songs) async {
    final newSongs = songs.toList();
    _queue.addAll(newSongs);
    if (_concatenatingSource != null) {
      for (final song in newSongs) {
        try {
          final source = await _buildAudioSourceForSong(song);
          _concatenatingSource!.add(source);
        } catch (e) {
          debugPrint('Error adding to concatenating source: $e');
        }
      }
    }
    notifyListeners();
  }

  void removeFromQueue(int index) {
    if (index >= 0 && index < _queue.length) {
      _queue.removeAt(index);
      if (_concatenatingSource != null &&
          index < _concatenatingSource!.length) {
        try {
          _concatenatingSource!.removeAt(index);
        } catch (e) {
          debugPrint('Error removing from concatenating source: $e');
        }
      }
      if (index < _currentIndex) {
        _currentIndex--;
      } else if (index == _currentIndex && _queue.isNotEmpty) {
        if (_currentIndex >= _queue.length) {
          _currentIndex = _queue.length - 1;
        }
        if (_queue.isNotEmpty) {
          playSong(
            _queue[_currentIndex],
            playlist: _queue,
            startIndex: _currentIndex,
          );
        }
      }
      _saveQueueState();
      notifyListeners();
    }
  }

  void clearQueue() {
    _queue.clear();
    _currentIndex = -1;
    _currentSong = null;
    _activeAudioSongId = null;
    _concatenatingSource = null;

    _clearPersistedQueue();
    _audioPlayer.stop();
    _isPlaying = false;
    _position = Duration.zero;
    notifyListeners();
    _updateAndroidAuto();
  }

  void moveQueueItem(int oldIndex, int newIndex) {
    if (oldIndex == newIndex ||
        oldIndex < 0 ||
        oldIndex >= _queue.length ||
        newIndex < 0 ||
        newIndex >= _queue.length) {
      return;
    }

    final song = _queue.removeAt(oldIndex);
    _queue.insert(newIndex, song);

    if (_concatenatingSource != null) {
      try {
        _concatenatingSource!.move(oldIndex, newIndex);
      } catch (e) {
        debugPrint('Error moving in concatenating source: $e');
      }
    }

    if (oldIndex == _currentIndex) {
      _currentIndex = newIndex;
    } else if (oldIndex < _currentIndex && newIndex >= _currentIndex) {
      _currentIndex -= 1;
    } else if (oldIndex > _currentIndex && newIndex <= _currentIndex) {
      _currentIndex += 1;
    }

    notifyListeners();
    _saveQueueState();
  }

  void reorderQueue(int oldIndex, int newIndex) {
    if (oldIndex < newIndex) {
      newIndex -= 1;
    }
    moveQueueItem(oldIndex, newIndex);
  }

  void _debounceRemoteVolumeSend(double targetVolume) {
    _remoteVolumeDebounceTimer?.cancel();
    _remoteVolumeDebounceTimer = Timer(const Duration(milliseconds: 75), () {
      if (_groovyConnectService?.isConnected == true) {
        unawaited(_groovyConnectService!.sendControl('volume', targetVolume));
      }
    });
  }

  Future<void> setVolume(double volume) async {
    _volume = volume.clamp(0.0, 1.0);
    notifyListeners();
    unawaited(_storageService.saveVolume(_volume));
    if (_groovyConnectService?.isConnected == true) {
      _isRenderingRemotely = true;
      _lastRemoteVolumeChangeTime = DateTime.now();
      _optimisticRemoteVolume = _volume;
      _audioHandler.updateRemoteVolume((_volume * 100).round());
      _debounceRemoteVolumeSend(_volume);
    } else if (_castService.isConnected) {
      await _castService.setVolume(_volume);
    } else if (_upnpService.isConnected) {
      await _upnpService.setVolume((_volume * 100).round());
    } else {
      await _applyReplayGain(_currentSong);
      if (!kIsWeb && Platform.isAndroid) {
        try {
          VolumeController.instance.setVolume(_volume);
        } catch (_) {}
      }
    }
  }

  bool _upnpVolumeWriteInProgress = false;

  void _onRemoteVolumeChange(int volume) {
    final normalized = (volume / 100.0).clamp(0.0, 1.0);
    if ((_volume - normalized).abs() < 0.02) return;
    if (_groovyConnectService?.isConnected == true) {
      setVolume(normalized);
    } else if (_castService.isConnected) {
      _castService.setVolume(normalized);
    } else if (_upnpService.isConnected) {
      if (_upnpVolumeWriteInProgress) return;
      _applyUpnpVolume(volume);
    }
  }

  Future<void> _applyUpnpVolume(int volume) async {
    _upnpVolumeWriteInProgress = true;
    _volume = (volume / 100.0).clamp(0.0, 1.0);
    notifyListeners();
    try {
      await _upnpService.setVolume(volume);
      final actual = await _upnpService.getVolume();
      if (actual >= 0) {
        _volume = actual / 100.0;
        _audioHandler.updateRemoteVolume(actual);
        notifyListeners();
      }
    } catch (e) {
      debugPrint('UPnP setVolume error: $e');
    } finally {
      _upnpVolumeWriteInProgress = false;
    }
  }

  // ── Gapless playback helpers ───────────────────────────────────────────

  Future<AudioSource> _buildAudioSourceForSong(Song song) async {
    if (song.isLocal == true && song.path != null) {
      return AudioSource.uri(Uri.file(song.path!));
    }
    final offlinePath = _offlineService.getLocalPath(song.id);
    if (offlinePath != null) {
      return AudioSource.uri(Uri.file(offlinePath));
    }
    final ytSource = await _youtubeService.getYoutubeAudioSource(song);
    if (ytSource != null) return ytSource;

    // Try resolving actual direct stream URL asynchronously
    try {
      final info = await _youtubeService.resolveStreamInfoAsync(song);
      final isDesktop = !kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS);
      if (info.url.isNotEmpty && !info.url.contains('youtube.com/watch')) {
        return AudioSource.uri(
          Uri.parse(info.url),
          headers: (!isDesktop && info.headers.isNotEmpty) ? info.headers : null,
          tag: song.id,
        );
      }
    } catch (_) {}

    throw Exception('Could not resolve audio stream for "${song.title}"');
  }

  Future<void> _buildAndSetConcatenatingSource({
    required int initialIndex,
    Duration? initialPosition,
    int? playGeneration,
  }) async {
    final originalQueue = List<Song>.from(_queue);
    final selectedSongId = _currentSong?.id ??
        (initialIndex >= 0 && initialIndex < originalQueue.length
            ? originalQueue[initialIndex].id
            : null);
    final playableSongs = <Song>[];
    final children = <AudioSource>[];

    // One unavailable track must not prevent an album or playlist from
    // loading. Keep the selected track mandatory, but omit other tracks that
    // cannot resolve so the remaining queue can still play.
    final resolvedSources = await Future.wait(
      originalQueue.map((queuedSong) async {
        try {
          return await _buildAudioSourceForSong(queuedSong);
        } catch (error) {
          debugPrint(
            '[Player] Skipping unavailable queued track "${queuedSong.title}": $error',
          );
          if (queuedSong.id == selectedSongId) rethrow;
          return null;
        }
      }),
    );

    if (playGeneration != null && playGeneration != _playGeneration) return;

    for (var i = 0; i < resolvedSources.length; i++) {
      final source = resolvedSources[i];
      if (source != null) {
        playableSongs.add(originalQueue[i]);
        children.add(source);
      }
    }

    if (children.isEmpty) {
      throw StateError('No playable tracks remain in the queue');
    }

    if (playableSongs.length != originalQueue.length) {
      _queue = playableSongs;
      _currentIndex = selectedSongId == null
          ? (initialIndex < 0
              ? 0
              : (initialIndex >= _queue.length
                  ? _queue.length - 1
                  : initialIndex))
          : _queue.indexWhere((song) => song.id == selectedSongId);
      if (_currentIndex < 0) {
        throw StateError('Selected track was removed from the queue');
      }
      _currentSong = _queue[_currentIndex];
      _saveQueueState();
      notifyListeners();
    }

    if (playGeneration != null && playGeneration != _playGeneration) return;

    _concatenatingSource = ConcatenatingAudioSource(children: children);
    await _audioPlayer
        .setAudioSource(
          _concatenatingSource!,
          initialIndex: _currentIndex,
          initialPosition: initialPosition ?? Duration.zero,
          preload: true,
        )
        .timeout(const Duration(seconds: 12));
  }

  Future<void> _prepareCurrentSong() async {
    if (_currentSong == null) return;
    try {
      final ytSource = _currentSong!.isLocal != true
          ? await _youtubeService.getYoutubeAudioSource(_currentSong!)
          : null;
      if (ytSource != null) {
        _concatenatingSource = null;
        await _audioPlayer
            .setAudioSource(ytSource)
            .timeout(const Duration(seconds: 15));
        _activeAudioSongId = _currentSong?.id;
        if (_position.inMilliseconds > 0) {
          await _audioPlayer.seek(_position);
        }
        return;
      }
      if (_gaplessEnabled && _queue.isNotEmpty) {
        await _buildAndSetConcatenatingSource(initialIndex: _currentIndex);
      } else {
        final String playUrl;
        Map<String, String>? headers;
        if (_currentSong!.isLocal == true && _currentSong!.path != null) {
          playUrl = Uri.file(_currentSong!.path!).toString();
        } else {
          final offlinePath = _offlineService.getLocalPath(_currentSong!.id);
          if (offlinePath != null) {
            playUrl = 'file://$offlinePath';
          } else {
            final streamInfo =
                await _youtubeService.resolveStreamInfoAsync(_currentSong!);
            playUrl = streamInfo.url;
            headers = streamInfo.headers;
          }
        }
        if (playUrl.isEmpty || playUrl.contains('youtube.com/watch')) {
          throw Exception(
              'No valid audio stream URL for "${_currentSong!.title}"');
        }
        if (_currentSong!.isLocal == true ||
            _offlineService.getLocalPath(_currentSong!.id) != null ||
            (!kIsWeb &&
                (Platform.isWindows || Platform.isLinux || Platform.isMacOS))) {
          final isDesktop = !kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS);
          if (headers != null && headers.isNotEmpty && !isDesktop) {
            await _audioPlayer
                .setAudioSource(
                  AudioSource.uri(
                    Uri.parse(playUrl),
                    headers: headers,
                    tag: _currentSong!.id,
                  ),
                )
                .timeout(const Duration(seconds: 15));
          } else {
            await _audioPlayer
                .setUrl(playUrl)
                .timeout(const Duration(seconds: 15));
          }
        } else {
          final cacheDir = await getTemporaryDirectory();
          final cacheFile = File(
            '${cacheDir.path}/groovy_stream_${_currentSong!.id.hashCode}.tmp',
          );
          // ignore: experimental_member_use
          await _audioPlayer
              .setAudioSource(
                // ignore: experimental_member_use
                LockCachingAudioSource(
                  Uri.parse(playUrl),
                  cacheFile: cacheFile,
                  tag: _currentSong!.id,
                ),
              )
              .timeout(const Duration(seconds: 15));
        }
      }
      // Seek to the restored position after the source is loaded
      if (_position.inMilliseconds > 0) {
        await _audioPlayer.seek(_position);
      }
    } catch (e) {
      debugPrint('Error preparing current song after restore: $e');
    }
  }

  Future<void> _onCurrentIndexChanged(int newIndex) async {
    if (newIndex < 0 || newIndex >= _queue.length) return;
    if (newIndex == _currentIndex) return;

    debugPrint(
        '[Player] ⏭ Track changed by index: $newIndex "${_queue[newIndex].title}"');

    // Sleep timer: end after current song
    if (_sleepTimerEndCurrentSong) {
      _doSleepTimerStop();
      return;
    }

    // Track completion of the previous song
    if (_currentSong != null) {
      if (_currentSong!.isLocal != true) {
        _youtubeService.scrobble(_currentSong!.id, submission: true).catchError(
          (e) {
            _offlineService.queueScrobble(_currentSong!.id, submission: true);
          },
        );
      }
      if (_recommendationService != null) {
        _recommendationService!.trackSongPlay(
          _currentSong!,
          durationPlayed: _duration.inSeconds,
          completed: true,
        );
      }
    }

    // AutoDJ: add songs near end of queue
    if (_autoDjService.shouldAddSongs(newIndex, _queue.length)) {
      await _addAutoDjSongs();
    }

    _currentIndex = newIndex;
    _currentSong = _queue[_currentIndex];
    _activeAudioSongId = _currentSong?.id;
    _lastPreloadedSongId = null;
    _position = Duration.zero;
    _resolvedArtworkUrl = null;
    _resolvedArtworkSongId = null;
    notifyListeners();
    _saveQueueState();

    if (_currentSong != null) {
      _recordSongPlayback(_currentSong!);
    }

    // Immediately publish song info to lockscreen / notification widget
    _updateAndroidAuto();

    await _refreshArtworkUrl();
    if (_currentSong != null) {
      await _applyReplayGain(_currentSong);
    }

    _updateAllServices();
    _updateAndroidAuto();
  }

  double get _effectiveVolume {
    final replayGainMultiplier = _replayGainService.calculateVolumeMultiplier(
      trackGain: _currentSong?.replayGainTrackGain,
      albumGain: _currentSong?.replayGainAlbumGain,
      trackPeak: _currentSong?.replayGainTrackPeak,
      albumPeak: _currentSong?.replayGainAlbumPeak,
    );
    return (_volume * replayGainMultiplier).clamp(0.0, 1.0);
  }

  Future<void> _applyReplayGain(Song? song) async {
    await _replayGainService.initialize();
    await _audioPlayer.setVolume(_effectiveVolume);
  }

  Future<void> refreshReplayGain() async {
    await _applyReplayGain(_currentSong);
    notifyListeners();
  }

  ReplayGainService get replayGainService => _replayGainService;

  Future<void> toggleFavorite() async {
    if (_currentSong == null) return;

    if (_libraryProvider != null) {
      final newStarred = await _libraryProvider!.toggleStarSong(_currentSong!);
      _currentSong = _currentSong!.copyWith(starred: newStarred);
      notifyListeners();
      return;
    }

    final isStarred = _currentSong!.starred == true;

    final newSong = _currentSong!.copyWith(starred: !isStarred);
    _currentSong = newSong;
    notifyListeners();

    try {
      if (isStarred) {
        await _youtubeService.unstar(id: newSong.id);
      } else {
        await _youtubeService.star(id: newSong.id);
      }
      _libraryProvider?.loadStarred();
    } catch (e) {
      debugPrint('Error toggling favorite: $e');
      _currentSong = _currentSong!.copyWith(starred: isStarred);
      notifyListeners();
    }
  }

  void setFavoriteLocally(bool isFav) {
    if (_currentSong != null && (_currentSong!.starred ?? false) != isFav) {
      _currentSong = _currentSong!.copyWith(starred: isFav);
      notifyListeners();
    }
  }

  Future<void> toggleFavoriteForSong(Song song) async {
    if (_libraryProvider != null) {
      final newStarred = await _libraryProvider!.toggleStarSong(song);
      if (_currentSong?.id == song.id) {
        _currentSong = _currentSong!.copyWith(starred: newStarred);
        notifyListeners();
      }
      return;
    }

    final isStarred = song.starred == true;
    try {
      if (isStarred) {
        await _youtubeService.unstar(id: song.id);
      } else {
        await _youtubeService.star(id: song.id);
      }
      _libraryProvider?.loadStarred();

      if (_currentSong?.id == song.id) {
        _currentSong = _currentSong!.copyWith(starred: !isStarred);
        notifyListeners();
      }
    } catch (e) {
      debugPrint('Error toggling favorite for song: $e');
    }
  }

  Future<void> setRating(String songId, int rating) async {
    if (_currentSong?.id != songId) return;

    final previousRating = _currentSong?.userRating;
    _currentSong = _currentSong?.copyWith(userRating: rating);
    notifyListeners();

    try {
      await _youtubeService.setRating(songId, rating);
    } catch (e) {
      _currentSong = _currentSong?.copyWith(userRating: previousRating);
      notifyListeners();
      rethrow;
    }
  }

  Future<void> reactivateAudioSession() async {
    if (_currentSong != null) {
      _updateAllServices();
    }

    if (Platform.isIOS) {
      try {
        final session = await AudioSession.instance;
        await session.setActive(true);

        // Wait a bit for the audio session to stabilize
        await Future.delayed(const Duration(milliseconds: 100));

        // If there's a current song and audio was actively playing, resume it
        // This handles the case where iOS pauses audio when dismissing the player
        if (_currentSong != null && !_audioPlayer.playing && _isPlaying) {
          debugPrint(
              '[Player] iOS: Resuming playback after audio session reactivation (song: ${_currentSong!.title})');
          await _audioPlayer.play();
          _isPlaying = true;
          notifyListeners();
          _updateAllServices();
        }
      } catch (e) {
        debugPrint('[Player] iOS: Error reactivating audio session: $e');
      }
    }
  }

  @override
  void dispose() {
    _isDisposed = true;
    WidgetsBinding.instance
        .removeObserver(this); // single removal — was duplicated before
    _loadingWatchdogTimer?.cancel();
    _telemetryTimer?.cancel();
    _remoteVolumeDebounceTimer?.cancel();
    _sleepTimer?.cancel();
    _sleepTimerFadeTimer?.cancel();
    _sleepTimerFadePeriodicTimer?.cancel();
    // Save queue state immediately before cancelling the debounce timer
    _saveQueueStateImmediate();
    _persistDebounceTimer?.cancel();
    _skipDebounceTimer?.cancel();
    _windowsPositionTimer?.cancel();
    _remotePositionTickerTimer?.cancel();
    _castService.removeListener(_onCastStateChanged);
    _upnpService.removeListener(_onUpnpStateChanged);
    _groovyConnectService?.removeListener(_onGroovyConnectChanged);
    _libraryProvider?.removeListener(
        _onLibraryChanged); // Bug 4 fix: was missing, caused listener leak
    if (_upnpService.onRendererLost == _onUpnpRendererLost) {
      _upnpService.onRendererLost = null;
    }
    // Stop playback before disposing audio handler to prevent NPE on Android
    _audioPlayer.stop().catchError((_) {});

    // Dispose audio handler with error handling
    _audioHandler.customAction('dispose').catchError((e) {
      debugPrint('Error disposing audio handler: $e');
    });

    _becomingNoisySubscription?.cancel();
    _interruptionSubscription?.cancel();
    _devicesChangedSubscription?.cancel();

    try {
      _windowsService.dispose();
    } catch (_) {}

    _playerStateSub?.cancel();
    _positionSub?.cancel();
    _bufferedPositionSub?.cancel();
    _durationSub?.cancel();
    _currentIndexSub?.cancel();
    _positionController.close();
    _bufferedPositionController.close();
    _bufferingController.close();
    super.dispose();
  }

  void _onCastStateChanged() {
    notifyListeners();
    if (_castService.isConnected) {
      _audioPlayer.pause();
      _audioHandler.setRemotePlayback(
        isRemote: true,
        volume: (_castService.mediaState.volume * 100).round().clamp(0, 100),
      );
      if (_currentSong != null) {
        // Bug 7 fix: do NOT null _currentSong before calling playSong — it caused playSong
        // to always think it's a new song and restart from 0. Use forcePlay:true instead.
        final song = _currentSong!;
        playSong(song, forcePlay: true);
      }
    } else {
      if (!_upnpService.isConnected &&
          _groovyConnectService?.isConnected != true) {
        _isRenderingRemotely = false;
        _audioHandler.setRemotePlayback(isRemote: false);
        _isPlaying = false;
        notifyListeners();
        _updateAndroidAuto();
      }
    }
  }

  bool _upnpWasConnected = false;
  bool _upnpWasPlaying = false;
  // True when an A2DP audio-output device (car, speaker) is connected.
  // Control-only devices (Garmin watch, etc.) don't set this flag.
  final bool _isA2dpAudioActive = false;

  void _onUpnpStateChanged() {
    final connected = _upnpService.isConnected;

    if (connected && !_upnpWasConnected) {
      _upnpWasConnected = true;
      _upnpWasPlaying = false;
      if (_audioPlayer.playing) _audioPlayer.pause();
      final vol = _upnpService.volume;

      if (vol >= 0) _volume = vol / 100.0;
      _audioHandler.setRemotePlayback(
        isRemote: true,
        volume: vol >= 0 ? vol : 50,
      );
      if (_currentSong != null) {
        final song = _currentSong!;
        _currentSong = null;
        playSong(song);
      }
      return;
    }

    if (!connected && _upnpWasConnected) {
      _upnpWasConnected = false;
      _upnpWasPlaying = false;
      if (!_castService.isConnected &&
          _groovyConnectService?.isConnected != true) {
        _isRenderingRemotely = false;
        _isPlaying = false;
        // Preserve _position and _duration so the UI shows where we were.
        _audioHandler.setRemotePlayback(isRemote: false);
        notifyListeners();
        _updateAndroidAuto();
      }
      return;
    }

    if (!connected) return;

    final pos = _upnpService.rendererPosition;
    final dur = _upnpService.rendererDuration;
    final playing = _upnpService.isRendererPlaying;
    final rendererState = _upnpService.rendererState;

    if (_upnpWasPlaying && rendererState == 'STOPPED') {
      // _upnpWasPlaying is reset to false in playSong() and stop() before
      // any Stop command is sent, so this only fires for a *natural* track
      // end.  We don't check duration > 0 here because many renderers
      // (including moode/upmpdcli) return 0:00:00 from GetPositionInfo once
      // the transport is stopped, which would cause the check to silently fail.
      debugPrint(
          'UPnP: Track ended (pos=${pos.inSeconds}s, dur=${dur.inSeconds}s) — advancing');
      _upnpWasPlaying = false;
      _onSongComplete()
          .catchError((e) => debugPrint('[Player] _onSongComplete error: $e'));
      return;
    }

    _upnpWasPlaying = playing;

    bool changed = false;

    if ((_position - pos).abs() > const Duration(milliseconds: 500)) {
      _position = pos;
      changed = true;
    }
    if (dur != Duration.zero && dur != _duration) {
      _duration = dur;
      changed = true;
    }
    if (playing != _isPlaying) {
      _isPlaying = playing;
      changed = true;
    }

    final vol = _upnpService.volume;
    if (vol >= 0 && !_upnpVolumeWriteInProgress) {
      final normalized = vol / 100.0;
      if ((_volume - normalized).abs() > 0.005) {
        _volume = normalized;
        changed = true;
        _audioHandler.updateRemoteVolume(vol);
      }
    }

    if (changed) {
      _positionController.add(_position);
      notifyListeners();
      _updateAndroidAuto();
    }
  }

  /// Called by [UpnpService] after 30 consecutive poll failures (~30 s).
  /// [_onUpnpStateChanged] has already switched us off remote playback and
  /// preserved [_position]. Load the song into the local player at the last
  /// known position, paused, so the user can resume wherever they want.
  /// Android routes audio to a connected A2DP device automatically.
  Future<void> _onUpnpRendererLost() async {
    final lastPosition = _position;
    final lastSong = _currentSong;

    debugPrint(
      'UPnP: renderer lost — A2DP audio active: $_isA2dpAudioActive, '
      'last position: ${lastPosition.inSeconds}s, song: "${lastSong?.title}"',
    );

    if (lastSong == null) return;

    final playUrl = lastSong.isLocal == true && lastSong.path != null
        ? Uri.file(lastSong.path!).toString()
        : _offlineService.getPlayableUrl(lastSong, _youtubeService);

    _isLoading = true;
    notifyListeners();

    try {
      await _audioPlayer.setUrl(playUrl);
      _position = lastPosition;
      await _audioPlayer.seek(lastPosition);
      // Leave paused — let the user consciously resume on their new output.
    } catch (e) {
      debugPrint('UPnP fallback: failed to reload local player: $e');
    } finally {
      _isLoading = false;
      notifyListeners();
      _updateAndroidAuto();
    }
  }
}
