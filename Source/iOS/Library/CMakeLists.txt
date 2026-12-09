add_library(dolphin SHARED
  Host.mm
  HostQueue.h
  HostQueue.mm
)

set_target_properties(dolphin PROPERTIES
  LINK_FLAGS "-Wl,-all_load"
)

# An instrumented core (DOL_PGO=generate) exports the calls the app drives the profile runtime with.
# BuildiOSXCFramework.py sets this; the linker flags are not visible as a variable here.
if(DOLPHIN_PGO_GENERATE)
  target_sources(dolphin PRIVATE PGOExports.c)
endif()

# dsymutil runs after linking. Keep the native object produced from LTO bitcode
# so the debug map still points to Dolphin's optimized code when it runs.
if(APPLE)
  target_link_options(dolphin PRIVATE "LINKER:-object_path_lto,${CMAKE_CURRENT_BINARY_DIR}/dolphin-lto.o")
endif()

target_link_libraries(dolphin
PUBLIC
  common
  core
  uicommon
)

# Second-pass link from BuildiOSXCFramework.py: a generated list of third-party weak symbols
# (fmt, glslang, SPIRV, ImGui, libc++) to keep private so dyld cannot coalesce them with
# another core framework's copies. Dolphin's own symbols stay exported for the PVDolphin bridge.
if(DOLPHIN_UNEXPORTED_SYMBOLS_LIST)
  target_link_options(dolphin PRIVATE "LINKER:-unexported_symbols_list,${DOLPHIN_UNEXPORTED_SYMBOLS_LIST}")
  set_property(TARGET dolphin APPEND PROPERTY LINK_DEPENDS "${DOLPHIN_UNEXPORTED_SYMBOLS_LIST}")
endif()
