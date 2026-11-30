import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/cupertino.dart';
import 'package:provider/provider.dart';
import '../models/models.dart';
import '../providers/library_provider.dart';
import '../providers/player_provider.dart';
import '../services/ytdlp_service.dart';
import '../services/youtube_service.dart';
import '../services/recommendation_service.dart';
import '../theme/app_theme.dart';
import '../utils/navigation_helper.dart';
import '../widgets/widgets.dart';
import 'album_screen.dart';
import 'genre_screen.dart';
import 'playlist_screen.dart';
import 'history_screen.dart';
import 'settings_screen.dart';
import 'account_screen.dart';
import '../l10n/app_localizations.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  static final _numberOnlyRegex = RegExp(r'^\d{8,}$');
  Map<String, List<Song>> _cachedMixes = const {};
  List<Song> _cachedPersonalized = const [];
  String _lastRandomKey = '';
  bool _hasTriggeredInitialLoad = false;
  String? _lastWarmedSongId;

  static const List<({String title, String genre})> _curatedDefs = [
    (title: 'Salsa y sabor', genre: 'Salsa'),
    (title: 'Vallenato', genre: 'Vallenato'),
    (title: 'Urbano y Reguetón', genre: 'Reggaeton'),
    (title: 'Éxitos Pop', genre: 'Pop'),
    (title: 'Electrónica', genre: 'Electronica'),
  ];
  final Map<String, List<Song>> _curatedSections = {};
  List<Album> _featuredAlbums = const [];
  bool _loadingCurated = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      YtDlpService().warmUpCloudConnection();
      RecommendationService().refreshStudiedRecommendations();
      _loadCuratedHomeSections();
    });
  }

  Future<void> _loadCuratedHomeSections() async {
    if (_loadingCurated || _curatedSections.isNotEmpty) return;
    _loadingCurated = true;
    try {
      final yt = Provider.of<YoutubeService>(context, listen: false);
      final songFutures = _curatedDefs.map(
        (d) => yt.getSongsByGenre(d.genre, count: 12).catchError((_) => <Song>[]),
      );
      final albumsFuture = yt.getAlbumList(size: 10).catchError((_) => <Album>[]);
      final results = await Future.wait([...songFutures, albumsFuture]);

      if (!mounted) return;
      final warmIds = <String>[];
      setState(() {
        for (int i = 0; i < _curatedDefs.length; i++) {
          final list = results[i] as List<Song>;
          if (list.isNotEmpty) {
            _curatedSections[_curatedDefs[i].title] = list;
            for (final s in list.take(2)) {
              warmIds.add(s.id);
            }
          }
        }
        _featuredAlbums = results.last as List<Album>;
      });
      if (warmIds.isNotEmpty) {
        YtDlpService().prewarmCloudBatch(warmIds);
      }
    } catch (_) {
    } finally {
      _loadingCurated = false;
    }
  }

  String _computeRandomKey(List<Song> songs) {
    if (songs.isEmpty) return '';
    return '${songs.length}_${songs.first.id}_${songs.last.id}';
  }

  bool get _isDesktop =>
      Platform.isMacOS || Platform.isWindows || Platform.isLinux;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final isDesktop = _isDesktop;
    final hPad = isDesktop ? 32.0 : 16.0;

    return Scaffold(
      body: CustomScrollView(
        physics: const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics()),
        slivers: [
          SliverAppBar(
            pinned: true,
            floating: true,
            expandedHeight: isDesktop ? 80 : 70,
            backgroundColor: isDark
                ? (isDesktop
                    ? const Color(0xFF121212)
                    : AppTheme.darkBackground)
                : Colors.white,
            elevation: 0,
            flexibleSpace: FlexibleSpaceBar(
              titlePadding: EdgeInsets.only(left: hPad, bottom: 14),
              title: Text(
                'Inicio',
                style: TextStyle(
                  fontSize: isDesktop ? 28 : 24,
                  fontWeight: FontWeight.w800,
                  letterSpacing: -0.5,
                  color: isDark ? Colors.white : Colors.black,
                ),
              ),
            ),
            actions: [
              PopupMenuButton<String>(
                icon: Icon(
                  CupertinoIcons.ellipsis_vertical,
                  color: AppTheme.appleMusicRed,
                  size: 22,
                ),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
                color: isDark ? const Color(0xFF252525) : Colors.white,
                elevation: 6,
                offset: const Offset(0, 48),
                onSelected: (value) {
                  if (value == 'settings') {
                    NavigationHelper.push(context, const SettingsScreen());
                  } else if (value == 'account') {
                    NavigationHelper.push(context, const AccountScreen());
                  } else if (value == 'history') {
                    NavigationHelper.push(context, const HistoryScreen());
                  }
                },
                itemBuilder: (context) => [
                  PopupMenuItem(
                    value: 'settings',
                    height: 44,
                    child: Text(
                      'Configuración',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w500,
                        color: isDark ? Colors.white : Colors.black87,
                      ),
                    ),
                  ),
                  PopupMenuItem(
                    value: 'account',
                    height: 44,
                    child: Text(
                      'Cuenta',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w500,
                        color: isDark ? Colors.white : Colors.black87,
                      ),
                    ),
                  ),

                  PopupMenuItem(
                    value: 'history',
                    height: 44,
                    child: Text(
                      'Historial de reproducción',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w500,
                        color: isDark ? Colors.white : Colors.black87,
                      ),
                    ),
                  ),
                ],
              ),
              if (isDesktop) const SizedBox(width: 8),
            ],
          ),
          SliverToBoxAdapter(
            child: Consumer2<LibraryProvider, RecommendationService>(
              builder: (context, libraryProvider, recommendationService, _) {
                final playerHistory = context.select<PlayerProvider, List<Song>>((p) => p.playbackHistory);
                if (libraryProvider.isLoading &&
                    !libraryProvider.isInitialized) {
                  return _buildLoadingState(isDesktop, hPad);
                }

                final allSongs = (libraryProvider.randomSongs.isNotEmpty
                    ? libraryProvider.randomSongs
                    : libraryProvider.cachedAllSongs)
                    .where((s) =>
                        !s.isLocal &&
                        !s.id.startsWith('local_') &&
                        s.title.trim().isNotEmpty &&
                        !_numberOnlyRegex.hasMatch(s.title.trim()) &&
                        !s.title.startsWith('AUD-') &&
                        !s.title.startsWith('PTT-'))
                    .toList();
                final key = _computeRandomKey(allSongs);

                if (recommendationService.enabled && key.isNotEmpty) {
                  if (key != _lastRandomKey) {
                    _cachedMixes = recommendationService.generateMixes(
                      allSongs,
                    );
                    _cachedPersonalized = recommendationService
                        .getPersonalizedFeed(allSongs, limit: 12);
                    _lastRandomKey = key;
                  }
                } else {
                  _cachedMixes = const {};
                  _cachedPersonalized = const [];
                  _lastRandomKey = '';
                }

                Map<String, List<Song>> mixes = Map<String, List<Song>>.from(_cachedMixes);
                final dynamicRecs = recommendationService.dynamicRecommendations;

                List<Song> personalizedFeed = (dynamicRecs.isNotEmpty
                    ? dynamicRecs
                    : _cachedPersonalized)
                    .where((s) =>
                        !s.isLocal &&
                        !s.id.startsWith('local_') &&
                        s.title.trim().isNotEmpty &&
                        !_numberOnlyRegex.hasMatch(s.title.trim()) &&
                        !s.title.startsWith('AUD-') &&
                        !s.title.startsWith('PTT-') &&
                        (s.duration == null || s.duration! >= 15))
                    .toList();

                List<Album> recentAlbums = libraryProvider.recentAlbums
                    .where((a) =>
                        !a.isLocal &&
                        !a.id.startsWith('local_') &&
                        a.name.trim().isNotEmpty &&
                        !_numberOnlyRegex.hasMatch(a.name.trim()) &&
                        a.name.toLowerCase() != 'unknown' &&
                        a.name.toLowerCase() != 'unknown album')
                    .toList();
                List<Playlist> playlists = libraryProvider.playlists;

                // Extract recent songs: prioritize actual persistent playback history (YouTube, streams, online)
                // then fall back to profiles indexed in library
                final cachedSongMap = libraryProvider.songsByIdMap;
                final recentSongsFromProfiles = recommendationService.recentlyPlayed
                    .where((id) => cachedSongMap.containsKey(id))
                    .map((id) => cachedSongMap[id]!)
                    .where((s) => !s.isLocal && !s.id.startsWith('local_'))
                    .toList();
                final recentSongs = (playerHistory.isNotEmpty
                    ? playerHistory
                    : recentSongsFromProfiles)
                    .where((s) => !s.isLocal && !s.id.startsWith('local_'))
                    .toList();

                final hasAnyContent = recentSongs.isNotEmpty ||
                    recentAlbums.isNotEmpty ||
                    personalizedFeed.isNotEmpty ||
                    mixes.isNotEmpty ||
                    playlists.isNotEmpty ||
                    _curatedSections.isNotEmpty ||
                    _featuredAlbums.isNotEmpty;

                if (!hasAnyContent) {
                  if (libraryProvider.isLoading) {
                    return _buildLoadingState(isDesktop, hPad);
                  }
                  if (!_hasTriggeredInitialLoad) {
                    _hasTriggeredInitialLoad = true;
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (mounted) {
                        libraryProvider.loadRandomSongs();
                        recommendationService.refreshStudiedRecommendations(force: true);
                      }
                    });
                    return _buildLoadingState(isDesktop, hPad);
                  }
                  return _buildEmptyState(context, libraryProvider, recommendationService, isDesktop, hPad);
                }
                _hasTriggeredInitialLoad = false;

                // Pre-warm audio stream for first candidate track once after build
                final candidateSong = (recentSongs.isNotEmpty && !recentSongs.first.isLocal)
                    ? recentSongs.first
                    : (personalizedFeed.isNotEmpty && !personalizedFeed.first.isLocal
                        ? personalizedFeed.first
                        : null);
                if (candidateSong != null && candidateSong.id != _lastWarmedSongId) {
                  _lastWarmedSongId = candidateSong.id;
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    YtDlpService().warmUpStreamCache(candidateSong.id);
                  });
                }

                return Padding(
                  padding: EdgeInsets.symmetric(horizontal: isDesktop ? 0 : 0),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const SizedBox(height: 12),


                      // 1. REPRODUCCIONES RECIENTES
                      if (recentSongs.isNotEmpty)
                        _buildMixSection(
                          context: context,
                          title: 'Reproducciones recientes',
                          songs: recentSongs,
                          isDesktop: isDesktop,
                          hPad: hPad,
                          onSeeAllTap: () => NavigationHelper.push(
                            context,
                            const HistoryScreen(),
                          ),
                        )
                      else if (recentAlbums.isNotEmpty) ...[
                        HorizontalScrollSection(
                          title: 'Reproducciones recientes',
                          padding: EdgeInsets.symmetric(horizontal: hPad),
                          cardSize: isDesktop ? 180 : 145,
                          onSeeAllTap: () => NavigationHelper.push(
                            context,
                            const HistoryScreen(),
                          ),
                          children: recentAlbums
                              .take(10)
                              .map(
                                (album) => AlbumCard(
                                  album: album,
                                  size: isDesktop ? 180 : 145,
                                  onTap: () => _openAlbum(context, album.id),
                                ),
                              )
                              .toList(),
                        ),
                        const SizedBox(height: 20),
                      ],

                      // 2. MIXES / RECOMENDACIONES DESTACADAS
                      if (personalizedFeed.isNotEmpty)
                        _buildMixSection(
                          context: context,
                          title: 'Mixes recomendados para ti',
                          songs: personalizedFeed,
                          isDesktop: isDesktop,
                          hPad: hPad,
                        ),

                      if (mixes.containsKey('Quick Picks'))
                        _buildMixSection(
                          context: context,
                          title: 'Selecciones rápidas',
                          songs: mixes['Quick Picks']!,
                          isDesktop: isDesktop,
                          hPad: hPad,
                        ),

                      if (mixes.containsKey('Discover Mix'))
                        _buildMixSection(
                          context: context,
                          title: 'Descubrir nuevos éxitos',
                          songs: mixes['Discover Mix']!,
                          isDesktop: isDesktop,
                          hPad: hPad,
                        ),

                      for (final entry in mixes.entries.where(
                        (e) =>
                            e.key != 'Quick Picks' && e.key != 'Discover Mix',
                      ))
                        _buildMixSection(
                          context: context,
                          title: entry.key,
                          songs: entry.value,
                          isDesktop: isDesktop,
                          hPad: hPad,
                        ),

                      // 3. ÁLBUMES DESTACADOS
                      if (_featuredAlbums.isNotEmpty) ...[
                        HorizontalScrollSection(
                          title: 'Álbumes destacados',
                          padding: EdgeInsets.symmetric(horizontal: hPad),
                          cardSize: isDesktop ? 180 : 145,
                          children: _featuredAlbums
                              .take(10)
                              .map(
                                (album) => AlbumCard(
                                  album: album,
                                  size: isDesktop ? 180 : 145,
                                  onTap: () => _openAlbum(context, album.id),
                                ),
                              )
                              .toList(),
                        ),
                        const SizedBox(height: 20),
                      ],

                      // 4. SECCIONES MUSICALES POR GÉNERO
                      for (final def in _curatedDefs)
                        if ((_curatedSections[def.title] ?? const []).isNotEmpty)
                          _buildMixSection(
                            context: context,
                            title: def.title,
                            songs: _curatedSections[def.title]!,
                            isDesktop: isDesktop,
                            hPad: hPad,
                            onSeeAllTap: () => NavigationHelper.push(
                              context,
                              GenreScreen(genre: def.genre),
                            ),
                          ),

                      // 5. PLAYLISTS
                      if (playlists.isNotEmpty) ...[
                        HorizontalScrollSection(
                          title: AppLocalizations.of(context)!.yourPlaylists,
                          padding: EdgeInsets.symmetric(horizontal: hPad),
                          cardSize: isDesktop ? 180 : 145,
                          children: playlists
                              .take(10)
                              .map(
                                (playlist) => _PlaylistCard(
                                  playlist: playlist,
                                  size: isDesktop ? 180 : 145,
                                  onTap: () => Navigator.push(
                                    context,
                                    MaterialPageRoute(
                                      builder: (context) => PlaylistScreen(
                                        playlistId: playlist.id,
                                        playlistName: playlist.name,
                                      ),
                                    ),
                                  ),
                                ),
                              )
                              .toList(),
                        ),
                        const SizedBox(height: 20),
                      ],

                      // 4. FAVORITE PLAYLISTS
                      const FavoritePlaylistsSection(),

                      const SizedBox(height: 150),
                    ],
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLoadingState(bool isDesktop, double hPad) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 16),
        HorizontalShimmerList(
          count: 5,
          child: AlbumCardShimmer(size: isDesktop ? 180 : 145),
        ),
        const SizedBox(height: 24),
        HorizontalShimmerList(
          count: 5,
          child: AlbumCardShimmer(size: isDesktop ? 180 : 145),
        ),
      ],
    );
  }

  Widget _buildEmptyState(
    BuildContext context,
    LibraryProvider libraryProvider,
    RecommendationService recommendationService,
    bool isDesktop,
    double hPad,
  ) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Center(
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: hPad, vertical: 80),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.music_note_rounded,
              size: 64,
              color: isDark ? Colors.white38 : Colors.black26,
            ),
            const SizedBox(height: 16),
            Text(
              'No se pudieron cargar recomendaciones',
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.bold,
                color: isDark ? Colors.white : Colors.black87,
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 8),
            Text(
              'Revisa tu conexión o explora música desde la búsqueda.',
              style: TextStyle(
                fontSize: 14,
                color: isDark ? Colors.white60 : Colors.black54,
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 24),
            ElevatedButton.icon(
              onPressed: () {
                setState(() {
                  _hasTriggeredInitialLoad = false;
                });
                libraryProvider.loadRandomSongs();
                recommendationService.refreshStudiedRecommendations(force: true);
              },
              icon: const Icon(Icons.refresh_rounded),
              label: const Text('Reintentar'),
              style: ElevatedButton.styleFrom(
                backgroundColor: Theme.of(context).colorScheme.primary,
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _openAlbum(BuildContext context, String albumId) {
    NavigationHelper.push(context, AlbumScreen(albumId: albumId));
  }

  Widget _buildMixSection({
    required BuildContext context,
    required String title,
    required List<Song> songs,
    required bool isDesktop,
    required double hPad,
    VoidCallback? onSeeAllTap,
  }) {
    final cleanSongs = songs
        .where((s) =>
            !s.isLocal &&
            !s.id.startsWith('local_') &&
            s.title.trim().isNotEmpty &&
            !_numberOnlyRegex.hasMatch(s.title.trim()))
        .toList();
    if (cleanSongs.isEmpty) return const SizedBox.shrink();

    final topSongs = cleanSongs.take(15).toList();
    final cardSize = isDesktop ? 180.0 : 145.0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(hPad, 8, hPad, 12),
          child: GestureDetector(
            onTap: onSeeAllTap,
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    title,
                    style: TextStyle(
                      fontSize: isDesktop ? 22 : 20,
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.3,
                      color: Theme.of(context).brightness == Brightness.dark
                          ? Colors.white
                          : Colors.black,
                    ),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (onSeeAllTap != null)
                  const Icon(
                    CupertinoIcons.chevron_right,
                    size: 18,
                    color: Colors.grey,
                  ),
              ],
            ),
          ),
        ),
        HorizontalCarouselView(
          itemCount: topSongs.length,
          height: cardSize + 54,
          cardSize: cardSize,
          padding: EdgeInsets.symmetric(horizontal: hPad),
          separatorBuilder: (_, __) => const SizedBox(width: 14),
          itemBuilder: (ctx, index) => _SongCard(
            song: topSongs[index],
            playlist: songs,
            index: index,
            size: cardSize,
          ),
        ),
        const SizedBox(height: 18),
      ],
    );
  }
}

