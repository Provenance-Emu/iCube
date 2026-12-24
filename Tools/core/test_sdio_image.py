"""Exercise the SD slot's restore/open paths with the real image formatter and IOFile."""
from pathlib import Path
import errno
import subprocess
import tempfile
import unittest


class SDImageTests(unittest.TestCase):
    def test_restore_and_format(self):
        core = Path(__file__).resolve().parents[2] / "Source/Core"
        slot = (core / "Core/IOS/SDIO/SDIOSlot0.cpp").read_text()
        restore = slot[slot.index("void SDIOSlot0Device::DoState"):
                       slot.index("std::optional<IPCReply> SDIOSlot0Device::Open(")]
        opening = slot[slot.index("std::optional<IPCReply> SDIOSlot0Device::Open("):
                       slot.index("std::optional<IPCReply> SDIOSlot0Device::IOCtl(")]
        status = slot[slot.index("IPCReply SDIOSlot0Device::GetStatus("):
                      slot.index("IPCReply SDIOSlot0Device::GetOCRegister(")]
        reset = slot[slot.index("IPCReply SDIOSlot0Device::ResetCard("):
                     slot.index("IPCReply SDIOSlot0Device::SetClk(")]
        ocr = slot[slot.index("u32 SDIOSlot0Device::GetOCRegister() const"):
                   slot.index("std::array<u32, 4> SDIOSlot0Device::GetCSDv1()")]
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            common = root / "Common"
            (common / "Logging").mkdir(parents=True)
            (common / "Logging/Log.h").write_text(
                '#include <cstdio>\n#include <string>\n'
                'namespace Common { inline int LastStrerrorString() { return errno; } '
                'int StrerrorString(int); }\n'
                'template<class... Args> void log_error(const char*, const Args&...) {}\n'
                'inline void log_error(const char* step, const std::string& path, int error) { '
                'std::fprintf(stderr, "%s %s %d\\n", step, path.c_str(), error); }\n'
                '#define ERROR_LOG_FMT(category, ...) log_error(__VA_ARGS__)\n'
            )
            (common / "CommonFuncs.h").touch()
            (common / "FileUtil.h").write_text("namespace File { u64 GetSize(std::FILE*); }\n")
            source = root / "slot.cpp"
            source.write_text(HARNESS.replace("// SLOT", restore + opening + status + reset + ocr))
            subprocess.run(["c++", "-std=c++20", "-I", root, "-I", core, source,
                            core / "Common/IOFile.cpp", core / "Common/SDCardUtil.cpp",
                            "-o", root / "test"], check=True)
            result = subprocess.run([root / "test"], cwd=root, check=True, stderr=subprocess.PIPE, text=True)
            self.assertIn("Cannot stage SD image", result.stderr)
            self.assertIn(f"missing/sd.raw {errno.ENOENT}", result.stderr)
            self.assertEqual(list(root.glob("sd.raw.*")), [])
            image = root / "sd.raw"
            self.assertEqual(image.stat().st_size, 128 * 1024 * 1024)
            # Filesystems may allocate more than the six metadata sectors (e.g. APFS
            # allocates extents around the FATs). The data area should remain sparse.
            self.assertLess(image.stat().st_blocks * 512, image.stat().st_size // 8)
            with image.open("rb") as card:
                def sector(index):
                    card.seek(index * 512)
                    return card.read(512)

                boot = sector(0)
                self.assertEqual(boot[-2:], b"\x55\xaa")
                self.assertEqual(boot, sector(6))
                self.assertEqual(sector(1)[:4], b"RRaA")
                self.assertEqual(sector(1), sector(7))
                fat_size = int.from_bytes(boot[36:40], "little")
                self.assertGreater(fat_size, 0)
                self.assertEqual(sector(32)[:4], b"\xf8\xff\xff\x0f")
                self.assertEqual(sector(32), sector(32 + fat_size))
                for index in (2, 31, 33, 32 + 2 * fat_size, 128 * 2048 - 1):
                    self.assertEqual(sector(index), bytes(512))


HARNESS = r"""
#include <array>
#include <cassert>
#include <cerrno>
#include <filesystem>
#include <optional>
#include "Common/IOFile.h"
#include "Common/SDCardUtil.h"
int restore_error = 0;
namespace Common {
int StrerrorString(int error) { return error; }
}
void capture(const std::string& path, int error) {
  assert(path == "sd.raw");
  restore_error = error;
}
void capture(const std::string&) {}
#define ERROR_LOG_FMT(category, format, ...) capture(__VA_ARGS__)
constexpr int F_WIISDCARDIMAGE_IDX = 0, IPC_SUCCESS = 0;
namespace File {
u64 GetSize(std::FILE*) { return 0; }
std::string GetUserPath(int) { return "sd.raw"; }
}
using IPCReply = int;
struct OpenRequest {};
constexpr u32 IPC_CMD_IOCTL = 6, IPC_CMD_IOCTLV = 7, IOCTL_SENDCMD = 7, IOCTLV_SENDCMD = 7, EVENT_REGISTER = 64;
struct Request {
  u32 command, fd = 7;
  Request(struct System&, u32);
};
struct IOCtlRequest {
  u32 buffer_out{}, command = IPC_CMD_IOCTL, request = IOCTL_SENDCMD, buffer_in_size = 36;
  u32 buffer_in = 100, fd = 7, address = 42;
  IOCtlRequest() = default;
  IOCtlRequest(struct System&, u32 addr) : address(addr) {}
};
namespace Config {
constexpr bool MAIN_WII_SD_CARD = true, MAIN_ALLOW_SD_WRITES = true;
bool Get(bool flag) { return flag; }
}
#define INFO_LOG_FMT(...)
struct System {
  u32 result = 0, registration = EVENT_REGISTER;
  u32 command = IPC_CMD_IOCTL, inputs = 2, headerBytes = 32;
  bool GetPointerForRange(u32 addr, u32 n) {
    return (addr == 42 && n <= headerBytes) || (addr == 200 && n == 24) || (addr == 100 && n == 16);
  }
  u32 Read_U32(u32 addr) {
    switch (addr) {
    case 42 + 12: return IOCTLV_SENDCMD;
    case 42 + 16: return inputs;
    case 42 + 20: return 1;
    case 42 + 24: return 200;
    case 200: return 100;
    case 204: return 36;
    case 100: return registration;
    case 112: return 2;
    default: assert(false); return 0;
    }
  }
  System& GetMemory() { return *this; }
  void Write_U32(u32 value, u32) { result = value; }
};
Request::Request(System& s, u32) : command(s.command) {}
struct PointerWrap {
  bool active;
  bool IsReadMode() const { return true; }
  template<class T> void Do(T&) {}
};
struct Device {
  bool m_is_active = false;
  std::optional<IPCReply> Close(u32) { m_is_active = false; return IPC_SUCCESS; }
  void DoState(PointerWrap& p) { m_is_active = p.active; }
};
// Make a competing opener win exactly between the missing-file check and creation.
struct Card : File::IOFile {
  bool race = false;
  bool Open(const std::string& path, const char* mode) {
    if (!race)
      return File::IOFile::Open(path, mode);
    race = false;
    assert(!File::IOFile::Open(path, mode) && errno == ENOENT);
    assert(Common::SDCardCreate(128, path));
    File::IOFile winner(path, "r+b");
    assert(winner.Seek(10000000, File::SeekOrigin::Begin));
    assert(winner.WriteBytes("wins", 4));
    assert(winner.Close());
    errno = ENOENT;
    return false;
  }
};
struct SDIOSlot0Device : Device {
  Card m_card;
  static constexpr int EVENT_INSERT = 1, EVENT_REMOVE = 2;
  struct Event { int type; IOCtlRequest request; };
  std::optional<Event> m_event;
  bool m_sd_card_inserted = true;
  int replies = 0;
  SDIOSlot0Device& GetEmulationKernel() { return *this; }
  void EnqueueIPCReply(IOCtlRequest request, int type) {
    assert(request.address == 42 && m_is_active);
    assert(type == (m_card.IsOpen() ? EVENT_INSERT : EVENT_REMOVE));
    ++replies;
  }
  void EventNotify();
  System system;
  System& GetSystem() { return system; }
  void InitSDHC() {}
  static constexpr u32 CARD_NOT_EXIST=0, CARD_INITIALIZED=1, CARD_INSERTED=2,
                       CARD_LOCKED=4, CARD_SDHC=8, SDSC_MAX_SIZE=0x7fffffff;
  u32 GetOCRegister() const;
  IPCReply ResetCard(const IOCtlRequest&);
  IPCReply GetStatus(const IOCtlRequest&);
  int m_status{}, m_block_length{}, m_bus_width{}, m_protocol{}, m_sdhc_supported{};
  std::array<int, 1> m_registers{};
  void DoState(PointerWrap&);
  std::optional<IPCReply> Open(const OpenRequest&);
  std::optional<IPCReply> Close(u32);
};
// SLOT
int main() {
  assert(!Common::SDCardCreate(128, "missing/sd.raw"));
  SDIOSlot0Device slot;
  PointerWrap closed{false}, active{true};
  slot.DoState(closed);
  assert(!slot.m_card.IsOpen());
  assert(!restore_error);
  slot.DoState(active);
  assert(restore_error == ENOENT);
  slot.m_status = slot.CARD_INITIALIZED;
  slot.system.result = slot.CARD_INSERTED;
  slot.GetStatus({});
  assert(slot.system.result == slot.CARD_NOT_EXIST);
  assert(!slot.m_card.IsOpen());
  assert(!std::filesystem::exists("sd.raw"));
  slot.m_event = SDIOSlot0Device::Event{slot.EVENT_INSERT, {}};
  slot.EventNotify();
  assert(slot.m_event && slot.replies == 0);
  slot.Open({});
  assert(!slot.m_event && slot.replies == 1);
  slot.EventNotify();
  assert(slot.replies == 1);
  assert(slot.m_card.IsOpen());
  slot.GetStatus({});
  assert(slot.system.result & slot.CARD_INSERTED);
  assert(slot.m_card.Seek(10000000, File::SeekOrigin::Begin));
  assert(slot.m_card.WriteBytes("save", 4));
  slot.DoState(closed);
  assert(!slot.m_card.IsOpen());
  assert(!Common::SDCardCreate(128, "sd.raw"));
  for (int i = 0; i < 8; ++i) {
    slot.DoState(active);
    assert(slot.m_card.Seek(10000000, File::SeekOrigin::Begin));
    char bytes[4];
    assert(slot.m_card.ReadBytes(bytes, 4));
    assert(std::string(bytes, 4) == "save");
  }
  slot.m_event = SDIOSlot0Device::Event{slot.EVENT_REMOVE, {}};
  slot.EventNotify();
  assert(slot.m_event && slot.replies == 1);
  std::filesystem::remove("sd.raw");
  slot.DoState(active);
  assert(!slot.m_card.IsOpen() && !std::filesystem::exists("sd.raw"));
  assert(!slot.m_event && slot.replies == 2);
  slot.ResetCard({});
  assert(slot.system.result == slot.CARD_NOT_EXIST && slot.GetOCRegister() == 0);
  slot.m_event = SDIOSlot0Device::Event{slot.EVENT_REMOVE, {}};
  slot.system.registration = 0;
  slot.DoState(active);
  assert(!slot.m_event && slot.replies == 2);
  slot.m_event = SDIOSlot0Device::Event{slot.EVENT_INSERT, {}};
  slot.Close(7);
  assert(!slot.m_event && slot.replies == 2);
  slot.m_card.race = true;
  slot.Open({});
  assert(slot.m_card.IsOpen());
  slot.GetStatus({});
  assert(slot.system.result & slot.CARD_INSERTED);
  assert(slot.m_card.Seek(10000000, File::SeekOrigin::Begin));
  assert(slot.GetOCRegister() & 0x80000000);
  assert(slot.replies == 2);
  SDIOSlot0Device vectorSlot;
  vectorSlot.system.command = IPC_CMD_IOCTLV;
  IOCtlRequest vectorRequest;
  vectorRequest.command = IPC_CMD_IOCTLV;
  vectorSlot.m_event = SDIOSlot0Device::Event{slot.EVENT_REMOVE, vectorRequest};
  std::filesystem::rename("sd.raw", "held.raw");
  vectorSlot.system.headerBytes = 28;
  vectorSlot.DoState(active);
  assert(!vectorSlot.m_event && vectorSlot.replies == 1);
  vectorSlot.m_event = SDIOSlot0Device::Event{slot.EVENT_REMOVE, vectorRequest};
  vectorSlot.system.headerBytes = 27;
  vectorSlot.DoState(active);
  assert(!vectorSlot.m_event && vectorSlot.replies == 1);
  vectorSlot.system.headerBytes = 28;
  vectorSlot.system.command = IPC_CMD_IOCTL;
  vectorSlot.m_event = SDIOSlot0Device::Event{slot.EVENT_REMOVE, IOCtlRequest{}};
  vectorSlot.DoState(active);
  assert(!vectorSlot.m_event && vectorSlot.replies == 1);
  vectorSlot.system.command = IPC_CMD_IOCTLV;
  vectorSlot.m_event = SDIOSlot0Device::Event{slot.EVENT_REMOVE, vectorRequest};
  vectorSlot.system.inputs = 0;
  vectorSlot.DoState(active);
  assert(!vectorSlot.m_event && vectorSlot.replies == 1);
  std::filesystem::rename("held.raw", "sd.raw");
  char marker[4];
  assert(slot.m_card.ReadBytes(marker, 4));
  assert(std::string(marker, 4) == "wins");
}
"""
