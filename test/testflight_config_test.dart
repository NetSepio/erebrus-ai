import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// The TestFlight pipeline is config, not code: nothing here fails at compile
/// time, and a wrong value surfaces as a rejected upload twenty minutes into a
/// tagged release. These tests pin the parts that are easy to break silently.
void main() {
  group('App Store export options', () {
    for (final platform in const ['ios', 'macos']) {
      test('$platform exports for App Store Connect, not for local testing', () {
        final plist = File('$platform/ExportOptions-AppStore.plist');
        expect(
          plist.existsSync(),
          isTrue,
          reason:
              '$platform/ExportOptions-AppStore.plist is what '
              'scripts/testflight-upload.sh and the TestFlight workflow pass '
              'to xcodebuild -exportArchive.',
        );

        final contents = plist.readAsStringSync();

        // 'app-store' still parses but is deprecated, and 'release-testing'
        // would produce an archive App Store Connect refuses.
        expect(
          contents,
          contains('<string>app-store-connect</string>'),
          reason: 'method must be app-store-connect.',
        );

        // Defaults to YES, which lets Xcode rewrite CFBundleVersion during
        // upload. pubspec.yaml is the source of truth, and release.yml's
        // prepare job already checks the tag against it.
        expect(
          contents,
          stringContainsInOrder([
            '<key>manageAppVersionAndBuildNumber</key>',
            '<false/>',
          ]),
          reason:
              'manageAppVersionAndBuildNumber must be false so the build '
              'number stays the one in pubspec.yaml.',
        );

        expect(
          contents,
          contains('<string>76KW3AMAW5</string>'),
          reason: "teamID must be NetSepio's Apple Developer team.",
        );
      });
    }
  });

  group('TestFlight workflow', () {
    final workflow = File('.github/workflows/testflight.yml');

    test('exists and is driven by a version tag', () {
      expect(workflow.existsSync(), isTrue);
      final contents = workflow.readAsStringSync();
      expect(contents, contains('tags:'));
      expect(contents, contains('"v*"'));
    });

    test('runs the setup every Apple build here needs', () {
      final contents = workflow.readAsStringSync();

      // Skipping any of these does not fail fast: pub get without
      // pin-spm-platforms.sh fails in Swift package resolution, and a missing
      // pod install fails when xcodebuild opens the workspace.
      for (final step in const [
        'scripts/write-ci-env.sh',
        'scripts/pin-spm-platforms.sh ios',
        'scripts/pin-spm-platforms.sh macos',
        'pod install',
      ]) {
        expect(
          contents,
          contains(step),
          reason: '$step is missing from the TestFlight workflow.',
        );
      }
    });

    test('references scripts that exist', () {
      final contents = workflow.readAsStringSync();
      final referenced = RegExp(r'scripts/[a-z0-9-]+\.sh')
          .allMatches(contents)
          .map((m) => m.group(0)!)
          .toSet();
      expect(referenced, isNotEmpty);
      for (final script in referenced) {
        expect(
          File(script).existsSync(),
          isTrue,
          reason: '$script is referenced by the workflow but does not exist.',
        );
      }
    });

    test('tears the signing keychain down in the job, not in the action', () {
      // A composite action's steps run inline, so an `if: always()` cleanup
      // step inside one would delete the keychain before the archive runs.
      // The teardown has to live in the job.
      expect(
        workflow.readAsStringSync(),
        contains('security delete-keychain'),
        reason: 'the job must delete the temporary signing keychain.',
      );
      expect(
        File('.github/actions/apple-signing/action.yml').readAsStringSync(),
        isNot(contains('delete-keychain')),
        reason:
            'cleanup inside the composite action would run immediately after '
            'setup and break the archive.',
      );
    });
  });

  group('local upload script', () {
    test('is executable and refuses to run without credentials', () {
      final script = File('scripts/testflight-upload.sh');
      expect(script.existsSync(), isTrue);

      final contents = script.readAsStringSync();
      expect(contents, contains('ASC_KEY_ID'));
      expect(contents, contains('ASC_ISSUER_ID'));
      expect(
        contents,
        contains('set -euo pipefail'),
        reason: 'a half-finished upload should stop, not continue.',
      );

      if (Platform.isMacOS || Platform.isLinux) {
        final mode = script.statSync().mode;
        expect(
          mode & 0x40 != 0,
          isTrue,
          reason: 'scripts/testflight-upload.sh must be executable.',
        );
      }
    });
  });
}
