import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bonsoir/bonsoir.dart';
import 'package:flutter/foundation.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:uuid/uuid.dart';

import '../data/catalog_service.dart';
import '../platform/secure_storage.dart';
import 'inference_contract.dart';
import 'inference_service.dart';
import 'imported_model_service.dart';
import 'mdns_config.dart';
import 'model_download_service.dart';
import 'model_package_service.dart';

bool isPublicLocalServerMetadataRequest(String method, String path) =>
    method == 'GET' && path == 'health';

const int kMaxLocalServerPayloadBytes = 10 * 1024 * 1024;

class LocalServerPayloadTooLarge implements Exception {
  const LocalServerPayloadTooLarge();
}

Future<String> readBoundedLocalServerBody(
  Request request, {
  int maxBytes = kMaxLocalServerPayloadBytes,
}) async {
  if (request.contentLength != null && request.contentLength! > maxBytes) {
    throw const LocalServerPayloadTooLarge();
  }

  final body = BytesBuilder(copy: false);
  var received = 0;
  await for (final chunk in request.read()) {
    received += chunk.length;
    if (received > maxBytes) throw const LocalServerPayloadTooLarge();
    body.add(chunk);
  }
  return utf8.decode(body.takeBytes());
}

Future<String> loadOrCreateLocalServerApiKey({
  required Future<String?> Function() secureRead,
  required Future<void> Function(String value) secureWrite,
  required Future<String?> Function() fallbackRead,
  required Future<void> Function(String value) fallbackWrite,
  required Future<void> Function() fallbackDelete,
  required String Function() generate,
}) async {
  var secureAvailable = true;
  String? key;
  try {
    key = await secureRead();
  } catch (_) {
    secureAvailable = false;
  }
  if (key != null && key.isNotEmpty) return key;

  final fallbackKey = await fallbackRead();
  if (fallbackKey != null && fallbackKey.isNotEmpty) {
    if (secureAvailable) {
      try {
        await secureWrite(fallbackKey);
        await fallbackDelete();
      } catch (_) {
        // Keep the fallback until secure storage becomes available.
      }
    }
    return fallbackKey;
  }

  key = generate();
  if (secureAvailable) {
    try {
      await secureWrite(key);
      return key;
    } catch (_) {
      // Persist below so the key never exists only in process memory.
    }
  }
  await fallbackWrite(key);
  return key;
}

/// Which credential authenticated a local server request.
enum LocalServerCredential {
  /// The persistent key shown in the Pair sheet and its QR code.
  apiKey,

  /// The short-lived token advertised to the whole LAN over mDNS.
  lanToken,
}

const _credentialContextKey = 'erebrus.credential';

/// The credential [localServerAuthMiddleware] accepted for [request].
LocalServerCredential? localServerCredentialOf(Request request) =>
    request.context[_credentialContextKey] as LocalServerCredential?;

/// Lets through `GET /health`, and any other request whose bearer token is
/// the persistent [apiKey] or the mDNS [lanAccessToken], recording which.
Middleware localServerAuthMiddleware({
  required String Function() apiKey,
  required String? Function() lanAccessToken,
}) => (Handler inner) => (Request request) async {
  if (isPublicLocalServerMetadataRequest(request.method, request.url.path)) {
    return inner(request);
  }
  final auth = request.headers['authorization'] ?? '';
  final token = auth.startsWith('Bearer ') ? auth.substring(7).trim() : '';
  final key = apiKey();
  final lan = lanAccessToken() ?? '';
  final credential = token.isEmpty
      ? null
      : token == key
      ? LocalServerCredential.apiKey
      : token == lan
      ? LocalServerCredential.lanToken
      : null;
  if (credential == null) {
    return Response.unauthorized(
      json.encode({
        'error': {'message': 'Invalid API key', 'type': 'authentication_error'},
      }),
    );
  }
  return inner(request.change(context: {_credentialContextKey: credential}));
};

