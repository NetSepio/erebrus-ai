// Erebrus Quantum, AI side (docs/PQ_PLAN.md A1). Pure decision logic: no I/O.
//
// selectPath decides, for the address that is about to be dialled, which of
// the contract's paths (C4) a model request would take and whether workspace
// policy (C3) allows it. PathSelectingClient calls it before every
// connection. Labels and reason codes are the only strings shown in the UI,
// logs and agent metadata.

import 'dart:io';

/// Path label (C4).
enum InferencePath {
  pqTunnel('pq_tunnel'),
  tunnel('tunnel'),
  publicTls('public_tls'),
  localPlaintext('local_plaintext'),
  blocked('blocked');

  const InferencePath(this.wire);

  /// The contract string.
  final String wire;
}

/// Reason codes (C5) a path decision can carry.
abstract final class PathReason {
  static const pqUnavailable = 'PQ_UNAVAILABLE';
  static const localPlaintextDisabled = 'LOCAL_PLAINTEXT_DISABLED';
  static const notPaired = 'NOT_PAIRED';
  static const insecureTransport = 'INSECURE_TRANSPORT';
  static const policyStale = 'POLICY_STALE';
}

/// Workspace quantum policy (C3), as the gateway returns it in the profile
/// (`quantum_policy`: the strictest across the caller's workspaces).
class QuantumPolicy {
  const QuantumPolicy({
    required this.policyVersion,
    required this.quantumMode,
    required this.requireSealedDrop,
    required this.allowLocalPlaintext,
  });

  /// What applies when the gateway has never sent a policy.
  static const defaults = QuantumPolicy(
    policyVersion: 0,
    quantumMode: 'preferred',
    requireSealedDrop: false,
    allowLocalPlaintext: true,
  );

  final int policyVersion;

  /// `preferred` or `required`.
  final String quantumMode;
  final bool requireSealedDrop;
  final bool allowLocalPlaintext;

  bool get isRequired => quantumMode != 'preferred';

  /// Parses the contract object. An unknown mode reads as `required`, and a
  /// missing flag as its stricter value: a client that cannot understand a
  /// policy must not enforce a weaker one.
  factory QuantumPolicy.fromJson(Map<String, dynamic> j) {
    final mode = (j['quantum_mode'] ?? '').toString();
    return QuantumPolicy(
      policyVersion: (j['policy_version'] as num?)?.toInt() ?? 0,
      quantumMode: mode == 'preferred' ? 'preferred' : 'required',
      requireSealedDrop: j['require_sealed_drop'] != false,
      allowLocalPlaintext: j['allow_local_plaintext'] == true,
    );
  }

  /// The policy in a profile response, or null when the gateway predates it.
  static QuantumPolicy? fromProfileJson(Map<String, dynamic> profile) {
    final p = profile['quantum_policy'];
    if (p is! Map) return null;
    return QuantumPolicy.fromJson(p.cast<String, dynamic>());
  }

  Map<String, dynamic> toJson() => {
    'policy_version': policyVersion,
    'quantum_mode': quantumMode,
    'require_sealed_drop': requireSealedDrop,
    'allow_local_plaintext': allowLocalPlaintext,
  };

  @override
  bool operator ==(Object other) =>
      other is QuantumPolicy &&
      other.policyVersion == policyVersion &&
      other.quantumMode == quantumMode &&
      other.requireSealedDrop == requireSealedDrop &&
      other.allowLocalPlaintext == allowLocalPlaintext;

  @override
  int get hashCode => Object.hash(
    policyVersion,
    quantumMode,
    requireSealedDrop,
    allowLocalPlaintext,
  );
}

/// An IP prefix such as `10.8.0.0/24` or `fd00::/64`.
class IpSubnet {
  IpSubnet(InternetAddress network, this.prefixLength)
    : _network = network.rawAddress {
    if (prefixLength < 0 || prefixLength > _network.length * 8) {
      throw ArgumentError.value(prefixLength, 'prefixLength');
    }
  }

