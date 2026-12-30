import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/common/recipe.dart';
import 'package:fl_clash/core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

import '../helpers/core_mocks.dart';

void main() {
  const recipe = Recipe(source: 'profile.yaml');
  const rejected = CoreMethodException(
    code: 'compose_load',
    message: 'the profile made: proxies must be a list',
    details: {'kind': 'rejected'},
  );
  late CoreMocks core;

  setUp(() => core = coreMocks());

  test('a digest validates a file without transferring its document', () async {
    expect(await core.controller.validateConfig(recipe.source), isNull);

    verify(() => core.api.previewProfile(recipe)).called(1);
    verifyNever(() => core.api.previewProfile(any(), document: true));
  });

  for (final digest in [null, '', ' \t']) {
    test(
      'a missing or blank digest ($digest) preserves the load error',
      () async {
        when(
          () => core.api.previewProfile(recipe),
        ).thenAnswer((_) async => ProfilePreview(digest: digest));
        when(
          () => core.api.previewProfile(recipe, document: true),
        ).thenThrow(rejected);

        expect(
          await core.controller.validateConfig(recipe.source),
          rejected.message,
        );
        verifyInOrder([
          () => core.api.previewProfile(recipe),
          () => core.api.previewProfile(recipe, document: true),
        ]);
      },
    );
  }

  test(
    'a successful full preview still works on a Core without digests',
    () async {
      when(
        () => core.api.previewProfile(recipe),
      ).thenAnswer((_) async => ProfilePreview.fromJson({}));
      when(
        () => core.api.previewProfile(recipe, document: true),
      ).thenAnswer((_) async => const ProfilePreview(document: 'proxies: []'));

      expect(await core.controller.validateConfig(recipe.source), isNull);
      verify(() => core.api.previewProfile(recipe, document: true)).called(1);
    },
  );

  test('a rejected source already has its error and needs no retry', () async {
    const error = CoreMethodException(code: 'rejected', message: 'empty file');
    when(() => core.api.previewProfile(recipe)).thenThrow(error);

    expect(await core.controller.validateConfig(recipe.source), error.message);
    verifyNever(() => core.api.previewProfile(any(), document: true));
  });

  for (final full in [false, true]) {
    for (final error in [
      const CoreMethodException(
        code: 'transport_disconnected',
        message: 'gone',
      ),
      const CoreMethodException(code: 'cancelled', message: 'cancelled'),
      const CoreMethodException(code: 'payload_too_large', message: 'too big'),
      TimeoutException('no reply'),
    ]) {
      test('document=$full propagates $error without retrying', () async {
        if (full) {
          when(
            () => core.api.previewProfile(recipe),
          ).thenAnswer((_) async => const ProfilePreview());
        }
        when(
          () => core.api.previewProfile(recipe, document: full),
        ).thenThrow(error);

        await expectLater(
          core.controller.validateConfig(recipe.source),
          throwsA(same(error)),
        );
        verify(() => core.api.previewProfile(recipe)).called(1);
        if (full) {
          verify(
            () => core.api.previewProfile(recipe, document: true),
          ).called(1);
        }
        verifyNoMoreInteractions(core.api);
      });
    }
  }

  test(
    'a rejected Base64 subscription is converted and checked again',
    () async {
      final dir = await Directory.systemTemp.createTemp('profile_validation');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/profile.yaml');
      final links = base64.encode(utf8.encode('vmess://abc'));
      await file.writeAsString(links);
      final source = Recipe(source: file.path);
      when(() => core.api.previewProfile(source)).thenAnswer((_) async {
        final text = await file.readAsString();
        if (text == links) return const ProfilePreview();
        expect(text, contains('proxies:'));
        return const ProfilePreview(digest: 'converted');
      });
      when(
        () => core.api.previewProfile(source, document: true),
      ).thenThrow(rejected);
      when(() => core.api.convertSubscription(file.path)).thenAnswer(
        (_) async => [
          {'name': 'node', 'type': 'vmess'},
        ],
      );

      expect(await core.controller.validateProfile(file.path), isNull);
      verifyInOrder([
        () => core.api.previewProfile(source),
        () => core.api.previewProfile(source, document: true),
        () => core.api.convertSubscription(file.path),
        () => core.api.previewProfile(source),
      ]);
      verifyNoMoreInteractions(core.api);
    },
  );
}
