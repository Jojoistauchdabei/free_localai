/// Store packages opt in with `--dart-define=PRIVATELM_STORE=true`. Every other
/// build keeps in-app updates, Shizuku and the battery exemption request.
/// android/app/build.gradle.kts reads the same define for the manifest.
const directDistribution = !bool.fromEnvironment('PRIVATELM_STORE');
