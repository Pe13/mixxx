#import <AVFAudio/AVFAudio.h>
#import <AudioToolbox/AudioToolbox.h>
#import <dispatch/dispatch.h>

#include <QString>

#include "effects/backends/audiounit/audiounitmanager.h"
#include "util/assert.h"
#include "util/defs.h"

AudioUnitManager::AudioUnitManager(AVAudioUnitComponent* _Nullable component,
        std::optional<mixxx::audio::SampleRate> sampleRate)
        : m_name(component != nil ? QString::fromNSString([component name])
                                  : "Unknown"),
          m_isInstantiated(false),
          m_instantiationGroup(dispatch_group_create()),
          m_audioUnit(nil),
          m_sampleRate(sampleRate),
          m_isInitialized(false) {
}

AudioUnitManagerPointer AudioUnitManager::create(
        AVAudioUnitComponent* _Nullable component,
        AudioUnitInstantiationType instantiationType,
        std::optional<mixxx::audio::SampleRate> sampleRate) {
    AudioUnitManagerPointer pManager = QSharedPointer<AudioUnitManager>(
            new AudioUnitManager(component, sampleRate));

    // NOTE: The component can be null if the lookup failed in
    // `AudioUnitBackend::createProcessor`, in which case the effect simply acts
    // as an identity function on the audio. Same applies when
    // `AudioUnitManager` is default-initialized.
    if (component) {
        switch (instantiationType) {
        case Sync:
            instantiateAudioUnitSync(pManager, component);
            break;
        case AsyncInProcess:
        case AsyncOutOfProcess:
            instantiateAudioUnitAsync(
                    pManager, component, instantiationType == AsyncInProcess);
            break;
        }
    }

    return pManager;
}

AudioUnitManager::~AudioUnitManager() {
    if (m_isInstantiated.load()) {
        qDebug() << "Uninitializing and disposing of Audio Unit" << m_name;
        AudioUnitUninitialize(m_audioUnit);
        AudioComponentInstanceDispose(m_audioUnit);
    }
}

AudioUnit _Nullable AudioUnitManager::getAudioUnit() const {
    // We need to load this atomic flag to ensure that we don't get a partial
    // read of the audio unit pointer (probably extremely uncommon, but not
    // impossible: https://belkadan.com/blog/2023/10/Implicity-Atomic)
    if (!m_isInstantiated.load()) {
        return nil;
    }
    return m_audioUnit;
}

bool AudioUnitManager::waitForAudioUnit(int timeoutMs) const {
    bool success =
            dispatch_group_wait(m_instantiationGroup,
                    dispatch_time(DISPATCH_TIME_NOW, timeoutMs * 1000000)) == 0;
    DEBUG_ASSERT(!success || m_isInstantiated.load());
    return success;
}

void AudioUnitManager::instantiateAudioUnitAsync(
        AudioUnitManagerPointer pManager,
        AVAudioUnitComponent* _Nonnull component,
        bool inProcess) {
    auto options = kAudioComponentInstantiation_LoadOutOfProcess;

    if (inProcess) {
#ifdef Q_OS_IOS
        qWarning() << "In-process Audio Unit instantiation is unavailable on "
                      "iOS, using out-of-process instantiation instead";
#else
        options = kAudioComponentInstantiation_LoadInProcess;
#endif
    }

    // Instantiate the audio unit asynchronously.
    qDebug() << "Instantiating Audio Unit" << pManager->m_name
             << "asynchronously";

    dispatch_group_enter(pManager->m_instantiationGroup);

    // TODO: Fix the weird formatting of blocks
    // clang-format off
    AudioComponentInstantiate(component.audioComponent, options, ^(AudioUnit _Nullable audioUnit, OSStatus error) {
        if (error != noErr) {
            qWarning() << "Could not instantiate Audio Unit"
                       << pManager->m_name << ":" << error
                       << "(Check https://www.osstatus.com for a description)";
            dispatch_group_leave(pManager->m_instantiationGroup);
            return;
        }

        pManager->initializeWith(audioUnit);
        dispatch_group_leave(pManager->m_instantiationGroup);
    });
    // clang-format on
}

