#import "ios/VoiceAndAudioEngine.hpp"
#import "core/AgentProtocol.hpp"

#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>
#import <Speech/Speech.h>

#include <cstdint>
#include <cstring>

namespace {

NSData* BuildSilentOneSecondWavData() {
    constexpr uint32_t sampleRate = 8000;
    constexpr uint16_t numChannels = 1;
    constexpr uint16_t bitsPerSample = 16;
    constexpr uint32_t numSamples = sampleRate;
    constexpr uint32_t dataBytes = numSamples * numChannels * (bitsPerSample / 8);
    constexpr uint32_t riffChunkSize = 36 + dataBytes;
    constexpr uint32_t byteRate = sampleRate * numChannels * (bitsPerSample / 8);
    constexpr uint16_t blockAlign = numChannels * (bitsPerSample / 8);

    NSMutableData* wav = [NSMutableData dataWithLength:(44 + dataBytes)];
    uint8_t* p = static_cast<uint8_t*>(wav.mutableBytes);
    std::memset(p, 0, 44 + dataBytes);

    std::memcpy(p + 0, "RIFF", 4);
    std::memcpy(p + 4, &riffChunkSize, 4);
    std::memcpy(p + 8, "WAVE", 4);
    std::memcpy(p + 12, "fmt ", 4);
    uint32_t fmtSize = 16;
    uint16_t audioFormat = 1; // PCM
    std::memcpy(p + 16, &fmtSize, 4);
    std::memcpy(p + 20, &audioFormat, 2);
    std::memcpy(p + 22, &numChannels, 2);
    std::memcpy(p + 24, &sampleRate, 4);
    std::memcpy(p + 28, &byteRate, 4);
    std::memcpy(p + 32, &blockAlign, 2);
    std::memcpy(p + 34, &bitsPerSample, 2);
    std::memcpy(p + 36, "data", 4);
    std::memcpy(p + 40, &dataBytes, 4);
    return wav;
}

} // namespace

@interface AgyVoiceControllerObjC : NSObject
@property (nonatomic, strong) AVAudioPlayer* keepAlivePlayer;
@property (nonatomic, strong) AVSpeechSynthesizer* synthesizer;
@property (nonatomic, strong) SFSpeechRecognizer* speechRecognizer;
@property (nonatomic, strong) AVAudioEngine* audioEngine;
@property (nonatomic, strong) SFSpeechAudioBufferRecognitionRequest* recognitionRequest;
@property (nonatomic, strong) SFSpeechRecognitionTask* recognitionTask;
@property (nonatomic, strong) NSTimer* silenceTimer;
@property (nonatomic, copy) NSString* latestTranscript;
@property (nonatomic, assign) BOOL listening;
@property (nonatomic, assign) BOOL finalizedOnce;
@end

@implementation AgyVoiceControllerObjC {
    std::function<void(const std::string&)> _onPartial;
    std::function<void(const std::string&)> _onFinal;
    std::function<void(const std::string&)> _onError;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _synthesizer = [[AVSpeechSynthesizer alloc] init];
        _speechRecognizer = [[SFSpeechRecognizer alloc] initWithLocale:[NSLocale localeWithLocaleIdentifier:@"vi-VN"]];
        _audioEngine = [[AVAudioEngine alloc] init];
        _listening = NO;
        _finalizedOnce = NO;
    }
    return self;
}

- (void)configureAudioSessionForPlayAndRecord {
    AVAudioSession* session = [AVAudioSession sharedInstance];
    AVAudioSessionCategoryOptions opts = AVAudioSessionCategoryOptionMixWithOthers |
                                         AVAudioSessionCategoryOptionDefaultToSpeaker |
                                         AVAudioSessionCategoryOptionAllowBluetooth |
                                         AVAudioSessionCategoryOptionAllowBluetoothA2DP;
    [session setCategory:AVAudioSessionCategoryPlayAndRecord
                    mode:AVAudioSessionModeDefault
                 options:opts
                   error:nil];
    [session setActive:YES error:nil];
}

