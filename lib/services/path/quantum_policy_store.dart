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
  final Future<SharedPreferences> Function() _prefs;

  QuantumPolicy _policy = QuantumPolicy.defaults;
  bool _stale = false;
  bool _loaded = false;

  QuantumPolicy get policy => _policy;

  /// The cached policy could not be refreshed and is being enforced as is.
  bool get stale => _stale;

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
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
  /// `quantum_policy` (an older gateway) means the defaults.
  Future<void> apply(QuantumPolicy? fresh) async {
    await load();
    final next = fresh ?? QuantumPolicy.defaults;
    _set(next, stale: false);
    try {
      await (await _prefs()).setString(_key, jsonEncode(next.toJson()));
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

  void _set(QuantumPolicy policy, {required bool stale}) {
    if (policy == _policy && stale == _stale) return;
    _policy = policy;
    _stale = stale;
    notifyListeners();
  }
}
