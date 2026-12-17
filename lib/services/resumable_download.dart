import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';

/// Reports bytes on disk so far, and the expected total (or -1 if unknown).
typedef DownloadProgressCallback = void Function(int received, int total);

/// The caller asked the download to stop. The `.part` file is kept.
class DownloadCancelledException implements Exception {
  const DownloadCancelledException();

  @override
  String toString() => 'Download cancelled';
}

/// The downloaded bytes are not the file that was asked for. The `.part`
/// file is deleted, so the next attempt starts from zero.
class DownloadIntegrityException implements Exception {
  const DownloadIntegrityException(this.code, this.message);

  /// `size_mismatch` or `checksum_mismatch`.
  final String code;
  final String message;

  @override
  String toString() => message;
}

/// The server answered with a status that is not a download.
class DownloadStatusException implements Exception {
  const DownloadStatusException(this.statusCode, this.url);

  final int statusCode;
  final Uri url;

  @override
  String toString() => 'HTTP $statusCode from ${url.host}';
}

class DownloadResult {
  const DownloadResult({required this.sizeBytes, required this.sha256});

  final int sizeBytes;

  /// Lower-case hex SHA-256 of the file now at the destination.
  final String sha256;
}

/// Downloads [url] to [destination] through `<destination>.part`.
///
/// - A `.part` left by an earlier attempt is resumed with a Range request.
///   A server that ignores the range starts the file again.
/// - The SHA-256 is computed while bytes arrive, so a finished file is not
///   read a second time. A resumed download reads the bytes it already had
///   once.
/// - A server that sends nothing for [idleTimeout] fails the download; the
///   `.part` stays for the next attempt.
/// - The wrong size or checksum deletes the `.part`. If the `.part` was a
///   resume, the file is downloaded once more from zero first, since the
///   file may have changed on the server since the first attempt.
/// - [onProgress] runs at most once per [progressInterval], and once at the
///   end.
/// - [isCancelled] is checked for every chunk. To stop a download that is
///   waiting on the network, also close [client].
Future<DownloadResult> downloadResumable({
  required HttpClient client,
  required Uri url,
  required File destination,
  int? expectedBytes,
  String expectedSha256 = '',
  Duration idleTimeout = const Duration(seconds: 60),
  Duration progressInterval = const Duration(milliseconds: 100),
  DownloadProgressCallback? onProgress,
  bool Function()? isCancelled,
}) async {
  final part = File('${destination.path}.part');
  await destination.parent.create(recursive: true);
  Future<DownloadResult> attempt() => _download(
    client: client,
    url: url,
    part: part,
    destination: destination,
    expectedBytes: expectedBytes,
    expectedSha256: expectedSha256.toLowerCase(),
    idleTimeout: idleTimeout,
    progressInterval: progressInterval,
    onProgress: onProgress,
    isCancelled: isCancelled,
  );
  try {
    try {
      return await attempt();
    } on _ResumedFileMismatch {
      await _deleteIfExists(part);
      return await attempt();
    }
  } on DownloadIntegrityException {
    await _deleteIfExists(part);
    rethrow;
  }
}

class _ResumedFileMismatch implements Exception {
  const _ResumedFileMismatch();
}

