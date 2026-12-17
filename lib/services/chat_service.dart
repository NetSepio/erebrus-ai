import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../data/catalog_service.dart';
import '../data/mock_data.dart';
import '../data/model_connection.dart';
import '../data/tool_activity.dart';
import 'connection_service.dart';
import 'inference_contract.dart';
import 'inference_service.dart';
import 'imported_model_service.dart';
import 'model_download_service.dart';
import 'model_package_service.dart';
import 'network_inference_service.dart';
import 'node_discovery_service.dart';
import 'path/quantum_path.dart';
import 'storage_service.dart';
import 'tools/agent_tools.dart';

/// A real chat session and message store.
///
/// Persists sessions/messages to disk and sends user messages to the local
/// OpenAI-compatible server (`LocalServerService`). If the server or selected
/// model is not ready, the assistant reply explains why instead of faking a
/// real model response.
class ChatService extends ChangeNotifier {
  ChatService._();
  static final ChatService _instance = ChatService._();
  static ChatService get instance => _instance;

  /// How often an answer in progress is saved, so a crash or the OS ending
  /// the app loses at most this much of it.
  static const checkpointInterval = Duration(seconds: 2);

  final List<ChatSession> _sessions = [];
  final Map<String, List<ChatMessage>> _messages = {};
  String? _activeSessionId;
  String _pendingDraft = '';
  bool _loaded = false;

  /// The answer being generated, if any. One at a time.
  _ChatRun? _run;

  /// A `fetch_url` request waiting for the user's answer.
  FetchApproval? _pendingFetch;

  /// The save in progress for each session, so saves never overlap.
  final Map<String, Future<void>> _writes = {};

  List<ChatSession> get sessions => List.unmodifiable(_sessions);
  String? get activeSessionId => _activeSessionId;
  String get pendingDraft => _pendingDraft;
  ChatSession? get activeSession {
    if (_activeSessionId == null) return null;
    return _sessions.where((s) => s.id == _activeSessionId).firstOrNull;
  }

  /// Whether an answer is being generated. [stop] ends it.
  bool get isGenerating => _run != null;

  /// The session whose answer is being generated.
  String? get generatingSessionId => _run?.sid;

  /// The page the model wants to open, waiting for the user to allow it.
  FetchApproval? get pendingFetchApproval => _pendingFetch;

  List<ChatMessage> messagesFor(String? sessionId) {
    if (sessionId == null) return const [];
    return List.unmodifiable(_messages[sessionId] ?? const []);
  }

  bool get _inTest => Platform.environment.containsKey('FLUTTER_TEST');

  /// Loads persisted sessions and messages from disk.
  Future<void> load() async {
    if (_loaded || kIsWeb || _inTest) {
      _loaded = true;
      notifyListeners();
      return;
    }
    final dir = await StorageService.instance.chatsDir();
    if (!await dir.exists()) {
      _loaded = true;
      notifyListeners();
      return;
    }
    // A chat whose save was interrupted may exist only as `<id>.json.part`.
    final names = <String>{
      await for (final entity in dir.list())
        if (entity is File && entity.path.endsWith('.json'))
          entity.path
        else if (entity is File && entity.path.endsWith('.json.part'))
          entity.path.substring(0, entity.path.length - '.part'.length),
    };
    _sessions.clear();
    _messages.clear();
    for (final name in names) {
      try {
        final json = await readJsonFileRecovering(File(name));
        if (json == null) {
          debugPrint('[Chat] unreadable session file $name; left in place');
          continue;
        }
        final session = ChatSession.fromJson(json['session']);
        final msgs = (json['messages'] as List<dynamic>)
            .map((m) => ChatMessage.fromJson(m as Map<String, dynamic>))
            .toList();
        _sessions.add(session);
        _messages[session.id] = msgs;
      } catch (e) {
        debugPrint('[Chat] corrupt session file $name: $e');
      }
    }
    _sessions.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    _activeSessionId = _sessions.isNotEmpty ? _sessions.first.id : null;
    _loaded = true;
    notifyListeners();
  }