  /// Parses `address/prefix`. Returns null when malformed.
  static IpSubnet? tryParse(String cidr) {
    final slash = cidr.indexOf('/');
    if (slash < 0) return null;
    final address = InternetAddress.tryParse(cidr.substring(0, slash).trim());
    final prefix = int.tryParse(cidr.substring(slash + 1).trim());
    if (address == null || prefix == null) return null;
    if (prefix < 0 || prefix > address.rawAddress.length * 8) return null;
    return IpSubnet(address, prefix);
  }

  final List<int> _network;
  final int prefixLength;

  bool contains(InternetAddress address) {
    final raw = unmapIPv4(address).rawAddress;
    if (raw.length != _network.length) return false;
    var bits = prefixLength;
    for (var i = 0; i < raw.length && bits > 0; i++) {
      final take = bits >= 8 ? 8 : bits;
      final mask = (0xff << (8 - take)) & 0xff;
      if ((raw[i] & mask) != (_network[i] & mask)) return false;
      bits -= take;
    }
    return true;
  }
}

/// The VPN component's live state (A1): its C4 label and the subnets routed
/// through the tunnel. Erebrus AI is a separate app from Erebrus VPN and has
/// no way to read it today, so production passes [unavailable]: tunnel paths
/// are never chosen, and `required` blocks every remote request.
class VpnPathState {
  const VpnPathState({required this.label, this.subnets = const []});

  /// No tunnel is known to be up.
  static const unavailable = VpnPathState(label: null);

  /// `pq_psk`, `classical` or `blocked`; null when no tunnel is up.
  final String? label;
  final List<IpSubnet> subnets;

  bool routes(InternetAddress address) =>
      (label == 'pq_psk' || label == 'classical') &&
      subnets.any((subnet) => subnet.contains(address));
}

/// The outcome of one path decision.
class PathDecision {
  const PathDecision({
    required this.path,
    required this.allowed,
    required this.reason,
    required this.policyVersion,
    this.policyStale = false,
  });

  final InferencePath path;
  final bool allowed;

  /// A C5 code when blocked, otherwise null.
  final String? reason;
  final int policyVersion;

  /// The policy that decided this could not be refreshed.
  final bool policyStale;

  PathDecision withStale(bool stale) => PathDecision(
    path: path,
    allowed: allowed,
    reason: reason,
    policyVersion: policyVersion,
    policyStale: stale,
  );

  /// Agent-readable status (A3). `reason` is the block code, or
  /// POLICY_STALE when the request was allowed under a cached policy.
  Map<String, Object?> toStatusJson() => {
    'path': path.wire,
    'policy_satisfied': allowed,
    'reason': reason ?? (policyStale ? PathReason.policyStale : null),
    'policy_version': policyVersion,
  };

  @override
  String toString() =>
      allowed ? path.wire : '${path.wire} (${reason ?? 'blocked'})';
}

/// `host:port` as pairing records it: lowercase host, no trailing dot, the
/// scheme's default port when none is given.
String pairingKey(String host, int port) {
  var h = host.trim().toLowerCase();
  if (h.endsWith('.')) h = h.substring(0, h.length - 1);
  return '$h:$port';
}

int effectivePort(Uri uri) =>
    uri.hasPort ? uri.port : (uri.scheme.toLowerCase() == 'https' ? 443 : 80);

/// `::ffff:a.b.c.d` as `a.b.c.d`; any other address unchanged.
InternetAddress unmapIPv4(InternetAddress address) {
  final raw = address.rawAddress;
  if (raw.length != 16) return address;
  for (var i = 0; i < 10; i++) {
    if (raw[i] != 0) return address;
  }
  if (raw[10] != 0xff || raw[11] != 0xff) return address;
  return InternetAddress.fromRawAddress(raw.sublist(12));
}

/// Loopback, or the unspecified address (which connects to this machine).
bool isThisDevice(InternetAddress address) {
  final a = unmapIPv4(address);
  if (a.isLoopback) return true;
  return a.rawAddress.every((b) => b == 0);
}

