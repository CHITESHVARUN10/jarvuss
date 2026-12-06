#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <iostream>
#include <filesystem>
#include <memory>
#include <sstream>
#include <stdexcept>
#include <string>
#include <vector>

#if defined(JARVIS_MOONSHINE)
#include "moonshine-c-api.h"
#else
#include "sherpa-c-api.h"
#include <cctype>
#include <regex>
#endif

namespace {
// The parent sends a little-endian sample count followed by mono float32 PCM.
// In streaming mode UINT32_MAX starts an utterance and a zero count flushes it.
// Each request emits one UTF-8 line; batch mode also exits after that line.
constexpr int sampleRate = 16000;
constexpr uint32_t maxRecording = 60 * 60 * sampleRate;

#if defined(JARVIS_MOONSHINE)
void check(int32_t status) {
    if (status != 0) throw std::runtime_error("Moonshine error " + std::to_string(status));
}

class Recognizer {
public:
    explicit Recognizer(const char *directory) {
        handle = moonshine_load_transcriber_from_files(directory, MOONSHINE_MODEL_ARCH_MEDIUM_STREAMING,
                                                       nullptr, 0, MOONSHINE_HEADER_VERSION);
        if (handle < 0) throw std::runtime_error("Could not load Moonshine model");
    }
    ~Recognizer() { moonshine_free_transcriber(handle); }
    std::string batch(std::vector<float> &samples) const {
        transcript_t *result = nullptr;
        check(moonshine_transcribe_without_streaming(handle, samples.data(), samples.size(), sampleRate,
                                                     0, &result));
        return text(result);
    }
    void stream() const {
        uint32_t size;
        int32_t streamID = -1;
        std::vector<float> samples;
        while (std::fread(&size, sizeof(size), 1, stdin) == 1) {
            if (size == UINT32_MAX) {
                if (streamID >= 0) check(moonshine_free_stream(handle, streamID));
                streamID = moonshine_create_stream(handle, 0);
                if (streamID < 0) throw std::runtime_error("Could not create Moonshine stream");
                check(moonshine_start_stream(handle, streamID));
                std::cout << '\n' << std::flush;
                continue;
            }
            if (streamID < 0 || size > sampleRate * 2) throw std::runtime_error("Invalid Moonshine audio frame");
            samples.resize(size);
            if (std::fread(samples.data(), sizeof(float), size, stdin) != size)
                throw std::runtime_error("Incomplete Moonshine audio frame");
            if (size != 0) {
                check(moonshine_transcribe_add_audio_to_stream(handle, streamID, samples.data(),
                                                               samples.size(), sampleRate, 0));
            } else {
                check(moonshine_stop_stream(handle, streamID));
            }
            transcript_t *result = nullptr;
            check(moonshine_transcribe_stream(handle, streamID, 0, &result));
            std::cout << text(result) << '\n' << std::flush;
            if (size == 0) {
                check(moonshine_free_stream(handle, streamID));
                streamID = -1;
            }
        }
    }

private:
    int32_t handle;
    static std::string text(const transcript_t *transcript) {
        std::string joined;
        if (!transcript) return joined;
        for (uint64_t i = 0; i < transcript->line_count; ++i) {
            const char *line = transcript->lines[i].text;
            if (!line || !*line) continue;
            if (!joined.empty()) joined += ' ';
            joined += line;
        }
        std::replace(joined.begin(), joined.end(), '\n', ' ');
        std::replace(joined.begin(), joined.end(), '\r', ' ');
        return joined;
    }
};
#else
std::string restoreSpeedText(std::string text) {
    for (const auto &entry : {std::pair{"<,>", ","}, {"<.>", "."}, {"<?>", "?"},
                              {"<!>", "!"}, {"<unk>", ""}}) {
        for (size_t at = text.find(entry.first); at != std::string::npos;
             at = text.find(entry.first, at + std::char_traits<char>::length(entry.second))) {
            text.replace(at, std::char_traits<char>::length(entry.first), entry.second);
        }
    }
    std::istringstream input(text);
    std::vector<std::string> words;
    for (std::string word; input >> word;) {
        if (word == "<cap>" || word == "<upp>" || word == "<mix>") {
            if (words.empty()) continue;
            auto &previous = words.back();
            if (word == "<cap>" && !previous.empty())
                previous.front() = static_cast<char>(std::toupper(static_cast<unsigned char>(previous.front())));
            if (word == "<upp>")
                for (char &letter : previous) letter = static_cast<char>(std::toupper(static_cast<unsigned char>(letter)));
        } else {
            words.push_back(std::move(word));
        }
    }
    std::string joined;
    static const std::regex tag("<[^>]+>");
    for (const auto &word : words) {
        const auto clean = std::regex_replace(word, tag, "");
        if (clean.empty()) continue;
        if (!joined.empty() && clean.find_first_not_of(",.!?") != std::string::npos) joined += ' ';
        joined += clean;
    }
    return joined;
}

using SherpaRecognizer = std::unique_ptr<const SherpaOnnxOfflineRecognizer,
    decltype(&SherpaOnnxDestroyOfflineRecognizer)>;

SherpaRecognizer loadRecognizer(const std::string &model, const std::string &directory,
                                const std::filesystem::path &runtimeDirectory) {
    const bool speed = model == "speedasr";
    const std::string encoder = directory + (speed ? "/encoder-epoch-99-avg-1.onnx" : "/encoder-model.int8.onnx");
    const std::string decoder = directory + (speed ? "/decoder-epoch-99-avg-1.onnx" : "/decoder.int8.onnx");
    const std::string joiner = directory + (speed ? "/joiner-epoch-99-avg-1.onnx" : "/joiner.int8.onnx");
    const std::string tokens = directory + (speed ? "/tokens.txt" : "/vocab.txt");
    SherpaOnnxOfflineRecognizerConfig config{};
    config.feat_config.sample_rate = sampleRate;
    config.feat_config.feature_dim = 80;
    config.model_config.transducer.encoder = encoder.c_str();
    config.model_config.transducer.decoder = decoder.c_str();
    config.model_config.transducer.joiner = joiner.c_str();
    config.model_config.tokens = tokens.c_str();
    config.model_config.model_type = speed ? "" : "nemo_transducer";
    const auto settings = runtimeDirectory / "cpu-session.conf";
    const auto provider = "cpu:" + settings.string();
    config.model_config.provider = provider.c_str();
    config.model_config.num_threads = 4;
    config.decoding_method = speed ? "modified_beam_search" : "greedy_search";
    config.max_active_paths = 4;

    SherpaRecognizer recognizer(SherpaOnnxCreateOfflineRecognizer(&config), SherpaOnnxDestroyOfflineRecognizer);
    if (!recognizer) throw std::runtime_error("Could not load " + model);
    return recognizer;
}

std::string batch(const SherpaRecognizer &recognizer, bool speed, const std::vector<float> &samples) {
    std::string text;
    const size_t chunk = 30 * sampleRate;
    for (size_t offset = 0; offset < samples.size(); offset += chunk) {
        std::unique_ptr<const SherpaOnnxOfflineStream, decltype(&SherpaOnnxDestroyOfflineStream)>
            stream(SherpaOnnxCreateOfflineStream(recognizer.get()), SherpaOnnxDestroyOfflineStream);
        if (!stream) throw std::runtime_error("Could not create offline speech stream");
        auto count = std::min(chunk, samples.size() - offset);
        const float *wave = samples.data() + offset;
        std::vector<float> padding;
        if (speed && count < sampleRate) {
            padding.assign(wave, wave + count);
            padding.resize(sampleRate);
            wave = padding.data();
            count = padding.size();
        }
        SherpaOnnxAcceptWaveformOffline(stream.get(), sampleRate, wave, static_cast<int32_t>(count));
        SherpaOnnxDecodeOfflineStream(recognizer.get(), stream.get());
        std::unique_ptr<const SherpaOnnxOfflineRecognizerResult, decltype(&SherpaOnnxDestroyOfflineRecognizerResult)>
            result(SherpaOnnxGetOfflineStreamResult(stream.get()), SherpaOnnxDestroyOfflineRecognizerResult);
        if (!result || !result->text) throw std::runtime_error("Could not decode offline speech");
        std::string segment = speed ? restoreSpeedText(result->text) : result->text;
        if (segment.empty()) continue;
        if (!text.empty()) text += ' ';
        text += segment;
    }
    return text;
}
#endif
} // namespace

