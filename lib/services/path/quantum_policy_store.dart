import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'quantum_path.dart';

/// The last workspace quantum policy (C3) the gateway sent, kept across
/// restarts. When a refresh fails the cached copy stays in force and [stale]
/// is set (POLICY_STALE): stale never means weaker.
class QuantumPolicyStore extends ChangeNotifier {
  QuantumPolicyStore({Future<SharedPreferences> Function()? prefs})
    : _prefs = prefs ?? SharedPreferences.getInstance;

  static const _key = 'pq.policy.v1';
  static const _ownerKey = 'pq.policy.owner.v1';
  static const _generationKey = 'pq.policy.generation.v1';
  final Future<SharedPreferences> Function() _prefs;

  QuantumPolicy _policy = QuantumPolicy.defaults;
  bool _stale = false;
  bool _loaded = false;
  Future<void>? _loading;

  QuantumPolicy get policy => _policy;

  /// The cached policy could not be refreshed and is being enforced as is.
  bool get stale => _stale;

  /// Reads the cache once. Every caller, the first or a concurrent one,
  /// returns only after the cached policy is in force. The shared future is
  /// kept only while the read runs: a finished one would still complete in
  /// the zone that created it, which a later caller may not share.
  Future<void> load() async {
    if (_loaded) return;
    await (_loading ??= _load().whenComplete(() {
      _loaded = true;
      _loading = null;
    }));
  }

  Future<void> _load() async {
    try {
      final raw = (await _prefs()).getString(_key);
      if (raw == null || raw.isEmpty) return;
      _set(
        QuantumPolicy.fromJson(
          (jsonDecode(raw) as Map).cast<String, dynamic>(),
        ),
        stale: false,
      );
    } catch (e) {
      debugPrint('[PQ] cached policy unreadable (${e.runtimeType})');
      // An unreadable cache must not quietly become "preferred".
      _set(QuantumPolicy.fromJson(const {}), stale: true);
    }
  }

  /// Applies a policy the gateway just returned. A profile without
  /// `quantum_policy` (an older gateway, or a partial response) refreshes
  /// nothing: the cached policy stays in force and is marked stale, so a
  /// cached `required` never quietly becomes `preferred`. With no cache that
  /// is the defaults.
  Future<void> apply(QuantumPolicy? fresh) async {
    await load();
    if (fresh == null) {
      await markStale();
      return;
    }
    _set(fresh, stale: false);
    try {
      await (await _prefs()).setString(_key, jsonEncode(fresh.toJson()));
    } catch (e) {
      debugPrint('[PQ] policy cache write failed (${e.runtimeType})');
    }
  }

  /// The gateway could not be asked. Keeps enforcing the cached policy.
  Future<void> markStale() async {
    await load();
    if (!_stale) {
      debugPrint('[PQ] ${PathReason.policyStale}: enforcing the cached policy');
    }
    _set(_policy, stale: true);
  }

  /// Ties the cached policy to [owner]. The same owner keeps it. A different
  /// owner on the same [generation] is that session learning its gateway user
  /// id, so the owner is rewritten and the policy stays. Any other owner
  /// forgets it. An empty [owner] with a stored owner forgets it too.
  Future<void> claimFor(String owner, {String generation = ''}) async {
    await load();
    try {
      final prefs = await _prefs();
      final previous = prefs.getString(_ownerKey);
      final previousGeneration = prefs.getString(_generationKey);
      if (owner.isEmpty) {
        if (previous != null) await clear();
        return;
      }
      if (previous == owner) {
        if (generation.isNotEmpty) {
          await prefs.setString(_generationKey, generation);
        }
        return;
      }
      if (previous != null &&
          generation.isNotEmpty &&
          previousGeneration == generation) {
        await prefs.setString(_ownerKey, owner);
        return;
      }
      if (previous != null) {
        _set(QuantumPolicy.defaults, stale: false);
        await prefs.remove(_key);
      }
      await prefs.setString(_ownerKey, owner);
      if (generation.isNotEmpty) {
        await prefs.setString(_generationKey, generation);
      }
    } catch (e) {
      debugPrint('[PQ] policy owner check failed (${e.runtimeType})');
    }
  }

  /// Forgets the cached policy and who it belonged to when the account signs out.
  Future<void> clear() async {
    await load();
    _set(QuantumPolicy.defaults, stale: false);
    try {
      final prefs = await _prefs();
      await prefs.remove(_key);
      await prefs.remove(_ownerKey);
      await prefs.remove(_generationKey);
    } catch (e) {
      debugPrint('[PQ] policy cache clear failed (${e.runtimeType})');
    }
  }

  void _set(QuantumPolicy policy, {required bool stale}) {
    if (policy == _policy && stale == _stale) return;
    _policy = policy;
    _stale = stale;
    notifyListeners();
  }
}
