#!/usr/bin/env python3
"""Run from iCube root on macOS. Compile isolated production decoder/statistics and idle matchers."""
from pathlib import Path
import re
import subprocess as sp
import tempfile

root = Path("Source/Core/Core/PowerPC")
src = (root/"PPCAnalyst.cpp").read_text()
table = (root/"PPCTables.cpp").read_text()
def region(a,b):
    return src[src.index(a):src.index(b,src.index(a))]
texture = Path("Source/Core/VideoCommon/TextureCacheBase.cpp").read_text()
body = texture[texture.index("void TextureCacheBase::UninitializeXFBMemory("):]
body = body[:body.index("\n}")+2].replace("TextureCacheBase::","")
definitions = ""
for name in ["bcx","cmpi","lwz","ori","addi","addzex"]:
    fields = re.search(r'\{\d+,\s*("' + name + r'",\s*OpType::[^}]+)\}',table)[1]
    definitions += "const GekkoOPInfo op_" + name + "{" + fields + ", nullptr};\n"
helpers = src[src.index("static bool IsMfspr("):src.index("\n}",src.index("static bool InstructionCanEndBlock("))+2]
# Exercise the bridge's actual preset membership against the core's config locations.
bridge = Path("Source/iOS/App/Common/Bridging/DOLConfigBridge.mm").read_text()
settings = Path("Source/Core/Core/Config/MainSettings.cpp").read_text()
names = ("RELAXED_IDLE_DETECTION", "FAST_FORWARD_CTR_IDLE", "CACHED_INTERPRETER_PREFETCH",
         "CIR_SKIP_CACHE_HINTS", "CIR_PSQ_ADDRESS_FUSION")
