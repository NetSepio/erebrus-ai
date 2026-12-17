import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'node_discovery_service.dart';
import 'path/path_selecting_client.dart';
import 'path/path_services.dart';
import 'path/quantum_path.dart';
import 'reachability.dart';
import 'tools/agent_tools.dart';
import 'tools/web_tools.dart';

/// Receives the path decision for each request a generation sends or is
/// refused (docs/PQ_PLAN.md A3).
typedef PathListener = void Function(PathDecision decision);

class NetworkInferenceException implements Exception {
  const NetworkInferenceException(this.message, {this.code});

  final String message;

  /// A C5 reason code when the path selector refused the request.
  final String? code;

  @override
  String toString() => message;
}

/// Ends a generation the user stopped. It is not a failure: the partial
/// answer stays, with no error text.
class GenerationCancelledException implements Exception {
  const GenerationCancelledException();

  @override
  String toString() => 'Stopped';
}

/// One prior turn sent with a network request so remote models see context.
class NetworkChatTurn {
  const NetworkChatTurn({required this.role, required this.content});

  final String role;
  final String content;
}

/// Streams OpenAI-compatible completions from another Erebrus node on LAN or
/// from a user-configured connection (llama.cpp, Ollama, OpenAI, …).
class NetworkInferenceService extends ChangeNotifier {
  NetworkInferenceService({
    http.Client? client,
    this.firstByteTimeout = const Duration(minutes: 2),
    this.idleTimeout = const Duration(seconds: 60),
  }) : _client = client ?? _pathClient(),
       _ownsClient = client == null;

  /// Every request decides its path first (docs/PQ_PLAN.md A1).
  static http.Client _pathClient() =>
      PathSelectingClient(context: PathServices.context);

  static final NetworkInferenceService _instance = NetworkInferenceService();
  static NetworkInferenceService get instance => _instance;

  http.Client _client;
  final bool _ownsClient;
  bool _isGenerating = false;

  /// How long a request may wait for the response, and then for its first
  /// answer chunk. A remote node may load the model first, so it is long.
  final Duration firstByteTimeout;

  /// How long the answer may pause between chunks once it has started. A
  /// Wi-Fi drop without a TCP reset otherwise leaves the stream open forever.
  final Duration idleTimeout;

  /// Counts generations, so a stopped one that is still unwinding can't end
  /// the one started after it.
  int _run = 0;
  int? _cancelledRun;

  /// Completed by [cancel], so a request still waiting for its response or
  /// its next chunk ends at once, whatever the client does.
  Completer<void>? _stopSignal;

  bool get isGenerating => _isGenerating;

  /// The path decision for the connection the latest request used (or the
  /// refusal), for agent-readable status (A3). Null when this service's
  /// client does not select paths.
  PathDecision? get lastPath {
    final client = _client;
    return client is PathSelectingClient ? client.lastDecision : null;
  }

  /// Re-decides open connections after the policy or tunnel changed, and
  /// ends any whose path is no longer the one decided.
  void revalidatePaths() {
    final client = _client;
    if (client is PathSelectingClient) client.revalidate();
  }

  Stream<String> generate({
    required NetworkModelTarget target,
    required String prompt,
    String systemPrompt = '',
    List<NetworkChatTurn> history = const [],
    int maxOutputTokens = 768,
    double temperature = 0.7,
    double topP = 0.9,
    double repeatPenalty = 1.1,
    List<String> stop = const [],
    PathListener? onPath,
  }) async* {
    final run = _begin(target, onPath);
    try {
      final body = _requestBody(
        target: target,
        messages: [
          if (systemPrompt.trim().isNotEmpty)
            {'role': 'system', 'content': systemPrompt},
          for (final turn in history)
            {'role': turn.role, 'content': turn.content},
          {'role': 'user', 'content': prompt},
        ],
        maxOutputTokens: maxOutputTokens,
        temperature: temperature,
        topP: topP,
        repeatPenalty: repeatPenalty,
        stop: stop,
      );
      await for (final choice in _streamChoices(target, body)) {
        _throwIfCancelled(run);
        final delta = choice['delta'];
        final message = choice['message'];
        final content = delta is Map
            ? delta['content']?.toString()
            : message is Map
            ? message['content']?.toString()
            : null;
        if (content != null && content.isNotEmpty) yield content;
      }
      _throwIfCancelled(run);
    } on Object {
      _throwIfCancelled(run);
      rethrow;
    } finally {
      _end(run);
    }
  }

