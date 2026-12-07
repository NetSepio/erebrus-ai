import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import 'quantum_path.dart';

/// What a path decision needs at the moment a request is sent.
class PathContext {
  const PathContext({
    required this.policy,
    required this.vpn,
    required this.pairedHosts,
    this.policyStale = false,
  });

  final QuantumPolicy policy;
  final VpnPathState vpn;

  /// [pairingKey]s of the hosts the user explicitly paired.
  final Set<String> pairedHosts;
  final bool policyStale;
}

typedef AddressResolver = Future<List<InternetAddress>> Function(String host);

/// Opens the TCP connection to the decided address.
typedef AddressConnector =
    Future<ConnectionTask<Socket>> Function(InternetAddress address, int port);

/// A request refused by [selectPath]. No byte of it reached the network.
class PathBlockedException implements Exception {
  PathBlockedException(this.decision, this.url);

  final PathDecision decision;
  final Uri url;

  String get reason => decision.reason ?? PathReason.insecureTransport;

  String get message {
    final where = '${url.host}:${effectivePort(url)}';
    return switch (reason) {
      PathReason.notPaired =>
        '$reason: $where is not paired with this device. Add it in Settings → Connections first.',
      PathReason.localPlaintextDisabled =>
        '$reason: your workspace does not allow unencrypted requests to local devices.',
      PathReason.pqUnavailable =>
        '$reason: your workspace requires a post-quantum VPN tunnel for remote models, and none is up.',
      _ =>
        '$reason: refusing an unencrypted request to $where. Use https, or pair a device on your network.',
    };
  }

  @override
  String toString() => message;
}

/// An HTTP client that decides the path (A1) before every connection and
/// dials only an address it decided on.
///
/// For each request it resolves the host once, runs [selectPath] on each
/// answer in order, and connects to the first allowed address. That exact
/// address is dialled (a DNS answer that changes later is never used), the
/// connection is not pooled or reused, and redirects come back here to be
/// decided again. A blocked request throws [PathBlockedException] before any
/// socket is opened.
///
/// TLS is verified against the URL's host name, as a normal client would.
class PathSelectingClient extends http.BaseClient {
  /// Marks `authorization` / `x-api-key` as a hosted provider key. Removed,
  /// together with those headers, when the dialled address is this device.
  /// Never sent on the wire.
  static const hostedCredentialHeader = 'x-erebrus-hosted-credential';

  PathSelectingClient({
    required this._context,
    AddressResolver? resolve,
    this._securityContext,
    this.connectionTimeout = const Duration(seconds: 10),
    @visibleForTesting AddressConnector? connector,
  }) : _resolve = resolve ?? defaultResolve,
       _connect = connector ?? _defaultConnect;

  final PathContext Function() _context;
  final AddressResolver _resolve;
  final AddressConnector _connect;
  final SecurityContext? _securityContext;
  final Duration connectionTimeout;

  final Map<HttpClient, _LiveConnection> _live = {};
  bool _closed = false;

  PathDecision? _lastDecision;

  /// The decision for the most recent request this client sent or refused.
  PathDecision? get lastDecision => _lastDecision;

  void resetLastDecision() => _lastDecision = null;

  static Future<ConnectionTask<Socket>> _defaultConnect(
    InternetAddress address,
    int port,
  ) => Socket.startConnect(address, port);

  static Future<List<InternetAddress>> defaultResolve(String host) async {
    final literal = InternetAddress.tryParse(host);
    if (literal != null) return [literal];
    return InternetAddress.lookup(host);
  }

