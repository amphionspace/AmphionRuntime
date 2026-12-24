cmake_minimum_required(VERSION 3.13.0)
project(amphion_asr_native)

set(CMAKE_CXX_STANDARD 17)
set(NATIVERENDER_ROOT_PATH ${CMAKE_CURRENT_SOURCE_DIR})

if(DEFINED PACKAGE_FIND_FILE)
  include(${PACKAGE_FIND_FILE})
endif()

include_directories(${NATIVERENDER_ROOT_PATH})
include_directories(
  ${CMAKE_CURRENT_SOURCE_DIR}/../../../../../../tts/harmony/sdk/src/main/cpp/third_party/onnxruntime/include
  ${CMAKE_CURRENT_SOURCE_DIR}/../../../../../../third_party/.derived/sherpa-onnx
  ${CMAKE_CURRENT_SOURCE_DIR}/../../../../../native/audio-processing/include)

add_library(amphion_asr SHARED napi_init.cpp target_speaker_enhancer.cpp speaker_turn_segmenter.cpp agc_bridge.cpp lac_person_ner.cpp sortformer_diarization.cpp mindspore_probe.cpp ort_probe.cpp)
set_source_files_properties(sortformer_diarization.cpp PROPERTIES COMPILE_OPTIONS "-O2")

add_library(sherpa_onnx_c_api SHARED IMPORTED)
set_target_properties(sherpa_onnx_c_api PROPERTIES
  IMPORTED_LOCATION ${CMAKE_CURRENT_SOURCE_DIR}/libs/${OHOS_ARCH}/libsherpa-onnx-c-api.so)

add_library(onnxruntime SHARED IMPORTED)
set_target_properties(onnxruntime PROPERTIES
  IMPORTED_LOCATION ${CMAKE_CURRENT_SOURCE_DIR}/libs/${OHOS_ARCH}/libonnxruntime.so)

add_library(amphion_audio_processing SHARED IMPORTED)
set_target_properties(amphion_audio_processing PROPERTIES
  IMPORTED_LOCATION ${CMAKE_CURRENT_SOURCE_DIR}/libs/${OHOS_ARCH}/libamphion_audio_processing.so)

# libmindspore_lite_ndk.so is the system MindSpore Lite runtime; it reaches the
# NNRt accelerators the Community speaker encoder may run on. Linking it adds no
# model: the ORT session stays the default and the MindIR path is opt-in.
target_link_libraries(amphion_asr PUBLIC libace_napi.z.so libhilog_ndk.z.so librawfile.z.so libqos.so
  libmindspore_lite_ndk.so sherpa_onnx_c_api onnxruntime amphion_audio_processing)

if(DEFINED ENV{AMPHION_KNF_BUILD_ROOT})
  set(V137_KNF_BUILD_ROOT "$ENV{AMPHION_KNF_BUILD_ROOT}" CACHE PATH "Pinned Kaldi native fbank build")
else()
  set(V137_KNF_BUILD_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../../../../../../third_party/.derived/sherpa-onnx-f3b1a9da8d6e-ec903c543fd3/build-ohos-arm64-v8a-local4" CACHE PATH "Pinned Kaldi native fbank build")
endif()
# Resident V95 target-speaker backend with independent incremental stream caches.
add_library(v139 SHARED v139/profile_napi.cpp)
get_filename_component(V139_SHERPA_SOURCE_ROOT "${V137_KNF_BUILD_ROOT}/.." ABSOLUTE)
target_include_directories(v139 BEFORE PRIVATE
  "${V139_SHERPA_SOURCE_ROOT}"
  "${V137_KNF_BUILD_ROOT}/_deps/kaldi_native_fbank-src"
  "${V137_KNF_BUILD_ROOT}/_deps/simple-sentencepiece-src")
target_compile_options(v139 PRIVATE -O2)
target_link_libraries(v139 PRIVATE libace_napi.z.so libhilog_ndk.z.so onnxruntime
  "${V137_KNF_BUILD_ROOT}/lib/libsherpa-onnx-core.a"
  "${V137_KNF_BUILD_ROOT}/lib/libssentencepiece_core.a"
  "${V137_KNF_BUILD_ROOT}/lib/libkaldi-native-fbank-core.a"
  "${V137_KNF_BUILD_ROOT}/lib/libkissfft-float.a")
