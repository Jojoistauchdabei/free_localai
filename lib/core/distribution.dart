import 'package:flutter/foundation.dart';

/// Release builds default to store distribution. The GitHub APK opts out.
const directDistribution =
    !kReleaseMode || bool.fromEnvironment('PRIVATELM_DIRECT_APK');