  static const _redirectStatuses = {301, 302, 303, 307, 308};

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (_closed) throw http.ClientException('Client is closed', request.url);
    final follow =
        request.followRedirects &&
        (request.method == 'GET' || request.method == 'HEAD');
    var current = request;
    var downgraded = false;
    for (var hop = 0; ; hop++) {
      final response = await _sendOnce(current, downgraded: downgraded);
      final location = response.headers['location'];
      if (!follow ||
          location == null ||
          !_redirectStatuses.contains(response.statusCode)) {
        return response;
      }
      if (hop >= request.maxRedirects) {
        await response.stream.drain<void>();
        throw http.ClientException('Redirect limit exceeded', current.url);
      }
      final next = current.url.resolve(location);
      await response.stream.drain<void>();
      if (current.url.scheme.toLowerCase() == 'https' &&
          next.scheme.toLowerCase() == 'http') {
        downgraded = true;
      }
      current = _redirected(current, next);
    }
  }

  /// A redirect is a new request to a new destination. Credentials stay with
  /// the origin they were given for.
  http.Request _redirected(http.BaseRequest from, Uri to) {
    final sameOrigin =
        from.url.scheme == to.scheme &&
        from.url.host == to.host &&
        effectivePort(from.url) == effectivePort(to);
    final next = http.Request(from.method, to)
      ..followRedirects = false
      ..maxRedirects = from.maxRedirects;
    from.headers.forEach((name, value) {
      final lower = name.toLowerCase();
      if (!sameOrigin &&
          (lower == 'authorization' ||
              lower == 'x-api-key' ||
              lower == 'cookie')) {
        return;
      }
      next.headers[name] = value;
    });
    return next;
  }

  Future<http.StreamedResponse> _sendOnce(
    http.BaseRequest request, {
    required bool downgraded,
  }) async {
    final ctx = _context();
    final url = request.url;
    final port = effectivePort(url);

    List<InternetAddress> addresses;
    try {
      addresses = await _resolve(url.host);
    } on Object catch (error) {
      throw http.ClientException('Could not resolve ${url.host}: $error', url);
    }
    if (addresses.isEmpty) {
      throw http.ClientException('No address for ${url.host}', url);
    }

    // Decide every answer first; only allowed addresses are ever dialled.
    final candidates = <(InternetAddress, PathDecision)>[];
    PathDecision? firstBlocked;
    for (final address in addresses) {
      final decision = selectPath(
        destination: url,
        address: address,
        policy: ctx.policy,
        vpn: ctx.vpn,
        pairedHosts: ctx.pairedHosts,
        downgraded: downgraded,
      ).withStale(ctx.policyStale);
      if (decision.allowed) {
        candidates.add((address, decision));
      } else {
        firstBlocked ??= decision;
      }
    }
    if (candidates.isEmpty) {
      _lastDecision = firstBlocked;
      throw PathBlockedException(firstBlocked!, url);
    }
    _lastDecision = candidates.first.$2;

    final secure = url.scheme.toLowerCase() == 'https';
    final live = _LiveConnection(
      url: url,
      address: candidates.first.$1,
      downgraded: downgraded,
      path: candidates.first.$2.path,
    );
    final client = HttpClient(context: _securityContext)
      ..findProxy = ((_) => 'DIRECT')
      ..connectionTimeout = connectionTimeout
      ..connectionFactory = (uri, proxyHost, proxyPort) async {
        // This client exists for one decided origin.
        if (uri.host != url.host ||
            effectivePort(uri) != port ||
            uri.scheme.toLowerCase() != url.scheme.toLowerCase()) {
          throw PathBlockedException(
            PathDecision(
              path: InferencePath.blocked,
              allowed: false,
              reason: PathReason.insecureTransport,
              policyVersion: ctx.policy.policyVersion,
            ),
            uri,
          );
        }
        ConnectionTask<Socket>? attempt;
        var cancelled = false;
        Future<Socket> connect() async {
          // Like any client, try the allowed answers in order until one
          // accepts the TCP connection. Each was decided on its own.
          // Credential headers change only for the attempt that is returned.
          // A TLS failure is final: the next address must not inherit a
          // request already adjusted for this one.
          Object? lastError;
          for (final (address, decision) in candidates) {
            if (cancelled) break;
            final Socket socket;
            try {
              attempt = await _connect(address, port);
              socket = await attempt!.socket.timeout(
                connectionTimeout,
                onTimeout: () {
                  attempt?.cancel();
                  throw SocketException(
                    'Connection timed out',
                    address: address,
                    port: port,
                  );
                },
              );
            } on SocketException catch (error) {
              lastError = error;
              continue;
            }
            live
              ..address = address
              ..path = decision.path
              ..socket = socket;
            _lastDecision = decision;
            // A2: a third-party model key must not reach local_plaintext.
            // A pairing credential has no marker and is left in place.
            if (decision.path == InferencePath.localPlaintext &&
                request.headers.containsKey(hostedCredentialHeader)) {
              request.headers.remove('authorization');
              request.headers.remove('x-api-key');
            }
            request.headers.remove(hostedCredentialHeader);
            if (!secure) return socket;
            // TLS is verified against the URL host, never the IP.
            try {
              final tls = await SecureSocket.secure(
                socket,
                host: url.host,
                context: _securityContext,
              );
              live.socket = tls;
              return tls;
            } catch (_) {
              try {
                socket.destroy();
              } on Object {
                // The handshake already closed it.
              }
              rethrow;
            }
          }
          throw lastError ??
              SocketException('Connection cancelled', port: port);
        }

        return ConnectionTask.fromSocket(connect(), () {
          cancelled = true;
          attempt?.cancel();
        });
      };
    _live[client] = live;

    request
      ..persistentConnection = false
      ..followRedirects = false;
    try {
      final response = await IOClient(client).send(request);
      // Shut down once this response ends; no other request uses it.
      client.close();
      return http.StreamedResponse(
        response.stream.transform(
          StreamTransformer.fromHandlers(
            handleDone: (sink) {
              _live.remove(client);
              sink.close();
            },
            handleError: (error, stack, sink) {
              _live.remove(client);
              sink.addError(error, stack);
            },
          ),
        ),
        response.statusCode,
        contentLength: response.contentLength,
        request: response.request,
        headers: response.headers,
        isRedirect: response.isRedirect,
        persistentConnection: false,
        reasonPhrase: response.reasonPhrase,
      );
    } catch (_) {
      _live.remove(client);
      client.close(force: true);
      rethrow;
    }
  }

  /// Decides every open connection again with the current context and ends
  /// (mid-stream included) each one that is now blocked or would take a
  /// different path, e.g. after the tunnel dropped or policy changed.
  /// Returns how many were ended.
  int revalidate() {
    final ctx = _context();
    var ended = 0;
    for (final entry in _live.entries.toList()) {
      final live = entry.value;
      final decision = selectPath(
        destination: live.url,
        address: live.address,
        policy: ctx.policy,
        vpn: ctx.vpn,
        pairedHosts: ctx.pairedHosts,
        downgraded: live.downgraded,
      );
      if (decision.allowed && decision.path == live.path) continue;
      _end(entry.key);
      ended++;
    }
    return ended;
  }

  /// Ends every connection this client has open, mid-stream included.
  void invalidate() {
    for (final client in _live.keys.toList()) {
      _end(client);
    }
  }

  void _end(HttpClient client) {
    final live = _live.remove(client);
    // Destroying the socket ends a response that is already streaming.
    live?.socket?.destroy();
    client.close(force: true);
  }

  @override
  void close() {
    _closed = true;
    invalidate();
  }
}

class _LiveConnection {
  _LiveConnection({
    required this.url,
    required this.address,
    required this.downgraded,
    required this.path,
  });

  final Uri url;

  /// The address dialled (the first candidate until one connects).
  InternetAddress address;
  final bool downgraded;
  InferencePath path;

  /// The connected socket, once there is one.
  Socket? socket;
}
