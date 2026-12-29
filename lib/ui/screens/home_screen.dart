import 'dart:async';

import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../core/constants/app_colors.dart';
import '../../core/theme/app_theme.dart';
import '../../data/paged_feed.dart';
import '../../data/repositories/feed_repository.dart';
import '../../models/video_model.dart';
import '../../providers/downloads_provider.dart';
import '../../services/batch_download.dart';
import '../../services/home_library_service.dart';
import '../../providers/recommendation_settings.dart';
import '../../services/youtube_extraction_service.dart';
import '../../services/google_auth_service.dart';
import '../widgets/download_options_sheet.dart';
import '../widgets/theme_mode_button.dart';
import '../widgets/video_card.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  late final FeedRepository _feed = context.read<FeedRepository>();
  int _category = 0;
  String _query = '';
  String _section = 'Recommended';
  String _durationFilter = 'Any length';
  String _sort = 'Recommended';
  final HomeLibraryService _homeLibrary = HomeLibraryService();
  late final ScrollController _scrollController;
  late Future<FeedResult> _future = _load();
  final Map<String, VideoModel> _selected = {};
  bool _autoLoading = false;
  bool _batchRunning = false;
  String _batchLabel = '';

  @override
  void initState() {
    super.initState();
    _section = context.read<RecommendationSettings>().defaultSection;
    _scrollController = ScrollController()..addListener(_onScroll);
  }

  void _onScroll() {
    if (_autoLoading || !_scrollController.hasClients || _scrollController.position.extentAfter > 500) return;
    final current = _future;
    // Set the guard synchronously before awaiting the page future; scroll
    // notifications can fire many times in the same frame.
    _autoLoading = true;
    unawaited(() async {
      try {
        final result = await current;
        if (!mounted || !identical(current, _future) || !_scrollController.hasClients) return;
        if (_scrollController.position.extentAfter <= 500) {
          await result.feed.loadMore();
        }
      } catch (error) {
        debugPrint('Automatic feed pagination failed: $error');
      } finally {
        _autoLoading = false;
      }
    }());
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  bool get _selecting => _selected.isNotEmpty;
  String get _categoryName => FeedRepository.categories[_category];

  Future<FeedResult> _load({bool refresh = false}) async {
    if (_section == 'Watch Later') {
      return FeedResult(feed: PagedFeed.fixed(await _homeLibrary.watchLater()));
    }
    if (_section == 'History') {
      return FeedResult(feed: PagedFeed.fixed(await _homeLibrary.history()));
    }
    final preferences = context.read<RecommendationSettings>();
    if (_section == 'Subscriptions') {
      final channelIds = preferences.subscriptionsById;
      final legacyChannels = preferences.legacySubscriptions;
      if (channelIds.isEmpty && legacyChannels.isEmpty) {
        return FeedResult(feed: PagedFeed.fixed(const []));
      }

      final youtube = context.read<YoutubeExtractionService>();
      // Stable channel IDs use the source's actual uploads feed. Older saved
      // name-only subscriptions remain supported through an exact-name search.
      final exactFeeds = await Future.wait(
        channelIds.keys.map((id) async {
          try {
            return await youtube.channelUploads(id);
          } on YoutubeServiceException {
            return const <VideoModel>[];
          }
        }),
      );
      final legacyFeeds = await Future.wait(
        legacyChannels.map(
          (channel) => _feed.load(category: 'All', query: 'latest videos by "$channel"', refresh: refresh),
        ),
      );

      final videosById = <String, VideoModel>{};
      for (var i = 0; i < exactFeeds.length; i++) {
        final channelId = channelIds.keys.elementAt(i);
        for (final video in exactFeeds[i]) {
          if (video.channelId == channelId) videosById.putIfAbsent(video.id, () => video);
        }
      }
      for (var i = 0; i < legacyChannels.length; i++) {
        final expectedChannel = legacyChannels[i].trim().toLowerCase();
        for (final video in legacyFeeds[i].videos) {
          if (video.channelName.trim().toLowerCase() == expectedChannel) {
            videosById.putIfAbsent(video.id, () => video);
          }
        }
      }
      final videos = videosById.values.toList()..sort((a, b) => b.published.compareTo(a.published));
      return FeedResult(feed: PagedFeed.fixed(videos));
    }
    final history = _section == 'Recommended' && preferences.personalization
        ? await _homeLibrary.history()
        : const <VideoModel>[];
    final personalQuery = !preferences.personalization
        ? 'popular videos'
        : history.isEmpty
        ? 'recommended videos about ${preferences.interests.join(' ')}'
        : 'more videos like ${history.take(3).map((video) => video.title).join(' ')} ${preferences.interests.join(' ')}';
    final shortTopics = preferences.interests
        .expand((category) => preferences.selectedSubtopics(category))
        .take(5)
        .toList();
    final shortsQuery = preferences.personalization && shortTopics.isNotEmpty
        ? 'YouTube Shorts ${shortTopics.join(' ')} under 3 minutes'
        : 'YouTube Shorts under 3 minutes';
    final sectionQuery = switch (_section) {
      'Trending' => 'popular videos this week',
      'Shorts' => shortsQuery,
      'Recommended' => personalQuery,
      _ => preferences.queryFor(_section),
    };
    final query = _query.isNotEmpty ? _query : sectionQuery;
    return _feed.load(category: _categoryName, query: query, refresh: refresh);
  }

  void _setSection(String section) {
    if (_section == section) return;
    setState(() {
      _section = section;
      _category = 0;
      _query = '';
      _durationFilter = 'Any length';
      _sort = 'Recommended';
      _future = _load();
    });
  }

  List<VideoModel> _visibleVideos(List<VideoModel> source) {
    // Search is remote for discovery feeds, but these sections are already
    // local collections. Apply the same search box locally instead of
    // silently ignoring the query in Watch Later, History, and Subscriptions.
    final localSearch = _query.trim().toLowerCase();
    final searchLocalCollection = const {'Watch Later', 'History', 'Subscriptions'}.contains(_section);
    var videos = source.where((video) {
      if (searchLocalCollection && localSearch.isNotEmpty) {
        final title = video.title.toLowerCase();
        final channel = video.channelName.toLowerCase();
        if (!title.contains(localSearch) && !channel.contains(localSearch)) return false;
      }
      if (_category > 0 && video.category != _categoryName) return false;
      final preferences = context.read<RecommendationSettings>();
      if (_section != 'Subscriptions' && preferences.isHidden(video.channelName)) return false;

      final seconds = _durationSeconds(video.duration);
      if (_section == 'Shorts' && (seconds == null || seconds > 180)) return false;
      return switch (_durationFilter) {
        'Under 5 min' => seconds != null && seconds < 300,
        '5–20 min' => seconds != null && seconds >= 300 && seconds <= 1200,
        'Over 20 min' => seconds != null && seconds > 1200,
        _ => true,
      };
    }).toList();
    final preferences = context.read<RecommendationSettings>();
    if (preferences.personalization &&
        _sort == 'Recommended' &&
        _section != 'Trending' &&
        _section != 'Subscriptions') {
      videos.sort((a, b) => _feedbackScore(preferences, b).compareTo(_feedbackScore(preferences, a)));
    }
    if (_sort == 'Shortest first') {
      videos.sort(
        (a, b) => (_durationSeconds(a.duration) ?? 1 << 30).compareTo(_durationSeconds(b.duration) ?? 1 << 30),
      );
    } else if (_sort == 'Longest first') {
      videos.sort((a, b) => (_durationSeconds(b.duration) ?? -1).compareTo(_durationSeconds(a.duration) ?? -1));
    }
    return videos;
  }

  int _feedbackScore(RecommendationSettings settings, VideoModel video) => settings.feedbackScore(video);

  int? _durationSeconds(String value) {
    final parts = value.split(':');
    if (parts.isEmpty || parts.any((part) => int.tryParse(part) == null)) return null;
    return parts.map(int.parse).reduce((total, part) => total * 60 + part);
  }

  void _reload({bool refresh = false}) => setState(() => _future = _load(refresh: refresh));

  void _toggle(VideoModel video) => setState(() {
    if (_selected.remove(video.id) == null) _selected[video.id] = video;
  });


  void _clearSearch() {
    _query = '';
    _reload();
  }

  /// Paste a YouTube link to open or download it directly.
  Future<void> _openLink() async {
    final controller = TextEditingController();
    final link = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Open YouTube link'),
        content: TextField(
          controller: controller,
          autofocus: true,
          keyboardType: TextInputType.url,
          decoration: const InputDecoration(hintText: 'https://youtu.be/...'),
          onSubmitted: (value) => Navigator.pop(dialogContext, value),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(dialogContext, controller.text), child: const Text('Open')),
        ],
      ),
    );
    controller.dispose();
    if (link == null || link.trim().isEmpty || !mounted) return;
    if (YoutubeExtractionService.extractVideoId(link) == null) {
      _snack('That is not a valid YouTube link.');
      return;
    }
    final youtube = context.read<YoutubeExtractionService>();
    final navigator = Navigator.of(context, rootNavigator: true);
    // Keep a reference to this exact dialog route. If the Home route is
    // removed while metadata is loading, never pop an unrelated route.
    final progressRoute = DialogRoute<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const PopScope(canPop: false, child: Center(child: CircularProgressIndicator())),
    );
    unawaited(navigator.push<void>(progressRoute));
    try {
      final video = await youtube.getVideo(link);
      if (navigator.mounted && progressRoute.isActive) navigator.removeRoute(progressRoute);
      if (!mounted || !navigator.mounted) return;
      context.push('/watch', extra: video);
    } catch (error) {
      if (navigator.mounted && progressRoute.isActive) navigator.removeRoute(progressRoute);
      if (!mounted) return;
      _snack(error is YoutubeServiceException ? error.message : 'Could not open this video.');
    }
  }

  Future<void> _openVideo(VideoModel video, {PagedFeed? shortsFeed}) async {
    if (_section == 'Shorts' && shortsFeed != null && shortsFeed.items.isNotEmpty) {
      await context.push('/shorts', extra: shortsFeed);
    } else {
      await context.push('/watch', extra: video);
    }
    if (mounted &&
        (_section == 'Watch Later' ||
            _section == 'History' ||
            _section == 'Recommended' ||
            _section == 'Subscriptions')) {
      _reload(refresh: true);
    }
  }

  Future<void> _downloadSelected() async {
    final videos = _selected.values.toList();
    final downloadable = videos.where((v) => v.isYoutube).toList();
    if (downloadable.isEmpty) {
      _snack('Sample videos cannot be downloaded.');
      return;
    }
    setState(() {
      _batchRunning = true;
      _batchLabel = batchProgressLabel(0, downloadable.length);
    });
    final youtube = context.read<YoutubeExtractionService>();
    final downloads = context.read<DownloadsProvider>();
    // Fetch manifests a few at a time instead of one by one.
    final result = await runBatch<VideoModel>(
      downloadable,
      (video) async {
        final option = (await youtube.getDownloadOptions(video.youtubeId!)).recommended;
        if (option == null) throw const YoutubeServiceException('No downloadable formats');
        await downloads.start(
          videoId: video.youtubeId!,
          title: video.title,
          channelName: video.channelName,
          thumbnailUrl: video.thumbnailUrl,
          option: option,
        );
      },
      onProgress: (done, total) {
        if (mounted) setState(() => _batchLabel = batchProgressLabel(done, total));
      },
    );
    if (!mounted) return;
    setState(() {
      _batchRunning = false;
      _selected.clear();
    });
    _snack(batchSummary<VideoModel>(result, (v) => v.title, skipped: videos.length - downloadable.length));
  }

  Future<void> _showVideoActions(VideoModel video) async {
    final preferences = context.read<RecommendationSettings>();
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: Wrap(
          children: [
            ListTile(
              leading: const Icon(Icons.thumb_up_outlined),
              title: const Text('Show more like this'),
              onTap: () => Navigator.pop(sheetContext, 'more'),
            ),
            ListTile(
              leading: const Icon(Icons.thumb_down_outlined),
              title: const Text('Show less like this'),
              onTap: () => Navigator.pop(sheetContext, 'less'),
            ),
            ListTile(
              leading: const Icon(Icons.info_outline_rounded),
              title: const Text('Why am I seeing this video?'),
              onTap: () => Navigator.pop(sheetContext, 'why'),
            ),
            ListTile(
              leading: const Icon(Icons.block_outlined),
              title: const Text('Don’t recommend this channel'),
              onTap: () => Navigator.pop(sheetContext, 'hide'),
            ),
            ListTile(
              leading: Icon(
                preferences.isSubscribed(video.channelName, channelId: video.channelId)
                    ? Icons.notifications_off_outlined
                    : Icons.subscriptions_outlined,
              ),
              title: Text(
                preferences.isSubscribed(video.channelName) ? 'Unsubscribe from channel' : 'Subscribe to channel',
              ),
              onTap: () => Navigator.pop(sheetContext, 'subscribe'),
            ),
            if (video.isYoutube)
              ListTile(
                leading: const Icon(Icons.download_outlined),
                title: const Text('Download'),
                onTap: () => Navigator.pop(sheetContext, 'download'),
              ),
          ],
        ),
      ),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case 'more':
        await preferences.recordMoreFor(video);
        _snack('We’ll try to show more videos like this.');
        break;
      case 'less':
        await preferences.recordLessFor(video);
        _snack('We’ll try to show fewer videos like this.');
        break;
      case 'why':
        await showDialog<void>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('Why this video?'),
            content: Text(
              'This video was found through the selected ${_section.toLowerCase()} feed and its search terms. ${preferences.personalization ? 'Your local interests: ${preferences.interests.join(', ')}.' : 'Personalized recommendations are turned off.'} Tube Arena does not use an official YouTube recommendation profile.',
            ),
            actions: [TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('Close'))],
          ),
        );
        break;
      case 'hide':
        await preferences.hideChannel(video.channelName);
        _reload(refresh: true);
        _snack('Channel hidden from personalized recommendations. Search remains available.');
        break;
      case 'subscribe':
        await preferences.toggleSubscription(video.channelName, channelId: video.channelId);
        _snack(
          preferences.isSubscribed(video.channelName)
              ? 'Subscribed to ${video.channelName}.'
              : 'Unsubscribed from ${video.channelName}.',
        );
        if (_section == 'Subscriptions') _reload(refresh: true);
        break;
      case 'download':
        await showDownloadOptionsSheet(context, video);
        break;
    }
  }

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_selecting,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) setState(_selected.clear);
      },
      child: Scaffold(
        appBar: _selecting ? _selectionBar() : _normalBar(),
        body: Column(
          children: [
            SizedBox(
              height: 52,
              child: ListView(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 7),
                scrollDirection: Axis.horizontal,
                children: [
                  for (final section in [
                    'Recommended',
                    'Subscriptions',
                    'Trending',
                    'Study',
                    'Funny',
                    'Romantic',
                    'Technology',
                    'Gaming',
                    'Music',
                    'Science',
                    'Sports',
                    'Watch Later',
                    'Shorts',
                    'History',
                  ])
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ChoiceChip(
                        avatar: Icon(switch (section) {
                          'Recommended' => Icons.auto_awesome_rounded,
                          'Subscriptions' => Icons.subscriptions_rounded,
                          'Study' => Icons.school_rounded,
                          'Funny' => Icons.sentiment_very_satisfied_rounded,
                          'Romantic' => Icons.favorite_border_rounded,
                          'Technology' => Icons.memory_rounded,
                          'Gaming' => Icons.sports_esports_rounded,
                          'Music' => Icons.music_note_rounded,
                          'Science' => Icons.science_rounded,
                          'Sports' => Icons.sports_soccer_rounded,
                          'Trending' => Icons.trending_up_rounded,
                          'Watch Later' => Icons.bookmark_rounded,
                          'Shorts' => Icons.play_circle_outline_rounded,
                          _ => Icons.history_rounded,
                        }, size: 17),
                        label: Text(section),
                        selected: _section == section,
                        onSelected: (_) => _setSection(section),
                      ),
                    ),
                ],
              ),
            ),
            SizedBox(
              height: 52,
              child: Row(
                children: [
                  Expanded(
                    child: ListView.separated(
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 7),
                      scrollDirection: Axis.horizontal,
                      itemCount: FeedRepository.categories.length,
                      itemBuilder: (context, index) => ChoiceChip(
                        label: Text(FeedRepository.categories[index]),
                        selected: index == _category,
                        onSelected: (_) {
                          if (index == _category) return;
                          setState(() {
                            _category = index;
                            _future = _load();
                          });
                        },
                      ),
                      separatorBuilder: (_, _) => const SizedBox(width: 8),
                    ),
                  ),
                  PopupMenuButton<String>(
                    tooltip: 'Filter by duration',
                    initialValue: _durationFilter,
                    onSelected: (value) => setState(() => _durationFilter = value),
                    itemBuilder: (context) => [
                      for (final value in ['Any length', 'Under 5 min', '5–20 min', 'Over 20 min'])
                        PopupMenuItem(value: value, child: Text(value)),
                    ],
                    icon: const Icon(Icons.filter_list_rounded),
                  ),
                  PopupMenuButton<String>(
                    tooltip: 'Sort videos',
                    initialValue: _sort,
                    onSelected: (value) => setState(() => _sort = value),
                    itemBuilder: (context) => [
                      for (final value in ['Recommended', 'Shortest first', 'Longest first'])
                        PopupMenuItem(value: value, child: Text(value)),
                    ],
                    icon: const Icon(Icons.sort_rounded),
                  ),
                ],
              ),
            ),
            if (_query.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: InputChip(
                    label: Text('Search: $_query'),
                    onDeleted: _clearSearch,
                    deleteButtonTooltipMessage: 'Clear search',
                  ),
                ),
              ),
            Expanded(
              child: FutureBuilder<FeedResult>(
                future: _future,
                builder: (context, snapshot) {
                  if (snapshot.connectionState != ConnectionState.done) {
                    return const Center(child: CircularProgressIndicator());
                  }
                  if (snapshot.hasError) {
                    final error = snapshot.error;
                    debugPrint('Home feed load failed: $error');
                    final message = error is YoutubeServiceException
                        ? error.message
                        : 'Unexpected feed error (${error?.runtimeType ?? 'unknown'}).';
                    return RefreshIndicator(
                      onRefresh: () async {
                        _reload(refresh: true);
                        try {
                          await _future;
                        } catch (_) {
                          // The FutureBuilder renders the error after the retry completes.
                        }
                      },
                      child: ListView(
                        physics: const AlwaysScrollableScrollPhysics(),
                        padding: const EdgeInsets.all(16),
                        children: [
                          Card(
                            child: ListTile(
                              leading: const Icon(Icons.cloud_off_rounded, color: AppColors.warning),
                              title: const Text('Could not load videos'),
                              subtitle: Text(message),
                              trailing: TextButton(onPressed: () => _reload(refresh: true), child: const Text('Retry')),
                            ),
                          ),
                        ],
                      ),
                    );
                  }
                  final result = snapshot.data ?? FeedResult.empty();
                  return RefreshIndicator(
                    onRefresh: () async {
                      _reload(refresh: true);
                      await _future;
                    },
                    child: ListenableBuilder(
                      listenable: result.feed,
                      builder: (context, _) {
                        final videos = _visibleVideos(result.feed.items);
                        return ListView.builder(
                          controller: _scrollController,
                          physics: const AlwaysScrollableScrollPhysics(),
                          padding: const EdgeInsets.fromLTRB(16, 4, 16, 80),
                          itemCount: videos.length + 2,
                          itemBuilder: (context, index) {
                            if (index == 0) {
                              if (videos.isEmpty && result.feed.items.isNotEmpty) {
                                return const Padding(
                                  padding: EdgeInsets.symmetric(vertical: 28),
                                  child: Center(child: Text('No videos match these filters')),
                                );
                              }
                              return _sectionBanner(result);
                            }
                            if (index == videos.length + 1) return _footer(result);
                            final video = videos[index - 1];
                            return VideoCard(
                              video: video,
                              multiSelectMode: _selecting,
                              isSelected: _selected.containsKey(video.id),
                              onLongPress: () => _toggle(video),
                              onCheckboxTap: () => _toggle(video),
                              onMore: () => _showVideoActions(video),
                              onTap: () {
                                if (_selecting) {
                                  _toggle(video);
                                } else {
                                  _openVideo(video, shortsFeed: _section == 'Shorts' ? result.feed : null);
                                }
                              },
                            );
                          },
                        );
                      },
                    ),
                  );
                },
              ),
            ),
          ],
        ),
        floatingActionButton: _selecting
            ? FloatingActionButton.extended(
                onPressed: _batchRunning ? null : _downloadSelected,
                label: Text(_batchRunning ? _batchLabel : 'Download selected (${_selected.length})'),
                icon: _batchRunning
                    ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.download_rounded),
              )
            : null,
      ),
    );
  }

  /// Built only when the list is scrolled near its end (ListView builds
  /// lazily), which is what triggers loading the next page.
  Widget _footer(FeedResult result) {
    final feed = result.feed;
    if (feed.isLoading) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 24),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    if (feed.canAutoLoad) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: Center(
          child: TextButton(onPressed: feed.loadMore, child: const Text('Load more')),
        ),
      );
    }
    if (feed.error != null) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: Column(
          children: [
            Text(
              feed.error!,
              textAlign: TextAlign.center,
              style: TextStyle(color: context.textSecondary),
            ),
            TextButton(onPressed: feed.loadMore, child: const Text('Retry')),
          ],
        ),
      );
    }
    if (result.isSample || feed.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 24),
      child: Center(
        child: Text('No more results', style: TextStyle(color: context.textSecondary)),
      ),
    );
  }

  Widget _sectionBanner(FeedResult result) {
    final note = switch (_section) {
      'Trending' => 'Popular discovery from YouTube search — not an official Trending chart.',
      'Recommended' => 'Suggestions shaped by your local interests and watch history. No account or API key required.',
      'Subscriptions' =>
        'Search-based results for channels you have saved as subscribed. Exact channel feeds depend on source support.',
      _ => null,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (note != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(note, style: TextStyle(color: context.textSecondary, fontSize: 12)),
          ),
        if (result.isSample || result.feed.isEmpty) _statusBanner(result),
      ],
    );
  }

  Widget _statusBanner(FeedResult result) {
    if (_section == 'Watch Later' || _section == 'History') {
      return Padding(
        padding: const EdgeInsets.only(top: 72),
        child: Center(
          child: Text(
            _section == 'Watch Later' ? 'Your saved videos will appear here.' : 'Videos you watch will appear here.',
            style: TextStyle(color: context.textSecondary),
          ),
        ),
      );
    }
    if (result.isSample) {
      return Card(
        margin: const EdgeInsets.only(bottom: 12),
        child: ListTile(
          leading: const Icon(Icons.cloud_off_rounded, color: AppColors.warning),
          title: const Text('Showing sample videos'),
          subtitle: Text(result.message ?? 'YouTube could not be reached.'),
          trailing: TextButton(onPressed: () => _reload(refresh: true), child: const Text('Retry')),
        ),
      );
    }
    if (result.videos.isEmpty) {
      return const Padding(
        padding: EdgeInsets.only(top: 80),
        child: Center(child: Text('No matching videos')),
      );
    }
    return const SizedBox.shrink();
  }

  Future<void> _showAccountMenu() async {
    final auth = context.read<GoogleAuthService>();
    final user = auth.currentUser;
    final isInitializing = !auth.isConfigured && auth.configurationError == null;
    final isGuest = user?.isAnonymous ?? true;
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => SafeArea(
        child: Wrap(
          children: [
            ListTile(
              leading: const Icon(Icons.account_circle_outlined),
              title: Text(
                isInitializing
                    ? 'Connecting account…'
                    : isGuest
                    ? 'Guest account'
                    : (user?.email ?? 'Signed-in account'),
              ),
              subtitle: Text(
                isInitializing
                    ? 'Restoring your account session.'
                    : isGuest
                    ? 'Your session is temporary until you link an account.'
                    : 'Your account is connected.',
              ),
            ),
            if (!isInitializing && isGuest) ...[
              ListTile(
                leading: const Icon(Icons.g_mobiledata_rounded),
                title: const Text('Continue with Google'),
                onTap: () => Navigator.pop(sheetContext, 'google'),
              ),
              ListTile(
                leading: const Icon(Icons.email_outlined),
                title: const Text('Continue with email'),
                onTap: () => Navigator.pop(sheetContext, 'email'),
              ),
            ] else if (!isInitializing)
              ListTile(
                leading: const Icon(Icons.logout_rounded),
                title: const Text('Sign out'),
                onTap: () => Navigator.pop(sheetContext, 'signout'),
              ),
          ],
        ),
      ),
    );
    if (!mounted || action == null) return;
    try {
      if (action == 'google') {
        await auth.signIn();
      } else if (action == 'email') {
        final controller = TextEditingController();
        final email = await showDialog<String>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('Continue with email'),
            content: TextField(
              controller: controller,
              keyboardType: TextInputType.emailAddress,
              decoration: const InputDecoration(labelText: 'Email address'),
            ),
            actions: [
              TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('Cancel')),
              FilledButton(
                onPressed: () => Navigator.pop(dialogContext, controller.text.trim()),
                child: const Text('Send link'),
              ),
            ],
          ),
        );
        controller.dispose();
        if (email != null && email.contains('@')) {
          await auth.sendEmailSignInLink(email);
          if (mounted) _snack('Sign-in link sent. Open it on this device to finish linking your account.');
        }
      } else if (action == 'signout') {
        await auth.signOut();
      }
    } catch (error) {
      if (mounted) _snack(auth.lastError ?? 'Account action failed: $error');
    }
  }

  PreferredSizeWidget _normalBar() => AppBar(
    automaticallyImplyLeading: false,
    title: const Text('Tube Arena'),
    actions: [
      IconButton(onPressed: _openLink, tooltip: 'Open YouTube link', icon: const Icon(Icons.add_link_rounded)),
      IconButton(
        onPressed: () async {
          final query = await context.push<String>('/search', extra: _query);
          if (query != null && mounted) {
            _query = query;
            _reload(refresh: true);
          }
        },
        tooltip: 'Search',
        icon: const Icon(Icons.search_rounded),
      ),
      IconButton(
        onPressed: () => context.push('/settings'),
        tooltip: 'Settings',
        icon: const Icon(Icons.settings_outlined),
      ),
      IconButton(
        onPressed: _showAccountMenu,
        tooltip: 'Account and sign in',
        icon: const Icon(Icons.account_circle_outlined),
      ),
      const ThemeModeButton(),
    ],
  );

  PreferredSizeWidget _selectionBar() => AppBar(
    leading: IconButton(
      tooltip: 'Cancel selection',
      icon: const Icon(Icons.close_rounded),
      onPressed: () => setState(_selected.clear),
    ),
    title: Text('${_selected.length} selected'),
    actions: [
      FutureBuilder<FeedResult>(
        future: _future,
        builder: (context, snapshot) => TextButton(
          onPressed: snapshot.data == null
              ? null
              : () => setState(() {
                  for (final v in snapshot.data!.videos) {
                    _selected[v.id] = v;
                  }
                }),
          child: const Text('Select all'),
        ),
      ),
    ],
  );
}
