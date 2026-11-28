import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'dart:io';
import 'dart:async';
import 'dart:ui';
import 'package:window_manager/window_manager.dart';
import 'package:media_kit/media_kit.dart';
import 'package:just_audio_media_kit/just_audio_media_kit.dart';

import 'l10n/app_localizations.dart';
import 'services/services.dart';
import 'services/windows_title_bar_service.dart';
import 'services/audio_handler.dart';
import 'services/transcoding_service.dart';
import 'services/local_music_service.dart';
import 'services/analytics_service.dart';
import 'services/favorite_playlists_service.dart';
import 'services/recent_searches_service.dart';
import 'services/device_info_service.dart';
import 'models/models.dart';
import 'providers/providers.dart';
import 'screens/screens.dart';
import 'package:dynamic_color/dynamic_color.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'theme/theme.dart';
import 'utils/image_cache.dart';

// Global instance for analytics (to be shown after auth)

class AppScrollBehavior extends MaterialScrollBehavior {
  @override
  Set<PointerDeviceKind> get dragDevices => {
        PointerDeviceKind.touch,
        PointerDeviceKind.mouse,
        PointerDeviceKind.trackpad,
      };
}

final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();

/// Checks if the app is running on an emulator/simulator
Future<bool> _isRunningOnEmulator() async {
  // Allow all legitimate users and custom Android ROMs (MIUI, OxygenOS, LineageOS)
  return false;
}

