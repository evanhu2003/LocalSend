import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:gal/gal.dart';
import 'package:localsend_isolates/rust/api/filename.dart' as rust_filename;
import 'package:localsend_isolates/util/android_channel.dart' as android_channel;
import 'package:localsend_isolates/util/content_uri_helper.dart';
import 'package:localsend_isolates/util/file_path_helper.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

final _logger = Logger('FileSaver');

/// Where an incoming file should be written to.
/// The actual writing is done by the Rust server which receives either a
/// plain file [path] or a writable [fileDescriptor] (Android SAF).
class FileSaveTarget {
  /// The path to write the file to. `null` when [fileDescriptor] is used.
  final String? path;

  /// A writable file descriptor (Android SAF). `null` when [path] is used.
  final int? fileDescriptor;

  /// The path or content URI of the destination, used for the history
  /// and to locate the file after it has been written.
  final String displayPath;

  FileSaveTarget({
    required this.path,
    required this.fileDescriptor,
    required this.displayPath,
  });
}

/// Prepares the destination for an incoming file with [fileName].
///
/// When [saveToGallery] is true, the file is first written to the
/// [cacheDirectory]; call [saveCachedFileToGallery] after the file has been
/// written.
///
/// On Android, destinations that cannot be written directly (SAF content URIs
/// and SD cards) are created via the Storage Access Framework and a writable
/// file descriptor is returned instead of a path.
Future<FileSaveTarget> prepareFileSaveTarget({
  required String destinationDirectory,
  required String cacheDirectory,
  required String fileName,
  required bool saveToGallery,
  required Set<String> createdDirectories,
  int? androidSdkInt,
}) async {
  final parentDirectory = saveToGallery ? cacheDirectory : destinationDirectory;

  final (destinationPath, documentUri, finalName) = await digestFilePathAndPrepareDirectory(
    parentDirectory: parentDirectory,
    fileName: fileName,
    createdDirectories: createdDirectories,
  );

  // When saveToGallery is enabled, the cache directory is used so SAF is not needed
  if (!saveToGallery && androidSdkInt != null) {
    final parentUri = _safParentUri(destinationPath: destinationPath, documentUri: documentUri);
    if (parentUri != null) {
      _logger.info('Using SAF to save file to $parentUri as $finalName');
      final createdFile = await android_channel.createFileAndroid(
        parentUri: parentUri,
        fileName: finalName,
      );
      return FileSaveTarget(
        path: null,
        fileDescriptor: createdFile.fileDescriptor,
        displayPath: createdFile.uri,
      );
    }
  }

  return FileSaveTarget(
    path: destinationPath,
    fileDescriptor: null,
    displayPath: destinationPath,
  );
}

/// Prepares [target] for another attempt at the same file, e.g. after the
/// previous attempt was rejected because of a checksum mismatch.
///
/// The destination is kept, so the file is overwritten instead of being
/// created a second time under a numbered name.
Future<FileSaveTarget> reopenFileSaveTarget(FileSaveTarget target) async {
  final path = target.path;
  if (path != null) {
    // The server opens (and truncates) the path itself.
    return target;
  }

  // The descriptor of the previous attempt was consumed by it, so the SAF
  // document has to be opened again.
  _logger.info('Reopening ${target.displayPath}');
  return FileSaveTarget(
    path: null,
    fileDescriptor: await android_channel.openFileForWritingAndroid(uri: target.displayPath),
    displayPath: target.displayPath,
  );
}

/// Moves a file that has been written to the cache directory into the
/// OS gallery (Photos/Videos).
///
/// If the gallery rejects the file (unsupported format, missing permission,
/// not enough space, ...), the cached file is moved to [destinationDirectory]
/// as fallback. At this point the file is already fully received and the
/// sender was already told success, so failing the transfer would lose it.
///
/// Returns (savedToGallery, filePath):
/// - savedToGallery: true if saved to gallery, false if saved to directory
/// - filePath: absolute path to file; when saved to gallery the content URI of
///   the gallery item on Android 10+, otherwise null
Future<(bool, String?)> saveCachedFileToGallery({
  required String cachedPath,
  required String destinationDirectory,
  required String fileName,
  required bool isImage,
  required Set<String> createdDirectories,
  @visibleForTesting bool? isAndroid,
}) async {
  if (isAndroid ?? Platform.isAndroid) {
    // Unlike gal, this hands back the URI of the gallery item, without which
    // the received file cannot be opened from the app.
    try {
      final uri = await android_channel.saveToGalleryAndroid(
        path: cachedPath,
        displayName: p.basename(cachedPath),
        isImage: isImage,
      );
      if (uri != null) {
        await _deleteCachedFile(cachedPath);
        return (true, uri);
      }
    } catch (e) {
      _logger.warning('Could not save to gallery with a URI, saving with gal instead', e);
    }
  }

  try {
    isImage ? await Gal.putImage(cachedPath) : await Gal.putVideo(cachedPath);
  } on GalException catch (e) {
    _logger.warning('Could not save to gallery (${e.type.name}), moving to destination directory', e);

    final (fallbackPath, _, _) = await digestFilePathAndPrepareDirectory(
      parentDirectory: destinationDirectory,
      fileName: fileName,
      createdDirectories: createdDirectories,
    );

    _logger.info('Moving file from $cachedPath to $fallbackPath');
    await File(cachedPath).rename(fallbackPath);
    return (false, fallbackPath);
  }

  await _deleteCachedFile(cachedPath);
  return (true, null);
}

