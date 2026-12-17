import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'app.dart';
import 'data/catalog_service.dart';
import 'auth/deep_link_handler.dart';
import 'auth/runtime_config.dart';
import 'auth/session_mutex.dart';
import 'auth/wallet_auth_controller.dart';
import 'org/org_state.dart';
import 'platform/desktop_shell.dart';
import 'platform/platform_capabilities.dart';
import 'services/chat_service.dart';
import 'services/backend_probe_service.dart';
import 'services/model_download_service.dart';
import 'services/imported_model_service.dart';
import 'services/model_package_service.dart';
import 'services/node_discovery_service.dart';
import 'services/storage_service.dart';
import 'services/transcription_session_repository.dart';
import 'services/tools/web_tools.dart';
import 'services/voice_preferences.dart';
import 'services/connection_service.dart';
import 'services/persona_service.dart';
import 'services/power_service.dart';
import 'services/network_inference_service.dart';
import 'services/path/path_services.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  SessionMutex.initialize();
  await RuntimeConfig.load();

  // Keep downloads / serving alive in the background and the screen on.
  PowerService.instance.initialize();

  // Chats and other private data moved out of the folders the Files app
  // and other apps can see. Runs every launch; a finished move is a no-op.
  try {
    await StorageService.instance.migratePrivateData();
  } on Object catch (error) {
    debugPrint('[Storage] private data migration failed: $error');
  }

  // Re-hydrate chats and personas so the first screens have data.
  await ChatService.instance.load();
  await PersonaService.instance.load();

  // Restore the user-selected models directory (with macOS security-scoped
  // bookmark) before scanning for downloaded models.
  await StorageService.instance.loadCustomModelsDirectory();
  await ModelPackageService.instance.loadIndex();
  await ImportedModelService.instance.load();
  await TranscriptionSessionRepository.instance.load();
  await VoicePreferences.instance.load();

  // Erebrus Quantum (docs/PQ_PLAN.md A1): enforce the cached workspace policy
  // from the first request (ConnectionService.load() refreshes model lists),
  // and re-decide open model connections when it changes or the paired set
  // changes.
  await PathServices.policy.load();
  for (final revalidate in [
    NetworkInferenceService.instance.revalidatePaths,
    ConnectionService.instance.revalidatePaths,
  ]) {
    PathServices.policy.addListener(revalidate);
    ConnectionService.instance.addListener(revalidate);
    PathServices.vpnChanges.addListener(revalidate);
  }
  await ConnectionService.instance.load();
  // A node refused as NOT_PAIRED lists its models once it is paired.
  NodeDiscoveryService.instance.pairedHostsChanged();
  ConnectionService.instance.addListener(
    NodeDiscoveryService.instance.pairedHostsChanged,
  );
  await WebTools.instance.load();

  final auth = WalletAuthController();
  final orgState = OrgState(auth: auth);
  await auth.initialize();
  DeepLinkHandler.bind(auth);
  DeepLinkHandler.initListener();
  DeepLinkHandler.checkInitialLink();

  final app = ErebrusApp(auth: auth, orgState: orgState);
  runApp(PlatformCapabilities.supportsTray ? DesktopShell(child: app) : app);

  // Scan existing downloads and start LAN discovery after the first frame
  // so heavy file/network work does not block the initial UI paint.
  WidgetsBinding.instance.addPostFrameCallback((_) {
    unawaited(BackendProbeService.instance.probe());
    // Refresh checksum-bearing asset metadata in the background. The
    // UI offers verified updates; large model files are never downloaded
    // silently on a metered or battery-constrained device.
    unawaited(CatalogService.fetch());
    unawaited(ModelDownloadService.instance.scanDownloads());
    unawaited(NodeDiscoveryService.instance.start());
  });
}
