import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:fl_clash/core/api/core_client.dart';
import 'package:fl_clash/core/api/dto.dart';
import 'package:fl_clash/core/api/errors.dart';
import 'package:fl_clash/core/api/model_api.dart';
import 'package:fl_clash/core/api/rpc_core_api.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_channel.dart';

SendPort _readerPort(JsonMap _) => Isolate.current.controlPort;

Matcher _failsWith(String code) => throwsA(
  isA<CoreMethodException>().having((error) => error.code, 'code', code),
);

void main() {
  late FakeFrameChannel channel;
  late CoreClient client;
  late RpcCoreApi api;
  late void Function(int id) reply;

  setUp(() {
    channel = FakeFrameChannel()..connect();
    client = CoreClient(channel);
    api = RpcCoreApi(client);
    channel.sentListener = (message) {
      switch (message['method']) {
        case 'core.hello':
          channel.answerHello();
        case 'rule.list':
          reply(message['id'] as int);
      }
    };
  });

  tearDown(() async {
    await client.close();
    await channel.close();
  });

  for (final size in [coreOffloadBytes - 1, coreOffloadBytes]) {
    test('rule reader runs on the frame decoder at $size bytes', () async {
      reply = (id) {
        final frame = jsonEncode({
          'jsonrpc': '2.0',
          'id': id,
          'result': {'rules': []},
        });
        channel.pushRaw(utf8.encode(frame.padRight(size)));
      };
      final port = await api.readRuleList(_readerPort);
      expect(port == Isolate.current.controlPort, size < coreOffloadBytes);
      expect((await api.getRules()).length, 0);
    });
  }

  for (final large in [false, true]) {
    group(large ? 'offloaded' : 'inline', () {
      final pad = large ? ' ' * coreOffloadBytes : '';

      test(
        'getRules builds the table and ruleList keeps the full map',
        () async {
          final count = large ? 20000 : 200;
          final answer = {
            'rules': [
              for (var i = 0; i < count; i++)
                {
                  'type': '域名',
                  'payload': '🚀$i',
                  'proxy': 'DIRECT',
                  'index': i,
                },
            ],
          };
          reply = (id) => channel.answer(id, answer);
          final table = await api.getRules();
          expect(table.length, count);
          expect(
            table.holds(count - 1, type: '域名', payload: '🚀${count - 1}'),
            isTrue,
          );
          expect(await api.ruleList(), answer);
        },
      );

      test('invalid envelope and invalid rule fields stay distinct', () async {
        reply = (id) => channel.answer(id, [pad]);
        await expectLater(api.getRules(), _failsWith('invalid_response'));
        await expectLater(api.ruleList(), _failsWith('invalid_response'));
        for (final malformed in [
          {},
          {'rules': 'bad'},
          {
            'rules': [null],
          },
          {
            'rules': [
              {'payload': 'a'},
            ],
          },
          {
            'rules': [
              {'type': 'MATCH', 'payload': 1},
            ],
          },
        ]) {
          reply = (id) => channel.answer(id, {...malformed, 'padding': pad});
          await expectLater(api.getRules(), throwsA(isA<TypeError>()));
          expect(await api.ruleList(), {...malformed, 'padding': pad});
        }
      });

      test(
        'Core rejection keeps its kind, reason, message and details',
        () async {
          final data = {
            'kind': 'rejected',
            'reason': 'bad_rule',
            'detail': pad,
          };
          reply = (id) => channel.fail(id, {
            'code': -32000,
            'message': 'refused',
            'data': data,
          });
          await expectLater(
            api.getRules(),
            throwsA(
              isA<CoreMethodException>()
                  .having((e) => e.kind, 'kind', 'rejected')
                  .having((e) => e.code, 'code', 'bad_rule')
                  .having((e) => e.message, 'message', 'refused')
                  .having((e) => e.details, 'details', data),
            ),
          );
        },
      );
    });
  }

  test('malformed large JSON fails the identified call', () async {
    reply = (id) => channel.pushRaw(
      utf8.encode(
        '{"jsonrpc":"2.0","id":$id,"result":'.padRight(coreOffloadBytes),
      ),
    );
    await expectLater(api.getRules(), throwsA(isA<FormatException>()));
    expect(client.pendingCount, 0);
  });

  testWidgets('unreadable small JSON leaves the call to time out and cancel', (
    tester,
  ) async {
    reply = (id) => channel.pushRaw(utf8.encode('{"jsonrpc":"2.0","id":$id,'));
    final result = expectLater(
      api.getRules(),
      throwsA(isA<TimeoutException>()),
    );
    await tester.pump();
    final id = channel.lastCall('rule.list')['id'];
    expect(client.pendingCount, 1);
    await tester.pump(const Duration(minutes: 3));
    await result;
    expect(channel.lastCall(r'$/cancel')['params'], {'id': id});
    channel.answer(id, {'rules': []});
    expect(client.pendingCount, 0);
  });

  test(
    'disconnect discards an in-flight large answer across reconnect',
    () async {
      reply = (id) {
        channel.answer(id, {'rules': [], 'padding': ' ' * coreOffloadBytes});
        channel.disconnect();
      };
      await expectLater(api.getRules(), _failsWith('transport_disconnected'));
      expect(client.pendingCount, 0);
      channel.connect();
      reply = (id) => channel.answer(id, {
        'rules': [
          {'type': 'MATCH', 'payload': ''},
        ],
        'padding': ' ' * coreOffloadBytes,
      });
      expect((await api.getRules()).length, 1);
      expect(client.pendingCount, 0);
    },
  );
}
