import 'dart:async';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:reown_appkit/reown_appkit.dart';
import 'package:url_launcher/url_launcher.dart';

import '../platform/platform_capabilities.dart';
import 'auth_config.dart';
import 'auth_session_store.dart';
import 'auth_session_repository.dart';
import 'session_mutex.dart';
import 'deep_link_handler.dart';
import 'desktop_web_auth.dart';
import 'entitlement_state.dart';
import 'gateway_auth_client.dart';
import 'runtime_config.dart';
import 'social_login.dart';
import 'solana_mobile_wallet.dart';
import 'user_org_invite.dart';
import 'user_profile.dart';
import '../services/path/path_services.dart';

const kSessionExpiredMessage = 'Your session expired. Please sign in again.';
const kAccountSuspendedMessage =
    'This account is suspended. Contact Erebrus support for help.';

/// Wallet login via MWA on Solana Mobile, Reown elsewhere, and gateway v2 auth.
/// What [WalletAuthController.openWalletModal] should do with AppKit's current
/// state.
enum WalletModalAction {
  /// No modal yet, or Reown has not finished starting.
  notReady,

  /// AppKit still believes a modal is open. It cannot be: a presented modal
  /// covers the button that reaches this code. Handing that state back to
  /// `openModalView()` makes AppKit call `closeModal()`, which pops the root
  /// navigator whether or not a modal route is on it -- popping the page
  /// instead. Rebuild the modal first, then open.
  rebuildThenOpen,

  /// Clean state; open directly.
  open,
}

/// The rule behind [WalletAuthController.openWalletModal], kept separate from
/// AppKit so it can be exercised without one.
@visibleForTesting
WalletModalAction walletModalActionFor({
  required bool hasModal,
  required bool ready,
  required bool isOpen,
}) {
  if (!hasModal || !ready) return WalletModalAction.notReady;
  if (isOpen) return WalletModalAction.rebuildThenOpen;
  return WalletModalAction.open;
}

class WalletAuthController extends ChangeNotifier {
  WalletAuthController({
    GatewayAuthClient? authClient,
    AuthSessionStore? store,
    SessionMutex? sessionMutex,
    DateTime Function()? now,
  }) : _authClient = authClient ?? GatewayAuthClient(),
       _store = store ?? AuthSessionStore() {
    sessions = AuthSessionRepository(
      store: _store,
      mutex: sessionMutex,
      now: now,
      refresh: _authClient.refreshSession,
      upgrade: _authClient.upgradeSession,
      revoke: _authClient.revokeSession,
    );
    sessions.onChanged = _sessionChanged;
    sessions.onTerminated = (reason) {
      authError = reason.accountSuspended
          ? kAccountSuspendedMessage
          : kSessionExpiredMessage;
      sessionExpiredRevision++;
      notifyListeners();
    };
    _authClient.sessionRepository = sessions;
  }

  final GatewayAuthClient _authClient;
  final AuthSessionStore _store;
  late final AuthSessionRepository sessions;
  String? _sessionIdentity;
  String? _claimedOwner;
  String? get sessionIdentity => _sessionIdentity;

  ReownAppKitModal? appKitModal;

  String walletAddress = '';
  String userId = '';
  String role = '';
  String authMethod = '';
  bool isAuthenticating = false;
  bool reownReady = false;
  bool sessionReady = false;
  String? authError;
  EntitlementState entitlement = EntitlementState.none;
  bool isLoadingEntitlement = false;
  String? entitlementError;
  bool awaitingWebCallback = false;

  UserProfile? userProfile;
  bool isLoadingProfile = false;
  String? profileError;

  List<UserOrgInvite> accountOrgInvites = [];
  bool isLoadingAccountOrgInvites = false;
  String? accountOrgInvitesError;

  bool isRedeemingReferral = false;
  String? referralError;
  String? referralMessage;
  ReferralSummary? referralSummary;

  RankStanding? rank;
  bool isLoadingRank = false;
  String? rankError;

  AuthMethods authMethods = AuthMethods.unknown;
  bool appleDeviceReady = false;

  String? _token;
  String? _mwaAuthToken;
  Future<void>? _revalidation;
  int sessionExpiredRevision = 0;

  bool isSolanaMobileDevice = false;

  bool get needsSessionLogin =>
      sessions.current?.loginRequired == true ||
      sessions.current?.renewalPending == true;
  bool get isAuthenticated => _token != null && _token!.isNotEmpty;
  bool get isEntitled => entitlement.entitled || role == 'admin';
  bool get usesReown => PlatformCapabilities.usesReown;
  bool get usesWebLogin => PlatformCapabilities.usesWebLogin;
  String? get bearerToken => _token;

  bool get emailLoginAvailable => authMethods.email;
  bool get googleLoginAvailable => authMethods.google && googleSignInSupported;
  bool get appleLoginAvailable => authMethods.apple && appleDeviceReady;

