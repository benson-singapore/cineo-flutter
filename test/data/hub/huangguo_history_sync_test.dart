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
}
