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
#include <fstream>
#include <functional>
#include <iterator>
#include <regex>
#include <string_view>
#include <unistd.h>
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

uint64_t readVarint(std::string_view &data) {
    uint64_t value = 0;
    for (int shift = 0; shift < 64 && !data.empty(); shift += 7) {
        const auto byte = static_cast<uint8_t>(data.front());
        data.remove_prefix(1);
        value |= uint64_t(byte & 0x7f) << shift;
        if (byte < 0x80) return value;
    }
    throw std::runtime_error("Invalid model graph");
}

/// Copies one protobuf message, passing the text of every `field` through `change`.
std::string rewrite(std::string_view message, uint64_t field, const std::function<std::string(std::string_view)> &change) {
    std::string result;
    while (!message.empty()) {
        const auto start = message;
        const auto tag = readVarint(message);
        uint64_t size = 0;
        switch (tag & 7) {
        case 0: readVarint(message); break;
        case 1: size = 8; break;
        case 2: size = readVarint(message); break;
        case 5: size = 4; break;
        default: throw std::runtime_error("Invalid model graph");
        }
        if (size > message.size()) throw std::runtime_error("Invalid model graph");
        const auto body = message.substr(0, size);
        message.remove_prefix(size);
        if (tag != (field << 3 | 2)) {
            result += start.substr(0, start.size() - message.size());
            continue;
        }
        const auto changed = change(body);
        result += static_cast<char>(tag);
        for (uint64_t left = changed.size(); ; left >>= 7) {
            result += static_cast<char>((left & 0x7f) | (left > 0x7f ? 0x80 : 0));
            if (left <= 0x7f) break;
        }
        result += changed;
    }
    return result;
}

/// The encoder's weights are int8, but without an accuracy level ONNX Runtime multiplies in
/// float32. Level 4 lets MatMulNBits compute in int8. The weights file is shared, unchanged.
std::string withInt8Compute(std::string_view model) {
    return rewrite(model, 7, [](std::string_view graph) {
        return rewrite(graph, 1, [](std::string_view node) {
            bool eligible = false, chosen = false;
            rewrite(node, 4, [&](std::string_view type) { eligible = type == "MatMulNBits"; return std::string(type); });
            rewrite(node, 5, [&](std::string_view value) {
                chosen |= value.find("accuracy_level") != std::string_view::npos;
                return std::string(value);
            });
            std::string result(node);
            // AttributeProto: name = "accuracy_level", i = 4, type = INT.
            if (eligible && !chosen) result += "\x2a\x15\x0a\x0e" "accuracy_level" "\x18\x04\xa0\x01\x02";
            return result;
        });
    });
}

std::string contents(const std::filesystem::path &path) {
    std::ifstream file(path, std::ios::binary);
    return {std::istreambuf_iterator<char>(file), {}};
}

/// The graph to load: the int8 one beside the original, or the original if it cannot be made.
/// A signed app is never written to; packaging prepares its copy.
std::string encoderGraph(const std::filesystem::path &original, bool prepare) {
    try {
        const auto graph = contents(original);
        if (graph.empty()) throw std::runtime_error("Could not read the encoder graph");
        const auto expected = withInt8Compute(graph);
        auto fast = original;
        fast.replace_filename("encoder-model.int8-compute.onnx");
        if (contents(fast) == expected) return fast.string();
        if (!prepare && original.string().find(".app/") != std::string::npos) return original.string();
        const auto partial = fast.string() + "." + std::to_string(getpid());
        std::ofstream file(partial, std::ios::binary);
        file << expected;
        file.close();
        if (file) {
            std::filesystem::rename(partial, fast);
            return fast.string();
        }
        std::filesystem::remove(partial);
    } catch (const std::exception &error) {
        std::cerr << error.what() << '\n';
    }
    return original.string();
}

using SherpaRecognizer = std::unique_ptr<const SherpaOnnxOfflineRecognizer,
    decltype(&SherpaOnnxDestroyOfflineRecognizer)>;

SherpaRecognizer loadRecognizer(const std::string &model, const std::string &directory,
                                const std::filesystem::path &runtimeDirectory) {
    const bool speed = model == "speedasr";
    const std::string encoder = directory + (speed ? "/encoder-epoch-99-avg-1.onnx" : "/encoder-model.int8.onnx");
    const std::string graph = speed ? encoder : encoderGraph(encoder, false);
    const std::string decoder = directory + (speed ? "/decoder-epoch-99-avg-1.onnx" : "/decoder.int8.onnx");
    const std::string joiner = directory + (speed ? "/joiner-epoch-99-avg-1.onnx" : "/joiner.int8.onnx");
    const std::string tokens = directory + (speed ? "/tokens.txt" : "/vocab.txt");
    SherpaOnnxOfflineRecognizerConfig config{};
    config.feat_config.sample_rate = sampleRate;
    config.feat_config.feature_dim = 80;
    config.model_config.transducer.encoder = graph.c_str();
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

    SherpaRecognizer recognizer(nullptr, SherpaOnnxDestroyOfflineRecognizer);
    try {
        recognizer.reset(SherpaOnnxCreateOfflineRecognizer(&config));
    } catch (const std::exception &error) {
        if (graph == encoder) throw;
        std::cerr << error.what() << '\n';
    }
    // The original graph is slower, but it is the one the model came with.
    if (!recognizer && graph != encoder) {
        config.model_config.transducer.encoder = encoder.c_str();
        recognizer.reset(SherpaOnnxCreateOfflineRecognizer(&config));
    }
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
        if (mode == "prepare") {
            const auto original = std::filesystem::path(argv[2]) / "encoder-model.int8.onnx";
            return model == "fluid" && encoderGraph(original, true) != original.string() ? 0 : 1;
        }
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
