import 'dart:convert';

import 'package:http/http.dart' as http;

/// Connection details for the 红果短剧 service. The key is never shown or logged.
class HuangguoConfig {
  const HuangguoConfig({required this.baseUrl, required this.apiKey});

  final String baseUrl;
  final String apiKey;

  @override
  String toString() => 'HuangguoConfig(baseUrl: $baseUrl, apiKey: ***)';
}

class HuangguoException implements Exception {
  const HuangguoException(this.message);
  final String message;
  @override
  String toString() => message;
}

class HuangguoGenre {
  const HuangguoGenre({required this.id, required this.name});
  final String id;
  final String name;
}

class HuangguoVideo {
  const HuangguoVideo({
    required this.id,
    required this.title,
    required this.cover,
    required this.episodeCount,
  });
  final String id;
  final String title;
  final String cover;
  final int episodeCount;
}

class HuangguoPage {
  const HuangguoPage({required this.videos, required this.cursor});
  final List<HuangguoVideo> videos;
  final String? cursor;
}

/// The name shown and synced as the line for 红果 playback.
const huangguoSourceName = '红果短剧';

class HuangguoEpisode {
  const HuangguoEpisode({
    required this.videoId,
    required this.index,
    required this.title,
  });
  final String videoId;
  final int index;
  final String title;
}

/// One season of a series. Episodes and play addresses use the season's own [seriesId].
class HuangguoSeason {
  const HuangguoSeason({
    required this.seriesId,
    required this.label,
    required this.title,
    required this.upcoming,
  });
  final String seriesId;
  final String label;
  final String title;
  final bool upcoming;

  /// The text on the season switch: the label ("第1季"), else the title.
  String get displayName => label.isNotEmpty ? label : (title.isNotEmpty ? title : seriesId);
}

/// Accepts the address with or without a trailing slash or `/api/v1`.
String? normalizeHuangguoBaseUrl(String raw) {
  final value = raw.trim().replaceAll(RegExp(r'/+$'), '');
  final trimmed = value.endsWith('/api/v1')
      ? value.substring(0, value.length - '/api/v1'.length)
      : value;
  final uri = Uri.tryParse(trimmed);
  if (uri == null) return null;
  if (uri.scheme != 'http' && uri.scheme != 'https') return null;
  if (uri.host.isEmpty) return null;
  if (uri.hasQuery || uri.hasFragment || uri.userInfo.isNotEmpty) return null;
  return trimmed.replaceAll(RegExp(r'/+$'), '');
}

/// Read-only client for the 红果短剧 API. Keys are sent only to the configured host.
class HuangguoClient {
  HuangguoClient(this.config, {http.Client? httpClient})
      : _http = httpClient ?? http.Client();

  final HuangguoConfig config;
  final http.Client _http;

  Future<List<HuangguoGenre>> genres() async {
    final groups = _list(await _get('/api/v1/category/selectors'));
    final genre = groups.whereType<Map<String, Object?>>().firstWhere(
          (group) => group['key'] == 'genre',
          orElse: () => const {},
        );
    final options = genre['options'];
    if (options is! List) return const [];
    return [
      for (final option in options.whereType<Map<String, Object?>>())
        if (_str(option['id']).isNotEmpty && _str(option['name']).isNotEmpty)
          HuangguoGenre(id: _str(option['id']), name: _str(option['name'])),
    ];
  }

  Future<HuangguoPage> browse({String? genre, String? cursor}) async {
    return _page(await _get('/api/v1/category', {
      if (genre != null && genre.isNotEmpty) 'genre': genre,
      if (cursor != null && cursor.isNotEmpty) 'cursor': cursor,
    }));
  }

  Future<HuangguoPage> search(String text, {String? cursor}) async {
    return _page(await _get('/api/v1/series/search', {
      'q': text.trim(),
      if (cursor != null && cursor.isNotEmpty) 'cursor': cursor,
    }));
  }