/// A private, link-local, shared (CGNAT) or unique-local address. Used only
/// to refuse plaintext to public addresses and to pick between NOT_PAIRED
/// and INSECURE_TRANSPORT. It never authorises a host: pairing does.
bool isNonPublicAddress(InternetAddress address) {
  final a = unmapIPv4(address);
  final r = a.rawAddress;
  if (r.length == 4) {
    return r[0] == 10 ||
        (r[0] == 172 && r[1] >= 16 && r[1] <= 31) ||
        (r[0] == 192 && r[1] == 168) ||
        (r[0] == 169 && r[1] == 254) ||
        (r[0] == 100 && r[1] >= 64 && r[1] <= 127);
  }
  return (r[0] & 0xfe) == 0xfc || (r[0] == 0xfe && (r[1] & 0xc0) == 0x80);
}

/// The refusals of [selectPath] that do not depend on the address: a scheme
/// other than http or https, and a redirect from https to http. Null when the
/// address decides. The client checks this before resolving a host name, so
/// a refused name is never looked up.
PathDecision? refuseWithoutAddress({
  required Uri destination,
  required QuantumPolicy policy,
  bool downgraded = false,
}) {
  final scheme = destination.scheme.toLowerCase();
  // A redirect from https to http is never followed, even to this device.
  if ((scheme != 'http' && scheme != 'https') || downgraded) {
    return PathDecision(
      path: InferencePath.blocked,
      allowed: false,
      reason: PathReason.insecureTransport,
      policyVersion: policy.policyVersion,
    );
  }
  return null;
}

/// Decides the path for one connection (A1).
///
/// [address] is the address that will actually be dialled for
/// [destination]; the caller dials exactly that address. [downgraded] is true
/// when this request follows a redirect from https to http.
///
/// HTTPS to a non-loopback address outside the tunnel is `public_tls`,
/// whether or not the host is on the LAN: pairing governs plaintext only.
PathDecision selectPath({
  required Uri destination,
  required InternetAddress address,
  required QuantumPolicy policy,
  required VpnPathState vpn,
  required Set<String> pairedHosts,
  bool downgraded = false,
}) {
  final version = policy.policyVersion;
  PathDecision allow(InferencePath path) => PathDecision(
    path: path,
    allowed: true,
    reason: null,
    policyVersion: version,
  );
  PathDecision block(String reason) => PathDecision(
    path: InferencePath.blocked,
    allowed: false,
    reason: reason,
    policyVersion: version,
  );
  // A remote path keeps its label under `required`; the policy refuses it
  // (A1: `tunnel` or `public_tls`, PQ_UNAVAILABLE when required).
  PathDecision remote(InferencePath path) => policy.isRequired
      ? PathDecision(
          path: path,
          allowed: false,
          reason: PathReason.pqUnavailable,
          policyVersion: version,
        )
      : allow(path);

  final early = refuseWithoutAddress(
    destination: destination,
    policy: policy,
    downgraded: downgraded,
  );
  if (early != null) return early;
  final scheme = destination.scheme.toLowerCase();

  if (isThisDevice(address)) return allow(InferencePath.localPlaintext);

  // Plain HTTP to a public address is refused whatever routes it. A full
  // tunnel (0.0.0.0/0, ::/0) routes every address, and past the node that
  // request travels in the clear.
  if (scheme == 'http' && !isNonPublicAddress(address)) {
    return block(PathReason.insecureTransport);
  }

  if (vpn.routes(address)) {
    return vpn.label == 'pq_psk'
        ? allow(InferencePath.pqTunnel)
        : remote(InferencePath.tunnel);
  }

  if (scheme == 'https') return remote(InferencePath.publicTls);

  // Plain HTTP beyond this device: only to a paired host on a non-public
  // address (a paired name that now resolves to a public address is not
  // local any more).
  final local = isNonPublicAddress(address);
  final paired = pairedHosts.contains(
    pairingKey(destination.host, effectivePort(destination)),
  );
  if (paired && local) {
    return policy.allowLocalPlaintext
        ? allow(InferencePath.localPlaintext)
        : block(PathReason.localPlaintextDisabled);
  }
  if (local) return block(PathReason.notPaired);
  return block(PathReason.insecureTransport);
}
