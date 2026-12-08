import 'dart:io';

import 'package:erebrus_ai/auth/social_login.dart';
import 'package:erebrus_ai/auth/wallet_auth_controller.dart';
import 'package:flutter_test/flutter_test.dart';

/// Erebrus AI 1.1.3 shipped to TestFlight with three iOS-only auth faults that
/// macOS never had:
///
///   * Apple sign-in failed with ASAuthorizationError 1000 because the iOS
///     target carried no entitlements file at all, while macOS has had
///     `com.apple.developer.applesignin` in Runner/Release.entitlements.
///   * Google sign-in terminated the process. GIDSignIn raises an Objective-C
///     exception when it has no client id, and iOS -- unlike Android, which
///     resolves its client from the package name and SHA-1 -- is never handed
///     one. An ObjC exception crossing a platform channel is not catchable in
///     Dart, so the crash was unconditional.
///   * Connect Wallet appeared to navigate back. AppKit's openModalView() calls
///     closeModal() when it thinks a modal is already open, and closeModal()
///     pops the root navigator without checking that a modal route is on it.
///
/// These tests pin each fix. The two project-file tests guard settings that no
/// compile step checks.
void main() {
  group('iOS Sign in with Apple entitlement', () {
    final entitlements = File('ios/Runner/Runner.entitlements');

    test('the iOS target has an entitlements file', () {
      expect(
        entitlements.existsSync(),
        isTrue,
        reason: 'ios/Runner/Runner.entitlements is what macOS already had; '
            'without it ASAuthorizationController fails with error 1000',
      );
    });

    test('it grants Sign in with Apple', () {
      final xml = entitlements.readAsStringSync();
      expect(xml, contains('com.apple.developer.applesignin'));
      // The key is useless without its value.
      final keyAt = xml.indexOf('com.apple.developer.applesignin');
      expect(xml.substring(keyAt), contains('<string>Default</string>'));
    });

    test('every Runner app configuration signs with it', () {
      final pbxproj = File(
        'ios/Runner.xcodeproj/project.pbxproj',
      ).readAsStringSync();

      // Each `buildSettings = { ... };` body, so a setting in one configuration
      // cannot satisfy an assertion about another.
      final bodies = RegExp(
        r'buildSettings = \{\n(.*?)\n\t\t\t\};',
        dotAll: true,
      ).allMatches(pbxproj).map((m) => m.group(1)!).toList();

      final runnerApp = bodies
          .where(
            (b) =>
                b.contains('PRODUCT_BUNDLE_IDENTIFIER = com.erebrus.ai;') &&
                b.contains('INFOPLIST_FILE = Runner/Info.plist;'),
          )
          .toList();

      // Debug, Release, Profile.
      expect(
        runnerApp,
        hasLength(3),
        reason: 'expected three Runner app build configurations',
      );
      for (final body in runnerApp) {
        expect(
          body,
          contains('CODE_SIGN_ENTITLEMENTS = Runner/Runner.entitlements;'),
          reason: 'a configuration without this builds an app that cannot '
              'use Sign in with Apple',
        );
      }
    });
  });

  group('googleSignInSupportedFor', () {
    test('iOS needs its own client id, not just the server one', () {
      expect(
        googleSignInSupportedFor(
          isAndroid: false,
          isIOS: true,
          hasServerClientId: true,
          hasIosClientId: false,
        ),
        isFalse,
        reason: 'offering the button here crashes the process in GIDSignIn',
      );
    });

    test('iOS is supported once the client id is configured', () {
      expect(
        googleSignInSupportedFor(
          isAndroid: false,
          isIOS: true,
          hasServerClientId: true,
          hasIosClientId: true,
        ),
        isTrue,
      );
    });

    test('Android needs no iOS client id', () {
      expect(
        googleSignInSupportedFor(
          isAndroid: true,
          isIOS: false,
          hasServerClientId: true,
          hasIosClientId: false,
        ),
        isTrue,
        reason: 'the iOS fix must not disable the shipped Android flow',
      );
    });

    test('no server client id means unsupported everywhere', () {
      for (final ios in [true, false]) {
        expect(
          googleSignInSupportedFor(
            isAndroid: !ios,
            isIOS: ios,
            hasServerClientId: false,
            hasIosClientId: true,
          ),
          isFalse,
        );
      }
    });

    test('desktop stays unsupported', () {
      expect(
        googleSignInSupportedFor(
          isAndroid: false,
          isIOS: false,
          hasServerClientId: true,
          hasIosClientId: true,
        ),
        isFalse,
      );
    });
  });

  group('walletModalActionFor', () {
    test('a stale open flag rebuilds instead of reopening', () {
      expect(
        walletModalActionFor(hasModal: true, ready: true, isOpen: true),
        WalletModalAction.rebuildThenOpen,
        reason: 'handing this state to openModalView() pops the page',
      );
    });

    test('a clean modal opens directly', () {
      expect(
        walletModalActionFor(hasModal: true, ready: true, isOpen: false),
        WalletModalAction.open,
      );
    });

    test('no modal or not ready is notReady', () {
      expect(
        walletModalActionFor(hasModal: false, ready: true, isOpen: false),
        WalletModalAction.notReady,
      );
      expect(
        walletModalActionFor(hasModal: true, ready: false, isOpen: false),
        WalletModalAction.notReady,
      );
      // Not ready wins over a stale flag: there is nothing to rebuild onto.
      expect(
        walletModalActionFor(hasModal: false, ready: false, isOpen: true),
        WalletModalAction.notReady,
      );
    });
  });
}
