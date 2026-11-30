import 'dart:io';
import 'dart:ui';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' hide RepeatMode;
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../models/song.dart';
import '../models/radio_station.dart';
import '../providers/player_provider.dart';
import '../services/theme_service.dart';
import '../theme/app_theme.dart';
import '../services/youtube_service.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'album_artwork.dart';
import '../screens/now_playing_screen.dart';
import '../services/cast_service.dart';
import '../services/upnp_service.dart';
import '../services/groovy_connect_service.dart';
import 'connect/groovy_connect_icon.dart';
import 'connect/groovy_connect_modal.dart';

class MiniPlayer extends StatelessWidget {
  final VoidCallback? onTap;

  const MiniPlayer({super.key, this.onTap});

  @override
  Widget build(BuildContext context) {
    final isDesktop =
        !kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS);
    if (isDesktop) return const SizedBox.shrink();

    return Selector<PlayerProvider, (Song?, RadioStation?, bool, String?)>(
      selector: (_, p) =>
          (p.currentSong, p.currentRadioStation, p.isPlayingRadio, p.resolvedArtworkUrl),
      builder: (context, data, _) {
        final (currentSong, currentRadioStation, isPlayingRadio, resolvedArtworkUrl) = data;

        void handleTap() {
          if (onTap != null) {
            onTap!();
            return;
          }
          if (currentSong != null) {
            final youtubeService = Provider.of<YoutubeService>(context, listen: false);
            final rawArt = (currentSong.coverArt != null && currentSong.coverArt!.isNotEmpty)
                ? currentSong.coverArt!
                : currentSong.id;
            final coverUrl = youtubeService.getCoverArtUrl(rawArt, size: 800);
            final effectiveCoverUrl = (resolvedArtworkUrl != null && resolvedArtworkUrl.isNotEmpty)
                ? resolvedArtworkUrl
                : coverUrl;

            ImageProvider imageProvider;
            if (effectiveCoverUrl.isNotEmpty) {
              if (currentSong.isLocal || isLocalFilePath(effectiveCoverUrl)) {
                try {
                  final filePath = effectiveCoverUrl.startsWith('file://')
                      ? Uri.parse(effectiveCoverUrl).toFilePath()
                      : effectiveCoverUrl;
                  imageProvider = FileImage(File(filePath));
                } catch (_) {
                  imageProvider = const AssetImage('assets/default_cover.png');
                }
              } else {
                imageProvider = CachedNetworkImageProvider(effectiveCoverUrl);
              }
            } else {
              imageProvider = const AssetImage('assets/default_cover.png');
            }
            final topPadding = MediaQuery.of(context).padding.top;    

            final cachedLyrics = NowPlayingScreen.getCachedLyrics(currentSong) ?? const [];

            showModalBottomSheet(
              context: context,
              isScrollControlled: true,
              useRootNavigator: true,
              enableDrag: false,
              backgroundColor: Colors.transparent,
              builder: (ctx) => NowPlayingScreen(
                topPadding: topPadding,
                image: imageProvider,
                title: currentSong.title,
                artist: (currentSong.artistParticipants?.isNotEmpty == true
                    ? currentSong.artistParticipants!.map((a) => a.name).join(', ')
                    : currentSong.artist) ?? '',
                heroTag: 'cover_${currentSong.id}',
                song: currentSong,
                lyrics: cachedLyrics,
              ),
            );
          }
        }

        if (currentSong == null && !isPlayingRadio) {
          return const SizedBox.shrink();
        }

        final theme = Theme.of(context);
        final isDark = theme.brightness == Brightness.dark;

        final String title;
        final String? subtitle;
        final String? coverArt;

        if (isPlayingRadio && currentRadioStation != null) {
          title = currentRadioStation.name;
          subtitle = 'Internet Radio • LIVE';
          coverArt = null;
        } else if (currentSong != null) {
          title = currentSong.title;
          subtitle =
              currentSong.artistParticipants != null &&
                  currentSong.artistParticipants!.isNotEmpty
              ? currentSong.artistParticipants!.map((a) => a.name).join(', ')
              : currentSong.artist;
          coverArt = (resolvedArtworkUrl != null && resolvedArtworkUrl.isNotEmpty)
              ? resolvedArtworkUrl
              : currentSong.coverArt;
        } else {
          return const SizedBox.shrink();
        }

        final bool isGlass = Provider.of<ThemeService>(context).liquidGlass;

        final Widget row = _MiniPlayerRow(
          title: title,
          subtitle: subtitle,
          coverArt: coverArt,
          isPlayingRadio: isPlayingRadio,
          songId: currentSong?.id,
        );

        if (isGlass) {
          return RepaintBoundary(
            child: Container(
              margin: const EdgeInsets.fromLTRB(12, 4, 12, 0),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(24),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: isDark ? 0.30 : 0.12),
                    blurRadius: 20,
                    offset: const Offset(0, 6),
                  ),
                ],
              ),
              child: GestureDetector(
                onTap: handleTap,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(24),
                  child: BackdropFilter(
                    filter: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
                    child: Container(
                      height: 64,
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: isDark
                              ? [
                                  const Color(0xB82A2A2E),
                                  const Color(0xA618181B),
                                ]
                              : [
                                  const Color(0xCCFFFFFF),
                                  const Color(0xB3F2F2F7),
                                ],
                        ),
                        borderRadius: BorderRadius.circular(24),
                        border: Border.all(
                          color: isDark
                              ? Colors.white.withValues(alpha: 0.22)
                              : Colors.white.withValues(alpha: 0.75),
                          width: 0.9,
                        ),
                      ),
                      child: row,
                    ),
                  ),
                ),
              ),
            ),
          );
        }

        return RepaintBoundary(
          child: GestureDetector(
            onTap: handleTap,
            child: Container(
              height: 64,
              decoration: BoxDecoration(
                color: isDark
                    ? Colors.black.withValues(alpha: 0.95)
                    : Colors.white.withValues(alpha: 0.95),
                border: Border(
                  top: BorderSide(
                    color: isDark
                        ? AppTheme.darkDivider
                        : AppTheme.lightDivider,
                    width: 0.5,
                  ),
                ),
              ),
              child: row,
            ),
          ),
        );
      },
    );
  }
}

