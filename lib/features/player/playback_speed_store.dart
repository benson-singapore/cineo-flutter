import 'package:shared_preferences/shared_preferences.dart';

import 'player_speed.dart';

typedef PlaybackSpeedPreferencesProvider = Future<SharedPreferences> Function();

/// Keeps the last playback speed the user picked, so later plays start at it.
class PlaybackSpeedStore {
  PlaybackSpeedStore({PlaybackSpeedPreferencesProvider? preferencesProvider})
      : _preferencesProvider =
            preferencesProvider ?? SharedPreferences.getInstance;

  static const storageKey = 'cineo_playback_speed';
  final PlaybackSpeedPreferencesProvider _preferencesProvider;

  /// Returns the saved speed, or 1x when nothing valid is saved.
  Future<double> load() async {
    final preferences = await _preferencesProvider();
    final saved = preferences.getDouble(storageKey);
    return normalizePlaybackSpeed(saved);
  }

  Future<void> save(double speed) async {
    final preferences = await _preferencesProvider();
    await preferences.setDouble(storageKey, normalizePlaybackSpeed(speed));
  }
}
