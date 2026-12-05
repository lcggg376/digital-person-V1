import 'dart:async';

import 'package:digital_companion_demo/companion_idle_expression.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('idle pose uses comfort and scales the expression with energy', () {
    final cheerful = companionIdlePose(.3, .7);
    final calm = companionIdlePose(.3, .3);
    final focused = companionIdlePose(-.3, .7);
    final tired = companionIdlePose(-.3, .3);

    expect(companionIdlePose(0, 1), neutralIdlePose);
    expect(companionIdlePose(.29, .3), neutralIdlePose);
    expect(cheerful.eyeSmile, greaterThan(calm.eyeSmile));
    expect(cheerful.mouthSmile, greaterThan(calm.mouthSmile));
    expect(calm.eyeOpen, lessThan(cheerful.eyeOpen));
    expect(focused.mouthSmile, lessThan(0));
    expect(focused.headMotion, lessThan(1));
    expect(tired.eyeOpen, lessThan(focused.eyeOpen));
    expect(tired.headPitch, lessThan(focused.headPitch));
    expect(companionIdlePose(1, 1), cheerful);
    expect(companionIdlePose(-1, 0), tired);
    expect(companionIdlePose(1, .5).eyeSmile, closeTo(.105, .0001));
  });

  test(
    'authored mood applies only when idle and leaves the mouth axis alone',
    () async {
      final values = <String, double>{};
      final expression = CompanionIdleExpression((name, value) async {
        values[name] = value;
      });
      expression.attach();
      await expression.refresh(() async => {'comfort': 1, 'energy': 1});
      expect(values, isEmpty);

      expression.setIdle(true);
      await Future<void>.delayed(Duration.zero);
      expect(values['CompanionEyeSmile'], .16);
      expect(values['CompanionMouthSmileL'], .12);
      expect(values['CompanionHeadOffsetZ'], 1.1);

      expression.setIdle(false);
      await Future<void>.delayed(Duration.zero);
      expect(values['CompanionMouthSmileL'], 0);
      expect(values['CompanionHeadOffsetZ'], 0);
      expect(values.containsKey('ParamMouthOpenY'), isFalse);

      await expression.refresh(() async => {'comfort': -1, 'energy': 0});
      expression.setIdle(true);
      await Future<void>.delayed(Duration.zero);
      expect(values['CompanionEyeOpenFactor'], .87);
      expect(values['CompanionHeadOffsetY'], -1.1);
    },
  );

  test(
    'older and detached reads cannot replace the current idle pose',
    () async {
      final values = <String, double>{};
      final expression = CompanionIdleExpression((name, value) async {
        values[name] = value;
      });
      expression.attach();
      expression.setIdle(true);

      final pending = Completer<Object?>();
      final old = expression.refresh(() => pending.future);
      await expression.refresh(() async => {'comfort': -1, 'energy': .1});
      pending.complete({'comfort': 1, 'energy': 1});
      await old;
      expect(values['CompanionEyeOpenFactor'], .87);

      final detached = Completer<Object?>();
      final late = expression.refresh(() => detached.future);
      expression.detach();
      detached.complete({'comfort': 1, 'energy': 1});
      await late;
      expect(values['CompanionEyeOpenFactor'], .87);
      expect(values['CompanionEyeSmile'], isNull);
    },
  );

  test('ongoing bridge writes release stale values on leaving idle', () async {
    final values = <String, double>{};
    final firstWrite = Completer<void>();
    final expression = CompanionIdleExpression((name, value) async {
      if (name == 'CompanionEyeSmile' && value > 0) await firstWrite.future;
      values[name] = value;
    });
    expression.attach();
    expression.setIdle(true);

    final refresh = expression.refresh(() async => {'comfort': 1, 'energy': 1});
    await Future<void>.delayed(Duration.zero);
    expression.setIdle(false);
    firstWrite.complete();
    await refresh;
    expect(values, {'CompanionEyeSmile': 0.0});
  });
}