  /// Initializes platform detection and restores any persisted session.
  Future<void> initialize() async {
    await detectDevice();
    // Startup restores the stored session from disk only; gateway checks run
    // in the background so a slow or offline network never blocks launch.
    await loadPersistedSession(awaitNetwork: false);
    unawaited(loadAuthMethods());
  }

  /// Detects Seeker/Saga hardware so auth can skip Reown on Solana Mobile.
  Future<void> detectDevice() async {
    final detected = await detectSolanaMobileDevice();
    isSolanaMobileDevice = detected;
    PlatformCapabilities.isSolanaMobileDevice = detected;
    notifyListeners();
  }

  /// Restores token + profile from secure storage before the UI loads.
  /// With [awaitNetwork] false, the gateway revalidation and profile refresh
  /// continue in the background after the local session is restored.
  Future<void> loadPersistedSession({bool awaitNetwork = true}) async {
    sessionReady = false;
    authError = null;
    notifyListeners();
    try {
      await sessions.restore();
      if (isAuthenticated) {
        final refresh = _refreshRestoredSession();
        if (awaitNetwork) {
          await refresh;
        } else {
          unawaited(refresh);
        }
      }
    } catch (e) {
      authError =
          'Could not read the saved session. Try again after unlocking the device.';
    } finally {
      sessionReady = true;
      notifyListeners();
    }
  }

  Future<void> _refreshRestoredSession() async {
    try {
      await revalidateSession();
      await refreshProfile();
      await refreshAccountOrgInvites();
      await refreshRank();
    } catch (e) {
      authError = 'Could not refresh account data.';
    }
  }

  Future<void> loadAuthMethods() async {
    try {
      authMethods = await _authClient.fetchAuthMethods();
      appleDeviceReady = await appleSignInSupported();
    } catch (e) {
      debugPrint('[Auth] loadAuthMethods failed: $e');
    }
    notifyListeners();
  }

  /// Initializes Reown AppKit once a [BuildContext] is available.
  ///
  /// [force] rebuilds the modal even for the context it already holds, which is
  /// how [openWalletModal] clears AppKit state that a failed open left behind.
  Future<void> initReown(BuildContext context, {bool force = false}) async {
    if (!usesReown) {
      reownReady = false;
      notifyListeners();
      return;
    }
    if (!RuntimeConfig.hasReownProjectId) {
      authError = kReownProjectIdMissingMessage;
      reownReady = false;
      notifyListeners();
      debugPrint('[Reown] init skipped — REOWN_PROJECT_ID not in build env');
      return;
    }
    if (!force && appKitModal?.modalContext == context) {
      reownReady = true;
      notifyListeners();
      return;
    }

    // The sign-in page is disposable. Reuse the underlying AppKit session but
    // recreate its modal when a newly opened page provides a fresh context.
    final existingAppKit = appKitModal?.appKit;
    if (appKitModal != null) {
      final previous = appKitModal!;
      appKitModal = null;
      previous.onModalConnect.unsubscribe(_onModalConnect);
      previous.onModalDisconnect.unsubscribe(_onModalDisconnect);
      previous.onModalError.unsubscribe(_onModalError);
      try {
        await previous.dispose();
      } catch (e) {
        debugPrint('[Reown] disposing previous modal failed: $e');
      }
    }
    if (!context.mounted) return;

    ReownAppKitModalNetworks.removeSupportedNetworks('eip155');
    ReownAppKitModalNetworks.removeTestNetworks();

    final solanaChains = ReownAppKitModalNetworks.getAllSupportedNetworks(
      namespace: 'solana',
    );
    final solanaNamespaces = solanaChains.isEmpty
        ? null
        : {
            'solana': RequiredNamespace(
              chains: solanaChains.map((c) => c.chainId).toList(),
              methods: const ['solana_signMessage', 'solana_signTransaction'],
              events: const [],
            ),
          };

    final origin = RuntimeConfig.erebrusWalletOrigin;
    appKitModal = ReownAppKitModal(
      context: context,
      appKit: existingAppKit,
      projectId: RuntimeConfig.reownProjectId,
      logLevel: LogLevel.error,
      metadata: PairingMetadata(
        name: 'Erebrus AI',
        description: 'Private, local AI runner and workspace sharing',
        url: erebrusSiteUrlFromOrigin(origin),
        icons: [erebrusSiteIconFromOrigin(origin)],
        redirect: const Redirect(
          native: kErebrusNativeRedirect,
          universal: kErebrusUniversalRedirect,
          linkMode: false,
        ),
      ),
      optionalNamespaces: solanaNamespaces,
      featuresConfig: FeaturesConfig(
        showMainWallets: true,
        socials: const [
          AppKitSocialOption.Google,
          AppKitSocialOption.Apple,
          AppKitSocialOption.Email,
          AppKitSocialOption.X,
        ],
      ),
      disconnectOnDispose: false,
    );

    try {
      final projectHint = RuntimeConfig.reownProjectId.length > 8
          ? '${RuntimeConfig.reownProjectId.substring(0, 8)}…'
          : RuntimeConfig.reownProjectId;
      final packageInfo = await PackageInfo.fromPlatform();
      final relayOrigin = packageInfo.packageName;
      debugPrint(
        '[Reown] initializing AppKit (project $projectHint, relay origin $relayOrigin)',
      );
      await appKitModal!.init();
      appKitModal!.onModalConnect.subscribe(_onModalConnect);
      appKitModal!.onModalDisconnect.subscribe(_onModalDisconnect);
      appKitModal!.onModalError.subscribe(_onModalError);

      DeepLinkHandler.bind(this);
      DeepLinkHandler.checkInitialLink();
      reownReady = true;
      debugPrint('[Reown] ready — wallets + social login available');

      if (appKitModal!.isConnected && (!isAuthenticated || needsSessionLogin)) {
        await _authenticateConnectedWallet();
      }
    } catch (e) {
      debugPrint('[Reown] init failed: $e');
      authError = 'Wallet connect failed to start: $e';
      reownReady = false;
    }
    notifyListeners();
  }

