import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'storage_service.dart';

/// Shown when a model has no checksummed download for this device.
const noVerifiedDownloadMessage =
    'This model has no verified download for this device yet, so it '
    'cannot be installed. Choose another model or quantization.';

/// Finds models downloaded by earlier versions of the app, and `.gguf`
/// files placed in the models folder by hand.
///
/// New downloads go through ModelPackageService, which checks each file's
/// SHA-256. This service no longer downloads: it wrote straight to the final
/// `.gguf` with no checksum.
class ModelDownloadService extends ChangeNotifier {
  ModelDownloadService._();
  static final ModelDownloadService _instance = ModelDownloadService._();
  static ModelDownloadService get instance => _instance;

  final Map<String, double> _progress = {};
  final Set<String> _completed = {};
  final Set<String> _downloading = {};
  final Set<String> _cancelled = {};
  final Map<String, HttpClient> _activeClients = {};
  final Map<String, int> _receivedBytes = {};
  final Map<String, int> _totalBytes = {};
  final Map<String, String> _ggufPaths = {};
  int _downloadedBytes = 0;

  UnmodifiableMapView<String, double> get progress =>
      UnmodifiableMapView(_progress);
  UnmodifiableSetView<String> get completed => UnmodifiableSetView(_completed);
  UnmodifiableSetView<String> get downloading =>
      UnmodifiableSetView(_downloading);
  int get downloadedBytes => _downloadedBytes;

  /// Scans the models directory for existing downloads and completed manifests.
  ///
  /// Also discovers `.gguf` files that were placed there outside the app (e.g.
  /// an existing model folder on the user's desktop). The filename without the
  /// `.gguf` extension is treated as the model id so catalog entries that match
  /// it appear as downloaded.
  Future<void> scanDownloads() async {
    final dir = await StorageService.instance.modelsDir();
    _completed.clear();
    _ggufPaths.clear();
    _downloadedBytes = 0;
    if (!await dir.exists()) {
      notifyListeners();
      return;
    }
    final manifests = await dir
        .list()
        .where((e) => e is File && e.path.endsWith('.json'))
        .cast<File>()
        .toList();
    for (final file in manifests) {
      try {
        final text = await file.readAsString();
        final manifest = json.decode(text) as Map<String, dynamic>;
        final id = manifest['id'] as String?;
        if (id == null || id.isEmpty) continue;
        final modelFile = File(p.join(dir.path, '${_safeName(id)}.gguf'));
        if (!await modelFile.exists()) continue;
        _completed.add(id);
        _ggufPaths[id] = modelFile.path;
      } catch (_) {
        // Ignore corrupt manifest files.
      }
    }

    await for (final entity in dir.list()) {
      if (entity is! File || !entity.path.toLowerCase().endsWith('.gguf')) {
        continue;
      }
      final name = p.basenameWithoutExtension(entity.path);
      if (name.isEmpty || name.endsWith('_mmproj')) continue;
      _ggufPaths[name] = entity.path;
    }

    await _refreshDownloadedBytes(dir);
    notifyListeners();
  }

  bool isDownloaded(String id) =>
      _completed.contains(id) || _ggufPaths.containsKey(id);

  /// Absolute path to a downloaded GGUF model, or `null` when the download is
  /// incomplete/missing. Native llama.cpp bindings require a real filesystem
  /// path (asset URLs and model ids are not sufficient).
  Future<String?> modelPath(String id) async {
    if (id.isEmpty) return null;
    if (_ggufPaths.containsKey(id)) {
      final existing = File(_ggufPaths[id]!);
      if (await existing.exists()) return existing.path;
      _ggufPaths.remove(id);
    }
    if (!_completed.contains(id)) return null;
    final dir = await StorageService.instance.modelsDir();
    final file = File(p.join(dir.path, '${_safeName(id)}.gguf'));
    if (await file.exists()) return file.path;
    _completed.remove(id);
    notifyListeners();
    return null;
  }

  Future<String?> mmprojPath(String id) async {
    if (id.isEmpty || !_completed.contains(id)) return null;
    final dir = await StorageService.instance.modelsDir();
    final file = File(p.join(dir.path, '${_safeName(id)}_mmproj.gguf'));
    return await file.exists() ? file.path : null;
  }

  double progressOf(String id) => _progress[id] ?? 0.0;
  bool isDownloading(String id) => _downloading.contains(id);
  int receivedBytesOf(String id) => _receivedBytes[id] ?? 0;
  int totalBytesOf(String id) => _totalBytes[id] ?? 0;

  Future<void> cancelDownload(String id) async {
    if (!_downloading.contains(id)) return;
    _cancelled.add(id);
    _activeClients.remove(id)?.close(force: true);
    notifyListeners();
  }

  Future<void> _refreshDownloadedBytes(Directory dir) async {
    var total = 0;
    await for (final entity in dir.list()) {
      if (entity is! File || !entity.path.toLowerCase().endsWith('.gguf')) {
        continue;
      }
      try {
        total += await entity.length();
      } catch (_) {}
    }
    _downloadedBytes = total;
  }

  static String _safeName(String id) {
    return id.replaceAll(RegExp(r'[^a-zA-Z0-9_.-]'), '_');
  }
}
