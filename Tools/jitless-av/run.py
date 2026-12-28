#!/usr/bin/env python3
"""Run on Apple Silicon from the repo root. Test actual kernels with isolated I/O fixtures."""
from pathlib import Path
import subprocess as sp
import tempfile

root = Path("Source/Core")
video = (root / "VideoCommon/VertexLoaderNEON.cpp").read_text()
metal = (root / "VideoBackends/Metal/MTLBoundingBox.mm").read_text()
ax = root / "Core/HW/DSPHLE/UCodes"
voice = (ax / "AXVoice.h").read_text()
gc = (ax / "AX.cpp").read_text()


def function(src, start):
    a = src.index(start)
    return src[a:src.index("\n}", a) + 2] + "\n"


decoders = video[video.index("template <typename I>\nDOLPHIN_FORCE_INLINE u32 ReadIndexLocal"):
                 video.index("template <typename I, int N>\nTPipelineFunction PosIndexedFunction")]
updates = gc[gc.index("    const bool has_updates ="):gc.index("      ProcessVoice(", gc.index("    const bool has_updates ="))]
read = function(metal, "std::vector<BBoxType> Metal::BoundingBox::Read").replace("@autoreleasepool", "")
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
#include <arm_neon.h>
#include "Common/Inline.h"
#include "Common/Swap.h"
#ifndef _M_ARM_64
#define _M_ARM_64
#endif
const u8* g_video_buffer_read_ptr;
u8* g_vertex_manager_write_ptr;
namespace CPArray {enum {Position,Color0,TexCoord0};}
struct {u32 array_strides[3]={12,4,8};} g_main_cp_state;
namespace VertexLoaderManager {
  float position_cache[3][3];
  const u8* cached_arraybases[3];
}
struct VertexLoader {
  int m_tcIndex=0,m_colIndex=0,m_texmtxwrite=0,m_texmtxread=0,m_remaining=0,m_skippedVertices=0;
  float m_posScale=0.25f,m_tcScale[1]={0.125f};
  bool m_vertexSkip=false;
  struct {int stride=20;} m_native_vtx_decl;
};
using TPipelineFunction=void(*)(VertexLoader*);
struct VertexLoaderNEON {
  VertexLoader m_ctx;
  int m_numLoadedVertices=0;
  std::vector<TPipelineFunction> m_pipeline;
  int RunVertices(const u8*,u8*,int);
  [[gnu::noinline]] int Reference(const u8* src,u8* dst,int count) {
    g_vertex_manager_write_ptr=dst; g_video_buffer_read_ptr=src;
    m_numLoadedVertices+=count; m_ctx.m_skippedVertices=0;
    for (m_ctx.m_remaining=count-1;m_ctx.m_remaining>=0;--m_ctx.m_remaining) {
      m_ctx.m_tcIndex=m_ctx.m_colIndex=m_ctx.m_texmtxwrite=m_ctx.m_texmtxread=0;
      for (auto f:m_pipeline) f(&m_ctx);
    }
    return count-m_ctx.m_skippedVertices;
  }
};
""" + function(video, "void SkipVertex(") + decoders + function(video, "int VertexLoaderNEON::RunVertices(") + r"""
template<class P, class T>
void test_loader(const char* name, bool color=false) {
  std::mt19937 rng(7412);
  std::vector<u8> data(65536*12);
  for (auto& v:data) v=rng();
  for (auto& base:VertexLoaderManager::cached_arraybases) base=data.data();
  VertexLoaderNEON l;
  l.m_pipeline.push_back(Pos_ReadIndex_Local<u16,P,3>);
  if (color) l.m_pipeline.push_back(Color_ReadIndex_Local_32b_8888<u16>);
  l.m_pipeline.push_back(TexCoord_ReadIndex_Local<u16,T,2>);
  l.m_pipeline.push_back(SkipVertex);
  const int stride=color?24:20, bytes=color?6:4;
  l.m_ctx.m_native_vtx_decl.stride=stride;
  std::array<u8,6*256+1> src{};
  std::array<u8,24*256+2> a{},b{};
  for (auto& v:src) v=rng();
  // Unaligned stream and destinations, sentinel in the position cache window.
  const u8* in=src.data()+1;
  for (int count=0;count<=256;++count) {
    if (count) {
      src[1+bytes*(count-1)]=src[2+bytes*(count-1)]=(count%7==1)?255:u8(count%11);
    }
    a.fill(0xcd); b=a;
    auto& cache=VertexLoaderManager::position_cache;
    float previous[3][3];
    memset(cache,0x17,sizeof(cache));
    int valid=l.Reference(in,a.data()+1,count);
    memcpy(previous,cache,sizeof(cache)); memset(cache,0x17,sizeof(cache));
    assert(l.RunVertices(in,b.data()+1,count)==valid && a==b);
    assert(!memcmp(cache,previous,sizeof(cache)) && g_video_buffer_read_ptr==in+count*bytes);
    assert(g_vertex_manager_write_ptr==b.data()+1+valid*stride);
  }
  compare(name,12000,[&](int){return l.Reference(in,a.data()+1,256);},
                     [&](int){return l.RunVertices(in,b.data()+1,256);});
}

