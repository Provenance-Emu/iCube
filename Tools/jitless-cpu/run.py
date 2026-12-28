#!/usr/bin/env python3
"""macOS host checks. Compile the production callbacks with isolated RAM and cache fixtures."""
from pathlib import Path
import subprocess as sp
import tempfile

root = Path("Source/Core/Core/PowerPC")
cir = root / "CachedInterpreter"
cpp = (cir / "CachedInterpreter.cpp").read_text()
header = (cir / "CachedInterpreter.h").read_text()
cache = (root / "JitCommon/JitCache.cpp").read_text()
paired = (root / "Interpreter/Interpreter_LoadStorePaired.cpp").read_text()
generic = paired[paired.index("template <typename T>\nstatic void WriteUnpaired"):
                 paired.index("static void Helper_Quantize")]


def function(src, start):
    a = src.index(start)
    return src[a:src.index("\n}", a) + 2].replace("CachedInterpreter::", "") + "\n"


def record(name):
    return function(header, "struct CachedInterpreter::" + name + "\n") + ";\n"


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
#include <random>
#include "Core/PowerPC/Interpreter/Quantization.h"
#include "Core/PowerPC/ConditionRegister.h"
namespace PowerPC {
struct PowerPCState {
  u32 gpr[32]{}, pc=0, npc=0, lr=0, so=0, ctr=0, Exceptions=0;
  s32 downcount=0;
  bool m_enable_dcache=false, monitor=false;
  struct {bool PR=false;} msr;
  ConditionRegister cr{};
  u32 GetXER_SO() const { return so; }
};
bool PerformanceMonitorActive(const PowerPCState& s) { return s.monitor; }
}
using State = PowerPC::PowerPCState;
using AnyCallback = void*;
#define CTR(s) ((s).ctr)
#define LR(s) ((s).lr)
#define CI_BRANCH_SUCCESSOR(T) return taken
#define ASSERT_MSG(channel, test, ...) assert(test)
""" + record("CmpBranchOperands") + record("CacheLoopFlushOperands") + \
    function(header, "struct MicroOpPayload\n") + ";\n" + \
    function(cpp, "static inline void CI_WriteCompare(") + \
    function(cache, "static bool CacheLinesEmpty(") + r"""
u32 ram[1024];
u32 slow_calls;
enum class CIMemKind {LWZ};
template<CIMemKind, bool, bool>
bool CI_MicroMemAccess(State& s, const MicroOpPayload& m) {
  u32 ea=s.gpr[m.ra]+s16(m.imm);
  if (ea%4 || ea>=sizeof(ram)) return false;
  s.gpr[m.rd]=ram[ea/4];
  return true;
}
template<CIMemKind, bool, bool>
void CI_SlowMem(State& s, const MicroOpPayload& m) {
  ++slow_calls;
  assert(UGeckoInstruction(m.imm).RD==m.rd);
  s.gpr[m.rd]=0x80000000;
}
struct Cache {
  u32 bits[64]{};
  bool IsICacheRangeEmpty(u32 start,u32 n) {
    return start/32+n<=2048 && CacheLinesEmpty(bits,start/32,n);
  }
  void InvalidateICacheLine(u32 a){ assert(IsICacheRangeEmpty(a,1)); }
} fixture;
Cache* s_cache_loop_jit=&fixture;
bool s_cache_loop_ff_validate=true;
""" + function(cpp, "inline void CI_LoadCompareWord(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& load)\n{") + \
    function(cpp, "template <int cmp, u32 cr_bit, bool mid_block, bool chain>\ns32 CachedInterpreter::CmpBranch") + \
    function(cpp, "s32 CachedInterpreter::CacheLoopFlush(PowerPC::PowerPCState&") + r"""