/// Widget shown when app is running on emulator
class _EmulatorWarningScreen extends StatelessWidget {
  const _EmulatorWarningScreen();

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Builder(
        builder: (context) {
          final l10n = AppLocalizations.of(context)!;
          return Scaffold(
            backgroundColor: Colors.black,
            body: SafeArea(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const Icon(
                      Icons.block_rounded,
                      size: 80,
                      color: Colors.red,
                    ),
                    const SizedBox(height: 32),
                    Text(
                      l10n.emulatorDetected,
                      style: const TextStyle(
                        fontSize: 28,
                        fontWeight: FontWeight.bold,
                        color: Colors.white,
                      ),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 16),
                    Text(
                      l10n.emulatorNotAllowed,
                      style: const TextStyle(
                        fontSize: 16,
                        color: Colors.grey,
                        height: 1.5,
                      ),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 48),
                    FilledButton.icon(
                      onPressed: () {
                        // Exit the app
                        exit(0);
                      },
                      icon: const Icon(Icons.exit_to_app),
                      label: const Text('Exit App'),
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(200, 50),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

class GroovyHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    return super.createHttpClient(context)
      ..badCertificateCallback = (X509Certificate cert, String host, int port) => true;
  }
}

void main() async {
  // Global Crash Guard: Catch any unhandled Flutter or asynchronous errors
  // so the OS does not terminate the app process on network/platform glitches.
  FlutterError.onError = (details) {
    FlutterError.presentError(details);
    debugPrint('[CrashGuard/Flutter] Handled: ${details.exceptionAsString()}');
  };

  PlatformDispatcher.instance.onError = (error, stack) {
    debugPrint('[CrashGuard/Async] Handled unhandled async error: $error');
    return true; // Mark as handled to prevent sudden process exit
  };

  WidgetsFlutterBinding.ensureInitialized();

  if (!kIsWeb) {
    HttpOverrides.global = GroovyHttpOverrides();
  }

  // Initialize version synchronously/early from package_info_plus
  await UpdateService.initVersion();

  if (!kIsWeb && (Platform.isWindows || Platform.isLinux)) {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  }

  final isEmulator = await _isRunningOnEmulator();
  if (isEmulator) {
    runApp(const _EmulatorWarningScreen());
    return;
  }

  // Enable 120Hz/144Hz touch/pointer input resampling for silky-smooth scrolling & gestures
  GestureBinding.instance.resamplingEnabled = true;

  if (!kIsWeb && Platform.isAndroid) {
    DisplayModeService().initialize().catchError((e) {
      debugPrint('Error enabling high refresh rate: $e');
    });
  }

  if (!kIsWeb) {
    try {
      MediaKit.ensureInitialized();
      if (Platform.isWindows || Platform.isLinux) {
        JustAudioMediaKit.title = 'Groovy';
        JustAudioMediaKit.prefetchPlaylist = false;
        JustAudioMediaKit.bufferSize = 32 * 1024 * 1024; // 32MB cache buffer to prevent stalling
        JustAudioMediaKit.protocolWhitelist = const [
          'crypto',
          'data',
          'file',
          'http',
          'https',
          'subfile',
          'tcp',
          'tls',
          'udp',
        ];
        JustAudioMediaKit.ensureInitialized(linux: true, windows: true);
      }
    } catch (e) {
      debugPrint('MediaKit init error: $e');
    }
  }

  if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
    await windowManager.ensureInitialized();
    const windowOptions = WindowOptions(
      size: Size(1160, 680),
      minimumSize: Size(800, 500),
      center: true,
      title: 'Groovy',
    );
    await windowManager.waitUntilReadyToShow(windowOptions, () async {
      await windowManager.setTitle('Groovy');
      await windowManager.setSize(const Size(1160, 680));
      await windowManager.center();
      await windowManager.show();
      await windowManager.focus();
      if (Platform.isWindows) {
        WindowsTitleBarService().initialize();
        WindowsTitleBarService().updateTheme(isDark: true);
      }
    });
  }

  ImageCacheConfig.configure();

  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.dark,
      statusBarBrightness: Brightness.light,
    ),
  );

  final storageService = StorageService();
  final youtubeService = YoutubeService();
  final offlineService = OfflineService();
  final recommendationService = RecommendationService();
  final localMusicService = LocalMusicService();
  final castService = CastService();
  final localeService = LocaleService();
  final upnpService = UpnpService();
  final themeService = ThemeService();

  // Core services needed for initial UI
  await localeService.loadSavedLocale().catchError((e) {
    debugPrint('Failed to load saved locale: $e');
  });
  offlineService.initialize().catchError((e) {
    debugPrint('Failed to initialize offline service: $e');
  });
  recommendationService.initialize().catchError((e) {
    debugPrint('Failed to initialize recommendation service: $e');
  });
  localMusicService.initialize().catchError((e) {
    debugPrint('Failed to initialize local music service: $e');
  });

  // Secondary/background services deferred by 1.5s so initial frame renders instantly
  Future.delayed(const Duration(milliseconds: 1500), () {
    DeviceInfoService().getDeviceInfo().catchError((e) {
      debugPrint('Failed to initialize device info: $e');
      return ClientDeviceInfo(
        platform: 'Unknown',
        deviceModel: 'Groovy Device',
        osVersion: 'Unknown',
        appVersion: UpdateService.currentVersion,
        userAgent: 'GroovyApp/1.0',
      );
    });
    BpmAnalyzerService().initialize().catchError((e) {
      debugPrint('Failed to initialize BPM analyzer: $e');
    });
    FavoritePlaylistsService().initialize().catchError((e) {
      debugPrint('Failed to initialize favorite playlists service: $e');
    });
    AnalyticsService().initialize().catchError((e) {
      debugPrint('Failed to initialize analytics: $e');
    });
    if (!kIsWeb && Platform.isAndroid) {
      Permission.notification.request().catchError((_) => PermissionStatus.denied);
    }
    if (!kIsWeb && (Platform.isWindows || Platform.isLinux)) {
      WindowsSystemService().initialize().catchError((e) {
        debugPrint('Failed to initialize desktop system service: $e');
      });
    }
    if (!kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
      YtDlpService().ensureBinaryAvailable().catchError((e) {
        debugPrint('Failed to ensure yt-dlp binary: $e');
      });
    }
    if (!kIsWeb) {
      AudioCacheService().initialize().catchError((_) {});
    }
  });

  // Parallel async initialization of core services to minimize startup time
  final initResults = await Future.wait([
    themeService.initialize().catchError((e) {
      debugPrint('Failed to initialize theme service: $e');
    }),
    PlayerUiSettingsService().initialize().catchError((e) {
      debugPrint('Failed to initialize player UI settings: $e');
    }),
    RecentSearchesService().initialize().catchError((e) {
      debugPrint('Failed to initialize recent searches service: $e');
    }),
    initAudioService(),
  ]);

  final audioHandler = initResults[3] as GroovyAudioHandler;

  // Create TranscodingService instance to share across providers
  final transcodingService = TranscodingService();

  // Create these providers eagerly (not lazily via `create:`) so their
  // Android Auto callbacks are registered on the audio handler as soon as the
  // engine starts. This matters for the headless cold start: when Android
  // Auto launches the app with no UI, no widget ever reads the providers, so
  // lazy construction would leave the browse tree and search unwired.
  final authProvider = AuthProvider(storageService);
  final playerProvider = PlayerProvider(
    youtubeService,
    storageService,
    castService,
    upnpService,
    audioHandler,
    transcodingService,
  );
  final libraryProvider = LibraryProvider(youtubeService, audioHandler);
  libraryProvider.setLocalMusicService(localMusicService, mergeWithServer: false);
  libraryProvider.setMergeLocalLibrary(false);
  playerProvider.setLibraryProvider(libraryProvider);

  final groovyConnectService = GroovyConnectService();
  playerProvider.setGroovyConnectService(groovyConnectService);

  groovyConnectService.onLibrarySyncReceived = (payload) {
    libraryProvider.handleRemoteLibrarySync(payload);
    final type = payload['type'];
    final songId = payload['songId'];
    if (type == 'favorite_add' && playerProvider.currentSong?.id == songId) {
      playerProvider.setFavoriteLocally(true);
    } else if (type == 'favorite_remove' && playerProvider.currentSong?.id == songId) {
      playerProvider.setFavoriteLocally(false);
    }
  };

  Future.delayed(const Duration(milliseconds: 1500), () {
    groovyConnectService.initialize().catchError((e) {
      debugPrint('Failed to initialize GroovyConnectService: $e');
    });
  });

  void syncConnectAuth() {
    final hasAuth = authProvider.token != null && authProvider.token!.isNotEmpty;
    if (!hasAuth) {
      if (groovyConnectService.isConnected) {
        groovyConnectService.sendControl('pause').catchError((_) => false);
        groovyConnectService.disconnect();
      }
      playerProvider.pause();
    }
    groovyConnectService.updateAuth(
      token: authProvider.token,
      userId: authProvider.currentUser?.id,
      userEmail: authProvider.currentUser?.email,
    );
  }
  syncConnectAuth();
  authProvider.addListener(syncConnectAuth);

  groovyConnectService.onTransferReceived = (
    Song song,
    int positionMs,
    bool isPlaying,
    String fromDevice,
    List<Song>? queue,
    int? queueIndex,
  ) async {
    debugPrint('[GroovyConnect] Playback transferred from $fromDevice: ${song.title} at ${positionMs}ms');
    playerProvider.disableGroovyConnectRemote();
    // Immediately report heartbeat with new song to backend so controller sees it instantly
    Duration? initialPos;
    if (positionMs > 0) {
      final totalMs = (song.duration != null && song.duration! > 0) ? song.duration! * 1000 : 0;
      if (totalMs == 0 || positionMs < totalMs - 4000) {
        initialPos = Duration(milliseconds: positionMs);
      }
    }
    await playerProvider.playSong(
      song,
      playlist: queue,
      startIndex: queueIndex,
      initialPosition: initialPos,
      forcePlay: isPlaying,
    );
    if (!isPlaying) {
      await playerProvider.pause();
    }
    playerProvider.sendTelemetryHeartbeatNow(overridePlaying: isPlaying, overrideSong: song);
  };

  groovyConnectService.onCommandReceived = (String action, dynamic value) {
    debugPrint('[GroovyConnect] Remote command received: $action ($value)');
    if (action != 'volume') {
      playerProvider.disableGroovyConnectRemote();
    }
    switch (action) {
      case 'play':
        playerProvider.play();
        break;
      case 'pause':
        playerProvider.pause();
        break;
      case 'togglePlayPause':
        playerProvider.togglePlayPause();
        break;
      case 'skipNext':
        playerProvider.skipNext();
        break;
      case 'skipPrevious':
        playerProvider.skipPrevious();
        break;
      case 'seek':
        if (value is num) {
          playerProvider.seek(Duration(milliseconds: value.toInt()));
        }
        break;
      case 'volume':
        if (value is num) {
          playerProvider.setVolume(value.toDouble().clamp(0.0, 1.0));
        }
        break;
    }
    playerProvider.sendTelemetryHeartbeatNow();
  };

  groovyConnectService.onProvidePlayerStatus = () {
    return {
      'isPlaying': playerProvider.isPlaying,
      'song': playerProvider.currentSong?.toJson(),
      'positionMs': playerProvider.position.inMilliseconds,
      'durationMs': playerProvider.duration.inMilliseconds,
      'volume': playerProvider.volume,
    };
  };

  DeepLinkService().initialize(
    playerProvider: playerProvider,
    libraryProvider: libraryProvider,
  );

  final Widget appWithProviders = MultiProvider(
    providers: [
      Provider<StorageService>.value(value: storageService),
      Provider<YoutubeService>.value(value: youtubeService),
      ChangeNotifierProvider<RecommendationService>.value(
        value: recommendationService,
      ),
      ChangeNotifierProvider<RecentSearchesService>.value(
        value: RecentSearchesService(),
      ),
      ChangeNotifierProvider<TranscodingService>.value(
        value: transcodingService,
      ),
      ChangeNotifierProvider<LocalMusicService>.value(value: localMusicService),
      ChangeNotifierProvider<AuthProvider>.value(value: authProvider),
      ChangeNotifierProvider<CastService>.value(value: castService),
      ChangeNotifierProvider<LocaleService>.value(value: localeService),
      ChangeNotifierProvider<ThemeService>.value(value: themeService),
      ChangeNotifierProvider<UpnpService>.value(value: upnpService),
      ChangeNotifierProvider<GroovyConnectService>.value(value: groovyConnectService),
      ChangeNotifierProvider<PlayerProvider>.value(value: playerProvider),
      ChangeNotifierProvider<LibraryProvider>.value(value: libraryProvider),
    ],
    child: const GroovyApp(),
  );

  runApp(appWithProviders);
}

class GroovyApp extends StatelessWidget {
  const GroovyApp({super.key});

