// Usage: automatic-review-parity [--threads N] [--brief] [--fingerprints] MODEL PCM [PCM ...]
// Use a local multilingual model and authored, headerless s16le mono 16 kHz PCM.
// Full mode requires two distinct speech fixtures of at least one second each.
// --brief (also --benchmark) only compares the default review on each fixture.
// --fingerprints compares separate executables linked to the shipped and candidate
// libraries. Use -DRETRACE_STOCK_ONLY for BOTH public entry checks and omit
// it for the candidate private entry. One fixture
// or --brief checks default reviews only. Two or more fixtures also run the guards.
// Both methods run serially with the same model, backend and requested thread
// count. Wall time uses a monotonic clock, and CPU time sums process time across
// threads without dividing by the thread count. Model loading, input and result
// comparisons are excluded. The first decode can include native first-use costs.

#include "whisper.h"

#include <CommonCrypto/CommonDigest.h>

#include <atomic>
#include <charconv>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <ctime>
#include <fstream>
#include <memory>
#include <utility>
#include <vector>

#ifndef RETRACE_STOCK_ONLY
extern "C" int retrace_whisper_full_review(whisper_context *, whisper_full_params, const float *, int);
#endif

namespace {

using Pcm = std::vector<float>;
using Context = std::unique_ptr<whisper_context, decltype(&whisper_free)>;
using Decode = decltype(&whisper_full);
using Clock = std::chrono::steady_clock;

#ifdef RETRACE_STOCK_ONLY
constexpr Decode fingerprint_decode = whisper_full;
#else
constexpr Decode fingerprint_decode = retrace_whisper_full_review;
#endif

enum class Cancel { none, encoder_veto, cpu_graph, detection, active_graph, second_window };

// v1.8.2's public timings API only returns averages. Inspect the native
// per-run counter in its synchronous timings report. Never forward logs.
thread_local int encode_count = -1;
void receive_timing(ggml_log_level, const char * line, void *) {
    const auto * field = std::strstr(line, "encode time =");
    const auto * slash = field ? std::strchr(field, '/') : nullptr;
    int count = 0;
    if (slash && std::sscanf(slash, "/ %d runs", &count) == 1) {
        encode_count = count;
    }
}

struct Callbacks {
    Cancel cancel;
    int windows = 0;
    std::atomic<bool> cancelled{false};
    std::atomic<bool> abort_observed{false};
    std::atomic<unsigned> polls{0};
};

struct Run {
    int status;
    int language;
    int encodes;
    int windows;
    int segments;
    std::size_t tokens;
    bool abort_observed;
    double wall_ms;
    double cpu_ms;
};

Pcm read_pcm(const char * path) {
    std::ifstream input(path, std::ios::binary | std::ios::ate);
    const std::streamoff size = input.tellg();
    if (size < 2 || size % 2 != 0 || size / 2 > 120 * WHISPER_SAMPLE_RATE) {
        return {};
    }
    std::vector<unsigned char> bytes(static_cast<std::size_t>(size));
    input.seekg(0);
    if (!input.read(reinterpret_cast<char *>(bytes.data()), size)) {
        return {};
    }

    Pcm samples(bytes.size() / 2);
    for (std::size_t i = 0; i < samples.size(); ++i) {
        const int bits = bytes[2 * i] | (bytes[2 * i + 1] << 8);
        const int signed_sample = bits < 32768 ? bits : bits - 65536;
        samples[i] = static_cast<float>(signed_sample) / 32768.0f;
    }
    return samples;
}

whisper_full_params review_params(int threads) {
    // Match WhisperCppTranscriptionService's word-level recall-first settings.
    auto params = whisper_full_default_params(WHISPER_SAMPLING_BEAM_SEARCH);
    params.beam_search.beam_size = 5;
    params.n_threads = threads;
    params.no_context = true;
    params.no_speech_thold = 1.0f;
    params.logprob_thold = -10.0f;
    params.entropy_thold = 8.0f;
    params.temperature_inc = 0.2f;
    params.max_initial_ts = 1.0f;
    params.print_timestamps = true;
    params.token_timestamps = true;
    params.max_len = 0;
    params.suppress_blank = true;
    params.suppress_nst = false;
    params.language = nullptr;
    params.detect_language = false;
    params.translate = false;
    params.print_progress = false;
    params.print_realtime = false;
    return params;
}

Run run(Decode decode, whisper_context * ctx, whisper_full_params params, const Pcm & samples, Cancel cancel) {
    Callbacks callbacks{cancel};
    callbacks.cancelled.store(cancel == Cancel::detection);
    whisper_reset_timings(ctx);
    params.encoder_begin_callback_user_data = &callbacks;
    params.encoder_begin_callback = [](whisper_context *, whisper_state *, void * user_data) {
        auto & state = *static_cast<Callbacks *>(user_data);
        ++state.windows;
        const bool trigger = state.cancel == Cancel::second_window ? state.windows >= 2 : state.cancel != Cancel::none;
        state.cancelled.store(trigger, std::memory_order_relaxed);
        return state.cancel != Cancel::encoder_veto;
    };
    params.abort_callback_user_data = &callbacks;
    params.abort_callback = [](void * user_data) {
        auto & state = *static_cast<Callbacks *>(user_data);
        // Cancel while the first detection encoder is computing. The pinned
        // CPU graph checks once before entry and then between graph nodes.
        // An encoder-begin veto would miss this path entirely.
        if (state.cancel == Cancel::active_graph) {
            if (++state.polls < 8) {
                return false;
            }
        } else if (!state.cancelled.load(std::memory_order_relaxed)) {
            return false;
        }
        state.abort_observed.store(true, std::memory_order_relaxed);
        return true;
    };

    const auto wall_start = Clock::now();
    const auto cpu_start = std::clock();
    const int status = decode(ctx, params, samples.data(), static_cast<int>(samples.size()));
    const auto cpu_end = std::clock();
    const double wall_ms = std::chrono::duration<double, std::milli>(Clock::now() - wall_start).count();
    const double cpu_ms = cpu_start == std::clock_t(-1) || cpu_end < cpu_start
        ? -1.0 : 1000.0 * static_cast<double>(cpu_end - cpu_start) / CLOCKS_PER_SEC;

    const int segments = whisper_full_n_segments(ctx);
    std::size_t tokens = 0;
    for (int i = 0; i < segments; ++i) {
        tokens += static_cast<std::size_t>(whisper_full_n_tokens(ctx, i));
    }
    encode_count = -1;
    whisper_print_timings(ctx);
    return {status, whisper_full_lang_id(ctx), encode_count, callbacks.windows, segments, tokens,
            callbacks.abort_observed.load(std::memory_order_relaxed), wall_ms, cpu_ms};
}

struct Expectations {
    Cancel cancel = Cancel::none;
    int min_windows = 1;
    bool speech = false;
};

bool check_run(const Run & run, whisper_full_params params, Expectations expected) {
    const bool second = expected.cancel == Cancel::second_window;
    const bool no_output = params.detect_language || (!second && expected.cancel != Cancel::none);
    const bool detection_abort = expected.cancel == Cancel::detection || expected.cancel == Cancel::active_graph;
    const bool graph_abort = second || expected.cancel == Cancel::cpu_graph;
    const int status = detection_abort ? -3 : graph_abort ? -6 : 0;
    const bool observed_abort = detection_abort || graph_abort;
    return run.status == status && run.abort_observed == observed_abort &&
           run.language >= 0 && run.language <= whisper_lang_max_id() &&
           (!params.language || run.language == whisper_lang_id(params.language)) &&
           (params.detect_language || detection_abort ? run.windows == 0 : run.windows >= expected.min_windows) &&
           (!no_output || run.segments == 0) && (!expected.speech || run.tokens > 0);
}

class Fingerprint {
public:
    Fingerprint() { CC_SHA256_Init(&hash); }