  /// Creates a new empty session and makes it active.
  Future<void> newSession() async {
    final session = ChatSession(
      id: const Uuid().v4(),
      title: 'New chat',
      modelId: '',
      networkNodeId: '',
      updatedAt: DateTime.now(),
    );
    _sessions.insert(0, session);
    _messages[session.id] = [];
    _activeSessionId = session.id;
    notifyListeners();
    await _persist(session.id);
  }

  Future<String> prepareDraft(String text) async {
    await newSession();
    _pendingDraft = text;
    notifyListeners();
    return _activeSessionId!;
  }

  String takePendingDraft() {
    final draft = _pendingDraft;
    _pendingDraft = '';
    return draft;
  }

  /// Switches the active session.
  void selectSession(String id) {
    if (!_messages.containsKey(id)) return;
    _activeSessionId = id;
    notifyListeners();
  }

  /// Permanently removes a chat and its persisted message file.
  Future<void> deleteSession(String id) async {
    final index = _sessions.indexWhere((session) => session.id == id);
    if (index < 0) return;
    if (_run?.sid == id) await stop();
    _sessions.removeAt(index);
    _messages.remove(id);
    if (_activeSessionId == id) {
      _activeSessionId = _sessions.firstOrNull?.id;
    }
    notifyListeners();
    if (kIsWeb || _inTest) return;
    // A save still running would write the file again after the delete.
    await _writes[id];
    final directory = await StorageService.instance.chatsDir();
    final file = File(p.join(directory.path, '$id.json'));
    for (final stale in [file, File('${file.path}.part')]) {
      if (await stale.exists()) await stale.delete();
    }
  }

  /// Stops the answer being generated. What it said so far stays, marked
  /// as stopped rather than as an error.
  Future<void> stop() async {
    final run = _run;
    if (run == null || run.stopped) return;
    run.stopped = true;
    answerFetchApproval(false);
    if (run.local) {
      await InferenceService.instance.cancel();
    } else {
      await NetworkInferenceService.instance.cancel();
    }
    if (!run.stopSignal.isCompleted) run.stopSignal.complete();
  }

  /// Stops an on-device answer in progress, for when the app has to give
  /// the model's memory back.
  Future<void> stopLocal() async {
    if (_run?.local == true) await stop();
  }

  /// Saves the answer in progress now.
  Future<void> saveActive() async {
    final run = _run;
    if (run != null) await _persist(run.sid);
  }

  /// Answers the pending `fetch_url` request: [allow] opens that page once.
  void answerFetchApproval(bool allow) {
    final pending = _pendingFetch;
    if (pending == null) return;
    _pendingFetch = null;
    if (!pending._answer.isCompleted) pending._answer.complete(allow);
    notifyListeners();
  }

  /// Asks the user, under [assistant], whether the model may open [url].
  @visibleForTesting
  Future<bool> requestFetchApproval(ChatMessage assistant, Uri url) {
    // Only one tool runs at a time, so an older request is already over.
    answerFetchApproval(false);
    if (_run?.stopped ?? false) return Future.value(false);
    final approval = FetchApproval._(assistant.id, url);
    _pendingFetch = approval;
    notifyListeners();
    return approval._answer.future;
  }

