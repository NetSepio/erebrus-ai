import 'package:flutter/foundation.dart';

import '../connection_service.dart';
import 'path_selecting_client.dart';
import 'quantum_path.dart';
import 'quantum_policy_store.dart';

/// Where path decisions get their inputs. Tests replace the pieces.
abstract final class PathServices {
  static QuantumPolicyStore policy = QuantumPolicyStore();

  /// The VPN component's live state. Erebrus AI cannot read Erebrus VPN's
  /// tunnel today (a separate app), so this stays [VpnPathState.unavailable]
  /// until a bridge calls [setVpnState]. Listeners re-decide open requests.
  static final vpnChanges = ValueNotifier<VpnPathState>(
    VpnPathState.unavailable,
  );

  static VpnPathState Function() vpnState = () => vpnChanges.value;

  static void setVpnState(VpnPathState state) {
    if (vpnChanges.value == state) return;
    vpnChanges.value = state;
  }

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
