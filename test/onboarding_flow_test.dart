import 'dart:convert';
import 'dart:io';

import 'package:erebrus_ai/app.dart';
import 'package:erebrus_ai/auth/wallet_auth_controller.dart';
import 'package:erebrus_ai/data/catalog_service.dart';
import 'package:erebrus_ai/data/model_catalog.dart';
import 'package:erebrus_ai/org/org_state.dart';
import 'package:erebrus_ai/screens/onboarding/onboarding_flow.dart';
import 'package:erebrus_ai/services/connection_service.dart';
import 'package:erebrus_ai/services/node_discovery_service.dart';
import 'package:erebrus_ai/state/app_state.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    Future<ByteData> read(String path) async =>
        ByteData.sublistView(File(path).readAsBytesSync());

    final grotesk = FontLoader('Space Grotesk')
      ..addFont(read('assets/fonts/SpaceGrotesk-Variable.ttf'));
    await grotesk.load();

    final mono = FontLoader('IBM Plex Mono')
      ..addFont(read('assets/fonts/IBMPlexMono-Regular.ttf'))
      ..addFont(read('assets/fonts/IBMPlexMono-Medium.ttf'))
      ..addFont(read('assets/fonts/IBMPlexMono-SemiBold.ttf'));
    await mono.load();

    CatalogService.setEntries(modelCatalog);
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({'onboarding_complete': false});
  });

  testWidgets(
    'OnboardingFlow renders initial slide and steps through stories',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);

      final auth = WalletAuthController();
      final orgState = OrgState(auth: auth);
      final appState = AppState(auth: auth, orgState: orgState);

      await tester.pumpWidget(
        AppScope(
          state: appState,
          child: const MaterialApp(home: Scaffold(body: OnboardingFlow())),
        ),
      );
      await tester.pumpAndSettle();

      // Slide 1
      expect(find.text('01 / PRIVATE AI'), findsOneWidget);
      expect(
        find.text('Your models. Your hardware. Your rules.'),
        findsOneWidget,
      );
      expect(find.text('Continue'), findsOneWidget);
      expect(find.text('SKIP'), findsOneWidget);

      // Advance to Slide 2
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();

      expect(find.text('02 / ONE NETWORK'), findsOneWidget);
      expect(find.text('Every device shares its models.'), findsOneWidget);

      // Advance to Slide 3
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();

      expect(find.text('03 / GUEST FIRST'), findsOneWidget);
      expect(find.text('No account. Unless you want one.'), findsOneWidget);
    },
  );

  testWidgets('OnboardingFlow skip jumps to model setup step', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    final auth = WalletAuthController();
    final orgState = OrgState(auth: auth);
    final appState = AppState(auth: auth, orgState: orgState);

    await tester.pumpWidget(
      AppScope(
        state: appState,
        child: const MaterialApp(home: Scaffold(body: OnboardingFlow())),
      ),
    );
    await tester.pumpAndSettle();

    // Tap SKIP on first slide
    await tester.tap(find.text('SKIP'));
    await tester.pumpAndSettle();

    // Should now be on the model setup slide
    expect(find.text('04 / MODEL SETUP'), findsOneWidget);
    expect(find.text('How do you want to use AI?'), findsOneWidget);

    await tester.tap(find.text('Run on this device'));
    await tester.pumpAndSettle();

    expect(find.text('Choose an on-device model'), findsOneWidget);
    expect(appState.onboarded, isFalse);
  });

  testWidgets('one tap selects an advertised model and completes setup', (
    tester,
  ) async {
    const model = DiscoveredNodeModel(id: 'smollm', name: 'SmolLM2');
    final discovery = NodeDiscoveryService.testing([
      const DiscoveredNode(
        id: 'mac',
        name: 'My Mac',
        host: '192.168.1.20',
        port: 11434,
        models: [model],
      ),
    ]);
    final auth = WalletAuthController();
    final orgState = OrgState(auth: auth);
    final app = AppState(auth: auth, orgState: orgState);
    addTearDown(discovery.dispose);
    addTearDown(app.dispose);

    await tester.pumpWidget(
      AppScope(
        state: app,
        child: MaterialApp(home: OnboardingFlow(discovery: discovery)),
      ),
    );
    await tester.tap(find.text('SKIP'));
    await tester.pumpAndSettle();

    expect(find.text('My Mac'), findsOneWidget);
    expect(find.text('SmolLM2'), findsOneWidget);
    await tester.tap(find.text('Use'));
    await tester.pumpAndSettle();

    expect(app.onboarded, isTrue);
    expect(app.selectedNetworkNodeId, 'mac');
    expect(app.selectedModelId, 'smollm');
    expect(app.defaultModelId, isEmpty);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('onboarding_complete'), isTrue);
    expect(prefs.getString('selected_network_node_id'), 'mac');
  });

  testWidgets('one model tap pairs with a fresh Mac and completes setup', (
    tester,
  ) async {
    FlutterSecureStorage.setMockInitialValues({});
    const first = DiscoveredNodeModel(id: 'small', name: 'SmolLM2');
    const second = DiscoveredNodeModel(id: 'larger', name: 'Qwen');
    final discovery = NodeDiscoveryService.testing([
      const DiscoveredNode(
        id: 'mac',
        name: 'My Mac',
        host: '192.168.1.20',
        port: 11434,
        accessToken: 'ere_lan_test',
        needsPairing: true,
        advertisedModels: [first, second],
      ),
    ]);
    final requests = <http.Request>[];
    final connections = ConnectionService(
      client: MockClient((request) async {
        requests.add(request);
        return http.Response(
          jsonEncode({
            'data': [
              {'id': first.id},
              {'id': second.id},
            ],
          }),
          200,
        );
      }),
    );
    final auth = WalletAuthController();
    final orgState = OrgState(auth: auth);
    final app = AppState(auth: auth, orgState: orgState);
    addTearDown(discovery.dispose);
    addTearDown(connections.dispose);
    addTearDown(app.dispose);

    await tester.pumpWidget(
      AppScope(
        state: app,
        child: MaterialApp(
          home: OnboardingFlow(discovery: discovery, connections: connections),
        ),
      ),
    );
    await tester.tap(find.text('SKIP'));
    await tester.pumpAndSettle();

    expect(find.text(first.name), findsOneWidget);
    expect(find.text(second.name), findsOneWidget);
    expect(requests, isEmpty);
    expect(connections.pairedHostKeys, isEmpty);

    await tester.tap(find.text(second.name));
    await tester.pumpAndSettle();

    expect(app.onboarded, isTrue);
    expect(app.defaultModelId, isEmpty);
    expect(app.selectedModelId, second.id);
    expect(app.selectedModel, second.name);
    expect(app.selectedNetworkNodeId, connections.connections.single.nodeId);
    expect(connections.pairedHostKeys, {'192.168.1.20:11434'});
    expect(connections.connections.single.modelIds, [second.id, first.id]);
    expect(requests.first.url.path, '/v1/models');
    expect(requests.first.headers['authorization'], 'Bearer ere_lan_test');
    expect(find.text('Connections'), findsNothing);
  });

  testWidgets('a failed pairing says why instead of a generic error', (
    tester,
  ) async {
    FlutterSecureStorage.setMockInitialValues({});
    const model = DiscoveredNodeModel(id: 'small', name: 'SmolLM2');
    final discovery = NodeDiscoveryService.testing([
      const DiscoveredNode(
        id: 'mac',
        name: 'My Mac',
        host: '192.168.1.20',
        port: 11434,
        accessToken: 'ere_lan_test',
        needsPairing: true,
        advertisedModels: [model],
      ),
    ]);
    final connections = ConnectionService(
      client: MockClient(
        (request) async => throw http.ClientException('Connection refused'),
      ),
    );
    final auth = WalletAuthController();
    final orgState = OrgState(auth: auth);
    final app = AppState(auth: auth, orgState: orgState);
    addTearDown(discovery.dispose);
    addTearDown(connections.dispose);
    addTearDown(app.dispose);

    await tester.pumpWidget(
      AppScope(
        state: app,
        child: MaterialApp(
          home: OnboardingFlow(discovery: discovery, connections: connections),
        ),
      ),
    );
    await tester.tap(find.text('SKIP'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(model.name));
    await tester.pumpAndSettle();

    expect(app.onboarded, isFalse);
    expect(connections.connections, isEmpty);
    expect(
      find.textContaining('192.168.1.20:11434 refused the connection'),
      findsOneWidget,
    );
    expect(find.textContaining('Could not pair'), findsNothing);
  });

  testWidgets('shows an unpaired device and prefills its connection', (
    tester,
  ) async {
    final discovery = NodeDiscoveryService.testing([
      const DiscoveredNode(
        id: 'mac',
        name: 'My Mac',
        host: '192.168.1.20',
        port: 11434,
        needsPairing: true,
      ),
    ]);
    final auth = WalletAuthController();
    final orgState = OrgState(auth: auth);
    final app = AppState(auth: auth, orgState: orgState);
    addTearDown(discovery.dispose);
    addTearDown(app.dispose);

    await tester.pumpWidget(
      AppScope(
        state: app,
        child: MaterialApp(home: OnboardingFlow(discovery: discovery)),
      ),
    );
    await tester.tap(find.text('SKIP'));
    await tester.pumpAndSettle();

    expect(find.text('My Mac'), findsOneWidget);
    expect(find.text('Pair to see the models on this device.'), findsOneWidget);
    expect(find.textContaining('No models found'), findsNothing);
    await tester.tap(find.text('Pair'));
    await tester.pumpAndSettle();

    expect(find.text('http://192.168.1.20:11434/v1'), findsOneWidget);
    expect(app.onboarded, isFalse);
  });

  testWidgets('Skip for now opens Chat and survives an app restart', (
    tester,
  ) async {
    final auth = WalletAuthController();
    final orgState = OrgState(auth: auth);
    final app = ErebrusApp(auth: auth, orgState: orgState);

    await tester.pumpWidget(app);
    await tester.pumpAndSettle();
    await tester.tap(find.text('SKIP'));
    await tester.pumpAndSettle();
    final skip = find.text('Skip for now');
    await tester.ensureVisible(skip);
    await tester.tap(skip);
    await tester.pumpAndSettle();

    expect(find.byType(OnboardingFlow), findsNothing);
    expect(find.text('Select model'), findsWidgets);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(app);
    await tester.pumpAndSettle();

    expect(find.byType(OnboardingFlow), findsNothing);
    expect(find.text('Select model'), findsWidgets);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