  /// Initializes desktop browser auth (deep-link listener only).
  void initDesktopAuth() {
    if (!usesWebLogin) return;
    DeepLinkHandler.bind(this);
    DeepLinkHandler.checkInitialLink();
    debugPrint(
      '[Auth] desktop web-login ready — origin ${RuntimeConfig.erebrusWebOrigin}',
    );
  }

  /// Opens MWA on Solana Mobile, browser on desktop, Reown modal on other mobile.
  Future<void> openSignIn() async {
    authError = null;
    notifyListeners();
    if (isSolanaMobileDevice) {
      await signInWithSolanaMobile();
    } else if (usesWebLogin) {
      await openWebSignIn();
    } else {
      await openWalletModal();
    }
  }

  /// Opens erebrus.io in the system browser; PASETO returns via `erebrusai://auth`.
  Future<void> openWebSignIn() async {
    if (isAuthenticating || awaitingWebCallback) return;

    authError = null;
    awaitingWebCallback = true;
    notifyListeners();
    try {
      final url = DesktopWebAuth.buildLoginUrl();
      final uri = Uri.parse(url);
      debugPrint('[Auth] opening web login: ${redactedAuthUrlForLog(url)}');
      final launched = await launchUrl(
        uri,
        mode: LaunchMode.externalApplication,
      );
      if (!launched) {
        awaitingWebCallback = false;
        authError = 'Could not open the browser — check your default browser';
      }
    } catch (e) {
      awaitingWebCallback = false;
      authError = e.toString();
    }
    notifyListeners();
  }

  /// Completes sign-in from pasted PASETO / callback URL (Postman-style fallback).
  Future<void> signInWithPastedCredential(String input) async {
    final loginGeneration = sessions.generation;
    isAuthenticating = true;
    awaitingWebCallback = false;
    authError = null;
    notifyListeners();
    try {
      final callback = DesktopWebAuth.parseManualAuthInput(input);
      if (callback == null || callback.token.isEmpty) {
        authError =
            'Could not read a sign-in token — paste the PASETO or full callback URL';
        isAuthenticating = false;
        notifyListeners();
        return;
      }

      var userId = callback.userId;
      var wallet = callback.walletAddress;
      final role = callback.role.isNotEmpty ? callback.role : 'user';

      await _authClient.validateImportedAccess(callback.token);
      if (userId.isEmpty) userId = 'imported';
      if (wallet.isEmpty) wallet = 'imported';

      await _persistSession(
        AuthSession(
          token: callback.token,
          userId: userId,
          role: role,
          walletAddress: wallet,
        ),
        method: 'manual_paste',
        expectedGeneration: loginGeneration,
      );
      DesktopWebAuth.clearPendingState();
      await refreshEntitlement();
      await refreshProfile();
      await refreshAccountOrgInvites();
      await refreshRank();
      debugPrint('[Auth] manual paste login OK');
    } on AuthException catch (e) {
      authError = e.message;
    } catch (e) {
      authError = e.toString();
    } finally {
      isAuthenticating = false;
      notifyListeners();
    }
  }

