import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'local_server_service.dart';

/// Handles keeping the device awake and running a foreground service while
/// Erebrus AI is downloading models or serving on the local network.
///
/// On Android this starts a `dataSync` foreground service so work continues
/// when the app is backgrounded. iOS uses only the wake lock while the app is
/// foregrounded; it does not schedule plugin background tasks.
class PowerService {
  PowerService._();
  static final PowerService instance = PowerService._();

  int _activeDownloads = 0;
  bool _serving = false;
  bool _initialized = false;
  bool _notificationPermissionRequested = false;
  bool _serviceStarted = false;
  bool _systemStoppedService = false;

  final DownloadNotificationThrottle _downloadText =
      DownloadNotificationThrottle();

  /// Serialises notification updates so two progress callbacks never run a
  /// platform-channel round trip at the same time.
  Future<void>? _pendingUpdate;

  bool get isBusy => _activeDownloads > 0 || _serving;

  bool get _inTest => Platform.environment.containsKey('FLUTTER_TEST');
  bool get _supportsForegroundTask =>
      !kIsWeb && supportsForegroundTaskPlatform(Platform.operatingSystem);

  @visibleForTesting
  static bool supportsForegroundTaskPlatform(String operatingSystem) =>
      operatingSystem == 'android';

  /// What to do when the notification text needs to change.
  ///
  /// The third case is the one that matters on Android 15 and newer: the
  /// system allows an app's dataSync services six hours in any 24, then calls
  /// Service.onTimeout and takes the service away. Finding the service gone
  /// after we started it — while a download or the node is still going — is
  /// that budget running out. Starting again would only throw
  /// ForegroundServiceStartNotAllowedException, once per percent.
  @visibleForTesting
  static ForegroundServiceAction nextAction({
    required bool running,
    required bool startedBefore,
    required bool systemStopped,
  }) {
    if (systemStopped) return ForegroundServiceAction.giveUp;
    if (running) return ForegroundServiceAction.update;
    if (startedBefore) return ForegroundServiceAction.giveUp;
    return ForegroundServiceAction.start;
  }

  /// Initialize foreground-task options. Call once before UI paints.
  void initialize() {
    if (_initialized || _inTest) return;
    if (!_supportsForegroundTask) {
      _initialized = true;
      return;
    }
    try {
      FlutterForegroundTask.init(
        androidNotificationOptions: AndroidNotificationOptions(
          channelId: 'erebrus_foreground',
          channelName: 'Erebrus AI background work',
          channelDescription: 'Keeps model downloads and the local node alive',
          channelImportance: NotificationChannelImportance.LOW,
          priority: NotificationPriority.LOW,
          onlyAlertOnce: true,
          showBadge: false,
        ),
        iosNotificationOptions: const IOSNotificationOptions(
          showNotification: true,
          playSound: false,
        ),
        foregroundTaskOptions: ForegroundTaskOptions(
          eventAction: ForegroundTaskEventAction.nothing(),
          allowWakeLock: true,
        ),
      );
      _initialized = true;
    } on MissingPluginException catch (e) {
      debugPrint('[Power] foreground task plugin not registered: $e');
    } catch (e) {
      debugPrint('[Power] could not initialize foreground task: $e');
    }
  }

  /// Call when a model download starts.
  Future<void> startDownload(String label) async {
    _activeDownloads++;
    if (kIsWeb || _inTest) return;
    try {
      await WakelockPlus.enable();
    } on Object catch (error) {
      debugPrint('[Power] could not enable wake lock: $error');
    }
    _downloadText.reset();
    await _emitDownload(label, 0.0);
  }

  /// Update the foreground notification with the current download label.
  ///
  /// Safe to call from a per-chunk progress callback: repeats that would not
  /// change the visible text are dropped before any platform call is made.
  Future<void> updateDownload(String label, double progress) =>
      _emitDownload(label, progress);

  Future<void> _emitDownload(String label, double progress) {
    final text = _downloadText.next(label, progress);
    if (text == null) return Future<void>.value();
    final next = (_pendingUpdate ?? Future<void>.value())
        .then((_) => _updateOrStart(text))
        .catchError((Object error) {
          debugPrint('[Power] notification update failed: $error');
        });
    _pendingUpdate = next;
    return next;
  }

  /// Call when a model download finishes or fails.
  Future<void> stopDownload() async {
    if (_activeDownloads > 0) _activeDownloads--;
    if (kIsWeb || _inTest) return;
    if (_activeDownloads > 0) return;
    if (!_serving) {
      await _stop();
      try {
        await WakelockPlus.disable();
      } on Object catch (error) {
        debugPrint('[Power] could not disable wake lock: $error');
      }
    } else {
      await _updateOrStart(LocalServerService.instance.servingLabel);
    }
  }

