import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_isolates/src/task/server/file_saver.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  const appChannel = MethodChannel('org.localsend.localsend_app/localsend');
  const galChannel = MethodChannel('gal');

  late Directory tempDir;
  late String cachedPath;
  late List<MethodCall> appCalls;
  late List<MethodCall> galCalls;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('file_saver_gallery_test');
    cachedPath = p.join(tempDir.path, 'unnamed.png');
    File(cachedPath).writeAsBytesSync([1, 2, 3]);
    appCalls = [];
    galCalls = [];
    messenger.setMockMethodCallHandler(galChannel, (call) async {
      galCalls.add(call);
      return null;
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(appChannel, null);
    messenger.setMockMethodCallHandler(galChannel, null);
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  void answerSaveToGallery(Future<Object?> Function(MethodCall call) handler) {
    messenger.setMockMethodCallHandler(appChannel, (call) {
      appCalls.add(call);
      return handler(call);
    });
  }

  Future<(bool, String?)> save({required bool isAndroid}) {
    return saveCachedFileToGallery(
      cachedPath: cachedPath,
      destinationDirectory: p.join(tempDir.path, 'Download'),
      fileName: 'unnamed.png',
      isImage: true,
      createdDirectories: {},
      isAndroid: isAndroid,
    );
  }

  test('On Android the received file opens later through the URI of its gallery item', () async {
    answerSaveToGallery((_) async => 'content://media/external/images/media/42');

    final (savedToGallery, filePath) = await save(isAndroid: true);

    expect(savedToGallery, isTrue);
    expect(filePath, 'content://media/external/images/media/42');
    expect(appCalls.single.method, 'saveToGallery');
    expect(appCalls.single.arguments, {'path': cachedPath, 'displayName': 'unnamed.png', 'isImage': true});
    expect(galCalls, isEmpty);
    expect(File(cachedPath).existsSync(), isFalse);
  });

  test('Android 9 and older still save with gal, without a URI', () async {
    answerSaveToGallery((_) async => null);

    final (savedToGallery, filePath) = await save(isAndroid: true);

    expect(savedToGallery, isTrue);
    expect(filePath, isNull);
    expect(galCalls.map((call) => call.method), contains('putImage'));
    expect(File(cachedPath).existsSync(), isFalse);
  });

  test('A failed save with a URI still saves with gal', () async {
    answerSaveToGallery((_) async => throw PlatformException(code: 'SAVE_FAILED'));

    final (savedToGallery, filePath) = await save(isAndroid: true);

    expect(savedToGallery, isTrue);
    expect(filePath, isNull);
    expect(galCalls.map((call) => call.method), contains('putImage'));
  });

  test('Other platforms save with gal only', () async {
    answerSaveToGallery((_) async => fail('saveToGallery is Android only'));

    final (savedToGallery, filePath) = await save(isAndroid: false);

    expect(savedToGallery, isTrue);
    expect(filePath, isNull);
    expect(appCalls, isEmpty);
    expect(galCalls.map((call) => call.method), contains('putImage'));
  });
}
