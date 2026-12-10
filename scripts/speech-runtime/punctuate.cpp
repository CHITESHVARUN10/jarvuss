#include "sherpa-c-api.h"

#include <iostream>
#include <memory>
#include <string>

int main(int argc, char **argv) {
    if (argc != 3) return 2;
    std::string input(32769, '\0');
    std::cin.read(input.data(), input.size());
    input.resize(static_cast<size_t>(std::cin.gcount()));
    if (input.empty() || input.size() > 32768 || input.find('\0') != std::string::npos) return 2;

    SherpaOnnxOnlinePunctuationConfig config{};
    config.model.cnn_bilstm = argv[1];
    config.model.bpe_vocab = argv[2];
    config.model.num_threads = 2;
    config.model.provider = "cpu";
    std::unique_ptr<const SherpaOnnxOnlinePunctuation, decltype(&SherpaOnnxDestroyOnlinePunctuation)>
        punct(SherpaOnnxCreateOnlinePunctuation(&config), SherpaOnnxDestroyOnlinePunctuation);
    if (!punct) return 1;
    std::unique_ptr<const char, decltype(&SherpaOnnxOnlinePunctuationFreeText)>
        output(SherpaOnnxOnlinePunctuationAddPunct(punct.get(), input.c_str()), SherpaOnnxOnlinePunctuationFreeText);
    if (!output) return 1;
    std::cout << output.get();
    return std::cout ? 0 : 1;
}
