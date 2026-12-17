import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:macos_secure_bookmarks/macos_secure_bookmarks.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Persistent on-device storage for models, chats and personas.
///
/// Models live where the user can reach them:
/// - Android: prefers a public `ErebrusAI/` folder on external storage so the
///   models survive app uninstall (requires storage permissions).
/// - iOS: stores models under the app documents `ErebrusAI/models` folder,
///   which is exposed to the Files app so other apps can import them.
/// - Desktop (macOS/Windows/Linux): the user may override the models directory
///   via Settings to point at an existing folder of GGUF files.
///
/// Chats, personas, transcriptions, telemetry and the workspace cache are
/// private: they live in the app's Application Support folder, which the
/// Files app, file sharing and other apps can't see ([privateDir]).
class StorageService {
  StorageService._();
  static final StorageService _instance = StorageService._();
  static StorageService get instance => _instance;

  static const _kModelsDirPath = 'models_directory_path';
  static const _kModelsDirBookmark = 'models_directory_bookmark';

  String? _customModelsPath;
  Directory? _customModelsDir;
  Directory? _activeSecurityScopedDirectory;

  /// The user-overridden models directory path, or `null` when using the default.
  String? get customModelsPath => _customModelsPath;
  bool get usesCustomModelsDirectory => _customModelsDir != null;

  /// A stable, user-facing location label that does not expose sandbox UUIDs
  /// or other platform-specific absolute paths.
  String get modelsDirectoryDisplayLabel {
    if (!usesCustomModelsDirectory) return 'Default · ErebrusAI/models';
    final rawPath = _customModelsPath ?? _customModelsDir?.path ?? '';
    final folderName = rawPath.isEmpty ? '' : p.basename(p.normalize(rawPath));
    return folderName.isEmpty ? 'Custom folder' : 'Custom · $folderName';
  }

  static bool get supportsCustomModelsDirectory {
    if (kIsWeb) return false;
    return Platform.isAndroid ||
        Platform.isMacOS ||
        Platform.isWindows ||
        Platform.isLinux;
  }

  static bool get supportsAppPermissionSettings =>
      !kIsWeb && (Platform.isAndroid || Platform.isIOS);

  /// Request permissions required to write the Erebrus AI workspace.
  /// On iOS, desktop, and modern Android scoped storage, this completes safely.
  Future<bool> ensurePermissions() async {
    if (kIsWeb) return true;
    if (Platform.isAndroid) {
      final sdkInt = await _androidSdkInt();
      if (sdkInt == null || !requiresLegacyAndroidStoragePermission(sdkInt)) {
        return true;
      }
      final status = await Permission.storage.status;
      if (status.isGranted) return true;
      final requested = await Permission.storage.request();
      // Downloads can always fall back to the app-private documents folder.
      return requested.isGranted || requested.isLimited || requested.isDenied;
    }
    return true;
  }

  /// Opens the system app settings so the user can grant storage permissions.
  Future<void> openSettings() async {
    if (kIsWeb) return;
    if (!supportsAppPermissionSettings) {
      // Desktop storage uses app-managed folders or a folder picker; there is
      // no permission_handler app-settings channel to invoke.
      debugPrint(
        '[Storage] app permission settings are not required on desktop',
      );
      return;
    }
    try {
      await openAppSettings();
    } on MissingPluginException catch (error) {
      debugPrint('[Storage] permission settings plugin unavailable: $error');
    } on Object catch (error) {
      debugPrint('[Storage] could not open app settings: $error');
    }
  }

