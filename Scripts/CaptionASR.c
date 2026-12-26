// NeMo Speech 0.3.1 streaming C ABI. Private stdin/stdout only. One response per packet.
#include <nemo_speech/asr.h>
#include <stdio.h>
#include <string.h>

#define CHECK(call) do { if ((call) != 0) return 1; } while (0)

int main(int argc, char **argv) {
    if (argc != 3 || (strcmp(argv[2], "en-US") && strcmp(argv[2], "zh-CN"))) return 2;
    nemo_speech_asr_model_config model = { .size = sizeof model, .path = argv[1] };
    nemo_speech_asr_backend_config backend = { .size = sizeof backend };
    nemo_speech_asr_recognizer_config config = { .size = sizeof config, .model = &model, .backend = &backend };
    nemo_speech_asr_recognizer *recognizer = NULL;
    CHECK(nemo_speech_asr_create(&config, &recognizer));
    nemo_speech_asr_recognition_options options = nemo_speech_asr_recognition_options_default();
    options.language_code = argv[2];
    options.interim_results = true;
    options.enable_automatic_punctuation = true;
    nemo_speech_asr_stream *stream = NULL;
    setlinebuf(stdout);
    puts("ready");
    uint32_t rate;
    while (fread(&rate, sizeof rate, 1, stdin) == 1) {
        if (rate) {
            // Native mono float32, 20 ms. NeMo resamples the stream internally to 16 kHz.
            float samples[1920];
            if (rate < 8000 || rate > 96000 || rate % 50) return 2;
            if (fread(samples, sizeof(float), rate / 50, stdin) != rate / 50) return 2;
            if (!stream) CHECK(nemo_speech_asr_streaming_recognize(recognizer, &options, &stream));
            CHECK(nemo_speech_asr_stream_push_f32(stream, samples, rate / 50, rate));
        } else if (stream) {
            CHECK(nemo_speech_asr_stream_finish(stream));
        }
        while (stream) {
            nemo_speech_asr_result *result = NULL;
            CHECK(nemo_speech_asr_stream_next(stream, &result));
            if (!result) break;
            const char *s = nemo_speech_asr_result_transcript(result, 0);
            putchar(nemo_speech_asr_result_is_final(result) ? 'F' : 'I');
            for (; s && *s; ++s) putchar(*s == '\n' || *s == '\r' ? ' ' : *s);
            putchar('\n');
            nemo_speech_asr_result_destroy(result);
        }
        if (!rate && stream) {
            nemo_speech_asr_stream_close(stream);
            stream = NULL;
        }
        putchar('\n');
    }
    if (stream) nemo_speech_asr_stream_close(stream);
    nemo_speech_asr_destroy(recognizer);
    return 0;
}
