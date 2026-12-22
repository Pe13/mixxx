#pragma once

#import <AVFAudio/AVFAudio.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudioTypes/CoreAudioTypes.h>

#include <QList>
#include <array>

#include "effects/backends/audiounit/audiounitmanager.h"
#include "effects/backends/effectprocessor.h"
#include "engine/engine.h"
#include "util/samplebuffer.h"

/// Holds an own instance of the Audio Unit, since that has internal state, e.g.
/// the tail of a reverb, that must not be shared between channels.
class AudioUnitEffectGroupState final : public EffectState {
  public:
    AudioUnitEffectGroupState(const mixxx::EngineParameters& engineParameters,
            AVAudioUnitComponent* _Nullable component = nil);

    /// Renders the effect. Returns false if that failed, the contents of the
    /// output buffer are undefined then.
    bool process(const QList<EngineEffectParameterPointer>& parameters,
            const mixxx::EngineParameters& engineParameters,
            const CSAMPLE* _Nonnull pInput,
            CSAMPLE* _Nonnull pOutput);

  private:
    static constexpr UInt32 kNumChannels = 2;

    /// An `AudioBufferList` with space for all channels
    struct StereoBufferList {
        UInt32 mNumberBuffers;
        AudioBuffer mBuffers[kNumChannels];
    };

    AudioUnitManagerPointer m_pManager;
    QList<AudioUnitParameterValue> m_lastValues;

    AudioTimeStamp m_timestamp;
    std::array<mixxx::SampleBuffer, kNumChannels> m_inputBuffers;
    std::array<mixxx::SampleBuffer, kNumChannels> m_outputBuffers;

    void syncParameters(AudioUnit _Nonnull audioUnit,
            const QList<EngineEffectParameterPointer>& parameters);

    static OSStatus renderCallbackUntyped(void* _Nonnull rawThis,
            AudioUnitRenderActionFlags* _Nonnull inActionFlags,
            const AudioTimeStamp* _Nonnull inTimeStamp,
            UInt32 inBusNumber,
            UInt32 inNumFrames,
            AudioBufferList* _Nonnull ioData);
    OSStatus renderCallback(UInt32 inNumFrames, AudioBufferList* _Nonnull ioData);
};

class AudioUnitEffectProcessor final : public EffectProcessorImpl<AudioUnitEffectGroupState> {
  public:
    AudioUnitEffectProcessor(AVAudioUnitComponent* _Nullable component = nil);

    void loadEngineEffectParameters(
            const QMap<QString, EngineEffectParameterPointer>& parameters)
            override;

    void processChannel(AudioUnitEffectGroupState* _Nonnull channelState,
            const CSAMPLE* _Nonnull pInput,
            CSAMPLE* _Nonnull pOutput,
            const mixxx::EngineParameters& engineParameters,
            const EffectEnableState enableState,
            const GroupFeatureState& groupFeatures) override;

  private:
    AudioUnitEffectGroupState* _Nonnull createSpecificState(
            const mixxx::EngineParameters& engineParameters) override;

    AVAudioUnitComponent* _Nullable m_component;
    QList<EngineEffectParameterPointer> m_parameters;
};