  /// Seasons of a series. Null, empty or missing data gives an empty list,
  /// meaning there is no season switch and the series id itself is used.
  Future<List<HuangguoSeason>> seasons(String seriesId) async {
    final items = _list(await _get('/api/v1/series/${Uri.encodeComponent(seriesId)}/seasons'));
    return [
      for (final item in items.whereType<Map<String, Object?>>())
        if (_str(item['seriesId']).isNotEmpty)
          HuangguoSeason(
            seriesId: _str(item['seriesId']),
            label: _str(item['label']),
            title: _str(item['title']),
            upcoming: item['upcoming'] == true,
          ),
    ];
  }

  /// Locked episodes are not playable, so they are left out of the list.
  Future<List<HuangguoEpisode>> episodes(String seriesId) async {
    final items = _list(await _get('/api/v1/series/${Uri.encodeComponent(seriesId)}/episodes'));
    return [
      for (final item in items.whereType<Map<String, Object?>>())
        if (item['locked'] != true && _str(item['videoId']).isNotEmpty)
          HuangguoEpisode(
            videoId: _str(item['videoId']),
            index: (item['index'] as num?)?.toInt() ?? 0,
            title: _str(item['title']),
          ),
    ];
  }

  /// Series synopsis: the `intro` field of the series detail, not of the episode list.
  Future<String> intro(String seriesId) async {
    final info = _map(await _get('/api/v1/series/${Uri.encodeComponent(seriesId)}'));
    return _str(info['intro']).trim();
  }

  /// Play addresses expire after about 15 minutes, so call this right before playback.
  Future<Uri> playUrl({required String videoId, required String seriesId}) async {
    final info = _map(await _get(
      '/api/v1/episodes/${Uri.encodeComponent(videoId)}/play',
      {'seriesId': seriesId},
    ));
    final qualities = (info['qualities'] as List? ?? const [])
        .whereType<Map<String, Object?>>()
        .where((quality) => _str(quality['url']).isNotEmpty)
        .toList(growable: false);
    if (qualities.isEmpty) throw const HuangguoException('这一集暂时没有可播放的地址');
    // Prefer H.264: the phone player may not decode HEVC/AV1 sources.
    final h264 = qualities
        .where((quality) => _str(quality['codec']).toLowerCase().contains('264'))
        .toList(growable: false);
    final pool = h264.isNotEmpty ? h264 : qualities;
    final chosen = pool.firstWhere(
      (quality) => quality['name'] == info['default'],
      orElse: () => pool.first,
    );
    return Uri.parse(config.baseUrl).resolveUri(Uri.parse(_str(chosen['url'])));
  }

  void close() => _http.close();

  HuangguoPage _page(Object? payload) {
    final map = _map(payload);
    final items = (map['items'] as List? ?? const []).whereType<Map<String, Object?>>();
    final videos = [
      for (final item in items)
        if (_str(item['id']).isNotEmpty)
          HuangguoVideo(
            id: _str(item['id']),
            title: _str(item['title']),
            cover: _str(item['cover']),
            episodeCount: (item['episodeCount'] as num?)?.toInt() ?? 0,
          ),
    ];
    final cursor = _str(map['cursor']);
    return HuangguoPage(videos: videos, cursor: cursor.isEmpty ? null : cursor);
  }

  Future<Object?> _get(String path, [Map<String, String> query = const {}]) async {
    final uri = Uri.parse(config.baseUrl + path).replace(queryParameters: query.isEmpty ? null : query);
    final request = http.Request('GET', uri)
      ..followRedirects = false
      ..headers['Accept'] = 'application/json'
      ..headers['X-API-Key'] = config.apiKey;
    final streamed = await _http.send(request).timeout(const Duration(seconds: 20));
    final body = await streamed.stream.bytesToString();
    final status = streamed.statusCode;
    if (status < 200 || status > 299) {
      throw HuangguoException(switch (status) {
        401 => '红果短剧密钥无效或已过期',
        403 => '这一集暂未授权播放',
        404 => '红果短剧中找不到该内容',
        _ => '红果短剧服务异常（HTTP $status）',
      });
    }
    return jsonDecode(body);
  }

  static Map<String, Object?> _map(Object? value) =>
      value is Map<String, Object?> ? value : const {};

  static List<Object?> _list(Object? value) => value is List ? value : const [];

  static String _str(Object? value) => value is String ? value.trim() : '';
}
