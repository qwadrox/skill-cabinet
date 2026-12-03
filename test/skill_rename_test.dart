import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:skill_cabinet/src/domain/git_import.dart';
import 'package:skill_cabinet/src/domain/skill_rename.dart';
import 'package:skill_cabinet/src/services/cabinet_paths.dart';
import 'package:skill_cabinet/src/services/collections_service.dart';
import 'package:skill_cabinet/src/services/fs_util.dart';
import 'package:skill_cabinet/src/services/git_import_service.dart';

const _url = 'https://git.example.com/acme/skills.git';

void main() {
  group('renameSkillText', () {
    const renames = {'prototype': 'prototype-acme'};

    test('renames slash commands and backticked names, not prose or paths', () {
      const text =
          'Detour through **`/prototype`**. Use /prototype, or `prototype`.\n'
          'Build a prototype in `/prototypes/<slug>`; see https://ex.dev/skills/prototype and a/prototype.\n'
          '`prototype-two` and /prototype-two stay.';
      expect(
        renameSkillText(text, renames: renames),
        'Detour through **`/prototype-acme`**. Use /prototype-acme, or `prototype-acme`.\n'
        'Build a prototype in `/prototypes/<slug>`; see https://ex.dev/skills/prototype and a/prototype.\n'
        '`prototype-two` and /prototype-two stay.',
      );
    });

    test('rewrites the frontmatter name line only', () {
      const text = '---\r\nname: prototype\r\ndescription: x\r\n---\r\nname: body line\r\n';
      expect(
        renameSkillText(text, ownName: 'prototype-acme'),
        '---\r\nname: prototype-acme\r\ndescription: x\r\n---\r\nname: body line\r\n',
      );
      expect(renameSkillText('# no frontmatter\nname: x\n', ownName: 'y'), '# no frontmatter\nname: x\n');
    });

    test('renames do not chain', () {
      expect(renameSkillText('/a and /b', renames: {'a': 'b', 'b': 'c'}), '/b and /c');
    });
  });

  test('suggests <name>-<owner>, numbered when taken', () {
    expect(suggestedSkillName('prototype', 'EmilKowalski', (_) => false), 'prototype-emilkowalski');
    final taken = {'prototype-acme', 'prototype-acme-2'};
    expect(suggestedSkillName('prototype', 'acme', taken.contains), 'prototype-acme-3');
    expect(repositoryOwner('git@github.com:emilkowalski/skills.git'), 'emilkowalski');
    expect(isValidSkillName('prototype-acme'), isTrue);
    expect(isValidSkillName('Prototype'), isFalse);
    expect(isValidSkillName('a--b'), isFalse);
  });

  test('imports a clashing skill under a new name and carries it into its siblings', () {
    final root = Directory.systemTemp.createTempSync('git-rename-');
    addTearDown(() => root.deleteSync(recursive: true));
    final paths = CabinetPaths(p.join(root.path, 'home'));
    final local = Directory(p.join(paths.storeDir, 'prototype'))..createSync(recursive: true);
    File(p.join(local.path, 'SKILL.md')).writeAsStringSync('---\nname: prototype\n---\n# mine\n');

    final session = Directory.systemTemp.createTempSync('skill-cabinet-git-');
    addTearDown(() {
      if (session.existsSync()) session.deleteSync(recursive: true);
    });
    final checkout = p.join(session.path, 'repository');
    final prototype = Directory(p.join(checkout, 'skills', 'prototype'))..createSync(recursive: true);
    File(p.join(prototype.path, 'SKILL.md')).writeAsStringSync('---\nname: prototype\n---\nRun /prototype.\n');
    final router = Directory(p.join(checkout, 'skills', 'ask'))..createSync(recursive: true);
    File(p.join(router.path, 'SKILL.md')).writeAsStringSync('---\nname: ask\n---\nTry `/prototype` for a prototype.\n');

    final preview = GitImportPreview(
      sourceUrl: _url,
      repository: 'skills',
      ref: 'main',
      revision: 'abc123',
      checkoutPath: checkout,
      candidates: [
        GitSkillCandidate(
          name: 'ask',
          repositoryPath: 'skills/ask',
          localPath: router.path,
          description: '',
        ),
        GitSkillCandidate(
          name: 'prototype',
          repositoryPath: 'skills/prototype',
          localPath: prototype.path,
          description: '',
          duplicate: true,
        ),
      ],
    );
    final service = GitImportService(paths);
    expect(
      () => service.importSelected(preview, ['skills/prototype'], names: {'skills/prototype': 'Bad Name'}),
      throwsA(isA<GitImportException>()),
    );

    final result = service.importSelected(
      preview,
      ['skills/ask', 'skills/prototype'],
      names: {'skills/prototype': 'prototype-acme'},
    );
    expect(result.library.imported.toSet(), {'ask', 'prototype-acme'});
    expect(File(p.join(local.path, 'SKILL.md')).readAsStringSync(), contains('# mine'));
    expect(
      File(p.join(paths.storeDir, 'prototype-acme', 'SKILL.md')).readAsStringSync(),
      '---\nname: prototype-acme\n---\nRun /prototype-acme.\n',
    );
    expect(
      File(p.join(paths.storeDir, 'ask', 'SKILL.md')).readAsStringSync(),
      '---\nname: ask\n---\nTry `/prototype-acme` for a prototype.\n',
    );
    final record = service.sources()['prototype-acme']!;
    expect(record.upstreamName, 'prototype');
    expect(record.repositoryPath, 'skills/prototype');
    expect(GitSourceRecord.fromJson(record.toJson())?.upstreamName, 'prototype');
    expect(service.sources()['ask']!.upstreamName, isNull);
  });

  test('a renamed skill and its siblings stay up to date and update with the rename', () async {
    final root = Directory.systemTemp.createTempSync('git-rename-update-');
    addTearDown(() => root.deleteSync(recursive: true));
    final remote = Directory(p.join(root.path, 'remote'));
    void write(String skill, String text) {
      Directory(p.join(remote.path, skill)).createSync(recursive: true);
      File(p.join(remote.path, skill, 'SKILL.md')).writeAsStringSync(text);
    }

    String git(List<String> args) {
      final result = Process.runSync('/usr/bin/git', ['-C', remote.path, ...args]);
      expect(result.exitCode, 0, reason: '${args.join(' ')} failed: ${result.stderr}');
      return result.stdout.toString().trim();
    }

    write('prototype', '---\nname: prototype\n---\nv1\n');
    write('ask', 'Use /prototype.\n');
    git(['init', '-q']);
    git(['config', 'user.email', 'test@example.com']);
    git(['config', 'user.name', 'Test']);
    git(['add', '.']);
    git(['commit', '-qm', 'first']);
    final first = git(['rev-parse', 'HEAD']);

    final paths = CabinetPaths(p.join(root.path, 'home'));
    void store(String name, String text) {
      Directory(p.join(paths.storeDir, name)).createSync(recursive: true);
      File(p.join(paths.storeDir, name, 'SKILL.md')).writeAsStringSync(text);
    }

    store('prototype-acme', '---\nname: prototype-acme\n---\nv1\n');
    store('ask', 'Use /prototype-acme.\n');
    writeJsonAtomic(paths.gitSourcesFile, {
      'prototype-acme': GitSourceRecord(
        skillName: 'prototype-acme',
        sourceUrl: remote.path,
        ref: 'HEAD',
        repositoryPath: 'prototype',
        revision: first,
        upstreamName: 'prototype',
      ).toJson(),
      'ask': GitSourceRecord(
        skillName: 'ask',
        sourceUrl: remote.path,
        ref: 'HEAD',
        repositoryPath: 'ask',
        revision: first,
      ).toJson(),
    });

    final service = GitImportService(paths);
    final clean = await service.checkForUpdates(force: true);
    expect(clean.records['prototype-acme']?.state, GitTrackingState.upToDate);
    expect(clean.records['ask']?.state, GitTrackingState.upToDate);

    write('prototype', '---\nname: prototype\n---\nv2 of /prototype\n');
    git(['commit', '-qam', 'second']);
    final checked = await service.checkForUpdates(force: true);
    expect(checked.records['prototype-acme']?.state, GitTrackingState.updateAvailable);
    expect(checked.records['ask']?.state, GitTrackingState.upToDate);

    final applied = await service.applyUpdates(['prototype-acme']);
    expect(applied.updated, ['prototype-acme']);
    expect(
      File(p.join(paths.storeDir, 'prototype-acme', 'SKILL.md')).readAsStringSync(),
      '---\nname: prototype-acme\n---\nv2 of /prototype-acme\n',
    );
    expect(applied.records['prototype-acme']?.upstreamName, 'prototype');
  });

  test('adding to a missing set creates it', () {
    final root = Directory.systemTemp.createTempSync('sets-');
    addTearDown(() => root.deleteSync(recursive: true));
    final service = CollectionsService(CabinetPaths(root.path));
    service.addToSet('acme/skills', ['a', 'b']);
    final snapshot = service.addToSet('acme/skills', ['b', 'c']);
    expect(snapshot.named('acme/skills')?.skills, ['a', 'b', 'c']);
  });
}
