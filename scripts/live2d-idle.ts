import { CubismFramework } from '@framework/live2dcubismframework';
import { CubismModel } from '@framework/model/cubismmodel';
import {
  CubismUpdateOrder, ICubismUpdater
} from '@framework/motion/icubismupdater';
import { idleMoodChannels } from './companion_idle_channels';

type ChannelState = { value: number; target: number };

// Keep the ordinary blink, tracking and physics, then blend bounded offsets
// into those same inputs. Idle overrides never enter the motion's saved state.
export class CompanionIdle extends ICubismUpdater {
  private readonly active = new Map<string, ChannelState>();

  constructor() {
    super(CubismUpdateOrder.CubismUpdateOrder_Physics - 1);
  }

  set(parameter: string, value: number): boolean {
    const channel = idleMoodChannels.get(parameter);
    if (!channel) return false;
    if (!Number.isFinite(value)) return true;
    const target = Math.max(channel.min, Math.min(channel.max, value));
    const state = this.active.get(parameter);
    if (state) state.target = target;
    else if (target !== channel.neutral) {
      this.active.set(parameter, { value: channel.neutral, target });
    }
    return true;
  }

  onLateUpdate(model: CubismModel, delta: number): void {
    if (this.active.size === 0) return;
    const blend = 1 - Math.exp(-Math.max(0, Math.min(delta, 0.05)) / 0.16);
    const idManager = CubismFramework.getIdManager();
    for (const [parameter, channel] of idleMoodChannels) {
      const state = this.active.get(parameter);
      if (!state) continue;
      state.value += (state.target - state.value) * blend;
      if (Math.abs(state.target - state.value) < 0.001) {
        state.value = state.target;
        if (state.value === channel.neutral) {
          this.active.delete(parameter);
          continue;
        }
      }
      for (const name of channel.ids) {
        const index = model.getParameterIndex(idManager.getId(name));
        if (index < 0 || index >= model.getParameterCount()) continue;
        if (channel.neutral === 1) model.multiplyParameterValueByIndex(index, state.value);
        else model.addParameterValueByIndex(index, state.value);
      }
    }
  }
}
