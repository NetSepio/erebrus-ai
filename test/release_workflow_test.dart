import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// The v1.1.3 release failed because build-macos could not get a macos-26
/// runner, and it only wanted one so that it could decide it had nothing to
/// do: the ENABLE_MACOS_BUILD gate was a step, so the job had to be scheduled
/// before the gate could run. The cancelled job then skipped github-release
/// and stranded Android artifacts that had already built.
///
/// These tests pin the shape that prevents it. Nothing here fails at compile
/// time, and the cost of a regression is a release that cannot publish.
void main() {
  final workflow = File('.github/workflows/release.yml');

  /// The lines of one top-level job, from `  <name>:` to the next job.
  String jobBlock(String name) {
    final lines = workflow.readAsLinesSync();
    final start = lines.indexWhere((l) => l == '  $name:');
    expect(start, isNot(-1), reason: 'no job named $name in release.yml');
    var end = lines.length;
    for (var i = start + 1; i < lines.length; i++) {
      // The next line indented exactly two spaces starts the next job.
      if (RegExp(r'^  \S').hasMatch(lines[i])) {
        end = i;
        break;
      }
    }
    // Comment lines are dropped: a prose explanation mentioning !cancelled()
    // must not be able to satisfy an assertion about the condition itself.
    return lines
        .sublist(start, end)
        .where((l) => !RegExp(r'^\s*#').hasMatch(l))
        .join('\n');
  }

  group('build-macos', () {
    test('is gated on the job, so no runner is requested when disabled', () {
      final block = jobBlock('build-macos');

      // A job-level `if` is evaluated by GitHub before a runner is allocated.
      // Moved back onto the steps, this job would queue for a scarce macOS
      // runner purely in order to skip, and a capacity shortage would fail it.
      expect(
        block,
        matches(RegExp(r'^    if:.*ENABLE_MACOS_BUILD', multiLine: true)),
        reason:
            'build-macos needs a job-level `if` on vars.ENABLE_MACOS_BUILD, '
            'not a gate step.',
      );
    });

    test('has no leftover step-level gate', () {
      expect(
        workflow.readAsStringSync(),
        isNot(contains('steps.gate')),
        reason:
            'a step-level gate is what made the job need a runner in order '
            'to skip.',
      );
    });
  });

  group('github-release', () {
    late String block;
    setUp(() => block = jobBlock('github-release'));

    test('still runs when the macOS build is skipped', () {
      // A skipped dependency skips its dependents unless the condition holds
      // a status function, so without one of these the release never
      // publishes while ENABLE_MACOS_BUILD is unset.
      expect(
        block,
        anyOf(contains('!cancelled()'), contains('always()')),
        reason:
            'without a status function in the `if`, a skipped build-macos '
            'skips github-release too.',
      );
      expect(
        block,
        contains("needs.build-macos.result == 'skipped'"),
        reason: 'a skipped macOS build must not block the release.',
      );
    });

    test('still blocks on a build that genuinely failed', () {
      // !cancelled() alone would publish a release off a failed build.
      for (final job in const [
        'prepare',
        'build-android',
        'build-linux',
        'build-windows',
      ]) {
        expect(
          block,
          contains("needs.$job.result == 'success'"),
          reason: 'github-release must require $job to have succeeded.',
        );
      }
    });

    test('is still limited to tags', () {
      expect(block, contains("github.ref_type == 'tag'"));
    });
  });

  test('pins third-party actions by commit SHA', () {
    // Every job sees the workflow-level secrets and build-android holds the
    // signing keys, so a moved tag on a third-party action would run someone
    // else's code with them. GitHub's own actions/* and local actions are
    // left on their tags.
    final uses = RegExp(r'^\s*(?:-\s+)?uses:\s*(\S+)(.*)$', multiLine: true)
        .allMatches(workflow.readAsStringSync())
        .map((match) => (match.group(1)!, match.group(2)!.trim()))
        .where(
          (use) => !use.$1.startsWith('actions/') && !use.$1.startsWith('./'),
        )
        .toList();
    expect(uses, isNotEmpty);
    for (final (action, comment) in uses) {
      expect(
        action,
        matches(RegExp(r'^[\w.-]+/[\w./-]+@[0-9a-f]{40}$')),
        reason: '$action must be pinned to a full commit SHA.',
      );
      expect(
        comment,
        matches(RegExp(r'^# v\d+\.\d+\.\d+$')),
        reason: '$action needs its release tag in a comment.',
      );
    }
  });
}