  /// Sends a user message in the active session and streams the assistant reply.
  Future<void> send(
    String text, {
    String? modelId,
    String? networkNodeId,
    MockPersona? persona,
    bool webTools = false,
  }) async {
    if (text.trim().isEmpty || isGenerating) return;
    if (activeSession == null) await newSession();
    final session = activeSession!;
    final sid = session.id;
    final resolvedModel = modelId?.isNotEmpty == true
        ? modelId!
        : session.modelId.isNotEmpty
        ? session.modelId
        : '';
    final resolvedNetworkNodeId = networkNodeId ?? session.networkNodeId;

    // Remember the model used for this session.
    if (resolvedModel.isNotEmpty &&
        (session.modelId != resolvedModel ||
            session.networkNodeId != resolvedNetworkNodeId)) {
      final idx = _sessions.indexWhere((s) => s.id == sid);
      if (idx >= 0) {
        _sessions[idx] = session.copyWith(
          modelId: resolvedModel,
          networkNodeId: resolvedNetworkNodeId,
        );
      }
    }

    _messages.putIfAbsent(sid, () => []);
    _messages[sid]!.add(ChatMessage.user(text));
    _updateSessionTitle(sid, text);
    notifyListeners();

    await _persist(sid);

    final assistant = ChatMessage.streaming('');
    _messages[sid]!.add(assistant);
    notifyListeners();

    await _generateAssistant(
      sid: sid,
      assistant: assistant,
      prompt: text,
      modelId: resolvedModel,
      networkNodeId: resolvedNetworkNodeId,
      persona: persona,
      webTools: webTools,
    );
  }

  Future<void> _generateAssistant({
    required String sid,
    required ChatMessage assistant,
    required String prompt,
    required String modelId,
    required String networkNodeId,
    MockPersona? persona,
    bool webTools = false,
  }) async {
    final run = _run = _ChatRun(
      sid: sid,
      assistant: assistant,
      local: networkNodeId.isEmpty,
    );
    assistant.activity.clear();
    assistant.sources.clear();
    assistant.pathStatus = null;
    assistant.error = false;
    assistant.stopped = false;
    notifyListeners();
    try {
      final tools = webTools ? availableAgentTools() : const <AgentTool>[];
      final target = networkNodeId.isEmpty
          ? null
          : resolveNetworkTarget(networkNodeId, modelId);
      if (tools.isNotEmpty && target != null && target.isConnection) {
        await _generateWithTools(
          run: run,
          prompt: prompt,
          target: target,
          tools: tools,
          persona: persona,
        );
      } else {
        await _generatePlain(
          run: run,
          prompt: prompt,
          modelId: modelId,
          networkNodeId: networkNodeId,
          persona: persona,
        );
      }
    } on Object catch (e) {
      // A stopped answer keeps what it said, with no error text: the
      // transport error is how a stop ends the stream.
      if (!run.stopped && e is! GenerationCancelledException) {
        final failure = switch (e) {
          ModelNotLoadedException(:final message) => message,
          ChatUnavailableException(:final message) => message,
          _ when networkNodeId.isEmpty => 'Local inference failed: $e',
          _ => 'Network inference failed: $e',
        };
        // Keep any partial answer from a tool-using turn above the error.
        assistant.text = assistant.text.trim().isEmpty
            ? failure
            : '${assistant.text.trim()}\n\n$failure';
        assistant.error = true;
      }
    } finally {
      if (identical(_run, run)) _run = null;
      if (_pendingFetch?.messageId == assistant.id) {
        answerFetchApproval(false);
      }
    }
    if (run.stopped) assistant.stopped = true;
    assistant.streaming = false;
    assistant.meta = networkNodeId.isEmpty
        ? 'LOCAL'
        : 'NETWORK · ${networkSourceName(networkNodeId) ?? 'LAN NODE'}';
    notifyListeners();
    await _persist(sid);
  }

  /// Replaces an assistant response using the user message immediately before
  /// it. This does not duplicate the user prompt in the conversation.
  Future<void> regenerate(
    String assistantMessageId, {
    MockPersona? persona,
    bool webTools = false,
  }) async {
    if (isGenerating ||
        InferenceService.instance.isGenerating ||
        NetworkInferenceService.instance.isGenerating) {
      return;
    }
    final sid = _activeSessionId;
    final session = activeSession;
    final messages = sid == null ? null : _messages[sid];
    if (sid == null || session == null || messages == null) return;

    final assistantIndex = messages.indexWhere(
      (message) => message.id == assistantMessageId && !message.isUser,
    );
    if (assistantIndex <= 0) return;
    final userIndex = messages
        .sublist(0, assistantIndex)
        .lastIndexWhere((message) => message.isUser);
    if (userIndex < 0) return;

    final replacement = ChatMessage.streaming('');
    messages[assistantIndex] = replacement;
    notifyListeners();
    await _persist(sid);
    await _generateAssistant(
      sid: sid,
      assistant: replacement,
      prompt: messages[userIndex].text,
      modelId: session.modelId,
      networkNodeId: session.networkNodeId,
      persona: persona,
      webTools: webTools,
    );
  }

