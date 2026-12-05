#pragma once

#include <CubismFramework.hpp>
#include <Id/CubismIdManager.hpp>
#include <Model/CubismModel.hpp>

#include <algorithm>
#include <cmath>
#include <map>
#include <string>

class CompanionIdle {
    struct Channel {
        const char* name;
        const char* ids[3];
        float min;
        float max;
        float neutral;
    };
    struct ChannelState { float value; float target; };

#include "companion_idle_channels.inc"

    std::map<std::string, ChannelState> active;

public:
    bool Set(const std::string& parameter, float value) {
        for (const auto& channel : channels) {
            if (parameter != channel.name) continue;
            if (!std::isfinite(value)) return true;
            const float target = std::max(channel.min, std::min(channel.max, value));
            auto state = active.find(parameter);
            if (state != active.end()) state->second.target = target;
            else if (target != channel.neutral) {
                active.emplace(parameter, ChannelState{channel.neutral, target});
            }
            return true;
        }
        return false;
    }

    // Layer on the live motion before evaluating the rig's physics.
    void Update(Live2D::Cubism::Framework::CubismModel* model, float delta) {
        if (active.empty()) return;
        const float blend = 1.0f - std::exp(-std::max(0.0f, std::min(delta, 0.05f)) / 0.16f);
        auto* idManager = Live2D::Cubism::Framework::CubismFramework::GetIdManager();
        for (const auto& channel : channels) {
            auto state = active.find(channel.name);
            if (state == active.end()) continue;
            auto& values = state->second;
            values.value += (values.target - values.value) * blend;
            if (std::abs(values.target - values.value) < 0.001f) {
                values.value = values.target;
                if (values.value == channel.neutral) {
                    active.erase(state);
                    continue;
                }
            }
            for (const auto* name : channel.ids) {
                if (!name) break;
                const auto index = model->GetParameterIndex(idManager->GetId(name));
                if (index < 0 || index >= model->GetParameterCount()) continue;
                if (channel.neutral == 1.0f) {
                    model->MultiplyParameterValue(index, values.value);
                } else {
                    model->AddParameterValue(index, values.value);
                }
            }
        }
    }
};
