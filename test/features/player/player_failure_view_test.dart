import 'package:cineo_flutter/features/player/player_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Widget _host(PlayerFailureView view) => MaterialApp(home: Scaffold(body: view));

void main() {
  testWidgets('shows the message, retry and close actions', (tester) async {
    var retried = 0;
    var closed = 0;
    await tester.pumpWidget(_host(PlayerFailureView(
      error: kRestoreFailedMessage,
      onRetry: () => retried++,
      onClose: () => closed++,
    )));

    expect(find.text(kRestoreFailedMessage), findsOneWidget);
    await tester.tap(find.text('重试'));
    await tester.tap(find.text('返回详情'));
    expect([retried, closed], [1, 1]);
  });

  testWidgets('lists the other clarities and reports the chosen one',
      (tester) async {
    final chosen = <String>[];
    await tester.pumpWidget(_host(PlayerFailureView(
      error: kRestoreFailedMessage,
      onClose: () {},
      qualityNames: const ['1080p', '720p', '480p'],
      activeQuality: '1080p',
      onQualityChanged: chosen.add,
    )));

    expect(find.text('选择其他清晰度'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('failure-quality-480p')));
    expect(chosen, ['480p']);
  });

  testWidgets('hides the clarity choices when there is only one',
      (tester) async {
    await tester.pumpWidget(_host(PlayerFailureView(
      error: '此播放地址暂时无法播放',
      onClose: () {},
      qualityNames: const ['720p'],
      onQualityChanged: (_) {},
    )));

    expect(find.text('选择其他清晰度'), findsNothing);
    expect(find.text('重试'), findsNothing);
  });
}
