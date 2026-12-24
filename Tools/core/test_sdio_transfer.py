"""Run SD slot command cases without booting Wii IOS or mounting a card."""
from pathlib import Path
import subprocess
import tempfile
import unittest


class SDTransferTests(unittest.TestCase):
    def test_unavailable_card(self):
        root = Path(__file__).resolve().parents[2]
        source = (root / "Source/Core/Core/IOS/SDIO/SDIOSlot0.cpp").read_text()
        guard = source[source.index("  if (!m_card.IsOpen() && req.command"):
                       source.index("  s32 ret = RET_OK;")]
        start = source.index("case READ_MULTIPLE_BLOCK:")
        end = source.index("case EVENT_REGISTER:", start)
        handler = source.index("SDIOSlot0Device::SendCommand(const IOCtlRequest&")
        reply = source[source.index("if (return_value == RET_EVENT_REGISTER)", handler):
                       source.index("\n}", handler)]
        with tempfile.TemporaryDirectory() as directory:
            binary = Path(directory) / "transfer"
            subprocess.run(
                ["c++", "-std=c++20", "-x", "c++", "-", "-o", str(binary)],
                input=HARNESS.replace("// GUARD", guard).replace("// COMMANDS", source[start:end]).replace("// REPLY", reply),
                text=True, check=True,
            )
            subprocess.run([binary], check=True)


# Keep logging arguments live so an invalid stream inspection fails the test.
HARNESS = r"""
#include <cassert>
#include <optional>
#include <cstdio>
#include <cstdint>
using u32 = uint32_t;
using u64 = uint64_t;
enum { IPC_EIO = -12, RET_LOCKED = -10, RET_EVENT_REGISTER, IPC_SUCCESS = 0, READ_MULTIPLE_BLOCK, WRITE_MULTIPLE_BLOCK };
namespace File { enum class SeekOrigin { Begin }; }
namespace Config {
bool MAIN_ALLOW_SD_WRITES = true;
bool Get(bool value) { return value; }
}
#define INFO_LOG_FMT(...)
#define DEBUG_LOG_FMT(...)
#define ERROR_LOG_FMT(category, ...) log_error(__VA_ARGS__)
template<class... T> void log_error(T...) {}
struct Card {
  FILE* stream = nullptr;
  bool seekable = true;
  bool good = true;
  bool IsGood() { return good; }
  void ClearError() { std::clearerr(GetHandle()); good = true; }
  int seeks = 0;
  bool IsOpen() { return stream != nullptr; }
  FILE* GetHandle() { assert(stream); return stream; }
  bool Seek(u64, File::SeekOrigin) {
    ++seeks;
    if (!seekable || std::fseek(GetHandle(), 0, SEEK_SET)) good = false;
    return good;
  }
  bool ReadBytes(void* p, u32 n) { return good = (std::fread(p, 1, n, GetHandle()) == n); }
  bool WriteBytes(void* p, u32 n) { return std::fwrite(p, 1, n, GetHandle()) == n; }
} m_card;
struct Memory {
  u32 word = 42;
  int accesses = 0;
  u32 response = 0;
  void* GetPointerForRange(u32, u32 n) { ++accesses; assert(n == sizeof(word)); return &word; }
  void Write_U32(u32 value, u32) { response = value; }
} memory;
u64 GetAddressFromRequest(u32 arg) { return arg; }
int transfer(int command) {
  constexpr int EVENT_REGISTER = 64, EVENT_UNREGISTER = 65;
  struct { int command; u32 bsize = 4, blocks = 1, arg = 0, addr = 0; } req{command};
  // GUARD
  memory.response = 0;
  int ret = 0;
  u32 buffer_out = 0;
  switch (command) {
    // COMMANDS
  }
  return ret;
}
using IPCReply = int;
void EventNotify() {}
std::optional<IPCReply> regularReply(int return_value) {
  // REPLY
}
int main() {
  assert(transfer(9) == IPC_EIO);  // SEND_CSD cannot derive geometry without media.
  assert(transfer(64) == 0 && transfer(65) == 0);
  assert(!regularReply(RET_EVENT_REGISTER));
  assert(regularReply(RET_LOCKED) == IPC_SUCCESS);
  assert(regularReply(IPC_SUCCESS) == IPC_SUCCESS);
  assert(regularReply(transfer(READ_MULTIPLE_BLOCK)) == -12);
  assert(memory.response == 0);
  assert(regularReply(transfer(WRITE_MULTIPLE_BLOCK)) == -12);
  assert(memory.response == 0);
  assert(m_card.seeks == 0);
  m_card.stream = std::tmpfile();
  assert(m_card.stream);
  Config::MAIN_ALLOW_SD_WRITES = false;
  assert(transfer(WRITE_MULTIPLE_BLOCK) == RET_LOCKED);
  assert(m_card.seeks == 0);
  Config::MAIN_ALLOW_SD_WRITES = true;
  m_card.seekable = false;
  assert(regularReply(transfer(READ_MULTIPLE_BLOCK)) == -12);
  assert(memory.response == 0);
  assert(regularReply(transfer(WRITE_MULTIPLE_BLOCK)) == -12);
  assert(memory.response == 0);
  assert(memory.accesses == 0);
  m_card.seekable = true;
  assert(regularReply(transfer(READ_MULTIPLE_BLOCK)) == -12);
  assert(memory.response == 0);
  assert(transfer(WRITE_MULTIPLE_BLOCK) == 0);
  assert(m_card.IsGood());
  m_card.seekable = false;
  assert(regularReply(transfer(READ_MULTIPLE_BLOCK)) == -12);
  assert(memory.response == 0);
  assert(!m_card.IsGood());
  m_card.seekable = true;
  memory.word = 0;
  assert(transfer(READ_MULTIPLE_BLOCK) == 0);
  assert(memory.response == 0x900);
  assert(memory.word == 42);
  std::fclose(m_card.stream);
}
"""
