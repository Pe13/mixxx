#import <AVFAudio/AVFAudio.h>
#import <AudioToolbox/AudioToolbox.h>
#include <CoreAudioTypes/CoreAudioTypes.h>

#include <QtGlobal>
#include <algorithm>

#include "effects/backends/audiounit/audiouniteffectprocessor.h"
#include "engine/effects/engineeffectparameter.h"
#include "engine/engine.h"
#include "util/assert.h"
#include "util/defs.h"
#include "util/fpclassify.h"
#include "util/sample.h"

AudioUnitEffectGroupState::AudioUnitEffectGroupState(
        const mixxx::EngineParameters& engineParameters,
        AVAudioUnitComponent* _Nullable component)
        : m_pManager(AudioUnitManager::create(component,
                  AudioUnitInstantiationType::AsyncOutOfProcess,
                  engineParameters.sampleRate())),
          m_timestamp{},
          m_inputBuffers{mixxx::SampleBuffer(kMaxEngineFrames),
                  mixxx::SampleBuffer(kMaxEngineFrames)},
          m_outputBuffers{mixxx::SampleBuffer(kMaxEngineFrames),
                  mixxx::SampleBuffer(kMaxEngineFrames)} {
    m_timestamp.mFlags = kAudioTimeStampSampleTimeValid;
}

// static
OSStatus AudioUnitEffectGroupState::renderCallbackUntyped(
        void* _Nonnull rawThis,
        AudioUnitRenderActionFlags* _Nonnull,
        const AudioTimeStamp* _Nonnull,
        UInt32,
        UInt32 inNumFrames,
        AudioBufferList* _Nonnull ioData) {
    return static_cast<AudioUnitEffectGroupState*>(rawThis)->renderCallback(
            inNumFrames, ioData);
}

OSStatus AudioUnitEffectGroupState::renderCallback(
        UInt32 inNumFrames, AudioBufferList* ioData) {
    if (ioData->mNumberBuffers != kNumChannels ||
            inNumFrames > kMaxEngineFrames) {
        return kAudioUnitErr_FormatNotSupported;
    }
    for (UInt32 i = 0; i < kNumChannels; i++) {
        ioData->mBuffers[i].mData = m_inputBuffers[i].data();
        ioData->mBuffers[i].mDataByteSize = inNumFrames * sizeof(CSAMPLE);
    }
    return noErr;
}

