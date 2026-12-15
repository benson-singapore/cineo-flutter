import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/models/media.dart';
import '../../data/huangguo/huangguo_client.dart';
import '../../data/huangguo/huangguo_settings_store.dart';
import '../../data/repositories/local_media_repository.dart';
import '../../shared/widgets/media_image.dart';
import '../player/player_screen.dart';

/// 片库里的“短剧”分类：数据来自红果短剧。播放地址在点击时现取，因为会过期。
class ShortDramaScreen extends StatefulWidget {
  const ShortDramaScreen({
    super.key,
    required this.store,
    this.repository,
    this.onProgressChanged,
    this.onProgressFlush,
  });

  final HuangguoSettingsStore store;
  final LocalMediaRepository? repository;
  final Future<void> Function(MediaItem media, WatchProgress progress)?
      onProgressChanged;
  final Future<void> Function(MediaItem media, WatchProgress progress)?
      onProgressFlush;

  @override
  State<ShortDramaScreen> createState() => _ShortDramaScreenState();
}

class _ShortDramaScreenState extends State<ShortDramaScreen> {
  HuangguoClient? _client;
  List<HuangguoGenre> _genres = const [];
  String? _genre;
  String _query = '';
  final _searchController = TextEditingController();
  final _scroll = ScrollController();
  List<HuangguoVideo> _videos = const [];
  String? _cursor;
  bool _loading = true;
  bool _loadingMore = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_maybeLoadMore);
    _start();
  }

  @override
  void dispose() {
    _client?.close();
    _searchController.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _start() async {
    final config = await widget.store.resolved();
    if (config == null) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '还没有配置红果短剧';
        });
      }
      return;
    }
    _client = HuangguoClient(config);
    try {
      final genres = await _client!.genres();
      if (!mounted) return;
      setState(() => _genres = genres);
    } catch (_) {
      // Genres are optional; the browse list still works without them.
    }
    await _reload();
  }

  Future<void> _reload() async {
    final client = _client;
    if (client == null) return;
    setState(() {
      _loading = true;
      _error = null;
      _videos = const [];
      _cursor = null;
    });
    try {
      final page = _query.isEmpty
          ? await client.browse(genre: _genre)
          : await client.search(_query);
      if (!mounted) return;
      setState(() {
        _videos = page.videos;
        _cursor = page.cursor;
      });
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _maybeLoadMore() {
    if (_loadingMore || _loading || _cursor == null) return;
    if (_scroll.position.extentAfter > 400) return;
    _loadMore();
  }

  Future<void> _loadMore() async {
    final client = _client;
    final cursor = _cursor;
    if (client == null || cursor == null) return;
    setState(() => _loadingMore = true);
    try {
      final page = _query.isEmpty
          ? await client.browse(genre: _genre, cursor: cursor)
          : await client.search(_query, cursor: cursor);
      if (!mounted) return;
      setState(() {
        _videos = [..._videos, ...page.videos];
        _cursor = page.cursor;
      });
    } catch (_) {
      // Keep what is loaded; the next scroll retries.
    } finally {
      if (mounted) setState(() => _loadingMore = false);
    }
  }

  void _submitSearch(String text) {
    _query = text.trim();
    _reload();
  }

  void _pickGenre(String? id) {
    if (_genre == id) return;
    _genre = id;
    _query = '';
    _searchController.clear();
    _reload();
  }

  void _openSeries(HuangguoVideo video) {
    final client = _client;
    if (client == null) return;
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => ShortDramaDetailScreen(
        client: client,
        video: video,
        repository: widget.repository,
        onProgressChanged: widget.onProgressChanged,
        onProgressFlush: widget.onProgressFlush,
      ),
    ));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('短剧'), actions: [
        IconButton(
          tooltip: '刷新',
          onPressed: _client == null ? null : _reload,
          icon: const Icon(Icons.refresh_rounded),
        ),
      ]),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: TextField(
              controller: _searchController,
              textInputAction: TextInputAction.search,
              onSubmitted: _submitSearch,
              decoration: const InputDecoration(
                hintText: '搜索短剧',
                prefixIcon: Icon(Icons.search_rounded),
              ),
            ),
          ),
          if (_genres.isNotEmpty)
            SizedBox(
              height: 48,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                children: [
                  _chip('全部', _genre == null, () => _pickGenre(null)),
                  for (final genre in _genres)
                    _chip(genre.name, _genre == genre.id,
                        () => _pickGenre(genre.id)),
                ],
              ),
            ),
          Expanded(child: _body()),
        ],
      ),
    );
  }

  Widget _chip(String label, bool selected, VoidCallback onTap) => Padding(
        padding: const EdgeInsets.only(right: 8),
        child: ChoiceChip(
          label: Text(label),
          selected: selected,
          onSelected: (_) => onTap(),
        ),
      );

  Widget _body() {
    if (_loading && _videos.isEmpty)
      return const Center(child: CircularProgressIndicator());
    if (_error != null) {
      return Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Text(_error!, textAlign: TextAlign.center),
          const SizedBox(height: 12),
          if (_client != null)
            FilledButton(onPressed: _reload, child: const Text('重试')),
        ]),
      );
    }
    if (_videos.isEmpty) return const Center(child: Text('没有找到内容'));
    return GridView.builder(
      controller: _scroll,
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 172,
        mainAxisSpacing: 16,
        crossAxisSpacing: 12,
        childAspectRatio: 0.62,
      ),
      itemCount: _videos.length,
      itemBuilder: (_, index) {
        final video = _videos[index];
        return InkWell(
          onTap: () => _openSeries(video),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                  child: MediaImage(
                      url: video.cover,
                      borderRadius: BorderRadius.circular(8))),
              const SizedBox(height: 6),
              Text(video.title, maxLines: 2, overflow: TextOverflow.ellipsis),
              if (video.episodeCount > 0)
                Text('全${video.episodeCount}集',
                    style: Theme.of(context).textTheme.bodySmall),
            ],
          ),
        );
      },
    );
  }
}