    void number(std::uint64_t value) {
        // Fixed-width little-endian integers keep the byte stream independent of
        // the host ABI and avoid hashing structure padding.
        unsigned char bytes[8];
        for (auto & byte : bytes) {
            byte = static_cast<unsigned char>(value & 0xff);
            value >>= 8;
        }
        CC_SHA256_Update(&hash, bytes, sizeof(bytes));
    }

    void floating_point(const float & value) {
        std::uint32_t bits;
        static_assert(sizeof(bits) == sizeof(value));
        std::memcpy(&bits, &value, sizeof(bits));
        number(bits);
    }

    void string(const char * value) {
        const auto size = std::strlen(value);
        number(size);
        CC_SHA256_Update(&hash, value, static_cast<CC_LONG>(size));
    }

    void print() {
        unsigned char bytes[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256_Final(bytes, &hash);
        for (const auto byte : bytes) {
            std::printf("%02x", static_cast<unsigned>(byte));
        }
        std::putchar('\n');
    }

private:
    CC_SHA256_CTX hash;
};

bool has_speech_text(whisper_context * ctx, int segments) {
    const char * whitespace = " \t\n\r\f\v";
    for (int i = 0; i < segments; ++i) {
        const char * text = whisper_full_get_segment_text(ctx, i);
        text += std::strspn(text, whitespace);
        constexpr char label_openings[] = "[(*";
        constexpr char label_closings[] = "])*";
        while (*text) {
            const char * opening = std::strchr(label_openings, *text);
            const char * end = opening ? std::strchr(text + 1, label_closings[opening - label_openings]) : nullptr;
            if (!end) {
                return true;
            }
            // An annotation such as [BLANK_AUDIO] does not establish speech.
            text = end + 1;
            text += std::strspn(text, whitespace);
        }
    }
    return false;
}

bool fingerprint_case(whisper_context * ctx, int fixture, const char * name, const Pcm & samples,
                      whisper_full_params params, Expectations expected) {
    const auto result = run(fingerprint_decode, ctx, params, samples, expected.cancel);
    if (!check_run(result, params, expected) || (expected.speech && !has_speech_text(ctx, result.segments))) {
        std::fprintf(stderr, "fixture=%d case=%s: unexpected result or missing speech\n", fixture, name);
        return false;
    }

    Fingerprint digest;
    digest.string("whisper-review-result-v1");
    digest.number(result.status);
    digest.number(result.language);
    digest.number(result.abort_observed);
    digest.number(result.windows); // Public encoder-begin callbacks, distinct from native encode runs.
    digest.number(result.segments);
    for (int i = 0; i < result.segments; ++i) {
        digest.string(whisper_full_get_segment_text(ctx, i));
        digest.number(whisper_full_get_segment_speaker_turn_next(ctx, i));
        digest.number(whisper_full_get_segment_t0(ctx, i));
        digest.number(whisper_full_get_segment_t1(ctx, i));
        digest.floating_point(whisper_full_get_segment_no_speech_prob(ctx, i));
        const int count = whisper_full_n_tokens(ctx, i);
        digest.number(count);
        for (int j = 0; j < count; ++j) {
            const auto token = whisper_full_get_token_data(ctx, i, j);
            digest.string(whisper_full_get_token_text(ctx, i, j));
            // The public token ID and probability getters expose these same fields.
            digest.number(token.id);
            digest.number(token.tid);
            digest.floating_point(token.p);
            digest.floating_point(token.plog);
            digest.floating_point(token.pt);
            digest.floating_point(token.ptsum);
            digest.number(token.t0);
            digest.number(token.t1);
            // The probe enables token timestamps without experimental DTW.
            digest.floating_point(token.vlen);
        }
    }

    std::printf("fixture=%d case=%s sha256=", fixture, name);
    digest.print();
    return true;
}

#ifndef RETRACE_STOCK_ONLY
bool same_float(const float & stock, const float & review) {
    return std::memcmp(&stock, &review, sizeof(stock)) == 0;
}

bool same_token(const whisper_token_data & stock, const whisper_token_data & review) {
    return stock.id == review.id && stock.tid == review.tid && stock.t0 == review.t0 && stock.t1 == review.t1 &&
           same_float(stock.p, review.p) && same_float(stock.plog, review.plog) &&
           same_float(stock.pt, review.pt) && same_float(stock.ptsum, review.ptsum) && same_float(stock.vlen, review.vlen);
}

bool compare_output(whisper_context * stock, whisper_context * review, int segments) {
    for (int i = 0; i < segments; ++i) {
        if (std::strcmp(whisper_full_get_segment_text(stock, i), whisper_full_get_segment_text(review, i)) != 0 ||
            whisper_full_get_segment_speaker_turn_next(stock, i) != whisper_full_get_segment_speaker_turn_next(review, i) ||
            whisper_full_get_segment_t0(stock, i) != whisper_full_get_segment_t0(review, i) ||
            whisper_full_get_segment_t1(stock, i) != whisper_full_get_segment_t1(review, i) ||
            !same_float(whisper_full_get_segment_no_speech_prob(stock, i),
                        whisper_full_get_segment_no_speech_prob(review, i))) {
            std::printf("mismatch segment=%d fields=text/time/confidence\n", i);
            return false;
        }
        const int count = whisper_full_n_tokens(stock, i);
        if (count != whisper_full_n_tokens(review, i)) {
            std::printf("mismatch segment=%d fields=token-count\n", i);
            return false;
        }
        for (int j = 0; j < count; ++j) {
            if (!same_token(whisper_full_get_token_data(stock, i, j), whisper_full_get_token_data(review, i, j)) ||
                std::strcmp(whisper_full_get_token_text(stock, i, j), whisper_full_get_token_text(review, i, j)) != 0) {
                std::printf("mismatch segment=%d token=%d fields=text/id/time/confidence\n", i, j);
                return false;
            }
        }
    }
    return true;
}

void print_run(const char * method, const Run & run) {
    std::printf("  %s elapsed_ms=%.3f cpu_ms=%.3f rc=%d encodes=%d windows=%d segments=%d tokens=%zu abort_observed=%d\n",
                method, run.wall_ms, run.cpu_ms, run.status, run.encodes, run.windows, run.segments, run.tokens, run.abort_observed);
}

struct Totals {
    int pairs = 0;
    int passed = 0;
    std::size_t segments = 0;
    std::size_t tokens = 0;
    double stock_wall_ms = 0;
    double review_wall_ms = 0;
    double stock_cpu_ms = 0;
    double review_cpu_ms = 0;
};

struct Probe {
    Context stock;
    Context review;
    Totals totals{};
    int previous_audio_context = 0;