bool AudioUnitEffectGroupState::process(
        const QList<EngineEffectParameterPointer>& parameters,
        const mixxx::EngineParameters& engineParameters,
        const CSAMPLE* _Nonnull pInput,
        CSAMPLE* _Nonnull pOutput) {
    VERIFY_OR_DEBUG_ASSERT(engineParameters.channelCount() == kNumChannels) {
        return false;
    }

    // Also fails as long as the Audio Unit is not instantiated yet
    if (!m_pManager->syncSampleRate(engineParameters.sampleRate())) {
        return false;
    }
    AudioUnit _Nonnull audioUnit = m_pManager->getAudioUnit();

    syncParameters(audioUnit, parameters);

    // Find the max number of frames per buffer that the Audio Unit can handle.
    //
    // For documentation on this property, see
    // https://developer.apple.com/documentation/audiotoolbox/kaudiounitproperty_maximumframesperslice
    //
    // TODO: Should we cache this?
    UInt32 maxFramesPerChunk = 0;
    UInt32 maxFramesPerChunkSize = sizeof(UInt32);
    OSStatus maxFramesStatus = AudioUnitGetProperty(audioUnit,
            kAudioUnitProperty_MaximumFramesPerSlice,
            kAudioUnitScope_Global,
            0,
            &maxFramesPerChunk,
            &maxFramesPerChunkSize);
    if (maxFramesStatus != noErr || maxFramesPerChunk == 0) {
        qWarning() << "Fetching the maximum frames per slice for Audio Unit "
                      "failed with status"
                   << maxFramesStatus;
        return false;
    }
    maxFramesPerChunk = std::min<UInt32>(maxFramesPerChunk, kMaxEngineFrames);

    // Set the render callback
    AURenderCallbackStruct callback;
    callback.inputProc = AudioUnitEffectGroupState::renderCallbackUntyped;
    callback.inputProcRefCon = this;

    OSStatus setCallbackStatus = AudioUnitSetProperty(audioUnit,
            kAudioUnitProperty_SetRenderCallback,
            kAudioUnitScope_Input,
            0,
            &callback,
            sizeof(AURenderCallbackStruct));
    if (setCallbackStatus != noErr) {
        qWarning() << "Setting Audio Unit render callback failed with status"
                   << setCallbackStatus;
        return false;
    }

    const UInt32 totalFrames = engineParameters.framesPerBuffer();

    // Process the buffer in chunks
    for (UInt32 offset = 0; offset < totalFrames; offset += maxFramesPerChunk) {
        const UInt32 chunkFrames =
                std::min(totalFrames - offset, maxFramesPerChunk);

        SampleUtil::deinterleaveBuffer(m_inputBuffers[0].data(),
                m_inputBuffers[1].data(),
                pInput + offset * kNumChannels,
                chunkFrames);

        StereoBufferList outputBuffers;
        outputBuffers.mNumberBuffers = kNumChannels;
        for (UInt32 i = 0; i < kNumChannels; i++) {
            outputBuffers.mBuffers[i].mNumberChannels = 1;
            outputBuffers.mBuffers[i].mDataByteSize =
                    chunkFrames * sizeof(CSAMPLE);
            outputBuffers.mBuffers[i].mData = m_outputBuffers[i].data();
        }

        // Apply the actual effect to the sample.
        AudioUnitRenderActionFlags flags = 0;
        OSStatus renderStatus = AudioUnitRender(audioUnit,
                &flags,
                &m_timestamp,
                0,
                chunkFrames,
                reinterpret_cast<AudioBufferList*>(&outputBuffers));

        // Increment the timestamp
        m_timestamp.mSampleTime += chunkFrames;

        if (renderStatus != noErr) {
            qWarning() << "Rendering Audio Unit failed with status"
                       << renderStatus;
            return false;
        }

        // The Audio Unit may have replaced the buffers with its own
        SampleUtil::interleaveBuffer(pOutput + offset * kNumChannels,
                static_cast<const CSAMPLE*>(outputBuffers.mBuffers[0].mData),
                static_cast<const CSAMPLE*>(outputBuffers.mBuffers[1].mData),
                chunkFrames);
    }
    return true;
}

void AudioUnitEffectGroupState::syncParameters(AudioUnit _Nonnull audioUnit,
        const QList<EngineEffectParameterPointer>& parameters) {
    m_lastValues.reserve(parameters.size());

    int i = 0;
    for (const auto& parameter : parameters) {
        if (m_lastValues.size() <= i) {
            static_assert(sizeof(AudioUnitParameterValue) == sizeof(float));
            m_lastValues.push_back(util_float_nan());
        }
        DEBUG_ASSERT(m_lastValues.size() >= i);

        AudioUnitParameterID id = parameter->id().toInt();
        auto value = static_cast<AudioUnitParameterValue>(parameter->value());

        // Update parameter iff changed since the last sync
        if (m_lastValues[i] != value) {
            m_lastValues[i] = value;

            OSStatus status = AudioUnitSetParameter(
                    audioUnit, id, kAudioUnitScope_Global, 0, value, 0);
            if (status != noErr) {
                qWarning()
                        << "Could not set Audio Unit parameter" << id << ":"
                        << status
                        << "(Check https://www.osstatus.com for a description)";
            }
        }

        i++;
    }
}

AudioUnitEffectProcessor::AudioUnitEffectProcessor(
        AVAudioUnitComponent* _Nullable component)
        : m_component(component) {
}

void AudioUnitEffectProcessor::loadEngineEffectParameters(
        const QMap<QString, EngineEffectParameterPointer>& parameters) {
    m_parameters = parameters.values();
}

AudioUnitEffectGroupState* _Nonnull AudioUnitEffectProcessor::
        createSpecificState(const mixxx::EngineParameters& engineParameters) {
    return new AudioUnitEffectGroupState(engineParameters, m_component);
}

void AudioUnitEffectProcessor::processChannel(
        AudioUnitEffectGroupState* _Nonnull channelState,
        const CSAMPLE* _Nonnull pInput,
        CSAMPLE* _Nonnull pOutput,
        const mixxx::EngineParameters& engineParameters,
        const EffectEnableState,
        const GroupFeatureState&) {
    if (!channelState->process(
                m_parameters, engineParameters, pInput, pOutput)) {
        SampleUtil::copy(pOutput, pInput, engineParameters.samplesPerBuffer());
    }
}
