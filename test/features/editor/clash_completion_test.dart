import 'dart:collection';

import 'package:code_forge/code_forge.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/features/editor/editor.dart';
import 'package:fl_clash/pages/editor_view.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/test_app.dart';
import '../../plugins/code_forge/support.dart'
    show initEditorNative, settle, typeText;

typedef _Edit = ({int line, int removed, int inserted});

class _Reads extends ListBase<String> {
  final List<String> lines;
  int count = 0;

  _Reads(this.lines);

  @override
  int get length => lines.length;

  @override
  set length(int value) => throw UnsupportedError('read only');

  @override
  String operator [](int index) {
    count++;
    return lines[index];
  }

  @override
  void operator []=(int index, String value) =>
      throw UnsupportedError('read only');
}

CodeForgeCompletionSource _source([
  EditorSchema schema = EditorSchema.config,
]) => editorCompletionSource(Language.yaml, schema)!;

List<Object>? _result(CodeForgeCompletion? completion) => completion == null
    ? null
    : [
        completion.prefix,
        for (final item in completion.suggestions)
          (item.label, item.detail, item.snippet?.body),
      ];

void main() {
  test(
    'keeps the prefix, ranked labels, details and snippets of a fresh scan',
    () {
      const cases = [
        (
          'rules:',
          '  - ',
          ['D', 'DO', 'DOMAIN,例子🚀,节', 'MATCH,节', 'AND,((NET', '# 注释'],
        ),
        (
          'proxies:\n  - name: 节点🚀',
          '    ',
          ['t', 'type: ht', 'se', 'server: cd', 'port: 4', 'udp: tr'],
        ),
        (
          'dns:',
          '  ',
          [
            'en',
            'enable: f',
            'nameserver',
            'nameserver: [ht',
            'fake-ip-f',
            '  # 🚀',
          ],
        ),
        (
          'proxy-groups:\n  - name: Group\n    type: select',
          '    ',
          ['p', 'proxies: [节', 'proxies: [DIRECT, RE', 'ty', 'na', 'url: h'],
        ),
        ('unknown:', '  ', ['al', 'alp', '🚀 abc', 'a # stop', 'cd', 'abcd']),
      ];
      for (final (parent, indent, entries) in cases) {
        final source = _source();
        var version = 0;
        for (var i = 0; i < 40; i++) {
          final lines = [
            'proxies:',
            '  - name: 节点🚀$i',
            '    type: ss',
            ...parent.split('\n'),
            '',
            if (parent.startsWith('proxies'))
              '    type: ${i.isEven ? 'vmess' : 'http'}',
            'ntp:',
          ];
          final line = lines.indexOf('');
          for (var j = 0; j < entries.length; j++) {
            final before = '$indent${entries[(j + i) % entries.length]}';
            lines[line] = i.isEven ? before : '$before: value';
            final request = CodeForgeCompletionRequest(
              lines: lines,
              version: ++version,
              linesEditedSince: (since) => j == 0 || since != version - 1
                  ? null
                  : (line: line, removed: 0, inserted: 0),
              line: line,
              lineText: lines[line],
              column: before.length,
              documentWords: {'alpha$i$j', 'abcd$i$j', 'cdn$i$j'},
            );
            expect(
              _result(source(request)),
              _result(_source()(request)),
              reason: '$parent $version $before',
            );
          }
        }
      }
    },
  );

  test(
    'only a proven edit of the same structural position avoids reading other lines',
    () {
      final source = _source();
      final lines = [
        'rules:',
        ...List.filled(23997, '  - MATCH,DIRECT'),
        '  - D',
        'dns:',
      ];
      const line = 23998;
      const same = (line: line, removed: 0, inserted: 0);
      int read(int version, String text, {_Edit? edit = same, int at = line}) {
        lines[at] = text;
        final reads = _Reads(lines);
        CodeForgeCompletionRequest request(List<String> document) =>
            CodeForgeCompletionRequest(
              lines: document,
              version: version,
              linesEditedSince: (_) => edit,
              line: at,
              lineText: text,
              column: text.length,
            );
        final fresh = _Reads(lines);
        expect(
          _result(source(request(reads))),
          _result(_source()(request(fresh))),
        );
        if (reads.count != 0) expect(reads.count, fresh.count);
        return reads.count;
      }

      expect(read(1, '  - D'), lines.length - 1);
      expect(read(2, '  - DO'), 0);
      expect(read(5, '  - DOMAI'), 0);
      expect(read(6, '  - D', edit: null), lines.length - 1);
      expect(
        read(7, '  - DO', edit: (line: line - 1, removed: 0, inserted: 0)),
        lines.length - 1,
      );
      expect(
        read(8, '  - D', edit: (line: line + 1, removed: 0, inserted: 0)),
        lines.length - 1,
      );
      expect(
        read(9, '  - DO', edit: (line: line, removed: 0, inserted: 1)),
        lines.length - 1,
      );
      expect(
        read(10, '  - D', edit: (line: line, removed: 1, inserted: 0)),
        lines.length - 1,
      );
      expect(read(1, '  - DO'), lines.length - 1);
      expect(read(1, '  - D'), lines.length - 1);
      expect(read(2, '  -  D'), isPositive);
      expect(read(3, '   - D'), isPositive);
      expect(read(4, '     D'), isPositive);
      expect(read(5, '  - D'), isPositive);
      expect(
        read(
          6,
          '  - DO',
          at: line - 1,
          edit: (line: line - 1, removed: 0, inserted: 0),
        ),
        isPositive,
      );
    },
  );

  test('separate sources keep their own document and schema', () {
    final first = _source();
    final second = _source();
    final dns = _source(EditorSchema.dns);
    CodeForgeCompletionRequest request(String parent, int version) =>
        CodeForgeCompletionRequest(
          lines: [parent, '  en'],
          version: version,
          line: 1,
          lineText: '  en',
          column: 4,
          linesEditedSince: (_) => (line: 1, removed: 0, inserted: 0),
        );

    final config = request('dns:', 1);
    final other = request('rules:', 2);
    expect(first(config)!.suggestions.first.label, 'enable');
    expect(_result(second(other)), _result(_source()(other)));
    expect(_result(dns(config)), _result(_source(EditorSchema.dns)(config)));
    expect(_result(first(request('dns:', 3))), _result(_source()(config)));
  });

  group('EditorView', () {
    setUpAll(initEditorNative);

    testWidgets('follows the native edit log through typing and invalidation', (
      tester,
    ) async {
      final text = [
        'rules:',
        ...List.filled(520, '  - MATCH,DIRECT'),
        '  - ',
      ].join('\n');
      final document = (await tester.runAsync(
        () => CodeForgeDocument.fromText(text),
      ))!;
      addTearDown(document.dispose);
      final undo = UndoRedoController();
      addTearDown(undo.dispose);
      await tester.pumpWidget(
        TestApp(
          includeNavigatorKey: false,
          overrides: [
            viewSizeProvider.overrideWithBuild((_, _) => const Size(1024, 680)),
          ],
          child: EditorView(document: document, undoController: undo),
        ),
      );
      final controller = tester
          .widget<CodeForge>(find.byType(CodeForge))
          .controller;
      controller.focusNode!.requestFocus();
      controller.selection = TextSelection.collapsed(offset: controller.length);
      await settle(tester);
      final source = controller.completionSource!;
      final reads = <int>[];
      CodeForgeCompletion? actual;
      CodeForgeCompletion? expected;
      controller.completionSource = (request) {
        final lines = _Reads(request.lines);
        actual = source(
          CodeForgeCompletionRequest(
            lines: lines,
            version: request.version,
            linesEditedSince: request.linesEditedSince,
            line: request.line,
            lineText: request.lineText,
            column: request.column,
            documentWords: request.documentWords,
          ),
        );
        reads.add(lines.count);
        expected = _source()(request);
        return actual;
      };

      Future<void> type(String value, int otherLines) async {
        final count = reads.length;
        controller.selection = TextSelection.collapsed(
          offset: controller.length,
        );
        await typeText(tester, controller, value);
        for (var i = 0; i < 12 && reads.length == count; i++) {
          await settle(tester, 1);
        }
        expect(reads.length, count + 1);
        expect(reads.last, otherLines);
        expect(_result(actual), _result(expected));
        expect(
          controller.suggestions!.map((item) => item.label),
          contains('DOMAIN-SUFFIX'),
        );
      }

      await type('D', controller.lineCount - 1);
      await type('O', 0);
      controller.replaceRange(controller.length, controller.length, '\n');
      expect(undo.undo(), isTrue);
      expect(undo.redo(), isTrue);
      expect(undo.undo(), isTrue);
      await type('M', controller.lineCount - 1);
      final previous = controller.getLineStartOffset(controller.lineCount - 2);
      controller.replaceRange(previous + 4, previous + 9, 'DOMAIN');
      await type('A', controller.lineCount - 1);
      for (var i = 0; i < 257; i++) {
        controller.replaceRange(
          controller.length - 1,
          controller.length,
          i.isEven ? 'A' : 'a',
        );
      }
      await type('I', controller.lineCount - 1);
      controller.load(document);
      await type('D', controller.lineCount - 1);
      await type('OM', 0);
      controller.acceptSuggestion(
        controller.suggestions!.indexWhere((s) => s.label == 'DOMAIN-SUFFIX'),
      );
      expect(
        controller.getLineText(controller.lineCount - 1),
        '  - DOMAIN-SUFFIX,',
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await settle(tester);
    });
  });
}
