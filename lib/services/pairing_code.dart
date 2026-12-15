import 'dart:convert';

/// The connection a host's pairing QR code describes. The host's Pair sheet
/// (`lib/screens/settings/pair_sheet.dart`) encodes `{"url": …, "key": …}`.
class ScannedPairing {
  const ScannedPairing({required this.url, required this.key});

  /// The host's server origin, such as `http://192.168.1.20:11434`.
  final Uri url;

  /// The host's API key.
  final String key;

  /// The OpenAI-compatible base the connection editor expects.
  String get apiBaseUrl => '${url.origin}/v1';

  String get hostLabel => url.hasPort ? '${url.host}:${url.port}' : url.host;

  /// Reads a scanned code. Null when it is not an Erebrus AI pairing code:
  /// not JSON, no http(s) URL with a host, or no key.
  static ScannedPairing? parse(String? raw) {
    if (raw == null) return null;
    final Object? decoded;
    try {
      decoded = jsonDecode(raw.trim());
    } on FormatException {
      return null;
    }
    if (decoded is! Map) return null;
    final rawUrl = decoded['url'];
    final key = decoded['key'];
    if (rawUrl is! String || key is! String) return null;
    final trimmedKey = key.trim();
    if (trimmedKey.isEmpty || trimmedKey.length > 512) return null;
    final url = Uri.tryParse(rawUrl.trim());
    if (url == null || url.host.isEmpty) return null;
    final scheme = url.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') return null;
    if (url.userInfo.isNotEmpty) return null;
    return ScannedPairing(
      url: Uri(
        scheme: scheme,
        host: url.host,
        port: url.hasPort ? url.port : null,
      ),
      key: trimmedKey,
    );
  }
}