class _SongCard extends StatelessWidget {
  final Song song;
  final List<Song> playlist;
  final int index;
  final double size;

  const _SongCard({
    required this.song,
    required this.playlist,
    required this.index,
    this.size = 145,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    return GestureDetector(
      onTap: () {
        final player = Provider.of<PlayerProvider>(context, listen: false);
        player.playSong(song, playlist: playlist, startIndex: index);
      },
      child: SizedBox(
        width: size,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            AlbumArtwork(
              coverArt: song.coverArt,
              size: size,
              borderRadius: 12,
            ),
            const SizedBox(height: 8),
            Text(
              song.title,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w600,
                color: isDark ? Colors.white : const Color(0xFF1C1C1E),
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: 2),
            Text(
              song.artist ?? 'Groovy',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w400,
                color: isDark ? Colors.grey[400] : Colors.grey[600],
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ),
      ),
    );
  }
}

class _PlaylistCard extends StatelessWidget {
  final dynamic playlist;
  final VoidCallback? onTap;
  final double size;

  const _PlaylistCard({required this.playlist, this.onTap, this.size = 150});

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return GestureDetector(
      onTap: onTap,
      child: SizedBox(
        width: size,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            AlbumArtwork(
              coverArt: playlist.coverArt,
              size: size,
              borderRadius: 8,
              placeholderIcon: Icons.queue_music_rounded,
            ),
            const SizedBox(height: 8),
            Text(
              playlist.name,
              style: Theme.of(
                context,
              ).textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w500),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: 2),
            if (playlist.songCount != null)
              Text(
                '${playlist.songCount} songs',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: isDark ? Colors.white60 : Colors.black54,
                    ),
              ),
          ],
        ),
      ),
    );
  }
}

