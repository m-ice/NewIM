cmake_minimum_required(VERSION 3.16)
project(NewIMHarmony LANGUAGES C)

add_library(newim_harmony SHARED bridge.c)
set_target_properties(newim_harmony PROPERTIES
    C_STANDARD 11
    C_STANDARD_REQUIRED YES
    C_VISIBILITY_PRESET hidden
)
target_include_directories(newim_harmony PRIVATE ../../native/include)
target_compile_options(newim_harmony PRIVATE -Wall -Wextra -Werror -Wno-unused-command-line-argument)
target_link_options(newim_harmony PRIVATE
    LINKER:-z,defs
    LINKER:--exclude-libs,ALL
)
target_link_libraries(newim_harmony PRIVATE
    "${NEWIM_NATIVE_ARCHIVE}"
    "${NEWIM_WSS_ARCHIVE}"
    ace_napi.z
    unwind
)
