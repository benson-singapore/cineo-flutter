import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';

import '../../core/models/media.dart';
import '../../core/models/source_search_progress.dart';
import '../../core/platform/picture_in_picture.dart';
import '../../core/theme/cineo_theme.dart';
import '../../shared/widgets/media_image.dart';
import '../settings/m3u8_filter_settings.dart';
import 'playback_speed_store.dart';
import 'player_speed.dart';

export 'player_speed.dart';

// Start loading the next episode once this much of the current one is left.
const Duration _prefetchLead = Duration(seconds: 90);

const int _maxPlaybackInitializationAttempts = 3;
const Duration _playbackRetryDelay = Duration(milliseconds: 500);
const Duration _playbackInitializationTimeout = Duration(seconds: 12);
const Duration _controlsHideDelay = Duration(seconds: 3);

/// Formats the elapsed or total playback duration for the player controls.
String formatPlaybackDuration(Duration duration) {
  final totalSeconds = duration.inSeconds.clamp(0, 359999);
  final hours = totalSeconds ~/ 3600;
  final minutes = (totalSeconds % 3600) ~/ 60;
  final seconds = totalSeconds % 60;
  if (hours > 0) {
    return '$hours:${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
  }
  return '$minutes:${seconds.toString().padLeft(2, '0')}';
}

/// Applies a relative seek while keeping the target inside the video range.
Duration seekPositionBy({
  required Duration position,
  required Duration offset,
  required Duration duration,
}) {
  final target = position + offset;
  if (target < Duration.zero) return Duration.zero;
  if (duration > Duration.zero && target > duration) return duration;
  return target;
}

String episodeDisplayLabel(PlaybackOption option) {
  // A season tag such as "第二季" stays in front, so episodes of different
  // seasons of one series can be told apart in the history.
  final seasoned =
      RegExp(r'^(第\S+季)\s*第\s*(\d+)\s*集').firstMatch(option.label.trim());
  if (seasoned != null) {
    return '${seasoned.group(1)} 第${int.parse(seasoned.group(2)!)}集';
  }
  final match = RegExp(r'第\s*(\d+)\s*集').firstMatch(option.label);
  final episodeNumber = int.tryParse(match?.group(1) ?? '');
  if (episodeNumber != null) return '第$episodeNumber集';

  final label = option.label.trim();
  return label.isEmpty ? '未命名剧集' : label;
}

int playbackEpisodeIndex(List<PlaybackOption> episodes, String optionId) {
  final index = episodes.indexWhere((episode) => episode.id == optionId);
  return index < 0 ? 0 : index;
}

/// Source episode numbers preserve gaps in the original MacCMS playlist.
/// Return null when the source or line cannot be identified unambiguously.
int? sourceEpisodeNumber(MediaItem media, PlaybackOption option) {
  final source = media.sourceId;
  final remote = media.remoteId;
  if (source == null ||
      source.isEmpty ||
      remote == null ||
      remote.isEmpty ||
      option.sourceId != source ||
      option.quality.trim().isEmpty) return null;
  final prefix = '$source:$remote:';
  final groups = <String>{};
  int? result;
  var matches = 0;
  for (final candidate
      in media.playbackOptions.where((o) => o.quality == option.quality)) {
    if (candidate.sourceId != source || !candidate.id.startsWith(prefix)) {
      return null;
    }
    final parts = RegExp(r'^(\d+):(\d+)$')
        .firstMatch(candidate.id.substring(prefix.length));
    if (parts == null) return null;
    groups.add(parts.group(1)!);
    if (candidate.id == option.id) {
      matches++;
      final index = int.tryParse(parts.group(2)!);
      if (index == null) return null;
      result = index + 1;
    }
  }
  return groups.length == 1 && matches == 1 ? result : null;
}

String playbackUrlForOption(
  PlaybackOption option,
  M3u8FilterConfig? filterConfig,
) {
  final isM3u8 = option.isHls || option.url.toLowerCase().contains('.m3u8');
  if (!isM3u8 || filterConfig == null) return option.url;
  return buildM3u8FilterUrl(filterConfig.template, option.url);
}

List<String> playbackUrlCandidatesForOption(
  PlaybackOption option,
  M3u8FilterConfig? filterConfig,
) {
  final filteredUrl = playbackUrlForOption(option, filterConfig);
  if (filteredUrl == option.url) return <String>[option.url];
  return <String>[filteredUrl, option.url];
}

/// Returns the local file candidate when it points at a usable regular file.
///
/// The callback is intentionally kept outside the player and returns a path
/// rather than a [File], so callers can resolve completed download tasks
/// without coupling the player to the download service.
Future<File?> localPlaybackFileForOption(
  PlaybackOption option,
  Future<String?> Function(PlaybackOption option)? localSourceForOption,
) async {
  if (localSourceForOption == null) return null;
  final path = (await localSourceForOption(option))?.trim();
  if (path == null || path.isEmpty) return null;
  final file = File(path);
  return await file.exists() ? file : null;
}

/// Resolves a completed local source that can be either a file path or a
/// loopback HTTP HLS URL.
Future<String?> localPlaybackSourceForOption(
  PlaybackOption option,
  Future<String?> Function(PlaybackOption option)? localSourceForOption,
) async {
  if (localSourceForOption == null) return null;
  final source = (await localSourceForOption(option))?.trim();
  if (source == null || source.isEmpty) return null;
  final uri = Uri.tryParse(source);
  if (uri != null && (uri.scheme == 'http' || uri.scheme == 'https')) {
    return source;
  }
  final file = File(source);
  return await file.exists() ? file.path : null;
}

VideoFormat? playbackFormatHintForOption(PlaybackOption option) {
  final isM3u8 = option.isHls || option.url.toLowerCase().contains('.m3u8');
  return isM3u8 ? VideoFormat.hls : null;
}

enum _PlayerOrientation { portrait, landscape }

/// What the player shows for the resolution of one episode.
class PlaybackQualityOptions {
  const PlaybackQualityOptions({
    required this.names,
    required this.active,
    required this.choice,
  });

  /// Resolution names, highest first.
  final List<String> names;

  /// The resolution this episode plays.
  final String? active;

  /// The viewer's pick for the series, or null.
  final String? choice;
}

/// Lets the player list and switch the resolution. The caller stores the pick per series;
/// the resolver reads it when an episode is loaded.
class PlaybackQualityControl {
  const PlaybackQualityControl({required this.load, required this.choose});

  final Future<PlaybackQualityOptions> Function(PlaybackOption option) load;

  /// Stores the pick for the series; null clears it.
  final void Function(String? name) choose;
}

/// One season listed by the episode panel's season picker.
class PlayerSeason {
  const PlayerSeason({
    required this.id,
    required this.label,
    this.upcoming = false,
  });

  final String id;
  final String label;
  final bool upcoming;
}

/// What the player needs to play one season. These travel together so that
/// each season's progress is saved and resumed under its own media.
class PlayerSeasonContent {
  const PlayerSeasonContent({
    required this.media,
    required this.resolveOption,
    required this.episodeNumberFor,
    required this.initialPositions,
    this.qualityControl,
  });

  final MediaItem media;
  final Future<PlaybackOption> Function(PlaybackOption option) resolveOption;
  final int? Function(PlaybackOption option) episodeNumberFor;
  final Map<String, Duration> initialPositions;
  final PlaybackQualityControl? qualityControl;
}

/// Season switching for the episode panel, supplied by sources that have it.
class PlayerSeasons {
  const PlayerSeasons({
    required this.currentId,
    required this.currentLabel,
    required this.list,
    required this.load,
    this.onPlayed,
  });

  /// Called when playback moves to another season.
  final ValueChanged<String>? onPlayed;

  /// The season of [PlayerScreen.media].
  final String currentId;

  /// Name of the current season; null when there is nothing to switch to.
  final Future<String?> currentLabel;
  final Future<List<PlayerSeason>> Function() list;
  final Future<PlayerSeasonContent> Function(String seasonId) load;
}

/// An episode resolved and initialized ahead of time, waiting for the current one to end.
class _PrefetchedEpisode {
  const _PrefetchedEpisode({required this.option, required this.controller});

  final PlaybackOption option;
  final VideoPlayerController controller;
}

class PlayerScreen extends StatefulWidget {
  const PlayerScreen({
    super.key,
    required this.media,
    required this.option,
    required this.initialPosition,
    required this.onProgressChanged,
    this.onProgressFlush,
    this.m3u8FilterSettings,
    this.episodeId,
    this.episodes = const <PlaybackOption>[],
    this.resolveOption,
    this.episodeNumberFor,
    this.initialPositions = const <String, Duration>{},
    this.initialPositionForEpisode,
    this.onPictureInPicture,
    this.onAppPictureInPictureChanged,
    this.pictureInPictureAvailable = false,
    this.onSearchOtherSources,
    this.onSearchOtherSourcesProgressively,
    this.onLoadAlternative,
    this.localSourceForOption,
    this.onLocalPlaybackError,
    this.localOnly = false,
    this.qualityControl,
    this.seasons,
  });

  final MediaItem media;
  final PlaybackOption option;
  final Duration initialPosition;
  final Future<void> Function(MediaItem media, WatchProgress progress)
      onProgressChanged;
  final Future<void> Function(MediaItem media, WatchProgress progress)?
      onProgressFlush;
  final M3u8FilterSettings? m3u8FilterSettings;
  final String? episodeId;

  /// Options from the currently selected playback line, in episode order.
  /// The old single-option call remains valid when this is omitted.
  final List<PlaybackOption> episodes;

  /// Called before an episode is loaded, to fetch a fresh address for it
  /// (used by sources whose play addresses expire).
  final Future<PlaybackOption> Function(PlaybackOption option)? resolveOption;

  /// Episode number for sources whose option ids do not encode it.
  final int? Function(PlaybackOption option)? episodeNumberFor;

  /// Progress keyed by PlaybackOption.id, supplied by the caller when it has
  /// already loaded local watch history.
  final Map<String, Duration> initialPositions;

  /// Optional lazy lookup for callers that do not want to build a map.
  final Duration Function(String episodeId)? initialPositionForEpisode;

  /// Platform-specific PiP is injected by the caller. video_player itself does
  /// not expose a portable Flutter PiP API.
  final Future<bool> Function(PictureInPictureRequest request)?
      onPictureInPicture;
  final ValueChanged<bool>? onAppPictureInPictureChanged;
  final bool pictureInPictureAvailable;
  final Future<List<MediaItem>> Function(MediaItem media)? onSearchOtherSources;
  final Stream<SourceSearchProgress> Function(MediaItem media)?
      onSearchOtherSourcesProgressively;
  final Future<MediaItem?> Function(MediaItem media)? onLoadAlternative;

  /// Resolves a completed local download to its final media file path.
  ///
  /// A null/empty/nonexistent path is treated as a cache miss. The player
  /// never deletes a path returned by this callback.
  final Future<String?> Function(PlaybackOption option)? localSourceForOption;

  /// Receives local-cache playback failures. Errors are advisory and must not
  /// remove the completed cache file.
  final void Function(PlaybackOption option, String path, Object error)?
      onLocalPlaybackError;

  /// When true, the player must use the resolved local source and never try a
  /// remote playback URL. This is used by the cache manager's play action.
  final bool localOnly;

  /// Optional resolution picker, for sources that offer several renditions per episode.
  final PlaybackQualityControl? qualityControl;

  /// Lets the episode panel browse and play other seasons.
  final PlayerSeasons? seasons;

