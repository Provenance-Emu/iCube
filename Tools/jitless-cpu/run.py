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
readers = paired[paired.index("template <typename T>\nstatic T ReadUnpaired"):
                 paired.index("template <typename T>\nstatic void WriteUnpaired")]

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
#include <bit>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <type_traits>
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
#include "Core/PowerPC/CachedInterpreter/CIRRegisterTransfer.h"
#include "Core/PowerPC/Gekko.h"
#include "Core/PowerPC/CachedInterpreter/CIRDelay.h"
#include "Core/PowerPC/CachedInterpreter/CIRPollCounter.h"
#include "Core/PowerPC/ConditionRegister.h"
namespace PowerPC {
struct PowerPCState {
  u32 gpr[32]{}, pc=0, npc=0, lr=0, so=0, ctr=0, Exceptions=0;
  s32 downcount=0;
  bool m_enable_dcache=false, monitor=false;
  struct {bool PR=false, LE=false;} msr;
  ConditionRegister cr{};
  u32 GetXER_SO() const { return so; }
};
bool PerformanceMonitorActive(const PowerPCState& s) { return s.monitor; }
}
using State = PowerPC::PowerPCState;
using AnyCallback = s32(*)(State&,const void*);
const u8* s_chain_base=nullptr;
constexpr std::uintptr_t CHAIN_TAG=1;
#define CTR(s) ((s).ctr)
#define LR(s) ((s).lr)
bool s_chain_links=true;
#define CI_MUSTTAIL [[clang::musttail]]
#define ASSERT_MSG(channel, test, ...) assert(test)
""" + cpp[cpp.index("#define CI_CHAIN_EXIT("):cpp.index("\n\n",cpp.index("#define CI_CHAIN_EXIT("))] + "\n" + \
    cpp[cpp.index("#define CI_BRANCH_SUCCESSOR("):cpp.index("\n\n",cpp.index("#define CI_BRANCH_SUCCESSOR("))] + "\n" + \
    record("CmpBranchOperands") + record("CacheLoopFlushOperands") + \
    function(header, "struct MicroOpPayload\n") + ";\n" + \
    function(cpp, "static inline void CI_WriteCompare(") + \
    function(cache, "static bool CacheLinesEmpty(") + r"""
u32 ram[1024];
u32 slow_calls;
constexpr u32 CI_PAGE_OFFSET_MASK=sizeof(ram)-1;
u8* CI_PagePtr(State&, u32 ea) {
  return ea < sizeof(ram) ? reinterpret_cast<u8*>(ram) : nullptr;
}
bool CI_IsWriteInhibitedPage(State&, u32) { return false; }
""" + function(header,"enum class CIMemKind : u8") + ";\n" + \
    function(header,"enum CICompareForm : int") + ";\n" + \
    function(header,"enum class MicroOpCode : u8") + ";\n" + \
    function(header,"struct MicroOp\n") + ";\n" + \
    function(cpp,"template <int cmp>\nstruct CI_BranchLoad") + ";\n" + \
    function(cpp,"constexpr int CI_LoadBranchForm(") + \
    function(cpp,"struct CI_LoadFusionOptions\n") + ";\n" + \
    function(cpp,"constexpr int CI_FusedLoadForm(") + \
    function(cpp,"constexpr u32 CI_AlignMask(") + \
    function(cpp,"constexpr bool CI_IsSubWordStore(") + \
    function(cpp,"template <typename T>\ninline T CI_ReadHost(") + \
    function(cpp,"template <typename T>\ninline void CI_WriteHost(") + \
    function(cpp,"template <bool indexed>\ninline u32 CI_MicroMemEA(") + \
    function(cpp,"template <CIMemKind kind, bool indexed, bool update>\ninline bool CI_MicroMemAccess(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m)\n{") + r"""
