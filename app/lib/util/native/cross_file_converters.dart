import 'dart:io';

import 'package:device_apps/device_apps.dart';
import 'package:flutter/foundation.dart';
import 'package:image_picker/image_picker.dart';
import 'package:localsend_app/model/cross_file.dart';
import 'package:localsend_app/util/native/channel/android_channel.dart' as android_channel;
import 'package:localsend_isolates/model/file_type.dart';
import 'package:localsend_isolates/rust/api/metadata.dart';
import 'package:localsend_isolates/util/file_path_helper.dart';
import 'package:share_handler/share_handler.dart';
import 'package:uri_content/uri_content.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

/// Utility functions to convert third party models to common [CrossFile] model.
class CrossFileConverters {
  static Future<CrossFile> convertAssetEntity(AssetEntity asset) async {
    // Android 10+ does not let dart:io open another app's MediaStore file by its
    // DATA path. originFile then comes back null or file.length() throws, the
    // picker action dies, and tapping a device never reaches startSession.
    // The content URI is what the upload path already reads through a file descriptor.
    //
    // No photo_manager call is made here: on Android they all wait in one shared
    // native queue, which the asset picker fills with album counts and thumbnails
    // that keep running after it closes. Waiting behind them held the picked file
    // back for ~20 s, so the send page only appeared long after the device tap.
    if (defaultTargetPlatform == TargetPlatform.android) {
      final uri = _mediaStoreUri(asset);
      if (uri != null) {
        final title = asset.title;
        return CrossFile(
          // Android fills title from DISPLAY_NAME when the asset is queried.
          name: title != null && title.isNotEmpty ? title : await asset.titleAsync,
          fileType: asset.type == AssetType.video ? FileType.video : FileType.image,
          size: await _uriContent.getContentLength(uri) ?? await asset.fileSize,
          thumbnail: null,
          asset: asset,
          path: uri.toString(),
          bytes: null,
          lastModified: _rfc3339FromUnixSeconds(asset.modifiedDateSecond),
          lastAccessed: null,
        );
      }
    }

    final file = await asset.originFile ?? await asset.file;
    if (file == null) {
      throw StateError('Media file is not available (${asset.id})');
    }
    final metadata = await readFileMetadata(path: file.path);
    return CrossFile(
      name: await asset.titleAsync,
      fileType: asset.type == AssetType.video ? FileType.video : FileType.image,
      size: await file.length(),
      thumbnail: null,
      asset: asset,
      path: file.path,
      bytes: null,
      lastModified: metadata?.modified,
      lastAccessed: metadata?.accessed,
    );
  }

  static Future<CrossFile> convertXFile(XFile file) async {
    final metadata = kIsWeb ? null : await readFileMetadata(path: file.path);
    return CrossFile(
      name: file.name,
      fileType: file.name.guessFileType(),
      size: await file.length(),
      thumbnail: null,
      asset: null,
      path: kIsWeb ? null : file.path,
      bytes: kIsWeb ? await file.readAsBytes() : null, // we can fetch it now because in Web it is already there
      lastModified: metadata?.modified,
      lastAccessed: metadata?.accessed,
    );
  }

  static Future<CrossFile> convertFile(File file) async {
    final metadata = await readFileMetadata(path: file.path);
    return CrossFile(
      name: file.path.fileName,
      fileType: file.path.fileName.guessFileType(),
      size: await file.length(),
      thumbnail: null,
      asset: null,
      path: file.path,
      bytes: null,
      lastModified: metadata?.modified,
      lastAccessed: metadata?.accessed,
    );
  }

  static Future<CrossFile> convertFileInfo(android_channel.FileInfo file) async {
    return CrossFile(
      name: file.name,
      fileType: file.name.guessFileType(),
      size: file.size,
      thumbnail: null,
      asset: null,
      path: file.uri,
      bytes: null,
      // SAF only provides milliseconds, so there is no point statting in Rust.
      lastModified: file.lastModified,
      lastAccessed: null,
    );
  }

  static Future<CrossFile> convertSharedAttachment(SharedAttachment attachment) async {
    final file = File(attachment.path);
    final fileName = attachment.path.fileName;
    final metadata = await readFileMetadata(path: file.path);
    return CrossFile(
      name: fileName,
      fileType: fileName.guessFileType(),
      size: await file.length(),
      thumbnail: null,
      asset: null,
      path: file.path,
      bytes: null,
      lastModified: metadata?.modified,
      lastAccessed: metadata?.accessed,
    );
  }

  static Future<CrossFile> convertApplication(Application app) async {
    final file = File(app.apkFilePath);
    return CrossFile(
      name: '${app.appName.trim()} - v${app.versionName}.apk',
      fileType: FileType.apk,
      thumbnail: app is ApplicationWithIcon ? app.icon : null,
      size: await file.length(),
      asset: null,
      path: app.apkFilePath,
      bytes: null,
      lastModified: null,
      lastAccessed: null,
    );
  }
}

extension CompareFile on CrossFile {
  bool isSameFile({required CrossFile otherFile}) {
    return (path ?? '') == (otherFile.path ?? '');
  }
}

// Follows defaultTargetPlatform like the Android branch that uses it;
// uri_content would otherwise decide by dart:io on its own.
final _uriContent = UriContent(internalPlatform: defaultTargetPlatform);

/// The URI photo_manager's getMediaUrl returns on Android
/// (`MediaStore.*.Media.EXTERNAL_CONTENT_URI` + id), built without asking it.
Uri? _mediaStoreUri(AssetEntity asset) {
  final collection = switch (asset.type) {
    AssetType.image => 'images',
    AssetType.video => 'video',
    AssetType.audio => 'audio',
    AssetType.other => null,
  };
  if (collection == null) {
    return null;
  }
  return Uri(scheme: 'content', host: 'media', pathSegments: ['external', collection, 'media', asset.id]);
}

/// MediaStore stores timestamps as unix seconds. `0` means unknown.
String? _rfc3339FromUnixSeconds(int? seconds) {
  if (seconds == null || seconds <= 0) {
    return null;
  }
  return DateTime.fromMillisecondsSinceEpoch(seconds * 1000, isUtc: true).toIso8601String();
}