using BBoxType=int;
constexpr int NUM_BBOX_VALUES=4;
#define ICUBE_SCOPED_STALL(...)
struct { int iBBoxSyncMode; } g_ActiveConfig;
namespace Core {bool deterministic; bool WantsDeterminism(){return deterministic;}}
struct Tracker {
  bool pending,busy,ready;
  int passes,flushes,waits;
  bool HasPendingBBoxDraws() const {return pending;}
  bool GPUBusy() const {return busy;}
  void EndRenderPass(){++passes;}
  void FlushEncoders(){++flushes;}
  void WaitForFlushedEncoders(){++waits;}
  void NotifyOfCPUGPUSync(){}
  bool ReadLatestBBoxSnapshot(int* out) {
    if (!ready) return false;
    for(int i=0;i<4;++i) out[i]=100+i;
    return true;
  }
} tracker, *g_state_tracker=&tracker;
namespace Metal {
struct BoundingBox {
  bool m_written_since_read;
  int m_cpu_buffer_ptr[4]={10,11,12,13};
  std::vector<int> Read(u32,u32,bool);
};
}
""" + read + r"""
void test_metal() {
  Metal::BoundingBox box{};
  for (int bits=0;bits<128;bits++) {
    g_ActiveConfig.iBBoxSyncMode=bits&1;
    Core::deterministic=bits&2;
    bool sync=bits&4;
    box.m_written_since_read=bits&8;
    tracker={bool(bits&16),bool(bits&32),bool(bits&64)};
    auto result=box.Read(1,2,sync);
    bool snap=!(bits&7) && (bits&64);
    int expected=snap?101:11;
    assert(result.size()==2 && result[0]==expected && result[1]==expected+1);
    assert(tracker.passes==(bits!=64) && tracker.flushes==tracker.passes && tracker.waits==!snap);
  }
  // Deterministic operation counts, no GPU wall-time claim.
  tracker={false,false,true};
  g_ActiveConfig.iBBoxSyncMode=0; Core::deterministic=false;
  for(int i=0;i<10000;++i) { tracker.pending=i%4==0; box.Read(0,4,false); }
  assert(tracker.flushes==2500);
  printf("Metal simulated read trace: 10000 -> %d flush requests\n",tracker.flushes);
}

#include "Common/BitUtils.h"
#include "Core/HW/DSPHLE/UCodes/AXStructs.h"
using namespace DSP::HLE;
#define PB_TYPE AXPB
""" + function(voice,"s16 ClampS16(") + function(voice,"void MixAdd(") + \
    function(voice,"void ApplyUpdatesForMs(") + r"""