  /// Replaces how answers are produced, for tests that drive a chat without
  /// a model: it receives the prompt and the history sent with it.
  @visibleForTesting
  Stream<String> Function(String prompt, List<NetworkChatTurn> history)?
  debugInferOverride;

  Future<Stream<String>> _infer(
    String modelId,
    String prompt,
    MockPersona? persona, {
    required String networkNodeId,
    List<NetworkChatTurn> history = const [],
    PathListener? onPath,
  }) async {
    final override = debugInferOverride;
    if (override != null) return override(prompt, history);
    if (kIsWeb || _inTest) {
      return Stream.fromIterable(['Test mode: no inference.']);
    }

    if (networkNodeId.isNotEmpty) {
      final target = resolveNetworkTarget(networkNodeId, modelId);
      if (target == null) {
        throw NetworkInferenceException(
          networkNodeId.startsWith(ModelConnection.nodeIdPrefix)
              ? 'This connection or model was removed or disabled. Pick another model or check Settings → Connections.'
              : 'The selected node is no longer available. Make sure both devices are on the same Wi-Fi, keep LAN sharing enabled, and rescan Models.',
        );
      }
      return NetworkInferenceService.instance.generate(
        target: target,
        prompt: prompt,
        history: history,
        onPath: onPath,
        systemPrompt: persona?.systemPrompt ?? '',
        maxOutputTokens: persona?.maxTokens ?? 768,
        temperature: persona?.temperature ?? 0.7,
        topP: persona?.topP ?? 0.9,
        repeatPenalty: persona?.repeatPenalty ?? 1.1,
        stop: _stopSequences(persona),
      );
    }

    if (modelId.isEmpty ||
        (!ModelDownloadService.instance.isDownloaded(modelId) &&
            !ModelPackageService.instance.isModelRunnable(modelId) &&
            !ImportedModelService.instance.contains(modelId))) {
      final catalog = CatalogService.entries;
      final byId = {for (final e in catalog) e.id: e};
      final name = byId[modelId]?.name ?? modelId;
      throw ChatUnavailableException(
        'Model "$name" is not downloaded. Download it from the Models tab first.',
      );
    }

    // On-device models load only when the user presses Load (chat header);
    // the LAN server path still loads on demand for remote clients.
    if (!InferenceService.instance.isLoaded(modelId)) {
      throw const ModelNotLoadedException();
    }

    return InferenceService.instance.generate(
      modelId: modelId,
      prompt: prompt,
      systemPrompt: persona?.systemPrompt ?? '',
      history: [
        for (final turn in history)
          InferenceMessage(role: turn.role, content: turn.content),
      ],
      maxOutputTokens: persona?.maxTokens ?? 768,
      temperature: persona?.temperature ?? 0.7,
      topP: persona?.topP ?? 0.9,
      repeatPenalty: persona?.repeatPenalty ?? 1.1,
      stop: _stopSequences(persona),
    );
  }

  /// The path this turn's request took, or why it was refused (A3). Only a
  /// decision made for this turn is recorded: a turn that fails before its
  /// request is decided keeps no path status.
  void _recordPath(ChatMessage assistant, PathDecision decision) =>
      assistant.pathStatus = decision.toStatusJson();

