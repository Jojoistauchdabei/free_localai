import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
// ignore: implementation_imports
import 'package:file_picker/src/platform/file_picker_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:privatelm/widgets/image_viewer.dart';

const _png = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk'
    'YPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==';

class _Picker extends FilePickerPlatform {
  Uint8List? saved;
  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) async {
    saved = bytes;
    return '/pictures/a.png';
  }
}

void main() {
  testWidgets('Linux saves through a file dialog and offers no sharing',
      (tester) async {
    final picker = _Picker();
    FilePickerPlatform.instance = picker;
    await tester
        .pumpWidget(const GetMaterialApp(home: ImageViewer(base64Image: _png)));
    expect(find.byTooltip('Share'), findsNothing);
    await tester.tap(find.byTooltip('Download'));
    await tester.pump();
    expect(picker.saved, base64Decode(_png));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('/pictures/a.png'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  }, skip: !Platform.isLinux);
}
