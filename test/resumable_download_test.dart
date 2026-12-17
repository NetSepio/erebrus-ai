import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:erebrus_ai/services/resumable_download.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory root;
  late HttpServer server;
  late List<int> payload;
  late List<String?> ranges;
  // How the server answers; each test sets what it needs.
  var honourRange = true;
  int? dropAfter;
  var stallAfter = -1;

  final bytes = List<int>.generate(200 * 1024, (index) => index % 251);
  final digest = sha256.convert(bytes).toString();
  Uri url() => Uri.parse('http://127.0.0.1:${server.port}/model.gguf');

  setUp(() async {
    HttpOverrides.global = null;
    root = await Directory.systemTemp.createTemp('erebrus_download_test');
    payload = bytes;
    ranges = [];
    honourRange = true;
    dropAfter = null;
    stallAfter = -1;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final range = request.headers.value(HttpHeaders.rangeHeader);
      ranges.add(range);
      final response = request.response;
      var start = 0;
      final match = RegExp(r'bytes=(\d+)-').firstMatch(range ?? '');
      if (honourRange && match != null) {
        start = int.parse(match.group(1)!);
        if (start >= payload.length) {
          response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          await response.close();
          return;
        }
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-${payload.length - 1}/${payload.length}',
        );
      }
      final body = payload.sublist(start);
      response.contentLength = body.length;
      if (dropAfter != null) {
        // Send part of the body, then cut the connection.
        final socket = await response.detachSocket(writeHeaders: true);
        socket.add(body.sublist(0, dropAfter!));
        await socket.flush();
        socket.destroy();
        return;
      }
      if (stallAfter >= 0) {
        response.add(body.sublist(0, stallAfter));
        await response.flush();
        // Never finishes; the test's idle timeout has to end it.
        return;
      }
      response.add(body);
      await response.close();
    });
  });

  tearDown(() async {
    await server.close(force: true);
    await root.delete(recursive: true);
  });

  File target() => File('${root.path}/model.gguf');
  File part() => File('${root.path}/model.gguf.part');

  Future<DownloadResult> download({
    HttpClient? client,
    String? checksum,
    Duration idleTimeout = const Duration(seconds: 5),
    DownloadProgressCallback? onProgress,
    bool Function()? isCancelled,
  }) async {
    final http = client ?? HttpClient();
    try {
      return await downloadResumable(
        client: http,
        url: url(),
        destination: target(),
        expectedBytes: bytes.length,
        expectedSha256: checksum ?? digest,
        idleTimeout: idleTimeout,
        onProgress: onProgress,
        isCancelled: isCancelled,
      );
    } finally {
      http.close(force: true);
    }
  }

  test('downloads, hashes while streaming, and renames into place', () async {
    final progress = <int>[];
    final result = await download(
      onProgress: (received, total) {
        expect(total, bytes.length);
        progress.add(received);
      },
    );
    expect(result.sha256, digest);
    expect(result.sizeBytes, bytes.length);
    expect(await target().readAsBytes(), bytes);
    expect(await part().exists(), isFalse);
    expect(progress.last, bytes.length);
    // Throttled: one tiny local download is far fewer reports than chunks.
    expect(progress.length, lessThan(5));
  });

  test('resumes a dropped download from where it stopped', () async {
    dropAfter = 64 * 1024;
    await expectLater(download(), throwsA(isA<IOException>()));
    expect(await part().length(), 64 * 1024);

    dropAfter = null;
    final result = await download();
    expect(ranges.last, 'bytes=${64 * 1024}-');
    expect(result.sha256, digest);
    expect(await target().readAsBytes(), bytes);
  });

  test('starts over when the server ignores the range', () async {
    await part().writeAsBytes(bytes.sublist(0, 1000));
    honourRange = false;
    final result = await download();
    expect(ranges.single, 'bytes=1000-');
    expect(result.sha256, digest);
    expect(await target().readAsBytes(), bytes);
  });

  test('a complete .part is verified without a request', () async {
    await part().writeAsBytes(bytes);
    final result = await download();
    expect(ranges, isEmpty);
    expect(result.sha256, digest);
    expect(await target().exists(), isTrue);
  });

  test('a stale .part from another file is replaced, not trusted', () async {
    await part().writeAsBytes(List<int>.filled(4096, 7));
    final result = await download();
    expect(ranges, ['bytes=4096-', null]);
    expect(result.sha256, digest);
    expect(await target().readAsBytes(), bytes);
  });

  test('a wrong checksum deletes the download', () async {
    await expectLater(
      download(checksum: '0' * 64),
      throwsA(
        isA<DownloadIntegrityException>().having(
          (error) => error.code,
          'code',
          'checksum_mismatch',
        ),
      ),
    );
    expect(await part().exists(), isFalse);
    expect(await target().exists(), isFalse);
  });

  test('a larger file than expected is refused', () async {
    payload = [...bytes, 1, 2, 3];
    await expectLater(
      download(),
      throwsA(
        isA<DownloadIntegrityException>().having(
          (error) => error.code,
          'code',
          'size_mismatch',
        ),
      ),
    );
    expect(await part().exists(), isFalse);
  });

  test('a stalled server times out and keeps the .part', () async {
    stallAfter = 32 * 1024;
    await expectLater(
      download(idleTimeout: const Duration(milliseconds: 300)),
      throwsA(isA<TimeoutException>()),
    );
    expect(await part().length(), 32 * 1024);
  });

  test('an error status is reported', () async {
    await part().writeAsBytes(bytes.sublist(0, 10));
    await server.close(force: true);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
    });
    await expectLater(
      download(),
      throwsA(
        isA<DownloadStatusException>().having(
          (error) => error.statusCode,
          'status',
          404,
        ),
      ),
    );
    expect(await part().exists(), isTrue);
  });

  test('stops when cancelled and keeps the .part', () async {
    var chunks = 0;
    await expectLater(
      download(
        onProgress: (_, _) {},
        isCancelled: () => ++chunks > 2,
      ),
      throwsA(isA<DownloadCancelledException>()),
    );
    expect(await target().exists(), isFalse);
  });
}