// Independent reference. Use separate callbacks for the two original records.
[[gnu::noinline]] void compare_rr(State& s, const CmpBranchOperands& p) {
  u32 a=s.gpr[p.ra], b=s.gpr[p.rb];
  s.cr.fields[p.crfd]=PowerPC::ConditionRegister::PPCToInternal((a<b?8:a>b?4:2)|s.so);
}
[[gnu::noinline]] void return_eq(State& s, const CmpBranchOperands& p) {
  s.pc=p.current_pc;
  s.npc=(!u32(s.cr.fields[p.crfd]) == bool(p.inst.BO&8)) ? (s.lr&~3u) : s.pc+4;
}
[[gnu::noinline]] void load(State& s, const CmpBranchOperands& p) {
  CI_LoadCompareWord(s, {p.ra,p.load_ra,0,0,p.load_inst});
}
template<int form> [[gnu::noinline]] u32 fused(State& s, const CmpBranchOperands& p) {
  CmpBranch<form,2,false,false>(s,&p);
  return s.npc;
}
void test_branches() {
  std::mt19937 rng(725);
  State s{};
  for (u32& x:ram) x=rng();
  for (int i=0; i<32768; ++i) {
    CmpBranchOperands p{};
    p.ra=5; p.rb=6; p.crfd=i%8; p.current_pc=rng();
    p.inst.BO=(i&8)?12:4; p.inst.BI=p.crfd*4+2;
    s.lr=rng(); s.so=(i>>4)&1;
    s.gpr[5]=rng(); s.gpr[6]=(i&32)?rng():s.gpr[5];
    State ref=s;
    compare_rr(ref,p); return_eq(ref,p);
    fused<4>(s,p);
    assert(ref.npc==s.npc && s.pc==ref.pc && ref.lr==s.lr);
    assert(!memcmp(ref.cr.fields,s.cr.fields,sizeof(s.cr.fields)));
    p.imm=rng()&65535; p.load_ra=(i&64)?5:7;
    p.load_inst=0x80a0fffcu|(u32(p.load_ra)<<16);
    p.inst.AA=(i>>7)&1; p.inst.BD=rng()&16383;
    u32 ea=(i%3)?(rng()%1024)*4:1;
    s.gpr[p.load_ra]=ea+4;
    if (!(ea&3) && (i&256)) ram[ea/4]=s16(p.imm);
    slow_calls=0;
    fused<5>(s,p);
    const s32 a=ea&3 ? INT32_MIN : s32(ram[ea/4]), b=s16(p.imm);
    u32 target=(p.inst.AA?0:p.current_pc)+s16(p.inst.BD*4);
    assert(slow_calls==(ea&3) && s.gpr[5]==u32(a));
    assert(s.cr.GetField(p.crfd)==((a<b?8:a>b?4:2)|s.so));
    assert(s.npc==((a==b)==bool(p.inst.BO&8)?target:p.current_pc+4));
  }
  CmpBranchOperands p{0x80001000,0x4d820020,0,5,6,0,7,0,0x80a70000};
  compare("cmplw + bclr callbacks",1000000,
    [&](int i){s.gpr[5]=i; compare_rr(s,p); return_eq(s,p); return s.npc;},
    [&](int i){s.gpr[5]=i; return fused<4>(s,p);});
  p.inst.hex=0x41820010;
  compare("lwz + cmpwi + bc callbacks",1000000,
    [&](int i){s.gpr[7]=i&4092; load(s,p); return fused<2>(s,p);},
    [&](int i){s.gpr[7]=i&4092; return fused<5>(s,p);});
}

void test_cache() {
  for (u32 first=0;first<64;++first) for (u32 n=1;n<=96;++n) {
    for (u32 bit=0;bit<162;++bit) {
      auto& word=fixture.bits[bit/32];
      word=1u<<(bit%32);
      assert(CacheLinesEmpty(fixture.bits,first,n)==(bit<first || bit>=first+n));
      word=0;
    }
  }
  using Op=CacheLoopFlushOperands::CacheOp;
  for (int guard=0;guard<8;++guard) for (u32 count:{0u,1u,2u,37u,~0u})
    for (int ticks=-1;ticks<=222;++ticks) {
      State s{};
      s.downcount=ticks; s.ctr=count; s.gpr[1]=guard==1?0xfffffff0:0;
      s.msr.PR=guard==2; s.m_enable_dcache=guard==3; s.monitor=guard==4;
      fixture.bits[0]=guard==5;
      u32 base=s.gpr[1], extra=0;
      if (!guard && count>1) while(extra+1<count && int(6*(extra+2))<=ticks) ++extra;
      CacheLoopFlush(s,{Op::Dcbi,1,guard==6?64u:32u,0,guard==7?0u:6u});
      assert(s.downcount==ticks-int(extra*6) && s.gpr[1]==base+extra*32 && s.ctr==count-extra);
    }
  compare("256 cache presence tests",200000,
    [](int i){for(int j=0;j<256;++j) if(!CacheLinesEmpty(fixture.bits,(i&31)+j,1)) return false;
               return true;},
    [](int i){return CacheLinesEmpty(fixture.bits,i&31,256);});
}