preset = "\n".join(re.search(r"const Info<bool> MAIN_" + n + r"\{.*?;", settings)[0] for n in names)
strings = Path("Source/Core/Common/StringUtil.cpp").read_text()
equals = strings[strings.index("bool CaseInsensitiveEquals("):strings.index("bool CaseInsensitiveContains(")]
predicate = bridge[bridge.index("static bool IsCirKey("):bridge.index("// Delete every CIR key")]
code = r"""
#include <algorithm>
#include <array>
#include <cassert>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <vector>

template<class F> double timed(F f, int rounds)
{
  auto start = std::chrono::steady_clock::now();
  for (int i = 0; i < rounds; ++i)
  {
    auto result = f(i);
    asm volatile("" : : "r"(result) : "memory");
  }
  return std::chrono::duration<double, std::nano>(std::chrono::steady_clock::now()-start).count()/rounds;
}

template<class A, class B>
void compare(const char* name, int rounds, A a, B b)
{
  for (int i = 0; i < 128; ++i)
    assert(a(i) == b(i));
#ifndef CHECK_ONLY
  std::array<double, 8> before, after;
  for (size_t i=0; i<before.size(); ++i)
  {
    if (i%2) after[i]=timed(b, rounds);
    before[i]=timed(a, rounds);
    if (!(i%2)) after[i]=timed(b, rounds);
  }
  auto median=[](auto v){ std::sort(v.begin(),v.end()); return (v[3]+v[4])/2; };
  std::printf("%s   %.2f -> %.2f ns/op (median, 8 legs each)\n",name,median(before),median(after));
#else
  std::printf("%s   passed\n",name);
#endif
}
#include "Common/Config/ConfigInfo.h"
#include "Common/StringUtil.h"
namespace Common {
""" + equals + r"""
}
namespace Config {
""" + preset + r"""
}
""" + predicate + r"""
#include "Core/PowerPC/CachedInterpreter/CIRDelay.h"
#include <bitset>
#include <cstdio>
#include <cassert>
#include <initializer_list>
#include "Core/PowerPC/PPCAnalyst.h"
#ifndef DEBUG_ASSERT
#define DEBUG_ASSERT(x) assert(x)
#endif
namespace PPCAnalyst {
""" + helpers + "\n" + region("void PPCAnalyzer::SetInstructionStats(", "static bool CanCauseGatherPipeInterruptCheck(") + definitions + r"""
struct Input {const GekkoOPInfo& op; u32 word;};
void probe(bool delay, bool idle, std::initializer_list<Input> insns) {
  PPCAnalyzer a;
  CodeBlock b{};
  b.m_address=0x80001000;
  BlockRegStats g{},f{};
  b.m_gpa=&g; b.m_fpa=&f;
  CodeBuffer code(insns.size());
  unsigned i=0;
  for (const auto& x:insns) {
    auto& c=code[i];
    c.address=b.m_address+4*i++;
    c.opinfo=&x.op;
    c.inst.hex=x.word;
    a.SetInstructionStats(&b,&c,c.opinfo);
  }
  assert(code.back().branchTo==b.m_address);
  auto ctr=code.back().branchUsesCtr && IsCtrOnlyTightLoop(&b,code.data(),i-1);
  assert(ctr==delay);
  assert(a.IsBusyWaitLoop(&b,code.data(),i-1) == idle);
}
}

#define _M_ARM_64 1
""" + body + r"""
// An indirect call model isolates dispatch cost. It does not include the rest of the CIR tape.
static void empty(unsigned&) {}
static void work(unsigned& v) { v = 3*v+1; }
using Step = void(*)(unsigned&);
unsigned run(const std::vector<Step>& steps, unsigned v) {
  for (auto f : steps) f(v);
  return v;
}
int main() {
  for (const auto* flag : {&Config::MAIN_RELAXED_IDLE_DETECTION, &Config::MAIN_FAST_FORWARD_CTR_IDLE,
                           &Config::MAIN_CACHED_INTERPRETER_PREFETCH, &Config::MAIN_CIR_SKIP_CACHE_HINTS,
                           &Config::MAIN_CIR_PSQ_ADDRESS_FUSION}) {
    auto location = flag->GetLocation();
    assert(IsCirKey(location));
    location.system = Config::System::GFX;
    assert(!IsCirKey(location));
    location.system = Config::System::Main;
    location.section = "Other";
    assert(!IsCirKey(location));
  }
  assert(IsCirKey({Config::System::Main, "core", "fastforwardctridle"}));
  assert(!IsCirKey({Config::System::Main, "Core", "Overclock"}));
  using namespace PPCAnalyst;
  probe(false,true,{{op_lwz,0x80640000},{op_cmpi,0x2c030000},{op_bcx,0x4082fff8}});
  probe(false,false,{{op_lwz,0x80630000},{op_cmpi,0x2c030000},{op_bcx,0x4082fff8}});
  probe(false,false,{{op_addi,0x38630001},{op_cmpi,0x2c030000},{op_bcx,0x4082fff8}});
  probe(false,false,{{op_addzex,0x7c640195},{op_bcx,0x4082fffc}});
  probe(false,false,{{op_bcx,0x41820008},{op_bcx,0x4082fffc}});
  probe(false,true,{{op_lwz,0x80640000},{op_addi,0x38a30001},{op_addi,0x38c50001},
                 {op_cmpi,0x2c060000},{op_bcx,0x4082fff0}});
  // A clean dependency chain must remain eligible even with three transforms.
  probe(false,true,{{op_lwz,0x80640000},{op_addi,0x38a30001},{op_addi,0x38c50001},
                    {op_addi,0x38e60001},{op_cmpi,0x2c070000},{op_bcx,0x4082ffec}});
  probe(true,false,{{op_bcx,0x42000000}});
  probe(true,false,{{op_ori,0x60000000},{op_bcx,0x4200fffc}});
  for (auto op : {0x42400000u,0x42000001u,0x40000000u})
    probe(false,false,{{op_bcx,op}});
  // After the first taken branch, including an initially-zero CTR that wrapped.
  auto reference=[](u32 ctr, int remaining, u32 ticks) {
    u32 npc=0;
    while (ctr && remaining >= 2*int(ticks)) {
      --ctr;
      remaining-=ticks;
      asm volatile("" : "+r"(ctr));
      if (!ctr) npc=8;
    }
    return std::array<u32,3>{ctr,u32(remaining),npc};
  };
  auto fast=[](u32 ctr,int remaining,u32 ticks) {
    u32 npc=0;
    CIR::AdvanceDelay(ctr,remaining,npc,8,ticks);
    return std::array<u32,3>{ctr,u32(remaining),npc};
  };
  for (u32 ctr:{1u,2u,3u,22u,255u,UINT32_MAX}) for (u32 ticks:{1u,2u})
    for(int remaining=-2;remaining<1024;remaining++)
      assert(reference(ctr,remaining,ticks)==fast(ctr,remaining,ticks));
  compare("256 counted iterations",30000,[&](int i){return reference(256+i%7,512,1)[0];},
          [&](int i){return fast(256+i%7,512,1)[0];});
  // Both NFS delay loops. The prediction hint changes neither the condition nor the target.
  for (u32 reg=0; reg<32; ++reg) {
    u32 dec=0x3400ffff | (reg<<21) | (reg<<16);
    assert(CIR::IsGprCountdown(dec,0x4082fffc));
    assert(CIR::IsGprCountdown(dec,0x40a2fffc));
    for (u32 bit=0;bit<32;++bit) {
      assert(!CIR::IsGprCountdown(dec^(1u<<bit),0x4082fffc));
      assert(CIR::IsGprCountdown(dec,0x4082fffc^(1u<<bit))==(bit==21));
    }
  }
  // Compare count, remaining slice, CA, CR0 including SO, and next PC at dispatch.
  auto countdown=[](bool accelerate,u32 count,s32 budget,u32 ticks,u32 so) {
    if(accelerate) CIR::AdvanceGprCountdown(count,budget,ticks);
    u32 ca,cr;
    do {
      ca=count!=0;
      --count;
      cr=(count==0 ? 2u : (count>>31) ? 8u : 4u) | so;
      budget-=s32(ticks);
      asm volatile("" : "+r"(count), "+r"(budget));
    } while(count && budget>0);
    return std::array<u32,5>{count,u32(budget),ca,cr,count ? 0u : 8u};
  };
  for(u32 start:{0u,1u,2u,3u,32u,254u,0x80000000u,UINT32_MAX})
    for(u32 ticks:{1u,2u,3u,6u}) for(u32 so:{0u,1u}) for(int n=-2;n<512;++n)
      assert(countdown(false,start,n,ticks,so)==countdown(true,start,n,ticks,so));
  u32 untouched=7; s32 available=300;
  CIR::AdvanceGprCountdown(untouched,available,0);
  assert(untouched==7 && available==300);
  compare("GPR delay, 256 iterations",30000,
          [&](int i){return countdown(false,256+i%7,1024,2,0)[1];},
          [&](int i){return countdown(true,256+i%7,1024,2,0)[1];});

  for (u32 xo=0;xo<1024;++xo) for(u32 rc:{0u,1u}) {
    u32 hint=0x7c1af000 | (xo<<1) | rc;
    assert(CIR::IsCacheHint(hint)==(!rc && (xo==246 || xo==278)));
    assert(!CIR::IsCacheHint(hint|(1u<<21)));
  }
  std::vector<Step> hints{work,empty,work,work}, no_hints{work,work,work};
  compare("four records incl. one dcbt (model)",500000,
          [&](int i){return run(hints,i);},[&](int i){return run(no_hints,i);});
  // Same addresses and locality as ExecuteOneBlock, including already hot register files.
  struct alignas(128) Registers {u32 gpr[32]{}; u64 ps[64]{};} regs;
  auto enter=[&](bool prefetch,int i) {
    if(prefetch) {
      __builtin_prefetch(&regs.gpr[0],0,3);
      __builtin_prefetch(&regs.ps[0],0,3);
    }
    return regs.gpr[i&31]+regs.ps[i&63];
  };
  compare("register prefetch off/on (hot model)",1000000,
          [&](int i){return enter(false,i);},[&](int i){return enter(true,i);});
  std::vector<Step> old,filtered;
  for (u32 word:{0x4c00012cu,0x7c0004acu,0x7c0006acu,0x4c00012du,0x60000000u}) {
    const bool barrier=word==0x4c00012cu || word==0x7c0004acu;
    assert(CIR::IsEmptyBarrier(word)==barrier);
    old.push_back(barrier ? empty : work);
    if(!CIR::IsEmptyBarrier(word)) filtered.push_back(work);
  }
  compare("five records incl. two barriers (model)",500000,[&](int i){return run(old,i);},
          [&](int i){return run(filtered,i);});
  auto scalar=[](u8* dst,u32 stride,u32 w,u32 rows){
    for(u32 y=0;y<rows;++y) for(u32 x=0;x<w;++x) dst[y*stride+x]=(x&1)?254:1;
  };
  for (u32 w=0;w<258;++w) for(u32 pad:{0,1,16,31}) for(u32 off=0;off<16;++off)
    for(u32 h:{0,1,3,6}) {
      std::vector<u8> a((w+pad)*h+32,0xa5),b=a;
      scalar(a.data()+off,w+pad,w,h);
      UninitializeXFBMemory(b.data()+off,w+pad,w,h);
      assert(a==b);
    }
  std::vector<u8> plane(1280*480);
  compare("XFB 1280 x 480 bytes",60,
          [&](int i){scalar(plane.data(),1280,1280,480);return plane[i];},
          [&](int i){UninitializeXFBMemory(plane.data(),1280,1280,480);return plane[i];});
}
"""
with tempfile.TemporaryDirectory() as tmp:
    cpp = Path(tmp) / "test.cpp"
    exe = Path(tmp) / "test"
    cpp.write_text(code)
    for args in [["-O1","-DCHECK_ONLY","-fsanitize=address,undefined","-fno-sanitize-recover=all"], ["-O3"]]:
        sp.run(["xcrun","clang++","-std=c++23","-fno-access-control","-ISource/Core","-IExternals/fmt/fmt/include",*args,"Source/Core/Common/Config/ConfigInfo.cpp",str(cpp),"-o",str(exe)],check=True)
        sp.run([str(exe)],check=True)
