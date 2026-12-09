// iCube PGO flush shim — see PGOFlush.h.
//
// The __llvm_profile_* runtime is linked into the PVlibDolphin dylib ONLY when it is built with
// -fprofile-generate (DOL_PGO=generate). In a normal shipping build those symbols do not exist
// anywhere, so we MUST NOT create a link-time reference to them — a plain extern (even
// __attribute__((weak_import))) still link-errors with "Undefined symbol ___llvm_profile_*",
// because weak_import only relaxes weak-linking against a dylib that actually exports the symbol,
// not against a symbol that is entirely absent (it comes from a static archive when instrumented).
//
// Solution: resolve the symbols at RUNTIME via dlsym(RTLD_DEFAULT, …). No link-time dependency at
// all — the app links cleanly in every configuration. When the loaded image is instrumented, dlsym
// finds the functions; otherwise it returns NULL and every entry point is a safe no-op. This also
// needs zero coordination between the (separate) xcframework build and the app build.

#include "PGOFlush.h"

#include <dlfcn.h>
#include <pthread.h>

// dlsym takes the C symbol name WITHOUT the leading underscore the assembler adds, i.e. the name
// exactly as written in C source. The C function __llvm_profile_write_file becomes the Mach-O
// symbol ___llvm_profile_write_file; dlsym("__llvm_profile_write_file") looks it up correctly.
typedef int (*icube_llvm_write_file_fn)(void);
typedef void (*icube_llvm_set_filename_fn)(const char*);

// Resolve __llvm_profile_write_file once per process. dlsym(RTLD_DEFAULT, ...) for a symbol that
// is absent (every shipping build) walks the export trie of every loaded image before returning
// NULL, and ICubePGOFlush runs on the main thread at every background entry and at exit. MetricKit
// CPU reports then landed on this lookup (ICUBE-CM). The loaded images, and so the answer, do not
// change after launch, so cache it.
static icube_llvm_write_file_fn s_write_file;
static pthread_once_t s_write_file_once = PTHREAD_ONCE_INIT;

static void ICubePGOResolveWriteFile(void)
{
  // The core exports icube_pgo_write_file (Source/iOS/Library/PGOExports.c): the runtime's own
  // symbol is hidden inside the dylib. The second lookup is for a core built before that.
  s_write_file = (icube_llvm_write_file_fn)dlsym(RTLD_DEFAULT, "icube_pgo_write_file");
  if (!s_write_file)
    s_write_file = (icube_llvm_write_file_fn)dlsym(RTLD_DEFAULT, "__llvm_profile_write_file");
}

static icube_llvm_write_file_fn ICubePGOWriteFileFn(void)
{
  pthread_once(&s_write_file_once, ICubePGOResolveWriteFile);
  return s_write_file;
}

void ICubePGOSetPath(const char* path)
{
  if (!path)
    return;
  icube_llvm_set_filename_fn set_filename =
      (icube_llvm_set_filename_fn)dlsym(RTLD_DEFAULT, "icube_pgo_set_filename");
  if (!set_filename)
    set_filename = (icube_llvm_set_filename_fn)dlsym(RTLD_DEFAULT, "__llvm_profile_set_filename");
  if (set_filename)
    set_filename(path);
}

int ICubePGOFlush(void)
{
  icube_llvm_write_file_fn write_file = ICubePGOWriteFileFn();
  if (!write_file)
    return -1;  // not an instrumented build
  return write_file();
}

int ICubePGOAvailable(void)
{
  return ICubePGOWriteFileFn() != 0;
}
