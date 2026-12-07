import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:erebrus_ai/data/model_connection.dart';
import 'package:erebrus_ai/services/connection_service.dart';
import 'package:erebrus_ai/services/local_server_service.dart';
import 'package:erebrus_ai/services/network_inference_service.dart';
import 'package:erebrus_ai/services/node_discovery_service.dart';
import 'package:erebrus_ai/services/path/path_selecting_client.dart';
import 'package:erebrus_ai/services/path/path_services.dart';
import 'package:erebrus_ai/services/path/quantum_path.dart';
import 'package:erebrus_ai/services/path/quantum_policy_store.dart';
import 'package:erebrus_ai/services/tools/agent_tools.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

// Erebrus Quantum, AI side: docs/PQ_PLAN.md A1–A3.

const _preferred = QuantumPolicy.defaults;
const _required = QuantumPolicy(
  policyVersion: 3,
  quantumMode: 'required',
  requireSealedDrop: true,
  allowLocalPlaintext: true,
);
const _noLocalPlaintext = QuantumPolicy(
  policyVersion: 4,
  quantumMode: 'preferred',
  requireSealedDrop: false,
  allowLocalPlaintext: false,
);

InternetAddress _ip(String s) => InternetAddress(s);

VpnPathState _vpn(String label, List<String> cidrs) => VpnPathState(
  label: label,
  subnets: [for (final c in cidrs) IpSubnet.tryParse(c)!],
);

PathDecision _decide(
  String url,
  String address, {
  QuantumPolicy policy = _preferred,
  VpnPathState vpn = VpnPathState.unavailable,
  Set<String> paired = const {},
  bool downgraded = false,
}) => selectPath(
  destination: Uri.parse(url),
  address: _ip(address),
  policy: policy,
  vpn: vpn,
  pairedHosts: paired,
  downgraded: downgraded,
);

Matcher _allowed(InferencePath path) => isA<PathDecision>()
    .having((d) => d.allowed, 'allowed', isTrue)
    .having((d) => d.path, 'path', path)
    .having((d) => d.reason, 'reason', isNull);

Matcher _blocked(String reason) => isA<PathDecision>()
    .having((d) => d.allowed, 'allowed', isFalse)
    .having((d) => d.path, 'path', InferencePath.blocked)
    .having((d) => d.reason, 'reason', reason);

/// Refused by policy on a path that keeps its label (A1 table).
Matcher _refusedOn(InferencePath path, String reason) => isA<PathDecision>()
    .having((d) => d.allowed, 'allowed', isFalse)
    .having((d) => d.path, 'path', path)
    .having((d) => d.reason, 'reason', reason);

