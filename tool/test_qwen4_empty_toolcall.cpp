#include "chat.h"
#include "llama.h"

#include <array>
#include <iostream>
#include <stdexcept>
#include <string>

namespace {

void check_empty_string_toolcall(const common_chat_templates * templates,
                                 const std::string & response) {
    common_chat_tool tool;
    tool.name = "edit";
    tool.parameters =
        R"({"type":"object","properties":{"filename":{"type":"string"},"newString":{"type":"string"},"oldString":{"type":"string"}},"required":["filename","newString","oldString"]})";

    common_chat_templates_inputs inputs;
    inputs.tools = {tool};
    inputs.tool_choice = COMMON_CHAT_TOOL_CHOICE_REQUIRED;
    inputs.reasoning_format = COMMON_REASONING_FORMAT_AUTO;

    common_chat_msg user;
    user.role = "user";
    user.content = "Use edit to replace foo with an empty string.";
    inputs.messages = {user};

    const auto chat = common_chat_templates_apply(templates, inputs);
    common_chat_parser_params parser_params;
    parser_params.format = chat.format;
    parser_params.generation_prompt = common_chat_input(chat.generation_prompt);
    parser_params.parser = chat.parser;

    const auto parsed = common_chat_parse(common_chat_input(response), false, parser_params);
    if (parsed.tool_calls.size() != 1 || parsed.tool_calls.front().name != "edit") {
        throw std::runtime_error("did not parse exactly one edit tool call: " +
                                 parsed.to_json_oaicompat().dump());
    }

    const auto args = common_json::parse(parsed.tool_calls.front().arguments);
    if (args.value("filename", std::string()) != "foo.cpp" ||
        args.value("newString", std::string("missing")) != "" ||
        args.value("oldString", std::string()) != "foo") {
        throw std::runtime_error("tool arguments were not preserved: " + args.dump());
    }
}

}  // namespace

int main(int argc, char ** argv) {
    if (argc != 2) {
        std::cerr << "usage: test_qwen4_empty_toolcall <qwen4.gguf>\n";
        return 2;
    }

    llama_model_params model_params = llama_model_default_params();
    model_params.n_gpu_layers = 0;
    llama_model * model = llama_model_load_from_file(argv[1], model_params);
    if (model == nullptr) {
        std::cerr << "failed to load Qwen4 GGUF\n";
        return 1;
    }

    try {
        auto templates = common_chat_templates_init(model, "");
        const std::array<std::string, 2> responses = {
            "<tool_call>\n"
            "<function=edit>\n"
            "<parameter=filename>\nfoo.cpp\n</parameter>\n"
            "<parameter=newString>\n</parameter>\n"
            "<parameter=oldString>\nfoo\n</parameter>\n"
            "</function>\n"
            "</tool_call>",
            "<tool_call>\n"
            "<function=edit>\n"
            "<parameter=filename>\nfoo.cpp\n</parameter>\n"
            "<parameter=newString>\n\n</parameter>\n"
            "<parameter=oldString>\nfoo\n</parameter>\n"
            "</function>\n"
            "</tool_call>",
        };
        for (const auto & response : responses) {
            check_empty_string_toolcall(templates.get(), response);
        }
        std::cout << "Qwen4 empty-string tool-call parser passed (one and two newlines)\n";
    } catch (const std::exception & error) {
        std::cerr << error.what() << '\n';
        llama_model_free(model);
        return 1;
    }

    llama_model_free(model);
    return 0;
}