template<CIMemKind kind, bool indexed, bool update>
void CI_SlowMem(State& s, const MicroOpPayload& m) {
  ++slow_calls;
  assert(UGeckoInstruction(m.imm).RD==m.rd);
  assert(!update && UGeckoInstruction(m.imm).RA == m.ra);
  if constexpr (indexed)
    assert(kind==CIMemKind::LWZ && UGeckoInstruction(m.imm).RB==m.rb);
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
template <int cmp, u32 cr_bit, bool mid_block, bool chain>
s32 CmpBranchSlow(PowerPC::PowerPCState& ppc_state, const void* payload);
""" + function(cpp, "template <int cmp, u32 cr_bit, bool mid_block, bool chain>\ns32 CachedInterpreter::CmpBranch") + \
    function(cpp, "template <int cmp, u32 cr_bit, bool mid_block, bool chain>\n[[gnu::noinline]] s32 CachedInterpreter::CmpBranchSlow") + \
    function(cpp, "CachedInterpreter::AnyCallback CachedInterpreter::GetCmpBranchCallback(") + \
    function(cpp, "s32 CachedInterpreter::CacheLoopFlush(PowerPC::PowerPCState&") + r"""
// Use the actual memory handler and tagged successor for the unfused timing leg.
""" + \
    cpp[cpp.index("#define CI_MICRO_NEXT("):cpp.index("\n\n",cpp.index("#define CI_MICRO_NEXT("))] + r"""
struct Direct {
""" + cpp[cpp.index("  template <CIMemKind kind, bool indexed, bool update, bool chain>\n  [[gnu::noinline]] static s32 MemSlow"):cpp.index("\n};",cpp.index("static s32 MemSlow"))] + r"""
  CI_MICRO_MEM(LWZ,LWZ,false,false)
  CI_MICRO_MEM(LWZX,LWZ,true,false)
  CI_MICRO_MEM(LBZ,LBZ,false,false)
  CI_MICRO_MEM(LHZ,LHZ,false,false)
  CI_MICRO_MEM(LHA,LHA,false,false)
};
// Real mid-block successor slots. Distinct return values catch a swapped skip target.
s32 taken_exit(State&,const void*) { return 1; }
s32 continue_block(State&,const void*) { return 2; }
struct BranchTape {
  CmpBranchOperands branch;
  std::uintptr_t taken=reinterpret_cast<std::uintptr_t>(&taken_exit)+CHAIN_TAG;
  std::uintptr_t fallthrough=reinterpret_cast<std::uintptr_t>(&continue_block)+CHAIN_TAG;
};
static_assert(offsetof(BranchTape,taken)==sizeof(CmpBranchOperands));
struct LoadTape {
  MicroOpPayload load;
  std::uintptr_t next;
  BranchTape branch;
};
static_assert(offsetof(LoadTape,branch)==sizeof(MicroOpPayload)+sizeof(AnyCallback));
// Independent reference for the two original records.
[[gnu::noinline]] void compare_rr(State& s, const CmpBranchOperands& p) {
  u32 a=s.gpr[p.ra], b=s.gpr[p.rb];
  s.cr.fields[p.crfd]=PowerPC::ConditionRegister::PPCToInternal((a<b?8:a>b?4:2)|s.so);
}
[[gnu::noinline]] void compare_imm(State& s, const CmpBranchOperands& p) {
  const s32 a=s32(s.gpr[p.ra]), b=s16(p.imm);
  s.cr.fields[p.crfd]=PowerPC::ConditionRegister::PPCToInternal((a<b?8:a>b?4:2)|s.so);
}
[[gnu::noinline]] void return_eq(State& s, const CmpBranchOperands& p) {
  s.pc=p.current_pc;
  s.npc=(!u32(s.cr.fields[p.crfd]) == bool(p.inst.BO&8)) ? (s.lr&~3u) : s.pc+4;
}
// Dispatch through the same kind of indirect entry on both legs. Hard-coding the
// load in the caller lets the compiler fold the address and skip a dispatch.
template<int form, int base, u32 bit=2>
void time_load(const char* name, State& s, const CmpBranchOperands& p, AnyCallback load) {
  const UGeckoInstruction inst{p.load_inst};
  BranchTape target{p};
  target.branch.skip=sizeof(AnyCallback);
  const LoadTape tape{{u8(inst.RD),u8(inst.RA),u8(inst.RB),0,inst.hex},
      reinterpret_cast<std::uintptr_t>(GetCmpBranchCallback(base,bit,true,false))+CHAIN_TAG,target};
  AnyCallback volatile first=load;
  AnyCallback volatile combined=GetCmpBranchCallback(form,bit,true,false);
  s.gpr[8]=4;
  compare(name,1000000,
    [&](int i){s.gpr[7]=i&4088; return first(s,&tape);},
    [&](int i){s.gpr[7]=i&4088; return combined(s,&target);});
}
template<int form, u32 bit=2> [[gnu::noinline]] u32 fused(State& s, const CmpBranchOperands& p) {
  s_chain_base=reinterpret_cast<const u8*>(&p);
  CmpBranch<form,bit,false,false>(s,&p);
  return s.npc;
}
template<int form, CIMemKind kind>
void narrow(const char* name, u32 opcode) {
  State s{};
  CmpBranchOperands p{0x80001000,0x41820010,0,5,0,0,7,0,(opcode<<26)|0xa7fffc};
  auto* bytes=reinterpret_cast<u8*>(ram);
  for (u32 i=0;i<65536;++i) {
    bytes[0]=i>>8; bytes[1]=u8(i);
    p.imm=(i&1) ? 0xffff : i;
    p.crfd=i%8; s.so=(i>>1)&1; p.inst.BO=(i&4)?12:4;
    p.load_ra=(i&8)?5:7;
    p.load_inst=(opcode<<26)|(5<<21)|(u32(p.load_ra)<<16)|0xfffc;
    s.gpr[p.load_ra]=4;
    const s32 a=kind==CIMemKind::LBZ ? s32(i>>8) : kind==CIMemKind::LHZ ? s32(i) : s16(i);
    const s32 b=s16(p.imm);
    slow_calls=0;
    fused<form>(s,p);
    assert(!slow_calls && s.gpr[5]==u32(a));
    assert(s.cr.GetField(p.crfd)==((a<b?8:a>b?4:2)|s.so));
    assert(s.npc==p.current_pc+((a==b)==bool(p.inst.BO&8)?16:4));
    s.gpr[p.load_ra]=sizeof(ram)+4;
    fused<form>(s,p);
    assert(slow_calls==1 && s.gpr[5]==0x80000000);
  }
  p.load_ra=7; p.load_inst=(opcode<<26)|0xa70000;
  time_load<form,2>(name,s,p,kind==CIMemKind::LBZ ? Direct::LBZ<true> :
      kind==CIMemKind::LHZ ? Direct::LHZ<true> : Direct::LHA<true>);
}

template<int form, int base, bool indexed, u32 bit=2>
void word_branches(const char* name) {
  constexpr bool imm=base==3;
  constexpr bool lr=base==CI_CMPL_RETURN;
  constexpr auto op=indexed ? MicroOpCode::MEM_LWZX : MicroOpCode::MEM_LWZ;
  constexpr auto cmp=imm ? MicroOpCode::CMPL_U_IMM :
                     base==0 ? MicroOpCode::CMP_S_RR : MicroOpCode::CMPL_U_RR;
  // Enable only the relevant flag, then everything except that flag.
  constexpr bool ordered=base==1 && bit<2;
  constexpr bool eq=!indexed && base!=0 && bit==2;
  constexpr CI_LoadFusionOptions on{false,false,eq,indexed,ordered,base==0};
  constexpr CI_LoadFusionOptions off{true,true,!eq,!indexed,!ordered,base!=0};
  constexpr CI_LoadFusionOptions all{true,true,true,true,true,true};
  std::mt19937 rng(614);
  State s{};
  for (int i=0; i<65536; ++i) {
    const u8 rd=imm || !(i&1) ? 5 : 6;
    const u8 ra=(i&2) ? rd : 7;
    const u8 rb=(i&4) && ra!=rd ? rd : 8;
    const u32 inst=indexed ? (31u<<26)|(u32(rd)<<21)|(u32(ra)<<16)|(u32(rb)<<11)|(23u<<1)
                           : (32u<<26)|(u32(rd)<<21)|(u32(ra)<<16)|0xfffc;
    const u8 other=rd==5 ? 6 : 5;
    CmpBranchOperands p{u32(rng()),lr?0x4d820020u:0x41820010u,0,5,6,u8((i>>3)&7),ra,u32(rng()&65535),inst};
    if (!imm && (i&8192)) p.ra=p.rb=rd;
    p.inst.BI=p.crfd*4+bit; p.inst.BO=(i&64)?4:12;
    if (!lr) { p.inst.AA=(i>>7)&1; p.inst.BD=rng()&16383; }
    s.lr=rng(); s.so=(i>>8)&1;
    const u32 ea=(i%5==0) ? 4096u : (i%7==0) ? 3u : (rng()%1024)*4;
    const bool miss=ea>=4096 || (ea&3);
    constexpr u32 limits[]={0,0x7fffffffu,0x80000000u,0xffffffffu};
    const u32 value=miss ? 0x80000000u : (imm && (i&512)) ? p.imm :
                    (i&16384) ? limits[i%4] : u32(rng());
    if (!miss) ram[ea/4]=Common::swap32(value);
    s.gpr[other]=(i&512) ? value : (i&32768) ? limits[(i>>2)%4] : u32(rng());
    if (indexed) s.gpr[rb]=u32(rng());
    s.gpr[ra]=ea-(indexed ? s.gpr[rb] : u32(-4));
    State ref=s;
    ref.gpr[rd]=value;
    using Value=std::conditional_t<base==0,s32,u32>;
    const Value a=Value(ref.gpr[p.ra]), b=Value(imm ? p.imm : ref.gpr[p.rb]);
    ref.cr.fields[p.crfd]=PowerPC::ConditionRegister::PPCToInternal((a<b?8:a>b?4:2)|s.so);
    const u32 target=lr ? (s.lr&~3u) : (p.inst.AA?0:p.current_pc)+s16(p.inst.BD*4);
    slow_calls=0;
    const bool condition=bit==0 ? a<b : bit==1 ? a>b : a==b;
    const bool taken=condition==bool(p.inst.BO&8);
    BranchTape tape{p};
    tape.branch.skip=sizeof(AnyCallback);
    s_chain_base=reinterpret_cast<const u8*>(&tape);
    const bool mid=i&1024, chain=!mid && (i&2048);
    s_chain_links=(i&4096)!=0;
    const auto callback=GetCmpBranchCallback(form,bit,mid,chain);
    const s32 next=callback(s,&tape);
    if (mid && s_chain_links)
      assert(next==(taken ? 1 : 2));
    else if (chain)
      assert(next==1);
    else
      assert(next==s32(sizeof(CmpBranchOperands)+(mid && !taken ? tape.branch.skip : 0)));
    s_chain_links=true;
    assert(slow_calls==u32(miss) && s.lr==ref.lr && s.pc==p.current_pc);
    assert(!memcmp(s.gpr,ref.gpr,sizeof(s.gpr)));
    assert(!memcmp(s.cr.fields,ref.cr.fields,sizeof(s.cr.fields)));
    assert(s.npc==(taken?target:p.current_pc+4));
    MicroOp load_op{op,rd,ra,rb,0,inst}, compare_op{cmp,p.crfd,p.ra,p.rb,0,p.imm};
    assert(CI_FusedLoadForm(load_op,compare_op,base,bit,all)==form);
    assert(CI_FusedLoadForm(load_op,compare_op,base,bit,on)==form);
    assert(CI_FusedLoadForm(load_op,compare_op,base,bit,off)==-1);
    assert(CI_FusedLoadForm(load_op,compare_op,base,3,all)==-1);
    if constexpr (lr || imm) {
      assert(CI_FusedLoadForm(load_op,compare_op,base,0,all)==-1);
      assert(CI_FusedLoadForm(load_op,compare_op,base,1,all)==-1);
    }
    load_op.rd=imm?6:9;
    assert(CI_FusedLoadForm(load_op,compare_op,base,bit,all)==-1);
    load_op.rd=rd;
    load_op.op=indexed ? MicroOpCode::MEM_LWZUX : MicroOpCode::MEM_LWZU;
    assert(CI_FusedLoadForm(load_op,compare_op,base,bit,all)==-1);
  }
  CmpBranchOperands p{0x80001000,lr?0x4d820020u:0x41820010u,0,5,6,0,7,0,indexed?0x7ca7402eu:0x80a70000u};
  p.inst.BI=bit;
  s.gpr[6]=0x64313893;  // Fixed threshold for ordered branches on both timing legs.
  time_load<form,base,bit>(name,s,p,indexed ? Direct::LWZX<true> : Direct::LWZ<true>);
}

void test_branches() {
  for (bool w:{false,true}) for (bool n:{false,true}) {
    assert(CI_LoadBranchForm(MicroOpCode::MEM_LWZ,w,n)==(w?CI_CMP_LWZ:-1));
    assert(CI_LoadBranchForm(MicroOpCode::MEM_LHZ,w,n)==(n?CI_CMP_LHZ:-1));
    assert(CI_LoadBranchForm(MicroOpCode::MEM_LHA,w,n)==(n?CI_CMP_LHA:-1));
    assert(CI_LoadBranchForm(MicroOpCode::MEM_LBZ,w,n)==(n?CI_CMP_LBZ:-1));
    const CI_LoadFusionOptions options{w,n,true,true,true,true};
    const MicroOp cmp{MicroOpCode::CMP_S_IMM,0,5,0,0,0};
    for (const auto op:{MicroOpCode::MEM_LWZ,MicroOpCode::MEM_LHZ,MicroOpCode::MEM_LBZ,MicroOpCode::MEM_LHA}) {
      const MicroOp m{op,5,7,0,0,0};
      assert(CI_FusedLoadForm(m,cmp,2,2,options)==CI_LoadBranchForm(op,w,n));
      assert(CI_FusedLoadForm(m,cmp,2,3,options)==-1);
      assert(CI_FusedLoadForm(m,cmp,CI_CMP_IMM_RETURN,2,options)==-1);
    }
    assert(CI_LoadBranchForm(MicroOpCode::MEM_LWZU,w,n)==-1);
    assert(CI_LoadBranchForm(MicroOpCode::MEM_LBZX,w,n)==-1);
  }
  word_branches<CI_CMPL_LWZ_IMM,3,false>("lwz + cmplwi + bc");
  word_branches<CI_CMPL_LWZ_RR,1,false>("lwz + cmplw + bc");
  word_branches<CI_CMPL_LWZ_RR,1,false,0>("lwz + cmplw + blt");
  word_branches<CI_CMPL_LWZ_RR,1,false,1>("lwz + cmplw + bgt");
  word_branches<CI_CMP_LWZ_RR,0,false,0>("lwz + cmpw + blt");
  word_branches<CI_CMP_LWZ_RR,0,false,1>("lwz + cmpw + bgt");
  word_branches<CI_CMP_LWZ_RR,0,false,2>("lwz + cmpw + beq");
  word_branches<CI_CMPL_LWZX_RETURN,CI_CMPL_RETURN,true>("lwzx + cmplw + bclr");
  narrow<CI_CMP_LBZ,CIMemKind::LBZ>("lbz + cmpwi + bc",34);
  narrow<CI_CMP_LHZ,CIMemKind::LHZ>("lhz + cmpwi + bc",40);
  narrow<CI_CMP_LHA,CIMemKind::LHA>("lha + cmpwi + bc",42);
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
    fused<CI_CMPL_RETURN>(s,p);
    assert(ref.npc==s.npc && s.pc==ref.pc && ref.lr==s.lr);
    assert(!memcmp(ref.cr.fields,s.cr.fields,sizeof(s.cr.fields)));
    p.imm=rng()&65535; p.load_ra=(i&64)?5:7;
    p.load_inst=0x80a0fffcu|(u32(p.load_ra)<<16);
    if (i&128) s.gpr[p.ra]=u32(s16(p.imm));
    const s32 lhs=s32(s.gpr[p.ra]),rhs=s16(p.imm);
    fused<CI_CMP_IMM_RETURN>(s,p);
    assert(s.cr.GetField(p.crfd)==((lhs<rhs?8:lhs>rhs?4:2)|s.so));
    assert(s.npc==((lhs==rhs)==bool(p.inst.BO&8)?s.lr&~3u:p.current_pc+4));
    p.inst.AA=(i>>7)&1; p.inst.BD=rng()&16383;
    u32 ea=(i%3)?(rng()%1024)*4:1;
    s.gpr[p.load_ra]=ea+4;
    if (!(ea&3) && (i&256)) ram[ea/4]=Common::swap32(u32(s16(p.imm)));
    slow_calls=0;
    fused<CI_CMP_LWZ>(s,p);
    const s32 a=ea&3 ? INT32_MIN : s32(Common::swap32(ram[ea/4])), b=s16(p.imm);
    u32 target=(p.inst.AA?0:p.current_pc)+s16(p.inst.BD*4);
    assert(slow_calls==(ea&3) && s.gpr[5]==u32(a));
    assert(s.cr.GetField(p.crfd)==((a<b?8:a>b?4:2)|s.so));
    assert(s.npc==((a==b)==bool(p.inst.BO&8)?target:p.current_pc+4));
  }
  CmpBranchOperands p{0x80001000,0x4d820020,0,5,6,0,7,0,0x80a70000};
  compare("cmplw + bclr callbacks",1000000,
    [&](int i){s.gpr[5]=i; compare_rr(s,p); return_eq(s,p); return s.npc;},
    [&](int i){s.gpr[5]=i; return fused<CI_CMPL_RETURN>(s,p);});
  compare("cmpwi + bclr callbacks",1000000,
    [&](int i){s.gpr[5]=i; compare_imm(s,p); return_eq(s,p); return s.npc;},
    [&](int i){s.gpr[5]=i; return fused<CI_CMP_IMM_RETURN>(s,p);});
  p.inst.hex=0x41820010;
  time_load<CI_CMP_LWZ,2>("lwz + cmpwi + bc callbacks",s,p,Direct::LWZ<true>);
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
  template<class T> [[gnu::noinline]] T Read(u32 addr) {
    T value=0;
    for (unsigned i=0;i<sizeof(T);++i) value=T((value<<8)|bytes[addr+i]);
    return value;
  }
  template<class T> [[gnu::noinline]] void Write(T v,u32 addr) {
    for (unsigned i=0;i<sizeof(T);++i)
      bytes[addr+i]=u8(v>>(8*(sizeof(T)-1-i)));
  }
};
}
""" + generic + readers + function(paired,"template <typename T>\nstd::pair<double, double> LoadAndDequantize(") + r"""
[[gnu::noinline]] double generic_load(PowerPC::MMU& mem, UGQR gqr,u32 addr) {
  const auto pair=[&]<typename T>(){
    const auto [x,y]=LoadAndDequantize<T>(mem,addr,0,gqr.ld_scale);
    return x+y;
  };
  switch(gqr.ld_type) {
  case QUANTIZE_U8: return pair.operator()<u8>();
  case QUANTIZE_S8: return pair.operator()<s8>();
  case QUANTIZE_U16: return pair.operator()<u16>();
  case QUANTIZE_S16: return pair.operator()<s16>();
  default: assert(false); return 0;
  }
}

