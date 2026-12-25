cmake_minimum_required(VERSION 3.20)
project(macrdp LANGUAGES C OBJC)

set(CMAKE_OSX_DEPLOYMENT_TARGET "14.0" CACHE STRING "Oldest macOS supported")
set(CMAKE_C_STANDARD 11)
set(CMAKE_OBJC_STANDARD 11)

find_package(PkgConfig REQUIRED)
# OpenSSL for the viewer's TLS (FreeRDP uses the same one).
if(NOT OPENSSL_ROOT_DIR)
  execute_process(COMMAND brew --prefix openssl@3 OUTPUT_VARIABLE _brew_openssl
                  OUTPUT_STRIP_TRAILING_WHITESPACE ERROR_QUIET)
  if(_brew_openssl)
    set(OPENSSL_ROOT_DIR "${_brew_openssl}")
  endif()
endif()
find_package(OpenSSL 3 REQUIRED)
pkg_check_modules(FREERDP REQUIRED IMPORTED_TARGET freerdp3 freerdp-server3 winpr3)

add_executable(macrdp
  server/main.m
  server/audio.m
  server/peer.m
  server/capture.m
  server/clipboard.m
  server/cursor.m
  server/avc444.m
  server/h264join.c
  server/encoder.m
  server/rfx.m
  server/input.m
  server/gestures.m
  server/auth.m
  server/ask.m
  server/askcode.c
  server/vdisplay.m
  server/app.m
  server/settings.c
  server/planar.m
  server/viewer.m
  server/viewerencoder.m
  server/viewerlink.m
  transport/crypto_openssl.c
  transport/dgram.c
  transport/dglink.c
  transport/fec.c
  server/modes.m
  server/guide.m
  server/remoteapps.m
  server/windowstream.m
  server/direct.m
  server/slider.m
  server/appaudio.m
  server/agent.m
  server/latencyclock.m
)

target_compile_options(macrdp PRIVATE -fobjc-arc -Wall -Wextra -Wno-unused-parameter
  -Wno-unused-result)
target_link_libraries(macrdp PRIVATE
  PkgConfig::FREERDP
  OpenSSL::SSL
  OpenSSL::Crypto
  "-framework Foundation"
  "-framework AppKit"
  "-framework QuartzCore"
  "-framework CoreGraphics"
  "-framework CoreMedia"
  "-framework CoreVideo"
  "-framework VideoToolbox"
  "-framework ScreenCaptureKit"
  "-framework IOSurface"
  "-framework ApplicationServices"
  "-framework OpenDirectory"
  "-framework ImageIO"
  compression
)

install(TARGETS macrdp RUNTIME DESTINATION bin)

# Headless test client used by CI.
pkg_check_modules(FREERDP_CLIENT REQUIRED IMPORTED_TARGET freerdp-client3 freerdp3 winpr3)
add_executable(rdptest tools/rdptest.c)
target_include_directories(rdptest PRIVATE tools)
target_compile_options(rdptest PRIVATE -Wall -Wno-unused-parameter)
target_link_libraries(rdptest PRIVATE PkgConfig::FREERDP_CLIENT)

# Capture latency benchmark.
add_executable(capturebench tools/capturebench.m)
target_include_directories(capturebench PRIVATE tools)
target_compile_options(capturebench PRIVATE -fobjc-arc -Wall -Wno-unused-parameter)
target_link_libraries(capturebench PRIVATE
  "-framework AppKit"
  "-framework QuartzCore"
  "-framework CoreMedia"
  "-framework CoreVideo"
  "-framework IOSurface"
  "-framework ScreenCaptureKit"
)

# How AVC444's two pictures behave in one VideoToolbox session.
add_executable(avc444probe tools/avc444probe.m)
target_compile_options(avc444probe PRIVATE -fobjc-arc -Wall -Wno-unused-parameter)
target_link_libraries(avc444probe PRIVATE
  PkgConfig::FREERDP
  "-framework Foundation"
  "-framework CoreGraphics"
  "-framework CoreText"
  "-framework CoreMedia"
  "-framework CoreVideo"
  "-framework VideoToolbox"
)

# What the RemoteFX encoder sends while the screen moves and once still.
add_executable(rfxbench tools/rfxbench.m server/rfx.m server/planar.m server/encoder.m)
target_include_directories(rfxbench PRIVATE server)
target_compile_options(rfxbench PRIVATE -fobjc-arc -Wall -Wno-unused-parameter)
target_link_libraries(rfxbench PRIVATE
  PkgConfig::FREERDP
  "-framework Foundation"
  "-framework CoreGraphics"
  "-framework CoreText"
  "-framework CoreMedia"
  "-framework CoreVideo"
  "-framework VideoToolbox"
)

# Whether macrdp's virtual display works here.
add_executable(vdisplayprobe tools/vdisplayprobe.m server/vdisplay.m)
target_include_directories(vdisplayprobe PRIVATE server)
target_compile_options(vdisplayprobe PRIVATE -fobjc-arc -Wall -Wno-unused-parameter)
target_link_libraries(vdisplayprobe PRIVATE
  "-framework AppKit"
  "-framework Foundation"
  "-framework CoreGraphics"
  "-framework ScreenCaptureKit"
)

# What this Mac's video encoders do: H.264 against HEVC, low latency or not.
# Shipped in the app, behind the menu's Test the Video Encoder.
add_executable(vtbench tools/vtbench.m)
target_compile_options(vtbench PRIVATE -fobjc-arc -Wall -Wno-unused-parameter)
target_link_libraries(vtbench PRIVATE
  "-framework Foundation"
  "-framework CoreGraphics"
  "-framework CoreText"
  "-framework CoreMedia"
  "-framework CoreVideo"
  "-framework VideoToolbox"
)
