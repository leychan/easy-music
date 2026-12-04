cmake_minimum_required(VERSION 3.22.1)
project(easy_music_stem_decoder C)

add_library(stem_decoder SHARED stem_decoder.c)

target_compile_options(stem_decoder PRIVATE
    -O3
    -fvisibility=hidden
    -fno-math-errno
)

target_link_options(stem_decoder PRIVATE
    "-Wl,-z,max-page-size=16384"
)

target_link_libraries(stem_decoder PRIVATE m)