  /// Runs a tool-using turn: the model may call [tools] (up to [maxSteps]
  /// rounds); each call runs here and its result is sent back until the
  /// model answers in text. Emits text as it streams plus tool progress.
  Stream<AgentEvent> generateWithTools({
    required NetworkModelTarget target,
    required String prompt,
    required List<AgentTool> tools,
    required AgentRunContext context,
    String systemPrompt = '',
    List<NetworkChatTurn> history = const [],
    int maxSteps = 5,
    int maxOutputTokens = 768,
    double temperature = 0.7,
    double topP = 0.9,
    double repeatPenalty = 1.1,
    List<String> stop = const [],
    PathListener? onPath,
  }) async* {
    final run = _begin(target, onPath);
    try {
      final byName = {for (final tool in tools) tool.name: tool};
      final messages = <Map<String, Object?>>[
        {
          'role': 'system',
          'content': [
            if (systemPrompt.trim().isNotEmpty) systemPrompt.trim(),
            agentToolInstructions(DateTime.now()),
          ].join('\n\n'),
        },
        for (final turn in history)
          {'role': turn.role, 'content': turn.content},
        {'role': 'user', 'content': prompt},
      ];

      for (var step = 0; step < maxSteps; step++) {
        // The last round withholds tools so the model has to answer.
        final offerTools = step < maxSteps - 1;
        final body = _requestBody(
          target: target,
          messages: messages,
          maxOutputTokens: maxOutputTokens,
          temperature: temperature,
          topP: topP,
          repeatPenalty: repeatPenalty,
          stop: stop,
          tools: offerTools ? tools : const [],
        );
        final text = StringBuffer();
        final calls = <int, _PendingToolCall>{};
        await for (final choice in _streamChoices(target, body)) {
          _throwIfCancelled(run);
          final delta = choice['delta'] ?? choice['message'];
          if (delta is! Map) continue;
          final content = delta['content']?.toString();
          if (content != null && content.isNotEmpty) {
            text.write(content);
            yield AgentTextDelta(content);
          }
          final toolCalls = delta['tool_calls'];
          if (toolCalls is List) {
            for (final raw in toolCalls.whereType<Map>()) {
              final index = (raw['index'] as num?)?.toInt() ?? calls.length;
              final pending = calls.putIfAbsent(index, _PendingToolCall.new);
              if (raw['id'] is String) pending.id = raw['id'] as String;
              final function = raw['function'];
              if (function is Map) {
                if (function['name'] is String) {
                  pending.name += function['name'] as String;
                }
                final arguments = function['arguments'];
                if (arguments is String) {
                  pending.arguments.write(arguments);
                } else if (arguments is Map) {
                  pending.arguments.write(jsonEncode(arguments));
                }
              }
            }
          }
        }

        // A stopped turn runs no tool it asked for.
        _throwIfCancelled(run);
        final requested = calls.entries.toList()
          ..sort((a, b) => a.key.compareTo(b.key));
        if (requested.isEmpty) return;

        messages.add({
          'role': 'assistant',
          'content': text.isEmpty ? null : text.toString(),
          'tool_calls': [
            for (final entry in requested)
              {
                'id': entry.value.idFor(entry.key, step),
                'type': 'function',
                'function': {
                  'name': entry.value.name,
                  'arguments': entry.value.arguments.isEmpty
                      ? '{}'
                      : entry.value.arguments.toString(),
                },
              },
          ],
        });

        for (final entry in requested) {
          final call = entry.value;
          final id = call.idFor(entry.key, step);
          final tool = byName[call.name];
          Map<String, Object?> arguments = const {};
          ToolOutcome outcome;
          try {
            arguments = decodeToolArguments(call.arguments.toString());
          } on FormatException {
            arguments = const {};
          }
          yield AgentToolStarted(
            id: id,
            name: call.name,
            label: tool?.label(arguments) ?? 'Calling ${call.name}',
          );
          if (tool == null) {
            outcome = ToolOutcome(
              content: 'Error: there is no tool named "${call.name}".',
              summary: 'Unknown tool',
              isError: true,
            );
          } else {
            try {
              outcome = await tool.run(arguments, context);
            } on Object catch (error) {
              final message = error is WebToolException
                  ? error.message
                  : error.toString();
              outcome = ToolOutcome(
                content: 'Error: $message',
                summary: message,
                isError: true,
              );
            }
          }
          _throwIfCancelled(run);
          yield AgentToolFinished(id: id, outcome: outcome);
          messages.add({
            'role': 'tool',
            'tool_call_id': id,
            'name': call.name,
            'content': outcome.content,
          });
        }
      }
    } on Object {
      _throwIfCancelled(run);
      rethrow;
    } finally {
      _end(run);
    }
  }

  void _throwIfCancelled(int run) {
    if (_cancelledRun == run) throw const GenerationCancelledException();
  }

