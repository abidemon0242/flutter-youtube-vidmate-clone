import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:app_links/app_links.dart';
import 'package:provider/provider.dart';

import 'app.dart';
import 'data/repositories/feed_repository.dart';
import 'providers/downloads_provider.dart';
import 'providers/playback_settings.dart';
import 'providers/recommendation_settings.dart';
import 'providers/theme_controller.dart';
import 'services/device_storage_service.dart';
import 'services/download_notification_service.dart';
import 'services/google_auth_service.dart';
import 'services/local_file_manager_service.dart';
import 'services/media_session_service.dart';
import 'services/network_monitor.dart';
import 'services/youtube_extraction_service.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Start Firebase session restoration immediately, but do not hold the first frame
  // on a network-dependent anonymous sign-in.
  final googleAuth = GoogleAuthService();
  final authReady = googleAuth.initialize();

  // Deep links are queued until Firebase has finished initializing.
  final appLinks = AppLinks();
  appLinks.uriLinkStream.listen((uri) {
    unawaited(
      _completeEmailLinkAfterInitialization(
        authReady,
        googleAuth,
        uri.toString(),
        'Email-link sign-in failed',
      ),
    );
  });
  unawaited(_handleInitialEmailLink(appLinks, authReady, googleAuth));

  // Load independent preferences concurrently so they don't serialize startup.
  final themeFuture = ThemeController.load();
  final playbackSettingsFuture = PlaybackSettings.load();
  final recommendationSettingsFuture = RecommendationSettings.load();
  final theme = await themeFuture;
  final playbackSettings = await playbackSettingsFuture;
  final recommendationSettings = await recommendationSettingsFuture;

  final youtube = YoutubeExtractionService();
  final fileManager = LocalFileManagerService();
  final mediaSession = MediaSessionService();
  final storage = DeviceStorageService();
  final downloads = DownloadsProvider(
    source: YoutubeDownloadSource(youtube),
    freeSpace: storage.freeBytes,
    network: ConnectivityNetworkMonitor(),
  );
  // Mirrors download progress into a notification + foreground service.
  DownloadNotificationController(downloads, MethodChannelDownloadNotifier());

  // Show the UI immediately; services finish setting up in the background and
  // each one is awaited lazily by the code that needs it.
  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider<ThemeController>.value(value: theme),
        ChangeNotifierProvider<PlaybackSettings>.value(value: playbackSettings),
        ChangeNotifierProvider<RecommendationSettings>.value(value: recommendationSettings),
        ChangeNotifierProvider<GoogleAuthService>.value(value: googleAuth),
        Provider<YoutubeExtractionService>.value(value: youtube),
        Provider<FeedRepository>(create: (_) => FeedRepository(youtube)),
        ChangeNotifierProvider<DownloadsProvider>.value(value: downloads),
        Provider<LocalFileManagerService>.value(value: fileManager),
        Provider<MediaSessionService>.value(value: mediaSession),
        Provider<DeviceStorageService>.value(value: storage),
      ],
      child: const TubeArenaApp(),
    ),
  );

  unawaited(_initializeInBackground(fileManager, downloads, mediaSession));
}

Future<void> _initializeInBackground(
  LocalFileManagerService fileManager,
  DownloadsProvider downloads,
  MediaSessionService mediaSession,
) async {
  try {
    await fileManager.initialize();
  } catch (error) {
    debugPrint('Storage setup failed: $error');
  }
  await downloads.load();
  await mediaSession.initialize();
}

Future<void> _completeEmailLinkAfterInitialization(
  Future<void> authReady,
  GoogleAuthService googleAuth,
  String link,
  String failureMessage,
) async {
  try {
    await authReady;
    await googleAuth.completeEmailSignInLink(link);
  } catch (error) {
    debugPrint('$failureMessage: $error');
  }
}

Future<void> _handleInitialEmailLink(
  AppLinks appLinks,
  Future<void> authReady,
  GoogleAuthService googleAuth,
) async {
  try {
    final initialLink = await appLinks.getInitialLink();
    if (initialLink == null) return;
    await _completeEmailLinkAfterInitialization(
      authReady,
      googleAuth,
      initialLink.toString(),
      'Initial email-link sign-in failed',
    );
  } catch (error) {
    debugPrint('Could not read the initial app link: $error');
  }
}
