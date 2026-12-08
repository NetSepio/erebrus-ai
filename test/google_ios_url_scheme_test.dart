import 'dart:io';

import 'package:erebrus_ai/auth/social_login.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Google Sign-In on iOS needs the reversed client id registered as a URL
/// scheme. Without it GIDSignIn raises an Objective-C exception that ends the
/// app, so the build registers it and the app checks before signing in.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const clientId = '1234-abcDEF.apps.googleusercontent.com';
  const channel = MethodChannel('erebrus.ai/device_info');

  test('the reversed client id is Google\'s REVERSED_CLIENT_ID', () {
    expect(
      googleReversedClientId(clientId),
      'com.googleusercontent.apps.1234-abcDEF',
    );
  });

  group('iosRegistersUrlScheme', () {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    tearDown(() => messenger.setMockMethodCallHandler(channel, null));

    Future<bool> answer(Object? Function(MethodCall) reply) {
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'hasUrlScheme');
        expect(call.arguments, 'com.googleusercontent.apps.1234-abcDEF');
        return reply(call);
      });
      return iosRegistersUrlScheme(googleReversedClientId(clientId));
    }

    test('true only when the app says the scheme is registered', () async {
      expect(await answer((_) => true), isTrue);
      expect(await answer((_) => false), isFalse);
      expect(await answer((_) => null), isFalse);
    });

    test('an error or a missing handler counts as not registered', () async {
      expect(
        await answer((_) => throw PlatformException(code: 'boom')),
        isFalse,
      );
      expect(await iosRegistersUrlScheme('anything'), isFalse);
    });
  });

  test('Info.plist registers the scheme from the build setting', () {
    final plist = File('ios/Runner/Info.plist').readAsStringSync();
    expect(plist, contains(r'<string>$(GOOGLE_REVERSED_CLIENT_ID)</string>'));
  });

  test('both configurations define a well-formed placeholder first', () {
    for (final name in ['Debug', 'Release']) {
      final lines = File(
        'ios/Flutter/$name.xcconfig',
      ).readAsLinesSync().map((l) => l.trim()).toList();
      final placeholder = lines.indexWhere(
        (l) => l.startsWith('GOOGLE_REVERSED_CLIENT_ID ='),
      );
      final include = lines.indexOf('#include? "GoogleSignIn.xcconfig"');
      expect(placeholder, greaterThanOrEqualTo(0), reason: name);
      // An empty scheme fails App Store validation (ITMS-90158).
      expect(
        lines[placeholder].split('=').last.trim(),
        matches(RegExp(r'^[A-Za-z][A-Za-z0-9.+-]*$')),
        reason: name,
      );
      expect(include, greaterThan(placeholder), reason: '$name: override');
    }
  });

  /// Runs a copy of the build script against [dotenv] and returns what it
  /// wrote, or null when it wrote nothing.
  Future<String?> runScript(String dotenv) async {
    final root = await Directory.systemTemp.createTemp('gsi-xcconfig-');
    addTearDown(() => root.delete(recursive: true));
    await Directory('${root.path}/scripts').create();
    await Directory('${root.path}/ios/Flutter').create(recursive: true);
    final script = File('${root.path}/scripts/write-google-ios-xcconfig.sh');
    await File('scripts/write-google-ios-xcconfig.sh').copy(script.path);
    await File('${root.path}/.env').writeAsString(dotenv);
    final run = await Process.run(
      'bash',
      [script.path],
      environment: {'GOOGLE_IOS_CLIENT_ID': ''},
    );
    expect(run.exitCode, 0, reason: '${run.stderr}');
    final out = File('${root.path}/ios/Flutter/GoogleSignIn.xcconfig');
    return out.existsSync() ? out.readAsStringSync() : null;
  }

  final scheme =
      'GOOGLE_REVERSED_CLIENT_ID = ${googleReversedClientId(clientId)}\n';

  test('the build script writes the scheme the app checks for', () async {
    expect(
      await runScript('GOOGLE_IOS_CLIENT_ID="$clientId"\n'),
      contains(scheme),
    );
  });

  test('the build script reads .env as the app does', () async {
    // RuntimeConfig keeps the last value that is not empty, so a later empty
    // line must not leave the app with an id and no URL scheme.
    for (final dotenv in [
      'GOOGLE_IOS_CLIENT_ID=$clientId\nGOOGLE_IOS_CLIENT_ID=\n',
      "GOOGLE_IOS_CLIENT_ID='$clientId'\r\nGOOGLE_IOS_CLIENT_ID=\"\"\r\n",
      '  GOOGLE_IOS_CLIENT_ID = $clientId  \n# GOOGLE_IOS_CLIENT_ID=x',
    ]) {
      expect(await runScript(dotenv), contains(scheme), reason: dotenv);
    }
    expect(await runScript('GOOGLE_IOS_CLIENT_ID=\n'), isNull);
  });
}
