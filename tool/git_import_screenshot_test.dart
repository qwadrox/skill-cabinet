// Renders the Git import sheet with a skill whose name the library already
// has, and saves light/dark previews to build/screenshots/.
// Run: fvm flutter test tool/git_import_screenshot_test.dart
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:path/path.dart' as p;
import 'package:skill_cabinet/src/app/cabinet_controller.dart';
import 'package:skill_cabinet/src/domain/git_import.dart';
import 'package:skill_cabinet/src/services/cabinet_paths.dart';
import 'package:skill_cabinet/src/services/library_service.dart';
import 'package:skill_cabinet/src/ui/app.dart';
import 'package:skill_cabinet/src/ui/git_import_sheet.dart';
import 'package:skill_cabinet/src/ui/skill_pane.dart';

void main() {
  testWidgets('import sheet offers a new name for a clashing skill', (tester) async {
    final root = Directory.systemTemp.createTempSync('import-ui-');
    final paths = CabinetPaths(p.join(root.path, 'home'));
    final controller = CabinetController(paths);
    addTearDown(() {
      controller.dispose();
      root.deleteSync(recursive: true);
      debugDefaultTargetPlatformOverride = null;
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      tester.platformDispatcher.clearPlatformBrightnessTestValue();
    });
    void write(String folder, String description) {
      Directory(folder).createSync(recursive: true);
      File(p.join(folder, 'SKILL.md')).writeAsStringSync('---\nname: x\ndescription: $description\n---\n');
    }

    write(p.join(paths.storeDir, 'prototype'), 'My own prototyping skill.');
    final checkout = p.join(root.path, 'checkout');
    final skills = {
      'animate': 'Build an animation from scratch.',
      'ask-emil': 'Ask which skill or flow fits your situation.',
      'prototype': 'Build multiple genuinely different versions of a UI piece behind a picker.',
    };
    for (final entry in skills.entries) {
      write(p.join(checkout, 'skills', entry.key), entry.value);
    }
    controller.library = LibraryService(paths).scan();
    controller.loaded = true;
    final preview = GitImportPreview(
      sourceUrl: 'https://github.com/emilkowalski/skills.git',
      repository: 'skills',
      ref: 'main',
      revision: 'abc',
      checkoutPath: checkout,
      candidates: [
        for (final entry in skills.entries)
          GitSkillCandidate(
            name: entry.key,
            repositoryPath: 'skills/${entry.key}',
            localPath: p.join(checkout, 'skills', entry.key),
            description: entry.value,
            duplicate: entry.key == 'prototype',
          ),
      ],
    );

    await tester.runAsync(() async {
      for (final family in ['.AppleSystemUIFont', 'SF Pro Text', 'SF Pro Display', 'SF Pro', 'Roboto']) {
        final loader = FontLoader(family)
          ..addFont(Future.value(ByteData.sublistView(File('/System/Library/Fonts/SFNS.ttf').readAsBytesSync())));
        await loader.load();
      }
      final mono = FontLoader('Menlo')
        ..addFont(Future.value(ByteData.sublistView(File('/System/Library/Fonts/Menlo.ttc').readAsBytesSync())));
      await mono.load();
    });
    tester.view.physicalSize = const Size(1240, 760) * 2;
    tester.view.devicePixelRatio = 2;
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(const MethodChannel('macos_window_utils'), (_) async => null);
    messenger.setMockMethodCallHandler(
      const MethodChannel('appkit_ui_element_colors'),
      (_) async => {'redComponent': 0.0, 'greenComponent': 0.478, 'blueComponent': 1.0, 'hueComponent': 0.6},
    );
    messenger.setMockMethodCallHandler(SystemChannels.menu, (_) async => null);

    const key = ValueKey('import-preview');
    Future<void> capture(String name) async {
      await tester.runAsync(() async {
        final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(key));
        final captured = await boundary.toImage(pixelRatio: 2);
        final recorder = ui.PictureRecorder();
        final canvas = Canvas(recorder)
          ..drawColor(name.endsWith('dark') ? const Color(0xFF1E1E20) : const Color(0xFFF4F4F5), BlendMode.src);
        canvas.drawImage(captured, Offset.zero, Paint());
        final image = await recorder.endRecording().toImage(captured.width, captured.height);
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        Directory('build/screenshots').createSync(recursive: true);
        File('build/screenshots/$name.png').writeAsBytesSync(bytes!.buffer.asUint8List());
      });
    }

    for (final mode in [ThemeMode.light, ThemeMode.dark]) {
      tester.platformDispatcher.platformBrightnessTestValue = mode == ThemeMode.dark
          ? Brightness.dark
          : Brightness.light;
      await tester.pumpWidget(
        RepaintBoundary(
          key: key,
          child: CabinetApp(controller: controller, themeMode: mode),
        ),
      );
      await tester.pumpAndSettle();
      final result = showGitImportSheet(tester.element(find.byType(SkillPane)), preview);
      await tester.pumpAndSettle();
      expect(find.text('New set “emilkowalski/skills”'), findsOneWidget);
      final field = find.byWidgetPredicate((w) => w is MacosTextField && w.controller?.text == 'prototype-emilkowalski');
      expect(field, findsOneWidget);
      await capture('git-import-rename-${mode.name}');

      if (mode == ThemeMode.light) {
        // A focused field's caret blinks forever, so no pumpAndSettle.
        await tester.enterText(field, 'prototype');
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('The library has a prototype already'), findsOneWidget);
        await capture('git-import-rename-taken-light');
        await tester.enterText(
          find.byWidgetPredicate((w) => w is MacosTextField && w.controller?.text == 'prototype'),
          'prototype-emil',
        );
        await tester.pump(const Duration(milliseconds: 300));
      }
      final button = tester.widget<PushButton>(find.ancestor(of: find.text('Import & track'), matching: find.byType(PushButton)));
      // Pressed through the button itself: with the name field focused, a
      // synthetic tap is taken by the field's tap-outside handling.
      button.onPressed!();
      await tester.pump(const Duration(milliseconds: 500));
      final choice = await result;
      expect(choice?.repositoryPaths.length, 3);
      expect(choice?.names, {'skills/prototype': mode == ThemeMode.light ? 'prototype-emil' : 'prototype-emilkowalski'});
      expect(choice?.setName, 'emilkowalski/skills');
    }
    // Let the caret and tooltip timers run out before the tree goes.
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    debugDefaultTargetPlatformOverride = null;
  });
}
