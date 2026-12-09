#pragma once

#include <functional>
#include <string>

namespace autoagent::ios {

class VoiceAndAudioEngine {
public:
    static VoiceAndAudioEngine& Instance();

    // Keeps the app active in background while executing cross-app UI tasks without pausing user music
    void StartBackgroundKeepAlive();
    void StopBackgroundKeepAlive();

    // Vietnamese TTS (vi-VN)
    void SpeakVietnamese(const std::string& utf8Text);
    void StopSpeaking();
    bool IsSpeaking() const;

    // Live Vietnamese Speech Recognition (vi-VN) with automatic silence end-of-utterance detection
    void StartListeningVietnamese(
        std::function<void(const std::string& partialText)> onPartial,
        std::function<void(const std::string& finalText)> onFinal,
        std::function<void(const std::string& errText)> onError);
    void StopListening(bool emitFinalIfPresent = false);
    bool IsListening() const;

private:
    VoiceAndAudioEngine();
};

} // namespace autoagent::ios
