cmake_minimum_required(VERSION 3.13)
project(thirstr_mldsa C)
# EN-24 PQ-01: one compilation unit (the wrapper includes the whole mldsa-native C tree).
add_library(thirstr_mldsa SHARED ../cpp/thirstr_mldsa.c src/main/cpp/thirstr_mldsa_jni.c)
target_include_directories(thirstr_mldsa PRIVATE ../cpp ../cpp/mldsa)
target_compile_options(thirstr_mldsa PRIVATE -O3 -fvisibility=hidden)
target_link_options(thirstr_mldsa PRIVATE "-Wl,-z,max-page-size=16384")
