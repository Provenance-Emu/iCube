// The profile runtime's own entry points come from a static archive with hidden visibility, so
// they are local symbols in the dylib and the app's dlsym() cannot find them. These are exported
// and call through.
// Only compiled into an instrumented core (DOL_PGO=generate): see CMakeLists.txt.

int __llvm_profile_write_file(void);
void __llvm_profile_set_filename(const char* filename);
void __llvm_profile_reset_counters(void);

__attribute__((visibility("default"), used)) int icube_pgo_write_file(void)
{
  return __llvm_profile_write_file();
}

__attribute__((visibility("default"), used)) void icube_pgo_set_filename(const char* filename)
{
  __llvm_profile_set_filename(filename);
}

__attribute__((visibility("default"), used)) void icube_pgo_reset_counters(void)
{
  __llvm_profile_reset_counters();
}
