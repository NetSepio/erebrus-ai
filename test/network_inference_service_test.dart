import 'dart:async';
import 'dart:convert';

import 'package:erebrus_ai/services/network_inference_service.dart';
import 'package:erebrus_ai/services/node_discovery_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  const target = NetworkModelTarget(
    nodeId: 'mac-node',
    nodeName: 'Studio Mac',
    host: '192.168.1.24',
    port: 11434,
    accessToken: 'lan-token',
    modelId: 'bonsai-4b',
    modelName: 'Bonsai 4B',
  );

  test('streams authenticated completion chunks from a LAN node', () async {
    late http.Request captured;
    final client = MockClient((request) async {
      captured = request;
      return http.Response(
        [
          'data: ${jsonEncode({
            'choices': [
              {
                'delta': {'content': 'Hello '},
              },
            ],
          })}',
          '',
          'data: ${jsonEncode({
            'choices': [
              {
                'delta': {'content': 'from Mac'},
              },
            ],
          })}',
          '',
          'data: [DONE]',
          '',
        ].join('\n'),
        200,
        headers: {'content-type': 'text/event-stream'},
      );
    });
    final service = NetworkInferenceService(client: client);

    final result = await service
        .generate(target: target, prompt: 'Hi', systemPrompt: 'Be concise')
        .join();

    expect(result, 'Hello from Mac');
    expect(captured.method, 'POST');
    expect(captured.url.path, '/v1/chat/completions');
    expect(captured.headers['authorization'], 'Bearer lan-token');
    final payload = jsonDecode(captured.body) as Map<String, dynamic>;
    expect(payload['model'], 'bonsai-4b');
    expect(payload['stream'], isTrue);
    expect((payload['messages'] as List).last['content'], 'Hi');
    expect(service.isGenerating, isFalse);
  });

  test(
    'surfaces a server inference error instead of a download prompt',
    () async {
      final client = MockClient(
        (_) async => http.Response(
          jsonEncode({
            'error': {'message': 'Model is busy'},
          }),
          503,
        ),
      );
      final service = NetworkInferenceService(client: client);

      await expectLater(
        service.generate(target: target, prompt: 'Hi'),
        emitsError(
          isA<NetworkInferenceException>().having(
            (error) => error.message,
            'message',
            'Model is busy',
          ),
        ),
      );
    },
  );
  String chunk(String text) => 'data: ${jsonEncode({
    'choices': [
      {
        'delta': {'content': text},
      },
    ],
  })}\n\n';

  /// A server whose response body is [body], left open until the test ends.
  MockClient streamingClient(StreamController<List<int>> body) =>
      MockClient.streaming(
        (request, _) async => http.StreamedResponse(body.stream, 200),
      );

  group('stop', () {
    test('ends a stalled stream at once, as a stop and not an error', () async {
      final body = StreamController<List<int>>();
      addTearDown(body.close);
      final service = NetworkInferenceService(client: streamingClient(body));
      final received = <String>[];
      final done = Completer<Object?>();
      service
          .generate(target: target, prompt: 'Hi')
          .listen(
            received.add,
            onError: done.complete,
            onDone: () {
              if (!done.isCompleted) done.complete(null);
            },
          );
      body.add(utf8.encode(chunk('Partial')));
      await pumpEventQueue();
      expect(received, ['Partial']);
      expect(service.isGenerating, isTrue);

      await service.cancel();
      final error = await done.future.timeout(const Duration(seconds: 2));
      expect(error, isA<GenerationCancelledException>());
      expect(service.isGenerating, isFalse);
    });

    test('ends a request still waiting for its response', () async {
      final service = NetworkInferenceService(
        client: MockClient((_) => Completer<http.Response>().future),
      );
      final result = expectLater(
        service.generate(target: target, prompt: 'Hi'),
        emitsError(isA<GenerationCancelledException>()),
      );
      await pumpEventQueue();
      await service.cancel();
      await result.timeout(const Duration(seconds: 2));
    });

    test('a stopped run does not end the next one', () async {
      final first = StreamController<List<int>>();
      final second = StreamController<List<int>>();
      addTearDown(first.close);
      addTearDown(second.close);
      var requests = 0;
      final service = NetworkInferenceService(
        client: MockClient.streaming(
          (request, _) async => http.StreamedResponse(
            (requests++ == 0 ? first : second).stream,
            200,
          ),
        ),
      );
      final stopped = expectLater(
        service.generate(target: target, prompt: 'Hi').drain<void>(),
        throwsA(isA<GenerationCancelledException>()),
      );
      await pumpEventQueue();
      await service.cancel();
      final next = service.generate(target: target, prompt: 'Again').join();
      await pumpEventQueue();
      await stopped;
      expect(service.isGenerating, isTrue);
      second
        ..add(utf8.encode(chunk('Fresh')))
        ..add(utf8.encode('data: [DONE]\n\n'));
      await second.close();
      expect(await next, 'Fresh');
      expect(service.isGenerating, isFalse);
    });
  });

  group('timeouts', () {
    test('a stream that stops mid-answer fails after the idle timeout',
        () async {
      final body = StreamController<List<int>>();
      addTearDown(body.close);
      final service = NetworkInferenceService(
        client: streamingClient(body),
        idleTimeout: const Duration(milliseconds: 50),
      );
      final result = expectLater(
        service.generate(target: target, prompt: 'Hi'),
        emitsInOrder([
          'Hello',
          emitsError(
            isA<NetworkInferenceException>().having(
              (error) => error.message,
              'message',
              contains('stopped responding'),
            ),
          ),
        ]),
      );
      body.add(utf8.encode(chunk('Hello')));
      await result.timeout(const Duration(seconds: 2));
      expect(service.isGenerating, isFalse);
    });

    test('comments while the model loads keep the first-byte deadline',
        () async {
      final body = StreamController<List<int>>();
      final service = NetworkInferenceService(
        client: streamingClient(body),
        firstByteTimeout: const Duration(seconds: 2),
        idleTimeout: const Duration(milliseconds: 50),
      );
      final answer = service.generate(target: target, prompt: 'Hi').join();
      body.add(utf8.encode(': connected\n\n'));
      // Longer than the idle timeout: the answer has not started yet.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      body
        ..add(utf8.encode(chunk('Loaded')))
        ..add(utf8.encode('data: [DONE]\n\n'));
      await body.close();
      expect(await answer, 'Loaded');
    });

    test('a response that never arrives fails after the first-byte timeout',
        () async {
      final service = NetworkInferenceService(
        client: MockClient((_) => Completer<http.Response>().future),
        firstByteTimeout: const Duration(milliseconds: 50),
      );
      await expectLater(
        service.generate(target: target, prompt: 'Hi'),
        emitsError(isA<NetworkInferenceException>()),
      );
      expect(service.isGenerating, isFalse);
    });
  });
}