- (void)startKeepAlive {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self configureAudioSessionForPlayAndRecord];
        if (self.keepAlivePlayer == nil) {
            NSData* wav = BuildSilentOneSecondWavData();
            self.keepAlivePlayer = [[AVAudioPlayer alloc] initWithData:wav error:nil];
            self.keepAlivePlayer.numberOfLoops = -1;
            self.keepAlivePlayer.volume = 0.0f;
            [self.keepAlivePlayer prepareToPlay];
        }
        if (!self.keepAlivePlayer.isPlaying) {
            [self.keepAlivePlayer play];
        }
    });
}

- (void)stopKeepAlive {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.keepAlivePlayer != nil && self.keepAlivePlayer.isPlaying && !self.listening) {
            [self.keepAlivePlayer stop];
        }
    });
}

- (void)speakText:(NSString*)text {
    if (text == nil || text.length == 0) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.synthesizer.isSpeaking) {
            [self.synthesizer stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
        }
        [self configureAudioSessionForPlayAndRecord];
        AVSpeechUtterance* utt = [AVSpeechUtterance speechUtteranceWithString:text];
        AVSpeechSynthesisVoice* viVoice = [AVSpeechSynthesisVoice voiceWithLanguage:@"vi-VN"];
        if (viVoice != nil) {
            utt.voice = viVoice;
        }
        utt.rate = 0.51f;
        utt.pitchMultiplier = 1.0f;
        utt.volume = 1.0f;
        [self.synthesizer speakUtterance:utt];
    });
}

- (void)stopSpeaking {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.synthesizer.isSpeaking) {
            [self.synthesizer stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
        }
    });
}

- (void)startListeningWithPartial:(std::function<void(const std::string&)>)onPartial
                            final:(std::function<void(const std::string&)>)onFinal
                            error:(std::function<void(const std::string&)>)onError {
    _onPartial = std::move(onPartial);
    _onFinal = std::move(onFinal);
    _onError = std::move(onError);

    [SFSpeechRecognizer requestAuthorization:^(SFSpeechRecognizerAuthorizationStatus status) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (status != SFSpeechRecognizerAuthorizationStatusAuthorized) {
                if (self->_onError) {
                    self->_onError("Chưa cấp quyền Nhận dạng giọng nói trong Cài đặt iOS");
                }
                return;
            }
            [[AVAudioSession sharedInstance] requestRecordPermission:^(BOOL granted) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (!granted) {
                        if (self->_onError) {
                            self->_onError("Chưa cấp quyền Microphone cho ứng dụng");
                        }
                        return;
                    }
                    [self beginAudioEngineRecognitionOnMain];
                });
            }];
        });
    }];
}

- (void)beginAudioEngineRecognitionOnMain {
    [self stopListeningEmitFinal:NO];
    [self stopSpeaking];
    [self configureAudioSessionForPlayAndRecord];

    if (self.speechRecognizer == nil || !self.speechRecognizer.isAvailable) {
        if (_onError) _onError("Bộ nhận diện giọng nói Tiếng Việt hiện không khả dụng");
        return;
    }

    self.latestTranscript = @"";
    self.finalizedOnce = NO;
    self.recognitionRequest = [[SFSpeechAudioBufferRecognitionRequest alloc] init];
    self.recognitionRequest.shouldReportPartialResults = YES;

    AVAudioInputNode* inputNode = self.audioEngine.inputNode;
    if (inputNode == nil) {
        if (_onError) _onError("Không tìm thấy đầu vào Microphone");
        return;
    }

    [inputNode removeTapOnBus:0];
    AVAudioFormat* recordingFormat = [inputNode outputFormatForBus:0];
    __weak __typeof__(self) weakSelf = self;
    [inputNode installTapOnBus:0 bufferSize:1024 format:recordingFormat block:^(AVAudioPCMBuffer* buffer, __unused AVAudioTime* when) {
        __strong __typeof__(weakSelf) strongSelf = weakSelf;
        if (strongSelf && strongSelf.recognitionRequest) {
            [strongSelf.recognitionRequest appendAudioPCMBuffer:buffer];
        }
    }];

    [self.audioEngine prepare];
    NSError* startErr = nil;
    if (![self.audioEngine startAndReturnError:&startErr]) {
        [inputNode removeTapOnBus:0];
        if (_onError) {
            const char* d = startErr ? [[startErr localizedDescription] UTF8String] : nullptr;
            _onError(d ? std::string(d) : "Không thể khởi động AVAudioEngine");
        }
        return;
    }

    self.listening = YES;
    self.recognitionTask = [self.speechRecognizer recognitionTaskWithRequest:self.recognitionRequest
                                                               resultHandler:^(SFSpeechRecognitionResult* result, NSError* error) {
        __strong __typeof__(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (result != nil) {
                NSString* text = result.bestTranscription.formattedString ?: @"";
                strongSelf.latestTranscript = text;
                if (strongSelf->_onPartial && text.length > 0) {
                    strongSelf->_onPartial(std::string([text UTF8String]));
                }
                [strongSelf resetSilenceFinalizeTimer];
                if (result.isFinal) {
                    [strongSelf stopListeningEmitFinal:YES];
                    return;
                }
            }
            if (error != nil && strongSelf.listening) {
                [strongSelf stopListeningEmitFinal:(strongSelf.latestTranscript.length > 0)];
            }
        });
    }];
}