  Future<void> _generatePlain({
    required _ChatRun run,
    required String prompt,
    required String modelId,
    required String networkNodeId,
    required MockPersona? persona,
  }) async {
    final assistant = run.assistant;
    final stream = await _infer(
      modelId,
      prompt,
      persona,
      networkNodeId: networkNodeId,
      history: _historyBefore(run.sid, assistant),
      onPath: (decision) => _recordPath(assistant, decision),
    );
    final answer = StreamingAnswer();
    await for (final chunk in run.untilStopped(stream)) {
      assistant.text = answer.add(chunk);
      if (networkNodeId.isEmpty) {
        assistant.tokensPerSecond =
            InferenceService.instance.currentTokensPerSecond;
      }
      _streamed(run);
    }
    assistant.text = answer.finish();
    if (networkNodeId.isEmpty) {
      assistant.tokensPerSecond =
          InferenceService.instance.lastTokensPerSecond ??
          assistant.tokensPerSecond;
      assistant.truncated =
          !run.stopped && InferenceService.instance.lastOutputWasTruncated;
    }
  }

  /// Runs one tool-using turn against a connection model, streaming text and
  /// recording each tool step and consulted source on the answer.
  Future<void> _generateWithTools({
    required _ChatRun run,
    required String prompt,
    required NetworkModelTarget target,
    required List<AgentTool> tools,
    required MockPersona? persona,
  }) async {
    final assistant = run.assistant;
    final context = AgentRunContext(
      userMessage: prompt,
      confirmFetch: (url) => requestFetchApproval(assistant, url),
    );
    final answer = StreamingAnswer();
    var separate = false;
    final events = NetworkInferenceService.instance.generateWithTools(
      target: target,
      prompt: prompt,
      tools: tools,
      context: context,
      systemPrompt: persona?.systemPrompt ?? '',
      history: _historyBefore(run.sid, assistant),
      onPath: (decision) => _recordPath(assistant, decision),
      maxOutputTokens: persona?.maxTokens ?? 768,
      temperature: persona?.temperature ?? 0.7,
      topP: persona?.topP ?? 0.9,
      repeatPenalty: persona?.repeatPenalty ?? 1.1,
      stop: _stopSequences(persona),
    );
    await for (final event in run.untilStopped(events)) {
      switch (event) {
        case AgentTextDelta(:final text):
          // Text after a tool step starts a new paragraph.
          if (separate && answer.raw.trim().isNotEmpty) answer.add('\n\n');
          separate = false;
          assistant.text = answer.add(text);
          _streamed(run);
        case AgentToolStarted(:final id, :final name, :final label):
          assistant.activity.add(
            ToolActivity(id: id, name: name, label: label),
          );
          separate = true;
          notifyListeners();
        case AgentToolFinished(:final id, :final outcome):
          final step = assistant.activity
              .where((activity) => activity.id == id)
              .lastOrNull;
          if (step != null) {
            step
              ..status = outcome.isError
                  ? ToolActivityStatus.failed
                  : ToolActivityStatus.done
              ..summary = outcome.summary
              ..label = _pastTense(step.label);
          }
          assistant.sources
            ..clear()
            ..addAll(context.sources);
          notifyListeners();
      }
    }
    assistant.text = answer.finish();
  }

  /// One streamed piece arrived: redraw on the next frame, and save the
  /// answer so far every [checkpointInterval].
  void _streamed(_ChatRun run) {
    if (!_frameScheduled) {
      _frameScheduled = true;
      SchedulerBinding.instance.scheduleFrameCallback((_) {
        _frameScheduled = false;
        notifyListeners();
      });
    }
    if (run.sinceCheckpoint.elapsed >= checkpointInterval) {
      run.sinceCheckpoint.reset();
      unawaited(_persist(run.sid));
    }
  }

  bool _frameScheduled = false;

  static String _pastTense(String label) => label
      .replaceFirst('Searching', 'Searched')
      .replaceFirst('Reading', 'Read');

  static List<String> _stopSequences(MockPersona? persona) =>
      (persona?.stopSequences ?? '')
          .split(RegExp(r'[\n,]'))
          .map((value) => value.trim())
          .where((value) => value.isNotEmpty)
          .toList();

