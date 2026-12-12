import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:cineo_flutter/data/huangguo/huangguo_client.dart';
import 'package:cineo_flutter/data/huangguo/huangguo_settings_store.dart';

class _MemoryKeyValue implements HuangguoKeyValue {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
  @override
  Future<void> delete(String key) async => values.remove(key);
}

HuangguoClient _client(List<Uri> seen, Object? Function(http.BaseRequest) respond,
    {String base = 'https://duanju.example.test'}) {
  return HuangguoClient(
    HuangguoConfig(baseUrl: base, apiKey: 'fake-key'),
    httpClient: MockClient.streaming((request, _) async {
      seen.add(request.url);
      expect(request.headers['X-API-Key'], 'fake-key');
      final body = respond(request);
      final status = body is _Status ? body.code : 200;
      final text = body is _Status ? '' : jsonEncode(body);
      return http.StreamedResponse(Stream.value(utf8.encode(text)), status);
    }),
  );
}

class _Status {
  const _Status(this.code);
  final int code;
}

void main() {
  test('normalizes the address like the TV app', () {
    expect(normalizeHuangguoBaseUrl(' https://a.test/ '), 'https://a.test');
    expect(normalizeHuangguoBaseUrl('https://a.test/api/v1/'), 'https://a.test');
    expect(normalizeHuangguoBaseUrl('ftp://a.test'), isNull);
    expect(normalizeHuangguoBaseUrl('https://a.test?x=1'), isNull);
    expect(normalizeHuangguoBaseUrl('https://user@a.test'), isNull);
  });

  test('reads only the genre group from selectors', () async {
    final seen = <Uri>[];
    final client = _client(seen, (_) => [
          {'key': 'other', 'options': [{'id': 'x', 'name': 'X'}]},
          {'key': 'genre', 'options': [
            {'id': 'real', 'name': '真人剧'},
            {'id': '', 'name': '空'},
          ]},
        ]);
    final genres = await client.genres();
    expect(genres.map((g) => g.name).toList(), ['真人剧']);
    expect(seen.single.path, '/api/v1/category/selectors');
  });

  test('pages browse results by cursor and keeps the genre filter', () async {
    final seen = <Uri>[];
    final client = _client(seen, (_) => {
          'items': [
            {'id': 's1', 'title': 'A', 'cover': 'c', 'episodeCount': 3},
            {'title': 'no id'},
          ],
          'cursor': 'next',
        });
    final page = await client.browse(genre: 'real');
    expect(page.videos.single.id, 's1');
    expect(page.cursor, 'next');
    expect(seen.single.queryParameters['genre'], 'real');
    await client.browse(cursor: 'next');
    expect(seen.last.queryParameters['cursor'], 'next');
  });

  test('leaves locked episodes out', () async {
    final client = _client([], (_) => [
          {'videoId': 'v1', 'index': 1, 'title': '第 1 集', 'locked': false},
          {'videoId': 'v2', 'index': 2, 'title': '第 2 集', 'locked': true},
        ]);
    final episodes = await client.episodes('s1');
    expect(episodes.map((e) => e.videoId).toList(), ['v1']);
  });

  test('reads seasons and uses each season id for its episodes', () async {
    final seen = <Uri>[];
    final client = _client(seen, (request) {
      if (request.url.path.endsWith('/seasons')) {
        return [
          {'seriesId': 's1', 'label': '第1季', 'title': '一', 'upcoming': false},
          {'seriesId': 's2', 'label': '', 'title': '第二季', 'upcoming': true},
          {'seriesId': '', 'label': '无效', 'title': '', 'upcoming': false},
        ];
      }
      return [
        {'videoId': 'v9', 'index': 1, 'title': '第 1 集', 'locked': false},
      ];
    });
    final seasons = await client.seasons('s1');
    expect(seasons.map((s) => s.seriesId).toList(), ['s1', 's2']);
    expect(seasons.first.displayName, '第1季');
    expect(seasons.last.upcoming, isTrue);
    expect(seasons.last.displayName, '第二季');
    expect(seen.single.path, '/api/v1/series/s1/seasons');
    final episodes = await client.episodes('s2');
    expect(episodes.single.videoId, 'v9');
    expect(seen.last.path, '/api/v1/series/s2/episodes');
  });

  test('treats null, empty or non-list seasons as no season switch', () async {
    for (final payload in <Object?>[null, <Object?>[], {'items': []}]) {
      final client = _client([], (_) => payload);
      expect(await client.seasons('s1'), isEmpty, reason: '$payload');
    }
  });

  test('resolves the default quality against the base address', () async {
    final seen = <Uri>[];
    final client = _client(seen, (_) => {
          'default': '720p',
          'qualities': [
            {'name': '480p', 'url': '/api/v1/cenc/low'},
            {'name': '720p', 'url': '/api/v1/cenc/high'},
          ],
        });
    final url = await client.playUrl(videoId: 'v1', seriesId: 's1');
    expect(url.toString(), 'https://duanju.example.test/api/v1/cenc/high');
    expect(seen.single.queryParameters['seriesId'], 's1');
  });

  test('prefers an H.264 rendition over a default HEVC one', () async {
    final seen = <Uri>[];
    final client = _client(seen, (_) => {
          'default': '1080p',
          'qualities': [
            {'name': '1080p', 'codec': 'hevc', 'url': '/api/v1/cenc/hevc'},
            {'name': '720p', 'codec': 'h264', 'url': '/api/v1/cenc/avc'},
          ],
        });
    final url = await client.playUrl(videoId: 'v1', seriesId: 's1');
    expect(url.toString(), 'https://duanju.example.test/api/v1/cenc/avc');
  });

  test('maps auth failures to clear messages', () async {
    final client = _client([], (_) => const _Status(401));
    expect(() => client.genres(), throwsA(isA<HuangguoException>().having(
        (e) => e.message, 'message', '红果短剧密钥无效或已过期')));
  });

  test('keeps the Hub config over the phone entry and clears it on null', () async {
    final storage = _MemoryKeyValue();
    final store = HuangguoSettingsStore(storage: storage);
    await store.saveLocal(baseUrl: 'https://local.test', apiKey: 'fake-local');
    expect((await store.resolved())!.baseUrl, 'https://local.test');

    await store.applyCloud({'base_url': 'https://hub.test/', 'api_key': 'fake-hub'});
    expect((await store.resolved())!.baseUrl, 'https://hub.test');
    expect((await store.resolved())!.apiKey, 'fake-hub');

    await store.applyCloud(null);
    expect((await store.resolved())!.baseUrl, 'https://local.test');

    await store.clearLocal();
    expect(await store.isConfigured(), isFalse);
  });

  test('rejects a malformed Hub value without storing it', () async {
    final storage = _MemoryKeyValue();
    final store = HuangguoSettingsStore(storage: storage);
    await expectLater(store.applyCloud({'base_url': 'ftp://x', 'api_key': 'k'}),
        throwsA(isA<HuangguoException>()));
    expect(storage.values, isEmpty);
  });
}