  /// Returns the root `ErebrusAI` directory, creating it if needed.
  ///
  /// Requests storage permission on Android and falls back to the app's
  /// private documents directory if the user denies it.
  Future<Directory> baseDir() async {
    final public = await _publicRootDir();
    if (public != null) {
      final dir = Directory(p.join(public.path, 'ErebrusAI'));
      try {
        if (!await dir.exists()) await dir.create(recursive: true);
        return dir;
      } catch (e) {
        debugPrint('[Storage] public dir failed ($e), falling back');
      }
    }
    final fallback = await getApplicationDocumentsDirectory();
    final dir = Directory(p.join(fallback.path, 'ErebrusAI'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  /// Returns the models directory. Uses the user-selected folder when one is
  /// set, otherwise the default `ErebrusAI/models` directory.
  Future<Directory> modelsDir() async {
    if (_customModelsDir != null) return _customModelsDir!;
    final dir = Directory(p.join((await baseDir()).path, 'models'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  /// App-managed packages for models explicitly imported by the user. This is
  /// intentionally independent of the configurable catalog-download folder.
  Future<Directory> importedModelsDir() async {
    final dir = Directory(p.join((await baseDir()).path, 'imported_models'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  /// The resolved filesystem path of the current models directory (custom or
  /// default), suitable for display in Settings.
  Future<String> currentModelsDirectoryPath() async {
    return (await modelsDir()).path;
  }

  /// Loads the saved custom models directory on startup.
  Future<void> loadCustomModelsDirectory() async {
    final prefs = await SharedPreferences.getInstance();
    final path = prefs.getString(_kModelsDirPath);
    final bookmark = prefs.getString(_kModelsDirBookmark);
    if (path == null || path.isEmpty) return;
    final restored = await _setCustomModelsDirectory(path, bookmark: bookmark);
    if (!restored) {
      await prefs.remove(_kModelsDirPath);
      await prefs.remove(_kModelsDirBookmark);
    }
  }

  /// Sets a custom models directory. On macOS a security-scoped bookmark is
  /// created so the sandboxed app keeps access across launches.
  Future<bool> setCustomModelsDirectory(String path) async {
    final dir = Directory(path);
    try {
      if (!await dir.exists()) await dir.create(recursive: true);
    } catch (e) {
      debugPrint('[Storage] could not create $path: $e');
      return false;
    }

    String? bookmark;
    if (!kIsWeb && Platform.isMacOS) {
      try {
        bookmark = await SecureBookmarks().bookmark(dir);
      } catch (e) {
        debugPrint('[Storage] could not create bookmark for $path: $e');
        return false;
      }
    }
    final activated = await _setCustomModelsDirectory(path, bookmark: bookmark);
    if (!activated) return false;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kModelsDirPath, path);
    if (bookmark != null) {
      await prefs.setString(_kModelsDirBookmark, bookmark);
    } else {
      await prefs.remove(_kModelsDirBookmark);
    }
    return true;
  }

  /// Returns to the app-managed models directory and releases any active
  /// macOS security-scoped resource.
  Future<void> resetModelsDirectory() async {
    await _stopAccessingCurrentDirectory();
    _customModelsDir = null;
    _customModelsPath = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_kModelsDirPath);
    await prefs.remove(_kModelsDirBookmark);
  }

  Future<bool> _setCustomModelsDirectory(
    String path, {
    String? bookmark,
  }) async {
    final dir = Directory(path);
    if (!kIsWeb && Platform.isMacOS) {
      if (bookmark == null || bookmark.isEmpty) return false;
      try {
        final resolved = await SecureBookmarks().resolveBookmark(
          bookmark,
          isDirectory: true,
        );
        if (resolved is Directory) {
          final started = await SecureBookmarks()
              .startAccessingSecurityScopedResource(resolved);
          if (!started) return false;
          if (!await resolved.exists()) {
            await SecureBookmarks().stopAccessingSecurityScopedResource(
              resolved,
            );
            return false;
          }
          await _stopAccessingCurrentDirectory();
          _activeSecurityScopedDirectory = resolved;
          _customModelsDir = resolved;
          _customModelsPath = path;
          return true;
        }
      } catch (e) {
        debugPrint('[Storage] could not resolve bookmark for $path: $e');
      }
      return false;
    }

    if (!await dir.exists()) return false;
    await _stopAccessingCurrentDirectory();
    _customModelsDir = dir;
    _customModelsPath = path;
    return true;
  }

  Future<void> _stopAccessingCurrentDirectory() async {
    final active = _activeSecurityScopedDirectory;
    _activeSecurityScopedDirectory = null;
    if (active == null || kIsWeb || !Platform.isMacOS) return;
    try {
      await SecureBookmarks().stopAccessingSecurityScopedResource(active);
    } catch (e) {
      debugPrint('[Storage] could not release ${active.path}: $e');
    }
  }

  /// The root of the app's private data, inside Application Support.
  Future<Directory> privateDir() async {
    final support = await getApplicationSupportDirectory();
    final dir = Directory(p.join(support.path, 'ErebrusAI'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  /// The folders and files [privateDir] holds that older versions kept next
  /// to the models, where the user and other apps could see them.
  static const privateEntries = [
    'chats',
    'personas',
    'transcriptions',
    'telemetry',
    'org_state.json',
  ];

  /// Moves chats, personas, transcriptions, telemetry and the workspace
  /// cache out of the visible `ErebrusAI` folders (iOS Documents, and the
  /// public Android folder) into [privateDir]. Safe to run on every launch;
  /// see [migrateIntoPrivateStorage].
  Future<void> migratePrivateData() async {
    if (kIsWeb) return;
    final legacyRoots = <Directory>[];
    try {
      final documents = await getApplicationDocumentsDirectory();
      legacyRoots.add(Directory(p.join(documents.path, 'ErebrusAI')));
      final public = await _publicRootDir();
      if (public != null) {
        legacyRoots.add(Directory(p.join(public.path, 'ErebrusAI')));
      }
    } on Object catch (error) {
      debugPrint('[Storage] could not list legacy folders: $error');
    }
    final target = await privateDir();
    for (final root in legacyRoots) {
      if (p.equals(root.path, target.path)) continue;
      try {
        await migrateIntoPrivateStorage(
          from: root,
          to: target,
          entries: privateEntries,
        );
      } on Object catch (error) {
        debugPrint('[Storage] migration from ${root.path} stopped: $error');
      }
    }
  }

  Future<Directory> chatsDir() async {
    final dir = Directory(p.join((await privateDir()).path, 'chats'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  Future<Directory> personasDir() async {
    final dir = Directory(p.join((await privateDir()).path, 'personas'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  Future<Directory> transcriptionsDir() async {
    final dir = Directory(p.join((await privateDir()).path, 'transcriptions'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  Future<Directory> asrModelsDir() async {
    final dir = Directory(p.join((await baseDir()).path, 'asr-models'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  Future<Directory> telemetryDir() async {
    final dir = Directory(p.join((await privateDir()).path, 'telemetry'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  /// The cached workspace list for the signed-in user.
  Future<File> orgCacheFile() async =>
      File(p.join((await privateDir()).path, 'org_state.json'));

  /// Returns the public external storage root on Android when permission has
  /// already been granted, or null if we should fall back to app-private
  /// storage. This does *not* request permission — that is done when the user
  /// starts a download so the storage scan at startup does not pop a dialog.
  Future<Directory?> _publicRootDir() async {
    if (!Platform.isAndroid) return null;

    final sdkInt = await _androidSdkInt();
    if (sdkInt == null || !requiresLegacyAndroidStoragePermission(sdkInt)) {
      return null;
    }

    final storage = await Permission.storage.status;
    if (!storage.isGranted) return null;

    final ext = await getExternalStorageDirectory();
    if (ext == null) return null;

    // getExternalStorageDirectory usually returns something like
    // /storage/emulated/0/Android/data/<pkg>/files. Walk up past the
    // Android/ sandbox to the public volume root (/storage/emulated/0).
    var root = ext;
    while (root.path.contains('/Android/')) {
      root = root.parent;
    }
    return root;
  }
}

bool requiresLegacyAndroidStoragePermission(int sdkInt) => sdkInt <= 28;

/// Writes [contents] to [file] through `<file>.part` and a rename, so a
/// crash leaves the old file or the new one, never a truncated mix.
Future<void> writeFileAtomically(File file, String contents) async {
  await file.parent.create(recursive: true);
  final staging = File('${file.path}.part');
  await staging.writeAsString(contents, flush: true);
  try {
    await staging.rename(file.path);
  } on FileSystemException {
    // A platform that won't rename over an existing file.
    if (!await file.exists()) rethrow;
    await file.delete();
    await staging.rename(file.path);
  }
}

/// The JSON object [writeFileAtomically] last wrote to [file], or null.
///
/// A `<file>.part` that parses is a write that finished but was not renamed
/// before the app stopped, so it is newer than [file]. One that doesn't
/// parse was cut short, and [file] still holds the previous save.
Future<Map<String, dynamic>?> readJsonFileRecovering(File file) async {
  for (final candidate in [File('${file.path}.part'), file]) {
    try {
      if (!await candidate.exists()) continue;
      final decoded = jsonDecode(await candidate.readAsString());
      if (decoded is Map<String, dynamic>) return decoded;
    } on Object catch (error) {
      debugPrint('[Storage] unreadable ${candidate.path}: $error');
    }
  }
  return null;
}

/// Moves each of [entries] (files or folders) from [from] into [to].
///
/// Nothing is deleted before its copy is in place and verified:
/// - a file is renamed when both folders share a volume, which is atomic;
/// - otherwise it is copied to `<name>.part`, its SHA-256 checked against
///   the original, renamed into place, and only then is the original
///   deleted;
/// - when the destination already holds that file, the original is deleted
///   only if the two are identical. A differing pair is left alone.
///
/// Folders are merged file by file and removed once empty. Interrupted at
/// any point, the next run picks up where this one stopped.
@visibleForTesting
Future<void> migrateIntoPrivateStorage({
  required Directory from,
  required Directory to,
  required List<String> entries,
  @visibleForTesting bool allowRename = true,
}) async {
  if (!await from.exists()) return;
  for (final name in entries) {
    final source = p.join(from.path, name);
    final destination = p.join(to.path, name);
    switch (await FileSystemEntity.type(source, followLinks: false)) {
      case FileSystemEntityType.directory:
        await _migrateDirectory(
          Directory(source),
          Directory(destination),
          allowRename,
        );
      case FileSystemEntityType.file:
        await _migrateFile(File(source), File(destination), allowRename);
      default:
        break;
    }
  }
}

Future<void> _migrateDirectory(
  Directory source,
  Directory destination,
  bool allowRename,
) async {
  await destination.create(recursive: true);
  final children = await source.list(followLinks: false).toList();
  for (final child in children) {
    final target = p.join(destination.path, p.basename(child.path));
    if (child is Directory) {
      await _migrateDirectory(child, Directory(target), allowRename);
    } else if (child is File) {
      await _migrateFile(child, File(target), allowRename);
    }
  }
  // Only an empty folder is removed; anything left behind stays.
  try {
    if (await source.list().isEmpty) await source.delete();
  } on FileSystemException catch (error) {
    debugPrint('[Storage] kept ${source.path}: $error');
  }
}

Future<void> _migrateFile(File source, File destination, bool allowRename) async {
  try {
    if (await destination.exists()) {
      if (await _sameContents(source, destination)) await source.delete();
      return;
    }
    await destination.parent.create(recursive: true);
    if (allowRename) {
      try {
        await source.rename(destination.path);
        return;
      } on FileSystemException {
        // Another volume: copy and verify below.
      }
    }
    final staging = File('${destination.path}.part');
    await source.copy(staging.path);
    if (!await _sameContents(source, staging)) {
      await staging.delete();
      debugPrint('[Storage] copy of ${source.path} did not verify; kept it');
      return;
    }
    await staging.rename(destination.path);
    await source.delete();
  } on FileSystemException catch (error) {
    debugPrint('[Storage] could not move ${source.path}: $error');
  }
}

Future<bool> _sameContents(File a, File b) async {
  if (await a.length() != await b.length()) return false;
  final digests = await Future.wait([
    sha256.bind(a.openRead()).first,
    sha256.bind(b.openRead()).first,
  ]);
  return digests[0] == digests[1];
}

Future<int?> _androidSdkInt() async {
  try {
    return (await DeviceInfoPlugin().androidInfo).version.sdkInt;
  } catch (error) {
    debugPrint('[Storage] could not determine Android SDK level: $error');
    return null;
  }
}
