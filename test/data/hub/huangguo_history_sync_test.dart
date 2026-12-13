import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:cineo_flutter/core/models/media.dart';
import 'package:cineo_flutter/data/hub/hub_sync_api.dart';
import 'package:cineo_flutter/data/hub/hub_sync_engine.dart';
import 'package:cineo_flutter/data/hub/hub_sync_keys.dart';
import 'package:cineo_flutter/data/repositories/local_media_repository.dart';

const _base = 'https://short.example.test';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  late Directory directory;
  late LocalMediaRepository repository;
  late HubSyncEngine engine;
  late List<Map<String, Object?>> pushed;
  late List<Map<String, Object?>> remote;
  String? configured;
  var offline = false;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('cineo_huangguo_sync_');
    repository =
        LocalMediaRepository(databasePath: '${directory.path}/cineo.db');
    FlutterSecureStoragePlatform.instance =
        TestFlutterSecureStoragePlatform(<String, String>{});
    pushed = [];
    remote = [];
    configured = _base;
    offline = false;
    final credentials = HubDeviceCredentials();
    await credentials.save(
        hubUrl: 'https://hub.example.test',
        deviceId: 'phone',
        token: 'test-token');
    var cursor = 0;
    final client = MockClient((request) async {
      if (offline) throw http.ClientException('offline');
      Object data = <String, Object?>{};
      if (request.url.path.endsWith('/sync/push')) {
        final items = (jsonDecode(request.body)['items'] as List)
            .cast<Map<String, Object?>>();
        pushed.addAll(items);
        data = {'accepted': items.length, 'ignored': 0};
      } else if (request.url.path.endsWith('/sync/pull')) {
        cursor += 1;
        data = {
          'items': List.of(remote),
          'next_seq': cursor,
          'generation': 1,
          'has_more': false
        };
        remote.clear();
      }
      return http.Response(jsonEncode({'code': 200, 'data': data}), 200,
          headers: const {'content-type': 'application/json; charset=utf-8'});
    });
    engine = HubSyncEngine(
      repository: repository,
      api: HubSyncApi(credentials: credentials, client: client),
      huangguoBaseUrl: () async => configured,
    );
  });

  tearDown(() async {
    await repository.close();
    await directory.delete(recursive: true);
  });

  const media = MediaItem(
      id: 'huangguo:771',
      sourceId: 'huangguo',
      remoteId: '771',
      sourceName: '红果短剧',
      title: '测试短剧',
      description: '',
      year: 0,
      kind: MediaKind.series,
      posterUrl: '',
      backdropUrl: '',
      genres: [],
      rating: 0,
      duration: Duration.zero,
      playbackOptions: []);

  WatchProgress watched(int number, {int seconds = 30, int at = 1000}) =>
      WatchProgress(
          mediaId: media.id,
          episodeId: '90$number',
          episodeLabel: '第 $number 集',
          lineName: '红果短剧',
          episodeNumber: number,
          position: Duration(seconds: seconds),
          duration: const Duration(seconds: 90),
          updatedAt: DateTime.fromMillisecondsSinceEpoch(at));

  String key(int index) => hubMediaKey(
      sourceKey: hubSourceKey(_base),
      vodId: '771',
      lineName: '红果短剧',
      episodeIndex: index);

  /// Shaped like a record the TV pushes: no episode_video_id.
  Map<String, Object?> fromTv(int index, {required int at, int ms = 45000}) => {
        'entity': 'progress',
        'key': key(index),
        'updated_at': at,
        'deleted': false,
        'payload': {
          'video': {'remoteId': '771', 'title': '测试短剧'},
          'source_api': _base,
          'line_name': '红果短剧',
          'episode_title': '第 ${index + 1} 集',
          'episode_index': index,
          'cineo_index_base': 0,
          'position_ms': ms,
          'duration_ms': 90000,
        },
      };

  /// pushAll also sends the default video sources; only progress matters here.
  Iterable<Map<String, Object?>> pushedProgress() =>
      pushed.where((item) => item['entity'] == 'progress');

  Future<void> watch(WatchProgress progress) async {
    await repository.saveProgress(progress, media: media);
    await engine.pushProgress(media, progress);
  }

  test('watching uploads the record the TV reads', () async {
    await watch(watched(3));
    final item = pushed.single;
    expect(item['key'], key(2));
    expect((item['payload'] as Map)['episode_index'], 2);
    expect((await repository.watchHistory()).single.mediaId, media.id);
  });

  test('a record watched offline is sent by the next push', () async {
    offline = true;
    await expectLater(watch(watched(3)), throwsA(anything));
    offline = false;
    await engine.pushAll();
    expect(pushedProgress().map((item) => item['key']), [key(2)]);
  });

  test('nothing is uploaded or applied without 红果', () async {
    configured = null;
    await watch(watched(3));
    await engine.pushAll();
    expect(pushedProgress(), isEmpty);
    remote.add(fromTv(5, at: 2000));
    await engine.pullAndApply();
    expect((await repository.watchHistory()).map((p) => p.episodeNumber), [3]);
  });

  test('records pulled before 红果 was configured appear afterwards', () async {
    configured = null;
    remote.add(fromTv(5, at: 2000));
    await engine.pullAndApply();
    expect(await repository.watchHistory(), isEmpty);
    configured = _base;
    await engine.pullAndApply();
    final entry = (await repository.watchHistory()).single;
    expect(entry.episodeNumber, 6);
    expect(entry.position, const Duration(seconds: 45));
    expect((await repository.getById(media.id))!.title, '测试短剧');
  });

  test('TV progress updates the same episode, newest wins', () async {
    await repository.saveProgress(watched(3, at: 1000), media: media);
    remote.add(fromTv(2, at: 2000));
    await engine.pullAndApply();
    var entry = (await repository.watchHistory()).single;
    expect(entry.episodeId, '903');
    expect(entry.position, const Duration(seconds: 45));
    remote.add(fromTv(2, at: 1500, ms: 1000));
    await engine.pullAndApply();
    entry = (await repository.watchHistory()).single;
    expect(entry.position, const Duration(seconds: 45));
  });

  test('an episode only known from the TV is re-sent without a made-up id',
      () async {
    remote.add(fromTv(5, at: 2000));
    await engine.pullAndApply();
    final entry = (await repository.watchHistory()).single;
    expect(entry.episodeId, isNot(contains(':')));
    await engine.pushAll();
    final item = pushed.singleWhere((item) => item['key'] == key(5));
    expect((item['payload'] as Map).containsKey('episode_video_id'), isFalse);
  });

  group('deleting a 红果 season', () {
    const other = MediaItem(
        id: 'huangguo:772',
        sourceId: 'huangguo',
        remoteId: '772',
        sourceName: '红果短剧',
        title: '另一季',
        description: '',
        year: 0,
        kind: MediaKind.series,
        posterUrl: '',
        backdropUrl: '',
        genres: [],
        rating: 0,
        duration: Duration.zero,
        playbackOptions: []);

    String seasonKey(String seriesId) =>
        hubMediaKey(sourceKey: hubSourceKey(_base), vodId: seriesId);

    /// Progress key of episode [index] (0-based) of the other season, 772.
    String otherKey(int index) => hubMediaKey(
        sourceKey: hubSourceKey(_base),
        vodId: '772',
        lineName: '红果短剧',
        episodeIndex: index);

    Iterable<Map<String, Object?>> pushedHistory() =>
        pushed.where((item) => item['entity'] == 'history');

    Future<void> watchOther(int number, {int at = 1000}) async {
      await repository.saveProgress(
          WatchProgress(
              mediaId: other.id,
              episodeId: '98$number',
              episodeLabel: '第 $number 集',
              lineName: '红果短剧',
              episodeNumber: number,
              position: const Duration(seconds: 20),
              duration: const Duration(seconds: 90),
              updatedAt: DateTime.fromMillisecondsSinceEpoch(at)),
          media: other);
    }

    test('pushes one tombstone for that season key and keeps other seasons',
        () async {
      await watch(watched(3, at: 1000));
      await watchOther(2);
      pushed.clear();

      await engine.removeHuangguoSeason('771');

      final tombstones = pushedHistory().toList();
      expect(tombstones.map((item) => item['key']), [seasonKey('771')]);
      expect(tombstones.single['deleted'], isTrue);
      expect(pushedProgress(), isEmpty);
      final remaining = await repository.watchHistory();
      expect(remaining.map((p) => p.mediaId), [other.id]);
    });

    test('an older pulled record does not bring the season back', () async {
      await watch(watched(3, at: 1000));
      await watchOther(2);
      await engine.removeHuangguoSeason('771');

      // Old per-episode progress and the Hub's copy of the season history.
      remote.add(fromTv(2, at: 2000));
      remote.add({
        'entity': 'history',
        'key': seasonKey('771'),
        'updated_at': 2000,
        'deleted': false,
        'payload': {
          'video': {'remoteId': '771', 'title': '测试短剧'},
        },
      });
      await engine.pullAndApply();

      final remaining = await repository.watchHistory();
      expect(remaining.map((p) => p.mediaId), [other.id]);
      expect(remaining.single.episodeNumber, 2);
    });

    test('a tombstone pulled from another device removes only the old rows',
        () async {
      await watch(watched(3, at: 1000));
      await watchOther(2);
      remote.add({
        'entity': 'history',
        'key': seasonKey('771'),
        'updated_at': DateTime.now().millisecondsSinceEpoch + 5000,
        'deleted': true,
        'payload': null,
      });
      await engine.pullAndApply();

      final remaining = await repository.watchHistory();
      expect(remaining.map((p) => p.mediaId), [other.id]);
    });

    test('unsent progress survives deletion and is still uploaded', () async {
      // Watched while offline: the progress waits in the outbox.
      offline = true;
      await expectLater(watch(watched(3, at: 1000)), throwsA(anything));
      offline = false;
      await watchOther(2);

      await engine.removeHuangguoSeason('771');
      expect(
          (await repository.watchHistory()).map((p) => p.mediaId), [other.id]);

      // The deleted season's unsent progress and the other season's progress
      // are both sent after the tombstone is queued. No season history is
      // re-sent by this push.
      pushed.clear();
      await engine.pushAll();
      final sentKeys = pushedProgress().map((item) => item['key']).toList();
      expect(sentKeys, contains(key(2)));
      expect(sentKeys, contains(otherKey(1)));
      expect(pushedHistory(), isEmpty);
    });

    test('a tombstone that cannot be sent now stays queued and is sent later',
        () async {
      await watch(watched(3, at: 1000));
      pushed.clear();
      // A push is already running: the deletion must still succeed locally.
      final running = engine.pushAll();
      await engine.removeHuangguoSeason('771');
      await running;
      expect(await repository.watchHistory(), isEmpty);

      // Whether the tombstone went out during the run or not, the next push
      // sends it exactly once.
      await engine.pushAll();
      expect(pushedHistory().map((item) => item['key']), [seasonKey('771')]);
      expect(pushedHistory().single['deleted'], isTrue);
    });

    test('a network failure keeps the deletion and its tombstone', () async {
      await watch(watched(3, at: 1000));
      pushed.clear();
      offline = true;
      try {
        await engine.removeHuangguoSeason('771');
      } catch (_) {
        // The caller may see the error; the local delete must still stand.
      }
      expect(await repository.watchHistory(), isEmpty);

      offline = false;
      await engine.pushAll();
      expect(pushedHistory().map((item) => item['key']), [seasonKey('771')]);
      expect(pushedHistory().single['deleted'], isTrue);
    });

    test('pulling the old progress back after its send does not revive it',
        () async {
      offline = true;
      await expectLater(watch(watched(3, at: 1000)), throwsA(anything));
      offline = false;
      await engine.removeHuangguoSeason('771');
      await engine.pushAll();

      // The Hub echoes the sent progress and the season history stays gone.
      remote.add(fromTv(2, at: 1000));
      await engine.pullAndApply();
      expect(await repository.watchHistory(), isEmpty);
    });

    test('the outbox sends only season tombstones without a local source row',
        () async {
      final db = await repository.hubDatabase;
      Future<void> queue(String entity, String key, {required int deleted}) =>
          db.insert('hub_outbox', {
            'entity': entity,
            'record_key': key,
            'updated_at': 1000,
            'deleted': deleted,
            'payload_json': deleted == 1 ? null : '{}',
            'attempts': 0,
            'next_attempt_at': 0,
          });
      // Abnormal 2-segment 红果 rows that must not be sent.
      await queue('progress', seasonKey('771'), deleted: 0);
      await queue('history', seasonKey('772'), deleted: 0);
      // A proper season tombstone, which must be sent.
      await queue('history', seasonKey('773'), deleted: 1);
      pushed.clear();

      await engine.pushAll();

      final sentKeys = pushed.map((item) => item['key']).toList();
      expect(sentKeys, contains(seasonKey('773')));
      expect(sentKeys, isNot(contains(seasonKey('771'))));
      expect(sentKeys, isNot(contains(seasonKey('772'))));
    });

    test('a new watch after the deletion rebuilds that season', () async {
      await watch(watched(3, at: 1000));
      await engine.removeHuangguoSeason('771');
      expect(await repository.watchHistory(), isEmpty);

      final later = DateTime.now().millisecondsSinceEpoch + 60000;
      await watch(watched(2, at: later));

      final entry = (await repository.watchHistory()).single;
      expect(entry.mediaId, media.id);
      expect(entry.episodeNumber, 2);
      // The new episode is pushed; the Hub derives the season from it.
      expect(pushedProgress().map((item) => item['key']), contains(key(1)));
    });
  });
}
