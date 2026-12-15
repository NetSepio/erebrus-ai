import 'dart:async';
import 'dart:io';

import 'package:erebrus_ai/services/connection_service.dart';
import 'package:erebrus_ai/services/reachability.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

void main() {
  final lan = Uri.parse('http://192.168.1.20:11434/v1/models');
  final cloud = Uri.parse('https://api.example.com/v1/models');

  group('reachFailureKind', () {
    test('a timeout or unreachable network is no answer', () {
      expect(
        reachFailureKind(TimeoutException('t', const Duration(seconds: 8))),
        ReachFailure.noAnswer,
      );
      expect(
        reachFailureKind(const SocketException('Network is unreachable')),
        ReachFailure.noAnswer,
      );
      expect(
        reachFailureKind(http.ClientException('No route to host')),
        ReachFailure.noAnswer,
      );
    });

    test('a refused connection is refused', () {
      expect(
        reachFailureKind(
          const SocketException(
            'Connection refused',
            osError: OSError('Connection refused', 111),
          ),
        ),
        ReachFailure.refused,
      );
      expect(
        reachFailureKind(http.ClientException('Connection refused')),
        ReachFailure.refused,
      );
    });

    test('anything else is other', () {
      expect(
        reachFailureKind(const FormatException('bad')),
        ReachFailure.other,
      );
      expect(
        reachFailureKind(const ConnectionException('x')),
        ReachFailure.other,
      );
    });
  });

  group('describeReachError', () {
    final timeout = TimeoutException('t', const Duration(seconds: 8));

    test('names the VPN when a LAN host does not answer behind one', () async {
      final text = await describeReachError(
        timeout,
        lan,
        vpnActive: () async => true,
      );
      expect(text, contains('192.168.1.20:11434'));
      expect(text, contains('VPN'));
      expect(text, contains('Allow LAN access'));
      expect(text, contains('Split tunneling'));
    });

    test('points at Wi-Fi and Listen on without a VPN', () async {
      final text = await describeReachError(
        timeout,
        lan,
        vpnActive: () async => false,
      );
      expect(text, isNot(contains('VPN')));
      expect(text, contains('same Wi-Fi'));
      expect(text, contains('Listen on'));
    });

    test('never blames a VPN for a public host', () async {
      var asked = false;
      final text = await describeReachError(
        timeout,
        cloud,
        vpnActive: () async => asked = true,
      );
      expect(asked, isFalse);
      expect(text, isNot(contains('VPN')));
    });

    test('a refused LAN host asks for Serve models', () async {
      final text = await describeReachError(
        http.ClientException('Connection refused'),
        lan,
        vpnActive: () async => true,
      );
      expect(text, contains('refused the connection'));
      expect(text, contains('Serve models'));
      expect(text, isNot(contains('VPN')));
    });

    test('keeps messages already written for the user', () async {
      final text = await describeReachError(
        const ConnectionException('This model is no longer shared.'),
        lan,
        vpnActive: () async => true,
      );
      expect(text, 'This model is no longer shared.');
    });
  });

  test('isLocalNetworkHost covers private, link-local and .local names', () {
    for (final host in [
      '192.168.1.20',
      '10.0.0.5',
      '172.20.1.1',
      '169.254.10.2',
      'fe80::1',
      '[fd00::2]',
      'studio.local',
      'Studio.local.',
    ]) {
      expect(isLocalNetworkHost(host), isTrue, reason: host);
    }
    for (final host in ['8.8.8.8', 'api.openai.com', '172.32.0.1']) {
      expect(isLocalNetworkHost(host), isFalse, reason: host);
    }
  });

  test('looksLikeVpnInterface needs a tunnel name and an IPv4 address', () {
    final tunnel = InternetAddress('172.19.0.1');
    final linkLocal6 = InternetAddress('fe80::1');
    expect(looksLikeVpnInterface('tun0', [tunnel]), isTrue);
    expect(looksLikeVpnInterface('utun4', [tunnel]), isTrue);
    expect(looksLikeVpnInterface('wg0', [tunnel]), isTrue);
    // Apple's system utun interfaces carry only IPv6 link-local addresses.
    expect(looksLikeVpnInterface('utun0', [linkLocal6]), isFalse);
    expect(
      looksLikeVpnInterface('wlan0', [InternetAddress('192.168.1.5')]),
      isFalse,
    );
  });
}
