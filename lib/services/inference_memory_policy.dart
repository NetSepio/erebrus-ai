import 'device_info_service.dart';
import 'inference_contract.dart';

class InferenceMemoryPlan {
  const InferenceMemoryPlan({
    required this.contextSize,
    required this.gpuLayerCount,
    required this.reservedSystemBytes,
    required this.reason,
  });

  final int contextSize;
  final int? gpuLayerCount;
  final int reservedSystemBytes;
  final String reason;
}

/// Conservative defaults that leave room for the OS and foreground UI.
class InferenceMemoryPolicy {
  const InferenceMemoryPolicy();

  InferenceMemoryPlan plan({
    required DeviceProfile device,
    required BackendKind backend,
  }) {
    final ramGB = device.ramGB;
    final mobile = device.type == DeviceType.mobile;
    final baselineContextSize = mobile
        ? (ramGB < 6
              ? 1024
              : ramGB < 8
              ? 2048
              : 4096)
        : (ramGB < 12
              ? 4096
              : ramGB < 24
              ? 8192
              : 16384);
    final contextSize = backend == BackendKind.turboQuant
        ? mobile
              ? (ramGB < 6
                    ? 1024
                    : ramGB < 8
                    ? 2048
                    : ramGB < 12
                    ? 4096
                    : 8192)
              : (ramGB < 8
                    ? 4096
                    : ramGB < 16
                    ? 8192
                    : ramGB < 32
                    ? 16384
                    : 32768)
        : baselineContextSize;
    final reserveGB = mobile
        ? (ramGB < 6 ? 1.5 : 2.0)
        : (ramGB < 12 ? 3.0 : 4.0);
    final appleSilicon =
        device.platform == 'macos-arm64' || device.platform == 'ios-arm64';
    final gpuLayerCount = backend == BackendKind.llamaCpp && appleSilicon
        ? 99
        : null;

    return InferenceMemoryPlan(
      contextSize: contextSize,
      gpuLayerCount: gpuLayerCount,
      reservedSystemBytes: (reserveGB * 1024 * 1024 * 1024).round(),
      reason:
          '$contextSize-token cache with ${reserveGB.toStringAsFixed(1)} GB '
          'reserved for the OS'
          '${backend == BackendKind.turboQuant ? '; compressed q8_0/turbo3 KV enabled' : ''}'
          '${gpuLayerCount == null ? '' : '; Metal offload enabled'}',
    );
  }
}

/// The most recent turns of [history] that fit in [contextSize] tokens next
/// to [systemPrompt], [prompt] and [outputTokens] of answer.
///
/// Only user and assistant turns are kept, as whole user-then-assistant
/// pairs, so the result alternates and ends with an answer: chat templates
/// such as Gemma's refuse anything else. Consecutive turns from one role are
/// joined, and a question left without an answer is dropped. Tokens are
/// estimated at three characters each plus a few for the template, which
/// overestimates English and leaves room to spare.
List<InferenceMessage> fitChatHistory({
  required List<InferenceMessage> history,
  required String systemPrompt,
  required String prompt,
  required int contextSize,
  required int outputTokens,
}) {
  final turns = <InferenceMessage>[];
  for (final message in history) {
    final role = message.role.toLowerCase();
    if (role != 'user' && role != 'assistant') continue;
    if (message.content.trim().isEmpty) continue;
    if (turns.isEmpty && role == 'assistant') continue;
    if (turns.isNotEmpty && turns.last.role == role) {
      turns.last = InferenceMessage(
        role: role,
        content: '${turns.last.content}\n\n${message.content}',
      );
    } else {
      turns.add(InferenceMessage(role: role, content: message.content));
    }
  }
  if (turns.isNotEmpty && turns.last.role == 'user') turns.removeLast();

  int estimate(String text) => (text.length / 3).ceil() + 8;
  var budget =
      contextSize -
      outputTokens -
      (systemPrompt.trim().isEmpty ? 0 : estimate(systemPrompt)) -
      estimate(prompt);
  var start = turns.length;
  while (start >= 2) {
    final cost =
        estimate(turns[start - 2].content) + estimate(turns[start - 1].content);
    if (cost > budget) break;
    budget -= cost;
    start -= 2;
  }
  return turns.sublist(start);
}
