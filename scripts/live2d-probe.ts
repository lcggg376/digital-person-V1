  // Read-only measurements, enabled only by the dedicated probe URL.
  private probeStarted = 0;
  private probeFrames = 0;
  private probeRanges: Record<string, {min: number; max: number}> = {};

  private captureDemoProbe(timestamp: number): void {
    if (new URLSearchParams(location.search).get('probes') !== '1') return;
    if (!this.probeStarted) this.probeStarted = timestamp;
    this.probeFrames++;
    const core = this.model.getModel();
    const values: Record<string, unknown> = {};
    for (const name of [
      'ParamMouthOpenY', 'ParamEyeLOpen', 'ParamEyeROpen', 'ParamBreath',
      'EyeSmile', 'MouthSmile_L', 'MouthSmile_R', 'ParamBrowLY', 'ParamBrowRY',
      'AngleX', 'AngleY', 'AngleZ', 'PositionX', 'PositionY', 'PositionZ',
      'ParamAngleX', 'ParamAngleY', 'ParamAngleZ', 'ParamBodyAngleX', 'Param_Angle_Rotation89'
    ]) {
      const index = core.getParameterIndex(CubismFramework.getIdManager().getId(name));
      const value = core.getParameterValueByIndex(index);
      const range = this.probeRanges[name] ?? {min: value, max: value};
      range.min = Math.min(range.min, value);
      range.max = Math.max(range.max, value);
      this.probeRanges[name] = range;
      values[name] = {value, ...range,
        allowedMin: core.getParameterMinimumValue(index),
        allowedMax: core.getParameterMaximumValue(index)};
    }
    if (this.probeFrames % 6 !== 0) return;
    const memory = (performance as Performance & {memory?: {usedJSHeapSize: number}}).memory;
    this.canvas.dataset.live2dProbe = JSON.stringify({
      seconds: (timestamp - this.probeStarted) / 1000,
      fps: (this.probeFrames - 1) * 1000 / (timestamp - this.probeStarted),
      jsHeapBytes: memory?.usedJSHeapSize ?? null,
      alpha: this.gl.getContextAttributes()?.alpha,
      parameters: values
    });
  }

