import 'package:erebrus_ai/services/device_info_service.dart';
import 'package:erebrus_ai/services/inference_contract.dart';
import 'package:erebrus_ai/services/inference_memory_policy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const policy = InferenceMemoryPolicy();

  test('constrained phones use a small cache and preserve system memory', () {
    final result = policy.plan(
      device: const DeviceProfile(
        type: DeviceType.mobile,
        ramBytes: 4 * 1024 * 1024 * 1024,
        name: '4 GB phone',
        platform: 'android-arm64',
      ),
      backend: BackendKind.llamaCpp,
    );

    expect(result.contextSize, 1024);
    expect(result.gpuLayerCount, isNull);
    expect(
      result.reservedSystemBytes,
      greaterThanOrEqualTo(1.5 * 1024 * 1024 * 1024),
    );
  });

  test('Apple-silicon Macs offload llama.cpp while bounding context', () {
    final result = policy.plan(
      device: const DeviceProfile(
        type: DeviceType.desktop,
        ramBytes: 8 * 1024 * 1024 * 1024,
        name: 'M1',
        platform: 'macos-arm64',
      ),
      backend: BackendKind.llamaCpp,
    );

    expect(result.contextSize, 4096);
    expect(result.gpuLayerCount, 99);
    expect(result.reason, contains('Metal offload enabled'));
  });

  test('high-memory MLX keeps GPU layers native and grows cache carefully', () {
    final result = policy.plan(
      device: const DeviceProfile(
        type: DeviceType.desktop,
        ramBytes: 32 * 1024 * 1024 * 1024,
        name: 'M-series',
        platform: 'macos-arm64',
      ),
      backend: BackendKind.mlx,
    );

    expect(result.contextSize, 16384);
    expect(result.gpuLayerCount, isNull);
    expect(result.reservedSystemBytes, 4 * 1024 * 1024 * 1024);
  });

  test('validated TurboQuant grows the desktop context cache', () {
    final result = policy.plan(
      device: const DeviceProfile(
        type: DeviceType.desktop,
        ramBytes: 32 * 1024 * 1024 * 1024,
        name: 'CUDA workstation',
        platform: 'linux-x64',
      ),
      backend: BackendKind.turboQuant,
    );

    expect(result.contextSize, 32768);
    expect(result.reason, contains('compressed q8_0/turbo3 KV enabled'));
  });

  test('TurboQuant mobile growth is limited to high-memory phones', () {
    final result = policy.plan(
      device: const DeviceProfile(
        type: DeviceType.mobile,
        ramBytes: 12 * 1024 * 1024 * 1024,
        name: 'Android flagship',
        platform: 'android-arm64',
      ),
      backend: BackendKind.turboQuant,
    );

    expect(result.contextSize, 8192);
    expect(result.reason, contains('compressed q8_0/turbo3 KV enabled'));
  });
  group('fitChatHistory', () {
    InferenceMessage turn(String role, String content) =>
        InferenceMessage(role: role, content: content);
    List<String> describe(List<InferenceMessage> turns) => [
      for (final turn in turns) '${turn.role}: ${turn.content}',
    ];

    test('keeps earlier turns so a follow-up has its context', () {
      final fitted = fitChatHistory(
        history: [
          turn('user', 'Summarize this'),
          turn('assistant', 'A long summary'),
        ],
        systemPrompt: 'Be brief',
        prompt: 'make it shorter',
        contextSize: 2048,
        outputTokens: 768,
      );
      expect(describe(fitted), [
        'user: Summarize this',
        'assistant: A long summary',
      ]);
    });

    test('alternates, starting with a question and ending with its answer',
        () {
      final fitted = fitChatHistory(
        history: [
          turn('assistant', 'Hello! How can I help?'),
          turn('user', 'First'),
          turn('user', 'and second'),
          turn('system', 'ignored'),
          turn('assistant', 'Answer'),
          turn('user', 'Unanswered'),
        ],
        systemPrompt: '',
        prompt: 'Next',
        contextSize: 4096,
        outputTokens: 512,
      );
      expect(describe(fitted), [
        'user: First\n\nand second',
        'assistant: Answer',
      ]);
    });

    test('drops the oldest pairs first when the context is small', () {
      final words = 'word ' * 120; // about 200 tokens each
      final fitted = fitChatHistory(
        history: [
          turn('user', 'old $words'),
          turn('assistant', 'old $words'),
          turn('user', 'new $words'),
          turn('assistant', 'new $words'),
        ],
        systemPrompt: '',
        prompt: 'Next',
        contextSize: 1024,
        outputTokens: 512,
      );
      expect(fitted, hasLength(2));
      expect(fitted.first.content, startsWith('new'));
    });

    test('sends no history when the prompt fills the context', () {
      final fitted = fitChatHistory(
        history: [turn('user', 'Hi'), turn('assistant', 'Hello')],
        systemPrompt: '',
        prompt: 'x' * 3000,
        contextSize: 1024,
        outputTokens: 256,
      );
      expect(fitted, isEmpty);
    });
  });
}
