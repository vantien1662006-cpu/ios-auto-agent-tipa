cmake_minimum_required(VERSION 3.16)
project(ios_auto_agent_core LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

add_library(autoagent_core STATIC
    src/core/AgentProtocol.cpp
)
target_include_directories(autoagent_core PUBLIC src)

if(MSVC)
    target_compile_options(autoagent_core PRIVATE /W4 /utf-8)
else()
    target_compile_options(autoagent_core PRIVATE -Wall -Wextra -O2)
endif()

add_executable(verify_agent_core
    tools/verify_agent_core.cpp
)
target_link_libraries(verify_agent_core PRIVATE autoagent_core)
