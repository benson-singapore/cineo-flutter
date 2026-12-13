import 'package:cineo_flutter/core/models/media.dart';
import 'package:cineo_flutter/core/models/media_source.dart';
import 'package:cineo_flutter/core/models/source_group_config.dart';
import 'package:cineo_flutter/data/remote/media_category_adapter.dart';
import 'package:cineo_flutter/data/repositories/media_repository.dart';
import 'package:cineo_flutter/features/library/library_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeMediaRepository implements MediaRepository {
  _FakeMediaRepository(this._items);

  List<MediaItem> _items;
  MediaItem? removed;
  List<WatchProgress> history = const [];
  final removedEpisodes = <String>[];

  @override
  Future<List<MediaItem>> featured() async => const [];

  @override
  Future<List<MediaItem>> search(String query) async => const [];

  @override
  Future<MediaItem?> getById(String id) async =>
      _items.where((item) => item.id == id).firstOrNull;

  @override
  Future<List<MediaItem>> favorites() async => _items;

  @override
  Future<bool> isFavorite(String mediaId) async => false;

  @override
  Future<void> setFavorite(MediaItem media, bool isFavorite) async {
    if (!isFavorite) {
      removed = media;
      _items = _items.where((item) => item.id != media.id).toList();
    }
  }

  @override
  Future<List<WatchProgress>> watchHistory({bool includeAdult = true}) async =>
      history;

  @override
  Future<void> saveProgress(
    WatchProgress progress, {
    MediaItem? media,
  }) async {}

  @override
  Future<void> mergeMediaHistory(MediaItem current) async {}

  @override
  Future<MediaItem?> loadDetails(MediaItem item) async => item;

  @override
  Future<void> removeHistory(String mediaId) async {}

  @override
  Future<void> removeProgress(String mediaId, String episodeId) async {
    removedEpisodes.add('$mediaId:$episodeId');
  }

  @override
  Future<void> clearHistory() async {}

  @override
  Future<List<String>> searchHistory() async => const [];

  @override
  Future<void> addSearchHistory(String query) async {}

  @override
  Future<List<MediaSource>> sources() async => const [];

  @override
  Future<void> saveSource(MediaSource source) async {}

  @override
  Future<void> deleteSource(String id) async {}

  @override
  Future<bool> testSource(MediaSource source) async => true;

  @override
  Future<MediaSource?> defaultSource() async => null;

  @override
  Future<void> setDefaultSource(String id) async {}

  @override
  Future<List<SourceGroupConfig>> getSourceGroupConfigs(
          String sourceId) async =>
      const [];

  @override
  Future<List<SourceGroupConfig>> syncSourceGroupConfigs(
          String sourceId) async =>
      const [];

  @override
  Future<List<SourceGroupConfig>> refreshSourceGroupConfigs(
          String sourceId) async =>
      const [];

  @override
  Future<MediaCoverMode> getSourceCoverMode(String sourceId) async =>
      MediaCoverMode.portrait;

  @override
  Future<void> setSourceCoverMode(
    String sourceId,
    MediaCoverMode mode,
  ) async {}

  @override
  Future<MediaCoverMode> defaultSourceCoverMode() async =>
      MediaCoverMode.portrait;

  @override
  Future<void> saveSourceGroupConfig(SourceGroupConfig config) async {}

  @override
  Future<List<String>> getEnabledGroupIdsForSource(String sourceId) async =>
      const [];

  @override
  Future<void> initializeSourceGroupConfigs(
    String sourceId,
    List<UnifiedSubcategory> leafCategories,
  ) async {}

  @override
  Future<void> toggleSourceGroupConfig(
    String sourceId,
    String groupId,
    bool enable,
  ) async {}
}

MediaItem _media(String id, String title) {
  return MediaItem(
    id: id,
    title: title,
    description: '',
    year: 2026,
    kind: MediaKind.movie,
    posterUrl: '',
    backdropUrl: '',
    genres: const [],
    rating: 8,
    duration: const Duration(minutes: 90),
  );
}

WatchProgress _episode(
    String mediaId, String episodeId, String label, DateTime updatedAt) {
  return WatchProgress(
    mediaId: mediaId,
    episodeId: episodeId,
    episodeLabel: label,
    position: const Duration(minutes: 5),
    duration: const Duration(minutes: 40),
    updatedAt: updatedAt,
  );
}

void main() {
  testWidgets('shows one 红果 history entry per season, its newest episode',
      (tester) async {
    final repository = _FakeMediaRepository([
      _media('huangguo:s1', '红果剧'),
      _media('huangguo:s2', '红果剧'),
    ]);
    final counted =
        _episode('huangguo:s1', 'e3', '第1季 第 3 集', DateTime(2026, 1, 2));
    repository.history = [
      _episode('huangguo:s2', 'e4', '第2季 第 1 集', DateTime(2026, 1, 3)),
      WatchProgress(
        mediaId: counted.mediaId,
        episodeId: counted.episodeId,
        episodeLabel: counted.episodeLabel,
        episodeNumber: 3,
        episodeCount: 10,
        position: counted.position,
        duration: counted.duration,
        updatedAt: counted.updatedAt,
      ),
      _episode('huangguo:s1', 'e1', '第1季 第 1 集', DateTime(2026, 1, 1)),
    ];

    await tester.pumpWidget(
      MaterialApp(
        home: LibraryScreen(
          repository: repository,
          mode: LibraryContentMode.history,
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Two seasons, one card each. Season 1 shows its newest episode (3), and
    // its older episode 1 is not listed separately.
    expect(find.text('红果剧'), findsNWidgets(2));
    expect(find.text('第2季 第 1 集'), findsOneWidget);
    expect(find.text('第1季 · 共 10 集 · 当前第 3 集'), findsOneWidget);
    expect(find.text('第1季 第 1 集'), findsNothing);
  });

  testWidgets('removes a favorite directly from the collection grid',
      (tester) async {
    final repository = _FakeMediaRepository([
      _media('favorite-1', '我的收藏视频'),
    ]);

    await tester.pumpWidget(
      MaterialApp(
        home: LibraryScreen(
          repository: repository,
          mode: LibraryContentMode.favorites,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('我的收藏视频'), findsOneWidget);
    await tester.tap(find.byTooltip('取消收藏'));
    await tester.pumpAndSettle();

    expect(repository.removed?.id, 'favorite-1');
    expect(find.text('我的收藏视频'), findsNothing);
    expect(find.text('还没有收藏内容'), findsOneWidget);
  });

  testWidgets('favorite tiles fit their grid cells on phone sizes',
      (tester) async {
    final repository = _FakeMediaRepository([
      for (var i = 0; i < 6; i++) _media('favorite-$i', '很长很长的收藏标题用于检查布局溢出 $i'),
    ]);
    addTearDown(tester.view.resetPhysicalSize);

    // Several phone widths, so the grid cell height changes; any RenderFlex
    // overflow is reported as a test error.
    for (final size in const [
      Size(320, 640),
      Size(360, 740),
      Size(412, 915),
    ]) {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      await tester.pumpWidget(
        MaterialApp(
          home: LibraryScreen(
            repository: repository,
            mode: LibraryContentMode.favorites,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull, reason: 'size $size');
      expect(find.byType(GridView), findsOneWidget);
    }
  });
}