    void compare(int fixture, const char * name, const Pcm & samples, whisper_full_params params,
                 Expectations expected) {
        Run reference{};
        Run candidate{};
        // Alternate order to reduce the effect of running one path first.
        if (totals.pairs % 2 == 0) {
            reference = run(whisper_full, stock.get(), params, samples, expected.cancel);
            candidate = run(retrace_whisper_full_review, review.get(), params, samples, expected.cancel);
        } else {
            candidate = run(retrace_whisper_full_review, review.get(), params, samples, expected.cancel);
            reference = run(whisper_full, stock.get(), params, samples, expected.cancel);
        }

        std::printf("fixture=%d case=%s samples=%zu\n", fixture, name, samples.size());
        print_run("stock", reference);
        print_run("review", candidate);
        ++totals.pairs;
        totals.stock_wall_ms += reference.wall_ms;
        totals.review_wall_ms += candidate.wall_ms;
        totals.stock_cpu_ms += reference.cpu_ms;
        totals.review_cpu_ms += candidate.cpu_ms;

        const bool can_reuse = params.language == nullptr && !params.detect_language && !params.offset_ms &&
            params.audio_ctx == 0 && previous_audio_context == 0 &&
            (expected.cancel == Cancel::none || expected.cancel == Cancel::second_window);
        if (!params.detect_language && expected.cancel != Cancel::detection && expected.cancel != Cancel::active_graph) {
            previous_audio_context = params.audio_ctx;
        }
        if (!check_run(reference, params, expected) || !check_run(candidate, params, expected) ||
            reference.cpu_ms < 0 || candidate.cpu_ms < 0) {
            std::puts("  fail: unexpected result, language, cancellation, window count or CPU clock");
        } else if (reference.encodes < 1 || candidate.encodes < 1 ||
                   reference.encodes - candidate.encodes != (can_reuse ? 1 : 0)) {
            std::puts("  fail: unexpected encoder work or missing native counters");
        } else if (reference.language != candidate.language || reference.windows != candidate.windows ||
                   reference.segments != candidate.segments) {
            std::puts("  fail: language, window count or segment count differs");
        } else if (compare_output(stock.get(), review.get(), reference.segments)) {
            ++totals.passed;
            totals.segments += static_cast<std::size_t>(reference.segments);
            totals.tokens += reference.tokens;
            std::puts("  pass");
        }
    }
};
#endif

template <typename Compare>
void guard_cases(whisper_context * ctx, const Pcm & samples, const Pcm & other,
                 whisper_full_params defaults, const Compare & compare) {
    // Keep the state warm across cancellation and the non-default audio context.
    compare(1, "cancel-detection", samples, defaults, {Cancel::detection});
    compare(2, "after-cancel-detection", other, defaults, {Cancel::none, 1, true});
    compare(1, "abort-during-detection-graph", samples, defaults, {Cancel::active_graph});
    compare(2, "after-active-graph-abort", other, defaults, {Cancel::none, 1, true});
    compare(1, "encoder-veto", samples, defaults, {Cancel::encoder_veto});
    compare(2, "after-encoder-veto", other, defaults, {Cancel::none, 1, true});
    compare(1, "cpu-abort", samples, defaults, {Cancel::cpu_graph});
    compare(2, "after-cpu-abort", other, defaults, {Cancel::none, 1, true});

    auto params = defaults;
    params.initial_prompt = "An authored rehearsal about a coastal observatory.";
    params.carry_initial_prompt = false;
    compare(1, "initial-prompt", samples, params, {});

    params = defaults;
    params.offset_ms = 250;
    compare(1, "nonzero-seek", samples, params, {});

    params = defaults;
    params.language = "en";
    compare(1, "explicit-english", samples, params, {});

    params = defaults;
    params.detect_language = true;
    compare(1, "detect-only", samples, params, {});

    params = defaults;
    params.audio_ctx = whisper_model_n_audio_ctx(ctx) / 2;
    compare(1, "changed-audio-context", samples, params, {});
    compare(1, "default-after-changed-context", samples, defaults, {});

    // Repeat short authored fixtures in memory so a second decode window
    // is guaranteed without loading a separate recording.
    Pcm multi((WHISPER_CHUNK_SIZE + 2) * WHISPER_SAMPLE_RATE);
    for (std::size_t i = 0; i < multi.size(); ++i) {
        multi[i] = samples[i % samples.size()];
    }
    compare(1, "multi-window", multi, defaults, {Cancel::none, 2, true});
    compare(1, "cancel-second-window", multi, defaults, {Cancel::second_window, 2});
    compare(2, "after-window-abort", other, defaults, {Cancel::none, 1, true});
}

template <typename Compare>
bool run_fixtures(whisper_context * ctx, whisper_full_params params, int count, char ** paths,
                  bool guards, bool require_speech, const Compare & compare) {
    for (int i = 0; i < count; ++i) {
        const auto samples = read_pcm(paths[i]);
        const bool full_fixture = guards && i == 0;
        const std::size_t min_samples = full_fixture ? WHISPER_SAMPLE_RATE : WHISPER_SAMPLE_RATE / 5;
        if (samples.size() < min_samples) {
            std::fprintf(stderr, "fixture=%d: unreadable or too short for 16 kHz mono s16le PCM\n", i + 1);
            return false;
        }
        compare(i + 1, "default-auto", samples, params, {Cancel::none, 1, require_speech || full_fixture});
        if (full_fixture) {
            const auto other = read_pcm(paths[1]);
            if (other.size() < WHISPER_SAMPLE_RATE || samples == other) {
                std::fputs("provide two distinct authored speech fixtures for cancellation recovery\n", stderr);
                return false;
            }
            guard_cases(ctx, samples, other, params, compare);
        }
    }
    return true;
}

int usage() {
    std::fputs("usage: automatic-review-parity [--threads N] [--brief] [--fingerprints] MODEL PCM [PCM ...]\n", stderr);
    return 2;
}

} // namespace

int main(int argc, char ** argv) {
    int threads = 1;
    bool brief = false;
    bool fingerprints = false;
    int arg = 1;
    while (arg < argc && argv[arg][0] == '-') {
        const char * option = argv[arg++];
        if (std::strcmp(option, "--brief") == 0 || std::strcmp(option, "--benchmark") == 0) {
            brief = true;
        } else if (std::strcmp(option, "--fingerprints") == 0) {
            fingerprints = true;
        } else if (std::strcmp(option, "--threads") == 0 && arg < argc) {
            const char * value = argv[arg++];
            const char * end = value + std::strlen(value);
            const auto result = std::from_chars(value, end, threads);
            if (result.ec != std::errc{} || result.ptr != end || threads < 1 || threads > 8) {
                return usage();
            }
        } else {
            return usage();
        }
    }
#ifdef RETRACE_STOCK_ONLY
    if (!fingerprints) {
        return usage();
    }
#endif
    if (argc - arg < (brief || fingerprints ? 2 : 3)) {
        return usage();
    }

    // Library diagnostics can include filenames or decoded text. This probe
    // emits fixed case labels and either numeric diagnostics or fingerprints.
    whisper_log_set(receive_timing, nullptr);
    auto context_params = whisper_context_default_params();
    context_params.use_gpu = false;
    context_params.dtw_token_timestamps = false;
    const char * model = argv[arg++];
    const auto params = review_params(threads);
    Context ctx{whisper_init_from_file_with_params(model, context_params), whisper_free};
    const int count = argc - arg;
    if (fingerprints) {
        if (!ctx || !whisper_is_multilingual(ctx.get())) {
            std::fputs("cannot initialise a CPU context with a multilingual model\n", stderr);
            return 2;
        }
        bool passed = true;
        const auto compare = [&](int fixture, const char * name, const Pcm & samples, whisper_full_params settings,
                                 Expectations expected) {
            if (!fingerprint_case(ctx.get(), fixture, name, samples, settings, expected)) {
                passed = false;
            }
        };
        if (!run_fixtures(ctx.get(), params, count, argv + arg, !brief && count >= 2, true, compare)) {
            return 2;
        }
        return passed ? 0 : 1;
    }

#ifdef RETRACE_STOCK_ONLY
    return usage();
#else
    if (!ctx || retrace_whisper_full_review(ctx.get(), params, nullptr, 1) != -1) {
        std::fputs("expected the private entry to reject a missing PCM buffer\n", stderr);
        return 2;
    }
    Probe probe{std::move(ctx), {whisper_init_from_file_with_params(model, context_params), whisper_free}};
    if (!probe.stock || !probe.review || !whisper_is_multilingual(probe.stock.get())) {
        std::fputs("cannot initialise both CPU contexts with a multilingual model\n", stderr);
        return 2;
    }

    std::printf("threads=%d mode=%s\n", threads, brief ? "brief" : "full");
    const auto compare = [&](int fixture, const char * name, const Pcm & samples, whisper_full_params settings,
                             Expectations expected) {
        probe.compare(fixture, name, samples, settings, expected);
    };
    if (!run_fixtures(probe.stock.get(), params, count, argv + arg, !brief, false, compare)) {
        return 2;
    }

    const auto & totals = probe.totals;
    std::printf("summary pairs=%d passed=%d matched_segments=%zu matched_tokens=%zu "
                "stock_elapsed_ms=%.3f review_elapsed_ms=%.3f stock_cpu_ms=%.3f review_cpu_ms=%.3f\n",
                totals.pairs, totals.passed, totals.segments, totals.tokens,
                totals.stock_wall_ms, totals.review_wall_ms, totals.stock_cpu_ms, totals.review_cpu_ms);
    return totals.passed == totals.pairs ? 0 : 1;
#endif
}
