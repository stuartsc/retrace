/* Batch recogniser for the public, short-clip evaluation. It takes 16 kHz
 * mono f32le files and never opens a microphone, a speaker or a database. */
#include "whisper.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int decode(struct whisper_context *ctx, struct whisper_full_params params, const char *path) {
    FILE *input = fopen(path, "rb");
    if (!input) return 1;
    float samples[WHISPER_SAMPLE_RATE * 30];
    size_t count = fread(samples, sizeof(float), sizeof(samples) / sizeof(samples[0]), input);
    int invalid = !count || ferror(input) || fgetc(input) != EOF;
    fclose(input);
    if (invalid || whisper_full(ctx, params, samples, (int)count) != 0) return 1;

    for (int i = 0; i < whisper_full_n_segments(ctx); ++i) {
        const char *p = whisper_full_get_segment_text(ctx, i);
        for (; *p; ++p) putchar(*p == '\n' || *p == '\r' ? ' ' : *p);
    }
    putchar('\n');
    return fflush(stdout) != 0;
}

int main(int argc, char **argv) {
    if (argc < 4 || (strcmp(argv[2], "cpu") && strcmp(argv[2], "metal"))) return 2;
    struct whisper_context_params context_params = whisper_context_default_params();
    context_params.use_gpu = strcmp(argv[2], "metal") == 0;
    struct whisper_context *ctx = whisper_init_from_file_with_params(argv[1], context_params);
    if (!ctx) return 1;
    struct whisper_full_params params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY);
    /* Match WhisperCppTranscriptionService's recall-first decoding with a fixed
     * two-thread allowance, an English language hint and no contextual prompt. */
    params.no_context = true;
    params.no_speech_thold = 1.0f;
    params.logprob_thold = -10.0f;
    params.entropy_thold = 8.0f;
    params.temperature_inc = 0.2f;
    params.max_initial_ts = 1.0f;
    params.suppress_blank = true;
    params.suppress_nst = false;
    params.n_threads = 2;
    params.language = "en";
    params.translate = false;
    params.print_progress = false;
    params.print_realtime = false;
    params.print_timestamps = false;

    int result = 0;
    for (int i = 3; i < argc && !result; ++i) result = decode(ctx, params, argv[i]);
    whisper_free(ctx);
    return result;
}
