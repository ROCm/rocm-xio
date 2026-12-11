cmake_minimum_required(VERSION 3.21)
project(nvme_oneshot HIP CXX)
find_package(hip REQUIRED)

add_executable(nvme_oneshot nvme_oneshot.hip)
target_include_directories(nvme_oneshot PRIVATE
    ${CMAKE_SOURCE_DIR}/../../../src/include
    ${CMAKE_SOURCE_DIR}/../../../src/common)
set_target_properties(nvme_oneshot PROPERTIES
    HIP_ARCHITECTURES "gfx1250")
target_link_libraries(nvme_oneshot hip::host)