  /// Reads clipboard and attempts [signInWithPastedCredential].
  Future<void> signInFromClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.trim() ?? '';
    if (text.isEmpty) {
      authError = 'Clipboard is empty — copy the PASETO from the browser first';
      notifyListeners();
      return;
    }
    await signInWithPastedCredential(text);
  }

  /// Completes sign-in from `erebrusai://auth?token=…` (called by [DeepLinkHandler]).
  Future<void> handleWebAuthCallback(String url) async {
    final loginGeneration = sessions.generation;
    awaitingWebCallback = false;
    isAuthenticating = true;
    authError = null;
    notifyListeners();
    try {
      final callback = DesktopWebAuth.parseCallback(url);
      if (callback == null || !callback.isValid) {
        authError = 'Sign-in callback was incomplete — try again';
        isAuthenticating = false;
        notifyListeners();
        return;
      }
      await DesktopWebAuth.validateState(callback.state);

      await _persistSession(
        AuthSession(
          token: callback.token,
          userId: callback.userId,
          role: callback.role,
          walletAddress: callback.walletAddress,
        ),
        method: 'web',
        expectedGeneration: loginGeneration,
      );
      DesktopWebAuth.clearPendingState();
      await refreshEntitlement();
      await refreshProfile();
      await refreshAccountOrgInvites();
      await refreshRank();
      debugPrint('[Auth] web login OK for ${callback.walletAddress}');
    } on DesktopWebAuthException catch (e) {
      authError = e.message;
    } catch (e) {
      authError = e.toString();
    } finally {
      isAuthenticating = false;
      notifyListeners();
    }
  }

  Future<void> openWalletModal([BuildContext? context]) async {
    authError = null;
    notifyListeners();
    final action = walletModalActionFor(
      hasModal: appKitModal != null,
      ready: reownReady,
      isOpen: appKitModal?.isOpen ?? false,
    );
    if (action == WalletModalAction.notReady) {
      authError = 'Wallet connect is still starting — try again in a moment';
      notifyListeners();
      return;
    }
    if (action == WalletModalAction.rebuildThenOpen) {
      // A stale isOpen makes AppKit pop the root route, so the modal is rebuilt.
      debugPrint('[Reown] stale isOpen before open — rebuilding modal');
      final rebuildContext = context ?? appKitModal!.modalContext;
      if (rebuildContext == null || !rebuildContext.mounted) {
        authError = 'Wallet connect needs a moment — reopen this screen';
        notifyListeners();
        return;
      }
      await initReown(rebuildContext, force: true);
      if (appKitModal == null || !reownReady || appKitModal!.isOpen) {
        authError = 'Wallet connect is still starting — try again in a moment';
        notifyListeners();
        return;
      }
    }
    await appKitModal!.openModalView();
  }

  void cancelAuthentication() {
    isAuthenticating = false;
    awaitingWebCallback = false;
    try {
      if (appKitModal?.isOpen == true) appKitModal?.closeModal();
    } catch (_) {}
    authError = 'Sign-in cancelled';
    notifyListeners();
  }

  Future<void> signInWithGoogle() async {
    final loginGeneration = sessions.generation;
    if (isAuthenticating || !googleLoginAvailable) return;
    isAuthenticating = true;
    authError = null;
    notifyListeners();
    try {
      final idToken = await googleIdToken();
      if (idToken == null) return;
      final session = await _authClient.googleLogin(idToken);
      await _finishIdentitySignIn(session, 'google', loginGeneration);
    } on AuthException catch (e) {
      authError = e.message;
    } on SocialLoginException catch (e) {
      authError = e.message;
    } catch (e) {
      authError = e.toString();
    } finally {
      isAuthenticating = false;
      notifyListeners();
    }
  }

  Future<void> signInWithApple() async {
    final loginGeneration = sessions.generation;
    if (isAuthenticating || !appleLoginAvailable) return;
    isAuthenticating = true;
    authError = null;
    notifyListeners();
    try {
      final credential = await appleCredential();
      if (credential == null) return;
      final session = await _authClient.appleLogin(
        idToken: credential.identityToken,
        authorizationCode: credential.authorizationCode,
        nonce: credential.nonce,
        state: credential.state,
      );
      await _finishIdentitySignIn(session, 'apple', loginGeneration);
    } on AuthException catch (e) {
      authError = e.message;
    } on SocialLoginException catch (e) {
      authError = e.message;
    } catch (e) {
      authError = e.toString();
    } finally {
      isAuthenticating = false;
      notifyListeners();
    }
  }

  Future<bool> requestEmailLoginCode(String email) async {
    authError = null;
    notifyListeners();
    try {
      await _authClient.emailLoginStart(email);
      return true;
    } on AuthException catch (e) {
      authError = e.message;
    } catch (e) {
      authError = e.toString();
    }
    notifyListeners();
    return false;
  }

  Future<void> verifyEmailLoginCode({
    required String email,
    required String code,
  }) async {
    final loginGeneration = sessions.generation;
    final normalized = code.replaceAll(RegExp(r'\D'), '');
    if (normalized.length < 4) {
      authError = 'Enter the full code from your email';
      notifyListeners();
      return;
    }
    isAuthenticating = true;
    authError = null;
    notifyListeners();
    try {
      final session = await _authClient.emailLoginVerify(
        email: email,
        code: normalized,
      );
      if (session.token.isEmpty) {
        authError = 'Sign-in succeeded but no session token was returned';
        return;
      }
      await _finishIdentitySignIn(session, 'email', loginGeneration);
    } on AuthException catch (e) {
      authError = e.message;
    } on TimeoutException {
      authError = 'Sign-in timed out — check your connection and try again';
    } catch (e) {
      authError = e.toString();
    } finally {
      isAuthenticating = false;
      notifyListeners();
    }
  }

  Future<void> _finishIdentitySignIn(
    AuthSession session,
    String method,
    int expectedGeneration,
  ) async {
    if (session.token.isEmpty) {
      throw AuthException('Sign-in did not return a session token');
    }
    await _persistSession(
      session,
      method: method,
      expectedGeneration: expectedGeneration,
    );
    await refreshEntitlement();
    await refreshProfile();
    await refreshAccountOrgInvites();
    await refreshRank();
  }

  /// Mobile Wallet Adapter path — opens the native wallet selector on Seeker/Saga.
  Future<void> signInWithSolanaMobile() async {
    final loginGeneration = sessions.generation;
    if (!isSolanaMobileDevice) {
      authError = 'Solana Mobile sign-in is only available on Seeker and Saga';
      notifyListeners();
      return;
    }
    if (isAuthenticating) return;

    isAuthenticating = true;
    authError = null;
    notifyListeners();
    try {
      var flowId = '';
      final result = await mwaSignIn(
        storedAuthToken: _mwaAuthToken,
        challengeBuilder: (address, publicKey) async {
          final challenge = await _authClient.fetchFlowId(
            walletAddress: address,
          );
          flowId = challenge.flowId;
          return challenge.message;
        },
      );
      _mwaAuthToken = result.authToken;

      final session = await _authClient.authenticate(
        flowId: flowId,
        signature: result.signature,
        publicKey: result.address,
      );
      await _persistSession(
        session,
        method: 'solana_mobile',
        expectedGeneration: loginGeneration,
        mwaToken: result.authToken,
      );
      await refreshEntitlement();
      await refreshProfile();
      await refreshAccountOrgInvites();
      await refreshRank();
      debugPrint('[MWA] gateway auth OK for ${result.address}');
    } on MwaException catch (e) {
      authError = e.message;
    } on AuthException catch (e) {
      authError = e.message;
    } catch (e) {
      authError = e.toString();
    } finally {
      isAuthenticating = false;
      notifyListeners();
    }
  }

  Future<void> signOut() async {
    authError = null;
    // Drop any profile fetch still in flight so it cannot write a policy
    // after this account is gone.
    _profileFetchId++;
    isLoadingProfile = false;
    final mwaToken = _mwaAuthToken;
    DesktopWebAuth.clearPendingState();
    final confirmed = await sessions.logout();
    // The workspace policy belonged to this account. It is forgotten only
    // here: a session that ends on its own keeps it in force.
    await _queuePolicyWrite(PathServices.policy.clear);
    if (!confirmed) {
      authError =
          'Signed out on this device. Remote session revocation is unconfirmed; connect and sign in again to manage your sessions.';
    }
    try {
      if (appKitModal?.isConnected == true) await appKitModal?.disconnect();
    } catch (e) {
      debugPrint('[Reown] disconnect failed: $e');
    }
    await googleSignOut();
    await disconnectSolanaMobile(mwaToken);
  }

  /// Revalidates the current bearer session without logging out for recoverable
  /// authorization, network, or server failures. Authenticated 401 responses are
  /// handled centrally by the session repository.
  Future<void> revalidateSession() async {
    final active = _revalidation;
    if (active != null) {
      await active;
      return;
    }
    final operation = _restoreAndRevalidate();
    _revalidation = operation;
    try {
      await operation;
    } finally {
      if (identical(_revalidation, operation)) _revalidation = null;
    }
  }

  Future<void> _restoreAndRevalidate() async {
    try {
      // Re-read the committed session on resume, including replacements or
      // logout performed by another isolate while the UI was suspended.
      await sessions.restore();
      final token = _token;
      if (token != null && token.isNotEmpty) await _revalidateToken(token);
    } catch (_) {
      entitlementError =
          'Could not read the saved session. Try again after unlocking the device.';
      notifyListeners();
    }
  }

  Future<void> _revalidateToken(String token) async {
    final generation = sessions.generation;
    isLoadingEntitlement = true;
    entitlementError = null;
    notifyListeners();
    try {
      final valid = await sessions.validSession(token);
      final updated = await _authClient.fetchSubscription(valid.token);
      if (generation == sessions.generation && isAuthenticated) {
        entitlement = updated;
      }
    } on AuthException catch (e) {
      if (generation == sessions.generation) {
        entitlementError = e.message;
        if (e.code == 'SESSION_LOGIN_REQUIRED' ||
            sessions.current?.loginRequired == true) {
          authError = 'Please sign in again to enable persistent sessions.';
        }
      }
    } catch (e) {
      entitlementError = e.toString();
    } finally {
      isLoadingEntitlement = false;
      notifyListeners();
    }
  }

  void _sessionChanged(StoredAuthSession? stored) {
    final previousIdentity = _sessionIdentity;
    final accountChanged = stored?.generation != _sessionIdentity;
    _sessionIdentity = stored?.generation;
    if (stored == null || (accountChanged && previousIdentity != null)) {
      _profileFetchedAt = null;
      _profileFetchId++;
      isLoadingProfile = false;
    }
    // Expiry is not sign-out. claimFor keeps the policy and rewrites the
    // owner when this same session's user id is filled in.
    if (stored == null) {
      _claimedOwner = null;
    } else {
      final owner = stored.userId.isNotEmpty
          ? stored.userId
          : stored.walletAddress;
      if (accountChanged || owner != _claimedOwner) {
        _claimedOwner = owner;
        unawaited(
          _queuePolicyWrite(
            () => PathServices.policy.claimFor(
              owner,
              generation: stored.generation,
            ),
          ),
        );
      }
    }
    _token = stored?.token;
    _mwaAuthToken = stored?.mwaAuthToken;
    walletAddress = stored?.walletAddress ?? '';
    userId = stored?.userId ?? '';
    role = stored?.role ?? '';
    authMethod = stored?.authMethod ?? '';
    if (stored?.loginRequired == true || stored?.renewalPending == true) {
      authError = 'Please sign in again to renew this session safely.';
    }
    if (accountChanged || stored == null) {
      entitlement = EntitlementState.none;
      entitlementError = null;
      userProfile = null;
      profileError = null;
      accountOrgInvites = [];
      accountOrgInvitesError = null;
      isRedeemingReferral = false;
      referralError = null;
      referralMessage = null;
      referralSummary = null;
      rank = null;
      rankError = null;
      awaitingWebCallback = false;
    }
    notifyListeners();
  }

  Future<void> refreshEntitlement() async {
    final generation = sessions.generation;
    final token = _token;
    if (token == null || token.isEmpty) {
      entitlement = EntitlementState.none;
      notifyListeners();
      return;
    }
    isLoadingEntitlement = true;
    entitlementError = null;
    notifyListeners();
    try {
      final updated = await _authClient.fetchSubscription(token);
      if (generation != sessions.generation || !isAuthenticated) return;
      entitlement = updated;
    } on AuthException catch (e) {
      if (generation != sessions.generation) return;
      entitlementError = e.message;
    } catch (e) {
      if (generation != sessions.generation) return;
      entitlementError = e.toString();
    } finally {
      isLoadingEntitlement = false;
      notifyListeners();
    }
  }

  /// How often an open app fetches the profile again for its workspace
  /// policy (app.dart runs the timer, and also refreshes on resume).
  static const policyRefreshInterval = Duration(minutes: 5);

  DateTime? _profileFetchedAt;

  /// Bumped for every profile fetch and on sign-out. A response applies only
  /// while its id is still the latest.
  int _profileFetchId = 0;

  /// Profile writes run one at a time, in the order their fetches were
  /// started. An older response cannot overwrite a newer policy.
  Future<void> _profileWrite = Future<void>.value();

  /// The workspace policy can change while the app stays open: a workspace
  /// switches to `required`, or this account joins one. The profile carries
  /// it, so it is fetched again unless a fetch started within [minAge].
  Future<void> refreshPolicyIfDue({
    Duration minAge = const Duration(minutes: 1),
  }) async {
    if (!isAuthenticated || isLoadingProfile) return;
    final last = _profileFetchedAt;
    if (last != null && DateTime.now().difference(last) < minAge) return;
    await refreshProfile();
  }

  Future<void> refreshProfile() async {
    final generation = sessions.generation;
    final token = _token;
    if (token == null || token.isEmpty) {
      userProfile = null;
      notifyListeners();
      return;
    }
    final fetchId = ++_profileFetchId;
    _profileFetchedAt = DateTime.now();
    isLoadingProfile = true;
    profileError = null;
    notifyListeners();
    try {
      final updated = await _authClient.fetchProfile(token);
      await _commitProfile(fetchId, generation, () async {
        userProfile = updated;
        await PathServices.policy.apply(updated.quantumPolicy);
      });
    } on AuthException catch (e) {
      await _commitProfile(fetchId, generation, () async {
        profileError = e.message;
        await PathServices.policy.markStale();
      });
    } catch (e) {
      await _commitProfile(fetchId, generation, () async {
        profileError = e.toString();
        await PathServices.policy.markStale();
      });
    } finally {
      if (fetchId == _profileFetchId) {
        isLoadingProfile = false;
        notifyListeners();
      }
    }
  }

  /// Runs [write] after every policy write queued before it, so a profile
  /// response, an owner check and a sign-out apply in the order they began.
  Future<void> _queuePolicyWrite(Future<void> Function() write) {
    final done = _profileWrite.then((_) => write());
    _profileWrite = done.then((_) {}, onError: (Object _, StackTrace _) {});
    return done;
  }

  /// Runs [write] only if this fetch is still the latest for the same
  /// signed-in account. A sign-out or another account that lands during the
  /// write queues its own clear or owner check after it.
  Future<void> _commitProfile(
    int fetchId,
    int generation,
    Future<void> Function() write,
  ) async {
    await _queuePolicyWrite(() async {
      if (fetchId != _profileFetchId ||
          generation != sessions.generation ||
          !isAuthenticated) {
        return;
      }
      await write();
      if (generation != sessions.generation || !isAuthenticated) {
        userProfile = null;
      }
    });
  }

  Future<void> refreshAccountOrgInvites() async {
    final generation = sessions.generation;
    final token = _token;
    if (token == null || token.isEmpty) {
      accountOrgInvites = [];
      notifyListeners();
      return;
    }
    isLoadingAccountOrgInvites = true;
    accountOrgInvitesError = null;
    notifyListeners();
    try {
      final updated = await _authClient.fetchAccountOrgInvites(token);
      if (generation != sessions.generation || !isAuthenticated) return;
      accountOrgInvites = updated;
    } on AuthException catch (e) {
      if (generation != sessions.generation) return;
      accountOrgInvitesError = e.message;
    } catch (e) {
      if (generation != sessions.generation) return;
      accountOrgInvitesError = e.toString();
    } finally {
      isLoadingAccountOrgInvites = false;
      notifyListeners();
    }
  }

  /// Accepts a pending org invite by its invite id. Callers are responsible for
  /// refreshing [OrgState] so the newly joined org appears in the list.
  Future<void> acceptAccountOrgInvite(String inviteId) async {
    final token = _token;
    if (token == null || token.isEmpty) return;
    try {
      await _authClient.acceptAccountOrgInvite(inviteId, token);
      await refreshAccountOrgInvites();
      // The new workspace's policy applies now if it is stricter.
      await refreshProfile();
    } on AuthException catch (e) {
      authError = e.message;
      notifyListeners();
      rethrow;
    }
  }

  Future<void> declineAccountOrgInvite(String inviteId) async {
    final token = _token;
    if (token == null || token.isEmpty) return;
    try {
      await _authClient.declineAccountOrgInvite(inviteId, token);
      await refreshAccountOrgInvites();
    } on AuthException catch (e) {
      authError = e.message;
      notifyListeners();
      rethrow;
    }
  }

  /// Redeems a referral / invite code for the signed-in user. Binding a
  /// referrer is one-shot per account; XP is awarded to both parties on the
  /// gateway once the caller has an active org membership. Returns true on
  /// success; on failure [referralError] holds the reason.
  Future<bool> redeemReferralCode(String code) async {
    final trimmed = code.trim();
    if (trimmed.isEmpty) {
      referralError = 'Enter a referral code';
      notifyListeners();
      return false;
    }
    final token = _token;
    if (token == null || token.isEmpty) {
      referralError = 'Sign in to redeem a referral code';
      notifyListeners();
      return false;
    }
    final generation = sessions.generation;
    isRedeemingReferral = true;
    referralError = null;
    referralMessage = null;
    notifyListeners();
    try {
      final updated = await _authClient.redeemReferralCode(
        code: trimmed,
        bearerToken: token,
      );
      if (generation != sessions.generation || !isAuthenticated) return false;
      referralSummary = updated;
      // XP unlocks only once the referee qualifies (active org membership), so
      // the message stays outcome-neutral. Lifetime XP lives on the rank
      // endpoint, not the profile — refresh it so any award shows.
      referralMessage = 'Invite code applied';
      await refreshRank();
      return true;
    } on AuthException catch (e) {
      referralError = e.message;
      return false;
    } catch (e) {
      referralError = e.toString();
      return false;
    } finally {
      isRedeemingReferral = false;
      notifyListeners();
    }
  }

  Future<void> refreshRank() async {
    final generation = sessions.generation;
    final token = _token;
    if (token == null || token.isEmpty) {
      rank = RankStanding.zero;
      notifyListeners();
      return;
    }
    isLoadingRank = true;
    rankError = null;
    notifyListeners();
    try {
      final updated = await _authClient.fetchRank(token);
      if (generation != sessions.generation || !isAuthenticated) return;
      rank = updated;
    } on AuthException catch (e) {
      if (generation != sessions.generation) return;
      if (e.statusCode != 401) rankError = e.message;
    } catch (e) {
      if (generation != sessions.generation) return;
      rankError = e.toString();
    } finally {
      isLoadingRank = false;
      notifyListeners();
    }
  }

  Future<void> createOrg({required String name, required String slug}) async {
    final token = _token;
    if (token == null || token.isEmpty) {
      throw AuthException('Sign in to create an organization');
    }
    try {
      await _authClient.createOrg(name: name, slug: slug, bearerToken: token);
    } on AuthException catch (e) {
      authError = e.message;
      notifyListeners();
      rethrow;
    }
  }

  Future<void> _persistSession(
    AuthSession session, {
    required String method,
    required int expectedGeneration,
    String? mwaToken,
  }) async {
    await sessions.install(
      session,
      method: method,
      mwaToken: mwaToken,
      expectedGeneration: expectedGeneration,
    );
  }

  void _onModalConnect(ModalConnect? event) {
    if (event != null) _authenticateConnectedWallet();
  }

  void _onModalDisconnect(ModalDisconnect? event) {}

  void _onModalError(ModalError? event) {
    final message = event?.message;
    if (message == null || message.isEmpty) return;
    if (message.toLowerCase().contains('origin not allowed')) {
      authError = reownOriginNotAllowedMessage(kErebrusBundleId);
    } else {
      authError = message;
    }
    notifyListeners();
  }

  Future<void> _authenticateConnectedWallet() async {
    final loginGeneration = sessions.generation;
    final modal = appKitModal;
    if (modal == null || !modal.isConnected) return;
    // Reown can report the connection both from init() and onModalConnect;
    // a second concurrent run would request a second wallet signature.
    if (isAuthenticating || (isAuthenticated && !needsSessionLogin)) return;

    isAuthenticating = true;
    authError = null;
    notifyListeners();
    try {
      final address = await _solanaAddress(modal);
      if (address == null || address.isEmpty) {
        authError = 'Connect a Solana wallet';
        return;
      }
      final challenge = await _authClient.fetchFlowId(walletAddress: address);
      final signature = await _signChallenge(modal, address, challenge.message);
      final session = await _authClient.authenticate(
        flowId: challenge.flowId,
        signature: signature,
        publicKey: address,
      );
      // Close the Reown sheet before persisting: persisting notifies the
      // sign-in page, which pops itself (and anything above it). Closing the
      // modal afterwards would pop a route that is already gone — the home
      // screen — or use its now-deactivated context.
      _closeModalSafely(modal);
      await _persistSession(
        session,
        method: 'reown',
        expectedGeneration: loginGeneration,
      );
      await refreshEntitlement();
      await refreshProfile();
      await refreshAccountOrgInvites();
      await refreshRank();
      debugPrint('[Reown] gateway auth OK for $address');
    } on AuthException catch (e) {
      authError = e.message;
    } catch (e) {
      authError = e.toString();
    } finally {
      isAuthenticating = false;
      notifyListeners();
    }
  }

  void _closeModalSafely(ReownAppKitModal modal) {
    try {
      if (modal.isOpen) modal.closeModal();
    } catch (e) {
      debugPrint('[Reown] closeModal skipped: $e');
    }
  }

  Future<String?> _solanaAddress(ReownAppKitModal modal) async {
    final chainId = modal.selectedChain?.chainId ?? '';
    if (!chainId.startsWith('solana:')) {
      final solChains = ReownAppKitModalNetworks.getAllSupportedNetworks(
        namespace: 'solana',
      );
      if (solChains.isNotEmpty) {
        await modal.selectChain(solChains.first);
      }
    }
    final selected = modal.selectedChain?.chainId ?? '';
    if (!selected.startsWith('solana:')) return null;
    return modal.session?.getAddress('solana');
  }

  Future<String> _signChallenge(
    ReownAppKitModal modal,
    String address,
    String message,
  ) async {
    final chainId = modal.selectedChain?.chainId;
    final topic = modal.session?.topic;
    if (chainId == null || topic == null) {
      throw AuthException('The wallet disconnected before signing — try again');
    }
    final messageBase58 = base58.encode(utf8.encode(message));

    final response = await modal.request(
      topic: topic,
      chainId: chainId,
      request: SessionRequestParams(
        method: 'solana_signMessage',
        params: {'pubkey': address, 'message': messageBase58},
      ),
    );

    return _signatureToTransmittable(response);
  }

  String _signatureToTransmittable(dynamic response) {
    if (response is String) return response;
    if (response is Map) {
      final sig = ReownCoreUtils.recursiveSearchForMapKey(
        Map<String, dynamic>.from(response),
        'signature',
      );
      if (sig is String) return sig;
    }
    if (response is List && response.isNotEmpty) {
      return _signatureToTransmittable(response.first);
    }
    throw AuthException('Wallet returned an unreadable signature');
  }

  @override
  void dispose() {
    sessions.onChanged = null;
    sessions.onTerminated = null;
    appKitModal?.onModalConnect.unsubscribe(_onModalConnect);
    appKitModal?.onModalDisconnect.unsubscribe(_onModalDisconnect);
    appKitModal?.onModalError.unsubscribe(_onModalError);
    super.dispose();
  }
}
