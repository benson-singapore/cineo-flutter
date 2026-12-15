import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:cineo_flutter/features/player/player_screen.dart';
import 'package:cineo_flutter/features/player/playback_speed_store.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  test('defaults to 1x when nothing is saved', () async {
    final store = PlaybackSpeedStore(
      preferencesProvider: SharedPreferences.getInstance,
    );
    expect(await store.load(), 1);
  });

  test('a saved speed is read back for later plays', () async {
    final store = PlaybackSpeedStore(
      preferencesProvider: SharedPreferences.getInstance,
    );
    await store.save(1.5);
    expect(await store.load(), 1.5);
  });

  test('an unsupported saved value falls back to 1x', () async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      PlaybackSpeedStore.storageKey: 3.0,
    });
    final store = PlaybackSpeedStore(
      preferencesProvider: SharedPreferences.getInstance,
    );
    expect(await store.load(), 1);
  });

  test('normalizePlaybackSpeed keeps only the supported choices', () {
    expect(normalizePlaybackSpeed(null), 1);
    expect(normalizePlaybackSpeed(0.75), 0.75);
    expect(normalizePlaybackSpeed(2), 2);
    expect(normalizePlaybackSpeed(4), 1);
    expect(supportedPlaybackSpeeds, contains(normalizePlaybackSpeed(1.25)));
  });
}