// Reference the scalar quantization math separately. The timed reference
// models an out-of-line interpreter store, excluding MMU translation.
[[gnu::noinline]] void scalar(u8* dest,EQuantizeType type,u32 scale,bool single,double a,double b) {
  const bool wide=type==QUANTIZE_U16 || type==QUANTIZE_S16;
  const int lo=type==QUANTIZE_S8?-128:type==QUANTIZE_S16?-32768:0;
  const int hi=lo+(wide?65535:255);
  for (int i=0;i<(single?1:2);++i) {
    float v=float(i?b:a)*PowerPC::m_quantizeTable[scale];
    u16 bits=int(std::clamp(v,float(lo),float(hi)));
    if (wide) *dest++=bits>>8;
    *dest++=u8(bits);
  }
}
// Include the original interpreter packing and a non-inlined big-endian
// memory accessor. This fixture models RAM only and excludes BAT/MMIO cost.
namespace PowerPC {
struct MMU {
  u8 bytes[4096]{};
  template<class T> [[gnu::noinline]] void Write(T v,u32 addr) {
    for (unsigned i=0;i<sizeof(T);++i)
      bytes[addr+i]=u8(v>>(8*(sizeof(T)-1-i)));
  }
};
}
""" + generic + r"""
[[gnu::noinline]] void generic_store(PowerPC::MMU& mem, UGQR gqr, u32 addr, double x, double y) {
  switch (gqr.st_type) {
  case QUANTIZE_U8: QuantizeAndStore<u8>(mem,x,y,addr,0,gqr.st_scale); break;
  case QUANTIZE_U16: QuantizeAndStore<u16>(mem,x,y,addr,0,gqr.st_scale); break;
  case QUANTIZE_S8: QuantizeAndStore<s8>(mem,x,y,addr,0,gqr.st_scale); break;
  case QUANTIZE_S16: QuantizeAndStore<s16>(mem,x,y,addr,0,gqr.st_scale); break;
  default: assert(false);
  }
}
void test_psq() {
  std::mt19937 rng(12);
  std::array<u8,8> a{},b{};
  for (auto t:{QUANTIZE_U8,QUANTIZE_S8,QUANTIZE_U16,QUANTIZE_S16})
    for (u32 scale=0;scale<64;++scale) for (bool w:{false,true}) {
      assert(PowerPC::m_quantizeTable[scale]==std::ldexp(1.f,scale<32?int(scale):int(scale)-64));
      for (int i=0;i<256;++i) {
        a.fill(0xcc); b=a;
        double x=s32(rng())/65536., y=s32(rng())/8192.;
        scalar(a.data()+1,t,scale,w,x,y);
        assert(PowerPC::TryStoreQuantized(b.data()+1,t,scale,w,x,y) && a==b);
      }
      assert(!PowerPC::TryStoreQuantized(b.data()+1,t,scale,false,1,NAN) && a==b);
      assert(!PowerPC::TryStoreQuantized(b.data()+1,t,scale,w,INFINITY,2) && a==b);
      assert(PowerPC::TryStoreQuantized(b.data()+1,t,scale,true,3,NAN));
    }
  PowerPC::MMU before{}, after{};
  for (auto t:{QUANTIZE_U8,QUANTIZE_S8,QUANTIZE_U16,QUANTIZE_S16}) {
    const char* names[]={"PSQ U8","PSQ U16","PSQ S8","PSQ S16"};
    compare(names[t-4],1000000,
      [&](int i){scalar(a.data(),t,i&63,false,i%255,i%113); return a[0]+a[1];},
      [&](int i){PowerPC::TryStoreQuantized(b.data(),t,i&63,false,i%255,i%113); return b[0]+b[1];});
    const char* stores[]={"U8 RAM model","U16 RAM model","S8 RAM model","S16 RAM model"};
    compare(stores[t-4],1000000,
      [&](int i){
        u32 ea=i&4092;
        generic_store(before,UGQR(u32(t)|((i&63)<<8)),ea,i%255,i%113);
        return before.bytes[ea];
      },
      [&](int i){
        u32 ea=i&4092;
        UGQR gqr(u32(t)|((i&63)<<8));
        PowerPC::TryStoreQuantized(after.bytes+ea,gqr.st_type,gqr.st_scale,false,i%255,i%113);
        return after.bytes[ea];
      });
    assert(!memcmp(before.bytes,after.bytes,sizeof(before.bytes)));
  }
}
int main() { test_branches(); test_cache(); test_psq(); }
"""
with tempfile.TemporaryDirectory() as tmp:
    cpp = Path(tmp) / "test.cpp"
    exe = Path(tmp) / "test"
    cpp.write_text(code)
    for args in [["-O1","-DCHECK_ONLY","-fsanitize=address,undefined","-fno-sanitize-recover=all"], ["-O3"]]:
        sp.run(["xcrun","clang++","-std=c++23","-fno-access-control","-ISource/Core","-IExternals/fmt/fmt/include",*args,str(cpp),"-o",str(exe)],check=True)
        sp.run([str(exe)],check=True)