  /// Prior completed turns (excluding the prompt being answered), sent with
  /// the prompt so the model sees the conversation.
  List<NetworkChatTurn> _historyBefore(String sid, ChatMessage assistant) {
    final messages = _messages[sid] ?? const <ChatMessage>[];
    final assistantIndex = messages.indexOf(assistant);
    if (assistantIndex <= 0) return const [];
    // The user prompt sits right before the assistant placeholder.
    return chatHistoryTurns(messages.sublist(0, assistantIndex - 1));
  }

  void _updateSessionTitle(String sid, String text) {
    final idx = _sessions.indexWhere((s) => s.id == sid);
    if (idx == -1) return;
    final session = _sessions[idx];
    if (session.title == 'New chat') {
      final firstLine = text.split('\n').first.trim();
      final title = firstLine.length > 40
          ? '${firstLine.substring(0, 37)}...'
          : firstLine;
      _sessions[idx] = session.copyWith(title: title);
    }
    _sessions[idx] = _sessions[idx].copyWith(updatedAt: DateTime.now());
  }

  /// Saves [sid] after any save of it still running. Each save writes the
  /// session as it is at that moment, through a temporary file.
  Future<void> _persist(String sid) {
    if (kIsWeb || _inTest) return Future.value();
    final previous = _writes[sid] ?? Future<void>.value();
    late final Future<void> next;
    next = previous
        .then((_) => _write(sid))
        .catchError((Object error) {
          debugPrint('[Chat] could not save $sid: $error');
        })
        .whenComplete(() {
          if (identical(_writes[sid], next)) _writes.remove(sid);
        });
    _writes[sid] = next;
    return next;
  }

  Future<void> _write(String sid) async {
    final session = _sessions.where((s) => s.id == sid).firstOrNull;
    if (session == null) return;
    final dir = await StorageService.instance.chatsDir();
    final file = File(p.join(dir.path, '$sid.json'));
    final payload = {
      'session': session.toJson(),
      'messages': _messages[sid]?.map((m) => m.toJson()).toList() ?? [],
    };
    await writeFileAtomically(file, jsonEncode(payload));
  }
}

/// The answer being generated.
class _ChatRun {
  _ChatRun({required this.sid, required this.assistant, required this.local});

  final String sid;
  final ChatMessage assistant;

  /// On this device, rather than a LAN node or a connection.
  final bool local;

  bool stopped = false;
  final stopSignal = Completer<void>();
  final sinceCheckpoint = Stopwatch()..start();

  /// [source] until it ends or [ChatService.stop] is called, whichever is
  /// first: a stop must not wait for a stream that has stalled.
  Stream<T> untilStopped<T>(Stream<T> source) {
    late StreamSubscription<T> subscription;
    final output = StreamController<T>(sync: true);
    output
      ..onListen = () {
        subscription = source.listen(
          output.add,
          onError: output.addError,
          onDone: output.close,
        );
        stopSignal.future.then((_) {
          if (output.isClosed) return;
          unawaited(subscription.cancel());
          output.close();
        });
      }
      ..onCancel = () => subscription.cancel();
    return output.stream;
  }
}

/// The model asked to open a page that was neither in the user's message
/// nor in this turn's search results ([AgentRunContext]).
class FetchApproval {
  FetchApproval._(this.messageId, this.url);

  /// The answer it belongs to.
  final String messageId;
  final Uri url;
  final Completer<bool> _answer = Completer<bool>();
}

/// The earlier conversation in [prior] as alternating turns for a model.
///
/// Only completed answers count. An error, an answer still streaming or an
/// empty one is left out together with the question it failed to answer, so
/// error text never reaches the model as something it said. The most recent
/// [maxTurns] turns are kept.
@visibleForTesting
List<NetworkChatTurn> chatHistoryTurns(
  List<ChatMessage> prior, {
  int maxTurns = 20,
}) {
  final turns = <NetworkChatTurn>[];
  ChatMessage? question;
  for (final message in prior) {
    if (message.isUser) {
      // A question with no usable answer is dropped with it.
      question = message.text.trim().isEmpty ? null : message;
      continue;
    }
    final asked = question;
    question = null;
    if (asked == null ||
        message.error ||
        message.streaming ||
        message.text.trim().isEmpty) {
      continue;
    }
    turns
      ..add(NetworkChatTurn(role: 'user', content: asked.text))
      ..add(NetworkChatTurn(role: 'assistant', content: message.text));
  }
  if (turns.length <= maxTurns) return turns;
  // Whole pairs, so the history still starts with a question.
  return turns.sublist(turns.length - maxTurns + maxTurns % 2);
}