  @override
  Widget build(BuildContext context) {
    final localeService = Provider.of<LocaleService>(context);
    final themeService = Provider.of<ThemeService>(context);

    return DynamicColorBuilder(
      builder: (ColorScheme? lightDynamic, ColorScheme? darkDynamic) {
        final accent = themeService.accentColor.color;

        final ThemeData light;
        final ThemeData dark;

        if (lightDynamic != null && darkDynamic != null) {
          // Override dynamic color scheme with user-selected accent color
          final harmonisedLight = lightDynamic.harmonized().copyWith(
                primary: accent,
                secondary: accent.withAlpha(200),
              );
          final harmonisedDark = darkDynamic.harmonized().copyWith(
                primary: accent,
                secondary: accent.withAlpha(200),
              );
          light = AppTheme.lightThemeFromScheme(harmonisedLight);
          dark = AppTheme.darkThemeFromScheme(harmonisedDark);
        } else {
          light = AppTheme.lightThemeWith(accent);
          dark = AppTheme.darkThemeWith(accent);
        }

        return MaterialApp(
          title: 'Groovy',
          debugShowCheckedModeBanner: false,
          theme: light,
          darkTheme: dark,
          themeMode: themeService.themeMode,
          scrollBehavior: AppScrollBehavior(),
          navigatorKey: navigatorKey,
          locale: localeService.currentLocale,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          localeResolutionCallback: (locale, supportedLocales) {
            if (localeService.currentLocale != null) {
              return localeService.currentLocale;
            }
            if (locale != null) {
              for (var supportedLocale in supportedLocales) {
                if (supportedLocale.languageCode == locale.languageCode) {
                  return supportedLocale;
                }
              }
            }
            return const Locale('es');
          },
          home: const AuthWrapper(),
          navigatorObservers: [
            AnalyticsNavigatorObserver(),
            DisplayModeRouteObserver(),
          ],
          builder: (context, child) {
            if (!kIsWeb && Platform.isWindows) {
              final isDark = Theme.of(context).brightness == Brightness.dark;
              WindowsTitleBarService().updateTheme(
                isDark: isDark,
                customBackgroundColor:
                    isDark ? const Color(0xFF000000) : const Color(0xFFFFFFFF),
              );
            }
            return child ?? const SizedBox.shrink();
          },
        );
      },
    );
  }
}

class AuthWrapper extends StatelessWidget {
  const AuthWrapper({super.key});

  @override
  Widget build(BuildContext context) {
    final authProvider = Provider.of<AuthProvider>(context);

    if (authProvider.isInitialLoading) {
      return Scaffold(
        backgroundColor: const Color(0xFF0C0D10),
        body: Center(
          child: CircularProgressIndicator(
            color: AppTheme.appleMusicRed,
          ),
        ),
      );
    }

    if (!authProvider.isAuthenticated) {
      return const LoginScreen();
    }

    return const MainScreen();
  }
}