Matcher _refused(String reason) =>
    isA<PathBlockedException>().having((e) => e.reason, 'reason', reason);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // The binding answers every HttpClient request with 400; these tests use
  // real loopback servers.
  HttpOverrides.global = null;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
  });

  group('A1 selectPath table', () {
    for (final policy in [_preferred, _required]) {
      final mode = policy.quantumMode;

      test('$mode: loopback is local_plaintext, any scheme', () {
        for (final address in [
          '127.0.0.1',
          '127.8.9.10',
          '::1',
          '::ffff:127.0.0.1',
          '0.0.0.0',
        ]) {
          for (final scheme in ['http', 'https']) {
            expect(
              _decide('$scheme://localhost:8080/v1', address, policy: policy),
              _allowed(InferencePath.localPlaintext),
              reason: '$scheme $address',
            );
          }
        }
      });

      test('$mode: paired LAN host is local_plaintext', () {
        for (final (host, address) in [
          ('192.168.1.10', '192.168.1.10'),
          ('10.0.0.5', '10.0.0.5'),
          ('172.20.1.1', '172.20.1.1'),
          ('100.100.1.1', '100.100.1.1'),
          ('169.254.10.10', '169.254.10.10'),
          ('mybox.local', '192.168.1.10'),
          ('fd00::5', 'fd00::5'),
          ('fe80::1', 'fe80::1'),
        ]) {
          final url = Uri(scheme: 'http', host: host, port: 11434).toString();
          expect(
            _decide(
              url,
              address,
              policy: policy,
              paired: {pairingKey(host, 11434)},
            ),
            _allowed(InferencePath.localPlaintext),
            reason: url,
          );
        }
      });

      test('$mode: unpaired LAN host is NOT_PAIRED', () {
        for (final address in [
          '192.168.1.10',
          '10.1.2.3',
          '172.31.255.1',
          '100.64.0.1',
          'fd12::1',
          'fe80::2',
        ]) {
          final url = Uri(scheme: 'http', host: address, port: 11434);
          expect(
            _decide(url.toString(), address, policy: policy),
            _blocked(PathReason.notPaired),
            reason: address,
          );
        }
      });

      test('$mode: public HTTP is INSECURE_TRANSPORT, paired or not', () {
        for (final address in [
          '203.0.113.5',
          '172.32.0.1',
          '2606:4700::1111',
        ]) {
          final url = Uri(scheme: 'http', host: address, port: 80).toString();
          expect(
            _decide(url, address, policy: policy),
            _blocked(PathReason.insecureTransport),
          );
          expect(
            _decide(
              url,
              address,
              policy: policy,
              paired: {pairingKey(address, 80)},
            ),
            _blocked(PathReason.insecureTransport),
          );
        }
      });

      test(
        '$mode: a paired name that resolves to a public address is not local',
        () {
          expect(
            _decide(
              'http://mybox.local:11434/v1',
              '198.51.100.7',
              policy: policy,
              paired: {'mybox.local:11434'},
            ),
            _blocked(PathReason.insecureTransport),
          );
        },
      );

      test('$mode: an https to http redirect is refused, even locally', () {
        for (final address in ['127.0.0.1', '192.168.1.10', '203.0.113.5']) {
          expect(
            _decide(
              'http://192.168.1.10:11434/v1',
              address,
              policy: policy,
              paired: {'192.168.1.10:11434'},
              downgraded: true,
            ),
            _blocked(PathReason.insecureTransport),
          );
        }
      });

      test('$mode: other schemes are refused', () {
        expect(
          _decide('ftp://127.0.0.1/x', '127.0.0.1', policy: policy),
          _blocked(PathReason.insecureTransport),
        );
      });
    }

    test('paired LAN host with allow_local_plaintext false', () {
      for (final policy in [
        _noLocalPlaintext,
        const QuantumPolicy(
          policyVersion: 5,
          quantumMode: 'required',
          requireSealedDrop: true,
          allowLocalPlaintext: false,
        ),
      ]) {
        expect(
          _decide(
            'http://192.168.1.10:11434/v1',
            '192.168.1.10',
            policy: policy,
            paired: {'192.168.1.10:11434'},
          ),
          _blocked(PathReason.localPlaintextDisabled),
        );
        // Loopback is always allowed.
        expect(
          _decide('http://127.0.0.1:11434/v1', '127.0.0.1', policy: policy),
          _allowed(InferencePath.localPlaintext),
        );
      }
    });

    test('pairing is per port', () {
      expect(
        _decide(
          'http://192.168.1.10:8080/v1',
          '192.168.1.10',
          paired: {'192.168.1.10:11434'},
        ),
        _blocked(PathReason.notPaired),
      );
    });

    test('tunnel subnet with pq_psk is pq_tunnel in both modes', () {
      final vpn = _vpn('pq_psk', ['10.8.0.0/24', 'fd10::/64']);
      for (final policy in [_preferred, _required]) {
        for (final (url, address) in [
          ('http://10.8.0.1:11434/v1', '10.8.0.1'),
          ('https://inference.internal/v1', '10.8.0.9'),
          ('http://[fd10::7]:8080/v1', 'fd10::7'),
        ]) {
          expect(
            _decide(url, address, policy: policy, vpn: vpn),
            _allowed(InferencePath.pqTunnel),
            reason: '$url ${policy.quantumMode}',
          );
        }
      }
    });

    test(
      'tunnel subnet with classical is tunnel, PQ_UNAVAILABLE if required',
      () {
        final vpn = _vpn('classical', ['10.8.0.0/24', 'fd10::/64']);
        expect(
          _decide('http://10.8.0.1:11434/v1', '10.8.0.1', vpn: vpn),
          _allowed(InferencePath.tunnel),
        );
        expect(
          _decide('http://[fd10::7]:8080/v1', 'fd10::7', vpn: vpn),
          _allowed(InferencePath.tunnel),
        );
        expect(
          _decide(
            'http://10.8.0.1:11434/v1',
            '10.8.0.1',
            policy: _required,
            vpn: vpn,
          ),
          _refusedOn(InferencePath.tunnel, PathReason.pqUnavailable),
        );
      },
    );

    test('a full tunnel never makes public plain HTTP allowed', () {
      // The Erebrus tunnel routes everything; past the node a plain HTTP
      // request to a public host travels in the clear.
      for (final label in ['pq_psk', 'classical']) {
        final vpn = _vpn(label, ['0.0.0.0/0', '::/0']);
        for (final policy in [_preferred, _required]) {
          for (final (url, address) in [
            ('http://203.0.113.5/v1', '203.0.113.5'),
            ('http://[2606:4700::1111]/v1', '2606:4700::1111'),
          ]) {
            expect(
              _decide(url, address, policy: policy, vpn: vpn),
              _blocked(PathReason.insecureTransport),
              reason: '$label ${policy.quantumMode} $url',
            );
          }
        }
      }
      // HTTPS to the same address is the tunnel path.
      expect(
        _decide(
          'https://api.example.com/v1',
          '203.0.113.5',
          policy: _required,
          vpn: _vpn('pq_psk', ['0.0.0.0/0', '::/0']),
        ),
        _allowed(InferencePath.pqTunnel),
      );
    });

    test('a blocked or absent tunnel routes nothing', () {
      for (final vpn in [
        _vpn('blocked', ['10.8.0.0/24']),
        VpnPathState.unavailable,
      ]) {
        expect(
          _decide('http://10.8.0.1:11434/v1', '10.8.0.1', vpn: vpn),
          _blocked(PathReason.notPaired),
        );
      }
      // Outside the subnet the tunnel does not apply.
      expect(
        _decide(
          'https://api.example.com/v1',
          '203.0.113.5',
          vpn: _vpn('pq_psk', ['10.8.0.0/24']),
        ),
        _allowed(InferencePath.publicTls),
      );
    });

    test('public HTTPS is public_tls, PQ_UNAVAILABLE if required', () {
      for (final address in [
        '203.0.113.5',
        '2606:4700::1111',
        '192.168.1.10',
      ]) {
        expect(
          _decide('https://api.example.com/v1', address),
          _allowed(InferencePath.publicTls),
        );
        expect(
          _decide('https://api.example.com/v1', address, policy: _required),
          _refusedOn(InferencePath.publicTls, PathReason.pqUnavailable),
        );
      }
    });

    test('status JSON carries the decision and POLICY_STALE', () {
      final ok = _decide('https://api.example.com/v1', '203.0.113.5');
      expect(ok.toStatusJson(), {
        'path': 'public_tls',
        'policy_satisfied': true,
        'reason': null,
        'policy_version': 0,
      });
      expect(ok.withStale(true).toStatusJson()['reason'], 'POLICY_STALE');
      final no = _decide(
        'https://api.example.com/v1',
        '203.0.113.5',
        policy: _required,
      );
      expect(no.withStale(true).toStatusJson(), {
        'path': 'public_tls',
        'policy_satisfied': false,
        'reason': 'PQ_UNAVAILABLE',
        'policy_version': 3,
      });
    });

    test('labels are the contract strings', () {
      expect(InferencePath.values.map((p) => p.wire), [
        'pq_tunnel',
        'tunnel',
        'public_tls',
        'local_plaintext',
        'blocked',
      ]);
    });

    test('pairing keys normalise host case, trailing dot and ports', () {
      expect(pairingKey('MyBox.Local.', 80), 'mybox.local:80');
      expect(effectivePort(Uri.parse('https://a.b')), 443);
      expect(effectivePort(Uri.parse('http://a.b')), 80);
      expect(effectivePort(Uri.parse('http://a.b:9')), 9);
    });

    test('subnets parse and match by prefix, IPv4 and IPv6', () {
      final v4 = IpSubnet.tryParse('10.8.0.0/22')!;
      expect(v4.contains(_ip('10.8.3.255')), isTrue);
      expect(v4.contains(_ip('10.8.4.0')), isFalse);
      expect(v4.contains(_ip('::ffff:10.8.1.1')), isTrue);
      final v6 = IpSubnet.tryParse('fd10:0:0:1::/64')!;
      expect(v6.contains(_ip('fd10:0:0:1::99')), isTrue);
      expect(v6.contains(_ip('fd10:0:0:2::1')), isFalse);
      expect(v6.contains(_ip('10.8.1.1')), isFalse);
      expect(IpSubnet.tryParse('10.8.0.0'), isNull);
      expect(IpSubnet.tryParse('10.8.0.0/33'), isNull);
      expect(IpSubnet.tryParse('nope/8'), isNull);
    });
  });

  group('C3 policy', () {
    test('unknown mode and missing flags are strict', () {
      final p = QuantumPolicy.fromJson({'quantum_mode': 'paranoid'});
      expect(p.isRequired, isTrue);
      expect(p.allowLocalPlaintext, isFalse);
      expect(QuantumPolicy.fromProfileJson({'id': 'u'}), isNull);
      expect(
        QuantumPolicy.fromProfileJson({
          'quantum_policy': {
            'policy_version': 2,
            'quantum_mode': 'preferred',
            'require_sealed_drop': false,
            'allow_local_plaintext': true,
          },
        }),
        const QuantumPolicy(
          policyVersion: 2,
          quantumMode: 'preferred',
          requireSealedDrop: false,
          allowLocalPlaintext: true,
        ),
      );
    });

    test(
      'store: stale keeps the cached policy; unreadable cache is strict',
      () async {
        final store = QuantumPolicyStore();
        await store.apply(_required);
        await store.markStale();
        expect(store.policy, _required);
        expect(store.stale, isTrue);
        // A profile without a policy refreshes nothing: required stays.
        await store.apply(null);
        expect(store.policy, _required);
        expect(store.stale, isTrue);
        await store.apply(QuantumPolicy.defaults);
        expect(store.policy, QuantumPolicy.defaults);
        expect(store.stale, isFalse);

        final again = QuantumPolicyStore();
        await again.load();
        expect(again.policy, QuantumPolicy.defaults);

        SharedPreferences.setMockInitialValues({'pq.policy.v1': '{broken'});
        final broken = QuantumPolicyStore();
        await broken.load();
        expect(broken.policy.isRequired, isTrue);
        expect(broken.stale, isTrue);
      },
    );

    test('store: clear forgets a required policy and its cache', () async {
      final store = QuantumPolicyStore();
      await store.apply(_required);
      await store.markStale();
      await store.clear();
      expect(store.policy, QuantumPolicy.defaults);
      expect(store.stale, isFalse);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('pq.policy.v1'), isNull);
      final restarted = QuantumPolicyStore();
      await restarted.load();
      expect(restarted.policy, QuantumPolicy.defaults);
    });

    test(
      'store: its owner keeps the policy; another account forgets it',
      () async {
        final store = QuantumPolicyStore();
        await store.claimFor('a');
        await store.apply(_required);
        await store.claimFor('a');
        expect(store.policy, _required);
        final restarted = QuantumPolicyStore();
        await restarted.claimFor('a');
        expect(
          restarted.policy,
          _required,
          reason: 'same account after restart',
        );
        await restarted.claimFor('b');
        expect(restarted.policy, QuantumPolicy.defaults);
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('pq.policy.v1'), isNull);
        expect(prefs.getString('pq.policy.owner.v1'), 'b');
      },
    );

    test(
      'store: the same session keeps the policy when its user id is filled in',
      () async {
        final store = QuantumPolicyStore();
        await store.claimFor('imported', generation: 'g');
        await store.apply(_required);
        await store.claimFor('user', generation: 'g');
        expect(store.policy, _required);
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('pq.policy.v1'), isNotNull);
        expect(prefs.getString('pq.policy.owner.v1'), 'user');
        expect(prefs.getString('pq.policy.generation.v1'), 'g');
      },
    );

    test(
      'store: a session with no account forgets the previous policy',
      () async {
        final store = QuantumPolicyStore();
        await store.claimFor('a', generation: 'g');
        await store.apply(_required);
        await store.claimFor('', generation: 'g2');
        expect(store.policy, QuantumPolicy.defaults);
        expect(store.stale, isFalse);
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('pq.policy.v1'), isNull);
        expect(prefs.getString('pq.policy.owner.v1'), isNull);
        expect(prefs.getString('pq.policy.generation.v1'), isNull);
      },
    );
  });

  test('every load() caller waits for the cached policy', () async {
    SharedPreferences.setMockInitialValues({
      'pq.policy.v1': jsonEncode(_required.toJson()),
    });
    final store = QuantumPolicyStore();
    final first = store.load();
    await store.load();
    expect(store.policy, _required, reason: 'a second caller ran on defaults');
    await first;
  });

  test('startup model refresh is decided under the cached policy', () async {
    SharedPreferences.setMockInitialValues({
      'pq.policy.v1': jsonEncode(_required.toJson()),
    });
    final saver = ConnectionService(
      client: MockClient((_) async => http.Response('{"data":[]}', 200)),
    );
    await saver.save(
      provider: ConnectionProvider.openAi,
      name: 'Hosted',
      baseUrl: 'https://api.example.test/v1',
      modelIds: const ['m'],
      apiKey: 'sk-test',
    );
    // A fresh start: the policy cache has not been read yet.
    final previous = PathServices.policy;
    PathServices.policy = QuantumPolicyStore();
    addTearDown(() => PathServices.policy = previous);
    var dials = 0;
    final service = ConnectionService(
      client: PathSelectingClient(
        context: PathServices.context,
        resolve: (_) async => [_ip('203.0.113.30')],
        connector: (a, p) {
          dials++;
          return Socket.startConnect(a, p);
        },
      ),
    );
    await service.load();
    final id = service.connections.single.id;
    for (var i = 0; i < 50 && service.isRefreshing(id); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(PathServices.policy.policy.isRequired, isTrue);
    expect(dials, 0, reason: 'refreshed before the cached policy applied');
  });

  group('A1 transport', () {
    late HttpServer server;
    late List<HttpRequest> seen;
    late Future<void> Function(HttpRequest) handle;

    setUp(() async {
      seen = [];
      handle = (request) async {
        request.response.write('ok');
        await request.response.close();
      };
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        seen.add(request);
        await handle(request);
      });
    });

    tearDown(() => server.close(force: true));

    PathContext ctx({
      QuantumPolicy policy = _preferred,
      VpnPathState vpn = VpnPathState.unavailable,
      Set<String> paired = const {},
      bool stale = false,
    }) => PathContext(
      policy: policy,
      vpn: vpn,
      pairedHosts: paired,
      policyStale: stale,
    );

    test(
      'a hosted key is withheld when a name resolves to this device',
      () async {
        final client = PathSelectingClient(
          context: () => ctx(),
          resolve: (_) async => [InternetAddress.loopbackIPv4],
        );
        final request =
            http.Request(
                'GET',
                Uri.parse('http://models.example.test:${server.port}/v1'),
              )
              ..headers['authorization'] = 'Bearer sk-live'
              ..headers[PathSelectingClient.hostedCredentialHeader] = '1';
        final response = await client.send(request);
        await response.stream.drain<void>();
        expect(response.statusCode, 200);
        expect(seen.single.headers.value('authorization'), isNull);
        expect(
          seen.single.headers.value(PathSelectingClient.hostedCredentialHeader),
          isNull,
        );
        expect(client.lastDecision!.path, InferencePath.localPlaintext);
        client.close();
      },
    );

    test('a pairing key still reaches this device', () async {
      final client = PathSelectingClient(
        context: () => ctx(),
        resolve: (_) async => [InternetAddress.loopbackIPv4],
      );
      final request = http.Request(
        'GET',
        Uri.parse('http://models.example.test:${server.port}/v1'),
      )..headers['authorization'] = 'Bearer ere_sk_node';
      final response = await client.send(request);
      await response.stream.drain<void>();
      expect(seen.single.headers.value('authorization'), 'Bearer ere_sk_node');
      client.close();
    });

    test('a TCP refusal tries the next allowed address', () async {
      var dials = 0;
      final client = PathSelectingClient(
        context: () => ctx(paired: {'model.lan:${server.port}'}),
        resolve: (_) async => [_ip('192.168.50.7'), _ip('192.168.50.8')],
        connector: (address, port) {
          dials++;
          if (address.address == '192.168.50.7') {
            throw SocketException('refused', address: address, port: port);
          }
          return Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
        },
      );
      final response = await client.get(
        Uri.parse('http://model.lan:${server.port}/v1/models'),
      );
      expect(response.body, 'ok');
      expect(dials, 2);
      client.close();
    });

    test('a TLS handshake failure does not try the next address', () async {
      final killer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      killer.listen((socket) {
        socket.destroy();
      });
      addTearDown(killer.close);
      var dials = 0;
      final client = PathSelectingClient(
        context: () => ctx(),
        resolve: (_) async => [
          _ip('203.0.113.20'),
          InternetAddress.loopbackIPv4,
        ],
        connector: (address, port) {
          dials++;
          return Socket.startConnect(InternetAddress.loopbackIPv4, killer.port);
        },
      );
      final request =
          http.Request('GET', Uri.parse('https://models.example.test/v1'))
            ..headers['authorization'] = 'Bearer sk-live'
            ..headers[PathSelectingClient.hostedCredentialHeader] = '1';
      await expectLater(client.send(request), throwsA(isA<Object>()));
      expect(dials, 1);
      client.close();
    });

    test('an address that hangs does not hold up the next one', () async {
      // Broken IPv6, say: the first answer never connects. dart:io tries the
      // next address 250 ms in, and so does this client.
      final hung = Completer<Socket>();
      var cancelled = false;
      final client = PathSelectingClient(
        context: () => ctx(paired: {'model.lan:${server.port}'}),
        resolve: (_) async => [_ip('192.168.50.7'), _ip('192.168.50.8')],
        connectionTimeout: const Duration(seconds: 5),
        connector: (address, port) async {
          if (address.address == '192.168.50.7') {
            return ConnectionTask.fromSocket(hung.future, () {
              cancelled = true;
              hung.completeError(
                SocketException('cancelled', address: address, port: port),
              );
            });
          }
          return Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
        },
      );
      final clock = Stopwatch()..start();
      final response = await client.get(
        Uri.parse('http://model.lan:${server.port}/v1/models'),
      );
      expect(response.body, 'ok');
      expect(clock.elapsed, lessThan(const Duration(seconds: 2)));
      expect(cancelled, isTrue, reason: 'the hung attempt is cancelled');
      client.close();
    });

    test('a policy that changes during the lookup applies', () async {
      var policy = _preferred;
      var dials = 0;
      final client = PathSelectingClient(
        context: () => ctx(policy: policy),
        resolve: (_) async {
          policy = _required;
          return [_ip('203.0.113.10')];
        },
        connector: (a, p) {
          dials++;
          return Socket.startConnect(a, p);
        },
      );
      await expectLater(
        client.get(Uri.parse('https://api.example.test/v1/models')),
        throwsA(_refused(PathReason.pqUnavailable)),
      );
      expect(dials, 0);
      client.close();
    });

    test('a policy that changes while connecting stops the request', () async {
      var policy = _preferred;
      final client = PathSelectingClient(
        context: () => ctx(policy: policy),
        resolve: (_) async => [_ip('203.0.113.10')],
        connector: (a, p) {
          policy = _required;
          return Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
        },
      );
      await expectLater(
        client.post(
          Uri.parse('https://api.example.test/v1/chat/completions'),
          body: '{"messages":[{"role":"user","content":"secret prompt"}]}',
        ),
        throwsA(_refused(PathReason.pqUnavailable)),
      );
      expect(seen, isEmpty);
      expect(client.lastDecision!.reason, PathReason.pqUnavailable);
      client.close();
    });

    test('loopback works offline with no TLS and records the path', () async {
      final client = PathSelectingClient(context: () => ctx(policy: _required));
      final r = await client.get(
        Uri.parse('http://127.0.0.1:${server.port}/v1'),
      );
      expect(r.body, 'ok');
      expect(client.lastDecision!.path, InferencePath.localPlaintext);
      client.close();
    });

    test('a refused request never dials', () async {
      var dials = 0;
      final client = PathSelectingClient(
        context: () => ctx(policy: _required),
        resolve: (_) async => [_ip('203.0.113.10')],
        connector: (a, p) {
          dials++;
          return Socket.startConnect(a, p);
        },
      );
      await expectLater(
        client.post(
          Uri.parse('https://api.example.test/v1/chat/completions'),
          body: '{"messages":[{"role":"user","content":"secret prompt"}]}',
        ),
        throwsA(_refused(PathReason.pqUnavailable)),
      );
      expect(dials, 0);
      expect(client.lastDecision!.reason, PathReason.pqUnavailable);

      for (final (url, reason) in [
        ('http://192.168.7.7:11434/v1', PathReason.notPaired),
        ('http://example.test/v1', PathReason.insecureTransport),
      ]) {
        final c = PathSelectingClient(
          context: ctx,
          resolve: (host) async => [
            _ip(host == 'example.test' ? '203.0.113.11' : host),
          ],
          connector: (a, p) {
            dials++;
            return Socket.startConnect(a, p);
          },
        );
        await expectLater(c.get(Uri.parse(url)), throwsA(_refused(reason)));
      }
      expect(dials, 0);
    });

    test('dials the address it decided on, not a later DNS answer', () async {
      final answers = [
        [_ip('192.168.50.5')],
        [_ip('203.0.113.66')],
      ];
      var lookups = 0;
      final dialled = <String>[];
      final client = PathSelectingClient(
        context: () => ctx(paired: {'model.lan:${server.port}'}),
        resolve: (_) async => answers[lookups++],
        // Every TCP connection lands on the test server, whatever was dialled.
        connector: (a, p) {
          dialled.add(a.address);
          return Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
        },
      );
      final url = Uri.parse('http://model.lan:${server.port}/v1/models');
      expect((await client.get(url)).body, 'ok');
      expect(dialled, ['192.168.50.5']);
      expect(lookups, 1);
      // The next request decides again on the new answer.
      await expectLater(
        client.get(url),
        throwsA(_refused(PathReason.insecureTransport)),
      );
      expect(dialled, ['192.168.50.5']);
      client.close();
    });

    test('mixed DNS answers: only an allowed address is dialled', () async {
      final dialled = <String>[];
      final client = PathSelectingClient(
        context: () => ctx(paired: {'model.lan:${server.port}'}),
        resolve: (_) async => [_ip('203.0.113.9'), _ip('192.168.50.6')],
        connector: (a, p) {
          dialled.add(a.address);
          return Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
        },
      );
      await client.get(Uri.parse('http://model.lan:${server.port}/v1/models'));
      expect(dialled, ['192.168.50.6']);
      client.close();
    });

    test(
      'redirects are decided again and drop credentials across origins',
      () async {
        final other = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final otherSeen = <HttpRequest>[];
        other.listen((request) async {
          otherSeen.add(request);
          request.response.write('moved');
          await request.response.close();
        });
        handle = (request) async {
          request.response
            ..statusCode = 302
            ..headers.set(
              'location',
              'http://127.0.0.1:${other.port}/v1/models',
            );
          await request.response.close();
        };
        final client = PathSelectingClient(context: ctx);
        final r = await client.get(
          Uri.parse('http://127.0.0.1:${server.port}/v1/models'),
          headers: {'authorization': 'Bearer ere_sk_test'},
        );
        expect(r.body, 'moved');
        expect(
          seen.single.headers.value('authorization'),
          'Bearer ere_sk_test',
        );
        expect(otherSeen.single.headers.value('authorization'), isNull);
        client.close();
        await other.close(force: true);
      },
    );

    test('a redirect to a public plaintext host is refused', () async {
      handle = (request) async {
        request.response
          ..statusCode = 301
          ..headers.set('location', 'http://public.example.test/v1/models');
        await request.response.close();
      };
      final client = PathSelectingClient(
        context: ctx,
        resolve: (host) async => host == 'public.example.test'
            ? [_ip('203.0.113.12')]
            : PathSelectingClient.defaultResolve(host),
      );
      await expectLater(
        client.get(Uri.parse('http://127.0.0.1:${server.port}/v1/models')),
        throwsA(_refused(PathReason.insecureTransport)),
      );
      client.close();
    });

    test('a same-origin redirect still withholds a hosted key', () async {
      // The second hop resolves to this device (a rebinding name, say), so
      // the key is withheld there just as on a first hop.
      handle = (request) async {
        if (request.uri.path == '/v1/models') {
          request.response
            ..statusCode = 302
            ..headers.set('location', '/v1/next');
        } else {
          request.response.write('ok');
        }
        await request.response.close();
      };
      var lookups = 0;
      final client = PathSelectingClient(
        context: () => ctx(vpn: _vpn('pq_psk', ['10.8.0.0/24'])),
        resolve: (_) async => lookups++ == 0
            ? [_ip('10.8.0.7')]
            : [InternetAddress.loopbackIPv4],
        connector: (a, p) =>
            Socket.startConnect(InternetAddress.loopbackIPv4, server.port),
      );
      final request =
          http.Request(
              'GET',
              Uri.parse('http://node.vpn:${server.port}/v1/models'),
            )
            ..headers['authorization'] = 'Bearer sk-live'
            ..headers[PathSelectingClient.hostedCredentialHeader] = '1';
      final response = await client.send(request);
      expect(await response.stream.bytesToString(), 'ok');
      expect(seen, hasLength(2));
      expect(seen.first.headers.value('authorization'), 'Bearer sk-live');
      expect(seen.last.headers.value('authorization'), isNull);
      for (final hop in seen) {
        expect(
          hop.headers.value(PathSelectingClient.hostedCredentialHeader),
          isNull,
        );
      }
      expect(client.lastDecision!.path, InferencePath.localPlaintext);
      client.close();
    });

    test('a slower pq_tunnel answer beats a faster local one', () async {
      final dialled = <String>[];
      final client = PathSelectingClient(
        context: () => ctx(
          vpn: _vpn('pq_psk', ['10.8.0.0/24']),
          paired: {'model.lan:${server.port}'},
        ),
        // DNS lists the paired LAN address first.
        resolve: (_) async => [_ip('192.168.50.5'), _ip('10.8.0.7')],
        connector: (a, p) async {
          dialled.add(a.address);
          if (a.address == '10.8.0.7') {
            await Future<void>.delayed(const Duration(milliseconds: 400));
          }
          return Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
        },
      );
      final r = await client.get(
        Uri.parse('http://model.lan:${server.port}/v1/models'),
      );
      expect(r.body, 'ok');
      expect(dialled, ['10.8.0.7']);
      expect(client.lastDecision!.path, InferencePath.pqTunnel);
      client.close();
    });

    test('a tunnel that comes up while connecting is not relabelled', () async {
      var vpn = VpnPathState.unavailable;
      final client = PathSelectingClient(
        context: () => ctx(vpn: vpn, paired: {'model.lan:${server.port}'}),
        resolve: (_) async => [_ip('10.8.0.7')],
        connector: (a, p) {
          // Dialled as local_plaintext; by the time it connects the address
          // is inside a tunnel.
          vpn = _vpn('pq_psk', ['10.8.0.0/24']);
          return Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
        },
      );
      await expectLater(
        client.get(Uri.parse('http://model.lan:${server.port}/v1/models')),
        throwsA(
          predicate((e) => e.toString().contains('path changed'), 'a retry'),
        ),
      );
      expect(seen, isEmpty);
      client.close();
    });

    test('a refused scheme is never resolved', () async {
      var lookups = 0;
      final client = PathSelectingClient(
        context: () => ctx(),
        resolve: (_) async {
          lookups++;
          return [_ip('203.0.113.5')];
        },
      );
      await expectLater(
        client.get(Uri.parse('ftp://files.example.test/model.bin')),
        throwsA(_refused(PathReason.insecureTransport)),
      );
      expect(lookups, 0);
      expect(client.lastDecision!.reason, PathReason.insecureTransport);
      client.close();
    });

    test('a cancelled stream stops counting as open', () async {
      final more = Completer<void>();
      addTearDown(() {
        if (!more.isCompleted) more.complete();
      });
      handle = (request) async {
        request.response.bufferOutput = false;
        request.response.write('data: one\n\n');
        await request.response.flush();
        await more.future;
        await request.response.close();
      };
      var vpn = _vpn('pq_psk', ['10.8.0.0/24']);
      final client = PathSelectingClient(
        context: () => ctx(policy: _required, vpn: vpn),
        resolve: (_) async => [_ip('10.8.0.7')],
        connector: (a, p) =>
            Socket.startConnect(InternetAddress.loopbackIPv4, server.port),
      );
      final response = await client.send(
        http.Request('GET', Uri.parse('http://node.vpn:${server.port}/stream')),
      );
      final first = Completer<void>();
      final subscription = response.stream.listen((_) {
        if (!first.isCompleted) first.complete();
      });
      await first.future.timeout(const Duration(seconds: 5));
      await subscription.cancel();
      // The tunnel then drops: nothing is left open to end.
      vpn = _vpn('classical', ['10.8.0.0/24']);
      expect(client.revalidate(), 0);
      client.close();
    });

    group('TLS', () {
      late HttpServer tls;
      late SecurityContext trust;
      String? skip;
      late Directory certs;

      // A fresh short-lived certificate for localhost. Apple's trust checks
      // (used by dart:io on macOS) reject long-lived self-signed leaves, so
      // nothing is committed; without openssl these tests are skipped.
      setUpAll(() async {
        certs = await Directory.systemTemp.createTemp('erebrus_tls_');
        try {
          final r = await Process.run('openssl', [
            'req',
            '-x509',
            '-newkey',
            'rsa:2048',
            '-nodes',
            '-keyout',
            '${certs.path}/key.pem',
            '-out',
            '${certs.path}/cert.pem',
            '-days',
            '30',
            '-subj',
            '/CN=localhost',
            '-addext',
            'subjectAltName=DNS:localhost,IP:127.0.0.1',
            '-addext',
            'extendedKeyUsage=serverAuth',
          ]);
          if (r.exitCode != 0) skip = 'openssl failed: ${r.stderr}';
        } on ProcessException {
          skip = 'openssl is not installed';
        }
      });

      tearDownAll(() => certs.delete(recursive: true));

      setUp(() async {
        if (skip != null) {
          markTestSkipped(skip!);
          return;
        }
        final serverContext = SecurityContext()
          ..useCertificateChain('${certs.path}/cert.pem')
          ..usePrivateKey('${certs.path}/key.pem');
        trust = SecurityContext(withTrustedRoots: false)
          ..setTrustedCertificates('${certs.path}/cert.pem');
        tls = await HttpServer.bindSecure(
          InternetAddress.loopbackIPv4,
          0,
          serverContext,
        );
        tls.listen((request) async {
          if (request.uri.path == '/down') {
            request.response
              ..statusCode = 302
              ..headers.set('location', 'http://127.0.0.1:${server.port}/v1');
          } else {
            request.response.write('secure');
          }
          await request.response.close();
        });
      });

      tearDown(() async {
        if (skip == null) await tls.close(force: true);
      });

      test('verifies the certificate against the URL host', () async {
        if (skip != null) return;
        final good = PathSelectingClient(context: ctx, securityContext: trust);
        expect(
          (await good.get(Uri.parse('https://localhost:${tls.port}/'))).body,
          'secure',
        );
        good.close();

        // Same IP, different name: the certificate does not match.
        final wrongName = PathSelectingClient(
          context: ctx,
          securityContext: trust,
          resolve: (_) async => [InternetAddress.loopbackIPv4],
        );
        await expectLater(
          wrongName.get(Uri.parse('https://model.example.test:${tls.port}/')),
          throwsA(anything),
        );
        wrongName.close();
      });

      test('an https to http redirect is refused before dialling', () async {
        if (skip != null) return;
        final client = PathSelectingClient(
          context: ctx,
          securityContext: trust,
        );
        await expectLater(
          client.get(Uri.parse('https://localhost:${tls.port}/down')),
          throwsA(_refused(PathReason.insecureTransport)),
        );
        expect(seen, isEmpty);
        client.close();
      });

      test('the http hop of a downgrade is never resolved', () async {
        if (skip != null) return;
        final looked = <String>[];
        final client = PathSelectingClient(
          context: ctx,
          securityContext: trust,
          resolve: (host) {
            looked.add(host);
            return PathSelectingClient.defaultResolve(host);
          },
        );
        await expectLater(
          client.get(Uri.parse('https://localhost:${tls.port}/down')),
          throwsA(_refused(PathReason.insecureTransport)),
        );
        expect(looked, ['localhost']);
        client.close();
      });

      test('a handshake that ends after the timeout is closed', () async {
        if (skip != null) return;
        // Holds the client's first bytes until after its connection timeout,
        // then relays to the TLS server, so the handshake completes late.
        final relay = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final open = <Socket>[];
        final closed = Completer<void>();
        relay.listen((inbound) async {
          open.add(inbound);
          final upstream = await Socket.connect(
            InternetAddress.loopbackIPv4,
            tls.port,
          );
          open.add(upstream);
          final held = <List<int>>[];
          var relaying = false;
          inbound.listen(
            (data) => relaying ? upstream.add(data) : held.add(data),
            onError: (Object _) {
              if (!closed.isCompleted) closed.complete();
            },
            onDone: () {
              if (!closed.isCompleted) closed.complete();
              upstream.destroy();
            },
          );
          upstream.listen((data) {
            try {
              inbound.add(data);
            } on Object {
              // The client side is already gone.
            }
          }, onError: (Object _) {});
          await Future<void>.delayed(const Duration(milliseconds: 600));
          relaying = true;
          held.forEach(upstream.add);
        });
        addTearDown(() async {
          for (final socket in open) {
            socket.destroy();
          }
          await relay.close();
        });
        final client = PathSelectingClient(
          context: ctx,
          securityContext: trust,
          connectionTimeout: const Duration(milliseconds: 300),
          connector: (a, p) =>
              Socket.startConnect(InternetAddress.loopbackIPv4, relay.port),
        );
        await expectLater(
          client.get(Uri.parse('https://localhost:${tls.port}/')),
          throwsA(anything),
        );
        // Without the check after the handshake the late TLS socket would
        // stay open, unused, until the server timed it out.
        await closed.future.timeout(const Duration(seconds: 5));
        client.close();
      });

      test('a slower pq_tunnel answer beats a faster public_tls one', () async {
        if (skip != null) return;
        final dialled = <String>[];
        final client = PathSelectingClient(
          context: () => ctx(vpn: _vpn('pq_psk', ['10.8.0.0/24'])),
          securityContext: trust,
          // DNS lists the public address first.
          resolve: (_) async => [_ip('203.0.113.5'), _ip('10.8.0.7')],
          connector: (a, p) async {
            dialled.add(a.address);
            if (a.address == '10.8.0.7') {
              await Future<void>.delayed(const Duration(milliseconds: 400));
            }
            return Socket.startConnect(InternetAddress.loopbackIPv4, tls.port);
          },
        );
        final r = await client.get(Uri.parse('https://localhost:${tls.port}/'));
        expect(r.body, 'secure');
        expect(dialled, ['10.8.0.7']);
        expect(client.lastDecision!.path, InferencePath.pqTunnel);
        client.close();
      });
    });

    test('revalidate ends a stream whose tunnel dropped', () async {
      final more = Completer<void>();
      handle = (request) async {
        // Unbuffered, so each event is on the wire as soon as it is written.
        request.response.bufferOutput = false;
        request.response.headers.contentType = ContentType(
          'text',
          'event-stream',
        );
        request.response.write('data: one\n\n');
        await request.response.flush();
        await more.future;
        request.response.write('data: two\n\n');
        await request.response.close();
      };
      var vpn = _vpn('pq_psk', ['10.8.0.0/24']);
      final client = PathSelectingClient(
        context: () => ctx(policy: _required, vpn: vpn),
        resolve: (_) async => [_ip('10.8.0.7')],
        connector: (a, p) =>
            Socket.startConnect(InternetAddress.loopbackIPv4, server.port),
      );
      final response = await client.send(
        http.Request('GET', Uri.parse('http://node.vpn:${server.port}/stream')),
      );
      expect(client.lastDecision!.path, InferencePath.pqTunnel);
      final received = StringBuffer();
      final ended = Completer<void>();
      final firstChunk = Completer<void>();
      response.stream
          .transform(utf8.decoder)
          .listen(
            (chunk) {
              received.write(chunk);
              if (!firstChunk.isCompleted) firstChunk.complete();
            },
            onError: (Object _) {
              if (!ended.isCompleted) ended.complete();
            },
            onDone: () {
              if (!ended.isCompleted) ended.complete();
            },
          );
      await firstChunk.future.timeout(const Duration(seconds: 5));
      expect(received.toString(), contains('one'));

      // Unchanged context: nothing is ended.
      expect(client.revalidate(), 0);

      // The tunnel loses its PQ PSK under `required`: the stream ends.
      vpn = _vpn('classical', ['10.8.0.0/24']);
      expect(client.revalidate(), 1);
      await ended.future.timeout(const Duration(seconds: 5));
      more.complete();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(received.toString(), isNot(contains('two')));
      client.close();
    });
  });

  group('A3 agent status', () {
    const target = NetworkModelTarget(
      nodeId: 'conn:1',
      nodeName: 'Hosted',
      host: 'api.example.test',
      port: 443,
      accessToken: 'sk-test',
      modelId: 'm',
      modelName: 'm',
      apiBase: null,
      isConnection: true,
    );

    test(
      'required and no pq_psk tunnel: PQ_UNAVAILABLE, nothing sent',
      () async {
        var dials = 0;
        final inference = NetworkInferenceService(
          client: PathSelectingClient(
            context: () => const PathContext(
              policy: _required,
              vpn: VpnPathState.unavailable,
              pairedHosts: {},
            ),
            resolve: (_) async => [_ip('203.0.113.20')],
            connector: (a, p) {
              dials++;
              return Socket.startConnect(a, p);
            },
          ),
        );
        final hosted = NetworkModelTarget(
          nodeId: target.nodeId,
          nodeName: target.nodeName,
          host: target.host,
          port: target.port,
          accessToken: target.accessToken,
          modelId: target.modelId,
          modelName: target.modelName,
          apiBase: Uri.parse('https://api.example.test/v1'),
          isConnection: true,
        );
        await expectLater(
          inference
              .generateWithTools(
                target: hosted,
                prompt: 'secret prompt',
                tools: const <AgentTool>[],
                context: AgentRunContext(),
              )
              .toList(),
          throwsA(
            isA<NetworkInferenceException>().having(
              (e) => e.code,
              'code',
              PathReason.pqUnavailable,
            ),
          ),
        );
        expect(dials, 0);
        expect(inference.lastPath!.toStatusJson(), {
          'path': 'public_tls',
          'policy_satisfied': false,
          'reason': 'PQ_UNAVAILABLE',
          'policy_version': 3,
        });
        expect(inference.isGenerating, isFalse);
      },
    );

    test('each turn records only its own path', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        request.response.headers.contentType = ContentType(
          'text',
          'event-stream',
        );
        request.response.write(
          'data: ${jsonEncode({
            'choices': [
              {
                'index': 0,
                'delta': {'content': 'hi'},
              },
            ],
          })}\n\ndata: [DONE]\n\n',
        );
        await request.response.close();
      });
      addTearDown(() => server.close(force: true));
      final inference = NetworkInferenceService(
        client: PathSelectingClient(
          context: () => const PathContext(
            policy: _required,
            vpn: VpnPathState.unavailable,
            pairedHosts: {},
          ),
          resolve: (host) async => host == 'api.example.test'
              ? [_ip('203.0.113.20')]
              : [InternetAddress.loopbackIPv4],
        ),
      );
      final local = NetworkModelTarget(
        nodeId: 'conn:2',
        nodeName: 'Ollama',
        host: '127.0.0.1',
        port: server.port,
        accessToken: '',
        modelId: 'm',
        modelName: 'm',
        requiresAccessToken: false,
        apiBase: Uri.parse('http://127.0.0.1:${server.port}/v1'),
        isConnection: true,
      );

      // Turn 1: allowed.
      final first = <PathDecision>[];
      await inference
          .generate(target: local, prompt: 'a', onPath: first.add)
          .join();
      expect(first.single.allowed, isTrue);

      // Turn 2 fails before any request is decided: it records nothing,
      // so it can never inherit turn 1's allow.
      final second = <PathDecision>[];
      await expectLater(
        inference
            .generate(
              target: const NetworkModelTarget(
                nodeId: 'conn:3',
                nodeName: 'Keyless',
                host: 'api.example.test',
                port: 443,
                accessToken: '',
                modelId: 'm',
                modelName: 'm',
                apiBase: null,
                isConnection: true,
              ),
              prompt: 'b',
              onPath: second.add,
            )
            .join(),
        throwsA(isA<NetworkInferenceException>()),
      );
      expect(second, isEmpty);

      // Turn 3 is refused: it records the refusal.
      final third = <PathDecision>[];
      await expectLater(
        inference
            .generate(
              target: NetworkModelTarget(
                nodeId: 'conn:1',
                nodeName: 'Hosted',
                host: 'api.example.test',
                port: 443,
                accessToken: 'sk-test',
                modelId: 'm',
                modelName: 'm',
                apiBase: Uri.parse('https://api.example.test/v1'),
                isConnection: true,
              ),
              prompt: 'c',
              onPath: third.add,
            )
            .join(),
        throwsA(isA<NetworkInferenceException>()),
      );
      expect(third.single.toStatusJson(), {
        'path': 'public_tls',
        'policy_satisfied': false,
        'reason': 'PQ_UNAVAILABLE',
        'policy_version': 3,
      });
    });

    test('a local stream reports local_plaintext', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        request.response.headers.contentType = ContentType(
          'text',
          'event-stream',
        );
        request.response.write(
          'data: ${jsonEncode({
            'choices': [
              {
                'index': 0,
                'delta': {'content': 'hi'},
              },
            ],
          })}\n\ndata: [DONE]\n\n',
        );
        await request.response.close();
      });
      final inference = NetworkInferenceService(
        client: PathSelectingClient(
          context: () => const PathContext(
            policy: _required,
            vpn: VpnPathState.unavailable,
            pairedHosts: {},
          ),
        ),
      );
      final out = await inference
          .generate(
            target: NetworkModelTarget(
              nodeId: 'conn:2',
              nodeName: 'Ollama',
              host: '127.0.0.1',
              port: server.port,
              accessToken: '',
              modelId: 'm',
              modelName: 'm',
              requiresAccessToken: false,
              apiBase: Uri.parse('http://127.0.0.1:${server.port}/v1'),
              isConnection: true,
            ),
            prompt: 'hello',
          )
          .join();
      expect(out, 'hi');
      expect(inference.lastPath!.toStatusJson(), {
        'path': 'local_plaintext',
        'policy_satisfied': true,
        'reason': null,
        'policy_version': 3,
      });
      await server.close(force: true);
    });

    test('a discovered node keeps its LAN token on this device', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      String? authorization;
      server.listen((request) async {
        authorization = request.headers.value('authorization');
        request.response.headers.contentType = ContentType(
          'text',
          'event-stream',
        );
        request.response.write(
          'data: ${jsonEncode({
            'choices': [
              {
                'index': 0,
                'delta': {'content': 'hi'},
              },
            ],
          })}\n\ndata: [DONE]\n\n',
        );
        await request.response.close();
      });
      addTearDown(() => server.close(force: true));
      final inference = NetworkInferenceService(
        client: PathSelectingClient(
          context: () => const PathContext(
            policy: _preferred,
            vpn: VpnPathState.unavailable,
            pairedHosts: {},
          ),
          resolve: (_) async => [InternetAddress.loopbackIPv4],
        ),
      );
      final out = await inference
          .generate(
            target: NetworkModelTarget(
              nodeId: 'disc',
              nodeName: 'LAN node',
              host: 'models.example.test',
              port: server.port,
              accessToken: 'ere_lan_secret',
              modelId: 'm',
              modelName: 'm',
            ),
            prompt: 'hello',
          )
          .join();
      expect(out, 'hi');
      expect(authorization, 'Bearer ere_lan_secret');
      expect(inference.lastPath!.path, InferencePath.localPlaintext);
    });

    test('a hosted connection key is withheld on this device', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      String? authorization;
      String? marker;
      server.listen((request) async {
        authorization = request.headers.value('authorization');
        marker = request.headers.value(
          PathSelectingClient.hostedCredentialHeader,
        );
        request.response.headers.contentType = ContentType(
          'text',
          'event-stream',
        );
        request.response.write(
          'data: ${jsonEncode({
            'choices': [
              {
                'index': 0,
                'delta': {'content': 'hi'},
              },
            ],
          })}\n\ndata: [DONE]\n\n',
        );
        await request.response.close();
      });
      addTearDown(() => server.close(force: true));
      final inference = NetworkInferenceService(
        client: PathSelectingClient(
          context: () => const PathContext(
            policy: _preferred,
            vpn: VpnPathState.unavailable,
            pairedHosts: {},
          ),
          resolve: (_) async => [InternetAddress.loopbackIPv4],
        ),
      );
      final out = await inference
          .generate(
            target: NetworkModelTarget(
              nodeId: 'conn:openai',
              nodeName: 'OpenAI',
              host: 'models.example.test',
              port: server.port,
              accessToken: 'sk-live',
              modelId: 'm',
              modelName: 'm',
              apiBase: Uri.parse(
                'http://models.example.test:${server.port}/v1',
              ),
              isConnection: true,
            ),
            prompt: 'hello',
          )
          .join();
      expect(out, 'hi');
      expect(authorization, isNull);
      expect(marker, isNull);
    });
  });

  group('A2 credentials', () {
    test('saved, enabled connections are the paired hosts', () async {
      final service = ConnectionService(
        client: MockClient((_) async => http.Response('{"data":[]}', 200)),
      );
      final a = await service.save(
        provider: ConnectionProvider.erebrus,
        name: 'Node',
        baseUrl: 'http://192.168.1.10:11434/v1',
        modelIds: const [],
      );
      await service.save(
        provider: ConnectionProvider.openAi,
        name: 'OpenAI',
        baseUrl: 'https://api.openai.com/v1',
        modelIds: const [],
      );
      expect(service.pairedHostKeys, {
        '192.168.1.10:11434',
        'api.openai.com:443',
      });
      await service.setEnabled(a.id, false);
      expect(service.pairedHostKeys, {'api.openai.com:443'});
    });

    test('a hosted provider key is never sent over plaintext', () async {
      final seen = <http.BaseRequest>[];
      final service = ConnectionService(
        client: MockClient((request) async {
          seen.add(request);
          return http.Response('{"data":[{"id":"m"}]}', 200);
        }),
      );
      await service.fetchAvailableModels(
        provider: ConnectionProvider.openAi,
        baseUrl: 'http://192.168.1.20:8080/v1',
        apiKey: 'sk-live-should-not-leak',
      );
      expect(seen.single.headers['authorization'], isNull);

      final saved = await service.save(
        provider: ConnectionProvider.openAi,
        name: 'LAN proxy',
        baseUrl: 'http://192.168.1.20:8080/v1',
        modelIds: const ['m'],
        apiKey: 'sk-live-should-not-leak',
      );
      final target = service.targetFor(saved.nodeId, 'm')!;
      expect(target.accessToken, isEmpty);

      // A local runtime's own key is scoped to that host and still sent.
      await service.fetchAvailableModels(
        provider: ConnectionProvider.erebrus,
        baseUrl: 'http://192.168.1.10:11434/v1',
        apiKey: 'ere_sk_node',
      );
      expect(seen.last.headers['authorization'], 'Bearer ere_sk_node');
      expect(
        ConnectionService.sendsApiKey(
          ConnectionProvider.openAi,
          Uri.parse('https://api.openai.com/v1'),
        ),
        isTrue,
      );
      // This device is local_plaintext even over https (A2).
      for (final base in [
        'https://127.0.0.1:8443/v1',
        'https://[::1]/v1',
        'https://[::ffff:127.0.0.1]/v1',
        'https://0.0.0.0/v1',
        'https://localhost/v1',
        'https://proxy.localhost/v1',
      ]) {
        expect(
          ConnectionService.sendsApiKey(
            ConnectionProvider.openAi,
            Uri.parse(base),
          ),
          isFalse,
          reason: base,
        );
      }
    });

    test('moving a connection to another origin drops its key', () async {
      final service = ConnectionService(
        client: MockClient((_) async => http.Response('{"data":[]}', 200)),
      );
      final saved = await service.save(
        provider: ConnectionProvider.erebrus,
        name: 'Node',
        baseUrl: 'http://192.168.1.10:11434/v1',
        modelIds: const [],
        apiKey: 'ere_sk_one',
      );
      expect(service.hasApiKey(saved.id), isTrue);
      await service.save(
        id: saved.id,
        provider: ConnectionProvider.erebrus,
        name: 'Node renamed',
        baseUrl: 'http://192.168.1.10:11434/v1/',
        modelIds: const [],
      );
      expect(service.hasApiKey(saved.id), isTrue);
      await service.save(
        id: saved.id,
        provider: ConnectionProvider.erebrus,
        name: 'Node',
        baseUrl: 'http://192.168.1.11:11434/v1',
        modelIds: const [],
      );
      expect(service.hasApiKey(saved.id), isFalse);
    });

    test('the probe address counts as paired only during the probe', () async {
      final service = ConnectionService();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        request.response.write('{"data":[{"id":"m1"}]}');
        await request.response.close();
      });
      final models = await service.fetchAvailableModels(
        provider: ConnectionProvider.llamaCpp,
        baseUrl: 'http://127.0.0.1:${server.port}/v1',
      );
      expect(models.map((m) => m.id), contains('m1'));
      expect(service.pairedHostKeys, isEmpty);
      await server.close(force: true);
    });
  });

  group('A2 local server bind', () {
    final lan = [_ip('192.168.1.42'), _ip('10.8.0.2')];

    test('loopback unless a present interface was chosen; never any', () {
      expect(resolveLocalServerBind(null, lan), InternetAddress.loopbackIPv4);
      expect(resolveLocalServerBind('', lan), InternetAddress.loopbackIPv4);
      expect(
        resolveLocalServerBind('0.0.0.0', lan),
        InternetAddress.loopbackIPv4,
      );
      expect(
        resolveLocalServerBind('127.0.0.1', lan),
        InternetAddress.loopbackIPv4,
      );
      expect(
        resolveLocalServerBind('192.168.1.99', lan),
        InternetAddress.loopbackIPv4,
      );
      expect(
        resolveLocalServerBind('garbage', lan),
        InternetAddress.loopbackIPv4,
      );
      expect(
        resolveLocalServerBind('192.168.1.42', lan).address,
        '192.168.1.42',
      );
    });
  });
}