Future<void> _deleteCachedFile(String cachedPath) async {
  try {
    await File(cachedPath).delete();
  } catch (e) {
    _logger.warning('Could not delete cached file after saving to gallery', e);
  }
}

/// Turns the peer-supplied [fileName] into a relative name that stays inside
/// the destination directory.
///
/// Protocol v2 lets a name carry directory components, for folder transfers.
/// The peer chooses them, so they get the same treatment as the base name:
/// `..` and absolute names are refused outright rather than rewritten, since a
/// name that tries to leave the destination is not a name to guess at, and
/// every remaining component is sanitized. Without that, only the base name
/// was checked and a directory could still be named `con`, end in a dot or
/// carry control characters.
///
/// Throws `'Path traversal detected'` when the name tries to leave the
/// destination.
List<String> sanitizeRelativeName(String fileName) {
  final parts = p.split(fileName);

  final components = <String>[];
  for (final part in parts) {
    // `p.split` keeps the root of an absolute name ('/', 'C:\\', ...) as the
    // first component, so this catches absolute names as well.
    if (part == '..' || p.rootPrefix(part).isNotEmpty) {
      throw 'Path traversal detected';
    }
    // A '.' component (and the empty ones `p.split` can produce) addresses the
    // directory it is in, so it simply drops out.
    if (part == '.' || part.isEmpty) {
      continue;
    }
    components.add(rust_filename.sanitizeFileName(name: part));
  }

  // Everything collapsed, e.g. the name was empty or just '.'.
  if (components.isEmpty) {
    components.add(rust_filename.sanitizeFileName(name: ''));
  }

  return components;
}

/// If the name is already occupied, appends a number to the file name.
Future<(String, String?, String)> digestFilePathAndPrepareDirectory({
  required String parentDirectory,
  required String fileName,
  required Set<String> createdDirectories,
}) async {
  final components = sanitizeRelativeName(fileName);
  fileName = components.join('/');

  if (parentDirectory.startsWith('content://')) {
    final String documentUri;
    if (fileName.contains('/')) {
      try {
        await android_channel.createMissingDirectoriesAndroid(parentUri: parentDirectory, fileName: fileName, createdDirectories: createdDirectories);
      } catch (e) {
        _logger.warning('Could not create missing directories', e);
      }
      documentUri = ContentUriHelper.convertTreeUriToDocumentUri(treeUri: parentDirectory, suffix: fileName.parentPath());
    } else {
      // root directory
      documentUri = ContentUriHelper.convertTreeUriToDocumentUri(treeUri: parentDirectory, suffix: null);
    }

    // destinationUri is for the history
    // documentUri is for SAF to save the file, it should point to the parent directory
    final destinationUri = ContentUriHelper.convertTreeUriToDocumentUri(treeUri: parentDirectory, suffix: fileName);
    return (destinationUri, documentUri, p.basename(fileName));
  }

  final actualFileName = components.last;
  final dir = p.joinAll([parentDirectory, ...components.take(components.length - 1)]);

  if (components.length > 1) {
    // Second gate: the components above cannot escape on their own, but the
    // resulting directory is what is about to be created.
    if (!p.isWithin(parentDirectory, dir)) {
      throw 'Path traversal detected';
    }
  }

  // The destination directory may not exist anymore, e.g. because it was deleted
  // or is on a drive that is no longer mounted. This also creates the
  // sub-directories of a folder transfer. Errors are propagated so that the
  // caller fails the upload instead of writing to a path that cannot be opened.
  Directory(dir).createSync(recursive: true);

  String destinationPath;
  int counter = 1;
  do {
    destinationPath = counter == 1 ? p.join(dir, actualFileName) : p.join(dir, actualFileName.withCount(counter));
    counter++;
  } while (await FileSystemEntity.type(destinationPath, followLinks: false) != FileSystemEntityType.notFound);
  return (destinationPath, null, p.basename(destinationPath));
}

final _sdCardPathRegex = RegExp(r'^/storage/([A-Fa-f0-9]{4}-[A-Fa-f0-9]{4})/(.*)$');

class SdCardPath {
  final String sdCardId;
  final String path;

  SdCardPath(this.sdCardId, this.path);
}

/// Checks if the [path] is on the SD card and returns the SD card path.
/// Returns `null` if the [path] is not on the SD card.
/// Only works on Android.
SdCardPath? getSdCardPath(String path) {
  final match = _sdCardPathRegex.firstMatch(path);
  if (match == null) {
    return null;
  }
  return SdCardPath(match.group(1)!, match.group(2)!);
}

