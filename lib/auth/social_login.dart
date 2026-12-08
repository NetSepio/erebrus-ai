import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:sign_in_with_apple/sign_in_with_apple.dart';

import 'runtime_config.dart';

/// Thin wrappers around the native OIDC providers. Each returns the provider's
/// id_token (a JWT the gateway verifies) or `null` when the user cancels.
/// Callers gate these on availability so an unconfigured provider is never
/// invoked.

/// Whether native Google sign-in can run: a server client id is configured and
/// the platform is supported (Android / iOS).
///
/// iOS additionally needs its own client id. GIDSignIn raises an Objective-C
/// exception when asked to sign in without one, and an ObjC exception crossing
/// a platform channel is not catchable in Dart -- the app terminates. Reporting
/// "unsupported" hides the button instead, which is how an unconfigured
/// provider is meant to behave here.
bool get googleSignInSupported => googleSignInSupportedFor(
  isAndroid: Platform.isAndroid,
  isIOS: Platform.isIOS,
  hasServerClientId: RuntimeConfig.hasGoogleSignIn,
  hasIosClientId: RuntimeConfig.googleIosClientId.isNotEmpty,
);

/// The platform rule behind [googleSignInSupported], free of `dart:io` so the
/// iOS branch is reachable from a test on any host.
@visibleForTesting
bool googleSignInSupportedFor({
  required bool isAndroid,
  required bool isIOS,
  required bool hasServerClientId,
  required bool hasIosClientId,
}) {
  if (!hasServerClientId) return false;
  if (isIOS) return hasIosClientId;
  return isAndroid;
}

/// Whether Apple sign-in can run: native on iOS/macOS, or a configured Services
/// id elsewhere.
Future<bool> appleSignInSupported() async {
  if (Platform.isIOS || Platform.isMacOS) {
    try {
      return await SignInWithApple.isAvailable();
    } catch (_) {
      return false;
    }
  }
  return RuntimeConfig.appleServiceId.isNotEmpty;
}

/// Google's REVERSED_CLIENT_ID: the dot-separated parts of [clientId] in
/// reverse order (`com.googleusercontent.apps.<id>`).
@visibleForTesting
String googleReversedClientId(String clientId) =>
    clientId.split('.').reversed.join('.');

/// Whether this iOS build registers [scheme] in its Info.plist. GIDSignIn
/// raises the same uncatchable Objective-C exception when the reversed client
/// id scheme is missing, as in a build made without
/// scripts/write-google-ios-xcconfig.sh. An unknown answer counts as missing.
@visibleForTesting
Future<bool> iosRegistersUrlScheme(String scheme) async {
  try {
    return await const MethodChannel(
          'erebrus.ai/device_info',
        ).invokeMethod<bool>('hasUrlScheme', scheme) ??
        false;
  } catch (_) {
    return false;
  }
}

/// Runs the Google sign-in sheet and returns an id_token, or null if cancelled.
Future<String?> googleIdToken() async {
  final iosClientId = RuntimeConfig.googleIosClientId;
  if (Platform.isIOS && iosClientId.isEmpty) {
    // Belt and braces: googleSignInSupported already hides the button. Reaching
    // the plugin without a client id crashes the process, so fail in Dart.
    throw const SocialLoginException(
      'Google sign-in is not configured for iOS',
    );
  }
  if (Platform.isIOS &&
      !await iosRegistersUrlScheme(googleReversedClientId(iosClientId))) {
    throw const SocialLoginException(
      'Google sign-in is not set up in this iOS build',
    );
  }
  final google = GoogleSignIn(
    clientId: Platform.isIOS && iosClientId.isNotEmpty ? iosClientId : null,
    serverClientId: RuntimeConfig.googleServerClientId.isNotEmpty
        ? RuntimeConfig.googleServerClientId
        : null,
    scopes: const ['email'],
  );
  final account = await google.signIn();
  if (account == null) return null;
  final auth = await account.authentication;
  final token = auth.idToken;
  if (token == null || token.isEmpty) {
    throw const SocialLoginException('Google did not return an identity token');
  }
  return token;
}

/// Runs Apple sign-in and returns every value the gateway validates.
Future<AppleLoginCredential?> appleCredential() async {
  final serviceId = RuntimeConfig.appleServiceId;
  final useWebRelay = !(Platform.isIOS || Platform.isMacOS);
  final nonce = generateNonce();
  final state = 'ai.${generateNonce()}';
  try {
    final cred = await SignInWithApple.getAppleIDCredential(
      scopes: const [
        AppleIDAuthorizationScopes.email,
        AppleIDAuthorizationScopes.fullName,
      ],
      webAuthenticationOptions: useWebRelay && serviceId.isNotEmpty
          ? WebAuthenticationOptions(
              clientId: serviceId,
              redirectUri: Uri.parse(RuntimeConfig.appleRedirectUri),
            )
          : null,
      nonce: nonce,
      state: state,
    );
    final token = cred.identityToken;
    if (token == null || token.isEmpty) {
      throw const SocialLoginException(
        'Apple did not return an identity token',
      );
    }
    if (cred.state != state) {
      throw const SocialLoginException(
        'Apple sign-in state mismatch — please try again',
      );
    }
    return AppleLoginCredential(
      identityToken: token,
      authorizationCode: cred.authorizationCode,
      nonce: nonce,
      state: state,
    );
  } on SignInWithAppleAuthorizationException catch (e) {
    if (e.code == AuthorizationErrorCode.canceled) return null;
    throw SocialLoginException(
      e.message.isEmpty ? 'Apple sign-in failed' : e.message,
    );
  }
}

class AppleLoginCredential {
  const AppleLoginCredential({
    required this.identityToken,
    required this.authorizationCode,
    required this.nonce,
    required this.state,
  });

  final String identityToken;
  final String authorizationCode;
  final String nonce;
  final String state;
}

/// Best-effort sign-out from the Google session.
Future<void> googleSignOut() async {
  try {
    await GoogleSignIn().signOut();
  } catch (e) {
    debugPrint('[social] google signOut: $e');
  }
}

class SocialLoginException implements Exception {
  const SocialLoginException(this.message);
  final String message;

  @override
  String toString() => message;
}
