import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:cineo_flutter/core/models/media.dart';
import 'package:cineo_flutter/core/models/media_source.dart';
import 'package:cineo_flutter/data/remote/mac_cms_client.dart';
import 'package:cineo_flutter/shared/widgets/media_poster_card.dart';

void main() {
  testWidgets('MacCMS 动作片分类从接口传到电影封面标签', (tester) async {
    const source = MediaSource(
        id: 'site',
        name: '站点',
        type: MediaSourceType.macCmsApi,
        baseUrl: 'https://example.test/vod');
    final client = MacCmsClient(
        fetcher: (_) async => jsonEncode({
              'list': [
                {
                  'vod_id': 1,
                  'vod_name': '示例',
                  'type_id': 6,
                  'type_id_1': 1,
                  'type_name': '动作片',
                  'vod_class': '动作'
                }
              ]
            }));
    final item = (await client.list(source)).single;
    expect(item.category, '动作片');
    expect(item.categoryId, '6');
    await tester.pumpWidget(MaterialApp(
        home:
            Scaffold(body: MediaPosterCard(media: item, onTap: () async {}))));
    expect(
      find.byWidgetPredicate((widget) =>
          widget is Text &&
          widget.data == '动作片' &&
          widget.style?.fontSize == 10),
      findsOneWidget,
    );
  });

  testWidgets('封面根据来源分类显示类型，未知分类不猜测', (tester) async {
    MediaItem item(String category,
            {String? sourceId = 'source', MediaKind kind = MediaKind.series}) =>
        MediaItem(
          id: category,
          title: '测试影片',
          description: '',
          year: 0,
          kind: kind,
          posterUrl: '',
          backdropUrl: '',
          genres: const [],
          rating: 0,
          duration: Duration.zero,
          sourceId: sourceId,
          category: category,
        );
    for (final entry in {
      '电影': '电影',
      '动画电影': '电影',
      '动作片': '动作片',
      '喜剧片': '喜剧片',
      '爱情片': '爱情片',
      '科幻片': '科幻片',
      '恐怖片': '恐怖片',
      '剧情片': '剧情片',
      '战争片': '战争片',
      '记录片': '记录片',
      '伦理片': '伦理片',
      '悬疑片': '悬疑片',
      '犯罪片': '犯罪片',
      '奇幻片': '奇幻片',
      '冒险片': '冒险片',
      '历史片': '历史片',
      '武侠片': '武侠片',
      '灾难片': '灾难片',
      '惊悚片': '惊悚片',
      '预告片': null,
      '动作': null,
      '国产剧': '剧集',
      '日本动漫': '动漫',
      '短剧': '短剧',
      '综艺': '综艺',
      '其他': null,
    }.entries) {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: MediaPosterCard(media: item(entry.key), onTap: () async {}),
        ),
      ));
      if (entry.value == null) {
        expect(find.text('剧集'), findsNothing);
        expect(find.text('电影'), findsNothing);
      } else {
        final label = find.text(entry.value!);
        expect(label, findsOneWidget);
        final decorated = tester.widget<DecoratedBox>(find
            .ancestor(
              of: label,
              matching: find.byWidgetPredicate((widget) =>
                  widget is DecoratedBox &&
                  widget.decoration is BoxDecoration &&
                  (widget.decoration as BoxDecoration).color != null),
            )
            .first);
        final expected = {
          '电影': const Color(0xFF286AA0),
          '剧集': const Color(0xFFAA591C),
          '动漫': const Color(0xFF7252B3),
          '短剧': const Color(0xFFAD3862),
          '综艺': const Color(0xFF267F75),
        };
        expect((decorated.decoration as BoxDecoration).color,
            expected[entry.value] ?? const Color(0xFF286AA0));
      }
    }
    for (final kind in MediaKind.values) {
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
        body: MediaPosterCard(
            media: item('', sourceId: null, kind: kind), onTap: () async {}),
      )));
      expect(find.text(kind == MediaKind.movie ? '电影' : '剧集'), findsOneWidget);
    }
  });
}