  int _begin(NetworkModelTarget target, PathListener? onPath) {
    if (_isGenerating) {
      throw const NetworkInferenceException(
        'Another network response is already being generated.',
      );
    }
    if (target.requiresAccessToken && target.accessToken.isEmpty) {
      throw NetworkInferenceException(
        target.isConnection
            ? 'Add an API key for ${target.nodeName} in Settings → Connections. Keys for hosted providers are sent over https only.'
            : 'This node was discovered without a LAN access token. Update Erebrus AI on the serving device, restart LAN sharing, then rescan.',
      );
    }
    final client = _client;
    if (client is PathSelectingClient) client.resetLastDecision();
    _onPath = onPath;
    _isGenerating = true;
    _stopSignal = Completer<void>();
    notifyListeners();
    return ++_run;
  }

  void _end(int run) {
    if (run != _run) return;
    _onPath = null;
    _isGenerating = false;
    notifyListeners();
  }

  /// Told the path of each request this generation sends or is refused.
  PathListener? _onPath;

  void _reportPath() {
    final client = _client;
    final decision = client is PathSelectingClient ? client.lastDecision : null;
    if (decision != null) _onPath?.call(decision);
  }

  Map<String, Object?> _requestBody({
    required NetworkModelTarget target,
    required List<Map<String, Object?>> messages,
    required int maxOutputTokens,
    required double temperature,
    required double topP,
    required double repeatPenalty,
    required List<String> stop,
    List<AgentTool> tools = const [],
  }) {
    final limit = target.maxTokensLimit;
    return {
      'model': target.modelId,
      'stream': true,
      'messages': messages,
      'max_tokens': limit == null
          ? maxOutputTokens
          : maxOutputTokens.clamp(1, limit),
      'temperature': temperature,
      'top_p': topP,
      if (target.acceptsLlamaSampling) 'repeat_penalty': repeatPenalty,
      if (stop.isNotEmpty) 'stop': stop,
      if (tools.isNotEmpty) ...{
        'tools': [for (final tool in tools) tool.toSchema()],
        'tool_choice': 'auto',
      },
    };
  }

  /// Sends a streaming chat request on a fresh connection. Servers such as
  /// llama-server close the connection after a streamed response; reusing a
  /// pooled keep-alive connection for the agent loop's next request then
  /// fails with "Connection closed before full header". If that still
  /// happens, the server never saw the request, so one retry is safe.
  Future<http.StreamedResponse> _sendWithRetry(
    NetworkModelTarget target,
    Map<String, Object?> body,
  ) async {
    http.BaseRequest build() {
      final request = http.Request('POST', target.chatCompletionsUri)
        ..persistentConnection = false
        ..headers['accept'] = 'text/event-stream'
        ..headers['content-type'] = 'application/json'
        ..headers.addAll(target.extraHeaders)
        ..body = jsonEncode(body);
      if (target.accessToken.isNotEmpty) {
        request.headers['authorization'] = 'Bearer ${target.accessToken}';
        // Only a hosted provider key is marked. A discovered node's LAN
        // token also has requiresAccessToken, and must still be sent.
        if (target.isConnection && target.requiresAccessToken) {
          request.headers[PathSelectingClient.hostedCredentialHeader] = '1';
        }
      }
      return request;
    }

    try {
      return await _client.send(build());
    } on http.ClientException catch (error) {
      if (!error.message.contains('Connection closed before full header')) {
        rethrow;
      }
      return _client.send(build());
    }
  }