class ShortDramaDetailScreen extends StatefulWidget {
  const ShortDramaDetailScreen({
    super.key,
    required this.client,
    required this.video,
    this.repository,
    this.onProgressChanged,
    this.onProgressFlush,
    this.autoResume = false,
  });

  final HuangguoClient client;
  final HuangguoVideo video;
  final LocalMediaRepository? repository;
  final Future<void> Function(MediaItem media, WatchProgress progress)?
      onProgressChanged;
  final Future<void> Function(MediaItem media, WatchProgress progress)?
      onProgressFlush;

  /// Starts the last watched episode as soon as the episode list is loaded.
  final bool autoResume;

  @override
  State<ShortDramaDetailScreen> createState() => _ShortDramaDetailScreenState();
}

class _ShortDramaDetailScreenState extends State<ShortDramaDetailScreen> {
  static const _accent = Color(0xFFFF9A3C);
  static const _sourceName = '红果短剧';

  List<HuangguoEpisode>? _episodes;
  String _intro = '';
  String? _error;
  bool _resolving = false;
  List<WatchProgress> _history = const [];
  // Seasons of the series; empty when the series has no season switch.
  List<HuangguoSeason> _seasons = const [];
  // The series id of the selected season, used for episodes, play and history.
  late String _seriesId = widget.video.id;
  // The horizontal episode strip moves to the last watched episode; cards are a fixed step apart.
  final _episodeStrip = ScrollController();
  static const _stripStep = 162.0; // card width 150 + 12 gap
  int? _stripScrolledTo;

  // Each season is its own media, so its progress and resume point stay apart.
  String get _mediaId => 'huangguo:$_seriesId';

  @override
  void dispose() {
    _episodeStrip.dispose();
    super.dispose();
  }