  @override
  State<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends State<PlayerScreen>
    with WidgetsBindingObserver {
  static const _pictureInPicture = PictureInPictureService();
  final _speedStore = PlaybackSpeedStore();

  VideoPlayerController? _controller;
  PlaybackOption? _activeOption;
  late MediaItem _media = widget.media;
  late String? _seasonId = widget.seasons?.currentId;
  String? _seasonLabel;
  // Set once playback has moved to another season.
  PlayerSeasonContent? _seasonContent;
  Timer? _saveTimer;
  Timer? _controlsHideTimer;
  String? _error;
  // Where playback should resume when the user retries a failed rendition.
  Duration? _errorPosition;
  bool _controlsVisible = true;
  double _playbackSpeed = 1;
  // The next episode, already resolved and initialized while this one plays.
  _PrefetchedEpisode? _prefetched;
  // Id of the episode whose prefetch was last attempted, so a failure is not retried every tick.
  String? _prefetchTriedFor;
  bool _advancingToNext = false;
  List<String> _qualityNames = const [];
  String? _activeQualityName;
  String? _qualityChoice;
  bool? _lastIsPlaying;
  int _loadGeneration = 0;
  _PlayerOrientation _orientation = _PlayerOrientation.portrait;
  double _brightness = 1.0;
  double _volume = 1.0;
  bool _searchingOtherSources = false;
  bool _isInPictureInPicture = false;
  bool _pictureInPictureRequestInFlight = false;
  bool _isInAppPictureInPicture = false;
  OverlayEntry? _appPictureInPictureOverlay;
  bool _appPictureInPictureControlsVisible = true;
  double _appPictureInPictureScale = 1;
  Offset? _appPictureInPictureOffset;
  Offset? _appPictureInPictureStartOffset;
  Offset? _appPictureInPictureStartFocalPoint;
  double _appPictureInPictureStartScale = 1;
  bool _isClosing = false;
  Offset? _gestureIndicatorPosition;
  String? _gestureIndicatorType; // 'brightness', 'volume', or null
  bool _autoRotateEnabled = true;

  List<PlaybackOption> get _episodes {
    final activeQuality = _activeOption?.quality ?? widget.option.quality;
    final options = _media.playbackOptions
        .where((option) => option.quality == activeQuality)
        .toList(growable: false);
    final resolved = options.isEmpty
        ? <PlaybackOption>[..._media.playbackOptions]
        : <PlaybackOption>[...options];
    if (resolved.isEmpty) resolved.add(widget.option);
    final seen = <String>{};
    return resolved
        .where((option) => seen.add(option.id))
        .toList(growable: false);
  }

  int get _currentEpisodeIndex => playbackEpisodeIndex(
        _episodes,
        _activeOption?.id ?? widget.option.id,
      );

  VideoPlayerController? get _initializedController {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return null;
    return controller;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_pictureInPicture.setEventHandlers(
      onAction: _handlePictureInPictureAction,
      onAutoEnter: _handleAutomaticPictureInPictureRequest,
      onModeChanged: _handlePictureInPictureModeChanged,
    ));
    _setupAutoRotate();
    widget.seasons?.currentLabel.then((label) {
      if (mounted && _seasonContent == null) {
        setState(() => _seasonLabel = label);
      }
    });
    unawaited(_startInitialLoad());
  }

  /// Reads the saved speed first, so the first episode already plays at it.
  Future<void> _startInitialLoad() async {
    try {
      _playbackSpeed = await _speedStore.load();
    } catch (_) {
      // Unreadable preferences keep the 1x default.
    }
    if (!mounted) return;
    await _loadOption(widget.option, initial: true);
  }