  /// Streams the first `choices` entry of each SSE chunk, translating
  /// transport and server failures into [NetworkInferenceException]s.
  Stream<Map> _streamChoices(
    NetworkModelTarget target,
    Map<String, Object?> body,
  ) async* {
    final stop = _stopSignal;
    try {
      final response = await Future.any([
        _sendWithRetry(target, body),
        if (stop != null)
          stop.future.then<http.StreamedResponse>(
            (_) => throw const GenerationCancelledException(),
          ),
      ]).timeout(firstByteTimeout);
      _reportPath();
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final text = await response.stream.bytesToString().timeout(
          firstByteTimeout,
        );
        final serverMsg = _errorMessage(text);
        if (target.isConnection &&
            (response.statusCode == 401 || response.statusCode == 403)) {
          throw NetworkInferenceException(
            '${target.nodeName} rejected the API key. Update it in Settings → Connections.',
          );
        }
        if (response.statusCode == 401 ||
            serverMsg?.toLowerCase().contains('invalid api key') == true) {
          throw const NetworkInferenceException(
            'The host node token expired or the host was restarted. Please go to Models and tap Rescan to refresh.',
          );
        }
        if (body.containsKey('tools') &&
            serverMsg != null &&
            serverMsg.toLowerCase().contains('tool')) {
          throw NetworkInferenceException(
            '${target.nodeName} could not use tools with this model: $serverMsg. '
            'Pick a tool-capable model or turn off web search for this chat.',
          );
        }
        throw NetworkInferenceException(
          serverMsg ?? 'The node returned HTTP ${response.statusCode}.',
        );
      }

      final lines = StreamIterator(
        response.stream.transform(utf8.decoder).transform(const LineSplitter()),
      );
      // Cancelling the iterator ends a pending read with no more lines.
      unawaited(stop?.future.then((_) => lines.cancel()));
      // SSE comments (a node's `: connected` while it loads the model) keep
      // the first deadline; once data flows, a pause longer than the idle
      // timeout ends the request.
      var answering = false;
      try {
        while (await lines.moveNext().timeout(
          answering ? idleTimeout : firstByteTimeout,
        )) {
          final line = lines.current;
          if (!line.startsWith('data:')) continue;
          answering = true;
          final data = line.substring(5).trim();
          if (data.isEmpty || data == '[DONE]') continue;
          final decoded = jsonDecode(data);
          if (decoded is! Map) continue;
          final error = decoded['error'];
          if (error is Map) {
            throw NetworkInferenceException(
              error['message']?.toString() ?? 'Network inference failed.',
            );
          }
          final choices = decoded['choices'];
          if (choices is! List || choices.isEmpty || choices.first is! Map) {
            continue;
          }
          yield choices.first as Map;
        }
      } finally {
        await lines.cancel();
      }
    } on NetworkInferenceException {
      rethrow;
    } on GenerationCancelledException {
      rethrow;
    } on PathBlockedException catch (blocked) {
      // Refused before any byte was sent.
      _onPath?.call(blocked.decision);
      throw NetworkInferenceException(blocked.message, code: blocked.reason);
    } on TimeoutException {
      // The request may still hold a connection: drop it.
      if (_ownsClient) _replaceClient();
      throw NetworkInferenceException(
        '${target.nodeName} stopped responding. The connection may have '
        'dropped; check the network and try again.',
      );
    } on Object catch (error) {
      // A full-tunnel VPN swallows requests to the local network: say so
      // rather than blaming the host.
      if (reachFailureKind(error) == ReachFailure.noAnswer &&
          isLocalNetworkHost(target.chatCompletionsUri.host) &&
          await vpnInterfaceActive()) {
        throw NetworkInferenceException(
          reachErrorText(error, target.chatCompletionsUri, behindVpn: true),
        );
      }
      final errorStr = error.toString();
      if (errorStr.contains('Connection closed before full header') ||
          errorStr.contains('Connection reset') ||
          errorStr.contains('Connection refused') ||
          errorStr.contains('Software caused connection abort') ||
          errorStr.contains('SocketException')) {
        throw NetworkInferenceException(
          target.isConnection
              ? 'Could not reach ${target.nodeName} at ${target.chatCompletionsUri.origin}. Check that the server is running and the base URL in Settings → Connections is right.'
              : 'Connection to ${target.nodeName} was lost or interrupted. Please ensure the Erebrus AI app is open on the host device and tap Rescan in Models.',
        );
      }
      throw NetworkInferenceException(
        'Could not reach ${target.nodeName}: $error',
      );
    }
  }

  /// Stops the generation in progress. Its stream ends with
  /// [GenerationCancelledException].
  Future<void> cancel() async {
    if (!_isGenerating) return;
    _cancelledRun = _run;
    final stop = _stopSignal;
    if (stop != null && !stop.isCompleted) stop.complete();
    _replaceClient();
    _isGenerating = false;
    notifyListeners();
  }

  /// Closes the client, ending any request still open, and starts a fresh
  /// one when this service owns it.
  void _replaceClient() {
    _client.close();
    if (_ownsClient) _client = _pathClient();
  }

  static String? _errorMessage(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map && decoded['error'] is Map) {
        return (decoded['error'] as Map)['message']?.toString();
      }
      if (decoded is Map && decoded['error'] is String) {
        return decoded['error'] as String;
      }
    } on FormatException {
      // The HTTP status below remains more useful than an HTML/plain response.
    }
    return null;
  }
}

/// Progress of a tool-using network turn.
sealed class AgentEvent {
  const AgentEvent();
}

class AgentTextDelta extends AgentEvent {
  const AgentTextDelta(this.text);

  final String text;
}

class AgentToolStarted extends AgentEvent {
  const AgentToolStarted({
    required this.id,
    required this.name,
    required this.label,
  });

  final String id;
  final String name;
  final String label;
}

class AgentToolFinished extends AgentEvent {
  const AgentToolFinished({required this.id, required this.outcome});

  final String id;
  final ToolOutcome outcome;
}

/// A tool call assembled from streamed deltas (name and arguments arrive in
/// fragments keyed by `index`).
class _PendingToolCall {
  String? id;
  String name = '';
  final StringBuffer arguments = StringBuffer();

  String idFor(int index, int step) => id ?? 'call_${step}_$index';
}