  /// Moves the strip to [watchedAt] once per target, after this frame has laid the cards out.
  void _scheduleStripJump(int watchedAt) {
    if (watchedAt == _stripScrolledTo) return;
    _stripScrolledTo = watchedAt;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_episodeStrip.hasClients) return;
      _episodeStrip.jumpTo((watchedAt * _stripStep)
          .clamp(0.0, _episodeStrip.position.maxScrollExtent)
          .toDouble());
    });
  }

  Future<void> _loadHistory() async {
    final all = await widget.repository?.watchHistory() ?? const [];
    if (!mounted) return;
    setState(() =>
        _history = all.where((entry) => entry.mediaId == _mediaId).toList());
  }

  /// Newest record of an episode. Records from the TV only know its number.
  static WatchProgress? _savedIn(
      List<WatchProgress> history, HuangguoEpisode episode) {
    for (final entry in history) {
      if (entry.episodeNumber == episode.index ||
          entry.episodeId == episode.videoId) {
        return entry;
      }
    }
    return null;
  }

  WatchProgress? _savedFor(HuangguoEpisode episode) =>
      _savedIn(_history, episode);

  /// Position in [episodes] of the last watched episode of this season, or -1 when none.
  int _lastWatchedIndex(List<HuangguoEpisode> episodes) {
    if (_history.isEmpty) return -1;
    final last = _history.first;
    return episodes.indexWhere((episode) =>
        episode.index == last.episodeNumber || episode.videoId == last.episodeId);
  }

  /// The episode to continue: the last watched one, or the next when finished.
  HuangguoEpisode? get _continueEpisode {
    final episodes = _episodes;
    if (episodes == null || _history.isEmpty) return null;
    final last = _history.first;
    final at = episodes.indexWhere((episode) =>
        episode.index == last.episodeNumber ||
        episode.videoId == last.episodeId);
    if (at < 0) return null;
    return last.isComplete && at + 1 < episodes.length
        ? episodes[at + 1]
        : episodes[at];
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      // Intro and the base series' episodes load at once. The season list loads in the
      // background and never holds the page; a failed season list counts as no switch.
      final introFuture =
          widget.client.intro(widget.video.id).catchError((_) => '');
      final episodesFuture = widget.client.episodes(widget.video.id);
      final seasonsFuture = widget.client
          .seasons(widget.video.id)
          .catchError((_) => const <HuangguoSeason>[]);
      _seasonList = seasonsFuture;
      _seasonsApplied = _applySeasons(seasonsFuture);
      final historyFuture = _loadHistory();
      final results = await Future.wait<Object>([episodesFuture, introFuture]);
      await historyFuture;
      if (!mounted) return;
      setState(() {
        // A season picked while these loaded has already set its own episodes.
        if (_seriesId == widget.video.id) {
          _episodes = results[0] as List<HuangguoEpisode>;
        }
        _intro = results[1] as String;
      });
      // Resume needs the final season, so wait for the season list only here.
      if (widget.autoResume) {
        await _seasonsApplied;
        final resume = _continueEpisode;
        if (mounted && resume != null) await _play(resume);
      }
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    }
  }

  Future<void> _seasonsApplied = Future.value();
  Future<List<HuangguoSeason>> _seasonList = Future.value(const []);

  /// Shows the season switch when the list arrives. The opened season stays selected; only
  /// when it is not in the list, switches to the first season that is out.
  Future<void> _applySeasons(Future<List<HuangguoSeason>> seasonsFuture) async {
    final seasons = await seasonsFuture;
    if (!mounted) return;
    setState(() => _seasons = seasons);
    if (_seriesId != widget.video.id) return;
    if (seasons.any((season) => season.seriesId == _seriesId)) return;
    final first = seasons.where((season) => !season.upcoming).firstOrNull;
    if (first != null) {
      await _selectSeason(first.seriesId);
    }
  }

  /// Switches the season: shows its episodes and its own history.
  Future<void> _selectSeason(String seriesId) async {
    if (seriesId == _seriesId) return;
    setState(() {
      _seriesId = seriesId;
      _episodes = null;
      _stripScrolledTo = null;
    });
    try {
      await _loadHistory();
      final episodes = await widget.client.episodes(seriesId);
      if (!mounted || _seriesId != seriesId) return;
      setState(() => _episodes = episodes);
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(error.toString())));
        setState(() => _episodes = const []);
      }
    }
  }

  Widget _seasonSwitch() => SizedBox(
        height: 40,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          itemCount: _seasons.length,
          separatorBuilder: (_, __) => const SizedBox(width: 10),
          itemBuilder: (context, index) {
            final season = _seasons[index];
            final selected = season.seriesId == _seriesId;
            return ChoiceChip(
              label: Text(season.displayName),
              selected: selected,
              selectedColor: _accent,
              labelStyle: TextStyle(
                  color: selected ? Colors.black : Colors.white70,
                  fontWeight: FontWeight.w600),
              backgroundColor: const Color(0xFF1C1C1E),
              onSelected: season.upcoming || _resolving
                  ? null
                  : (_) => _selectSeason(season.seriesId),
            );
          },
        ),
      );

  String _episodeLabel(HuangguoEpisode episode) => '第 ${episode.index} 集';

  /// The season tag of the selected season, saved with its history ("第2季").
  String get _seasonTag {
    for (final season in _seasons) {
      if (season.seriesId != _seriesId) continue;
      return season.label.isNotEmpty ? season.label : season.title;
    }
    return '';
  }

  PlaybackOption _optionFor(HuangguoEpisode episode, String url) =>
      PlaybackOption(
        id: episode.videoId,
        sourceId: 'huangguo',
        label: _seasonTag.isEmpty
            ? _episodeLabel(episode)
            : '${_seasonTag.trim()} ${_episodeLabel(episode)}',
        url: url,
        quality: _sourceName,
      );

  /// Resolves an episode of [seriesId]. Bound per season, so the player keeps its own season.
  Future<PlaybackOption> Function(PlaybackOption) _resolverFor(
          String seriesId) =>
      (option) => _resolveOption(option, seriesId);

  /// Resolution list and choice for the player, bound to the same season as [_resolverFor].
  PlaybackQualityControl _qualityControlFor(String seriesId) =>
      PlaybackQualityControl(
        load: (option) async {
          final options = await widget.client.qualities(
            videoId: option.id,
            seriesId: seriesId,
          );
          final choice = huangguoQualityChoices.forSeries(seriesId);
          return PlaybackQualityOptions(
            names: [for (final quality in options) quality.name],
            active: chooseHuangguoQuality(options, choice).name,
            choice: choice,
          );
        },
        choose: (name) => huangguoQualityChoices.choose(seriesId, name),
      );

  Future<PlaybackOption> _resolveOption(
      PlaybackOption option, String seriesId) async {
    // Fetched when the episode is opened: play addresses expire after about 15 minutes.
    final url = await widget.client.playUrl(
      videoId: option.id,
      seriesId: seriesId,
      quality: huangguoQualityChoices.forSeries(seriesId),
    );
    return PlaybackOption(
      id: option.id,
      sourceId: option.sourceId,
      label: option.label,
      url: url.toString(),
      quality: option.quality,
    );
  }

  /// Player data of one season, built from its episodes and its own history.
  PlayerSeasonContent _contentFor(
    String seriesId,
    List<HuangguoEpisode> episodes,
    List<WatchProgress> history,
  ) {
    final numbers = <String, int>{
      for (final item in episodes) item.videoId: item.index,
    };
    return PlayerSeasonContent(
      media: MediaItem(
        id: 'huangguo:$seriesId',
        sourceId: 'huangguo',
        remoteId: seriesId,
        sourceName: _sourceName,
        title: widget.video.title,
        description: '',
        year: 0,
        kind: MediaKind.series,
        posterUrl: widget.video.cover,
        backdropUrl: widget.video.cover,
        genres: const [],
        rating: 0,
        duration: Duration.zero,
        playbackOptions: [
          for (final item in episodes) _optionFor(item, ''),
        ],
      ),
      resolveOption: _resolverFor(seriesId),
      qualityControl: _qualityControlFor(seriesId),
      episodeNumberFor: (option) => numbers[option.id],
      initialPositions: {
        for (final item in episodes)
          if (_savedIn(history, item) case final entry? when !entry.isComplete)
            item.videoId: entry.position,
      },
    );
  }

  PlayerSeasons _playerSeasons(String seriesId, ValueChanged<String> onPlayed) {
    final client = widget.client;
    final repository = widget.repository;
    return PlayerSeasons(
      onPlayed: onPlayed,
      currentId: seriesId,
      currentLabel: _seasonList.then((seasons) => seasons.length > 1
          ? seasons
                  .where((season) => season.seriesId == seriesId)
                  .firstOrNull
                  ?.displayName ??
              '选季'
          : null),
      list: () async => [
        for (final season in await client.seasons(seriesId))
          PlayerSeason(
            id: season.seriesId,
            label: season.displayName,
            upcoming: season.upcoming,
          ),
      ],
      load: (id) async {
        final episodes = await client.episodes(id);
        final all = await repository?.watchHistory() ?? const [];
        return _contentFor(
          id,
          episodes,
          all.where((entry) => entry.mediaId == 'huangguo:$id').toList(),
        );
      },
    );
  }

  Future<void> _play(HuangguoEpisode episode) async {
    final seriesId = _seriesId;
    setState(() => _resolving = true);
    try {
      final option = await _resolveOption(
        _optionFor(episode, ''),
        seriesId,
      );
      if (!mounted) return;
      final episodes = _episodes ?? const <HuangguoEpisode>[];
      await _loadHistory();
      // Resume from the saved position of this episode, like other sources.
      final saved = _savedFor(episode);
      final resumeAt =
          saved == null || saved.isComplete ? Duration.zero : saved.position;
      final content = _contentFor(seriesId, episodes, _history);
      if (!mounted) return;
      // The player may move to another season; this page follows it afterwards.
      var playedSeriesId = seriesId;
      await Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => PlayerScreen(
          media: content.media,
          option: option,
          initialPosition: resumeAt,
          initialPositions: content.initialPositions,
          episodeNumberFor: content.episodeNumberFor,
          onProgressChanged: widget.onProgressChanged ?? (_, __) async {},
          onProgressFlush: widget.onProgressFlush,
          episodeId: option.id,
          resolveOption: content.resolveOption,
          qualityControl: content.qualityControl,
          seasons: _playerSeasons(seriesId, (id) => playedSeriesId = id),
        ),
      ));
      if (!mounted) return;
      if (playedSeriesId == seriesId) {
        await _loadHistory();
      } else {
        // Not awaited, so a caller can leave its stale episode list at once.
        unawaited(_selectSeason(playedSeriesId));
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(error.toString())));
      }
    } finally {
      if (mounted) setState(() => _resolving = false);
    }
  }

  void _openAllEpisodes(List<HuangguoEpisode> episodes) {
    final seriesId = _seriesId;
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (pageContext) => _AllEpisodesScreen(
        title: widget.video.title,
        cover: widget.video.cover,
        episodes: episodes,
        labelOf: _episodeLabel,
        onPlay: (episode) async {
          await _play(episode);
          // This list belongs to the old season, so return to the detail page.
          if (pageContext.mounted && _seriesId != seriesId) {
            Navigator.of(pageContext).pop();
          }
        },
      ),
    ));
  }

  Widget _sectionTitle(String title, {Widget? trailing}) => Row(
        children: [
          Container(width: 4, height: 18, color: _accent),
          const SizedBox(width: 8),
          Text(title,
              style: const TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                  color: Colors.white)),
          const Spacer(),
          if (trailing != null) trailing,
        ],
      );

  Widget _metaChip(String text) => Padding(
        padding: const EdgeInsets.only(right: 12),
        child: Text(text,
            style: const TextStyle(color: Color(0xFFB0B0B0), fontSize: 13)),
      );

  @override
  Widget build(BuildContext context) {
    final video = widget.video;
    final episodes = _episodes ?? const <HuangguoEpisode>[];
    final ready = _episodes != null && episodes.isNotEmpty;
    final watchedAt = _lastWatchedIndex(episodes);
    if (ready && watchedAt >= 0) _scheduleStripJump(watchedAt);
    return Scaffold(
      backgroundColor: Colors.black,
      // The error state has no cover to hold the back button.
      appBar: _error != null ? AppBar(backgroundColor: Colors.black) : null,
      body: _error != null
          ? Center(child: Text(_error!))
          : ListView(
              padding: const EdgeInsets.only(bottom: 32),
              children: [
                // Same poster header as the other sources' detail page.
                Stack(
                  children: [
                    AspectRatio(
                      aspectRatio: 2 / 3,
                      child: MediaImage(url: video.cover),
                    ),
                    Positioned.fill(
                      child: SafeArea(
                        bottom: false,
                        child: Align(
                          alignment: Alignment.topLeft,
                          child: Padding(
                            padding: const EdgeInsets.only(left: 12, top: 4),
                            child: IconButton(
                              tooltip: '返回',
                              color: Colors.white,
                              onPressed: () => Navigator.of(context).maybePop(),
                              icon:
                                  const Icon(Icons.arrow_back_ios_new_rounded),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(video.title,
                          style: const TextStyle(
                              fontSize: 22,
                              fontWeight: FontWeight.w800,
                              color: Colors.white)),
                      const SizedBox(height: 10),
                      Row(children: [
                        _metaChip('剧集'),
                        _metaChip('短剧'),
                        if (video.episodeCount > 0)
                          _metaChip('全${video.episodeCount}集'),
                      ]),
                      const SizedBox(height: 16),
                      SizedBox(
                        width: double.infinity,
                        height: 48,
                        child: FilledButton.icon(
                          style: FilledButton.styleFrom(
                              backgroundColor: _accent,
                              foregroundColor: Colors.black),
                          onPressed: !ready || _resolving
                              ? null
                              : () => _play(_continueEpisode ?? episodes.first),
                          icon: const Icon(Icons.play_arrow_rounded),
                          label: Text(
                              _continueEpisode == null
                                  ? '播放'
                                  : '继续观看 ${_episodeLabel(_continueEpisode!)}',
                              style:
                                  const TextStyle(fontWeight: FontWeight.w700)),
                        ),
                      ),
                      const SizedBox(height: 24),
                      _sectionTitle('简介'),
                      const SizedBox(height: 8),
                      Text(
                        _intro.isEmpty ? '暂无简介' : _intro,
                        style: TextStyle(
                          color: _intro.isEmpty
                              ? const Color(0xFF8A8A8A)
                              : Colors.white70,
                          height: 1.5,
                        ),
                      ),
                      const SizedBox(height: 24),
                      _sectionTitle('播放来源'),
                      const SizedBox(height: 10),
                      Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: const Color(0xFF1C1C1E),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: const Row(children: [
                          Icon(Icons.dns_outlined, color: Color(0xFFB0B0B0)),
                          SizedBox(width: 12),
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text('资源站',
                                  style: TextStyle(
                                      color: Color(0xFF8A8A8A), fontSize: 12)),
                              Text(_sourceName,
                                  style: TextStyle(
                                      color: Colors.white,
                                      fontWeight: FontWeight.w600)),
                            ],
                          ),
                        ]),
                      ),
                      const SizedBox(height: 24),
                      if (_seasons.length > 1) ...[
                        _sectionTitle('季数'),
                        const SizedBox(height: 10),
                        _seasonSwitch(),
                        const SizedBox(height: 24),
                      ],
                      _sectionTitle(
                        '剧集',
                        trailing: _episodes == null || episodes.isEmpty
                            ? Text(
                                _episodes == null ? '加载中' : '',
                                style:
                                    const TextStyle(color: Color(0xFFB0B0B0)),
                              )
                            : TextButton(
                                style: TextButton.styleFrom(
                                    foregroundColor: _accent,
                                    padding: EdgeInsets.zero),
                                onPressed: () => _openAllEpisodes(episodes),
                                child: Text('${episodes.length} 集  查看全部'),
                              ),
                      ),
                      const SizedBox(height: 12),
                    ],
                  ),
                ),
                if (_episodes == null)
                  const Padding(
                    padding: EdgeInsets.all(24),
                    child: Center(child: CircularProgressIndicator()),
                  )
                else if (episodes.isEmpty)
                  const Padding(
                    padding: EdgeInsets.all(24),
                    child: Center(child: Text('暂无可播放的剧集')),
                  )
                else ...[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                    child: Text(
                      watchedAt >= 0
                          ? '已看到第 ${episodes[watchedAt].index} 集，共 ${episodes.length} 集'
                          : '还没有看过本季，共 ${episodes.length} 集',
                      style: const TextStyle(color: _accent, fontSize: 13),
                    ),
                  ),
                  SizedBox(
                    height: 110,
                    child: ListView.separated(
                      controller: _episodeStrip,
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      itemCount: episodes.length,
                      separatorBuilder: (_, __) => const SizedBox(width: 12),
                      itemBuilder: (_, index) => _EpisodeCard(
                        label: _episodeLabel(episodes[index]),
                        cover: video.cover,
                        width: 150,
                        onTap: _resolving ? null : () => _play(episodes[index]),
                      ),
                    ),
                  ),
                ],
              ],
            ),
    );
  }
}

