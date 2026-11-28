enum TurnActivityStage { recognition, response, synthesis, playback }

enum TurnActivityState { running, completed, failed, cancelled, interrupted }

class TurnActivityStep {
  const TurnActivityStep(this.stage, this.state, this.elapsedMilliseconds);

  final TurnActivityStage stage;
  final TurnActivityState state;
  final int? elapsedMilliseconds;
}

/// Observations in this client session for a single turn and material scope.
class TurnActivity {
  TurnActivity(this.turnId, this.scopeEpoch);

  final String turnId;
  final int? scopeEpoch;
  final startedAt = DateTime.now().millisecondsSinceEpoch;
  final _steps = <TurnActivityStage, TurnActivityStep>{};
  final _clocks = <TurnActivityStage, Stopwatch>{};

  List<TurnActivityStep> get steps => [
    for (final stage in TurnActivityStage.values)
      if (_steps[stage] case final step?) step,
  ];

  void start(TurnActivityStage stage) {
    if (_clocks.containsKey(stage)) return;
    _clocks[stage] = Stopwatch()..start();
    _steps[stage] = TurnActivityStep(
      stage,
      TurnActivityState.running,
      _steps[stage]?.elapsedMilliseconds,
    );
  }

  void finish(TurnActivityStage stage, TurnActivityState state) {
    final clock = _clocks.remove(stage);
    clock?.stop();
    final previous = _steps[stage];
    if (clock == null && previous != null) return;
    _steps[stage] = TurnActivityStep(
      stage,
      state,
      clock == null
          ? null
          : (previous?.elapsedMilliseconds ?? 0) + clock.elapsedMilliseconds,
    );
  }

  void finishActive(TurnActivityStage stage, TurnActivityState state) {
    if (_clocks.containsKey(stage)) finish(stage, state);
  }

  void resetAudio() {
    for (final stage in [
      TurnActivityStage.synthesis,
      TurnActivityStage.playback,
    ]) {
      _clocks.remove(stage)?.stop();
      _steps.remove(stage);
    }
  }
}