[[gnu::noinline]] void generic_store(PowerPC::MMU& mem, UGQR gqr, u32 addr, double x, double y) {
  switch (gqr.st_type) {
  case QUANTIZE_U8: QuantizeAndStore<u8>(mem,x,y,addr,0,gqr.st_scale); break;
  case QUANTIZE_U16: QuantizeAndStore<u16>(mem,x,y,addr,0,gqr.st_scale); break;
  case QUANTIZE_S8: QuantizeAndStore<s8>(mem,x,y,addr,0,gqr.st_scale); break;
  case QUANTIZE_S16: QuantizeAndStore<s16>(mem,x,y,addr,0,gqr.st_scale); break;
  default: assert(false);
  }
}
void test_transfers() {
  std::mt19937 rng(19);
  std::array<u32,32> gpr{};
  std::array<u8,160> mem{};
  for (auto& v:gpr) v=rng();
  for (auto& v:mem) v=rng();
  for (u32 first=0;first<32;++first) for (u32 offset=0;offset<16;offset+=4) {
    auto bytes=mem;
    auto regs=gpr;
    PowerPC::TransferRegisters<false>(&regs[first],bytes.data()+offset,32-first,true);
    for (u32 j=0;j<bytes.size();++j) {
      const u32 k=j-offset;
      assert(bytes[j]==(k<4*(32-first)?u8(gpr[first+k/4]>>(24-8*(k%4))):mem[j]));
    }
    assert(regs==gpr);
    regs.fill(42);
    PowerPC::TransferRegisters<true>(&regs[first],bytes.data()+offset,32-first,true);
    for (u32 j=0;j<32;++j) assert(regs[j]==(j<first?42:gpr[j]));
  }
  compare("lmw 19 registers",1000000,
    [&](int i){PowerPC::TransferRegisters<true>(&gpr[13],mem.data()+4,19,false);return gpr[i%19+13];},
    [&](int i){PowerPC::TransferRegisters<true>(&gpr[13],mem.data()+4,19,true);return gpr[i%19+13];});
  compare("stmw 19 registers",1000000,
    [&](int i){PowerPC::TransferRegisters<false>(&gpr[13],mem.data()+4,19,false);return mem[i%76+4];},
    [&](int i){PowerPC::TransferRegisters<false>(&gpr[13],mem.data()+4,19,true);return mem[i%76+4];});
}

