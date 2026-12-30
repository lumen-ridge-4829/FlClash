import 'dart:ui' as ui;

import 'package:code_forge/code_forge.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support.dart';

String _profileWithLongGroup() {
  // With 601 lines the last line falls between the initial height samples.
  final names = [for (var i = 0; i < 149; i++) 'node$i'];
  return [
    'proxies:',
    for (final name in names) ...[
      '  - name: $name',
      '    type: socks5',
      '    server: 1.1.1.1',
      '    port: 1080',
    ],
    'proxy-groups:',
    '  - name: select1',
    '    type: select',
    '    proxies: [${names.join(', ')}, DIRECT]',
  ].join('\n');
}

void main() {
  setUpAll(initEditorNative);

  Future<(CodeForgeController, FindController, ScrollController)> pumpFind(
    WidgetTester tester,
    String text,
  ) async {
    final controller = CodeForgeController()..text = text;
    addTearDown(controller.dispose);
    final finder = FindController(controller);
    addTearDown(finder.dispose);
    late ScrollController vertical;
    await pumpEditor(
      tester,
      controller,
      findController: finder,
      lineWrap: true,
      scrollbarBuilder: (_, details, child) {
        vertical = details.controller;
        return child;
      },
    );
    finder.isActive = true;
    return (controller, finder, vertical);
  }

  testWidgets('the first search reveals a match on an unmeasured last line', (
    tester,
  ) async {
    final text = _profileWithLongGroup();
    final (controller, finder, vertical) = await pumpFind(tester, text);
    final initialMax = vertical.position.maxScrollExtent;
    finder.findInputController.text = 'DIRECT';
    await tester.pump();
    await settle(tester, 20);
    expect(finder.matchCount, 1);
    expect(controller.selection.extentOffset, text.indexOf('DIRECT'));
    expect(vertical.position.maxScrollExtent, greaterThan(initialMax));

    final renderer = tester.allRenderObjects.firstWhere(
      (object) => object.runtimeType.toString() == '_CodeFieldRenderer',
    );
    final matches = <Rect>[];
    expect(
      renderer,
      paints..everything((method, args) {
        if (method == #drawRect &&
            (args[1] as Paint).color.toARGB32() == 0xFF01A2FF) {
          matches.add(args.first as Rect);
        }
        return true;
      }),
    );
    final height = vertical.position.viewportDimension;
    expect(matches, isNotEmpty);
    for (final rect in matches) {
      expect(rect.top, inInclusiveRange(0, height - rect.height));
    }
  });

  testWidgets('measuring a search target does not undo a later scroll', (
    tester,
  ) async {
    final (_, finder, vertical) = await pumpFind(
      tester,
      _profileWithLongGroup(),
    );
    finder.find('DIRECT');
    vertical.jumpTo(120);
    await settle(tester, 12);
    expect(vertical.offset, 120);
  });

  testWidgets('a new search supersedes a match still being measured', (
    tester,
  ) async {
    final (_, finder, vertical) = await pumpFind(
      tester,
      _profileWithLongGroup(),
    );
    finder.find('DIRECT');
    finder.find('name: node0');
    await settle(tester, 12);
    expect(finder.matchCount, 1);
    expect(
      vertical.offset,
      lessThanOrEqualTo(editorTopPadding + editorLineHeight),
    );
  });

  testWidgets('find keeps the first match on a multi-screen line visible', (
    tester,
  ) async {
    final (controller, finder, vertical) = await pumpFind(
      tester,
      'needle ${'abc ' * 600}',
    );
    vertical.jumpTo(vertical.position.maxScrollExtent);
    await tester.pump();
    finder.find('needle');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(finder.matchCount, 1);
    expect(controller.selection.extentOffset, 0);
    expect(vertical.offset, lessThanOrEqualTo(editorTopPadding));
  });

  testWidgets('composition paints on a visible row below the wrapped start', (
    tester,
  ) async {
    final controller = CodeForgeController()..text = 'abc ' * 600;
    addTearDown(controller.dispose);
    late ScrollController vertical;
    await pumpEditor(
      tester,
      controller,
      lineWrap: true,
      scrollbarBuilder: (_, details, child) {
        vertical = details.controller;
        return child;
      },
    );
    await focusEditor(tester);
    controller.selection = const TextSelection.collapsed(offset: 1201);
    await settle(tester, 2);
    expect(vertical.offset, greaterThan(editorTopPadding + editorLineHeight));
    const text = 'ni';
    const glyphWidth = 16.0;
    final value = controller.currentTextEditingValue;
    final caret = value.selection.extentOffset;
    await sendDeltas(tester, [
      {
        ...textDelta(value.text, text, caret, caret),
        'composingBase': caret,
        'composingExtent': caret + text.length,
      },
    ]);
    expect(controller.imeComposition?.displayText, text);
    final renderer = tester.allRenderObjects.firstWhere(
      (object) => object.runtimeType.toString() == '_CodeFieldRenderer',
    );
    final rows = <double>[];
    expect(
      renderer,
      paints..everything((method, args) {
        if (method == #drawParagraph &&
            (args.first as ui.Paragraph).longestLine ==
                text.length * glyphWidth) {
          rows.add((args[1] as Offset).dy);
        }
        return true;
      }),
    );
    expect(rows, hasLength(1));
    expect(
      rows.single,
      inInclusiveRange(
        0,
        vertical.position.viewportDimension - editorLineHeight,
      ),
    );
  });
}
