// Fuzz HelloImGui::InputTextDataFromString (public API, hello_imgui_widgets.h): the JSON
// deserializer of an InputTextData, round-tripped through InputTextDataToString.
// The API reports malformed JSON / wrong types by throwing (nlohmann::json exceptions, all
// std::exception), so those are caught; only memory errors and UB count.
#include "hello_imgui/hello_imgui_widgets.h"

#include <cstddef>
#include <cstdint>
#include <exception>
#include <string>

extern "C" int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size)
{
    try
    {
        HelloImGui::InputTextData d =
            HelloImGui::InputTextDataFromString(std::string(reinterpret_cast<const char*>(data), size));
        std::string s = HelloImGui::InputTextDataToString(d);
        HelloImGui::InputTextData d2 = HelloImGui::InputTextDataFromString(s);
        (void)d2;
    }
    catch (const std::exception&)
    {
    }
    return 0;
}
