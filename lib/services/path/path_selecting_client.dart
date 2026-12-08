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
/// For each request it resolves the host once, then runs [selectPath] on
/// each answer under the policy in force at that moment. It dials only the
/// allowed answers, in order and staggered as dart:io does for a host name,
/// and uses the first that connects. That exact address is dialled (a DNS
/// answer that changes later is never used), it is decided again once
/// connected, the connection is not pooled or reused, and redirects come back
/// here to be decided again. A blocked request throws [PathBlockedException]
/// before any byte of it is sent.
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

  /// How long an address may take to connect before the next one is tried
  /// alongside it. dart:io uses the same delay for a host name.
  static const _attemptDelay = Duration(milliseconds: 250);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (_closed) throw http.ClientException('Client is closed', request.url);
    final follow =
        request.followRedirects &&
        (request.method == 'GET' || request.method == 'HEAD');
    var current = request;
    var downgraded = false;
    // Read before the first hop, which removes the marker. A same-origin
    // redirect keeps it, so a hop that resolves to this device still drops
    // the key.
    final hosted = request.headers.containsKey(hostedCredentialHeader);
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
      current = _redirected(current, next, hosted: hosted);
    }
  }

  /// A redirect is a new request to a new destination. Credentials stay with
  /// the origin they were given for, and keep the hosted-key marker there.
  http.Request _redirected(
    http.BaseRequest from,
    Uri to, {
    required bool hosted,
  }) {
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
    if (sameOrigin && hosted) next.headers[hostedCredentialHeader] = '1';
    return next;
  }

  Future<http.StreamedResponse> _sendOnce(
    http.BaseRequest request, {
    required bool downgraded,
  }) async {
    final url = request.url;
    final port = effectivePort(url);

    // A refusal that no address could change is made before the lookup, so
    // a refused host name is never resolved.
    final before = _context();
    final early = refuseWithoutAddress(
      destination: url,
      policy: before.policy,
      downgraded: downgraded,
    )?.withStale(before.policyStale);
    if (early != null) {
      _lastDecision = early;
      throw PathBlockedException(early, url);
    }

    List<InternetAddress> addresses;
    try {
      addresses = await _resolve(url.host);
    } on Object catch (error) {
      throw http.ClientException('Could not resolve ${url.host}: $error', url);
    }
    if (addresses.isEmpty) {
      throw http.ClientException('No address for ${url.host}', url);
    }
    // Read after the lookup, so a policy that changed during it applies.
    final ctx = _context();

    // Decide every answer first; only allowed addresses are ever dialled.
    final allowed = <(InternetAddress, PathDecision)>[];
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
        allowed.add((address, decision));
      } else {
        firstBlocked ??= decision;
      }
    }
    // The tunnel is preferred: pq_tunnel answers are dialled first, then
    // tunnel, then the rest, each group in DNS order.
    final candidates = [
      for (var rank = 0; rank < 3; rank++)
        ...allowed.where((c) => _preference(c.$2.path) == rank),
    ];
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
        final attempts = _ConnectAttempts();
        Future<Socket> connect() async {
          final (socket, address, dialled) = await _connectFirst(
            candidates,
            port,
            attempts,
          );
          // dart:io gave up (the connection timeout) while this connected.
          if (attempts.cancelled) {
            socket.destroy();
            throw SocketException(
              'Connection cancelled',
              address: address,
              port: port,
            );
          }
          // The policy or the tunnel may have changed while this connected.
          // Credential headers change only for the attempt that is used.
          final now = _context();
          final decision = selectPath(
            destination: url,
            address: address,
            policy: now.policy,
            vpn: now.vpn,
            pairedHosts: now.pairedHosts,
            downgraded: downgraded,
          ).withStale(now.policyStale);
          _lastDecision = decision;
          if (!decision.allowed) {
            socket.destroy();
            throw PathBlockedException(decision, url);
          }
          // The socket was opened on the path decided when it was dialled.
          // If a tunnel came up or went down since, that path no longer
          // describes it: it is not relabelled, the request is retried with
          // a new decision.
          if (decision.path != dialled.path) {
            socket.destroy();
            throw SocketException(
              'The network path changed while connecting; try again',
              address: address,
              port: port,
            );
          }
          live
            ..address = address
            ..path = decision.path
            ..socket = socket;
          // A2: a third-party model key must not reach local_plaintext.
          // A pairing credential has no marker and is left in place.
          if (decision.path == InferencePath.localPlaintext &&
              request.headers.containsKey(hostedCredentialHeader)) {
            request.headers.remove('authorization');
            request.headers.remove('x-api-key');
          }
          request.headers.remove(hostedCredentialHeader);
          if (!secure) return socket;
          // TLS is verified against the URL host, never the IP. A TLS failure
          // is final: the next address must not inherit a request already
          // adjusted for this one.
          try {
            final tls = await SecureSocket.secure(
              socket,
              host: url.host,
              context: _securityContext,
            );
            if (attempts.cancelled) {
              tls.destroy();
              throw SocketException(
                'Connection cancelled',
                address: address,
                port: port,
              );
            }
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

        // dart:io cancels the task when its connection timeout fires and
        // never looks at the socket again. An attempt that already won is
        // closed by connect() once its handshake ends (dart:io gives no way
        // to abort a TLS handshake in progress: SecureSocket.secure detaches
        // the socket it was given).
        return ConnectionTask.fromSocket(connect(), attempts.cancel);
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
        _tracked(response.stream, client),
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

  /// [body], which stops counting as an open connection once it ends, fails
  /// or its listener cancels.
  Stream<List<int>> _tracked(Stream<List<int>> body, HttpClient client) {
    late final StreamSubscription<List<int>> source;
    final out = StreamController<List<int>>(sync: true);
    out
      ..onListen = () {
        source = body.listen(
          out.add,
          onError: (Object error, StackTrace stack) {
            _live.remove(client);
            out.addError(error, stack);
          },
          onDone: () {
            _live.remove(client);
            out.close();
          },
        );
      }
      ..onPause = (() => source.pause())
      ..onResume = (() => source.resume())
      ..onCancel = () {
        _live.remove(client);
        return source.cancel();
      };
    return out.stream;
  }

  static int _preference(InferencePath path) => switch (path) {
    InferencePath.pqTunnel => 0,
    InferencePath.tunnel => 1,
    _ => 2,
  };

  /// Connects to the first of [candidates] that accepts TCP. As dart:io does
  /// for a host name (Happy Eyeballs, RFC 8305), the next address is tried
  /// [_attemptDelay] after the previous attempt started, or at once when it
  /// fails, so an address that hangs (broken IPv6, say) does not use up the
  /// whole [connectionTimeout], which bounds the connection as a whole. The
  /// other attempts are cancelled once one connects.
  ///
  /// Only addresses on the same path race. One on a less preferred path
  /// starts after every attempt ahead of it has failed, so a slower
  /// pq_tunnel address is not beaten by a faster public_tls one. Returns the
  /// winner with the decision it was dialled under.
  Future<(Socket, InternetAddress, PathDecision)> _connectFirst(
    List<(InternetAddress, PathDecision)> candidates,
    int port,
    _ConnectAttempts attempts,
  ) {
    final done = Completer<(Socket, InternetAddress, PathDecision)>();
    var next = 0;
    var running = 0;
    InferencePath? runningPath;
    Object? lastError;

    void settle() {
      if (done.isCompleted || running > 0) return;
      if (next < candidates.length && !attempts.cancelled) return;
      done.completeError(
        lastError ?? SocketException('Connection cancelled', port: port),
      );
    }

    late final void Function() startNext;

    Future<void> attempt(InternetAddress address, PathDecision decision) async {
      var failed = false;
      try {
        final task = await _connect(address, port);
        attempts.add(task);
        final socket = await task.socket;
        if (done.isCompleted || attempts.cancelled) {
          socket.destroy();
          return;
        }
        attempts.keepOnly(task);
        done.complete((socket, address, decision));
      } on SocketException catch (error) {
        lastError = error;
        failed = true;
      } catch (error, stack) {
        if (!done.isCompleted) {
          attempts.cancel();
          done.completeError(error, stack);
        }
      } finally {
        running--;
        // After the count drops, so a less preferred address may start once
        // the last attempt ahead of it has failed.
        if (failed && !done.isCompleted) startNext();
        settle();
      }
    }

    startNext = () {
      attempts.stagger?.cancel();
      if (done.isCompleted || attempts.cancelled || next >= candidates.length) {
        settle();
        return;
      }
      final (address, decision) = candidates[next];
      // A less preferred path waits for the attempts still running.
      if (running > 0 && decision.path != runningPath) return;
      next++;
      running++;
      runningPath = decision.path;
      if (next < candidates.length &&
          candidates[next].$2.path == decision.path) {
        attempts.stagger = Timer(_attemptDelay, startNext);
      }
      unawaited(attempt(address, decision));
    };

    startNext();
    return done.future;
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

/// The TCP attempts for one connection. Cancelling ends every attempt still
/// running and starts no more.
class _ConnectAttempts {
  final List<ConnectionTask<Socket>> _tasks = [];
  Timer? stagger;
  bool cancelled = false;

  void add(ConnectionTask<Socket> task) {
    if (cancelled) {
      task.cancel();
    } else {
      _tasks.add(task);
    }
  }

  /// [winner] connected: the others are cancelled, and a later [cancel]
  /// leaves it alone.
  void keepOnly(ConnectionTask<Socket> winner) {
    stagger?.cancel();
    for (final task in _tasks) {
      if (!identical(task, winner)) task.cancel();
    }
    _tasks.clear();
  }

  void cancel() {
    cancelled = true;
    stagger?.cancel();
    for (final task in _tasks) {
      task.cancel();
    }
    _tasks.clear();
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
