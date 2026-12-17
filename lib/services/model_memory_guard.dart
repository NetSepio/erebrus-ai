import 'package:flutter/widgets.dart';

/// Gives an on-device model's memory back before the OS takes the app.
///
/// Phones end a backgrounded app that holds gigabytes, and the answer in
/// progress would be lost with it. So on a memory warning, or when a phone
/// app goes to the background while it is not serving other devices, the
/// local answer is stopped and saved and the model unloaded. Going to the
/// background always saves the answer in progress.
class ModelMemoryGuard {
  ModelMemoryGuard({
    required this.isMobile,
    required this.isServing,
    required this.hasLoadedModel,
    required this.stopLocalGeneration,
    required this.saveChats,
    required this.unloadModel,
  });

  final bool isMobile;
  final bool Function() isServing;
  final bool Function() hasLoadedModel;
  final Future<void> Function() stopLocalGeneration;
  final Future<void> Function() saveChats;
  final Future<void> Function() unloadModel;

  bool _releasing = false;

  Future<void> onLifecycle(AppLifecycleState state) async {
    if (state != AppLifecycleState.paused) return;
    if (!isMobile || isServing()) {
      await saveChats();
      return;
    }
    await _release();
  }

  Future<void> onMemoryPressure() => _release();

  Future<void> _release() async {
    if (_releasing) return;
    _releasing = true;
    try {
      await stopLocalGeneration();
      await saveChats();
      if (hasLoadedModel()) await unloadModel();
    } on Object catch (error) {
      debugPrint('[Memory] could not release the model: $error');
    } finally {
      _releasing = false;
    }
  }
}
