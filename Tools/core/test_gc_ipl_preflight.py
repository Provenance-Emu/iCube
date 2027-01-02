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


COORDINATOR = "iOS/App/Common/Emulation/EmulationCoordinator.mm"


class IPLPreflightTest(unittest.TestCase):
    def test_actions(self):
        alert = section(COORDINATOR, "- (void)presentMissingGCIPLAlert", "- (void)startAdaptiveClock")
        self.assertNotIn("setMainSkipIPL", alert)
        self.assertIn("if (canBootDisc)", alert.split('@"Boot Game Directly"')[0])
        before_window = alert.split("UIWindow* window")[0]
        self.assertIn("!mainScene ||", before_window)
        self.assertIn("completion(NO)", before_window)
        self.assertNotIn("completion(YES)", before_window)
        direct = alert.split('@"Boot Game Directly"')[1].split('@"Learn More"')[0]
        self.assertIn("completion(YES)", direct)
        cancel = alert.split('@"Cancel"')[1]
        self.assertIn("if (!finish())", cancel)
        self.assertIn("UISceneDidDisconnectNotification", alert)
        self.assertIn("DOLEmulationWillStartNotification", alert)
        self.assertIn("completion(NO)", cancel)
        decision = section(COORDINATOR, "if (!direct)", "__block CGFloat renderSurfaceScale")
        cancel, retry = decision.split("dispatch_async")
        self.assertIn("DOLEmulationDidEndNotification", cancel)
        self.assertIn("finishCoreDrain:syncGeneration", cancel)
        self.assertIn("skipIPLOnce:YES", retry)
        self.assertIn("prepared:std::move(boot)", retry)


    def test_worker_ownership(self):
        worker = section(COORDINATOR, "- (void)emulationLoopWithBootParameter:", "auto local_boot =")
        setup, host = worker.split("DOLHostQueueRunSync(^{")
        self.assertIn("__block std::unique_ptr<BootParameters> boot = std::move(prepared)", setup)
        self.assertLess(setup.index("waitForLocalIO"), setup.index("MissingDiscIPL"))
        self.assertNotIn("std::move(prepared)", host)
        self.assertIn("if (!preflight && !boot)", host)

    def test_disc_region(self):
        guard = section(COORDINATOR, "// A BIOS imported", "if (![ICubeCloudSyncBootGate")
        guard = """std::unique_ptr<BootParameters> boot;
        bool skipIPLOnce = false, needsDefaultISO = false;
        enum { EmulationBootTypeFile, EmulationBootTypeGCIPL };
        struct { int bootType = EmulationBootTypeFile; } bootParameter;
        if (menuBoot) bootParameter.bootType = EmulationBootTypeGCIPL;
        """ + guard
        guard = guard.replace("[bootParameter generateDolphinBootParameter]", "generate()")
        guard += "prompt = missingIPL;"
        guard = guard.replace("[DOLGameCubeBIOSInstaller adoptFromSoftwareFolder]", "adopt()")
        lookup = section("Core/Core/Config/MainSettings.cpp", "std::string GetBootROMPath(", "\n}")
        constructor = section("Core/Core/Boot/Boot.cpp", "BootParameters::IPL::IPL(", "\n}")
        code = PROBE.replace("// LOOKUP", lookup + "\n}").replace("// IPL", constructor + "\n}")
        override = section(COORDINATOR, "const auto iplLayer =", "if (bootAccepted)")
        code = code.replace("// OVERRIDE", override.replace(
            "BootManager::BootCore(system, std::move(local_boot), wsi)", "boot()"))
        helper = section(COORDINATOR, "static bool MissingDiscIPL", "- (void)runEmulationWithBootParameter:")
        code = code.replace("// HELPER", helper)
        self.assertIn("HLE_BS2 = True", (ROOT / "Data/Sys/GameSettings/GC3.ini").read_text())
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
#include <optional>
#include <strings.h>
#include <vector>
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
struct Key {
  bool GetDefaultValue() const { return true; }
  int GetLocation() const { return 0; }
} MAIN_SKIP_IPL;
enum class LayerType { Base, CurrentRun, Netplay, Movie };
template<class T> LayerType GetActiveLayerForConfig(T) { return LayerType::Base; }
struct Layer {
  std::optional<std::string> value;
  template<class T> auto Get(int) { return value; }
};
auto layer = std::make_shared<Layer>();
auto GetLayer(LayerType) { return layer; }
void SetCurrent(Key, bool value) { layer->value = value ? "True" : "False"; }
void Set(LayerType, int, std::string value) { layer->value = value; }
void DeleteKey(LayerType, Key) { layer->value.reset(); }
bool Get(Key) { return layer->value.value_or("False") != "False"; }
struct Fallback { Region GetDefaultValue() const { return Region::USA; } } MAIN_FALLBACK_REGION;
Region Get(Fallback) { return Region::PAL; }
std::string GetDirectoryForRegion(Region r) { return r == Region::PAL ? "EUR" : "USA"; }
// LOOKUP
}
namespace ExpansionInterface::CEXIIPL {
bool HasIPLDump() { return File::Exists("User/GC/USA/IPL.bin"); }
}
struct Volume {
  Platform platform = Platform::GameCubeDisc;
  Region region = Region::PAL;
  std::string GetGameID() const { return "GC3P78"; }
  std::optional<unsigned> GetRevision() const { return {}; }
  Platform GetVolumeType() const { return platform; }
  Region GetRegion() const { return region; }
} volume;
namespace DiscIO { using Volume = ::Volume; }
namespace Common {
struct IniFile {
  struct Section {
    std::string name, key;
    int value;
    auto GetName() const { return name; }
    bool Exists(std::string k) const { return k == key; }
    auto GetValues() const { return std::vector{std::pair{key, value}}; }
    template<class T> void Get(std::string k, T* v, T fallback) const {
      assert(Exists(k));
      *v = value < 0 ? fallback : static_cast<T>(value);
    }
  };
  std::vector<Section> entries;
  auto GetSections() const { return entries; }
};
}
namespace SConfig {
Common::IniFile local, global;
auto LoadLocalGameIni(std::string, unsigned) { return local; }
auto LoadDefaultGameIni(std::string, unsigned) { return global; }
}
struct BootParameters {
  struct Disc { Volume* volume; };
  struct IPL { explicit IPL(Region); std::string path; Region region; };
  std::variant<Disc, IPL> parameters{Disc{&volume}};
};
// IPL
// HELPER
int reads = 0;
bool prompt = false;
bool menuBoot = false;
auto generate() {
  ++reads;
  auto result = std::make_unique<BootParameters>();
  if (menuBoot) result->parameters = BootParameters::IPL{Region::PAL};
  return result;
}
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
void retry(bool skipIPLOnce, bool accepted, bool replaced) {
  auto before = Config::layer->value;
  bool bootAccepted = false;
  auto boot = [&] {
    assert(Config::Get(Config::MAIN_SKIP_IPL) == (skipIPLOnce || before.value_or("False") != "False"));
    if (replaced) Config::layer = std::make_shared<Config::Layer>();
    return accepted;
  };
  // OVERRIDE
  assert(bootAccepted == accepted);
  assert(Config::layer->value == (replaced ? std::nullopt : before));
}
int main() {
  for (bool accepted : {false, true}) {
    retry(false, accepted, false);
    retry(true, accepted, false);
    Config::layer->value = "bad";
    retry(true, accepted, false);
    Config::layer->value = "False";
    retry(true, accepted, false);
    Config::layer->value = "True";
    retry(true, accepted, true);
  }
  check(); assert(prompt);
  install("User/GC/USA");
  check(); assert(prompt && "USA BIOS cannot boot PAL disc");
  SConfig::global.entries = {{"Core", "HLE_BS2", true}};
  check(); assert(!prompt);
  SConfig::local.entries = {{"Dolphin.Core", "SkipIPL", false}};
  check(); assert(prompt);
  SConfig::global.entries.clear();
  Config::layer->value = "True";
  check(); assert(prompt && "local menu override wins over global direct boot");
  SConfig::local.entries = {{"Dolphin.core", "SkipIPL", false}};
  check(); assert(prompt);
  SConfig::local.entries = {{"Dolphin.Core.extra", "SkipIPL", false}};
  check(); assert(prompt);
  SConfig::local.entries = {{"Core", "hle_bs2", false}};
  check(); assert(!prompt);
  SConfig::local.entries = {{"dolphin.Core", "SkipIPL", false}};
  check(); assert(!prompt);
  Config::layer->value.reset();
  SConfig::local.entries = {{"Core", "SkipIPL", -1}};
  check(); assert(!prompt);
  SConfig::local.entries.clear();
  volume.region = Region::USA;
  check(); assert(!prompt);
  volume.region = Region::Unknown;
  check(); assert(prompt);
  SConfig::local.entries = {{"Core", "FallbackRegion", static_cast<int>(Region::USA)}};
  check(); assert(!prompt);
  SConfig::local.entries.clear();
  install("Sys/GC/EUR");
  check(); assert(!prompt);
  std::filesystem::remove("Sys/GC/EUR/IPL.bin");
  menuBoot = true;
  Config::layer->value = "True";
  check(); assert(prompt);
  Config::layer->value.reset();
  menuBoot = false;
  volume.platform = Platform::WiiDisc;
  check(); assert(!prompt);
  volume.platform = Platform::GameCubeDisc;
  available = true;
  check(); assert(!prompt && File::Exists("User/GC/EUR/IPL.bin"));
  menuBoot = true;
  check(); assert(!prompt);
  menuBoot = false;
  Config::layer->value = "True";
  reads = 0;
  check(); assert(!prompt && reads == 1);
}
"""

if __name__ == "__main__":
    unittest.main()