- (void)resetSilenceFinalizeTimer {
    [self.silenceTimer invalidate];
    self.silenceTimer = [NSTimer scheduledTimerWithTimeInterval:1.65
                                                         target:self
                                                       selector:@selector(onSilenceTimeout)
                                                       userInfo:nil
                                                        repeats:NO];
}

- (void)onSilenceTimeout {
    if (self.listening && self.latestTranscript.length > 0) {
        [self stopListeningEmitFinal:YES];
    }
}

- (void)stopListeningEmitFinal:(BOOL)emitFinal {
    [self.silenceTimer invalidate];
    self.silenceTimer = nil;

    if (self.audioEngine.isRunning) {
        [self.audioEngine stop];
        [self.audioEngine.inputNode removeTapOnBus:0];
    }
    if (self.recognitionRequest != nil) {
        [self.recognitionRequest endAudio];
        self.recognitionRequest = nil;
    }
    if (self.recognitionTask != nil) {
        [self.recognitionTask cancel];
        self.recognitionTask = nil;
    }

    BOOL wasListening = self.listening;
    self.listening = NO;

    if (emitFinal && wasListening && !self.finalizedOnce && self.latestTranscript.length > 0) {
        self.finalizedOnce = YES;
        NSString* finalCopy = [self.latestTranscript copy];
        if (_onFinal) {
            _onFinal(std::string([finalCopy UTF8String]));
        }
    }
}

@end

namespace autoagent::ios {

namespace {
AgyVoiceControllerObjC* SharedObjC() {
    static AgyVoiceControllerObjC* ctrl = [[AgyVoiceControllerObjC alloc] init];
    return ctrl;
}
} // namespace

VoiceAndAudioEngine::VoiceAndAudioEngine() = default;

VoiceAndAudioEngine& VoiceAndAudioEngine::Instance() {
    static VoiceAndAudioEngine inst;
    return inst;
}

void VoiceAndAudioEngine::StartBackgroundKeepAlive() {
    [SharedObjC() startKeepAlive];
}

void VoiceAndAudioEngine::StopBackgroundKeepAlive() {
    [SharedObjC() stopKeepAlive];
}

void VoiceAndAudioEngine::SpeakVietnamese(const std::string& utf8Text) {
    std::string clean = core::StripMarkdownForSpeech(utf8Text);
    if (clean.empty()) return;
    if (clean.size() > 900) {
        clean = clean.substr(0, 900);
    }
    NSString* ns = [NSString stringWithUTF8String:clean.c_str()];
    [SharedObjC() speakText:ns];
}

void VoiceAndAudioEngine::StopSpeaking() {
    [SharedObjC() stopSpeaking];
}

bool VoiceAndAudioEngine::IsSpeaking() const {
    return SharedObjC().synthesizer.isSpeaking;
}

void VoiceAndAudioEngine::StartListeningVietnamese(
    std::function<void(const std::string& partialText)> onPartial,
    std::function<void(const std::string& finalText)> onFinal,
    std::function<void(const std::string& errText)> onError) {
    [SharedObjC() startListeningWithPartial:std::move(onPartial)
                                      final:std::move(onFinal)
                                      error:std::move(onError)];
}

void VoiceAndAudioEngine::StopListening(bool emitFinalIfPresent) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [SharedObjC() stopListeningEmitFinal:(emitFinalIfPresent ? YES : NO)];
    });
}

bool VoiceAndAudioEngine::IsListening() const {
    return SharedObjC().listening;
}

} // namespace autoagent::ios