/// The visible text of an answer that is still streaming, built chunk by
/// chunk.
///
/// While the answer may still be opening a `<think>` block, or one is open,
/// the whole text is sanitized on each chunk and nothing of the block is
/// shown. Once it closes, or the answer turns out not to start with one,
/// chunks are appended as they arrive instead of reprocessing the whole
/// reply. [finish] sanitizes the complete text once.
class StreamingAnswer {
  final StringBuffer _raw = StringBuffer();
  String _visible = '';
  bool _settled = false;

  /// Everything received so far, unsanitized.
  String get raw => _raw.toString();

  /// Adds [chunk] and returns the text to show now.
  String add(String chunk) {
    _raw.write(chunk);
    if (_settled) {
      _visible = _visible.isEmpty ? chunk.trimLeft() : '$_visible$chunk';
      return _visible;
    }
    final text = _raw.toString();
    final head = text.trimLeft().toLowerCase();
    final opening =
        head.length < '<think>'.length && '<think>'.startsWith(head);
    final open = head.startsWith('<think>') && !head.contains('</think>');
    if (opening || open) return _visible = '';
    _settled = true;
    return _visible = sanitizeAssistantText(text);
  }

  /// The final text, sanitized as a whole.
  String finish() => sanitizeAssistantText(_raw.toString());
}

class ChatSession {
  const ChatSession({
    required this.id,
    required this.title,
    required this.modelId,
    this.networkNodeId = '',
    required this.updatedAt,
  });

  final String id;
  final String title;
  final String modelId;
  final String networkNodeId;
  final DateTime updatedAt;

  factory ChatSession.fromJson(Map<String, dynamic> json) => ChatSession(
    id: json['id'] as String,
    title: json['title'] as String,
    modelId: json['model_id'] as String? ?? '',
    networkNodeId: json['network_node_id'] as String? ?? '',
    updatedAt: DateTime.parse(json['updated_at'] as String),
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'model_id': modelId,
    if (networkNodeId.isNotEmpty) 'network_node_id': networkNodeId,
    'updated_at': updatedAt.toIso8601String(),
  };

  ChatSession copyWith({
    String? title,
    String? modelId,
    String? networkNodeId,
    DateTime? updatedAt,
  }) => ChatSession(
    id: id,
    title: title ?? this.title,
    modelId: modelId ?? this.modelId,
    networkNodeId: networkNodeId ?? this.networkNodeId,
    updatedAt: updatedAt ?? this.updatedAt,
  );
}

class ChatMessage {
  ChatMessage({
    required this.id,
    required this.isUser,
    required this.text,
    this.streaming = false,
    this.meta,
    this.tokensPerSecond,
    this.truncated = false,
    this.error = false,
    this.stopped = false,
    List<ToolActivity>? activity,
    List<SourceRef>? sources,
    this.pathStatus,
  }) : activity = activity ?? [],
       sources = sources ?? [];

  final String id;
  final bool isUser;
  String text;
  bool streaming;
  String? meta;
  double? tokensPerSecond;
  bool truncated;

  /// The text explains why there is no answer. It is shown, but never sent
  /// to a model as part of the conversation.
  bool error;

  /// The user stopped the answer, or the app was closed while it streamed.
  bool stopped;

  /// Tool steps taken while answering (web searches, page reads).
  final List<ToolActivity> activity;

  /// Web pages cited by the answer, numbered to match its [n] references.
  final List<SourceRef> sources;