  void _setupAutoRotate() {
    // Enable auto-rotation and listen to device orientation changes
    unawaited(SystemChrome.setPreferredOrientations(
      const <DeviceOrientation>[
        DeviceOrientation.portraitUp,
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ],
    ));

    // Schedule first orientation check
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _checkOrientationChange();
    });
  }

  void _checkOrientationChange() {
    if (!mounted || !_autoRotateEnabled) return;

    final currentOrientation = MediaQuery.of(context).orientation;
    final isCurrentlyLandscape = _orientation == _PlayerOrientation.landscape;
    final shouldBeLandscape = currentOrientation == Orientation.landscape;

    if (isCurrentlyLandscape != shouldBeLandscape) {
      setState(() {
        _orientation = shouldBeLandscape
            ? _PlayerOrientation.landscape
            : _PlayerOrientation.portrait;
      });
    }

    // Schedule next check
    Future.delayed(const Duration(milliseconds: 500), _checkOrientationChange);
  }

  // Both follow the season being played, so a resolution pick stays with it.
  Future<PlaybackOption> Function(PlaybackOption)? get _resolver =>
      _seasonContent?.resolveOption ?? widget.resolveOption;

  PlaybackQualityControl? get _qualityControl => _seasonContent == null
      ? widget.qualityControl
      : _seasonContent!.qualityControl;

  Duration _positionFor(PlaybackOption option, {required bool initial}) {
    final season = _seasonContent;
    if (season != null) {
      return season.initialPositions[option.id] ?? Duration.zero;
    }

    final mapped = widget.initialPositions[option.id];
    if (mapped != null) return mapped;

    final callbackPosition = widget.initialPositionForEpisode?.call(option.id);
    if (callbackPosition != null) return callbackPosition;

    if (initial &&
        (widget.episodeId == null || widget.episodeId == option.id)) {
      return widget.initialPosition;
    }
    return Duration.zero;
  }

  /// Returns false only when playback could not start; a load that was replaced
  /// by a newer one counts as not failed.
  Future<bool> _loadOption(
    PlaybackOption option, {
    bool initial = false,
    bool savePrevious = true,
    Duration? positionOverride,
  }) async {
    final generation = ++_loadGeneration;
    // A prefetch was resolved for the previous choice (episode or clarity), so it is stale now.
    _discardPrefetched();
    final previousController = _controller;
    if (previousController != null) {
      if (savePrevious) await _save();
      _controller = null;
      previousController.removeListener(_onControllerChanged);
      await previousController.dispose();
    }
    if (!mounted || generation != _loadGeneration) return true;

    final playbackUrls = playbackUrlCandidatesForOption(
      option,
      widget.m3u8FilterSettings?.activeConfig,
    );
    assert(() {
      debugPrint('[Cineo][Player] load urls=$playbackUrls');
      return true;
    }());
    _activeOption = option;
    unawaited(_refreshQualityNames(option));
    _lastIsPlaying = null;
    _error = null;

    final localSource = await _resolveLocalPlaybackSource(option, generation);
    if (localSource != null) {
      assert(() {
        debugPrint('[Cineo][Player] local_source_selected source=$localSource');
        return true;
      }());
      final localUri = Uri.tryParse(localSource);
      final loadedLocally = localUri != null &&
              (localUri.scheme == 'http' || localUri.scheme == 'https')
          ? await _initializeLocalNetworkController(
              option,
              localUri,
              initial: initial,
              generation: generation,
            )
          : await _initializeLocalController(
              option,
              File(localSource),
              initial: initial,
              generation: generation,
            );
      if (loadedLocally) return true;
      if (widget.localOnly) {
        if (mounted && generation == _loadGeneration) {
          setState(() => _error = '本地缓存无法播放');
        }
        return false;
      }
    } else {
      assert(() {
        debugPrint(widget.localOnly
            ? '[Cineo][Player] local_source_miss; local-only playback stopped'
            : '[Cineo][Player] local_source_miss; using remote candidates');
        return true;
      }());
      if (widget.localOnly) {
        if (mounted && generation == _loadGeneration) {
          setState(() => _error = '本地缓存不存在');
        }
        return false;
      }
    }

    for (var urlIndex = 0; urlIndex < playbackUrls.length; urlIndex++) {
      final playbackUrl = playbackUrls[urlIndex];
      final attempts = urlIndex == 0 && playbackUrls.length > 1
          ? _maxPlaybackInitializationAttempts
          : 1;

      for (var attempt = 1; attempt <= attempts; attempt++) {
        if (!mounted || generation != _loadGeneration) return true;

        final controller = _networkControllerFor(playbackUrl, option);
        _controller = controller;
        if (mounted) setState(() {});
        controller.addListener(_onControllerChanged);

        try {
          await controller.initialize().timeout(_playbackInitializationTimeout);
          if (!mounted || generation != _loadGeneration) {
            controller.removeListener(_onControllerChanged);
            await controller.dispose();
            return true;
          }

          await _finishControllerInitialization(
            controller,
            option,
            initial: initial,
            positionOverride: positionOverride,
          );
          return true;
        } catch (error) {
          controller.removeListener(_onControllerChanged);
          if (identical(_controller, controller)) _controller = null;
          await controller.dispose();

          assert(() {
            debugPrint(
              '[Cineo][Player] initialize_failed urlIndex=${urlIndex + 1}/'
              '${playbackUrls.length} attempt=$attempt/$attempts error=$error',
            );
            return true;
          }());

          if (!mounted || generation != _loadGeneration) return true;
          if (attempt < attempts) {
            await Future<void>.delayed(_playbackRetryDelay);
          }
        }
      }

      if (urlIndex < playbackUrls.length - 1) {
        assert(() {
          debugPrint(
            '[Cineo][Player] fallback_to_original_url '
            'after_filtered_url_failed',
          );
          return true;
        }());
      }
    }

    if (mounted && generation == _loadGeneration) {
      setState(() => _error = '此播放地址暂时无法播放');
    }
    return false;
  }

  Future<String?> _resolveLocalPlaybackSource(
    PlaybackOption option,
    int generation,
  ) async {
    try {
      final source = await localPlaybackSourceForOption(
        option,
        widget.localSourceForOption,
      );
      if (!mounted || generation != _loadGeneration) return null;
      return source;
    } catch (error) {
      assert(() {
        debugPrint('[Cineo][Player] local_source_lookup_failed error=$error');
        return true;
      }());
      return null;
    }
  }

  VideoPlayerController _networkControllerFor(
    String playbackUrl,
    PlaybackOption option,
  ) {
    return VideoPlayerController.networkUrl(
      Uri.parse(playbackUrl),
      formatHint: playbackFormatHintForOption(option),
      videoPlayerOptions: VideoPlayerOptions(
        allowBackgroundPlayback: true,
      ),
    );
  }

  Future<bool> _initializeLocalController(
    PlaybackOption option,
    File file, {
    required bool initial,
    required int generation,
    Duration? positionOverride,
  }) async {
    final controller = VideoPlayerController.file(
      file,
      videoPlayerOptions: VideoPlayerOptions(
        allowBackgroundPlayback: true,
      ),
    );
    _controller = controller;
    if (mounted) setState(() {});
    controller.addListener(_onControllerChanged);

    try {
      await controller.initialize().timeout(_playbackInitializationTimeout);
      if (!mounted || generation != _loadGeneration) {
        controller.removeListener(_onControllerChanged);
        await controller.dispose();
        return false;
      }
      await _finishControllerInitialization(
        controller,
        option,
        initial: initial,
        positionOverride: positionOverride,
      );
      return true;
    } catch (error) {
      controller.removeListener(_onControllerChanged);
      if (identical(_controller, controller)) _controller = null;
      await controller.dispose();
      try {
        widget.onLocalPlaybackError?.call(option, file.path, error);
      } catch (_) {
        // An observer must not prevent remote playback fallback.
      }
      assert(() {
        debugPrint(
          '[Cineo][Player] local_initialize_failed path=${file.path} '
          'error=$error',
        );
        return true;
      }());
      if (mounted && generation == _loadGeneration) setState(() {});
      return false;
    }
  }

  Future<bool> _initializeLocalNetworkController(
    PlaybackOption option,
    Uri uri, {
    required bool initial,
    required int generation,
    Duration? positionOverride,
  }) async {
    final controller = VideoPlayerController.networkUrl(
      uri,
      formatHint: VideoFormat.hls,
      videoPlayerOptions: VideoPlayerOptions(
        allowBackgroundPlayback: true,
      ),
    );
    _controller = controller;
    if (mounted) setState(() {});
    controller.addListener(_onControllerChanged);

    try {
      await controller.initialize().timeout(_playbackInitializationTimeout);
      if (!mounted || generation != _loadGeneration) {
        controller.removeListener(_onControllerChanged);
        await controller.dispose();
        return false;
      }
      await _finishControllerInitialization(
        controller,
        option,
        initial: initial,
        positionOverride: positionOverride,
      );
      return true;
    } catch (error) {
      controller.removeListener(_onControllerChanged);
      if (identical(_controller, controller)) _controller = null;
      await controller.dispose();
      assert(() {
        debugPrint(
          '[Cineo][Player] local_hls_initialize_failed url=$uri '
          'error=$error; falling back to remote',
        );
        return true;
      }());
      if (mounted && generation == _loadGeneration) setState(() {});
      return false;
    }
  }

  Future<void> _finishControllerInitialization(
    VideoPlayerController controller,
    PlaybackOption option, {
    required bool initial,
    Duration? positionOverride,
  }) async {
    // Resource switching must preserve the live position even when the new
    // source uses a different PlaybackOption.id and the queued history write
    // has not completed yet.
    final requestedPosition =
        positionOverride ?? _positionFor(option, initial: initial);
    if (requestedPosition > Duration.zero) {
      final maxPosition = controller.value.duration;
      await controller.seekTo(
        requestedPosition > maxPosition ? maxPosition : requestedPosition,
      );
    }
    await controller.setPlaybackSpeed(_playbackSpeed);
    await controller.play();
    _saveTimer ??= Timer.periodic(const Duration(seconds: 5), (_) {
      unawaited(_save());
    });
    _scheduleControlsHide();
    _updatePictureInPictureControls();
    if (mounted) setState(() {});
  }

  void _onControllerChanged() {
    if (!mounted) return;
    final value = _controller?.value;
    if (value != null && value.isInitialized) {
      _maybePrefetchNext(value);
      if (value.isCompleted) unawaited(_playNextAfterEnd());
    }
    final isPlaying = _controller?.value.isPlaying;
    if (_lastIsPlaying != isPlaying) {
      _lastIsPlaying = isPlaying;
      if (isPlaying == true) {
        _scheduleControlsHide();
      } else {
        _showControls();
      }
      _updatePictureInPictureControls();
    }
    // The listener also fires as the position advances, so rebuild the time
    // labels together with the progress indicator.
    setState(() {});
    _appPictureInPictureOverlay?.markNeedsBuild();
  }

  /// The episode after the one playing, in the same season and clarity; null at the end.
  PlaybackOption? get _nextEpisode {
    final episodes = _episodes;
    final index = _currentEpisodeIndex + 1;
    return index < episodes.length ? episodes[index] : null;
  }

  void _maybePrefetchNext(VideoPlayerValue value) {
    if (value.duration <= Duration.zero) return;
    if (value.duration - value.position > _prefetchLead) return;
    final next = _nextEpisode;
    if (next == null || _prefetched?.option.id == next.id) return;
    if (_prefetchTriedFor == next.id) return;
    unawaited(_prefetchEpisode(next));
  }

  /// Resolves the address of [next] and initializes its player, keeping it ready
  /// for [_playNextAfterEnd]. Any failure leaves the normal load path to handle it.
  Future<void> _prefetchEpisode(PlaybackOption next) async {
    _prefetchTriedFor = next.id;
    // Local downloads already load fast from disk; only remote episodes are prefetched.
    if (widget.localOnly) return;
    final generation = _loadGeneration;
    VideoPlayerController? controller;
    try {
      final localSource = await localPlaybackSourceForOption(
        next,
        widget.localSourceForOption,
      );
      if (localSource != null) return;
      if (!mounted || generation != _loadGeneration) return;

      final resolver = _resolver;
      final target = resolver == null ? next : await resolver(next);
      if (!mounted || generation != _loadGeneration) return;

      final urls = playbackUrlCandidatesForOption(
        target,
        widget.m3u8FilterSettings?.activeConfig,
      );
      if (urls.isEmpty) return;
      controller = _networkControllerFor(urls.first, target);
      await controller.initialize().timeout(_playbackInitializationTimeout);
      if (!mounted || generation != _loadGeneration) return;

      _prefetched = _PrefetchedEpisode(option: target, controller: controller);
      controller = null;
    } catch (error) {
      assert(() {
        debugPrint('[Cineo][Player] prefetch_failed error=$error');
        return true;
      }());
    } finally {
      await controller?.dispose();
    }
  }

  Future<bool> _hasLocalSource(PlaybackOption option) async {
    try {
      final source = await localPlaybackSourceForOption(
        option,
        widget.localSourceForOption,
      );
      return source != null;
    } catch (_) {
      return false;
    }
  }

  void _discardPrefetched() {
    final prefetched = _prefetched;
    _prefetched = null;
    _prefetchTriedFor = null;
    if (prefetched != null) unawaited(prefetched.controller.dispose());
  }

  /// Moves to the next episode when this one ends, using the prefetched player when ready.
  Future<void> _playNextAfterEnd() async {
    if (_advancingToNext) return;
    final next = _nextEpisode;
    if (next == null) return;
    _advancingToNext = true;
    try {
      if (widget.localOnly && !await _hasLocalSource(next)) {
        // Offline playback stops at the end of the downloaded episodes.
        return;
      }
      final prefetched = _prefetched;
      if (prefetched != null && prefetched.option.id == next.id) {
        await _adoptPrefetched(prefetched);
      } else {
        await _selectEpisode(next);
      }
    } finally {
      _advancingToNext = false;
    }
  }

  /// Swaps in the prefetched player without the loading screen; the old one is disposed after the swap.
  Future<void> _adoptPrefetched(_PrefetchedEpisode prefetched) async {
    _prefetched = null;
    final generation = ++_loadGeneration;
    await _save();
    if (!mounted || generation != _loadGeneration) {
      unawaited(prefetched.controller.dispose());
      return;
    }
    final previous = _controller;
    previous?.removeListener(_onControllerChanged);
    _controller = prefetched.controller;
    _activeOption = prefetched.option;
    _lastIsPlaying = null;
    _error = null;
    _errorPosition = null;
    prefetched.controller.addListener(_onControllerChanged);
    unawaited(_refreshQualityNames(prefetched.option));
    setState(() {});
    await previous?.dispose();
    await _finishControllerInitialization(
      prefetched.controller,
      prefetched.option,
      initial: false,
    );
    _updatePictureInPictureControls();
  }

  PictureInPictureRequest? _pictureInPictureRequest() {
    final controller = _initializedController;
    final option = _activeOption;
    if (controller == null || option == null) return null;
    final aspectRatio = controller.value.aspectRatio;
    return PictureInPictureRequest(
      url: playbackUrlForOption(
        option,
        widget.m3u8FilterSettings?.activeConfig,
      ),
      title: _media.title,
      position: controller.value.position,
      aspectRatio: aspectRatio > 0 ? aspectRatio : 16 / 9,
      isPlaying: controller.value.isPlaying,
    );
  }

  void _updatePictureInPictureControls() {
    final request = _pictureInPictureRequest();
    if (request != null) unawaited(_pictureInPicture.update(request));
  }

  Future<void> _handlePictureInPictureAction(String action) async {
    switch (action) {
      case 'toggle':
        await _togglePlayPause();
    }
  }

  Future<void> _handleAutomaticPictureInPictureRequest() async {
    await _enterAutomaticPictureInPicture();
  }

  Future<void> _enterAutomaticPictureInPicture() async {
    final controller = _initializedController;
    if (controller?.value.isPlaying != true ||
        !mounted ||
        _isInPictureInPicture ||
        _pictureInPictureRequestInFlight) {
      return;
    }

    if (_isInAppPictureInPicture) {
      setState(() {
        _isInAppPictureInPicture = false;
        _appPictureInPictureControlsVisible = true;
      });
    }
    await _openPictureInPicture();
  }

  Future<void> _handlePictureInPictureModeChanged(
    bool isInPictureInPicture,
    Duration? position,
  ) async {
    if (!mounted) return;
    final wasInPictureInPicture = _isInPictureInPicture;
    setState(() {
      _isInPictureInPicture = isInPictureInPicture;
      if (isInPictureInPicture) _isInAppPictureInPicture = false;
    });
    if (!isInPictureInPicture && wasInPictureInPicture) {
      final controller = _initializedController;
      if (controller == null) return;
      if (position != null && position > Duration.zero) {
        await controller.seekTo(position);
      }
      if (mounted) {
        await controller.play();
        _showControls();
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (defaultTargetPlatform != TargetPlatform.iOS) return;
    if (state == AppLifecycleState.resumed) {
      if (_isInPictureInPicture) {
        unawaited(_pictureInPicture.stop());
      }
    } else if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      unawaited(_enterAutomaticPictureInPicture());
    }
  }

  Future<void> _save({bool flush = false}) async {
    final controller = _controller;
    final option = _activeOption;
    if (controller == null ||
        option == null ||
        !controller.value.isInitialized) {
      return;
    }
    final media = _media;
    final episodeNumberFor =
        _seasonContent?.episodeNumberFor ?? widget.episodeNumberFor;
    final progress = WatchProgress(
      mediaId: media.id,
      episodeId: option.id,
      episodeLabel: episodeDisplayLabel(option),
      lineName: option.quality.trim().isEmpty ? null : option.quality,
      episodeNumber: episodeNumberFor?.call(option) ??
          (media.kind == MediaKind.series
              ? sourceEpisodeNumber(media, option)
              : _currentEpisodeIndex + 1),
      episodeCount: _episodes.length,
      position: controller.value.position,
      duration: controller.value.duration,
      updatedAt: DateTime.now(),
    );
    await widget.onProgressChanged(media, progress);
    if (flush) await widget.onProgressFlush?.call(media, progress);
  }

  void _toggleControls() {
    if (_controlsVisible) {
      _hideControls();
    } else {
      _showControls();
    }
  }

  void _showControls() {
    _controlsHideTimer?.cancel();
    if (!_controlsVisible && mounted) {
      setState(() => _controlsVisible = true);
    }
    if (_controller?.value.isPlaying == true) _scheduleControlsHide();
  }

  void _hideControls() {
    _controlsHideTimer?.cancel();
    if (_controlsVisible && mounted) {
      setState(() => _controlsVisible = false);
    }
  }

  void _scheduleControlsHide() {
    _controlsHideTimer?.cancel();
    if (!_controlsVisible || _controller?.value.isPlaying != true) return;
    _controlsHideTimer = Timer(_controlsHideDelay, _hideControls);
  }

  void _handleVerticalDrag(DragUpdateDetails details) {
    final screenSize = MediaQuery.sizeOf(context);
    final dragDistance = details.delta.dy;

    // Right side: adjust volume
    if (details.globalPosition.dx > screenSize.width / 2) {
      _adjustVolume(-dragDistance / 100, details.globalPosition);
    } else {
      // Left side: adjust brightness
      _adjustBrightness(-dragDistance / 100, details.globalPosition);
    }
  }

  void _handleHorizontalDrag(DragUpdateDetails details) {
    final dragDistance = details.delta.dx;
    // Right swipe: forward, Left swipe: rewind
    final seekOffset = Duration(seconds: (dragDistance / 10).round());
    unawaited(_seekBy(seekOffset));
  }

  Future<void> _adjustBrightness(double delta, Offset position) async {
    final newBrightness = (_brightness + delta).clamp(0.1, 1.0);
    if (mounted) {
      setState(() {
        _brightness = newBrightness;
        _gestureIndicatorPosition = position;
        _gestureIndicatorType = 'brightness';
      });
    }
    _scheduleClearGestureIndicator();
  }

  Future<void> _adjustVolume(double delta, Offset position) async {
    final newVolume = (_volume + delta).clamp(0.0, 1.0);
    if (mounted) {
      setState(() {
        _volume = newVolume;
        _gestureIndicatorPosition = position;
        _gestureIndicatorType = 'volume';
      });
    }

    final controller = _initializedController;
    if (controller != null) {
      await controller.setVolume(newVolume);
    }
    _scheduleClearGestureIndicator();
  }

  void _scheduleClearGestureIndicator() {
    Future.delayed(const Duration(milliseconds: 500), () {
      if (mounted) {
        setState(() {
          _gestureIndicatorType = null;
          _gestureIndicatorPosition = null;
        });
      }
    });
  }

  Future<void> _togglePlayPause() async {
    final controller = _initializedController;
    if (controller == null) return;
    if (controller.value.isPlaying) {
      await controller.pause();
      await _save(flush: true);
      _showControls();
    } else {
      await controller.play();
      _showControls();
    }
  }

  Future<void> _seekBy(Duration offset) async {
    final controller = _initializedController;
    if (controller == null) return;
    final value = controller.value;
    await controller.seekTo(
      seekPositionBy(
        position: value.position,
        offset: offset,
        duration: value.duration,
      ),
    );
    _showControls();
  }

  Future<void> _setPlaybackSpeed(double speed) async {
    _playbackSpeed = speed;
    // Saved so the next episode and later plays keep this speed.
    unawaited(_speedStore.save(speed).catchError((Object _) {}));
    final controller = _initializedController;
    if (controller != null) await controller.setPlaybackSpeed(speed);
    if (mounted) setState(() {});
  }

  /// Loads the rendition list and the one in use for [option]; the list is shown only for this episode.
  Future<void> _refreshQualityNames(PlaybackOption option) async {
    final control = _qualityControl;
    if (control == null) return;
    PlaybackQualityOptions? loaded;
    try {
      loaded = await control.load(option);
    } catch (_) {
      loaded = null;
    }
    if (mounted && _activeOption?.id == option.id) {
      setState(() {
        _qualityNames = loaded?.names ?? const [];
        _activeQualityName = loaded?.active;
        _qualityChoice = loaded?.choice;
      });
    }
  }

  /// Switches the resolution for the series from the current episode on, keeping the playback position.
  Future<void> _selectQuality(String name) async {
    final control = _qualityControl;
    final option = _activeOption;
    final resolver = _resolver;
    if (control == null || option == null || resolver == null) return;
    // The choice shown in the menu, not the rendition that last failed, decides a no-op.
    if (name == (_qualityChoice ?? _activeQualityName)) return;
    _showControls();
    final previous = _qualityChoice;
    final position = _initializedController?.value.position ??
        _errorPosition ??
        Duration.zero;
    control.choose(name);
    setState(() => _qualityChoice = name);
    var started = false;
    try {
      final target = await resolver(option);
      if (!mounted) return;
      started = await _loadOption(
        target,
        savePrevious: true,
        positionOverride: position,
      );
    } catch (_) {
      started = false;
    }
    if (started) _errorPosition = null;
    if (!mounted || started) return;
    // Put back the previous rendition for this series and keep playing it.
    control.choose(previous);
    setState(() => _qualityChoice = previous);
    _showMessage('这个清晰度暂时无法播放');
    _errorPosition = position;
    try {
      final restored = await resolver(option);
      if (!mounted) return;
      final replayed = await _loadOption(
        restored,
        savePrevious: false,
        positionOverride: position,
      );
      if (replayed) {
        _errorPosition = null;
      } else if (mounted) {
        setState(() => _error = kRestoreFailedMessage);
      }
    } catch (_) {
      if (mounted) setState(() => _error = kRestoreFailedMessage);
    }
  }

  /// Reloads the episode with the clarity currently chosen, at the same position.
  /// The address is fetched again, since 红果 addresses expire.
  Future<void> _retryCurrent() async {
    final option = _activeOption;
    if (option == null) return;
    final position = _errorPosition ?? Duration.zero;
    var target = option;
    final resolver = _resolver;
    if (resolver != null) {
      try {
        target = await resolver(option);
      } catch (_) {
        if (mounted) setState(() => _error = kRetryResolveFailedMessage);
        return;
      }
    }
    if (!mounted) return;
    final started = await _loadOption(
      target,
      savePrevious: false,
      positionOverride: position,
    );
    if (started) _errorPosition = null;
  }

  Future<void> _selectRelativeEpisode(int offset) async {
    final index = _currentEpisodeIndex + offset;
    if (index < 0 || index >= _episodes.length) return;
    await _selectEpisode(_episodes[index]);
  }

  /// [season] and [content] are passed when the episode is in another season.
  Future<void> _selectEpisode(
    PlaybackOption option, {
    PlayerSeason? season,
    PlayerSeasonContent? content,
  }) async {
    if (content == null && option.id == _activeOption?.id) return;
    _showControls();
    var target = option;
    final resolver = content?.resolveOption ?? _resolver;
    if (resolver != null) {
      try {
        target = await resolver(option);
      } catch (_) {
        if (mounted) setState(() => _error = '这一集暂时无法播放');
        return;
      }
    }
    if (!mounted) return;
    if (season != null && content != null) {
      // Save under the old season before anything switches to the new one.
      await _save();
      if (!mounted) return;
      setState(() {
        _media = content.media;
        _seasonContent = content;
        _seasonId = season.id;
        _seasonLabel = season.label;
        _qualityNames = const [];
        _activeQualityName = null;
        _qualityChoice = null;
      });
      widget.seasons?.onPlayed?.call(season.id);
      await _loadOption(target, savePrevious: false);
    } else {
      await _loadOption(target);
    }
    _updatePictureInPictureControls();
  }

  Future<void> _openEpisodePanel() async {
    final activeOptionId = _activeOption?.id ?? widget.option.id;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (sheetContext) => _EpisodeBottomSheet(
        episodes: _episodes,
        activeOptionId: activeOptionId,
        seasons: widget.seasons,
        seasonId: _seasonId,
        seasonLabel: _seasonLabel,
        onSelected: (option, season, content) {
          Navigator.of(sheetContext).pop();
          unawaited(
            _selectEpisode(option, season: season, content: content),
          );
        },
      ),
    );
  }

  Future<void> _openSourcePanel() async {
    final finder = widget.onSearchOtherSources;
    final progressiveFinder = widget.onSearchOtherSourcesProgressively;
    final loader = widget.onLoadAlternative;
    if ((finder == null && progressiveFinder == null) ||
        loader == null ||
        _searchingOtherSources) return;
    setState(() => _searchingOtherSources = true);
    try {
      final selected = await showModalBottomSheet<MediaItem>(
        context: context,
        showDragHandle: true,
        isScrollControlled: true,
        backgroundColor: CineoColors.surface,
        builder: (context) => _PlayerSourceSheet(
          currentMedia: _media,
          onSearch: finder,
          onSearchProgressively: progressiveFinder,
          activeSourceId: _media.sourceId,
        ),
      );
      if (selected == null ||
          selected.sourceId == _media.sourceId ||
          !mounted) {
        return;
      }
      await _switchSource(selected, loader);
    } catch (_) {
      _showMessage('其他站点暂时无法完成搜索');
    } finally {
      if (mounted) setState(() => _searchingOtherSources = false);
    }
  }

  Future<void> _switchSource(
    MediaItem alternative,
    Future<MediaItem?> Function(MediaItem media) loader,
  ) async {
    final currentPosition =
        _initializedController?.value.position ?? Duration.zero;
    await _save();
    final loaded = await loader(alternative);
    if (!mounted || loaded == null) {
      _showMessage('切换资源站失败，请稍后重试');
      return;
    }
    final option = _matchingOption(loaded, _activeOption) ??
        loaded.playbackOptions.firstOrNull;
    if (option == null) {
      _showMessage('该资源站暂无可播放剧集');
      return;
    }
    setState(() => _media = loaded);
    await _loadOption(
      option,
      savePrevious: false,
      positionOverride: currentPosition,
    );
    if (mounted) _showMessage('已切换到${loaded.sourceName ?? '其他资源站'}');
  }

  PlaybackOption? _matchingOption(
    MediaItem media,
    PlaybackOption? current,
  ) {
    if (current == null) return null;
    final currentNumber = _episodeNumber(current);
    if (currentNumber == null) return null;
    for (final option in media.playbackOptions) {
      if (_episodeNumber(option) == currentNumber) return option;
    }
    return null;
  }

  int? _episodeNumber(PlaybackOption option) {
    final match = RegExp(r'第\s*0*(\d+)\s*集').firstMatch(option.label);
    return int.tryParse(match?.group(1) ?? '');
  }

  Future<void> _openSystemPlayer() async {
    final request = _pictureInPictureRequest();
    if (request == null) return;

    await _pauseForExternalPlayback();
    final opened = await _pictureInPicture.openSystemPlayer(request);
    if (!opened && mounted) _showMessage('无法打开系统播放器');
  }

  Future<void> _pauseForExternalPlayback() async {
    final controller = _initializedController;
    if (controller?.value.isPlaying == true) {
      await controller!.pause();
    }
  }

  Future<void> _openPictureInPicture() async {
    if (_pictureInPictureRequestInFlight || _isInPictureInPicture) return;
    final option = _activeOption;
    final enter = widget.onPictureInPicture;
    final controller = _initializedController;
    if (option == null || enter == null || controller == null) return;

    _pictureInPictureRequestInFlight = true;
    _showControls();
    final request = _pictureInPictureRequest();
    if (request == null) {
      _pictureInPictureRequestInFlight = false;
      return;
    }

    final isAndroid = defaultTargetPlatform == TargetPlatform.android;
    if (!isAndroid) await _pauseForExternalPlayback();
    if (isAndroid && mounted) {
      // Render the PiP-safe surface before Android shrinks the activity. Some
      // devices apply PiP before their mode-change callback reaches Flutter.
      setState(() => _isInPictureInPicture = true);
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
    }

    try {
      final opened = await enter(request);
      if (!opened) {
        if (isAndroid && mounted) {
          setState(() => _isInPictureInPicture = false);
        }
        // iOS pauses the Flutter player before handing playback to AVPlayer.
        // Resume it when the native handoff is rejected or times out.
        if (!isAndroid && mounted) {
          await controller.play();
        }
        if (mounted) _showMessage('无法打开画中画');
      }
    } finally {
      _pictureInPictureRequestInFlight = false;
    }
  }

  Future<void> _openAppPictureInPicture() async {
    final controller = _initializedController;
    if (controller == null) return;
    // The player route stays alive while the compact window exposes the page
    // beneath it. Restore portrait before showing that page so it is not left
    // with the full-player landscape constraints.
    _autoRotateEnabled = false;
    await SystemChrome.setPreferredOrientations(
      const <DeviceOrientation>[DeviceOrientation.portraitUp],
    );
    if (!mounted) return;
    final size = MediaQuery.sizeOf(context);
    final windowSize = _appPictureInPictureSize(size, controller.value);
    final padding = MediaQuery.paddingOf(context);
    _appPictureInPictureScale = 1;
    _appPictureInPictureOffset = Offset(
      math.max(12, size.width - windowSize.width - 16),
      math.max(
        padding.top + 12,
        size.height - padding.bottom - windowSize.height - 104,
      ),
    );
    _appPictureInPictureControlsVisible = true;
    setState(() {
      _orientation = _PlayerOrientation.portrait;
      _isInAppPictureInPicture = true;
    });
    widget.onAppPictureInPictureChanged?.call(true);
    _showAppPictureInPictureOverlay();
    _showControls();
  }

  void _showAppPictureInPictureOverlay() {
    _removeAppPictureInPictureOverlay();
    final overlay = Navigator.of(context, rootNavigator: true).overlay;
    if (overlay == null) return;
    _appPictureInPictureOverlay = OverlayEntry(
      builder: (_) => _AppPictureInPictureSurface(
        controller: _controller!,
        title: _media.title,
        speed: _playbackSpeed,
        controlsVisible: _appPictureInPictureControlsVisible,
        scale: _appPictureInPictureScale,
        offset: _appPictureInPictureOffset,
        onScaleStart: _onAppPictureInPictureScaleStart,
        onScaleUpdate: _onAppPictureInPictureScaleUpdate,
        onDoubleTap: _onAppPictureInPictureDoubleTap,
        onToggleControls: _toggleAppPictureInPictureControls,
        onClose: _closeAppPictureInPicture,
        onReturnToPlayer: _returnToPlayerFromAppPictureInPicture,
        onPlayPause: _togglePlayPause,
        onSpeedChanged: _setPlaybackSpeed,
        onRewind: () => unawaited(_seekBy(const Duration(seconds: -10))),
        onForward: () => unawaited(_seekBy(const Duration(seconds: 10))),
      ),
    );
    overlay.insert(_appPictureInPictureOverlay!);
  }

  void _removeAppPictureInPictureOverlay() {
    _appPictureInPictureOverlay?.remove();
    _appPictureInPictureOverlay = null;
  }

  Future<void> _closePlayer() async {
    if (_isClosing) return;
    _isClosing = true;
    widget.onAppPictureInPictureChanged?.call(false);
    _saveTimer?.cancel();
    try {
      await _save(flush: true);
    } finally {
      if (mounted) Navigator.of(context).pop();
    }
  }

  Future<void> _closeAppPictureInPicture() async {
    _removeAppPictureInPictureOverlay();
    await _closePlayer();
  }

  void _returnToPlayerFromAppPictureInPicture() {
    _removeAppPictureInPictureOverlay();
    widget.onAppPictureInPictureChanged?.call(false);
    setState(() {
      _isInAppPictureInPicture = false;
      _appPictureInPictureControlsVisible = true;
    });
    _autoRotateEnabled = true;
    unawaited(SystemChrome.setPreferredOrientations(
      const <DeviceOrientation>[
        DeviceOrientation.portraitUp,
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ],
    ));
    _showControls();
  }

  Size _appPictureInPictureSize(Size screenSize, VideoPlayerValue value) {
    final availableWidth = math.max(1.0, screenSize.width - 24);
    final width = math.min(340.0, math.max(1.0, availableWidth));
    final aspectRatio = value.aspectRatio > 0 ? value.aspectRatio : 16 / 9;
    return Size(width, width / aspectRatio);
  }

  void _onAppPictureInPictureDoubleTap() {
    final controller = _initializedController;
    if (controller == null || !mounted) return;

    final screenSize = MediaQuery.sizeOf(context);
    final baseSize = _appPictureInPictureSize(screenSize, controller.value);
    final maxWidth = math.max(1.0, screenSize.width - 24);
    final maxScale = maxWidth / baseSize.width;
    final nextSize = Size(
      baseSize.width * maxScale,
      baseSize.height * maxScale,
    );
    final padding = MediaQuery.paddingOf(context);
    final minTop = padding.top + 12;
    final maxTop = math.max(
      minTop,
      screenSize.height - padding.bottom - nextSize.height - 12,
    );

    setState(() {
      _appPictureInPictureScale = maxScale;
      _appPictureInPictureOffset = Offset(
        (screenSize.width - nextSize.width) / 2,
        (_appPictureInPictureOffset?.dy ?? minTop).clamp(minTop, maxTop),
      );
    });
  }

  void _onAppPictureInPictureScaleStart(ScaleStartDetails details) {
    _appPictureInPictureStartOffset = _appPictureInPictureOffset;
    _appPictureInPictureStartFocalPoint = details.focalPoint;
    _appPictureInPictureStartScale = _appPictureInPictureScale;
  }

  void _onAppPictureInPictureScaleUpdate(ScaleUpdateDetails details) {
    final startOffset = _appPictureInPictureStartOffset;
    final startFocalPoint = _appPictureInPictureStartFocalPoint;
    if (startOffset == null || startFocalPoint == null || !mounted) return;
    final controller = _initializedController;
    if (controller == null) return;
    final screenSize = MediaQuery.sizeOf(context);
    final baseSize = _appPictureInPictureSize(screenSize, controller.value);
    final maxWidth = math.max(1.0, screenSize.width - 24);
    final maxScale = maxWidth / baseSize.width;
    final nextScale = (_appPictureInPictureStartScale * details.scale)
        .clamp(.65, maxScale)
        .toDouble();
    final nextSize = Size(
      baseSize.width * nextScale,
      baseSize.height * nextScale,
    );
    final padding = MediaQuery.paddingOf(context);
    final maxLeft = math.max(12.0, screenSize.width - nextSize.width - 12);
    final maxTop = math.max(
      padding.top + 12,
      screenSize.height - padding.bottom - nextSize.height - 12,
    );
    setState(() {
      _appPictureInPictureScale = nextScale;
      _appPictureInPictureOffset = Offset(
        (startOffset.dx + details.focalPoint.dx - startFocalPoint.dx)
            .clamp(12.0, maxLeft),
        (startOffset.dy + details.focalPoint.dy - startFocalPoint.dy)
            .clamp(padding.top + 12, maxTop),
      );
    });
  }

  void _toggleAppPictureInPictureControls() {
    setState(() {
      _appPictureInPictureControlsVisible =
          !_appPictureInPictureControlsVisible;
    });
  }

  Future<void> _toggleOrientation() async {
    final landscape = _orientation == _PlayerOrientation.landscape;
    _autoRotateEnabled = false;
    await SystemChrome.setPreferredOrientations(
      landscape
          ? const <DeviceOrientation>[DeviceOrientation.portraitUp]
          : const <DeviceOrientation>[
              DeviceOrientation.landscapeLeft,
              DeviceOrientation.landscapeRight,
            ],
    );
    if (mounted) {
      setState(() {
        _orientation = landscape
            ? _PlayerOrientation.portrait
            : _PlayerOrientation.landscape;
      });
    }
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _loadGeneration++;
    _discardPrefetched();
    _saveTimer?.cancel();
    _controlsHideTimer?.cancel();
    _autoRotateEnabled = false;
    _removeAppPictureInPictureOverlay();
    widget.onAppPictureInPictureChanged?.call(false);
    unawaited(_pictureInPicture.setEventHandlers());
    if (_isInPictureInPicture) {
      unawaited(_pictureInPicture.stop());
    }
    if (!_isClosing) unawaited(_save(flush: true));
    unawaited(SystemChrome.setPreferredOrientations(DeviceOrientation.values));
    final controller = _controller;
    if (controller != null) {
      controller.removeListener(_onControllerChanged);
      unawaited(controller.dispose());
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    final value = controller?.value;
    final isReady = value?.isInitialized == true;

    if (_isInAppPictureInPicture && controller != null) {
      // The transparent player route is above the detail page while the
      // window is in the root overlay. On iOS, an edge-swipe would otherwise
      // pop this route instead of the visible detail page and dispose PiP.
      return WillPopScope(
        onWillPop: () async => false,
        child: const IgnorePointer(child: SizedBox.expand()),
      );
    }

    if (_isInPictureInPicture && isReady && controller != null) {
      if (defaultTargetPlatform == TargetPlatform.iOS) {
        return const ColoredBox(
          color: Colors.black,
          child: Center(
            child: Icon(
              Icons.picture_in_picture_alt_rounded,
              color: Colors.white54,
              size: 56,
            ),
          ),
        );
      }
      return ColoredBox(
        color: Colors.black,
        child: Center(
          child: AspectRatio(
            aspectRatio: value!.aspectRatio > 0 ? value.aspectRatio : 16 / 9,
            child: VideoPlayer(controller),
          ),
        ),
      );
    }

    return WillPopScope(
      onWillPop: () async {
        await _closePlayer();
        return false;
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: SafeArea(
          child: Stack(
            fit: StackFit.expand,
            children: [
              if (_error != null)
                PlayerFailureView(
                  error: _error!,
                  onClose: () => Navigator.pop(context),
                  onRetry: _activeOption == null ? null : _retryCurrent,
                  qualityNames: _qualityNames,
                  activeQuality: _qualityChoice ?? _activeQualityName,
                  onQualityChanged: (name) => unawaited(_selectQuality(name)),
                )
              else if (!isReady || controller == null)
                const Center(
                  child: CircularProgressIndicator(color: CineoColors.primary),
                )
              else
                Center(
                  child: AspectRatio(
                    aspectRatio:
                        value!.aspectRatio > 0 ? value.aspectRatio : 16 / 9,
                    child: VideoPlayer(controller),
                  ),
                ),
              if (_error == null && isReady && controller != null)
                Positioned.fill(
                  child: GestureDetector(
                    behavior: HitTestBehavior.translucent,
                    onTap: _toggleControls,
                    onVerticalDragUpdate: _handleVerticalDrag,
                    onHorizontalDragUpdate: _handleHorizontalDrag,
                  ),
                ),
              if (_gestureIndicatorType != null &&
                  _gestureIndicatorPosition != null)
                Positioned(
                  left: _gestureIndicatorPosition!.dx - 40,
                  top: _gestureIndicatorPosition!.dy - 40,
                  child: _GestureIndicator(
                    type: _gestureIndicatorType!,
                    value: _gestureIndicatorType == 'brightness'
                        ? _brightness
                        : _volume,
                  ),
                ),
              if (_error == null)
                IgnorePointer(
                  ignoring: !_controlsVisible,
                  child: AnimatedOpacity(
                    duration: const Duration(milliseconds: 180),
                    opacity: _controlsVisible ? 1 : 0,
                    child: _PlayerControls(
                      controller: controller,
                      isLoading: !isReady || controller == null,
                      title: _media.title,
                      isPlaying: value?.isPlaying ?? false,
                      speed: _playbackSpeed,
                      canGoPrevious: isReady && _currentEpisodeIndex > 0,
                      canGoNext: isReady &&
                          _currentEpisodeIndex < _episodes.length - 1,
                      hasEpisodes: isReady &&
                          (_episodes.length > 1 || _seasonLabel != null),
                      pictureInPictureAvailable: isReady,
                      onClose: _closePlayer,
                      onPlayPause: _togglePlayPause,
                      onRewind: () => unawaited(
                        _seekBy(const Duration(seconds: -10)),
                      ),
                      onForward: () => unawaited(
                        _seekBy(const Duration(seconds: 10)),
                      ),
                      onPrevious: () => _selectRelativeEpisode(-1),
                      onNext: () => _selectRelativeEpisode(1),
                      onSpeedChanged: _setPlaybackSpeed,
                      onOpenEpisodes: _openEpisodePanel,
                      qualityNames: _qualityNames,
                      activeQuality: _activeQualityName,
                      onQualityChanged: (name) =>
                          unawaited(_selectQuality(name)),
                      canSwitchSource: (widget.onSearchOtherSources != null ||
                              widget.onSearchOtherSourcesProgressively !=
                                  null) &&
                          widget.onLoadAlternative != null,
                      isSwitchingSource: _searchingOtherSources,
                      onOpenSource: _openSourcePanel,
                      isLandscape: _orientation == _PlayerOrientation.landscape,
                      onOpenSystemPlayer: _openSystemPlayer,
                      onToggleOrientation: _toggleOrientation,
                      onPictureInPicture: isReady
                          ? () => unawaited(_openAppPictureInPicture())
                          : null,
                      onControlsInteraction: _showControls,
                      onToggleControls: _toggleControls,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _AppPictureInPictureSurface extends StatelessWidget {
  const _AppPictureInPictureSurface({
    required this.controller,
    required this.title,
    required this.speed,
    required this.controlsVisible,
    required this.scale,
    required this.offset,
    required this.onScaleStart,
    required this.onScaleUpdate,
    required this.onDoubleTap,
    required this.onToggleControls,
    required this.onClose,
    required this.onReturnToPlayer,
    required this.onPlayPause,
    required this.onSpeedChanged,
    required this.onRewind,
    required this.onForward,
  });

  final VideoPlayerController controller;
  final String title;
  final double speed;
  final bool controlsVisible;
  final double scale;
  final Offset? offset;
  final GestureScaleStartCallback onScaleStart;
  final GestureScaleUpdateCallback onScaleUpdate;
  final VoidCallback onDoubleTap;
  final VoidCallback onToggleControls;
  final VoidCallback onClose;
  final VoidCallback onReturnToPlayer;
  final VoidCallback onPlayPause;
  final ValueChanged<double> onSpeedChanged;
  final VoidCallback onRewind;
  final VoidCallback onForward;

  @override
  Widget build(BuildContext context) {
    final value = controller.value;
    final screenSize = MediaQuery.sizeOf(context);
    final availableWidth = math.max(1.0, screenSize.width - 24);
    final baseWidth = math.min(340.0, math.max(1.0, availableWidth));
    final aspectRatio = value.aspectRatio > 0 ? value.aspectRatio : 16 / 9;
    final baseSize = Size(baseWidth, baseWidth / aspectRatio);
    final windowSize = Size(
      baseSize.width * scale,
      baseSize.height * scale,
    );
    final windowOffset = offset ??
        Offset(
          screenSize.width - windowSize.width - 16,
          MediaQuery.paddingOf(context).top + 12,
        );

    // Keep the route's transparent area out of hit testing so taps can reach
    // the page underneath the in-app picture-in-picture window.
    return Stack(
      fit: StackFit.expand,
      children: [
        Positioned(
          left: windowOffset.dx,
          top: windowOffset.dy,
          width: windowSize.width,
          height: windowSize.height,
          child: Material(
            color: Colors.black,
            elevation: 14,
            borderRadius: BorderRadius.circular(12),
            clipBehavior: Clip.antiAlias,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onToggleControls,
              onDoubleTap: onDoubleTap,
              onScaleStart: onScaleStart,
              onScaleUpdate: onScaleUpdate,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Center(
                    child: AspectRatio(
                      aspectRatio: aspectRatio,
                      child: VideoPlayer(controller),
                    ),
                  ),
                  AnimatedOpacity(
                    duration: const Duration(milliseconds: 160),
                    opacity: controlsVisible ? 1 : 0,
                    child: IgnorePointer(
                      ignoring: !controlsVisible,
                      child: DecoratedBox(
                        decoration: const BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [
                              Colors.black87,
                              Colors.transparent,
                              Colors.black87,
                            ],
                            stops: [0, .45, 1],
                          ),
                        ),
                        child: Column(
                          children: [
                            Padding(
                              padding: const EdgeInsets.fromLTRB(4, 2, 2, 0),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 12,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  ),
                                  PopupMenuButton<double>(
                                    tooltip: '播放速度',
                                    initialValue: speed,
                                    onSelected: onSpeedChanged,
                                    itemBuilder: (context) =>
                                        supportedPlaybackSpeeds
                                            .map((value) =>
                                                CheckedPopupMenuItem<double>(
                                                  value: value,
                                                  checked: value == speed,
                                                  child: Text('${value}x'),
                                                ))
                                            .toList(),
                                    child: SizedBox(
                                      width: 44,
                                      height: 40,
                                      child: Center(
                                        child: Text(
                                          '${speed}x',
                                          style: const TextStyle(
                                            color: Colors.white,
                                            fontSize: 12,
                                            fontWeight: FontWeight.w700,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                  IconButton(
                                    tooltip: '回到播放页面',
                                    visualDensity: VisualDensity.compact,
                                    color: Colors.white,
                                    onPressed: onReturnToPlayer,
                                    icon: const Icon(
                                      Icons.open_in_full_rounded,
                                      size: 18,
                                    ),
                                  ),
                                  IconButton(
                                    tooltip: '关闭悬浮播放',
                                    visualDensity: VisualDensity.compact,
                                    color: Colors.white,
                                    onPressed: onClose,
                                    icon: const Icon(
                                      Icons.close_rounded,
                                      size: 19,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const Spacer(),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                IconButton(
                                  tooltip: '快退 10 秒',
                                  color: Colors.white,
                                  onPressed: onRewind,
                                  icon: const Icon(Icons.replay_10_rounded),
                                ),
                                IconButton(
                                  tooltip: value.isPlaying ? '暂停' : '播放',
                                  color: CineoColors.primary,
                                  iconSize: 34,
                                  onPressed: onPlayPause,
                                  icon: Icon(
                                    value.isPlaying
                                        ? Icons.pause_circle_filled_rounded
                                        : Icons.play_circle_fill_rounded,
                                  ),
                                ),
                                IconButton(
                                  tooltip: '快进 10 秒',
                                  color: Colors.white,
                                  onPressed: onForward,
                                  icon: const Icon(Icons.forward_10_rounded),
                                ),
                              ],
                            ),
                            const SizedBox(height: 4),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _EpisodeBottomSheet extends StatefulWidget {
  const _EpisodeBottomSheet({
    required this.episodes,
    required this.activeOptionId,
    required this.onSelected,
    this.seasons,
    this.seasonId,
    this.seasonLabel,
  });

  /// Episodes of the season that is playing.
  final List<PlaybackOption> episodes;
  final String activeOptionId;
  final PlayerSeasons? seasons;
  final String? seasonId;
  final String? seasonLabel;
  final void Function(
    PlaybackOption option,
    PlayerSeason? season,
    PlayerSeasonContent? content,
  ) onSelected;

  @override
  State<_EpisodeBottomSheet> createState() => _EpisodeBottomSheetState();
}

class _PlayerSourceSheet extends StatefulWidget {
  const _PlayerSourceSheet({
    required this.currentMedia,
    this.onSearch,
    this.onSearchProgressively,
    required this.activeSourceId,
  });

  final MediaItem currentMedia;
  final Future<List<MediaItem>> Function(MediaItem media)? onSearch;
  final Stream<SourceSearchProgress> Function(MediaItem media)?
      onSearchProgressively;
  final String? activeSourceId;

  @override
  State<_PlayerSourceSheet> createState() => _PlayerSourceSheetState();
}

class _PlayerSourceSheetState extends State<_PlayerSourceSheet> {
  late final List<MediaItem> _matches = <MediaItem>[widget.currentMedia];
  StreamSubscription<SourceSearchProgress>? _subscription;
  int _searched = 0;
  int _total = 0;
  bool _loading = true;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    final progressiveFinder = widget.onSearchProgressively;
    if (progressiveFinder != null) {
      _subscription = progressiveFinder(widget.currentMedia).listen(
        _applyProgress,
        onError: (_) => _finish(failed: true),
        onDone: _finish,
      );
    } else {
      _loadLegacyResults();
    }
  }

  Future<void> _loadLegacyResults() async {
    try {
      final matches = await widget.onSearch!(widget.currentMedia);
      if (!mounted) return;
      setState(() {
        _matches.addAll(matches);
        _loading = false;
      });
    } catch (_) {
      _finish(failed: true);
    }
  }

  void _applyProgress(SourceSearchProgress progress) {
    if (!mounted) return;
    setState(() {
      _searched = progress.searched;
      _total = progress.total;
      _matches.addAll(progress.matches);
      _loading = !progress.isComplete;
    });
  }

  void _finish({bool failed = false}) {
    if (!mounted) return;
    setState(() {
      _loading = false;
      _failed = failed;
    });
  }

  @override
  void dispose() {
    _subscription?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final sites = <String, MediaItem>{};
    for (final media in _matches) {
      final sourceId = media.sourceId?.trim() ?? '';
      if (sourceId.isNotEmpty) sites.putIfAbsent(sourceId, () => media);
    }
    final ordered = sites.values.toList()
      ..sort((left, right) {
        if (left.sourceId == widget.activeSourceId) return -1;
        if (right.sourceId == widget.activeSourceId) return 1;
        return 0;
      });
    return SizedBox(
      height: MediaQuery.sizeOf(context).height * .76,
      child: SafeArea(
        top: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
              child: Text(
                '选择资源站',
                style: Theme.of(context).textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.w800,
                    ),
              ),
            ),
            const Padding(
              padding: EdgeInsets.fromLTRB(20, 0, 20, 14),
              child: Text(
                '切换后会自动定位到相同集数；目标源未提供时播放其第一集。',
                style: TextStyle(color: CineoColors.textSecondary),
              ),
            ),
            if (widget.onSearchProgressively != null)
              Padding(
                key: const ValueKey('player-source-search-progress'),
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Text(
                          '$_searched / $_total',
                          style: const TextStyle(
                            fontWeight: FontWeight.w800,
                            color: CineoColors.textPrimary,
                          ),
                        ),
                        const Spacer(),
                        Text(
                          _loading ? '正在查询普通源' : '查询完成',
                          style: const TextStyle(
                            color: CineoColors.textSecondary,
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    LinearProgressIndicator(
                      value: _total == 0
                          ? (_loading ? null : 1)
                          : _searched / _total,
                      minHeight: 4,
                      color: CineoColors.primary,
                      backgroundColor: CineoColors.surfaceOverlay,
                    ),
                  ],
                ),
              ),
            if (!_loading && ordered.length == 1)
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 14),
                child: Text(
                  _failed ? '部分视频源查询失败，请稍后重试。' : '已查询所有普通视频源，暂未找到其他匹配内容。',
                  style: const TextStyle(color: CineoColors.textSecondary),
                ),
              ),
            Expanded(
              child: ListView.separated(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 28),
                itemCount: ordered.length,
                separatorBuilder: (_, __) => const SizedBox(height: 10),
                itemBuilder: (context, index) {
                  final media = ordered[index];
                  final selected = media.sourceId == widget.activeSourceId;
                  final sourceName = media.sourceName?.trim().isNotEmpty == true
                      ? media.sourceName!.trim()
                      : '资源站';
                  final posterUrl = _posterUrlFor(media);
                  return Material(
                    color: selected
                        ? CineoColors.primaryContainer
                        : CineoColors.surfaceElevated,
                    borderRadius: BorderRadius.circular(10),
                    child: InkWell(
                      key: ValueKey('player-media-site-${media.sourceId}'),
                      borderRadius: BorderRadius.circular(10),
                      onTap: () => Navigator.of(context).pop(media),
                      child: Padding(
                        padding: const EdgeInsets.all(14),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            SizedBox(
                              width: 56,
                              height: 82,
                              child: MediaImage(
                                url: posterUrl,
                                borderRadius: BorderRadius.circular(7),
                                placeholderIcon: selected
                                    ? Icons.check_circle_rounded
                                    : Icons.video_library_outlined,
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    sourceName,
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w800,
                                    ),
                                  ),
                                  const SizedBox(height: 3),
                                  Text(
                                    media.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: CineoColors.textSecondary,
                                      fontSize: 13,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            Icon(
                              selected
                                  ? Icons.check_rounded
                                  : Icons.chevron_right_rounded,
                              color: selected
                                  ? CineoColors.primary
                                  : CineoColors.textSecondary,
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _posterUrlFor(MediaItem media) {
    for (final candidate in <String>[
      widget.currentMedia.posterUrl,
      widget.currentMedia.backdropUrl,
      media.posterUrl,
      media.backdropUrl,
    ]) {
      if (candidate.trim().isNotEmpty) return candidate;
    }
    return '';
  }
}

class _EpisodeBottomSheetState extends State<_EpisodeBottomSheet> {
  static const _itemExtent = 54.0;
  static const _itemSpacing = 8.0;
  late final ScrollController _scrollController;
  bool _showCurrentEpisodeShortcut = false;
  // Another season being browsed; null while showing the one that is playing.
  PlayerSeason? _season;
  PlayerSeasonContent? _content;
  String? _seasonError;
  int _seasonRequest = 0;

  Future<void> _pickSeason() async {
    final seasons = widget.seasons!;
    final picked = await showModalBottomSheet<PlayerSeason>(
      context: context,
      showDragHandle: true,
      backgroundColor: CineoColors.surface,
      builder: (_) => _SeasonSheet(
        load: seasons.list,
        activeId: _season?.id ?? widget.seasonId,
      ),
    );
    if (picked == null || !mounted) return;
    if (picked.id == widget.seasonId) {
      _seasonRequest++;
      setState(() {
        _season = null;
        _content = null;
        _seasonError = null;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToCurrent());
      return;
    }
    if (picked.id == _season?.id && _seasonError == null) return;
    final request = ++_seasonRequest;
    setState(() {
      _season = picked;
      _content = null;
      _seasonError = null;
      _showCurrentEpisodeShortcut = false;
    });
    try {
      final content = await seasons.load(picked.id);
      if (!mounted || request != _seasonRequest) return;
      setState(() => _content = content);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scrollController.hasClients) _scrollController.jumpTo(0);
      });
    } catch (error) {
      if (!mounted || request != _seasonRequest) return;
      setState(() => _seasonError = error.toString());
    }
  }

  int get _currentEpisodeIndex =>
      playbackEpisodeIndex(widget.episodes, widget.activeOptionId);

  @override
  void initState() {
    super.initState();
    _scrollController = ScrollController()..addListener(_onScroll);
    WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToCurrent());
  }

  void _onScroll() {
    final isAwayFromCurrent = _season == null &&
        _scrollController.hasClients &&
        (_scrollController.offset -
                    _currentEpisodeIndex * (_itemExtent + _itemSpacing))
                .abs() >
            180;
    if (isAwayFromCurrent != _showCurrentEpisodeShortcut && mounted) {
      setState(() => _showCurrentEpisodeShortcut = isAwayFromCurrent);
    }
  }

  void _scrollToCurrent() {
    if (!_scrollController.hasClients) return;
    final target = math.min(
      math.max(
        0.0,
        _currentEpisodeIndex * (_itemExtent + _itemSpacing) - _itemExtent,
      ),
      _scrollController.position.maxScrollExtent,
    );
    _scrollController.animateTo(
      target,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOutCubic,
    );
  }

  @override
  void dispose() {
    _scrollController
      ..removeListener(_onScroll)
      ..dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final height = math.min(MediaQuery.sizeOf(context).height * .72, 620.0);
    final playingLabel = [
      if (widget.seasonLabel != null) widget.seasonLabel!,
      episodeDisplayLabel(widget.episodes[_currentEpisodeIndex]),
    ].join(' ');
    final episodes =
        _season == null ? widget.episodes : _content?.media.playbackOptions;
    return SizedBox(
      height: height,
      child: Material(
        color: CineoColors.surface,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
        clipBehavior: Clip.antiAlias,
        child: SafeArea(
          top: false,
          child: Stack(
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Center(
                    child: Container(
                      width: 36,
                      height: 4,
                      margin: const EdgeInsets.only(top: 10, bottom: 8),
                      decoration: BoxDecoration(
                        color: CineoColors.divider,
                        borderRadius: BorderRadius.circular(3),
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 4, 8, 12),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '选集',
                                style: Theme.of(context)
                                    .textTheme
                                    .titleLarge
                                    ?.copyWith(
                                      fontWeight: FontWeight.w800,
                                    ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                [
                                  if (episodes != null) '${episodes.length} 集',
                                  '正在播放 $playingLabel',
                                ].join(' · '),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  color: CineoColors.textSecondary,
                                  fontSize: 13,
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (widget.seasonLabel != null) ...[
                          const SizedBox(width: 8),
                          TextButton(
                            key: const ValueKey('player-season-button'),
                            style: TextButton.styleFrom(
                              backgroundColor: CineoColors.surfaceElevated,
                              foregroundColor: CineoColors.textPrimary,
                              padding: const EdgeInsets.only(
                                left: 12,
                                right: 6,
                              ),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(10),
                              ),
                            ),
                            onPressed: _pickSeason,
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  _season?.label ?? widget.seasonLabel!,
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                const Icon(Icons.arrow_drop_down_rounded),
                              ],
                            ),
                          ),
                        ],
                        IconButton(
                          tooltip: '关闭选集',
                          onPressed: () => Navigator.of(context).pop(),
                          icon: const Icon(Icons.close_rounded),
                        ),
                      ],
                    ),
                  ),
                  const Divider(height: 1, color: CineoColors.divider),
                  Expanded(
                    child: episodes == null || episodes.isEmpty
                        ? Center(
                            child: _seasonError != null
                                ? Padding(
                                    padding: const EdgeInsets.all(24),
                                    child: Text(
                                      _seasonError!,
                                      textAlign: TextAlign.center,
                                      style: const TextStyle(
                                        color: CineoColors.textSecondary,
                                      ),
                                    ),
                                  )
                                : episodes == null
                                    ? const CircularProgressIndicator(
                                        color: CineoColors.primary,
                                      )
                                    : const Text(
                                        '暂无可播放的剧集',
                                        style: TextStyle(
                                          color: CineoColors.textSecondary,
                                        ),
                                      ),
                          )
                        : ListView.separated(
                            controller: _scrollController,
                            padding: const EdgeInsets.fromLTRB(16, 12, 16, 96),
                            itemCount: episodes.length,
                            separatorBuilder: (_, __) =>
                                const SizedBox(height: _itemSpacing),
                            itemBuilder: (context, index) {
                              final episode = episodes[index];
                              final selected = _season == null &&
                                  episode.id == widget.activeOptionId;
                              return SizedBox(
                                height: _itemExtent,
                                child: Material(
                                  color: selected
                                      ? CineoColors.primaryContainer
                                      : CineoColors.surfaceElevated,
                                  borderRadius: BorderRadius.circular(10),
                                  child: InkWell(
                                    borderRadius: BorderRadius.circular(10),
                                    onTap: () => widget.onSelected(
                                      episode,
                                      _season,
                                      _content,
                                    ),
                                    child: Padding(
                                      padding: const EdgeInsets.symmetric(
                                          horizontal: 14),
                                      child: Row(
                                        children: [
                                          Container(
                                            width: 28,
                                            height: 28,
                                            alignment: Alignment.center,
                                            decoration: BoxDecoration(
                                              color: selected
                                                  ? CineoColors.primary
                                                  : CineoColors.surfaceOverlay,
                                              shape: BoxShape.circle,
                                            ),
                                            child: Icon(
                                              selected
                                                  ? Icons.play_arrow_rounded
                                                  : Icons.movie_outlined,
                                              size: 17,
                                              color: selected
                                                  ? const Color(0xff251300)
                                                  : CineoColors.textSecondary,
                                            ),
                                          ),
                                          const SizedBox(width: 12),
                                          Expanded(
                                            child: Text(
                                              episodeDisplayLabel(episode),
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                color: selected
                                                    ? CineoColors.primaryLight
                                                    : CineoColors.textPrimary,
                                                fontWeight: selected
                                                    ? FontWeight.w800
                                                    : FontWeight.w600,
                                              ),
                                            ),
                                          ),
                                          if (selected)
                                            const Text(
                                              '播放中',
                                              style: TextStyle(
                                                color: CineoColors.primaryLight,
                                                fontSize: 12,
                                                fontWeight: FontWeight.w700,
                                              ),
                                            ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),
                  ),
                ],
              ),
              if (_showCurrentEpisodeShortcut)
                Positioned(
                  right: 20,
                  bottom: 20,
                  child: FloatingActionButton.small(
                    heroTag: 'player-current-episode',
                    tooltip: '定位当前集',
                    onPressed: _scrollToCurrent,
                    child: const Icon(Icons.my_location_rounded),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Season picker. The list is loaded each time it opens, so reopening retries.
class _SeasonSheet extends StatefulWidget {
  const _SeasonSheet({required this.load, required this.activeId});

  final Future<List<PlayerSeason>> Function() load;
  final String? activeId;

  @override
  State<_SeasonSheet> createState() => _SeasonSheetState();
}

class _SeasonSheetState extends State<_SeasonSheet> {
  late final Future<List<PlayerSeason>> _seasons = widget.load();

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: FutureBuilder<List<PlayerSeason>>(
        future: _seasons,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const SizedBox(
              height: 160,
              child: Center(
                child: CircularProgressIndicator(color: CineoColors.primary),
              ),
            );
          }
          final seasons = snapshot.data ?? const <PlayerSeason>[];
          if (snapshot.hasError || seasons.isEmpty) {
            return SizedBox(
              height: 160,
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(
                    snapshot.hasError ? '${snapshot.error}' : '没有找到季列表',
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: CineoColors.textSecondary),
                  ),
                ),
              ),
            );
          }
          return ListView.separated(
            shrinkWrap: true,
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
            itemCount: seasons.length,
            separatorBuilder: (_, __) => const SizedBox(height: 8),
            itemBuilder: (context, index) {
              final season = seasons[index];
              final selected = season.id == widget.activeId;
              return Material(
                color: selected
                    ? CineoColors.primaryContainer
                    : CineoColors.surfaceElevated,
                borderRadius: BorderRadius.circular(10),
                child: ListTile(
                  enabled: !season.upcoming,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                  title: Text(
                    season.label,
                    style: TextStyle(
                      color: season.upcoming
                          ? CineoColors.textSecondary.withOpacity(.5)
                          : selected
                              ? CineoColors.primaryLight
                              : CineoColors.textPrimary,
                      fontWeight: selected ? FontWeight.w800 : FontWeight.w600,
                    ),
                  ),
                  trailing: selected
                      ? const Icon(
                          Icons.check_rounded,
                          color: CineoColors.primary,
                        )
                      : null,
                  onTap: () => Navigator.of(context).pop(season),
                ),
              );
            },
          );
        },
      ),
    );
  }
}

class _PlayerControls extends StatelessWidget {
  const _PlayerControls({
    required this.controller,
    required this.isLoading,
    required this.title,
    required this.isPlaying,
    required this.speed,
    required this.canGoPrevious,
    required this.canGoNext,
    required this.hasEpisodes,
    required this.pictureInPictureAvailable,
    required this.onClose,
    required this.onPlayPause,
    required this.onRewind,
    required this.onForward,
    required this.onPrevious,
    required this.onNext,
    required this.onSpeedChanged,
    required this.onOpenEpisodes,
    required this.canSwitchSource,
    required this.isSwitchingSource,
    required this.onOpenSource,
    required this.isLandscape,
    required this.onOpenSystemPlayer,
    required this.onToggleOrientation,
    required this.onPictureInPicture,
    required this.onControlsInteraction,
    required this.onToggleControls,
    this.qualityNames = const [],
    this.activeQuality,
    this.onQualityChanged,
  });

  final VideoPlayerController? controller;
  final bool isLoading;
  final String title;
  final bool isPlaying;
  final double speed;
  final bool canGoPrevious;
  final bool canGoNext;
  final bool hasEpisodes;
  final bool pictureInPictureAvailable;
  final VoidCallback onClose;
  final VoidCallback onPlayPause;
  final VoidCallback onRewind;
  final VoidCallback onForward;
  final VoidCallback onPrevious;
  final VoidCallback onNext;
  final ValueChanged<double> onSpeedChanged;
  final VoidCallback onOpenEpisodes;
  final bool canSwitchSource;
  final bool isSwitchingSource;
  final VoidCallback onOpenSource;
  final bool isLandscape;
  final VoidCallback onOpenSystemPlayer;
  final VoidCallback onToggleOrientation;
  final VoidCallback? onPictureInPicture;
  final VoidCallback onControlsInteraction;
  final VoidCallback onToggleControls;
  final List<String> qualityNames;
  final String? activeQuality;
  final ValueChanged<String>? onQualityChanged;

  @override
  Widget build(BuildContext context) {
    final playbackControlsEnabled = !isLoading && controller != null;
    return Listener(
      onPointerDown: (_) => onControlsInteraction(),
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onTap: isLoading ? null : onToggleControls,
        child: DecoratedBox(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Colors.black54, Colors.transparent, Color(0xCC000000)],
              stops: [0, .32, 1],
            ),
          ),
          child: Stack(
            fit: StackFit.expand,
            children: [
              SafeArea(
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                  child: Column(
                    children: [
                      Row(
                        children: [
                          IconButton(
                            tooltip: '返回',
                            onPressed: onClose,
                            icon: const Icon(Icons.arrow_back_rounded),
                          ),
                          Expanded(
                            child: Text(
                              title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                          if (canSwitchSource)
                            IconButton(
                              tooltip: '搜索其他播放源',
                              onPressed:
                                  isSwitchingSource ? null : onOpenSource,
                              icon: isSwitchingSource
                                  ? const SizedBox(
                                      width: 18,
                                      height: 18,
                                      child: CircularProgressIndicator(
                                          strokeWidth: 2),
                                    )
                                  : const Icon(Icons.travel_explore_rounded),
                            ),
                          IconButton(
                            tooltip: '放大播放',
                            onPressed: playbackControlsEnabled
                                ? onOpenSystemPlayer
                                : null,
                            icon: const Icon(Icons.zoom_out_map_rounded),
                          ),
                          _PictureInPictureButton(
                            available: pictureInPictureAvailable,
                            onPressed: onPictureInPicture,
                          ),
                        ],
                      ),
                      const Spacer(),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 6, vertical: 4),
                        decoration: BoxDecoration(
                          color: Colors.black.withOpacity(.42),
                          borderRadius: BorderRadius.circular(26),
                          border: Border.all(color: Colors.white12),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            _PlayerSeekButton(
                              tooltip: '快退 10 秒',
                              icon: Icons.replay_10_rounded,
                              onPressed:
                                  playbackControlsEnabled ? onRewind : null,
                            ),
                            IconButton(
                              tooltip: '上一集',
                              onPressed:
                                  playbackControlsEnabled && canGoPrevious
                                      ? onPrevious
                                      : null,
                              icon: const Icon(Icons.skip_previous_rounded),
                            ),
                            IconButton(
                              tooltip: isPlaying ? '暂停' : '播放',
                              iconSize: 54,
                              color: CineoColors.primary,
                              onPressed:
                                  playbackControlsEnabled ? onPlayPause : null,
                              icon: Icon(
                                isPlaying
                                    ? Icons.pause_circle_filled_rounded
                                    : Icons.play_circle_fill_rounded,
                              ),
                            ),
                            IconButton(
                              tooltip: '下一集',
                              onPressed: playbackControlsEnabled && canGoNext
                                  ? onNext
                                  : null,
                              icon: const Icon(Icons.skip_next_rounded),
                            ),
                            _PlayerSeekButton(
                              tooltip: '快进 10 秒',
                              icon: Icons.forward_10_rounded,
                              onPressed:
                                  playbackControlsEnabled ? onForward : null,
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 18),
                      if (playbackControlsEnabled)
                        VideoProgressIndicator(
                          controller!,
                          allowScrubbing: true,
                          colors: const VideoProgressColors(
                            playedColor: CineoColors.primary,
                            bufferedColor: Colors.white38,
                            backgroundColor: Colors.white24,
                          ),
                        )
                      else
                        const SizedBox(
                          height: 4,
                          child: LinearProgressIndicator(
                            color: CineoColors.primary,
                            backgroundColor: Colors.white24,
                          ),
                        ),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              playbackControlsEnabled
                                  ? '${formatPlaybackDuration(controller!.value.position)} / '
                                      '${formatPlaybackDuration(controller!.value.duration)}'
                                  : '加载中',
                              style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          if (qualityNames.length > 1 &&
                              onQualityChanged != null)
                            PopupMenuButton<String>(
                              tooltip: '清晰度',
                              initialValue: activeQuality,
                              onSelected: playbackControlsEnabled
                                  ? onQualityChanged
                                  : null,
                              itemBuilder: (context) => [
                                for (final name in qualityNames)
                                  CheckedPopupMenuItem<String>(
                                    value: name,
                                    checked: name == activeQuality,
                                    child: Text(name),
                                  ),
                              ],
                              child: Padding(
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 12),
                                child: Text(
                                  activeQuality ?? '清晰度',
                                  style: const TextStyle(
                                      fontWeight: FontWeight.w700),
                                ),
                              ),
                            ),
                          PopupMenuButton<double>(
                            tooltip: '播放速度',
                            initialValue: speed,
                            onSelected:
                                playbackControlsEnabled ? onSpeedChanged : null,
                            itemBuilder: (context) => supportedPlaybackSpeeds
                                .map(
                                  (value) => PopupMenuItem<double>(
                                    value: value,
                                    child: Text('${value}x'),
                                  ),
                                )
                                .toList(),
                            child: Padding(
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 12),
                              child: Text(
                                '${speed}x',
                                style: const TextStyle(
                                    fontWeight: FontWeight.w700),
                              ),
                            ),
                          ),
                          if (hasEpisodes)
                            IconButton(
                              tooltip: '打开选集',
                              onPressed: playbackControlsEnabled
                                  ? onOpenEpisodes
                                  : null,
                              icon: const Icon(Icons.list_alt_rounded),
                            ),
                          const SizedBox(width: 8),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              Positioned(
                right: 4,
                top: 0,
                bottom: 0,
                child: Center(
                  child: IconButton(
                    tooltip: isLandscape ? '竖屏播放' : '横屏播放',
                    onPressed:
                        playbackControlsEnabled ? onToggleOrientation : null,
                    icon: Icon(
                      isLandscape
                          ? Icons.stay_current_portrait_rounded
                          : Icons.screen_rotation_alt_rounded,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PlayerSeekButton extends StatelessWidget {
  const _PlayerSeekButton({
    required this.tooltip,
    required this.icon,
    required this.onPressed,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.white.withOpacity(.1),
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onPressed,
          child: SizedBox(
            width: 44,
            height: 44,
            child: Icon(icon, size: 24),
          ),
        ),
      ),
    );
  }
}

class _PictureInPictureButton extends StatelessWidget {
  const _PictureInPictureButton({
    required this.available,
    required this.onPressed,
  });

  final bool available;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      tooltip: available ? '应用内画中画' : '画中画不可用',
      onPressed: available ? onPressed : null,
      icon: const Icon(Icons.picture_in_picture_alt),
    );
  }
}

/// Failure text shown when the previous clarity cannot be played or resolved again.
const kRestoreFailedMessage = '这个清晰度和原清晰度都暂时无法播放，可重试或选择其他清晰度';

/// Failure text shown when a retry cannot fetch a fresh playback address.
const kRetryResolveFailedMessage = '暂时无法获取播放地址，请稍后重试';

/// Shown when playback cannot start. Offers retry and, for 红果, the other clarities.
class PlayerFailureView extends StatelessWidget {
  const PlayerFailureView({
    super.key,
    required this.error,
    required this.onClose,
    this.onRetry,
    this.qualityNames = const [],
    this.activeQuality,
    this.onQualityChanged,
  });

  final String error;
  final VoidCallback onClose;
  final VoidCallback? onRetry;
  final List<String> qualityNames;
  final String? activeQuality;
  final ValueChanged<String>? onQualityChanged;

  @override
  Widget build(BuildContext context) => Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.play_disabled_outlined,
                size: 52,
                color: CineoColors.textSecondary,
              ),
              const SizedBox(height: 16),
              Text(error, textAlign: TextAlign.center),
              const SizedBox(height: 16),
              if (onRetry != null)
                FilledButton(onPressed: onRetry, child: const Text('重试')),
              if (onQualityChanged != null && qualityNames.length > 1) ...[
                const SizedBox(height: 16),
                const Text('选择其他清晰度',
                    style: TextStyle(color: CineoColors.textSecondary)),
                const SizedBox(height: 8),
                Wrap(
                  alignment: WrapAlignment.center,
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final name in qualityNames)
                      OutlinedButton(
                        key: ValueKey('failure-quality-$name'),
                        style: name == activeQuality
                            ? OutlinedButton.styleFrom(
                                backgroundColor: CineoColors.primary,
                                foregroundColor: Colors.black,
                              )
                            : null,
                        onPressed: () => onQualityChanged!(name),
                        child: Text(name),
                      ),
                  ],
                ),
              ],
              const SizedBox(height: 16),
              OutlinedButton(onPressed: onClose, child: const Text('返回详情')),
            ],
          ),
        ),
      );
}

class _GestureIndicator extends StatelessWidget {
  const _GestureIndicator({
    required this.type,
    required this.value,
  });

  final String type;
  final double value;

  @override
  Widget build(BuildContext context) {
    final icon = type == 'brightness'
        ? Icons.brightness_6_rounded
        : Icons.volume_up_rounded;

    return Container(
      width: 80,
      height: 80,
      decoration: BoxDecoration(
        color: Colors.black87,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(
            icon,
            color: Colors.white,
            size: 32,
          ),
          const SizedBox(height: 8),
          SizedBox(
            width: 60,
            height: 4,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(2),
              child: LinearProgressIndicator(
                value: value,
                backgroundColor: Colors.white24,
                valueColor: const AlwaysStoppedAnimation<Color>(
                  CineoColors.primary,
                ),
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            '${(value * 100).toStringAsFixed(0)}%',
            style: const TextStyle(
              color: Colors.white,
              fontSize: 10,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}