int main(int argc, char **argv) {
    try {
        if (argc != 4) return 2;
        const std::string model = argv[1];
        const std::string mode = argv[3];
#if defined(JARVIS_MOONSHINE)
        if (model != "moonshine") return 2;
        Recognizer recognizer(argv[2]);
        if (mode == "stream") {
            std::cout << "ready\n" << std::flush;
            recognizer.stream();
            return 0;
        }
#else
        if (model != "speedasr" && model != "fluid") return 2;
#endif
        if (mode != "batch" && mode != "chunks") return 2;
#ifndef JARVIS_MOONSHINE
        const auto runtimeDirectory = std::filesystem::canonical(argv[0]).parent_path();
        auto recognizer = loadRecognizer(model, argv[2], runtimeDirectory);
#endif
        std::vector<float> samples;
        do {
            uint32_t size = 0;
            if (std::fread(&size, sizeof(size), 1, stdin) != 1) {
                if (mode == "chunks" && std::feof(stdin)) return 0;
                throw std::runtime_error("Missing recording size");
            }
            if (size == 0 || size > (mode == "batch" ? maxRecording : 21 * sampleRate))
                throw std::runtime_error("Invalid recording size");
            samples.resize(size);
            if (std::fread(samples.data(), sizeof(float), size, stdin) != size)
                throw std::runtime_error("Incomplete recording");
#if defined(JARVIS_MOONSHINE)
            auto text = recognizer.batch(samples);
#else
            auto text = batch(recognizer, model == "speedasr", samples);
#endif
            std::replace(text.begin(), text.end(), '\n', ' ');
            std::replace(text.begin(), text.end(), '\r', ' ');
            std::cout << text << '\n' << std::flush;
        } while (mode == "chunks");
        return 0;
    } catch (const std::exception &error) {
        std::cerr << error.what() << '\n';
        return 1;
    }
}
