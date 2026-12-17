import 'dart:async';

import 'package:erebrus_ai/services/chat_service.dart';
import 'package:erebrus_ai/services/network_inference_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('StreamingAnswer', () {
    test('shows nothing of a leading think block, then streams', () {
      final answer = StreamingAnswer();
      expect(answer.add('  <thi'), isEmpty);
      expect(answer.add('nk>private'), isEmpty);
      expect(answer.add(' reasoning</think>'), isEmpty);
      expect(answer.add('\n\n'), isEmpty);
      expect(answer.add('Visible'), 'Visible');
      expect(answer.add(' answer'), 'Visible answer');
      expect(answer.finish(), 'Visible answer');
    });

    test('appends chunks once the answer starts without a think block', () {
      final answer = StreamingAnswer();
      expect(answer.add('Hello'), 'Hello');
      expect(answer.add(', world'), 'Hello, world');
      expect(answer.finish(), 'Hello, world');
    });

    test('finish matches sanitizing the whole reply', () {
      const chunks = ['<think>a</think>', 'Text ', '<think>b</think>', 'end'];
      final answer = StreamingAnswer();
      chunks.forEach(answer.add);
      expect(answer.finish(), sanitizeAssistantText(chunks.join()));
    });
  });

  group('chatHistoryTurns', () {
    ChatMessage user(String text) => ChatMessage.user(text);
    ChatMessage reply(String text, {bool error = false}) =>
        ChatMessage(id: text, isUser: false, text: text, error: error);
    List<String> describe(List<NetworkChatTurn> turns) => [
      for (final turn in turns) '${turn.role}: ${turn.content}',
    ];

    test('keeps answered questions as alternating pairs', () {
      expect(
        describe(
          chatHistoryTurns([
            user('Summarize this'),
            reply('A summary'),
            user('Thanks'),
            reply('You are welcome'),
          ]),
        ),
        [
          'user: Summarize this',
          'assistant: A summary',
          'user: Thanks',
          'assistant: You are welcome',
        ],
      );
    });

    test('leaves out errors and the questions they failed to answer', () {
      expect(
        describe(
          chatHistoryTurns([
            user('First'),
            reply('Network inference failed: no route', error: true),
            user('Second'),
            reply('Answer'),
            user('Unanswered'),
            user('Third'),
            ChatMessage.streaming('half'),
          ]),
        ),
        ['user: Second', 'assistant: Answer'],
      );
    });

    test('keeps the most recent whole pairs', () {
      final turns = chatHistoryTurns([
        for (var i = 0; i < 4; i++) ...[user('q$i'), reply('a$i')],
      ], maxTurns: 3);
      expect(describe(turns), ['user: q3', 'assistant: a3']);
    });
  });

  group('ChatMessage', () {
    test('an answer saved while streaming loads as stopped', () {
      final message = ChatMessage.fromJson({
        'id': 'a',
        'is_user': false,
        'text': 'Half an ans',
        'streaming': true,
      });
      expect(message.streaming, isFalse);
      expect(message.stopped, isTrue);
      expect(message.error, isFalse);
    });

    test('errors and stops survive a save', () {
      final saved = ChatMessage(
        id: 'a',
        isUser: false,
        text: 'Could not reach',
        error: true,
        stopped: true,
      ).toJson();
      final loaded = ChatMessage.fromJson(saved);
      expect(loaded.error, isTrue);
      expect(loaded.stopped, isTrue);
    });

    test('recognises error text saved before errors were marked', () {
      for (final text in [
        'Network inference failed: Could not reach Ollama',
        'Partial answer\n\nLocal inference failed: out of memory',
        const ModelNotLoadedException().message,
      ]) {
        final message = ChatMessage.fromJson({
          'id': 'a',
          'is_user': false,
          'text': text,
        });
        expect(message.error, isTrue, reason: text);
      }
      final answer = ChatMessage.fromJson({
        'id': 'c',
        'is_user': false,
        'text': 'Inference failed because the model was small.',
      });
      expect(answer.error, isFalse);
    });
  });

  group('ChatService', () {
    final chat = ChatService.instance;
    late List<List<NetworkChatTurn>> histories;

    setUp(() async {
      histories = [];
      await chat.newSession();
    });
    tearDown(() async {
      await chat.stop();
      chat.debugInferOverride = null;
    });

    ChatMessage lastAnswer() =>
        chat.messagesFor(chat.activeSessionId).lastWhere((m) => !m.isUser);

    test('Stop keeps the partial answer, marked stopped, not an error',
        () async {
      final tokens = StreamController<String>();
      addTearDown(tokens.close);
      chat.debugInferOverride = (_, _) => tokens.stream;
      final sending = chat.send('Write a long story');
      await pumpEventQueue();
      expect(chat.isGenerating, isTrue);
      tokens.add('Once upon');
      await pumpEventQueue();
      expect(lastAnswer().text, 'Once upon');

      // The stream has stalled: Stop must not wait for it.
      await chat.stop();
      await sending.timeout(const Duration(seconds: 2));
      final answer = lastAnswer();
      expect(answer.text, 'Once upon');
      expect(answer.stopped, isTrue);
      expect(answer.error, isFalse);
      expect(answer.streaming, isFalse);
      expect(chat.isGenerating, isFalse);
    });

    test('a stop that ends the stream with an error adds no error text',
        () async {
      final tokens = StreamController<String>();
      addTearDown(tokens.close);
      chat.debugInferOverride = (_, _) => tokens.stream;
      final sending = chat.send('Hi');
      await pumpEventQueue();
      tokens.add('Hel');
      await pumpEventQueue();
      final stopping = chat.stop();
      tokens.addError(const GenerationCancelledException());
      await stopping;
      await sending;
      expect(lastAnswer().text, 'Hel');
      expect(lastAnswer().error, isFalse);
    });

    test('a failure is marked as an error and kept out of the history',
        () async {
      chat.debugInferOverride = (_, history) {
        histories.add(history);
        return histories.length == 1
            ? Stream.error(Exception('boom'))
            : Stream.value('Fine');
      };
      await chat.send('First question');
      final failed = lastAnswer();
      expect(failed.error, isTrue);
      expect(failed.text, contains('Local inference failed'));

      await chat.send('Second question');
      expect(histories.last, isEmpty);
      await chat.send('Third question');
      expect(
        histories.last.map((turn) => '${turn.role}: ${turn.content}'),
        ['user: Second question', 'assistant: Fine'],
      );
    });

    test('a second send while answering is ignored', () async {
      final tokens = StreamController<String>();
      addTearDown(tokens.close);
      chat.debugInferOverride = (_, _) => tokens.stream;
      final sending = chat.send('One');
      await pumpEventQueue();
      await chat.send('Two');
      expect(
        chat.messagesFor(chat.activeSessionId).where((m) => m.isUser),
        hasLength(1),
      );
      await tokens.close();
      await sending;
    });

    test('asks for a page under its answer and passes the reply on',
        () async {
      final answer = ChatMessage.streaming('');
      final url = Uri.parse('https://elsewhere.example/?q=1');
      final allowed = chat.requestFetchApproval(answer, url);
      expect(chat.pendingFetchApproval?.url, url);
      expect(chat.pendingFetchApproval?.messageId, answer.id);
      chat.answerFetchApproval(true);
      expect(await allowed, isTrue);
      expect(chat.pendingFetchApproval, isNull);

      final declined = chat.requestFetchApproval(answer, url);
      chat.answerFetchApproval(false);
      expect(await declined, isFalse);
    });

    test('Stop declines a pending page request', () async {
      final tokens = StreamController<String>();
      addTearDown(tokens.close);
      chat.debugInferOverride = (_, _) => tokens.stream;
      final sending = chat.send('Look something up');
      await pumpEventQueue();
      final approval = chat.requestFetchApproval(
        lastAnswer(),
        Uri.parse('https://elsewhere.example/'),
      );
      await chat.stop();
      expect(await approval, isFalse);
      await sending;
      expect(chat.pendingFetchApproval, isNull);
    });
  });
}
