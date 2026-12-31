import 'package:flutter/widgets.dart';

/// The system's text size multiplied with the app's own font slider.
///
/// The product is limited to [maxFactor], the largest size Android offers.
class AppTextScaler extends TextScaler {
  const AppTextScaler(this.system, this.factor);

  static const double maxFactor = 2.0;

  final TextScaler system;
  final double factor;

  @override
  double scale(double fontSize) {
    final scaled = system.scale(fontSize) * factor;
    final limit = fontSize * maxFactor;
    return scaled > limit ? limit : scaled;
  }

  @override
  // ignore: deprecated_member_use
  double get textScaleFactor => scale(14) / 14;

  @override
  bool operator ==(Object other) =>
      other is AppTextScaler &&
      other.system == system &&
      other.factor == factor;

  @override
  int get hashCode => Object.hash(system, factor);
}
