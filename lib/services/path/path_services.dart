import '../connection_service.dart';
import 'path_selecting_client.dart';
import 'quantum_path.dart';
import 'quantum_policy_store.dart';

/// Where path decisions get their inputs. Tests replace the pieces.
abstract final class PathServices {
  static QuantumPolicyStore policy = QuantumPolicyStore();

  /// The VPN component's live state. Erebrus AI cannot read Erebrus VPN's
  /// tunnel today (a separate app), so no tunnel is ever assumed.
  static VpnPathState Function() vpnState = () => VpnPathState.unavailable;

  /// Hosts the user paired: every enabled saved connection. A discovered
  /// mDNS node becomes paired when the user adds it as a connection.
  static Set<String> Function() pairedHosts = () =>
      ConnectionService.instance.pairedHostKeys;

  static PathContext context({Set<String> alsoPaired = const {}}) =>
      PathContext(
        policy: policy.policy,
        policyStale: policy.stale,
        vpn: vpnState(),
        pairedHosts: {...pairedHosts(), ...alsoPaired},
      );
}