Future<DownloadResult> _download({
  required HttpClient client,
  required Uri url,
  required File part,
  required File destination,
  required int? expectedBytes,
  required String expectedSha256,
  required Duration idleTimeout,
  required Duration progressInterval,
  required DownloadProgressCallback? onProgress,
  required bool Function()? isCancelled,
}) async {
  void checkCancelled() {
    if (isCancelled?.call() == true) throw const DownloadCancelledException();
  }

  var offset = await part.exists() ? await part.length() : 0;
  if (expectedBytes != null && offset > expectedBytes) {
    await part.delete();
    offset = 0;
  }
  checkCancelled();

  HttpClientResponse? response;
  if (expectedBytes == null || offset < expectedBytes) {
    response = await _open(client, url, offset, idleTimeout);
    if (offset > 0) {
      if (response.statusCode == HttpStatus.partialContent &&
          _rangeStart(response) == offset) {
        // Resuming.
      } else if (response.statusCode == HttpStatus.ok) {
        // The server ignored the range; this response is the whole file.
        offset = 0;
      } else if (response.statusCode ==
          HttpStatus.requestedRangeNotSatisfiable) {
        await response.drain<void>().catchError((_) {});
        throw const _ResumedFileMismatch();
      } else {
        await response.drain<void>().catchError((_) {});
        throw DownloadStatusException(response.statusCode, url);
      }
    } else if (response.statusCode != HttpStatus.ok) {
      await response.drain<void>().catchError((_) {});
      throw DownloadStatusException(response.statusCode, url);
    }
  }

  final resumed = offset > 0;
  final digest = _DigestSink();
  final hasher = sha256.startChunkedConversion(digest);
  if (resumed) {
    await for (final chunk in part.openRead(0, offset)) {
      checkCancelled();
      hasher.add(chunk);
    }
  }

  final total =
      expectedBytes ??
      (response != null && response.contentLength >= 0
          ? offset + response.contentLength
          : -1);
  var received = offset;
  if (response != null) {
    final file = await part.open(
      mode: resumed ? FileMode.append : FileMode.write,
    );
    final clock = Stopwatch()..start();
    var lastReport = Duration.zero;
    try {
      final chunks = response.timeout(
        idleTimeout,
        onTimeout: (sink) {
          sink.addError(
            TimeoutException(
              'The server sent nothing for ${idleTimeout.inSeconds} s',
              idleTimeout,
            ),
          );
          sink.close();
        },
      );
      await for (final chunk in chunks) {
        checkCancelled();
        received += chunk.length;
        if (expectedBytes != null && received > expectedBytes) {
          if (resumed) throw const _ResumedFileMismatch();
          throw DownloadIntegrityException(
            'size_mismatch',
            '${url.pathSegments.lastOrNull ?? url.host} is larger than '
                'its expected $expectedBytes bytes',
          );
        }
        hasher.add(chunk);
        // Awaiting the write pauses the network stream, so a fast network
        // and a slow disk never buffer gigabytes in memory.
        await file.writeFrom(chunk);
        if (clock.elapsed - lastReport >= progressInterval) {
          lastReport = clock.elapsed;
          onProgress?.call(received, total);
        }
      }
      await file.flush();
    } finally {
      await file.close();
    }
    checkCancelled();
  }

  if (expectedBytes != null && received != expectedBytes) {
    if (received > expectedBytes && resumed) {
      throw const _ResumedFileMismatch();
    }
    if (received > expectedBytes) {
      throw DownloadIntegrityException(
        'size_mismatch',
        'Expected $expectedBytes bytes, received $received',
      );
    }
    // Fewer bytes: the connection ended early. The .part is kept.
    throw HttpException(
      'The connection ended after $received of $expectedBytes bytes',
      uri: url,
    );
  }

  hasher.close();
  final actual = digest.value.toString();
  if (expectedSha256.isNotEmpty && actual != expectedSha256) {
    if (resumed) throw const _ResumedFileMismatch();
    throw DownloadIntegrityException(
      'checksum_mismatch',
      '${url.pathSegments.lastOrNull ?? url.host} failed SHA-256 '
          'verification',
    );
  }

  if (await destination.exists()) await destination.delete();
  await part.rename(destination.path);
  onProgress?.call(received, total < 0 ? received : total);
  return DownloadResult(sizeBytes: received, sha256: actual);
}

Future<HttpClientResponse> _open(
  HttpClient client,
  Uri url,
  int offset,
  Duration timeout,
) async {
  final request = await client.getUrl(url).timeout(timeout);
  if (offset > 0) {
    request.headers.set(HttpHeaders.rangeHeader, 'bytes=$offset-');
  }
  return request.close().timeout(timeout);
}

/// The first byte of a 206 response, from `Content-Range: bytes 100-199/200`.
int? _rangeStart(HttpClientResponse response) {
  final range = response.headers.value(HttpHeaders.contentRangeHeader);
  final match = RegExp(r'^bytes\s+(\d+)-').firstMatch(range ?? '');
  return match == null ? null : int.tryParse(match.group(1)!);
}

Future<void> _deleteIfExists(File file) async {
  try {
    if (await file.exists()) await file.delete();
  } on FileSystemException {
    // Nothing more to do; a later attempt overwrites it.
  }
}

class _DigestSink implements Sink<Digest> {
  Digest? _value;

  Digest get value => _value!;

  @override
  void add(Digest data) => _value = data;

  @override
  void close() {}
}
