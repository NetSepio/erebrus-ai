import 'dart:convert';

import 'package:erebrus_ai/services/pairing_code.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('reads the host pair sheet payload', () {
    final pairing = ScannedPairing.parse(
      jsonEncode({'url': 'http://192.168.1.20:11434', 'key': ' ere_key '}),
    );
    expect(pairing, isNotNull);
    expect(pairing!.url.toString(), 'http://192.168.1.20:11434');
    expect(pairing.key, 'ere_key');
    expect(pairing.apiBaseUrl, 'http://192.168.1.20:11434/v1');
    expect(pairing.hostLabel, '192.168.1.20:11434');
  });

  test('keeps only the origin of the URL', () {
    final pairing = ScannedPairing.parse(
      jsonEncode({'url': 'HTTP://studio.local:11434/v1/', 'key': 'k'}),
    );
    expect(pairing!.apiBaseUrl, 'http://studio.local:11434/v1');
  });

  test('rejects codes that are not pairing codes', () {
    for (final raw in <String?>[
      null,
      '',
      'https://example.com',
      'not json',
      jsonEncode(['url', 'key']),
      jsonEncode({'url': 'http://192.168.1.20:11434'}),
      jsonEncode({'url': 'http://192.168.1.20:11434', 'key': '  '}),
      jsonEncode({'url': 'ftp://192.168.1.20', 'key': 'k'}),
      jsonEncode({'url': 'javascript:alert(1)', 'key': 'k'}),
      jsonEncode({'url': 'http://user:pw@192.168.1.20', 'key': 'k'}),
      jsonEncode({'url': 42, 'key': 'k'}),
      jsonEncode({'url': 'http://192.168.1.20', 'key': 'k' * 513}),
    ]) {
      expect(ScannedPairing.parse(raw), isNull, reason: '$raw');
    }
  });
}
