import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'connection_service.dart';
import 'path/path_selecting_client.dart';
import 'path/quantum_path.dart';

/// Explains why a model server could not be reached, in words a user can act
/// on. Network errors to a local-network host name what usually causes them
/// (another network, Listen on, a VPN). A VPN is named only when one is up.
Future<String> describeReachError(
  Object error,
  Uri url, {
  Future<bool> Function()? vpnActive,
}) async {
  final kind = reachFailureKind(error);
  if (kind == ReachFailure.other) return reachErrorText(error, url);
  // Only a host that never answered can be one a VPN tunnel swallowed.
  final vpn =
      kind == ReachFailure.noAnswer &&
      isLocalNetworkHost(url.host) &&
      await (vpnActive ?? vpnInterfaceActive)();
  return reachErrorText(error, url, behindVpn: vpn);
}

/// How a request failed to reach its server.
enum ReachFailure {
  /// No answer: a timeout, no route, or the network is unreachable.
  noAnswer,

  /// The host answered but nothing listens on the port.
  refused,

  /// Anything else: an HTTP error, a refused path, a bad reply.
  other,
}

ReachFailure reachFailureKind(Object error) {
  if (error is TimeoutException) return ReachFailure.noAnswer;
  final text = error is http.ClientException || error is SocketException
      ? error.toString().toLowerCase()
      : '';
  if (text.isEmpty) return ReachFailure.other;
  if (text.contains('refused') ||
      text.contains('errno = 61') ||
      text.contains('errno = 111')) {
    return ReachFailure.refused;
  }
  return ReachFailure.noAnswer;
}

/// The message for [error] reaching [url]. [behindVpn] adds what to change
/// in a VPN that sends local-network traffic through its tunnel.
String reachErrorText(Object error, Uri url, {bool behindVpn = false}) {
  if (error is PathBlockedException) return error.message;
  if (error is ConnectionException) return error.message;
  final where = url.hasPort ? '${url.host}:${url.port}' : url.host;
  final local = isLocalNetworkHost(url.host);
  switch (reachFailureKind(error)) {
    case ReachFailure.noAnswer:
      if (behindVpn) {
        return 'No answer from $where. A VPN is on and may be sending local '
            'network traffic through its tunnel. In Erebrus VPN 1.1.1 or '
            'later, turn on Settings → Allow LAN access and reconnect. On an '
            'older version, add Erebrus AI under Split tunneling → Bypass, or '
            'turn the VPN off.';
      }
      return local
          ? 'No answer from $where. Check that both devices are on the same '
                'Wi-Fi, and that the other device has Serve models on with '
                'Listen on set to that network.'
          : 'No answer from $where. Check the address and that the server is '
                'running.';
    case ReachFailure.refused:
      return local
          ? '$where refused the connection. On that device, turn on Serve '
                'models and set Listen on to a network.'
          : '$where refused the connection. Check the address and port.';
    case ReachFailure.other:
      return 'Could not reach $where: $error';
  }
}

/// A host that is a private, link-local or `.local` address: one a VPN with
/// a full tunnel would capture, and one on the user's own network.
bool isLocalNetworkHost(String host) {
  var h = host.trim().toLowerCase();
  if (h.startsWith('[') && h.endsWith(']')) h = h.substring(1, h.length - 1);
  if (h.endsWith('.')) h = h.substring(0, h.length - 1);
  if (h.endsWith('.local')) return true;
  final address = InternetAddress.tryParse(h);
  return address != null && isNonPublicAddress(address);
}

/// Whether a VPN tunnel interface with an IPv4 address is up. Android names
/// it `tun*`; Apple platforms `utun*` (system `utun`s carry only IPv6
/// link-local addresses); Linux `tun*`, `wg*` or `ppp*`.
Future<bool> vpnInterfaceActive() async {
  if (kIsWeb) return false;
  try {
    final interfaces = await NetworkInterface.list(
      includeLoopback: false,
      includeLinkLocal: false,
      type: InternetAddressType.IPv4,
    );
    return interfaces.any((i) => looksLikeVpnInterface(i.name, i.addresses));
  } on Object catch (error) {
    debugPrint('[Reachability] interface lookup failed: $error');
    return false;
  }
}

@visibleForTesting
bool looksLikeVpnInterface(String name, List<InternetAddress> addresses) {
  final n = name.toLowerCase();
  final tunnel =
      const ['tun', 'utun', 'wg', 'ppp', 'ipsec'].any(n.startsWith) ||
      n.contains('wireguard') ||
      n.contains('erebrus');
  return tunnel &&
      addresses.any(
        (a) =>
            a.type == InternetAddressType.IPv4 &&
            !a.isLoopback &&
            !a.isLinkLocal,
      );
}
