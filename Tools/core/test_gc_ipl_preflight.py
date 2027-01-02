"""Exercise iCube's preflight with Dolphin's region-specific IPL path lookup."""
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


def section(path, start, end):
    source = (ROOT / "Source" / path).read_text()
    begin = source.index(start)
    return source[begin:source.index(end, begin)]


class IPLPreflightTest(unittest.TestCase):
    def test_disc_region(self):
        guard = section("iOS/App/Common/Emulation/EmulationCoordinator.mm",
                        "// iCube: pre-detect the", "NSMutableDictionary* willStartInfo")
        guard = guard.replace("[bootParameter generateDolphinBootParameter]", "generate()")
        guard = guard.replace("[self presentMissingGCIPLAlertForBootParameter:bootParameter]",
                              "prompt = true")
        guard = guard.replace("[DOLGameCubeBIOSInstaller adoptFromSoftwareFolder]", "adopt()")
        lookup = section("Core/Core/Config/MainSettings.cpp", "std::string GetBootROMPath(", "\n}")
        constructor = section("Core/Core/Boot/Boot.cpp", "BootParameters::IPL::IPL(", "\n}")
        code = PROBE.replace("// LOOKUP", lookup + "\n}").replace("// IPL", constructor + "\n}")
        with tempfile.TemporaryDirectory() as tmp:
            exe = Path(tmp) / "probe"
            subprocess.run(["c++", "-std=c++20", "-x", "c++", "-", "-o", exe],
                           input=code.replace("// GUARD", guard), text=True, check=True)
            subprocess.run([exe], cwd=tmp, check=True)


PROBE = r"""
#include <cassert>
#include <filesystem>
#include <fstream>
#include <memory>
#include <variant>
#define DIR_SEP "/"
#define GC_IPL "IPL.bin"
#define GC_SYS_DIR "GC"
constexpr int D_GCUSER_IDX = 0;
namespace File {
std::string GetUserPath(int) { return "User/GC"; }
std::string GetSysDirectory() { return "Sys/"; }
bool Exists(const std::string& path) { return std::filesystem::exists(path); }
}
namespace DiscIO {
enum class Region { Unknown, USA, PAL };
enum class Platform { GameCubeDisc, WiiDisc };
}
using DiscIO::Region;
using DiscIO::Platform;
namespace Config {
bool MAIN_SKIP_IPL = false;
Region MAIN_FALLBACK_REGION = Region::PAL;
template<class T> T Get(T value) { return value; }
std::string GetDirectoryForRegion(Region r) { return r == Region::PAL ? "EUR" : "USA"; }
// LOOKUP
}
namespace ExpansionInterface::CEXIIPL {
bool HasIPLDump() { return File::Exists("User/GC/USA/IPL.bin"); }
}
struct Volume {
  Platform platform = Platform::GameCubeDisc;
  Region region = Region::PAL;
  Platform GetVolumeType() const { return platform; }
  Region GetRegion() const { return region; }
} volume;
struct BootParameters {
  struct Disc { Volume* volume; };
  struct IPL { explicit IPL(Region); std::string path; Region region; };
  std::variant<Disc, IPL> parameters{Disc{&volume}};
};
// IPL
int reads = 0;
bool prompt = false;
auto generate() { ++reads; return std::make_unique<BootParameters>(); }
bool available = false;
void install(std::string dir);
bool adopt() {
  if (available) install("User/GC/EUR");
  return available;
}
void check() {
  prompt = false;
  // GUARD
}
void install(std::string dir) {
  std::filesystem::create_directories(dir);
  std::ofstream(dir + "/IPL.bin").put('x');
}
int main() {
  check(); assert(prompt);
  install("User/GC/USA");
  check(); assert(prompt && "USA BIOS cannot boot PAL disc");
  volume.region = Region::USA;
  check(); assert(!prompt);
  volume.region = Region::Unknown;
  check(); assert(prompt);
  install("Sys/GC/EUR");
  check(); assert(!prompt);
  std::filesystem::remove("Sys/GC/EUR/IPL.bin");
  volume.platform = Platform::WiiDisc;
  check(); assert(!prompt);
  volume.platform = Platform::GameCubeDisc;
  available = true;
  check(); assert(!prompt && File::Exists("User/GC/EUR/IPL.bin"));
  Config::MAIN_SKIP_IPL = true;
  reads = 0;
  check(); assert(!prompt && reads == 0);
}
"""

if __name__ == "__main__":
    unittest.main()
