import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:localsend_app/util/native/cross_file_converters.dart';
import 'package:localsend_isolates/model/file_type.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  const photoManagerChannel = MethodChannel('com.fluttercandies/photo_manager');
  const contentLengthChannel = BasicMessageChannel<Object?>(
    'dev.flutter.pigeon.uri_content.UriContentPlatformApi.getContentLength',
    StandardMessageCodec(),
  );

  late List<String> photoManagerCalls;
  late List<String> contentLengthRequests;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;

    // On Android every photo_manager call waits in one shared native queue, which the asset picker
    // fills with album counts and thumbnails that keep running after it closes.
    // A queue that never drains is the worst case of that.
    photoManagerCalls = [];
    messenger.setMockMethodCallHandler(photoManagerChannel, (call) {
      photoManagerCalls.add(call.method);
      return Completer<Object?>().future;
    });

    contentLengthRequests = [];
    messenger.setMockDecodedMessageHandler<Object?>(contentLengthChannel, (message) async {
      contentLengthRequests.add((message! as List<Object?>).single! as String);
      return <Object?>[340700];
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(photoManagerChannel, null);
    messenger.setMockDecodedMessageHandler<Object?>(contentLengthChannel, null);
    debugDefaultTargetPlatformOverride = null;
  });

  test('A picked photo is converted without waiting for photo_manager on Android', () async {
    final asset = AssetEntity(
      id: '42',
      typeInt: 1,
      width: 1080,
      height: 2400,
      title: 'Screenshot_20261215-202541.png',
      modifiedDateSecond: 1765801541,
    );

    final file = await CrossFileConverters.convertAssetEntity(asset).timeout(const Duration(seconds: 2));

    expect(photoManagerCalls, isEmpty);
    expect(file.path, 'content://media/external/images/media/42');
    expect(contentLengthRequests, ['content://media/external/images/media/42']);
    expect(file.name, 'Screenshot_20261215-202541.png');
    expect(file.size, 340700);
    expect(file.fileType, FileType.image);
    expect(file.asset, same(asset));
    expect(file.lastModified, '2025-12-15T12:25:41.000Z');
  });

  test('A picked video points to the MediaStore video collection on Android', () async {
    final asset = AssetEntity(
      id: '7',
      typeInt: 2,
      width: 1920,
      height: 1080,
      title: 'VID_1.mp4',
    );

    final file = await CrossFileConverters.convertAssetEntity(asset).timeout(const Duration(seconds: 2));

    expect(photoManagerCalls, isEmpty);
    expect(file.path, 'content://media/external/video/media/7');
    expect(file.fileType, FileType.video);
    expect(file.lastModified, isNull);
  });
}
