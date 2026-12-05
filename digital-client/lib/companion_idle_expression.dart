import 'dart:async';

typedef CompanionIdlePose = ({
  double eyeSmile,
  double mouthSmile,
  double eyeOpen,
  double brow,
  double headPitch,
  double headTilt,
  double headMotion,
});

const CompanionIdlePose neutralIdlePose = (
  eyeSmile: 0.0,
  mouthSmile: 0.0,
  eyeOpen: 1.0,
  brow: 0.0,
  headPitch: 0.0,
  headTilt: 0.0,
  headMotion: 1.0,
);

CompanionIdlePose companionIdlePose(double comfort, double energy) {
  if (comfort > -.3 && comfort < .3) return neutralIdlePose;
  double blend(double quiet, double lively) {
    if (energy <= .3) return quiet;
    if (energy >= .7) return lively;
    return quiet + (lively - quiet) * (energy - .3) / .4;
  }

  if (comfort >= .3) {
    return (
      eyeSmile: blend(.05, .16),
      mouthSmile: blend(.04, .12),
      eyeOpen: blend(.93, 1),
      brow: 0.0,
      headPitch: blend(-.2, .15),
      headTilt: blend(.25, 1.1),
      headMotion: blend(.86, 1),
    );
  }
  return (
    eyeSmile: 0.0,
    mouthSmile: -.04,
    eyeOpen: blend(.87, .99),
    brow: blend(-.01, -.06),
    headPitch: blend(-1.1, -.1),
    headTilt: 0.0,
    headMotion: blend(.68, .75),
  );
}

Map<String, double> _parameters(CompanionIdlePose pose) => {
  'CompanionEyeSmile': pose.eyeSmile,
  'CompanionMouthSmileL': pose.mouthSmile,
  'CompanionMouthSmileR': pose.mouthSmile,
  'CompanionEyeOpenFactor': pose.eyeOpen,
  'CompanionBrowOffsetL': pose.brow,
  'CompanionBrowOffsetR': pose.brow,
  'CompanionHeadOffsetY': pose.headPitch,
  'CompanionHeadOffsetZ': pose.headTilt,
  'CompanionHeadMotionFactor': pose.headMotion,
};

/// Applies the latest delivered mood's pose to the attached avatar while idle.
class CompanionIdleExpression {
  CompanionIdleExpression(this._setParameter);

  final Future<void> Function(String, double) _setParameter;
  CompanionIdlePose _mood = neutralIdlePose;
  Map<String, double> _applied = _parameters(neutralIdlePose);
  bool _ready = false, _idle = false, _writing = false;
  int _view = 0, _request = 0;

  void attach() {
    _ready = true;
    _applied = _parameters(neutralIdlePose);
    unawaited(_apply());
  }

  void detach() {
    _ready = false;
    _view++;
    _request++;
  }

  void setIdle(bool value) {
    if (_idle == value) return;
    _idle = value;
    unawaited(_apply());
  }

  Future<void> refresh(Future<Object?> Function() load) async {
    final request = ++_request;
    try {
      final snapshot = await load();
      if (request != _request || !_ready) return;
      final comfort = snapshot is Map ? snapshot['comfort'] : null;
      final energy = snapshot is Map ? snapshot['energy'] : null;
      if (comfort is! num ||
          !comfort.isFinite ||
          comfort.abs() > 1 ||
          energy is! num ||
          !energy.isFinite ||
          energy < 0 ||
          energy > 1) {
        return;
      }
      _mood = companionIdlePose(comfort.toDouble(), energy.toDouble());
      await _apply();
    } catch (_) {
      // A failed auxiliary request leaves the last applied expression intact.
    }
  }

  Future<void> _apply() async {
    if (_writing || !_ready) return;
    _writing = true;
    try {
      while (_ready) {
        final desired = _parameters(_idle ? _mood : neutralIdlePose);
        final pending = desired.entries
            .where((entry) => _applied[entry.key] != entry.value)
            .firstOrNull;
        if (pending == null) break;
        final view = _view;
        await _setParameter(pending.key, pending.value);
        if (view == _view) _applied[pending.key] = pending.value;
      }
    } catch (_) {
      // The mouth controller remains usable when the avatar rejects an overlay.
    } finally {
      _writing = false;
    }
  }
}