  /// Call when the local node serving state changes.
  Future<void> setServing(bool serving, {String? label}) async {
    _serving = serving;
    if (serving) {
      try {
        await WakelockPlus.enable();
      } on Object catch (error) {
        debugPrint('[Power] could not enable wake lock: $error');
      }
      await _updateOrStart(label ?? LocalServerService.instance.servingLabel);
    } else if (_activeDownloads == 0) {
      await _stop();
      try {
        await WakelockPlus.disable();
      } on Object catch (error) {
        debugPrint('[Power] could not disable wake lock: $error');
      }
    }
  }

  Future<void> _updateOrStart(String text) async {
    if (!_supportsForegroundTask || _inTest) return;
    try {
      final action = nextAction(
        running: await FlutterForegroundTask.isRunningService,
        startedBefore: _serviceStarted,
        systemStopped: _systemStoppedService,
      );
      if (action == ForegroundServiceAction.giveUp) {
        if (!_systemStoppedService) {
          _systemStoppedService = true;
          debugPrint(
            '[Power] the system stopped the foreground service while work was '
            'still in progress; leaving it stopped. On Android 15+ this is the '
            'dataSync budget (6 hours in 24) running out.',
          );
        }
        return;
      }
      if (action == ForegroundServiceAction.update) {
        await FlutterForegroundTask.updateService(
          notificationTitle: 'Erebrus AI',
          notificationText: text,
        );
      } else {
        await _ensureNotificationPermission();
        await FlutterForegroundTask.startService(
          notificationTitle: 'Erebrus AI',
          notificationText: text,
          callback: _foregroundTaskCallback,
        );
      }
      _serviceStarted = true;
    } on MissingPluginException catch (e) {
      debugPrint('[Power] foreground task plugin missing: $e');
    } catch (e) {
      debugPrint('[Power] foreground task error: $e');
    }
  }

  /// Ask for POST_NOTIFICATIONS before the first start.
  ///
  /// From Android 13 this is a runtime permission, and without it the system
  /// keeps a foreground service running but shows its notification only in the
  /// Task Manager, never in the notification drawer. Both callers reach this
  /// from a direct tap, which is where Android wants the prompt raised.
  Future<void> _ensureNotificationPermission() async {
    if (_notificationPermissionRequested) return;
    _notificationPermissionRequested = true;
    try {
      final status = await FlutterForegroundTask.checkNotificationPermission();
      if (status != NotificationPermission.granted) {
        await FlutterForegroundTask.requestNotificationPermission();
      }
    } on MissingPluginException catch (e) {
      debugPrint('[Power] notification permission plugin missing: $e');
    } catch (e) {
      debugPrint('[Power] could not request notification permission: $e');
    }
  }

  Future<void> _stop() async {
    _downloadText.reset();
    _serviceStarted = false;
    // The Android timer resets when the user brings the app forward, and the
    // next start can only come from a tap, so clear this with the work.
    _systemStoppedService = false;
    if (!_supportsForegroundTask || _inTest) return;
    try {
      final running = await FlutterForegroundTask.isRunningService;
      if (running) {
        await FlutterForegroundTask.stopService();
      }
    } on MissingPluginException catch (e) {
      debugPrint('[Power] foreground task plugin missing: $e');
    } catch (e) {
      debugPrint('[Power] foreground task stop error: $e');
    }
  }
}

/// What [PowerService] should do with the foreground service next.
enum ForegroundServiceAction {
  /// The service is up; redraw its notification.
  update,

  /// Nothing is running yet; start it.
  start,

  /// The system took the service away. Do not start it again.
  giveUp,
}

/// Builds the foreground-notification line for a download and drops repeats.
///
/// Progress callbacks fire once per network chunk — many times a second on a
/// fast connection — while the notification only ever shows a whole percent.
/// Without this, each chunk would cost a platform-channel round trip to redraw
/// a notification that already says the same thing.
class DownloadNotificationThrottle {
  String? _current;

  /// The text to display, or `null` when the notification already shows it.
  String? next(String label, double progress) {
    final raw = progress.isFinite ? (progress * 100).round() : 0;
    final percent = raw < 0
        ? 0
        : raw > 100
        ? 100
        : raw;
    final text = 'Downloading $label · $percent%';
    if (text == _current) return null;
    _current = text;
    return text;
  }

  /// Forget the last text, so the next call emits even if it matches.
  void reset() => _current = null;
}

class _ErebrusTaskHandler extends TaskHandler {
  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {}

  @override
  void onRepeatEvent(DateTime timestamp) {}

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {
    if (isTimeout) {
      // Android stopped the service because the app's dataSync budget ran out.
      // This runs in the background isolate and cannot reach PowerService; the
      // main isolate notices on its next update and stops restarting.
      debugPrint('[Power] foreground service timed out and was stopped.');
    }
  }
}

@pragma('vm:entry-point')
void _foregroundTaskCallback() {
  FlutterForegroundTask.setTaskHandler(_ErebrusTaskHandler());
}
