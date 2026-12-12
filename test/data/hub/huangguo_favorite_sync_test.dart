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

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('cineo_huangguo_fav_');
    repository =
        LocalMediaRepository(databasePath: '${directory.path}/cineo.db');
    FlutterSecureStoragePlatform.instance =
        TestFlutterSecureStoragePlatform(<String, String>{});
    pushed = [];
    remote = [];
    configured = _base;
    final credentials = HubDeviceCredentials();
    await credentials.save(
        hubUrl: 'https://hub.example.test',
        deviceId: 'phone',
        token: 'test-token');
    var cursor = 0;
    final client = MockClient((request) async {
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
      posterUrl: 'https://img.test/cover.jpg',
      backdropUrl: '',
      genres: [],
      rating: 0,
      duration: Duration.zero,
      playbackOptions: []);

  String favoriteKey() => hubMediaKey(
      sourceKey: hubSourceKey(_base), vodId: '771');

  /// Shaped like a favorite the TV pushes for a 红果 title.
  Map<String, Object?> fromTv({int at = 2000, bool deleted = false}) => {
        'entity': 'favorite',
        'key': favoriteKey(),
        'updated_at': at,
        'deleted': deleted,
        'payload': deleted
            ? null
            : {
                'video': {
                  'id': 'huangguo:771',
                  'sourceId': 'huangguo',
                  'sourceName': '红果短剧',
                  'remoteId': '771',
                  'title': '测试短剧',
                  'category': '短剧',
                  'posterUrl': 'https://img.test/cover.jpg',
                },
                'source_api': _base,
                'added_at': at,
              },
      };

  test('a 红果 favorite pulled from the TV appears in favorites', () async {
    remote.add(fromTv());
    await engine.pullAndApply();

    final favorites = await repository.favorites();
    expect(favorites.map((item) => item.id), ['huangguo:771']);
    expect(favorites.single.title, '测试短剧');
    expect(favorites.single.posterUrl, 'https://img.test/cover.jpg');
    expect(favorites.single.sourceId, 'huangguo');
    // Opening a 红果 favorite needs the series id, not a MacCMS source row.
    expect(favorites.single.remoteId, '771');
  });

  test('a favorite pulled before 红果 was configured appears afterwards',
      () async {
    configured = null;
    remote.add(fromTv());
    await engine.pullAndApply();
    expect(await repository.favorites(), isEmpty);

    configured = _base;
    await engine.pullAndApply();
    expect((await repository.favorites()).single.id, 'huangguo:771');
  });

  test('a tombstone removes the 红果 favorite', () async {
    remote.add(fromTv());
    await engine.pullAndApply();
    expect((await repository.favorites()).length, 1);

    remote.add(fromTv(at: 3000, deleted: true));
    await engine.pullAndApply();
    expect(await repository.favorites(), isEmpty);
    // The title snapshot stays so history and progress still resolve it.
    expect((await repository.getById(media.id))!.title, '测试短剧');
  });

  test('removing a 红果 favorite sends a Hub tombstone', () async {
    await repository.setFavorite(media, true);
    await engine.queueFavorite(media, false);

    final item = pushed.single;
    expect(item['entity'], 'favorite');
    expect(item['key'], favoriteKey());
    expect(item['deleted'], true);
  });

  test('adding a 红果 favorite sends its title and source', () async {
    await repository.setFavorite(media, true);
    await engine.queueFavorite(media, true);

    final item = pushed.single;
    expect(item['key'], favoriteKey());
    final payload = (item['payload'] as Map).cast<String, Object?>();
    expect(payload['title'], '测试短剧');
    expect((payload['video'] as Map)['sourceId'], 'huangguo');
    expect((payload['video'] as Map)['posterUrl'], 'https://img.test/cover.jpg');
  });

  test('a favorite from an unknown non-红果 source is still ignored', () async {
    const other = 'https://other.example.test';
    remote.add({
      'entity': 'favorite',
      'key': hubMediaKey(sourceKey: hubSourceKey(other), vodId: '9'),
      'updated_at': 2000,
      'deleted': false,
      'payload': {
        'video': {'remoteId': '9', 'title': '别的收藏'},
        'added_at': 2000,
      },
    });
    await engine.pullAndApply();
    expect(await repository.favorites(), isEmpty);
  });
}
