import 'dart:convert';
import 'dart:io';

import 'package:erebrus_ai/services/tools/agent_tools.dart';
import 'package:erebrus_ai/services/tools/web_tools.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // In-memory stand-in for the keychain plugin.
  final keychain = <String, String>{};
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    keychain.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
          (call) async {
            final args = (call.arguments as Map?)?.cast<String, Object?>();
            final key = args?['key'] as String?;
            switch (call.method) {
              case 'write':
                keychain[key!] = args!['value']! as String;
              case 'read':
                return keychain[key];
              case 'delete':
                keychain.remove(key);
            }
            return null;
          },
        );
  });

  Future<List<InternetAddress>> publicLookup(String host) async => [
    InternetAddress('93.184.216.34'),
  ];

  group('isPublicAddress', () {
    for (final address in [
      '127.0.0.1',
      '10.1.2.3',
      '172.16.0.1',
      '172.31.255.255',
      '192.168.1.10',
      '169.254.169.254',
      '100.64.0.1',
      '0.0.0.0',
      '224.0.0.1',
      '::1',
      'fe80::1',
      'fd00::1',
      '::ffff:192.168.0.1',
      '64:ff9b::a00:1', // NAT64 of 10.0.0.1
      '64:ff9b::7f00:1', // NAT64 of 127.0.0.1
      '64:ff9b:1::5db8:d822', // local-use NAT64
      '2002:5db8:d822::1', // 6to4
    ]) {
      test('blocks $address', () {
        expect(isPublicAddress(InternetAddress(address)), isFalse);
      });
    }
    for (final address in [
      '93.184.216.34',
      '1.1.1.1',
      '2606:4700::1111',
      '64:ff9b::5db8:d822', // NAT64 of 93.184.216.34
    ]) {
      test('allows $address', () {
        expect(isPublicAddress(InternetAddress(address)), isTrue);
      });
    }
  });

  test('extracts readable text and drops page chrome', () {
    final (title, text) = extractReadableText('''
      <html><head><title> Moon landing </title><style>p{}</style></head>
      <body><nav>Home | About</nav>
      <main><h1>Apollo 11</h1><p>Landed in <b>1969</b>.</p>
      <script>alert('x')</script><ul><li>Armstrong</li><li>Aldrin</li></ul></main>
      <footer>Copyright</footer></body></html>
    ''');
    expect(title, 'Moon landing');
    expect(text, 'Apollo 11\nLanded in 1969.\nArmstrong\nAldrin');
  });

  group('search providers', () {
    test('SearXNG asks for JSON and maps results', () async {
      late http.Request seen;
      final tools = WebTools(
        client: MockClient((request) async {
          seen = request;
          return http.Response(
            jsonEncode({
              'results': [
                {
                  'title': 'Erebrus',
                  'url': 'https://erebrus.io',
                  'content': 'Private AI',
                },
              ],
            }),
            200,
          );
        }),
      );
      await tools.setSearxngUrl('https://search.example.com/');
      final results = await tools.search('erebrus');
      expect(
        seen.url.toString(),
        startsWith('https://search.example.com/search?'),
      );
      expect(seen.url.queryParameters, {'q': 'erebrus', 'format': 'json'});
      expect(results.single.title, 'Erebrus');
      expect(results.single.snippet, 'Private AI');
    });

    test('SearXNG without JSON output explains the fix', () async {
      final tools = WebTools(
        client: MockClient((_) async => http.Response('Forbidden', 403)),
      );
      await tools.setSearxngUrl('https://search.example.com');
      await expectLater(
        tools.search('x'),
        throwsA(
          isA<WebToolException>().having(
            (e) => e.message,
            'message',
            contains('settings.yml'),
          ),
        ),
      );
    });

    test('Brave sends the subscription token and strips markup', () async {
      late http.Request seen;
      final tools = WebTools(
        client: MockClient((request) async {
          seen = request;
          return http.Response(
            jsonEncode({
              'web': {
                'results': [
                  {
                    'title': '<strong>Brave</strong> result',
                    'url': 'https://brave.com',
                    'description': 'A <strong>fast</strong> browser',
                  },
                ],
              },
            }),
            200,
          );
        }),
      );
      await tools.setProvider(SearchProvider.brave);
      await tools.setApiKey(SearchProvider.brave, 'BSA-token');
      final results = await tools.search('brave', count: 3);
      expect(seen.url.host, 'api.search.brave.com');
      expect(seen.url.queryParameters['count'], '3');
      expect(seen.headers['x-subscription-token'], 'BSA-token');
      expect(results.single.title, 'Brave result');
      expect(results.single.snippet, 'A fast browser');
    });

    test('Tavily posts the query with a bearer key', () async {
      late http.Request seen;
      final tools = WebTools(
        client: MockClient((request) async {
          seen = request;
          return http.Response(
            jsonEncode({
              'results': [
                {'title': 'T', 'url': 'https://t.example', 'content': 'c'},
              ],
            }),
            200,
          );
        }),
      );
      await tools.setProvider(SearchProvider.tavily);
      await tools.setApiKey(SearchProvider.tavily, 'tvly-abc');
      await tools.search('news', count: 4);
      expect(seen.method, 'POST');
      expect(seen.headers['authorization'], 'Bearer tvly-abc');
      final body = jsonDecode(seen.body) as Map<String, dynamic>;
      expect(body['query'], 'news');
      expect(body['max_results'], 4);
    });

    test('rejected keys and missing configuration are reported', () async {
      final tools = WebTools(
        client: MockClient((_) async => http.Response('{}', 401)),
      );
      await tools.setProvider(SearchProvider.tavily);
      expect(tools.configurationProblem, 'Add your Tavily API key');
      await tools.setEnabled(true);
      expect(tools.isReady, isFalse);
      await tools.setApiKey(SearchProvider.tavily, 'bad');
      expect(tools.isReady, isTrue);
      await expectLater(
        tools.search('x'),
        throwsA(
          isA<WebToolException>().having(
            (e) => e.message,
            'message',
            'Tavily rejected the API key',
          ),
        ),
      );
    });
  });

  group('fetchPage', () {
    // Pages are fetched over real sockets: the connector stands in for the
    // network and sends every dial to a local server, recording the address
    // the client asked for.
    late HttpServer server;
    late List<InternetAddress> dialled;
    late Future<void> Function(HttpRequest request) handle;

    setUp(() async {
      HttpOverrides.global = null;
      dialled = [];
      handle = (request) async {
        request.response
          ..headers.contentType = ContentType.html
          ..write(
            '<html><title>Doc</title><body><p>Hello world</p></body></html>',
          );
        await request.response.close();
      };
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) => handle(request));
    });
    tearDown(() => server.close(force: true));

    Future<ConnectionTask<Socket>> toServer(InternetAddress address, int port) {
      dialled.add(address);
      return Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
    }

    test('returns readable text from a public page', () async {
      final tools = WebTools(lookup: publicLookup, connector: toServer);
      final page = await tools.fetchPage('http://example.com/doc');
      expect(page.title, 'Doc');
      expect(page.text, 'Hello world');
      expect(page.truncated, isFalse);
      expect(dialled, [InternetAddress('93.184.216.34')]);
    });

    test('dials the address it checked, never a second answer', () async {
      // DNS rebinding: the first answer is public, every later one private.
      var lookups = 0;
      final tools = WebTools(
        lookup: (_) async => lookups++ == 0
            ? [InternetAddress('93.184.216.34')]
            : [InternetAddress('192.168.1.1')],
        connector: toServer,
      );
      final page = await tools.fetchPage('http://rebind.example/doc');
      expect(page.text, 'Hello world');
      expect(lookups, 1);
      expect(dialled, [InternetAddress('93.184.216.34')]);
    });

    test('refuses hosts that resolve to private addresses', () async {
      final tools = WebTools(
        lookup: (_) async => [InternetAddress('192.168.1.1')],
        connector: toServer,
      );
      await expectLater(
        tools.fetchPage('http://router.example/'),
        throwsA(isA<WebToolException>()),
      );
      await expectLater(
        tools.fetchPage('http://127.0.0.1:11434/v1/models'),
        throwsA(isA<WebToolException>()),
      );
      await expectLater(
        tools.fetchPage('http://[64:ff9b::c0a8:101]/'),
        throwsA(isA<WebToolException>()),
      );
      expect(dialled, isEmpty);
    });

    test('re-checks the host on every redirect', () async {
      handle = (request) async {
        request.response
          ..statusCode = 302
          ..headers.set('location', 'http://internal.example/secret');
        await request.response.close();
      };
      final tools = WebTools(
        lookup: (host) async => host == 'public.example'
            ? [InternetAddress('93.184.216.34')]
            : [InternetAddress('10.0.0.5')],
        connector: toServer,
      );
      await expectLater(
        tools.fetchPage('http://public.example/'),
        throwsA(
          isA<WebToolException>().having(
            (e) => e.message,
            'message',
            contains('private or local'),
          ),
        ),
      );
      expect(dialled, [InternetAddress('93.184.216.34')]);
    });

    test('dials each redirect hop at its own checked address', () async {
      handle = (request) async {
        if (request.headers.host == 'first.example') {
          request.response
            ..statusCode = 301
            ..headers.set('location', 'http://second.example/page');
        } else {
          request.response
            ..headers.contentType = ContentType.text
            ..write('Second page');
        }
        await request.response.close();
      };
      final tools = WebTools(
        lookup: (host) async => [
          InternetAddress(
            host == 'first.example' ? '93.184.216.34' : '1.1.1.1',
          ),
        ],
        connector: toServer,
      );
      final page = await tools.fetchPage('http://first.example/');
      expect(page.url, 'http://second.example/page');
      expect(page.text, 'Second page');
      expect(dialled, [
        InternetAddress('93.184.216.34'),
        InternetAddress('1.1.1.1'),
      ]);
    });

    test('can be switched off', () async {
      final tools = WebTools(lookup: publicLookup, connector: toServer);
      await tools.setAllowFetch(false);
      await expectLater(
        tools.fetchPage('https://example.com'),
        throwsA(isA<WebToolException>()),
      );
      expect(dialled, isEmpty);
    });

    group('fetch_url', () {
      Future<ToolOutcome> fetch(String url, AgentRunContext context) =>
          FetchUrlTool(
            WebTools(lookup: publicLookup, connector: toServer),
          ).run({'url': url}, context);

      test('opens a URL from the user\'s message without asking', () async {
        final asked = <Uri>[];
        final context = AgentRunContext(
          userMessage: 'Summarise http://example.com/doc.',
          confirmFetch: (url) async {
            asked.add(url);
            return false;
          },
        );
        // Case, a trailing slash and the sentence's full stop don't matter.
        final allowed = await fetch('http://EXAMPLE.com/doc/', context);
        expect(allowed.isError, isFalse);
        expect(allowed.content, contains('Hello world'));
        expect(asked, isEmpty);

        final other = await fetch('http://example.com/other', context);
        expect(other.isError, isTrue);
        expect(asked, [Uri.parse('http://example.com/other')]);
        expect(dialled, hasLength(1));
      });

      test('opens a URL from this turn\'s search results without asking',
          () async {
        final context = AgentRunContext(
          confirmFetch: (_) async => fail('must not ask'),
        );
        context.allowUrl('http://example.com/doc');
        final outcome = await fetch('http://example.com/doc', context);
        expect(outcome.isError, isFalse);
        expect(outcome.content, contains('Hello world'));
        expect(dialled, hasLength(1));
      });

      test('a username never inherits permission from a clean URL', () async {
        final asked = <Uri>[];
        final context = AgentRunContext(confirmFetch: (uri) async {
          asked.add(uri);
          return false;
        });
        context.allowUrl('http://example.com/doc');
        final result = await fetch('http://name@example.com/doc', context);
        expect(result.isError, isTrue);
        expect(asked.single.userInfo, 'name');
        expect(dialled, isEmpty);
      });

      test('asks before any other URL, and every time', () async {
        final asked = <Uri>[];
        var answer = false;
        final context = AgentRunContext(
          userMessage: 'What is new today?',
          confirmFetch: (url) async {
            asked.add(url);
            return answer;
          },
        );
        final refused = await fetch('http://attacker.example/?d=secret', context);
        expect(refused.isError, isTrue);
        expect(refused.content, contains('did not allow'));
        expect(dialled, isEmpty);

        answer = true;
        final allowed = await fetch('http://other.example/page', context);
        expect(allowed.isError, isFalse);
        await fetch('http://other.example/page', context);
        expect(asked, [
          Uri.parse('http://attacker.example/?d=secret'),
          Uri.parse('http://other.example/page'),
          Uri.parse('http://other.example/page'),
        ]);
        expect(dialled, hasLength(2));
      });

      test('refuses an unlisted URL when nobody can be asked', () async {
        final outcome = await fetch(
          'http://example.com/doc',
          AgentRunContext(),
        );
        expect(outcome.isError, isTrue);
        expect(dialled, isEmpty);
      });

      test('search results become allowed URLs', () async {
        final tools = WebTools(
          lookup: publicLookup,
          connector: toServer,
          client: MockClient(
            (_) async => http.Response(
              jsonEncode({
                'results': [
                  {'title': 'Doc', 'url': 'http://example.com/doc'},
                ],
              }),
              200,
            ),
          ),
        );
        await tools.setSearxngUrl('https://search.example.com');
        final context = AgentRunContext();
        await WebSearchTool(tools).run({'query': 'doc'}, context);
        expect(context.isAllowedUrl('http://example.com/doc'), isTrue);
        expect(context.isAllowedUrl('http://example.com/other'), isFalse);
      });
    });
  });

  test('tools are offered only when enabled and configured', () async {
    final tools = WebTools(lookup: publicLookup);
    expect(availableAgentTools(tools), isEmpty);
    await tools.setEnabled(true);
    expect(availableAgentTools(tools), isEmpty); // no SearXNG URL yet
    await tools.setSearxngUrl('https://search.example.com');
    expect(availableAgentTools(tools).map((tool) => tool.name), [
      'web_search',
      'fetch_url',
    ]);
    await tools.setAllowFetch(false);
    expect(availableAgentTools(tools).map((tool) => tool.name), ['web_search']);
  });
}