class _DesktopSongCard extends StatefulWidget {
  final Song song;
  final List<Song> playlist;
  final int index;
  final double size;

  const _DesktopSongCard({
    required this.song,
    required this.playlist,
    required this.index,
    required this.size,
  });

  @override
  State<_DesktopSongCard> createState() => _DesktopSongCardState();
}

class _DesktopSongCardState extends State<_DesktopSongCard> {
  bool _isHovered = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    
    return MouseRegion(
      onEnter: (_) => setState(() => _isHovered = true),
      onExit: (_) => setState(() => _isHovered = false),
      child: GestureDetector(
        onTap: () {
          final p = context.read<PlayerProvider>();
          p.playSong(widget.song, playlist: widget.playlist, startIndex: widget.index);
        },
        child: SizedBox(
          width: widget.size,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              AnimatedScale(
                scale: _isHovered ? 1.04 : 1.0,
                duration: const Duration(milliseconds: 200),
                curve: Curves.easeOut,
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 200),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(8),
                    boxShadow: _isHovered
                        ? [
                            BoxShadow(
                              color: Colors.black.withValues(alpha: 0.3),
                              blurRadius: 16,
                              offset: const Offset(0, 8),
                            ),
                          ]
                        : [],
                  ),
                  child: Stack(
                    children: [
                      AlbumArtwork(
                        coverArt: widget.song.coverArt,
                        size: widget.size,
                        borderRadius: 8,
                      ),
                      if (_isHovered)
                        Positioned(
                          bottom: 8,
                          right: 8,
                          child: Container(
                            decoration: BoxDecoration(
                              color: AppTheme.appleMusicRed,
                              shape: BoxShape.circle,
                            ),
                            padding: const EdgeInsets.all(12),
                            child: const Icon(
                              Icons.play_arrow_rounded,
                              color: Colors.white,
                              size: 24,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                widget.song.title,
                style: theme.textTheme.bodyMedium,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              Text(
                widget.song.artist ?? '',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.textTheme.bodySmall?.color?.withValues(alpha: 0.7),
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
