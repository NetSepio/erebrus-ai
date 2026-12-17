import 'dart:io';

import 'package:erebrus_ai/services/storage_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('erebrus_storage_test');
  });
  tearDown(() => root.delete(recursive: true));

  File file(String path) => File(p.join(root.path, path));

  group('atomic chat files', () {
    test('writes through a temporary file that is renamed away', () async {
      final chat = file('chats/a.json');
      await writeFileAtomically(chat, '{"v":1}');
      await writeFileAtomically(chat, '{"v":2}');
      expect(await chat.readAsString(), '{"v":2}');
      expect(await File('${chat.path}.part').exists(), isFalse);
      expect(await readJsonFileRecovering(chat), {'v': 2});
    });

    test('a save cut short leaves the previous one readable', () async {
      final chat = file('a.json');
      await writeFileAtomically(chat, '{"v":1}');
      await File('${chat.path}.part').writeAsString('{"v":2, "mess');
      expect(await readJsonFileRecovering(chat), {'v': 1});
    });

    test('a finished save that was not renamed wins', () async {
      final chat = file('a.json');
      await writeFileAtomically(chat, '{"v":1}');
      await File('${chat.path}.part').writeAsString('{"v":2}');
      expect(await readJsonFileRecovering(chat), {'v': 2});
    });

    test('a truncated file with no temporary file reads as missing', () async {
      final chat = file('a.json');
      await chat.writeAsString('{"session": {"id": "a"');
      expect(await readJsonFileRecovering(chat), isNull);
      // Left in place, never deleted.
      expect(await chat.exists(), isTrue);
    });
  });

  group('migrateIntoPrivateStorage', () {
    late Directory documents;
    late Directory private;

    setUp(() async {
      documents = Directory(p.join(root.path, 'Documents', 'ErebrusAI'));
      private = Directory(p.join(root.path, 'Support', 'ErebrusAI'));
      await private.create(recursive: true);
      for (final entry in {
        'chats/one.json': 'chat one',
        'chats/two.json': 'chat two',
        'personas/p.json': 'persona',
        'transcriptions/s1/session.json': 'session',
        'transcriptions/s1/audio.wav': 'audio bytes',
        'org_state.json': 'org',
        'models/big.gguf': 'model',
      }.entries) {
        final target = File(p.join(documents.path, entry.key));
        await target.create(recursive: true);
        await target.writeAsString(entry.value);
      }
    });

    Future<void> migrate({bool allowRename = true}) =>
        migrateIntoPrivateStorage(
          from: documents,
          to: private,
          entries: StorageService.privateEntries,
          allowRename: allowRename,
        );

    String? read(Directory base, String path) {
      final target = File(p.join(base.path, path));
      return target.existsSync() ? target.readAsStringSync() : null;
    }

    for (final rename in [true, false]) {
      test(
        rename
            ? 'moves private data and leaves models'
            : 'copies, verifies and then removes across volumes',
        () async {
          await migrate(allowRename: rename);
          expect(read(private, 'chats/one.json'), 'chat one');
          expect(read(private, 'chats/two.json'), 'chat two');
          expect(read(private, 'personas/p.json'), 'persona');
          expect(read(private, 'transcriptions/s1/audio.wav'), 'audio bytes');
          expect(read(private, 'org_state.json'), 'org');
          for (final moved in [
            'chats',
            'personas',
            'transcriptions',
            'org_state.json',
          ]) {
            expect(
              FileSystemEntity.typeSync(p.join(documents.path, moved)),
              FileSystemEntityType.notFound,
              reason: moved,
            );
          }
          expect(read(documents, 'models/big.gguf'), 'model');
          expect(read(private, 'models/big.gguf'), isNull);
          expect(
            private
                .listSync(recursive: true)
                .where((entity) => entity.path.endsWith('.part')),
            isEmpty,
          );
        },
      );
    }

    test('running again changes nothing', () async {
      await migrate();
      await migrate();
      expect(read(private, 'chats/one.json'), 'chat one');
      expect(read(documents, 'models/big.gguf'), 'model');
    });

    test('finishes a move that was interrupted after the copy', () async {
      // The copy landed but the original was not deleted yet.
      await File(p.join(private.path, 'chats', 'one.json'))
          .create(recursive: true)
          .then((copy) => copy.writeAsString('chat one'));
      await migrate(allowRename: false);
      expect(read(private, 'chats/one.json'), 'chat one');
      expect(read(documents, 'chats/one.json'), isNull);
    });

    test('a half-written copy is redone, never trusted', () async {
      await File(p.join(private.path, 'chats', 'one.json.part'))
          .create(recursive: true)
          .then((copy) => copy.writeAsString('chat o'));
      await migrate(allowRename: false);
      expect(read(private, 'chats/one.json'), 'chat one');
      expect(read(private, 'chats/one.json.part'), isNull);
    });

    test('keeps both copies when they differ', () async {
      final newer = File(p.join(private.path, 'chats', 'one.json'));
      await newer.create(recursive: true);
      await newer.writeAsString('edited since');
      await migrate();
      expect(read(private, 'chats/one.json'), 'edited since');
      expect(read(documents, 'chats/one.json'), 'chat one');
      expect(read(private, 'chats/two.json'), 'chat two');
    });

    test('does nothing when there is nothing to move', () async {
      await documents.delete(recursive: true);
      await migrate();
      expect(private.listSync(), isEmpty);
    });
  });
}
