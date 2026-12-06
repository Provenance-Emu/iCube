// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#pragma once

#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

// True when the emulator core's own loader accepts the `.dol` or `.elf` at `path` (UTF-8): the
// check a boot makes before it starts the program. The library lists any file with one of those
// extensions, so this is what tells a program from a file that is only named like one.
bool DOLHomebrewProgramIsLoadable(const char* path);

#ifdef __cplusplus
}
#endif
