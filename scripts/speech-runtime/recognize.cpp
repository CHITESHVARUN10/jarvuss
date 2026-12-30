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

#include "sherpa-c-api.h"
#include <fstream>
#include <functional>
#include <iterator>
#include <string_view>
#include <unistd.h>

namespace {
// The parent sends a little-endian sample count followed by mono float32 PCM.
// Each request emits one UTF-8 line; batch mode also exits after that line.
constexpr int sampleRate = 16000;
constexpr uint32_t maxRecording = 60 * 60 * sampleRate;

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

SherpaRecognizer loadRecognizer(const std::string &directory,
                                const std::filesystem::path &runtimeDirectory) {
    const std::string encoder = directory + "/encoder-model.int8.onnx";
    const std::string graph = encoderGraph(encoder, false);
    const std::string decoder = directory + "/decoder.int8.onnx";
    const std::string joiner = directory + "/joiner.int8.onnx";
    const std::string tokens = directory + "/vocab.txt";
    SherpaOnnxOfflineRecognizerConfig config{};
    config.feat_config.sample_rate = sampleRate;
    config.feat_config.feature_dim = 80;
    config.model_config.transducer.encoder = graph.c_str();
    config.model_config.transducer.decoder = decoder.c_str();
    config.model_config.transducer.joiner = joiner.c_str();
    config.model_config.tokens = tokens.c_str();
    config.model_config.model_type = "nemo_transducer";
    const auto settings = runtimeDirectory / "cpu-session.conf";
    const auto provider = "cpu:" + settings.string();
    config.model_config.provider = provider.c_str();
    config.model_config.num_threads = 4;
    config.decoding_method = "greedy_search";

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
    if (!recognizer) throw std::runtime_error("Could not load the speech model");
    return recognizer;
}

std::string batch(const SherpaRecognizer &recognizer, const std::vector<float> &samples) {
    std::string text;
    const size_t chunk = 30 * sampleRate;
    for (size_t offset = 0; offset < samples.size(); offset += chunk) {
        std::unique_ptr<const SherpaOnnxOfflineStream, decltype(&SherpaOnnxDestroyOfflineStream)>
            stream(SherpaOnnxCreateOfflineStream(recognizer.get()), SherpaOnnxDestroyOfflineStream);
        if (!stream) throw std::runtime_error("Could not create offline speech stream");
        const auto count = std::min(chunk, samples.size() - offset);
        const float *wave = samples.data() + offset;
        SherpaOnnxAcceptWaveformOffline(stream.get(), sampleRate, wave, static_cast<int32_t>(count));
        SherpaOnnxDecodeOfflineStream(recognizer.get(), stream.get());
        std::unique_ptr<const SherpaOnnxOfflineRecognizerResult, decltype(&SherpaOnnxDestroyOfflineRecognizerResult)>
            result(SherpaOnnxGetOfflineStreamResult(stream.get()), SherpaOnnxDestroyOfflineRecognizerResult);
        if (!result || !result->text) throw std::runtime_error("Could not decode offline speech");
        std::string segment = result->text;
        if (segment.empty()) continue;
        if (!text.empty()) text += ' ';
        text += segment;
    }
    return text;
}
} // namespace

int main(int argc, char **argv) {
    try {
        if (argc != 4) return 2;
        const std::string model = argv[1];
        const std::string mode = argv[3];
        if (model != "fluid") return 2;
        if (mode == "prepare") {
            const auto original = std::filesystem::path(argv[2]) / "encoder-model.int8.onnx";
            return encoderGraph(original, true) != original.string() ? 0 : 1;
        }
        if (mode != "batch" && mode != "chunks") return 2;
        const auto runtimeDirectory = std::filesystem::canonical(argv[0]).parent_path();
        auto recognizer = loadRecognizer(argv[2], runtimeDirectory);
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
            auto text = batch(recognizer, samples);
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