void AudioUnitManager::instantiateAudioUnitSync(
        AudioUnitManagerPointer pManager,
        AVAudioUnitComponent* _Nonnull component) {
    AudioUnit _Nullable audioUnit = nil;
    OSStatus error =
            AudioComponentInstanceNew(component.audioComponent, &audioUnit);
    if (error != noErr) {
        qWarning() << "Audio Unit" << pManager->m_name
                   << "could not be instantiated:" << error
                   << "(Check https://www.osstatus.com for a description)";
    }

    pManager->initializeWith(audioUnit);
}

void AudioUnitManager::initializeWith(AudioUnit _Nullable audioUnit) {
    VERIFY_OR_DEBUG_ASSERT(audioUnit != nil) {
        qWarning() << "Instantiated Audio Unit" << m_name
                   << " is null, despite not erroring on initialization, "
                      "something's wrong";
        return;
    }

    VERIFY_OR_DEBUG_ASSERT(!m_isInstantiated.load()) {
        qWarning() << "Audio Unit" << m_name
                   << "cannot be initialized after already having been "
                      "instantiated";
        return;
    }

    if (!setFormatAndInitialize(audioUnit)) {
        return;
    }

    m_audioUnit = audioUnit;
    m_isInstantiated.store(true);
}

bool AudioUnitManager::syncSampleRate(mixxx::audio::SampleRate sampleRate) {
    AudioUnit _Nullable audioUnit = getAudioUnit();
    if (!audioUnit) {
        return false;
    }
    if (m_sampleRate != sampleRate) {
        m_sampleRate = sampleRate;
        AudioUnitUninitialize(audioUnit);
        setFormatAndInitialize(audioUnit);
    }
    return m_isInitialized;
}

bool AudioUnitManager::setFormatAndInitialize(AudioUnit _Nonnull audioUnit) {
    m_isInitialized = false;

    // Both properties are read-only while an audio unit is initialized
    if (m_sampleRate) {
        // Audio units generally don't support interleaved samples
        constexpr UInt32 kSampleSize = sizeof(Float32);
        AudioStreamBasicDescription format{};
        format.mSampleRate = m_sampleRate->toDouble();
        format.mFormatID = kAudioFormatLinearPCM;
        format.mFormatFlags = static_cast<AudioFormatFlags>(
                                      kAudioFormatFlagsNativeFloatPacked) |
                static_cast<AudioFormatFlags>(kAudioFormatFlagIsNonInterleaved);
        format.mBytesPerPacket = kSampleSize;
        format.mFramesPerPacket = 1;
        format.mBytesPerFrame = kSampleSize;
        format.mChannelsPerFrame = 2;
        format.mBitsPerChannel = 8 * kSampleSize;

        for (auto scope : {kAudioUnitScope_Input, kAudioUnitScope_Output}) {
            OSStatus status = AudioUnitSetProperty(audioUnit,
                    kAudioUnitProperty_StreamFormat,
                    scope,
                    0,
                    &format,
                    sizeof(format));
            if (status != noErr) {
                qWarning()
                        << "Could not set the stream format of Audio Unit"
                        << m_name << "to stereo at" << *m_sampleRate << ":"
                        << status
                        << "(Check https://www.osstatus.com for a description)";
                return false;
            }
        }

        const UInt32 maxFrames = kMaxEngineFrames;
        OSStatus status = AudioUnitSetProperty(audioUnit,
                kAudioUnitProperty_MaximumFramesPerSlice,
                kAudioUnitScope_Global,
                0,
                &maxFrames,
                sizeof(maxFrames));
        if (status != noErr) {
            // Not fatal, the buffers are rendered in chunks then
            qWarning() << "Could not set the maximum frames per slice of Audio "
                          "Unit"
                       << m_name << ":" << status;
        }
    }

    OSStatus initError = AudioUnitInitialize(audioUnit);
    if (initError != noErr) {
        qWarning() << "Audio Unit" << m_name
                   << "failed to initialize, i.e. allocate render resources:"
                   << initError
                   << "(Check https://www.osstatus.com for a description)";
        return false;
    }

    m_isInitialized = true;
    return true;
}