/// Allows each client [maxRequests] requests per [window].
///
/// A client is the remote address of its connection, which it can't choose,
/// never a header it sends. Runs after authentication, so only clients that
/// hold a credential are counted, and clients with no recent request are
/// forgotten.
class LocalServerRateLimiter {
  LocalServerRateLimiter({
    this.maxRequests = 60,
    this.window = const Duration(minutes: 1),
    @visibleForTesting DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final int maxRequests;
  final Duration window;
  final DateTime Function() _now;
  final Map<String, List<int>> _requests = {};

  /// Clients with a request inside the window.
  @visibleForTesting
  int get trackedClients => _requests.length;

  /// Counts a request from [client]. False when it is over the limit.
  bool allow(String client) {
    final now = _now().millisecondsSinceEpoch;
    final windowMs = window.inMilliseconds;
    _requests.removeWhere((_, times) {
      times.removeWhere((time) => now - time >= windowMs);
      return times.isEmpty;
    });
    final times = _requests.putIfAbsent(client, () => []);
    if (times.length >= maxRequests) return false;
    times.add(now);
    return true;
  }

  Middleware get middleware => (Handler inner) => (Request request) async {
    final connection = request.context['shelf.io.connection_info'];
    final client = connection is HttpConnectionInfo
        ? connection.remoteAddress.address
        : 'unknown';
    if (!allow(client)) {
      return Response(
        429,
        body: json.encode({
          'error': {
            'message':
                'Rate limit exceeded. Maximum $maxRequests requests per minute.',
            'type': 'rate_limit_error',
          },
        }),
        headers: {
          'content-type': 'application/json',
          'retry-after': '${window.inSeconds}',
        },
      );
    }
    return inner(request);
  };
}

/// The conversation in an OpenAI-style `messages` list: the last system
/// message, the user and assistant turns before the last user message, and
/// that message as the prompt. Other roles (tool results, developer notes)
/// are dropped, and only the most recent [maxTurns] turns, at most
/// [maxChars] characters in all, are kept.
({String system, List<InferenceMessage> history, String prompt})
parseLocalServerChat(
  Object? messages, {
  int maxTurns = 64,
  int maxChars = 256 * 1024,
}) {
  var system = '';
  final turns = <InferenceMessage>[];
  for (final raw in messages is List ? messages : const []) {
    if (raw is! Map) continue;
    final role = raw['role'];
    final content = _messageText(raw['content']);
    if (role == 'system') {
      system = content;
    } else if (role == 'user' || role == 'assistant') {
      turns.add(InferenceMessage(role: role as String, content: content));
    }
  }
  final last = turns.lastIndexWhere((turn) => turn.role == 'user');
  if (last < 0) return (system: system, history: const [], prompt: '');
  final prompt = turns[last].content;
  var history = turns.sublist(0, last);
  if (history.length > maxTurns) {
    history = history.sublist(history.length - maxTurns);
  }
  var chars = history.fold<int>(0, (sum, turn) => sum + turn.content.length);
  while (history.isNotEmpty && chars > maxChars) {
    chars -= history.first.content.length;
    history = history.sublist(1);
  }
  return (system: system, history: history, prompt: prompt);
}

/// A message's text: a string, or the text parts of a content array.
String _messageText(Object? content) => switch (content) {
  final String text => text,
  final List parts => [
    for (final part in parts)
      if (part is Map && part['type'] == 'text' && part['text'] is String)
        part['text'] as String,
  ].join('\n'),
  _ => '',
};

/// The address the local server listens on (docs/PQ_PLAN.md A2): loopback,
/// unless the user chose one of this device's interface addresses and that
/// address is still present. Never all interfaces.
InternetAddress resolveLocalServerBind(
  String? chosen,
  Iterable<InternetAddress> interfaceAddresses,
) {
  final wanted = chosen == null ? null : InternetAddress.tryParse(chosen);
  if (wanted == null || wanted.isLoopback) return InternetAddress.loopbackIPv4;
  for (final address in interfaceAddresses) {
    if (address.address == wanted.address) return address;
  }
  return InternetAddress.loopbackIPv4;
}

/// One choice for "Listen on" in settings.
class LocalServerInterface {
  const LocalServerInterface({required this.name, required this.address});

  final String name;
  final String address;
}

/// A real OpenAI-compatible HTTP server that runs on the device.
///
/// This is the concrete replacement for the mocked "serving on LAN" state.
/// It exposes `/v1/models` and `/v1/chat/completions` and advertises the
/// node over mDNS (`_erebrusai._tcp`) so other devices can discover it.
///
/// GGUF inference is delegated to the same in-process llama.cpp runtime used by
/// the local chat UI.
class LocalServerService extends ChangeNotifier {
  LocalServerService._();
  static final LocalServerService _instance = LocalServerService._();
  static LocalServerService get instance => _instance;

  HttpServer? _server;
  BonsoirBroadcast? _broadcast;
  Set<String> _advertisedModelIds = const {};
  Timer? _advertisementTimer;
  Future<void>? _advertisementRefresh;
  String? _apiKey;
  String? _lanAccessToken;
  String? _baseUrl;
  MdnsNodeIdentity? _identity;
  int _port = 11434;
  InternetAddress? _boundAddress;
  bool _bindFellBack = false;

  static const bindPreferenceKey = 'local_server_bind_address';

  /// Whether the server is currently accepting connections.
  bool get isRunning => _server != null;

  /// The port the server is listening on, or the default if not running.
  int get port => _port;

  /// The address it listens on while running.
  InternetAddress? get boundAddress => _boundAddress;

  /// The chosen interface address was not on this device at start, so the
  /// server listens on loopback only.
  bool get bindFellBack => _bindFellBack;

  /// Listening where other devices can reach it.
  bool get reachableFromNetwork =>
      _boundAddress != null && !_boundAddress!.isLoopback;

  /// Status text for a running server. It names the reach the bind actually
  /// gives: the default is this device only, with no mDNS advertisement.
  String get servingLabel =>
      reachableFromNetwork ? 'Serving on LAN' : 'Serving on this device only';

  /// `PORT n · MDNS ON|OFF` for a running server.
  String get portLabel =>
      'PORT $_port · MDNS ${reachableFromNetwork ? 'ON' : 'OFF'}';

  /// The user's choice: an interface address, or null for this device only.
  Future<String?> chosenBindAddress() async {
    final value = (await SharedPreferences.getInstance()).getString(
      bindPreferenceKey,
    );
    return (value == null || value.isEmpty) ? null : value;
  }

  /// Saves the choice (null: this device only) and restarts a running
  /// server on it.
  Future<void> setBindAddress(String? address) async {
    final prefs = await SharedPreferences.getInstance();
    if (address == null || address.isEmpty) {
      await prefs.remove(bindPreferenceKey);
    } else {
      await prefs.setString(bindPreferenceKey, address);
    }
    notifyListeners();
    if (isRunning) {
      final port = _port;
      await stop();
      await start(port: port);
    }
  }

  /// IPv4 addresses on this device's network interfaces, for "Listen on".
  static Future<List<LocalServerInterface>> availableInterfaces() async {
    final out = <LocalServerInterface>[];
    try {
      for (final iface in await NetworkInterface.list(
        includeLoopback: false,
        type: InternetAddressType.IPv4,
      )) {
        for (final addr in iface.addresses) {
          if (addr.isLoopback) continue;
          out.add(
            LocalServerInterface(name: iface.name, address: addr.address),
          );
        }
      }
    } catch (e) {
      debugPrint('[Server] interface list failed: $e');
    }
    return out;
  }

  /// The API key clients must send in the `Authorization` header.
  Future<String> get apiKey async {
    if (_apiKey != null) return _apiKey!;
    const storageKey = 'erebrus_local_api_key';
    final key = await loadOrCreateLocalServerApiKey(
      secureRead: () => ErebrusSecureStorage.instance.read(key: storageKey),
      secureWrite: (value) =>
          ErebrusSecureStorage.instance.write(key: storageKey, value: value),
      fallbackRead: () async =>
          (await SharedPreferences.getInstance()).getString(storageKey),
      fallbackWrite: (value) async {
        final stored = await (await SharedPreferences.getInstance()).setString(
          storageKey,
          value,
        );
        if (!stored) throw StateError('Could not persist local server API key');
      },
      fallbackDelete: () async {
        await (await SharedPreferences.getInstance()).remove(storageKey);
      },
      generate: () =>
          'ere_sk_${const Uuid().v4().replaceAll('-', '').substring(0, 24)}',
    );
    _apiKey = key;
    return key;
  }

  /// Best-effort URL for this node, e.g. `http://192.168.1.42:11434`.
  String? get baseUrl => _baseUrl;

  /// Models whose metadata is intentionally visible to peers while serving.
  Set<String> get sharedModelIds => isRunning ? _servableModelIds : const {};

  Set<String> get _servableModelIds => {
    ...ModelDownloadService.instance.completed,
    ...ModelPackageService.instance.installed
        .where((record) => record.runnable)
        .map((record) => record.modelId),
    ...ImportedModelService.instance.models.map((record) => record.id),
  };

  /// Starts the HTTP server and begins mDNS advertising.
  Future<void> start({int port = 11434}) async {
    if (_server != null) return;
    _port = port;

    await apiKey;
    // This capability is intentionally short-lived. Peers discover it through
    // the same local-only mDNS advertisement as the server, while manually
    // paired clients can continue using the persistent API key.
    _lanAccessToken =
        'ere_lan_${const Uuid().v4().replaceAll('-', '').substring(0, 24)}';
    _identity = await loadMdnsNodeIdentity();
    try {
      final chosen = await chosenBindAddress();
      final interfaces = await availableInterfaces();
      final bind = resolveLocalServerBind(
        chosen,
        interfaces.map((i) => InternetAddress(i.address)),
      );
      _bindFellBack = chosen != null && bind.isLoopback;
      _server = await shelf_io.serve(_handler, bind, port, shared: true);
      _boundAddress = bind;
      _baseUrl = Uri(scheme: 'http', host: bind.address, port: port).toString();
      // Advertise only when another device could connect.
      if (!bind.isLoopback) {
        await _startBroadcast(port);
        ModelDownloadService.instance.addListener(_sharedModelsChanged);
        ModelPackageService.instance.addListener(_sharedModelsChanged);
        ImportedModelService.instance.addListener(_sharedModelsChanged);
      }
      notifyListeners();
      debugPrint('[Server] listening on $baseUrl');
    } catch (e) {
      debugPrint('[Server] could not start: $e');
      _server = null;
      _baseUrl = null;
      _boundAddress = null;
      _lanAccessToken = null;
      rethrow;
    }
  }

  /// Stops the server and mDNS broadcast.
  Future<void> stop() async {
    ModelDownloadService.instance.removeListener(_sharedModelsChanged);
    ModelPackageService.instance.removeListener(_sharedModelsChanged);
    ImportedModelService.instance.removeListener(_sharedModelsChanged);
    _advertisementTimer?.cancel();
    _advertisementTimer = null;
    await _advertisementRefresh;
    await _broadcast?.stop();
    _broadcast = null;
    _advertisedModelIds = const {};
    await _server?.close();
    _server = null;
    _baseUrl = null;
    _boundAddress = null;
    _lanAccessToken = null;
    _bindFellBack = false;
    notifyListeners();
  }

  final _rateLimiter = LocalServerRateLimiter();

  /// The request pipeline with [apiKey] and [lanAccessToken] in force, for
  /// tests that send requests without binding a socket.
  @visibleForTesting
  Handler debugHandler({required String apiKey, String? lanAccessToken}) {
    _apiKey = apiKey;
    _lanAccessToken = lanAccessToken;
    return _handler;
  }

  Handler get _handler {
    final pipeline = const Pipeline()
        .addMiddleware(_corsMiddleware)
        .addMiddleware(_payloadLimitMiddleware)
        .addMiddleware(
          localServerAuthMiddleware(
            apiKey: () => _apiKey ?? '',
            lanAccessToken: () => _lanAccessToken,
          ),
        )
        .addMiddleware(_rateLimiter.middleware)
        .addHandler(_router);
    return pipeline;
  }

  Future<Response> _router(Request request) async {
    final path = request.url.path;
    final method = request.method;

    if (method == 'GET' && path == 'health') {
      final package = await PackageInfo.fromPlatform();
      return _jsonResponse({
        'status': 'ok',
        'name': 'Erebrus AI',
        'version': package.version,
        'inference_ready': true,
        'loaded_model': InferenceService.instance.hasLoadedModel
            ? InferenceService.instance.activeModelId
            : null,
        'model_control': true,
      });
    }

    if (method == 'GET' && path == 'v1/models') {
      final ids = _servableModelIds;
      final byId = {for (final e in CatalogService.entries) e.id: e};
      final models = ids.map((id) {
        final imported = ImportedModelService.instance.byId(id);
        final catalog = byId[id];
        return {
          'id': id,
          'object': 'model',
          'created': DateTime.now().millisecondsSinceEpoch ~/ 1000,
          'owned_by': imported == null ? 'erebrus-ai' : 'local-user',
          'name': imported?.name ?? catalog?.name ?? id,
          'parameter_b': imported?.parameterB ?? catalog?.parameterB ?? 0,
          'architecture': imported?.architecture ?? catalog?.family ?? '',
          'format':
              imported?.format ?? catalog?.preferredVariant?.format ?? 'gguf',
          'quantization': imported?.quantization ?? catalog?.quant ?? '',
          'status': {'value': _modelState(id)},
          'loaded': _modelState(id) == 'loaded',
        };
      }).toList();
      return _jsonResponse({'object': 'list', 'data': models});
    }

    if (method == 'POST' &&
        (path == 'v1/models/load' || path == 'v1/models/unload')) {
      return _handleModelControl(request, load: path == 'v1/models/load');
    }

    if (method == 'POST' && path == 'v1/chat/completions') {
      return _handleChatCompletion(request);
    }

    return Response.notFound(json.encode({'error': 'Not found'}));
  }

  static String _modelState(String id) {
    final inference = InferenceService.instance;
    if (inference.activeModelId != id) return 'unloaded';
    if (inference.isLoading) return 'loading';
    return inference.hasLoadedModel ? 'loaded' : 'unloaded';
  }

  /// `POST /v1/models/load` and `/v1/models/unload` with `{"model": id}`,
  /// matching llama-server's router-mode contract so any client can manage
  /// which model this node keeps in memory.
  Future<Response> _handleModelControl(
    Request request, {
    required bool load,
  }) async {
    // The mDNS token reaches anyone on the network, and loading the largest
    // model can run this device out of memory. Only a paired client may.
    if (localServerCredentialOf(request) != LocalServerCredential.apiKey) {
      return _jsonResponse({
        'error': {
          'message':
              'Loading and unloading models on this device needs its API '
              'key. On the serving device, open Settings → Local server → '
              'Pair, and pair with its QR code or key.',
          'type': 'permission_error',
        },
      }, status: 403);
    }
    late final String body;
    try {
      body = await readBoundedLocalServerBody(request, maxBytes: 16 * 1024);
    } on LocalServerPayloadTooLarge {
      return _payloadTooLargeResponse();
    }
    Object? payload;
    try {
      payload = body.trim().isEmpty ? const {} : json.decode(body);
    } on FormatException {
      payload = null;
    }
    final modelId = payload is Map ? payload['model']?.toString() ?? '' : '';
    final inference = InferenceService.instance;
    if (inference.isGenerating) {
      return _jsonResponse({
        'error': {
          'message': 'This node is generating a response. Try again shortly.',
          'type': 'busy',
        },
      }, status: 409);
    }
    try {
      if (load) {
        if (!_servableModelIds.contains(modelId)) {
          return _jsonResponse({
            'error': {
              'message': 'Model $modelId is not available on this node.',
              'type': 'model_not_found',
            },
          }, status: 404);
        }
        await inference.load(modelId);
      } else if (modelId.isEmpty || inference.activeModelId == modelId) {
        await inference.unload();
      }
      return _jsonResponse({
        'success': true,
        'model': modelId,
        'status': {
          'value': modelId.isEmpty ? 'unloaded' : _modelState(modelId),
        },
      });
    } catch (e) {
      final msg = e is InferenceException ? e.message : e.toString();
      return _jsonResponse({
        'error': {'message': msg, 'type': 'inference_error'},
      }, status: 500);
    }
  }

  Future<Response> _handleChatCompletion(Request request) async {
    late final String body;
    try {
      body = await readBoundedLocalServerBody(request);
    } on LocalServerPayloadTooLarge {
      return _payloadTooLargeResponse();
    }
    final payload = json.decode(body) as Map<String, dynamic>? ?? {};
    final modelId = payload['model'] as String? ?? '';
    final stream = payload['stream'] as bool? ?? true;
    final chat = parseLocalServerChat(payload['messages']);
    final systemPrompt = chat.system;
    final maxOutputTokens = (payload['max_tokens'] as num?)?.toInt() ?? 768;
    final temperature = (payload['temperature'] as num?)?.toDouble() ?? 0.7;
    final topP = (payload['top_p'] as num?)?.toDouble() ?? 0.9;
    final repeatPenalty =
        (payload['repeat_penalty'] as num?)?.toDouble() ?? 1.1;
    final stop = switch (payload['stop']) {
      final String value => [value],
      final List values => values.map((value) => value.toString()).toList(),
      _ => const <String>[],
    };

    if (!ModelDownloadService.instance.isDownloaded(modelId) &&
        !ModelPackageService.instance.isModelRunnable(modelId) &&
        !ImportedModelService.instance.contains(modelId)) {
      return Response(
        503,
        body: json.encode({
          'error': {
            'message': 'Model $modelId is not downloaded on this node.',
            'type': 'model_not_loaded',
          },
        }),
        headers: {'content-type': 'application/json'},
      );
    }

    if (stream) {
      final id = 'chatcmpl-${const Uuid().v4()}';
      final created = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final events = _streamCompletion(
        modelId: modelId,
        prompt: chat.prompt,
        systemPrompt: systemPrompt,
        history: chat.history,
        maxOutputTokens: maxOutputTokens,
        temperature: temperature,
        topP: topP,
        repeatPenalty: repeatPenalty,
        stop: stop,
        id: id,
        created: created,
      );

      return Response.ok(
        events,
        headers: {
          'content-type': 'text/event-stream',
          'cache-control': 'no-cache',
          'connection': 'keep-alive',
        },
      );
    }

    try {
      final text = await InferenceService.instance
          .generate(
            modelId: modelId,
            prompt: chat.prompt,
            systemPrompt: systemPrompt,
            history: chat.history,
            maxOutputTokens: maxOutputTokens,
            temperature: temperature,
            topP: topP,
            repeatPenalty: repeatPenalty,
            stop: stop,
          )
          .join();
      return _jsonResponse({
        'id': 'chatcmpl-${const Uuid().v4()}',
        'object': 'chat.completion',
        'created': DateTime.now().millisecondsSinceEpoch ~/ 1000,
        'model': modelId,
        'choices': [
          {
            'index': 0,
            'message': {'role': 'assistant', 'content': text},
            'finish_reason': 'stop',
          },
        ],
        'usage': {
          'prompt_tokens': 0,
          'completion_tokens': 0,
          'total_tokens': 0,
        },
      });
    } catch (e) {
      final msg = e is InferenceException ? e.message : e.toString();
      return _jsonResponse({
        'error': {'message': msg, 'type': 'inference_error'},
      }, status: 500);
    }
  }

  Stream<List<int>> _streamCompletion({
    required String modelId,
    required String prompt,
    required String systemPrompt,
    required List<InferenceMessage> history,
    required int maxOutputTokens,
    required double temperature,
    required double topP,
    required double repeatPenalty,
    required List<String> stop,
    required String id,
    required int created,
  }) async* {
    // Send an immediate SSE comment ping so HTTP response headers (200 OK)
    // are flushed immediately to the client while the model loads.
    yield utf8.encode(': connected\n\n');

    try {
      await for (final token in InferenceService.instance.generate(
        modelId: modelId,
        prompt: prompt,
        systemPrompt: systemPrompt,
        history: history,
        maxOutputTokens: maxOutputTokens,
        temperature: temperature,
        topP: topP,
        repeatPenalty: repeatPenalty,
        stop: stop,
      )) {
        yield utf8.encode(
          _sseData({
            'id': id,
            'object': 'chat.completion.chunk',
            'created': created,
            'model': modelId,
            'choices': [
              {
                'index': 0,
                'delta': {'role': 'assistant', 'content': token},
                'finish_reason': null,
              },
            ],
          }),
        );
      }
      yield utf8.encode(
        _sseData({
          'id': id,
          'object': 'chat.completion.chunk',
          'created': created,
          'model': modelId,
          'choices': [
            {'index': 0, 'delta': {}, 'finish_reason': 'stop'},
          ],
        }),
      );
    } catch (e) {
      final msg = e is InferenceException ? e.message : e.toString();
      yield utf8.encode(
        _sseData({
          'error': {'message': msg, 'type': 'inference_error'},
        }),
      );
    }
    yield utf8.encode('data: [DONE]\n\n');
  }

  void _sharedModelsChanged() {
    if (_advertisementTimer?.isActive == true ||
        setEquals(_advertisedModelIds, _servableModelIds)) {
      return;
    }
    _advertisementTimer = Timer(const Duration(milliseconds: 250), () {
      _advertisementRefresh = (_advertisementRefresh ?? Future<void>.value())
          .then((_) => _refreshAdvertisement());
    });
  }

  Future<void> _refreshAdvertisement() async {
    if (!reachableFromNetwork ||
        setEquals(_advertisedModelIds, _servableModelIds)) {
      return;
    }
    try {
      await _broadcast?.stop();
      _broadcast = null;
      await _startBroadcast(_port);
    } on Object catch (error) {
      debugPrint('[mDNS] could not refresh shared models: $error');
    }
  }

  Future<void> _startBroadcast(int port) async {
    try {
      final identity = _identity ?? await loadMdnsNodeIdentity();
      final modelIds = _servableModelIds;
      _advertisedModelIds = modelIds;
      final catalog = {
        for (final entry in CatalogService.entries) entry.id: entry.name,
      };
      final hints = encodeMdnsModelHints({
        for (final id in modelIds)
          id: ImportedModelService.instance.byId(id)?.name ?? catalog[id] ?? id,
      });
      final service = BonsoirService(
        name: identity.displayName,
        type: kErebrusAiMdnsType,
        port: port,
        attributes: {
          kMdnsNodeIdAttribute: identity.id,
          kMdnsProtocolAttribute: kMdnsProtocolVersion,
          kMdnsAccessTokenAttribute: ?_lanAccessToken,
          'models': '${modelIds.length}',
          ...hints,
        },
      );
      _broadcast = BonsoirBroadcast(service: service);
      await _broadcast!.initialize();
      await _broadcast!.start();
    } catch (e) {
      debugPrint('[mDNS] broadcast failed: $e');
    }
  }

  static Response _jsonResponse(Object body, {int status = 200}) => Response(
    status,
    body: json.encode(body),
    headers: {'content-type': 'application/json'},
  );

  static String _sseData(Object data) => 'data: ${json.encode(data)}\n\n';

  static Middleware get _corsMiddleware =>
      (Handler inner) => (Request request) async {
        if (request.method == 'OPTIONS') {
          return Response.ok(null, headers: _corsHeaders(request));
        }
        final response = await inner(request);
        return response.change(headers: _corsHeaders(request));
      };

  static Middleware get _payloadLimitMiddleware =>
      (Handler inner) => (Request request) async {
        if (request.contentLength != null &&
            request.contentLength! > kMaxLocalServerPayloadBytes) {
          return _payloadTooLargeResponse();
        }
        return inner(request);
      };

  static Response _payloadTooLargeResponse() => Response(
    413,
    body: json.encode({
      'error': {
        'message': 'Payload too large (maximum 10MB)',
        'type': 'payload_too_large',
      },
    }),
    headers: {'content-type': 'application/json'},
  );

  static Map<String, String> _corsHeaders(Request request) => {
    'access-control-allow-origin': '*',
    'access-control-allow-methods': 'GET, POST, OPTIONS',
    'access-control-allow-headers': 'authorization, content-type',
  };
}
