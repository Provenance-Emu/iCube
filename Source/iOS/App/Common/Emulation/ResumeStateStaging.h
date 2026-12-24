// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#pragma once

#include <cerrno>
#include <copyfile.h>
#include <sys/clonefile.h>
#include <sys/stat.h>
#include <unistd.h>

// Stage a snapshot beside the resume file. The caller rechecks the session before renaming it.
inline bool DOLStageResumeState(const char* source, const char* temporary,
                                decltype(&clonefile) clone = clonefile)
{
  struct stat info{};
  if (lstat(source, &info) != 0 || !S_ISREG(info.st_mode))
    return false;

  // APFS shares the data until either file changes. A hard link would couple future writes.
  if (clone(source, temporary, 0) == 0)
    return true;
  if (errno != ENOTSUP && errno != EXDEV)
    return false;

  // Cross-volume and non-cloning filesystems still need an independent snapshot.
  if (copyfile(source, temporary, nullptr, COPYFILE_DATA | COPYFILE_EXCL) == 0)
    return true;
  if (errno != EEXIST)
    unlink(temporary);
  return false;
}
