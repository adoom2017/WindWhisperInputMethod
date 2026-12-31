cmake_minimum_required(VERSION 3.16)
project(FengYuCore LANGUAGES CXX)
set(CMAKE_CXX_STANDARD 17)
add_library(fy_engine SHARED src/fy_engine.cpp)
target_compile_definitions(fy_engine PRIVATE FY_ENGINE_BUILD)
target_include_directories(fy_engine PUBLIC include)
add_executable(fy_engine_golden tests/golden.cpp)
target_link_libraries(fy_engine_golden PRIVATE fy_engine)
enable_testing()
add_test(NAME golden COMMAND fy_engine_golden)
add_executable(fy_engine_dictionary_smoke tests/dictionary_smoke.cpp)
target_compile_definitions(fy_engine_dictionary_smoke PRIVATE
  FY_DICTIONARY_PATH="${CMAKE_SOURCE_DIR}/Resources/fy.dict.yaml")
target_link_libraries(fy_engine_dictionary_smoke PRIVATE fy_engine)
add_test(NAME dictionary_smoke COMMAND fy_engine_dictionary_smoke)

find_package(Threads REQUIRED)
add_executable(fy_engine_user_frequency tests/user_frequency.cpp)
target_link_libraries(fy_engine_user_frequency PRIVATE fy_engine Threads::Threads)
add_test(NAME user_frequency COMMAND fy_engine_user_frequency)

add_executable(fy_engine_punctuation tests/punctuation.cpp)
target_link_libraries(fy_engine_punctuation PRIVATE fy_engine)
add_test(NAME punctuation COMMAND fy_engine_punctuation)

add_executable(fy_engine_dynamic_commands tests/dynamic_commands.cpp)
target_link_libraries(fy_engine_dynamic_commands PRIVATE fy_engine)
add_test(NAME dynamic_commands COMMAND fy_engine_dynamic_commands)

add_executable(fy_engine_translation tests/translation.cpp)
target_include_directories(fy_engine_translation PRIVATE src)
target_compile_definitions(fy_engine_translation PRIVATE
  FY_DICTIONARY_PATH="${CMAKE_SOURCE_DIR}/Resources/fy.dict.yaml"
  FY_GLOSSARY_PATH="${CMAKE_SOURCE_DIR}/Resources/zh-en.tsv")
target_link_libraries(fy_engine_translation PRIVATE fy_engine)
add_test(NAME translation COMMAND fy_engine_translation)
