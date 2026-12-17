add_library(videometal
  MRCHelpers.h
  MTLBoundingBox.mm
  MTLBoundingBox.h
  MTLGfx.mm
  MTLGfx.h
  MTLMain.mm
  MTLObjectCache.h
  MTLObjectCache.mm
  MTLPerfQuery.mm
  MTLPerfQuery.h
  MTLPipeline.mm
  MTLPipeline.h
  MTLShader.mm
  MTLShader.h
  MTLStateTracker.mm
  MTLStateTracker.h
  MTLTexture.mm
  MTLTexture.h
  MTLUtil.mm
  MTLUtil.h
  MTLVertexFormat.mm
  MTLVertexFormat.h
  MTLVertexManager.mm
  MTLVertexManager.h
  VideoBackend.h
)

# iCube: this (upstream) backend intentionally uses the pre-16 Metal reflection API
# (MTLArgument/MTLArgumentType/vertexArguments/MTLPipelineOptionArgumentInfo), which Apple deprecated
# at iOS/tvOS 16 in favor of MTLBinding — but upstream Dolphin still targets it for old-OS support, so
# we don't migrate ahead of upstream (it would also need @available branches below our deploy floor).
# It also memset/memcpy's a few POD-ish pipeline-id structs. Silence that noise locally rather than
# touching the upstream sources.
target_compile_options(videometal PRIVATE -Wno-deprecated-declarations -Wno-nontrivial-memcall)

find_library(METAL_LIBRARY Metal)
find_library(QUARTZCORE_LIBRARY QuartzCore)

target_link_libraries(videometal
PUBLIC
  common
  videocommon
PRIVATE
  spirv_cross
  ${FOUNDATION_LIBRARY}
  ${METAL_LIBRARY}
  ${QUARTZCORE_LIBRARY}
)

target_compile_options(videometal PRIVATE -fno-objc-arc)

# iCube: MetalFX spatial upscaling of the picture to the screen, on iOS and tvOS devices. Neither
# simulator SDK has MetalFX.framework, so the EXISTS test leaves it out there (and with an SDK too
# old to ship it). Defining ICUBE_METALFX here and only here keeps what is compiled in and what is
# linked in step.
#
# iOS: MetalFX is iOS 16+, below our iOS 17 floor, so a plain link is safe.
#
# tvOS: Apple TV gained MetalFX in tvOS 27.2 (the SDK declares MTLFXSpatialScalerDescriptor at tvOS 27.2), far above our
# tvOS 17 floor, and Apple TVs on tvOS 26 must still launch. So on tvOS:
#  - the framework is WEAK linked, so PVlibDolphin gets LC_LOAD_WEAK_DYLIB and dyld starts the app
#    when MetalFX.framework is missing (its symbols are then null instead of a launch crash);
#  - every MetalFX call in MTLSpatialUpscaler.mm is behind @available(tvOS 27.2), because older
#    tvOS builds can carry a MetalFX that isn't supported there (iFly's IFLY-8: an Apple TV HD on
#    26.6.1 hung inside MetalFX);
#  - MTLSpatialUpscaler.mm is compiled with -fno-autolink. With clang modules on, its
#    #include <MetalFX/MetalFX.h> would record an autolink (LC_LINKER_OPTION "-framework MetalFX")
#    in the object, and the linker could bind that one strongly next to -weak_framework.
# The weak link sits on PVlibDolphin's own link (the dolphin SHARED library in
# Source/iOS/Library, which pulls in this static library's link items): that dylib is the only
# image that references MetalFX. The app itself only looks the class up by name
# (DOLConfigBridge.gfxMetalFXSpatialUpscaleSupported), so it needs no link of its own.
# Tools/release-audit/check_device_core.py fails CI if the tvOS core loads MetalFX strongly or not
# at all, and check_embedded_frameworks.py does the same for the archived app.
if(CMAKE_SYSTEM_NAME MATCHES "^(iOS|tvOS)$" AND EXISTS "${CMAKE_OSX_SYSROOT}/System/Library/Frameworks/MetalFX.framework")
  target_sources(videometal PRIVATE MTLSpatialUpscaler.mm MTLSpatialUpscaler.h)
  target_compile_definitions(videometal PRIVATE ICUBE_METALFX)
  # find_library can't see MetalFX through the ios-cmake sysroot setup; name the framework.
  if(CMAKE_SYSTEM_NAME STREQUAL "tvOS")
    set_source_files_properties(MTLSpatialUpscaler.mm PROPERTIES COMPILE_OPTIONS "-fno-autolink")
    target_link_libraries(videometal PRIVATE "-weak_framework MetalFX")
  else()
    target_link_libraries(videometal PRIVATE "-framework MetalFX")
  endif()
endif()