class _MiniPlayerRow extends StatelessWidget {
  final String title;
  final String? subtitle;
  final String? coverArt;
  final bool isPlayingRadio;
  final String? songId;

  const _MiniPlayerRow({
    required this.title,
    required this.subtitle,
    required this.coverArt,
    required this.isPlayingRadio,
    this.songId,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Row(
        children: [
          if (isPlayingRadio)
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [Color(0xFFFF2D55), Color(0xFFFF6B35)],
                ),
                borderRadius: BorderRadius.circular(8),
              ),
              child: const Icon(Icons.radio, color: Colors.white, size: 24),
            )
          else if (songId != null)
            Hero(
              tag: 'cover_$songId',
              child: AlbumArtwork(coverArt: coverArt, size: 44, borderRadius: 8),
            )
          else
            AlbumArtwork(coverArt: coverArt, size: 44, borderRadius: 8),
          const SizedBox(width: 14),
          Expanded(
            child: Consumer<GroovyConnectService>(
              builder: (context, groovyConnect, _) {
                final isRemote = groovyConnect.isConnected;
                final remoteDeviceName = groovyConnect.connectedDevice?.name;

                return Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w600,
                        color: isDark ? Colors.white : Colors.black,
                        letterSpacing: -0.3,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 2),
                    if (isRemote && remoteDeviceName != null)
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.speaker_phone_rounded,
                            size: 13,
                            color: AppTheme.appleMusicRed,
                          ),
                          const SizedBox(width: 4),
                          Flexible(
                            child: Text(
                              remoteDeviceName,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: AppTheme.appleMusicRed,
                                letterSpacing: -0.2,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      )
                    else if (subtitle != null && subtitle!.isNotEmpty)
                      Text(
                        subtitle!,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w400,
                          color: isDark ? Colors.white60 : Colors.black54,
                          letterSpacing: -0.2,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                  ],
                );
              },
            ),
          ),
          const SizedBox(width: 8),
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () {}, // Absorb taps so tapping controls area never accidentally triggers handleTap
            child: _MiniPlayerControls(isRadio: isPlayingRadio),
          ),
        ],
      ),
    );
  }
}

class _MiniPlayerControls extends StatelessWidget {
  final bool isRadio;

  const _MiniPlayerControls({this.isRadio = false});

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final color = isDark ? Colors.white : Colors.black;

    final isCastConnected = context.select<CastService, bool>((s) => s.isConnected);
    final isUpnpConnected = context.select<UpnpService, bool>((s) => s.isConnected);
    final isGroovyConnected = context.select<GroovyConnectService, bool>((s) => s.isConnected);
    final isDeviceConnected = isCastConnected || isUpnpConnected || isGroovyConnected;

    return Selector<PlayerProvider, (bool, bool)>(
      selector: (_, p) => (p.isPlaying, p.hasNext),
      builder: (context, data, _) {
        final (isPlaying, hasNext) = data;
        final provider = context.read<PlayerProvider>();

        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Connect Device Button (Spotify Connect icon)
            IconButton(
              onPressed: () {
                HapticFeedback.lightImpact();
                GroovyConnectModal.show(context);
              },
              padding: const EdgeInsets.symmetric(horizontal: 4),
              constraints: const BoxConstraints(minWidth: 38, minHeight: 44),
              icon: GroovyConnectIcon(
                size: 21,
                color: isDeviceConnected
                    ? AppTheme.appleMusicRed
                    : (isDark ? Colors.white70 : Colors.black87),
                isConnected: isDeviceConnected,
                connectedColor: AppTheme.appleMusicRed,
              ),
              tooltip: 'Dispositivos',
            ),

            // Play / Pause Button (Apple Music iconic solid symbol)
            IconButton(
              onPressed: () {
                HapticFeedback.lightImpact();
                provider.togglePlayPause();
              },
              padding: const EdgeInsets.symmetric(horizontal: 8),
              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
              icon: Icon(
                isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
                size: 34,
              ),
              color: color,
            ),

            // Small gap to prevent accidental skip when tapping edge of play/pause
            const SizedBox(width: 4),

            // Next / Fast-Forward Button (Apple Music double arrow)
            IconButton(
              onPressed: hasNext
                  ? () {
                      HapticFeedback.lightImpact();
                      provider.skipNext();
                    }
                  : null,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
              icon: const Icon(
                Icons.fast_forward_rounded,
                size: 30,
              ),
              color: color,
            ),
          ],
        );
      },
    );
  }
}