/// One episode tile: cover with the 第 N 集 badge, like the other detail pages.
class _EpisodeCard extends StatelessWidget {
  const _EpisodeCard({
    required this.label,
    required this.cover,
    required this.onTap,
    this.width,
  });

  final String label;
  final String cover;
  final VoidCallback? onTap;
  final double? width;

  @override
  Widget build(BuildContext context) {
    final tile = InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: Stack(
        fit: StackFit.expand,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: MediaImage(url: cover),
          ),
          Positioned(
            left: 8,
            bottom: 8,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: Colors.black54,
                borderRadius: BorderRadius.circular(4),
              ),
              child: Text(label,
                  style: const TextStyle(color: Colors.white, fontSize: 12)),
            ),
          ),
        ],
      ),
    );
    return SizedBox(
      width: width,
      child: AspectRatio(aspectRatio: 16 / 10, child: tile),
    );
  }
}

/// 查看全部：单独页面展示全部集数，点击直接播放。
class _AllEpisodesScreen extends StatelessWidget {
  const _AllEpisodesScreen({
    required this.title,
    required this.cover,
    required this.episodes,
    required this.labelOf,
    required this.onPlay,
  });

  final String title;
  final String cover;
  final List<HuangguoEpisode> episodes;
  final String Function(HuangguoEpisode) labelOf;
  final Future<void> Function(HuangguoEpisode) onPlay;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        title: Text('$title · 全 ${episodes.length} 集',
            maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
      body: GridView.builder(
        padding: const EdgeInsets.all(16),
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 3,
          mainAxisSpacing: 12,
          crossAxisSpacing: 12,
          childAspectRatio: 16 / 10,
        ),
        itemCount: episodes.length,
        itemBuilder: (_, index) => _EpisodeCard(
          label: labelOf(episodes[index]),
          cover: cover,
          onTap: () => onPlay(episodes[index]),
        ),
      ),
    );
  }
}
