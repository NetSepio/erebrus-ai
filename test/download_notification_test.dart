import 'dart:io';

import 'package:erebrus_ai/data/catalog_entry.dart';
import 'package:erebrus_ai/services/model_package_service.dart';
import 'package:erebrus_ai/services/power_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('DownloadNotificationThrottle', () {
    test('emits once per whole percent, not once per chunk', () {
      final throttle = DownloadNotificationThrottle();

      expect(
        throttle.next('Llama 3.2 1B', 0.0),
        'Downloading Llama 3.2 1B · 0%',
      );
      // Three more chunks that do not move the displayed percent.
      expect(throttle.next('Llama 3.2 1B', 0.001), isNull);
      expect(throttle.next('Llama 3.2 1B', 0.004), isNull);
      expect(throttle.next('Llama 3.2 1B', 0.0049), isNull);
      // The percent moves, so the text has to be redrawn.
      expect(
        throttle.next('Llama 3.2 1B', 0.006),
        'Downloading Llama 3.2 1B · 1%',
      );
      expect(
        throttle.next('Llama 3.2 1B', 0.42),
        'Downloading Llama 3.2 1B · 42%',
      );
      expect(
        throttle.next('Llama 3.2 1B', 1.0),
        'Downloading Llama 3.2 1B · 100%',
      );
    });

    test('a second download re-emits even at a percent already shown', () {
      final throttle = DownloadNotificationThrottle();

      expect(throttle.next('First', 1.0), 'Downloading First · 100%');
      expect(throttle.next('Second', 1.0), 'Downloading Second · 100%');
      // Same label and percent as the line already on screen.
      expect(throttle.next('Second', 1.0), isNull);
      throttle.reset();
      expect(throttle.next('Second', 1.0), 'Downloading Second · 100%');
    });

    test('a degenerate total never produces a nonsense percent', () {
      final throttle = DownloadNotificationThrottle();

      // 0-byte artifact: received / total is NaN or infinite.
      expect(throttle.next('Model', double.nan), 'Downloading Model · 0%');
      throttle.reset();
      expect(throttle.next('Model', double.infinity), 'Downloading Model · 0%');
      throttle.reset();
      expect(throttle.next('Model', -0.5), 'Downloading Model · 0%');
      throttle.reset();
      expect(throttle.next('Model', 1.4), 'Downloading Model · 100%');
    });
  });

  group('ModelPackageService.downloadLabel', () {
    final variant = ModelVariant(
      id: 'smollm2-360m-instruct-q8',
      modelId: 'smollm2-360m-instruct',
      format: 'gguf',
      quantization: 'Q8_0',
      compatibleBackends: const ['llama.cpp'],
      files: const <Artifact>[],
    );

    test('prefers the catalogue display name', () {
      expect(
        ModelPackageService.downloadLabel(variant, 'SmolLM2 360M Instruct'),
        'SmolLM2 360M Instruct',
      );
    });

    test('falls back to the model id when no name is available', () {
      expect(
        ModelPackageService.downloadLabel(variant, null),
        'smollm2-360m-instruct',
      );
      expect(
        ModelPackageService.downloadLabel(variant, '   '),
        'smollm2-360m-instruct',
      );
    });
  });

  group('foreground service lifecycle', () {
    test('starts once, then only updates', () {
      expect(
        PowerService.nextAction(
          running: false,
          startedBefore: false,
          systemStopped: false,
        ),
        ForegroundServiceAction.start,
      );
      expect(
        PowerService.nextAction(
          running: true,
          startedBefore: true,
          systemStopped: false,
        ),
        ForegroundServiceAction.update,
      );
    });

    test('a service that vanished after we started it is not restarted', () {
      // Android 15+ gives dataSync six hours in any 24, then calls
      // Service.onTimeout and takes the service away. Starting again only
      // raises ForegroundServiceStartNotAllowedException.
      expect(
        PowerService.nextAction(
          running: false,
          startedBefore: true,
          systemStopped: false,
        ),
        ForegroundServiceAction.giveUp,
      );
      // And once that is known, it stays known for the rest of the work.
      for (final running in const [true, false]) {
        expect(
          PowerService.nextAction(
            running: running,
            startedBefore: true,
            systemStopped: true,
          ),
          ForegroundServiceAction.giveUp,
          reason: 'systemStopped must win over running=$running',
        );
      }
    });

    test('the plugin is new enough to stop itself on timeout', () {
      final lock = File('pubspec.lock').readAsStringSync();
      final match = RegExp(
        r'flutter_foreground_task:[\s\S]{0,400}?version: "(\d+)\.(\d+)\.(\d+)"',
      ).firstMatch(lock);
      expect(
        match,
        isNotNull,
        reason: 'flutter_foreground_task must be locked',
      );

      // Before 9.0.0 the plugin overrode neither Service.onTimeout, so on
      // Android 15+ the system raised RemoteServiceException ("did not stop
      // within its timeout") instead of the service stopping cleanly.
      expect(
        int.parse(match!.group(1)!),
        greaterThanOrEqualTo(9),
        reason: 'the native onTimeout override arrived in 9.0.0',
      );
    });

    test('the task handler receives the timeout flag', () {
      final source = File('lib/services/power_service.dart').readAsStringSync();

      expect(
        source,
        contains('Future<void> onDestroy(DateTime timestamp, bool isTimeout)'),
      );
    });
  });

  group('foreground notification wiring', () {
    test('every download path reports progress to the notification', () {
      // startDownload alone leaves the text frozen for the whole download,
      // which is what shipped: the package path called startDownload and
      // stopDownload and nothing in between. (ModelDownloadService no longer
      // downloads; it only finds models from earlier versions.)
      for (final path in const [
        'lib/services/model_package_service.dart',
        'lib/services/whisper_model_manager.dart',
        'lib/services/speech_package_manager.dart',
      ]) {
        final source = File(path).readAsStringSync();
        expect(
          source,
          contains('PowerService.instance.startDownload('),
          reason: '$path should hold the service up while it downloads',
        );
        expect(
          source,
          contains('PowerService.instance.updateDownload('),
          reason: '$path must also move the notification as bytes arrive',
        );
      }
    });

    test('the service asks for POST_NOTIFICATIONS before it starts', () {
      final source = File('lib/services/power_service.dart').readAsStringSync();

      // Android 13+ keeps the service running without this permission but
      // shows its notification only in the Task Manager, never in the drawer —
      // so the user sees nothing at all.
      expect(
        source,
        contains('FlutterForegroundTask.requestNotificationPermission()'),
      );
      // The request has to precede startService, not follow it.
      expect(
        source,
        stringContainsInOrder([
          '_ensureNotificationPermission();',
          'FlutterForegroundTask.startService(',
        ]),
      );
    });
  });
}