  /// For a network answer: `{path, policy_satisfied, reason, policy_version}`
  /// for the connection the request used, or for the refusal (docs/PQ_PLAN.md
  /// A3). Connection evidence from this client, not attestation of the host.
  Map<String, Object?>? pathStatus;

  ChatMessage.user(String text)
    : this(id: const Uuid().v4(), isUser: true, text: text);

  ChatMessage.streaming(String text)
    : this(id: const Uuid().v4(), isUser: false, text: text, streaming: true);

  /// A saved answer that was still streaming was cut off when the app
  /// stopped: it loads as a stopped answer, never as one still streaming.
  factory ChatMessage.fromJson(Map<String, dynamic> json) {
    final isUser = json['is_user'] as bool? ?? false;
    final text = isUser
        ? json['text'] as String
        : sanitizeAssistantText(json['text'] as String);
    final interrupted = json['streaming'] as bool? ?? false;
    return ChatMessage(
      id: json['id'] as String,
      isUser: isUser,
      text: text,
      meta: json['meta'] as String?,
      tokensPerSecond: (json['tokens_per_second'] as num?)?.toDouble(),
      truncated: json['truncated'] as bool? ?? false,
      error:
          json['error'] as bool? ??
          (!isUser && _looksLikeLegacyError(text)),
      stopped: interrupted || (json['stopped'] as bool? ?? false),
      activity: [
        for (final item in json['activity'] as List? ?? const [])
          if (item is Map) ToolActivity.fromJson(item.cast<String, dynamic>()),
      ],
      sources: [
        for (final item in json['sources'] as List? ?? const [])
          if (item is Map) SourceRef.fromJson(item.cast<String, dynamic>()),
      ],
      pathStatus: (json['path_status'] as Map?)?.cast<String, Object?>(),
    );
  }

  /// Answers saved before errors were marked carry the error as their
  /// text, sometimes after a partial answer.
  static bool _looksLikeLegacyError(String text) =>
      text == const ModelNotLoadedException().message ||
      RegExp(
        r'(^|\n\n)(Local|Network) inference failed: ',
      ).hasMatch(text);

  Map<String, dynamic> toJson() => {
    'id': id,
    'is_user': isUser,
    'text': text,
    'streaming': streaming,
    'meta': meta,
    if (tokensPerSecond != null) 'tokens_per_second': tokensPerSecond,
    if (truncated) 'truncated': true,
    if (error) 'error': true,
    if (stopped) 'stopped': true,
    if (activity.isNotEmpty)
      'activity': activity.map((step) => step.toJson()).toList(),
    if (sources.isNotEmpty)
      'sources': sources.map((source) => source.toJson()).toList(),
    if (pathStatus != null) 'path_status': pathStatus,
  };
}

/// Removes private model reasoning from both live and persisted output.
/// While a leading think block is incomplete, nothing from it is exposed.
String sanitizeAssistantText(String text) {
  var result = text;
  final leadingOpen = RegExp(
    r'^\s*<think>',
    caseSensitive: false,
  ).firstMatch(result);
  if (leadingOpen != null) {
    final close = result.toLowerCase().indexOf('</think>', leadingOpen.end);
    if (close < 0) return '';
    result = result.substring(close + '</think>'.length);
  }

  result = result.replaceAll(
    RegExp(r'<think>.*?</think>', caseSensitive: false, dotAll: true),
    '',
  );
  result = result.replaceAll(RegExp(r'</?think>', caseSensitive: false), '');
  return result.trimLeft();
}

/// Why a chat can't be answered at all, such as a model that is not
/// downloaded. Its message is shown as the answer.
class ChatUnavailableException implements Exception {
  const ChatUnavailableException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Raised when chatting with an on-device model that has not been loaded.
class ModelNotLoadedException implements Exception {
  const ModelNotLoadedException();

  String get message =>
      'This model is not loaded. Press Load next to the model name to start '
      'chatting, and Eject to free its memory when you are done.';

  @override
  String toString() => message;
}
