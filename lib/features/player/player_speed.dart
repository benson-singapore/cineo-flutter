const List<double> supportedPlaybackSpeeds = <double>[
  0.5,
  0.75,
  1,
  1.25,
  1.5,
  2,
];

/// Returns [speed] when it is one of [supportedPlaybackSpeeds], otherwise 1x.
double normalizePlaybackSpeed(double? speed) {
  if (speed == null) return 1;
  for (final supported in supportedPlaybackSpeeds) {
    if ((supported - speed).abs() < 0.001) return supported;
  }
  return 1;
}