PBUpdateData memory{};
int reads=0;
[[gnu::noinline]] PBUpdateData LoadPBUpdates(const PBUpdateData& data,const AXPB&) {
  ++reads;
  return data;
}
[[gnu::noinline]] u32 optimized(AXPB& pb) {
    u32 result=0;
""" + updates + r"""
      result|=pb.running<<curr_ms;
    }
    return result;
}
[[gnu::noinline]] u32 reference(AXPB& pb) {
  u32 result=0;
  auto data=LoadPBUpdates(memory,pb);
  for (int i=0;i<5;i++) {
    ApplyUpdatesForMs(i,pb,pb.updates.num_updates,data);
    result|=pb.running<<i;
  }
  return result;
}
void test_updates() {
  for (int mask=0;mask<32;++mask) {
    AXPB a{};
    for (int i=0;i<5;++i) {
      a.updates.num_updates[i]=(mask>>i)&1;
      memory[i]={offsetof(AXPB,running)/2,u16((i+1)&1)};
    }
    AXPB b=a;
    reads=0;
    auto r=optimized(b);
    assert(reads==(mask!=0) && reference(a)==r && !memcmp(&a,&b,sizeof(a)));
  }
  AXPB a{},b{};
  compare("AX no-update subframes (RAM copy model)",500000,
    [&](int){return reference(a);},[&](int){return optimized(b);});
}

[[gnu::noinline]] void original(int* out,const s16* input,u32 count,VolumeData* vd,s16* dpop,bool ramp) {
  for (u32 i=0;i<count;i++) {
    *dpop=ClampS16((s64(input[i])*vd->volume)>>15);
    out[i]+=*dpop;
    if (ramp) vd->volume+=vd->volume_delta;
  }
}
void test_mix() {
  std::mt19937 rng(164);
  std::array<int,100> a{},b{};
  s16 input[100],x,y;
  for (auto& v:input) v=rng();
  input[1]=-32768; input[2]=32767;
  for (bool ramp:{false,true}) for (int n=0;n<=96;n++)
    for (int gain:{0,1,16384,32767,32768,32769,65535,int(rng()&65535)}) {
      for (int& v:a) v=rng()%100000;
      b=a; x=y=77;
      VolumeData l{u16(gain),u16(rng())}, r=l;
      original(a.data()+1,input+1,n,&l,&x,ramp);
      MixAdd(b.data()+1,input+1,n,&r,&y,ramp);
      assert(a==b && l.volume==r.volume && l.volume_delta==r.volume_delta && x==y);
    }
  VolumeData g{52741,0};
  for (int n:{32,96}) {
    compare(n==32?"AX mix 32":"AX mix 96",200000,
      [&](int i){if(!(i%4096)) a.fill(0); original(a.data(),input,n,&g,&x,false); return x;},
      [&](int i){if(!(i%4096)) b.fill(0); MixAdd(b.data(),input,n,&g,&y,false); return y;});
  }
}
int main() {
  test_loader<float,float>("XYZ f32, ST f32 x 256");
  test_loader<s16,s16>("XYZ s16, ST s16 x 256");
  test_loader<s16,float>("XYZ s16, ST f32 x 256");
  test_loader<float,float>("XYZ f32, RGBA8, ST f32 x 256",true);
  test_loader<float,s16>("unspecialized fallback x 256");
  test_metal();
  test_updates();
  test_mix();
}
"""
with tempfile.TemporaryDirectory() as tmp:
    cpp = Path(tmp) / "test.cpp"
    exe = Path(tmp) / "test"
    cpp.write_text(code)
    for args in [["-O1","-DCHECK_ONLY","-fsanitize=address,undefined","-fno-sanitize-recover=all"], ["-O3"]]:
        sp.run(["xcrun","clang++","-std=c++23","-fno-access-control","-ISource/Core","-IExternals/fmt/fmt/include",*args,str(cpp),"-o",str(exe)],check=True)
        sp.run([str(exe)],check=True)