void test_psq() {
  std::mt19937 rng(12);
  std::array<u8,8> a{},b{};
  for (auto t:{QUANTIZE_U8,QUANTIZE_S8,QUANTIZE_U16,QUANTIZE_S16})
    for (u32 scale=0;scale<64;++scale) for (bool w:{false,true}) {
      const int shift=scale<32?-int(scale):64-int(scale);
      for (int i=0;i<256;++i) {
        const bool wide=t==QUANTIZE_U16 || t==QUANTIZE_S16;
        const int size=wide?2:1;
        std::vector<u8> v(size*(w?1:2));
        for (u8& c:v) c=rng();
        auto ref=[&](int off){
          int q=wide?256*v[off]+v[off+1]:v[off];
          if (t==QUANTIZE_S8 && q>=128) q-=256;
          if (t==QUANTIZE_S16 && q>=32768) q-=65536;
          return std::ldexp(double(q),shift);
        };
        double x=0,y=0;
        assert(PowerPC::TryLoadQuantized(v.data(),t,scale,w,x,y));
        assert(x==ref(0) && y==(w?1.0:ref(size)));
        assert(!PowerPC::TryLoadQuantized(nullptr,QUANTIZE_INVALID1,scale,w,x,y));
        assert(x==ref(0) && y==(w?1.0:ref(size)));
      }
      assert(PowerPC::m_quantizeTable[scale]==std::ldexp(1.f,scale<32?int(scale):int(scale)-64));
      for (int i=0;i<256;++i) {
        a.fill(0xcc); b=a;
        double x=s32(rng())/65536., y=s32(rng())/8192.;
        scalar(a.data()+1,t,scale,w,x,y);
        assert(PowerPC::TryStoreQuantized(b.data()+1,t,scale,w,x,y) && a==b);
      }
      for (double boundary : {0.,-0.,-0.999,0.999,1.001,127.,128.,32768.,65535.,1.e30}) {
        a.fill(0x5a); b=a;
        scalar(a.data()+1,t,scale,w,boundary,-boundary);
        assert(PowerPC::TryStoreQuantized(b.data()+1,t,scale,w,boundary,-boundary) && a==b);
      }
      assert(!PowerPC::TryStoreQuantized(b.data()+1,t,scale,false,1,NAN) && a==b);
      assert(!PowerPC::TryStoreQuantized(b.data()+1,t,scale,w,INFINITY,2) && a==b);
      assert(PowerPC::TryStoreQuantized(b.data()+1,t,scale,true,3,NAN));
    }
  PowerPC::MMU before{}, after{};
  for (auto t:{QUANTIZE_U8,QUANTIZE_S8,QUANTIZE_U16,QUANTIZE_S16}) {
    for (auto& v:before.bytes) v=rng();
    after=before;
    const char* loads[]={"U8 PSQ load","U16 PSQ load","S8 PSQ load","S16 PSQ load"};
    compare(loads[t-4],1000000,
      [&](int i){
        UGQR gqr((u32(t)<<16)|((i&63)<<24));
        return std::bit_cast<u64>(generic_load(before,gqr,i&4092));
      },
      [&](int i){
        UGQR gqr((u32(t)<<16)|((i&63)<<24));
        double x,y;
        if (!PowerPC::TryLoadQuantized(after.bytes+(i&4092),gqr.ld_type,gqr.ld_scale,false,x,y))
          return u64{0};
        return std::bit_cast<u64>(x+y);
      });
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
struct Interpreter {};
struct LoadProbe {
  u32 address, inst, pc;
} probe;
""" + record("InterpretOperands") + record("PsqAddressOperands") + record("GprCountdownOperands") + \
    function(cpp,"static bool CI_IsPsqAddressPair(") + \
    function(cpp,"s32 CachedInterpreter::FastForwardGprCountdown(PowerPC::PowerPCState&") + r"""
// Stub only the unchanged load. Check the actual address, load fields and successor supplied by
// the production pair, even if a slow access sees a wrapped address or an unusual GQR selector.
""" + cpp[cpp.index("template <CIMemKind kind, bool indexed, bool update, bool chain, bool checked, bool psq_address>"):
          cpp.index("  using Record =",cpp.index("  if constexpr (psq_address)"))].replace("CachedInterpreter::","") + r"""
  auto& op=*static_cast<const InterpretOperands*>(payload);
  probe={ppc_state.gpr[op.inst.RA]+u32(s32{op.inst.SIMM_12}), op.inst.hex, op.current_pc};
  CI_CHAIN_EXIT(chain,payload,sizeof(InterpretOperands));
}
template<bool chain>
constexpr auto PsqAddressLoad=LoadStoreFast<CIMemKind::PSQL,false,false,chain,false,true>;
s32 separate_addi(State& ppc_state,const void* payload) {
  auto& op=*static_cast<const MicroOpPayload*>(payload);
  ppc_state.gpr[op.rd]=ppc_state.gpr[op.ra]+op.imm;
  CI_CHAIN_EXIT(true,payload,sizeof(MicroOpPayload));
}
void test_address_pair() {
  Interpreter interpreter;
  State s{};
  s.gpr[5]=100; s.downcount=50; s.monitor=true;
  FastForwardGprCountdown(s,{5,2});
  assert(s.gpr[5]==100 && s.downcount==50);
  s.monitor=false;
  FastForwardGprCountdown(s,{5,2});
  assert(s.gpr[5]==76 && s.downcount==2);
  assert(CI_IsPsqAddressPair(0x39690008,0xe0eb0000));
  for (auto add:{0x39600008u,0x38090008u,0x3d690008u,0x39490008u})
    assert(!CI_IsPsqAddressPair(add,0xe0eb0000));
  for (auto load:{0xe0e00000u,0xe4eb0000u,0xf0eb0000u,0x80eb0000u})
    assert(!CI_IsPsqAddressPair(0x39690008,load));
  struct Tape {
    PsqAddressOperands pair;
    std::uintptr_t next;
  } tape{{9,8,{interpreter,nullptr,0x1004,0xe0eb0000}},reinterpret_cast<std::uintptr_t>(&taken_exit)+CHAIN_TAG};
  s_chain_base=reinterpret_cast<const u8*>(&tape);
  std::mt19937 rng(69);
  for (int i=0;i<16384;++i) {
    const u32 base=i%2?9:11, original=rng(), delta=u32(s16(rng()));
    const u32 inst=0xe0eb0000 | (rng()&0xffff);
    tape.pair.base=base;
    tape.pair.displacement=delta;
    tape.pair.load.inst.hex=inst;
    for(bool chain:{false,true}) {
      s.gpr[base]=original;
      auto reference=s;
      reference.gpr[11]=original+delta;
      const s32 advance=(chain ? PsqAddressLoad<true> : PsqAddressLoad<false>)(s,&tape.pair);
      assert(advance==(chain ? 1 : s32(sizeof(tape.pair))));
      assert(!memcmp(s.gpr,reference.gpr,sizeof(s.gpr)));
      assert(probe.inst==inst && probe.pc==0x1004);
      assert(probe.address==original+delta+u32(s32(s16((inst&4095)<<4))>>4));
    }
  }
  tape.pair.base=9;
  tape.pair.displacement=8;
  tape.pair.load.inst.hex=0xe0eb0000;
  struct Separate {
    MicroOpPayload add;
    std::uintptr_t next;
    InterpretOperands load;
  } seq{{11,9,0,0,8},reinterpret_cast<std::uintptr_t>(
          &LoadStoreFast<CIMemKind::PSQL,false,false,false,false,false>)+CHAIN_TAG,tape.pair.load};
  AnyCallback volatile a=separate_addi, b=PsqAddressLoad<false>;
  compare("addi + psq_l dispatch (load probe)",1000000,[&](int i){
    s.gpr[9]=u32(i); s_chain_base=reinterpret_cast<const u8*>(&seq); a(s,&seq); return probe.address;
  },[&](int i){
    s.gpr[9]=u32(i); s_chain_base=reinterpret_cast<const u8*>(&tape); b(s,&tape); return probe.address;
  });
  // A run of dependent callbacks as in the GNDE69 transform loop. Use the same indirect
  // successor convention for both legs. Only the address / dispatch work differs.
  struct UnfusedTape { Separate ops; std::uintptr_t next; };
  std::vector<UnfusedTape> unpacked;
  std::vector<Tape> packed;
  for (u32 i=0;i<6;++i) {
    const bool last=i==5;
    u32 reg=11-(i&1), offset=(i+1)*8;
    auto inst=UGeckoInstruction(0xe0000000 | ((i+7)<<21) | (reg<<16));
    auto next=[&](AnyCallback f){return reinterpret_cast<std::uintptr_t>(last ? taken_exit : f)+CHAIN_TAG;};
    const auto load=reinterpret_cast<std::uintptr_t>(
        &LoadStoreFast<CIMemKind::PSQL,false,false,true,false,false>)+CHAIN_TAG;
    InterpretOperands op{interpreter,nullptr,0x1004+8*i,inst};
    unpacked.push_back({{{u8(reg),9,0,0,offset},load,op},next(separate_addi)});
    packed.push_back({{9,offset,op},next(PsqAddressLoad<true>)});
  }
  AnyCallback volatile start=PsqAddressLoad<true>;
  compare("six chained addi + psq_l (load probes)",500000,[&](int i){
    s.gpr[9]=u32(i); a(s,unpacked.data()); return probe.address;
  },[&](int i){
    s.gpr[9]=u32(i); start(s,packed.data()); return probe.address;
  });
}
// Exercise both production chain exits. Only the two displaced memory handlers are
// probes, so the test can distinguish an ordered fallback from a direct RAM access.
namespace PollFixture {
""" + record("UpdatePollCounterOperands") + r"""
u32 slow_word=0;
template<CIMemKind kind, bool, bool, bool, bool>
void LoadStoreFast(State& state, const InterpretOperands* op) {
  ++slow_calls;
  if constexpr(kind==CIMemKind::LWZ) {
    assert(op->current_pc==0x1000);
    state.gpr[op->inst.RD]=slow_word;
  } else {
    assert(op->current_pc==0x1008);
    slow_word=state.gpr[op->inst.RS];
  }
}
template<bool chain>
""" + function(cpp,"s32 CachedInterpreter::UpdatePollCounter(PowerPC::PowerPCState&") + r"""
void test() {
  Interpreter interpreter;
  struct Tape {
    UpdatePollCounterOperands counter;
    std::uintptr_t next;
  } tape{{0x1000,9,{interpreter,nullptr,0x1000,0x8121000c},
                  {interpreter,nullptr,0x1008,0x9121000c}},
         reinterpret_cast<std::uintptr_t>(&taken_exit)+CHAIN_TAG};
  s_chain_base=reinterpret_cast<const u8*>(&tape);
  for (bool chain:{false,true}) {
    for (u32 scenario=0;scenario<5;++scenario) {
      State s{};
      s.gpr[1]=scenario==1?sizeof(ram):scenario==2?1:0;
      s.msr.LE=scenario==3;
      s.Exceptions=scenario==4;
      slow_calls=0;
      slow_word=0xffffffff;
      ram[3]=Common::swap32(255u);
      const s32 advance=(chain?UpdatePollCounter<true>:UpdatePollCounter<false>)(s,&tape.counter);
      assert(advance==(chain?1:s32(sizeof(tape.counter))));
      assert(s.gpr[9]==(scenario?0:256));
      assert(Common::swap32(ram[3])==(scenario?255:256));
      assert(slow_calls==(scenario?2:0) && slow_word==(scenario?0:0xffffffff));
    }
  }
}
}
int main() { PollFixture::test(); test_address_pair(); test_branches(); test_cache(); test_transfers(); test_psq(); }
"""
with tempfile.TemporaryDirectory() as tmp:
    cpp = Path(tmp) / "test.cpp"
    exe = Path(tmp) / "test"
    cpp.write_text(code)
    for args in [["-O1","-DCHECK_ONLY","-fsanitize=address,undefined","-fno-sanitize-recover=all"], ["-O3"]]:
        sp.run(["xcrun","clang++","-std=c++23","-fno-access-control","-ISource/Core","-IExternals/fmt/fmt/include",*args,str(cpp),"-o",str(exe)],check=True)
        sp.run([str(exe)],check=True)
        sp.run(["xcrun", "clang++", "-std=c++23", "-ISource/Core", "-IExternals/fmt/fmt/include",
                *args, "Tools/jitless-cpu/efb-prewarm.cpp", "-o", str(exe)], check=True)
        sp.run([str(exe)], check=True)
