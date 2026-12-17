import 'package:erebrus_ai/services/model_memory_guard.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late List<String> calls;
  late bool serving;
  late bool loaded;

  ModelMemoryGuard guard({bool mobile = true}) => ModelMemoryGuard(
    isMobile: mobile,
    isServing: () => serving,
    hasLoadedModel: () => loaded,
    stopLocalGeneration: () async => calls.add('stop'),
    saveChats: () async => calls.add('save'),
    unloadModel: () async {
      calls.add('unload');
      loaded = false;
    },
  );

  setUp(() {
    calls = [];
    serving = false;
    loaded = true;
  });

  test('a phone app going to the background stops, saves and unloads',
      () async {
    await guard().onLifecycle(AppLifecycleState.paused);
    expect(calls, ['stop', 'save', 'unload']);
  });

  test('keeps the model while serving other devices, but saves', () async {
    serving = true;
    await guard().onLifecycle(AppLifecycleState.paused);
    expect(calls, ['save']);
  });

  test('keeps the model on desktop, but saves', () async {
    await guard(mobile: false).onLifecycle(AppLifecycleState.paused);
    expect(calls, ['save']);
  });

  test('ignores other lifecycle changes', () async {
    final memory = guard();
    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.resumed,
    ]) {
      await memory.onLifecycle(state);
    }
    expect(calls, isEmpty);
  });

  test('a memory warning releases the model even while serving', () async {
    serving = true;
    await guard(mobile: false).onMemoryPressure();
    expect(calls, ['stop', 'save', 'unload']);
  });

  test('does not unload when no model is loaded', () async {
    loaded = false;
    await guard().onMemoryPressure();
    expect(calls, ['stop', 'save']);
  });
}
