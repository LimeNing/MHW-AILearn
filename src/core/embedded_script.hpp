#pragma once

#include <cstddef>
#include <string_view>

namespace mhw_aillearn::core {

struct EmbeddedScriptFile {
    const char* path;
    const char* data;
    std::size_t size;
};

// Path is relative to the scripts root (for example "ai/main.lua" or "data/index.lua").
// Lookup is case-insensitive; returns nullptr when not found.
const EmbeddedScriptFile* find_embedded_script(std::string_view path) noexcept;

} // namespace mhw_aillearn::core