/// The SAF directory a file at [destinationPath] has to be created in, or
/// `null` when the path can be written directly.
String? _safParentUri({required String destinationPath, required String? documentUri}) {
  if (documentUri != null || destinationPath.startsWith('content://')) {
    return documentUri ?? destinationPath;
  }
  final sdCardPath = getSdCardPath(destinationPath);
  if (sdCardPath != null) {
    final uriString = ContentUriHelper.encodeTreeUri(sdCardPath.path.parentPath());
    return 'content://$_externalStorageAuthority/tree/${sdCardPath.sdCardId}:$uriString';
  }
  return null;
}

/// The provider of the device storage, which supports renaming documents.
const _externalStorageAuthority = 'com.android.externalstorage.documents';

/// The hidden name a file of a resumable transfer has while it is incomplete.
/// Unique per partial file ([partialId]): two files of a transfer may well
/// have the same name.
String partialFileName(String finalName, String partialId) => '.$finalName.$partialId.lspart';

/// Prepares the destination for an incoming file of a resumable transfer: an
/// incomplete file must not look like a complete one.
///
/// - Directly writable destinations get a hidden partial file next to the
///   final file ([partialFileName]), renamed by [finalizePartialSaveTarget].
/// - SAF destinations of the device storage do the same with a document.
///   Other document providers may not support renaming, so the file is
///   created under its final name there.
/// - Gallery saves keep their name (the gallery detects the type by it) in a
///   directory of their own below `<cacheDirectory>/resume`.
Future<FileSaveTarget> preparePartialSaveTarget({
  required String destinationDirectory,
  required String cacheDirectory,
  required String fileName,
  required bool saveToGallery,
  required Set<String> createdDirectories,
  int? androidSdkInt,
  String? partialId,
}) async {
  final id = partialId ?? const Uuid().v4();
  if (saveToGallery) {
    final directory = p.join(cacheDirectory, 'resume', id);
    await Directory(directory).create(recursive: true);
    final path = p.join(directory, p.basename(fileName));
    return FileSaveTarget(path: path, fileDescriptor: null, displayPath: path);
  }

  final (destinationPath, documentUri, finalName) = await digestFilePathAndPrepareDirectory(
    parentDirectory: destinationDirectory,
    fileName: fileName,
    createdDirectories: createdDirectories,
  );

  if (androidSdkInt != null) {
    final parentUri = _safParentUri(destinationPath: destinationPath, documentUri: documentUri);
    if (parentUri != null) {
      final renamable = Uri.parse(parentUri).authority == _externalStorageAuthority;
      final createdFile = await android_channel.createFileAndroid(
        parentUri: parentUri,
        fileName: renamable ? partialFileName(finalName, id) : finalName,
      );
      return FileSaveTarget(path: null, fileDescriptor: createdFile.fileDescriptor, displayPath: createdFile.uri);
    }
  }

  final partialPath = p.join(p.dirname(destinationPath), partialFileName(p.basename(destinationPath), id));
  return FileSaveTarget(path: partialPath, fileDescriptor: null, displayPath: partialPath);
}

/// Opens the partial file of a resumable transfer again to continue it: a
/// [path] is written by the server directly, a SAF document [uri] is opened in
/// the seekable "rw" mode.
Future<FileSaveTarget> reopenPartialSaveTarget({required String? path, required String? uri}) async {
  if (path != null) {
    return FileSaveTarget(path: path, fileDescriptor: null, displayPath: path);
  }
  if (uri == null) {
    throw ArgumentError('A partial file needs a path or a URI');
  }
  _logger.info('Reopening $uri to continue it');
  return FileSaveTarget(
    path: null,
    fileDescriptor: await android_channel.openFileForResumeAndroid(uri: uri),
    displayPath: uri,
  );
}

/// Gives the completely received partial file of [target] its final name and
/// returns the final path or document URI.
///
/// The final name is chosen now, so a file saved under the same name in the
/// meantime is not overwritten.
Future<String> finalizePartialSaveTarget({
  required FileSaveTarget target,
  required String destinationDirectory,
  required String fileName,
  required Set<String> createdDirectories,
}) async {
  final path = target.path;
  if (path != null) {
    final (destinationPath, _, _) = await digestFilePathAndPrepareDirectory(
      parentDirectory: destinationDirectory,
      fileName: fileName,
      createdDirectories: createdDirectories,
    );
    await File(path).rename(destinationPath);
    return destinationPath;
  }

  final uri = target.displayPath;
  if (!Uri.decodeComponent(uri).endsWith('.lspart')) {
    // Created under its final name (provider without renaming).
    return uri;
  }
  final renamed = await android_channel.renameDocumentAndroid(uri: uri, displayName: p.basename(fileName));
  if (renamed == null) {
    _logger.warning('The document provider could not rename $uri');
    return uri;
  }
  return renamed;
}
