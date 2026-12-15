import '../services/connection_service.dart';
import '../services/node_discovery_service.dart';
import '../services/reachability.dart';
import 'app_state.dart';

/// Uses [model] shared by a discovered [node]. A node that already lists its
/// models is selected directly. One that needs pairing is paired first: the
/// connection is saved with every model the node shares.
Future<void> useNearbyModel(
  AppState app,
  DiscoveredNode node,
  DiscoveredNodeModel model, {
  ConnectionService? connections,
}) async {
  if (!node.needsPairing) {
    app.selectNetworkModel(node, model);
    return;
  }
  final connection = await (connections ?? ConnectionService.instance)
      .pairDiscoveredModel(node, model);
  await app.selectConnectionModel(connection, model.id, modelName: model.name);
}

/// The message to show when pairing with [node] failed.
Future<String> nearbyPairingError(Object error, DiscoveredNode node) =>
    describeReachError(error, node.modelListUri);

/// The models a discovered node offers: the ones it listed, or, before it is
/// paired, the names it advertises over mDNS.
List<DiscoveredNodeModel> nearbyModelChoices(DiscoveredNode node) =>
    node.models.isNotEmpty
    ? node.models
    : node.needsPairing && node.accessToken.isNotEmpty
    ? node.advertisedModels
    : const [];
