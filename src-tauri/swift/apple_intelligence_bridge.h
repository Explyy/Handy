#ifndef apple_intelligence_bridge_h
#define apple_intelligence_bridge_h

// C-compatible function declarations for Swift bridge

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    char* response;
    int success; // 0 for failure, 1 for success
    char* error_message; // Only valid when success = 0
} AppleLLMResponse;

typedef struct {
    char* transcription;
    int success; // 0 for failure, 1 for success
    char* error_message; // Only valid when success = 0
} AppleSpeechResponse;

// Check if Apple Intelligence is available on the device
int is_apple_intelligence_available(void);

// Process text using Apple's on-device LLM with separate system prompt and user content
AppleLLMResponse* process_text_with_system_prompt_apple(const char* system_prompt, const char* user_content, int max_tokens);

// Free memory allocated by the Apple LLM response
void free_apple_llm_response(AppleLLMResponse* response);

// Check whether Apple's on-device speech model supports a locale.
int is_apple_speech_available(const char* locale_identifier);

// Transcribe a local audio file with Apple's on-device SpeechTranscriber.
AppleSpeechResponse* transcribe_audio_file_with_apple(const char* audio_path, const char* locale_identifier);

// Free memory allocated by the Apple Speech response.
void free_apple_speech_response(AppleSpeechResponse* response);

#ifdef __cplusplus
}
#endif

#endif /* apple_intelligence_bridge_h */
