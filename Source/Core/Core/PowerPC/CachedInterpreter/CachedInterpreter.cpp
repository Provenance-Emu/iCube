// Copyright 2014 Dolphin Emulator Project
// SPDX-License-Identifier: GPL-2.0-or-later

#include "Core/PowerPC/CachedInterpreter/CachedInterpreter.h"

#include "Core/PowerPC/CachedInterpreter/CIRDelay.h"
#include "Core/PowerPC/CachedInterpreter/CIRPollCounter.h"
#include "Core/PowerPC/CachedInterpreter/CIRRegisterTransfer.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cstdio>
#include <cstring>
#include <memory>
#include <optional>
#include <span>
#include <sstream>
#include <type_traits>
#include <utility>
#include <vector>

#include <fmt/ostream.h>

#include "Common/Assert.h"
#include "Common/CommonTypes.h"
#include "Common/GekkoDisassembler.h"
#include "Common/Config/Config.h"
#include "Common/Logging/Log.h"
#include "Common/Swap.h"
#include "Core/Config/MainSettings.h"
#include "Core/ConfigManager.h"
#include "Core/Core.h"
#include "Core/CoreTiming.h"
#include "Core/HLE/HLE.h"
#include "Core/HW/CPU.h"
#include "Core/HW/GPFifo.h"
#include "Core/HW/Memmap.h"
#include "Core/Host.h"
#include "Core/PowerPC/CachedInterpreter/CIRMatrix.h"
#include "Core/PowerPC/Gekko.h"
#include "Core/PowerPC/Interpreter/Interpreter.h"
#include "Core/PowerPC/Interpreter/Interpreter_FPUtils.h"
#include "Core/PowerPC/Interpreter/Quantization.h"
#include "Core/PowerPC/Jit64Common/Jit64Constants.h"
#include "Core/PowerPC/JitInterface.h"
#include "Core/PowerPC/MMU.h"
#include "Core/PowerPC/PPCAnalyst.h"
#include "Core/PowerPC/PowerPC.h"
#include "Core/System.h"

CachedInterpreter::CachedInterpreter(Core::System& system) : JitBase(system), m_block_cache(*this)
{
}

CachedInterpreter::~CachedInterpreter() = default;

// iCube: direct-pointer load/store page lookup. Memory keeps one host pointer per 128 KiB BAT page
// (null = MMIO / unmapped / page-table-mapped), rebuilt on every DBAT change, for the logical and the
// physical address space; these are the same tables the JITs use when there is no fastmem arena. One
// load resolves an effective address to host memory under ANY BAT layout, real mode included, where the
// old compare chain hardcoded the default 0x80/0x90/0xC0/0xD0 windows. Set in Init.
namespace
{
constexpr u32 CI_PAGE_OFFSET_MASK = PowerPC::BAT_PAGE_SIZE - 1;

static const void* const* s_logical_pages = nullptr;
// Cache-inhibited (uncached mirror) BATs: a sub-word store through one has data-duplication and
// PI-interrupt side effects in the generic path, so byte/half stores consult the WI bit first.
static const PowerPC::BatTable* s_dbat_table = nullptr;
static GPFifo::GPFifoManager* s_gpfifo = nullptr;
static bool s_low_dcbz_hack = false;
// MAIN_CIR_MEM_MICROOPS: pack integer load/stores into fused micro-op runs (A/B switch).
static bool s_mem_microops = true;
// MAIN_CIR_LONG_BLOCKS: analyzer conditional-continue + branch-follow (see ContinueIfNpc).
static bool s_long_blocks = true;
// Each experiment can be isolated without disabling the rest of the memory/branch dispatcher.
static bool s_quantized_stores = true;
static bool s_quantized_loads = true;
static bool s_poll_counters = true;
struct CI_LoadFusionOptions
{
  bool words = false;
  bool narrow = false;
  bool unsigned_words = false;
  bool indexed_returns = false;
  bool ordered = false;
  bool signed_registers = false;
};
static CI_LoadFusionOptions s_load_fusion;
static bool s_compare_return_fusion = true;
static bool s_gpr_countdowns = true;
static bool s_skip_cache_hints = true;
static bool s_psq_address_fusion = true;
static bool s_matrix_loads = true;
static bool s_register_bursts = true;
// MAIN_CIR_MICRO_PAIRS: fused micro-op pairs (see MicroOpHandlers::GetPair).
static bool s_micro_pairs = true;
// MAIN_CIR_GP_COPY_FUSION: fuse a run of lbz/stb-to-the-write-gather-pipe pairs (see
// ExecuteFusedGpCopy). Read once at codegen time; when off the recognizer never runs.
static bool s_gp_copy_fusion = true;

// Blocks are compiled per MSR.DR state (it is one of the block-cache feature flags, and every link
// re-checks the flags), so DR is an emit-time constant: the direct-pointer path is only emitted into
// DR = 1 blocks and its handlers go straight to the logical table. DR = 0 (real-mode) blocks keep the
// generic records. ppc_state is unused but kept so call sites read the same.
static inline u8* CI_PagePtr(const PowerPC::PowerPCState& /*ppc_state*/, u32 ea)
{
  return const_cast<u8*>(static_cast<const u8*>(s_logical_pages[ea >> PowerPC::BAT_INDEX_SHIFT]));
}

static inline bool CI_IsWriteInhibitedPage(const PowerPC::PowerPCState& /*ppc_state*/, u32 ea)
{
  return ((*s_dbat_table)[ea >> PowerPC::BAT_INDEX_SHIFT] & PowerPC::BAT_WI_BIT) != 0;
}

// The gather-pipe test on an already-translated PHYSICAL address, spelled exactly as
// MMU::WriteToHardware spells it. The 0xFFFFF000 mask is deliberate and load-bearing: the 750CL
// manual (9.4.2, page 327) says a noncacheable store matching WPAR[GB_ADDR] in bits 0-26 but with a
// nonzero low tail still reaches the buffer, and Pac-Man World 3 depends on that (bug 8386). Shared
// with the self-test so the two can never drift apart.
constexpr bool CI_GatherPipePhysicalMatch(u32 physical)
{
  return (physical & 0xFFFFF000) == GPFifo::GATHER_PIPE_PHYSICAL_ADDRESS;
}

// True when a store to `ea` is a gather-pipe write exactly as MMU::WriteToHardware would classify it
// (BAT-translate under MSR.DR, then match the masked physical address).
static inline bool CI_IsGatherPipeWrite(const PowerPC::PowerPCState& ppc_state, u32 ea)
{
  // DR = 1 (see CI_PagePtr): always BAT-translated.
  const u32 bat = (*s_dbat_table)[ea >> PowerPC::BAT_INDEX_SHIFT];
  if ((bat & PowerPC::BAT_MAPPED_BIT) == 0)
    return false;
  const u32 physical = (bat & PowerPC::BAT_RESULT_MASK) | (ea & CI_PAGE_OFFSET_MASK);
  return CI_GatherPipePhysicalMatch(physical);
}

// iCube: GX command streams are runs of stores to the write-gather pipe, far too frequent for the cold
// path. This is GPFifoManager::FastWriteN inlined (big-endian bytes at ppc_state.gather_pipe_ptr);
// the burst check GPFifoManager::WriteN does after it stays out of line and is only needed when the
// pipe reaches GATHER_PIPE_SIZE. Returns 0 = not a (plain, aligned, in-page) pipe store, nothing done;
// 1 = stored; 2 = stored and the caller must run CheckGatherPipe().
template <typename T>
inline int CI_GatherPipeFastStore(PowerPC::PowerPCState& ppc_state, u32 ea, T value)
{
  constexpr u32 gather_pipe_page_size = 0x1000;
  constexpr u32 align_mask = sizeof(T) >= 4 ? 3 : sizeof(T) - 1;
  if ((ea & (gather_pipe_page_size - 1)) + sizeof(T) > gather_pipe_page_size ||
      (ea & align_mask) != 0 || !CI_IsGatherPipeWrite(ppc_state, ea))
  {
    return 0;
  }
  if constexpr (sizeof(T) == 8)
    value = Common::swap64(value);
  else if constexpr (sizeof(T) == 4)
    value = Common::swap32(value);
  else if constexpr (sizeof(T) == 2)
    value = Common::swap16(value);
  std::memcpy(ppc_state.gather_pipe_ptr, &value, sizeof(T));
  ppc_state.gather_pipe_ptr += sizeof(T);
  const auto pending = static_cast<std::size_t>(ppc_state.gather_pipe_ptr -
                                                ppc_state.gather_pipe_base_ptr);
  return pending >= GPFifo::GATHER_PIPE_SIZE ? 2 : 1;
}

// iCube: what a FLOAT-typed psq_st / psq_stx appends to the write-gather pipe: ps0 (and ps1 unless
// W is set) converted exactly as the interpreter's QUANTIZE_FLOAT branch converts them
// (ConvertToSingleFTZ, no scale), big-endian. This is the generic path's two Write32 calls with
// GPFifoManager::FastWrite32 inlined; the burst check stays with the caller, once per instruction,
// the same way the stfd fast path runs it once after its eight bytes (the pipe has
// GATHER_PIPE_EXTRA_SIZE of headroom, and UpdateGatherPipe bursts whole 32-byte chunks either way).
// Returns true when the pipe reached GATHER_PIPE_SIZE and the caller must run the check. Driven by
// the self-test as well, so test and ship cannot diverge.
inline bool CI_GatherPipeAppendPsqFloat(PowerPC::PowerPCState& ppc_state, u64 ps0_bits,
                                        u64 ps1_bits, bool single)
{
  u8* gp = ppc_state.gather_pipe_ptr;
  const u32 word0 = Common::swap32(ConvertToSingleFTZ(ps0_bits));
  std::memcpy(gp, &word0, sizeof(u32));
  gp += sizeof(u32);
  if (!single)
  {
    const u32 word1 = Common::swap32(ConvertToSingleFTZ(ps1_bits));
    std::memcpy(gp, &word1, sizeof(u32));
    gp += sizeof(u32);
  }
  ppc_state.gather_pipe_ptr = gp;
  return static_cast<std::size_t>(gp - ppc_state.gather_pipe_base_ptr) >= GPFifo::GATHER_PIPE_SIZE;
}

// iCube: the byte kernel behind the fused gather-pipe copy (see ExecuteFusedGpCopy) — and the single
// piece of it the self-test drives, so test and ship can never diverge. Appends `count` bytes to the
// pipe ONE AT A TIME in program order; each byte is loaded from `src_page` immediately before it is
// appended and written to its destination GPR, exactly where the unfused `lbz rD,k(rA)` would, so a
// burst that rewrote the source region is observed by the following loads just as it would be
// unfused. `flush` runs at EXACTLY the points GPFifoManager::WriteN's gather-pipe check would find
// the pipe full — immediately after the byte that brings the pipe to GATHER_PIPE_SIZE, before the
// next load — and ppc_state.gather_pipe_ptr is published before and re-read after it, because the
// flush both consumes and rewinds the pipe. Nothing is batched and no check is deferred: all the
// fusion removes is the per-store address translation and record dispatch.
template <typename Flush>
inline void CI_GatherPipeCopyBytes(PowerPC::PowerPCState& ppc_state, const u8* src_page,
                                   u32 load_base, const s16* load_off, const u8* dest, u32 count,
                                   Flush&& flush)
{
  u8* gp = ppc_state.gather_pipe_ptr;
  for (u32 k = 0; k < count; ++k)
  {
    const u32 ea = load_base + static_cast<u32>(s32{load_off[k]});
    const u8 value = src_page[ea & CI_PAGE_OFFSET_MASK];
    ppc_state.gpr[dest[k]] = value;
    *gp++ = value;
    if (static_cast<std::size_t>(gp - ppc_state.gather_pipe_base_ptr) >= GPFifo::GATHER_PIPE_SIZE)
        [[unlikely]]
    {
      ppc_state.gather_pipe_ptr = gp;
      flush();
      gp = ppc_state.gather_pipe_ptr;
    }
  }
  ppc_state.gather_pipe_ptr = gp;
}

// D-form instruction word, so the fused copy's fall-back path can hand the unchanged micro-op
// handlers the exact `lbz`/`stb` they would have seen unfused (CI_SlowMem re-decodes from it).
constexpr u32 CI_MakeDForm(u32 opcd, u32 rd, u32 ra, s16 displacement)
{
  return (opcd << 26) | (rd << 21) | (ra << 16) | (static_cast<u32>(displacement) & 0xFFFF);
}

}  // namespace

// iCube: record chaining (see CachedInterpreterEmitter::WriteChainable). A chain-capable record leaves
// through CI_CHAIN_EXIT: the `chain` variant tail-calls the record that follows it on the tape (the
// emitter only selects that variant when the successor is chain-capable too, so its slot is tagged);
// the other variant returns to ExecuteOneBlock the distance from the HEAD of the chain, which the
// executor published in s_chain_base before entering it. CPU thread only.
#if defined(__clang__)
#define CI_MUSTTAIL [[clang::musttail]]
#else
#define CI_MUSTTAIL
#endif
static const u8* s_chain_base = nullptr;
// MAIN_CIR_RECORD_CHAINING, for the one chain hop decided at run time (LinkBlock -> successor block).
static bool s_chain_links = true;
// Per-dispatcher-entry link guards, owned by ExecuteOneBlock and consumed by LinkBlock (which may
// follow many links without the executor seeing any of them).
static u32 s_linked_hops = 0;
// MAIN_CIR_PROFILE || MAIN_CIR_BLOCK_LINKING_VALIDATE, folded so LinkBlock tests one flag.
static bool s_link_instrumented = false;
// The one Interpreter of this System, for cold paths that have no record field to carry it.
static Interpreter* s_interpreter = nullptr;

#define CI_CHAIN_EXIT(CHAIN, PAYLOAD, PAYLOAD_SIZE)                                                \
  do                                                                                               \
  {                                                                                                \
    const u8* const ci_next = static_cast<const u8*>(PAYLOAD) + (PAYLOAD_SIZE);                    \
    if constexpr (CHAIN)                                                                           \
    {                                                                                              \
      std::uintptr_t ci_slot;                                                                      \
      std::memcpy(&ci_slot, ci_next, sizeof(ci_slot));                                             \
      CI_MUSTTAIL return reinterpret_cast<AnyCallback>(ci_slot - CHAIN_TAG)(                       \
          ppc_state, ci_next + sizeof(AnyCallback));                                               \
    }                                                                                              \
    else                                                                                           \
    {                                                                                              \
      return static_cast<s32>(ci_next - s_chain_base);                                             \
    }                                                                                              \
  } while (false)

namespace
{
// iCube WIN#2: CR0/XER side-effect helpers for the micro-op handlers. Byte-exact mirrors of the
// rebaseline interpreter's Interpreter::Helper_UpdateCR0 / Helper_IntCompare SO behavior /
// Helper_Carry / Helper_HasAddOverflowed — ported verbatim from the good branch so a fused op's
// CR/XER write is indistinguishable from the generic interpreter op it replaces. CRITICAL: do not
// paraphrase; these reproduce the exact SO/GT-on-zero and carry-chain semantics.
static inline void CI_UpdateCR0(PowerPC::PowerPCState& ppc_state, u32 value)
{
  const s64 sign_extended = s64{s32(value)};
  u64 cr_val = u64(sign_extended);

  if (value == 0)
  {
    // Preserve GT semantics when setting SO on zero -> non-zero transition.
    cr_val |= 1ULL << 63;
  }

  cr_val = (cr_val & ~(1ULL << PowerPC::CR_EMU_SO_BIT)) |
           (u64{ppc_state.GetXER_SO()} << PowerPC::CR_EMU_SO_BIT);

  ppc_state.cr.fields[0] = cr_val;
}

// Integer compare result, written in the CR's internal format without the PPC-format round trip
// (three csets, an SO branch and a table load). Bit-identical to Helper_IntCompare + SetField: the
// table SetField indexes IS PPCToInternal, and SO is just CR_EMU_SO_BIT OR-ed in.
static inline void CI_WriteCompare(PowerPC::PowerPCState& ppc_state, u32 crfd, bool less, bool greater)
{
  using CR = PowerPC::ConditionRegister;
  constexpr u64 lt = CR::PPCToInternal(PowerPC::CR_LT);
  constexpr u64 gt = CR::PPCToInternal(PowerPC::CR_GT);
  constexpr u64 eq = CR::PPCToInternal(PowerPC::CR_EQ);
  const u64 value = less ? lt : (greater ? gt : eq);
  ppc_state.cr.fields[crfd] = value | (u64{ppc_state.GetXER_SO()} << PowerPC::CR_EMU_SO_BIT);
}

// Carry/overflow helpers matching Interpreter semantics.
static inline bool CI_Helper_Carry(u32 value1, u32 value2)
{
  return value2 > (~value1);
}

static inline bool CI_HasAddOverflowed(u32 x, u32 y, u32 result)
{
  // If x and y have the same sign, but the result is different then an overflow has occurred.
  return (((x ^ result) & (y ^ result)) >> 31) != 0;
}
}  // anonymous namespace

// iCube WIN#1: route integer D-form/X-form load/stores through the PIC direct-pointer fast path
// (MAIN_CIR_PIC_LOADSTORE). Read once in Init. The !jo.memcheck and !FL_USE_FPU gates are ALWAYS
// enforced at the emission site regardless of this flag; the flag only opts the fast path in/out for
// on-device A/B. Default ON (see MainSettings.cpp). UNVALIDATED on-device — needs bit-exact dual-run.
static bool s_pic_loadstore = false;

// iCube WIN#3: the per-block PowerPC performance-monitor (PMC) update is now gated at the call
// sites on PowerPC::PerformanceMonitorActive(ppc_state) (MMCR0/MMCR1 non-zero). This replaces the
// old default-off MAIN_CIR_SKIP_PERF_MONITOR skip flag: it skips the update for the common case
// (game never configured the PMC) while staying bit-accurate for titles that do, so no opt-in flag
// is needed. The MAIN_CIR_SKIP_PERF_MONITOR config entry is left defined (harmless, now unread).

// iCube: when true, the emission site routes whitelisted hot integer-ALU ops to a specialized,
// directly-dispatched callback (see InterpretSpecialized) instead of the generic Interpret
// trampoline. Read once in Init (cheap per-op bool check at compile time). Default OFF.
static bool s_specialized_ops = false;
// iCube: when true, each specialized callback re-derives and asserts the dispatch bookkeeping
// against the generic Interpret<write_pc> contract before committing the real handler.
static bool s_specialized_ops_validate = false;
// iCube: when true, the emission site ALSO routes whitelisted hot FP load/store ops (the
// CIR_SPECIALIZED_FP_LS_OPS set) through the specialized direct-dispatch. SEPARATE from s_specialized_ops
// so FP-LS can be A/B-tested independently of the (default-ON) integer specialization. Default OFF: when
// false, FP-LS fall through to the unchanged generic Interpret<false> emit — no marker callback is ever
// written for them, so the callback stream is byte-identical to the flag-off baseline. Read once in Init.
static bool s_specialized_fp_ls = false;
// iCube: when true, the emission site ALSO routes the hot paired-single quantized load/store ops (the
// CIR_SPECIALIZED_PSQ_OPS set) through the specialized direct-dispatch. SEPARATE from both s_specialized_ops
// and s_specialized_fp_ls so psq can be A/B-tested independently. ORTHOGONAL to MAIN_CIR_PSQ_FASTPATH (a
// compute opt inside the handler) — this only changes how the handler is CALLED. Default OFF: when false,
// psq ops fall through to the unchanged generic Interpret<false> emit — no marker callback is ever written
// for them, so the callback stream is byte-identical to the flag-off baseline. Read once in Init.
static bool s_specialized_psq = false;
// iCube: when true, the emission site ALSO routes the hot FP + paired-single ARITHMETIC ops (the
// CIR_SPECIALIZED_FP_ARITH_OPS + CIR_SPECIALIZED_PS_ARITH_OPS sets) through the specialized direct-dispatch.
// SEPARATE from s_specialized_ops / s_specialized_fp_ls / s_specialized_psq so FP/PS arith can be A/B-tested
// independently. Unlike the load/store sets these handlers are register-file/FPSCR-only and idempotent =>
// double-run-validate-safe (NOT in IsLoadStoreSpecOp). Default OFF: when false these ops fall through to the
// unchanged generic Interpret<false> emit — no marker callback is ever written for them, so the callback
// stream is byte-identical to the flag-off baseline. Read once in Init.
static bool s_specialized_fp_arith = false;

// Optional host register hints, sampled at boot. The state is normally already hot.
static bool s_prefetch_enabled = false;

// iCube Phase-0 gate-0 SECONDARY/confirmatory discriminators (DEBUG; default 0 = inert, byte-identical).
// The DECISIVE stride test is the compile-time CIR_TAPE_PAD_BYTES pad on the operand structs; these two
// runtime knobs corroborate cheaply. Read once in Init. Distinct from s_prefetch_enabled above (which
// prefetches the register file, not the tape).
//  - s_tape_prefetch_dist: __builtin_prefetch the tape this many bytes ahead in ExecuteOneBlock.
//  - s_tape_thrash_stride: touch one cold scratch line per op (lazily-allocated scratch) to probe
//    memory-subsystem sensitivity. Confirmatory only; the volatile sink defeats dead-load elimination.
static int s_tape_prefetch_dist = 0;
static int s_tape_thrash_stride = 0;
static u8* s_tape_thrash_scratch = nullptr;
static u32 s_tape_thrash_idx = 0;
static constexpr u32 CIR_THRASH_SCRATCH_SIZE = 16u * 1024u * 1024u;  // power of two; exceeds L1/L2
static volatile u8 s_tape_thrash_sink = 0;

// iCube WIN#2: when true, DoJit fuses runs of pure-register integer/immediate ops into a single
// ExecuteMicroOps callback and folds the addis/ori CONST32 idiom. Read once in Init. Default OFF: with
// the flag off NO ExecuteMicroOps callback is ever emitted and the DoJit fusion block is skipped
// entirely, so the callback stream is byte-identical to upstream. RISKIEST CIR win — UNVALIDATED.
static bool s_microop_fusion = false;

// iCube WIN#2 validate: when true, the fusion packer emits an ExecuteMicroOpsValidate callback (which
// carries the ORIGINAL consumed instructions too) instead of the lean ExecuteMicroOps. At run time the
// validate callback first runs the real generic Interpreter:: handlers on the live state, snapshots the
// architectural result, restores, runs the fused MicroOp dispatch, and asserts the two match. Read once
// in Init at codegen time. Default OFF. See ExecuteMicroOpsValidate / MAIN_CIR_MICROOP_FUSION_VALIDATE.
static bool s_microop_fusion_validate = false;

// iCube: when true, blocks ending at a STATIC direct branch emit a LinkBlock trampoline (instead of
// EndBlock) and jo.enableBlocklink is turned on so the upstream JitBaseBlockCache machinery records
// links and patches/unpatches them through CachedInterpreterBlockCache::WriteLinkBlock. Read once in
// Init. Default OFF (plain EndBlock, identical to stock 2509). See LinkBlock / WriteLinkBlock.
static bool s_block_linking = false;
// iCube: when true, LinkBlock re-resolves the dispatcher's would-be next block and asserts the
// patched link is non-stale, points at the right block, and that feature_flags + downcount agree
// before following it. Slow (map lookup per linked exit); correctness passes only. Default OFF.
static bool s_block_linking_validate = false;
// iCube: singleton instance pointer used ONLY by LinkBlock's validate path (a static callback has no
// `this`, but needs the block cache to re-resolve the dispatcher target). Set in Init while validate
// is on; never dereferenced on the fast path. The CIR is one-per-System, so this is unambiguous.
static CachedInterpreter* s_validate_instance = nullptr;
// iCube 2026-09-17: dynamic-link inline cache (MAIN_CIR_DYN_LINKING, default ON; needs block
// linking). Static linking covers bx and bcx-taken only; blr/bctr returns and bcx fallthrough
// round-tripped the dispatcher every time (Wind Waker's process-list search: 6 of the 9 block
// transitions per list node). Each LinkBlock trampoline now also remembers the LAST dynamic
// successor (pc, feature_flags, rel) plus the generation it was recorded under; a repeat hops
// straight into that block under the same guards as a static link. s_dyn_generation is bumped on
// every DestroyBlock (CachedInterpreterBlockCache), so an entry that could point into freed or
// reused tape is dead by construction. s_dyn_fill_slot is the miss protocol: LinkBlock publishes
// its own operands slot, ExecuteOneBlock fills it right after the dispatcher resolves the real
// successor. All CPU-thread only (void* because LinkBlockOperands is a private nested type).
static bool s_dyn_linking = false;
static u32 s_dyn_generation = 1;
static void* s_dyn_fill_slot = nullptr;
static u64 s_dyn_hits = 0;    // profiler-gated (MAIN_CIR_PROFILE)
static u64 s_dyn_misses = 0;  // profiler-gated

// iCube: dyn-link MISS CENSUS (profiler-gated, like s_dyn_hits — the speed legs of an A/B pay
// nothing). The aggregate hit rate says the cache misses a quarter of the time; it does not say WHY,
// and the why picks the fix. Broken out two ways:
//
//   exit kind  0 bx   1 bcx-taken   2 bcx-fallthrough   3 blr   4 bctr   5 other/idle
//   reason     0 cold (slot empty, unavoidable first time)
//              1 pc   (the successor CHANGED — the cache is monomorphic, so a multi-caller `blr`
//                      or a polymorphic `bctr` thrashes here; this is the only bucket a better
//                      cache structure can win)
//              2 generation (a DestroyBlock invalidated every entry — churn, not polymorphism)
//              3 flags (feature_flags diverged; expected to be ~0)
//
// A return-address stack only pays off if bucket [blr][pc] dominates; an N-way cache only if
// [bctr][pc] does; and if [*][generation] dominates, neither helps and the generation bump is the bug.
enum class CIRDynExitKind
{
  Bx,
  BcxTaken,
  BcxFallthrough,
  Blr,
  Bctr,
  Other,
  COUNT
};
static const char* CIR_DynExitKindName(u32 k)
{
  switch (k)
  {
  case 0:  return "bx";
  case 1:  return "bcx-taken";
  case 2:  return "bcx-fallthru";
  case 3:  return "blr";
  case 4:  return "bctr";
  default: return "other/idle";
  }
}
static constexpr u32 kCIRDynKinds = static_cast<u32>(CIRDynExitKind::COUNT);
static u64 s_dyn_hits_by_kind[kCIRDynKinds] = {};
static u64 s_dyn_miss_by_kind_reason[kCIRDynKinds][4] = {};

// iCube 2026-09-23: GLOBAL INDIRECT-TARGET CACHE (MAIN_CIR_DYN_TARGET_CACHE, default OFF).
//
// Measured on NFS: Underground with the census above: 100% of dyn-link misses are `pc-changed` (0%
// cold, 0% generation), and `blr` alone is 97.3M of the 98.5M misses — a 73.4% hit rate on returns
// while `bctr` already sits at 93.1%. That is the signature of a MONOMORPHIC cache on a RETURN site:
// the per-site slot remembers one caller, and any function reached from more than one call site
// thrashes it forever. No amount of tuning the per-site entry fixes that, because the successor is a
// property of the CALLER, not of the exit.
//
// The fix is to key the cache on the TARGET instead of on the site: a small direct-mapped table from
// (guest pc, feature_flags) -> the block's absolute normalEntry, consulted when the per-site slot
// misses. A return to any previously-seen address then hits regardless of which call site it came
// from. This is the same structure QEMU uses for its indirect-branch dispatch, and it subsumes
// `bctr` polymorphism for free.
//
// Chosen over a return-address stack deliberately: a RAS must be pushed on every `bl` and stays
// correct only while calls and returns nest, so tail calls, setjmp/longjmp and exception unwinds all
// need handling or it silently mispredicts. This table has no such coupling — it is pure memoization
// of "which host code implements this guest pc", so a stale or wrong entry is impossible rather than
// merely unlikely.
//
// SAFETY — identical guards to the per-site slot, which is why this cannot execute a wrong stream:
//   * `pc` and `flags` must both match the live state, so a collision in the direct-mapped index
//     fails the tag check and falls through to the dispatcher.
//   * `generation` must equal s_dyn_generation, which BumpDynLinkGeneration increments on every
//     DestroyBlock, so an entry that could point into freed or reused tape is dead by construction.
//     That is the same mechanism the per-site slot already relies on.
//   * On any mismatch the cost is exactly one dispatcher round-trip — the unlinked behaviour.
// CPU-thread only, like everything else on this path.
struct CIRTargetCacheEntry
{
  u32 pc;
  u32 flags;
  u32 generation;
  const u8* entry;  // absolute normalEntry; site-independent, unlike the per-site `rel`
};
static constexpr u32 kCIRTargetCacheBits = 12;  // 4096 entries * 24B = 96 KiB
static constexpr u32 kCIRTargetCacheMask = (1u << kCIRTargetCacheBits) - 1;
static bool s_dyn_target_cache = false;
static CIRTargetCacheEntry s_target_cache[1u << kCIRTargetCacheBits] = {};
static u64 s_dyn_global_hits = 0;  // profiler-gated
// Guest PCs are 4-byte aligned, so the low two bits carry nothing; mix a little so that blocks a
// constant stride apart do not all collide.
static inline u32 CIR_TargetCacheIndex(u32 pc)
{
  const u32 h = pc >> 2;
  return (h ^ (h >> kCIRTargetCacheBits)) & kCIRTargetCacheMask;
}

// iCube: gather-pipe copy fusion observability (MAIN_CIR_GP_COPY_FUSION). All four are profiler-gated
// (MAIN_CIR_PROFILE) exactly like s_dyn_hits, so the profiler-OFF speed legs of an A/B pay nothing —
// the fused record IS the hot path being measured, and an ungated counter would tax the measurement.
// Why these exist: the hot-blocks report charges each block its ANALYZER-STATIC guest-cycle sum
// (EndBlock records operands.downcount), so record-level fusion changes neither block boundaries, run
// counts, nor %cyc. The report is therefore IDENTICAL with the flag on and off and cannot show whether
// the fusion engaged. These counters are the only engine-level proof that it did.
static u64 s_gp_fused_emitted = 0;    // codegen: fused-copy records emitted into blocks
static u64 s_gp_fused_runs = 0;       // runtime: fused-copy records executed
static u64 s_gp_fused_pairs = 0;      // runtime: lbz/stb pairs covered by those executions
static u64 s_gp_fused_fallbacks = 0;  // runtime: executions whose guards failed -> per-pair path

// iCube: whitelist of hot ops eligible for specialized dispatch. Defined once as X-macros so the
// emission site, the ExecuteOneBlock dispatch switch, the op-id enum, and the eligibility check all
// stay in lockstep — adding an op is a single line in the right list.
//
// The list is split by VALIDATE REGIME (Tier-1 ALU vs Tier-3 load/store), because the two need
// different correctness checks (see InterpretSpecialized): ALU is safe to double-run, load/stores
// are NOT (a store would double-write memory, a load would double-read MMIO). Both lists feed every
// derived construct (enum, emit, dispatch, IsSpecializedOp) through CIR_SPECIALIZED_OP_LIST below, so
// the X-macro stays the single source of truth regardless of regime.
//
// CIR_SPECIALIZED_ALU_OPS — Tier-1 pure-register integer ALU. Membership (ALL must hold; verified
// against the 2509 Interpreter_Integer.cpp bodies):
//   - NOT FL_LOADSTORE and NOT FL_USE_FPU => emission always routes via Interpret<write_pc> (never
//     InterpretAndCheckExceptions), never via CheckFPU.
//   - Side effects confined to the register file (GPR/CR/XER); never raises an exception, never
//     touches the MMU, never sets m_end_block, never calls CheckExceptions. => safe to double-run.
#define CIR_SPECIALIZED_ALU_OPS(X)                                                                 \
  X(addi)    /* D-form: gpr[RD] = (RA?gpr[RA]:0) + SIMM_16; pure GPR write */                       \
  X(addis)   /* D-form: gpr[RD] = (RA?gpr[RA]:0) + (SIMM_16<<16); pure GPR write */                 \
  X(ori)     /* D-form: gpr[RA] = gpr[RS] | UIMM; pure GPR write */                                 \
  X(oris)    /* D-form: gpr[RA] = gpr[RS] | (UIMM<<16); pure GPR write */                           \
  X(orx)     /* X-form: gpr[RA] = gpr[RS] | gpr[RB]; +CR0 if Rc; no XER, no exceptions */           \
  X(rlwinmx) /* M-form: gpr[RA] = rotl(gpr[RS],SH) & mask; +CR0 if Rc; no XER, no exceptions */ \
  X(addx)    /* X-form: gpr[RD] = gpr[RA] + gpr[RB]; +CR0 if Rc, +XER_OV if OE; no exceptions */ \
  X(subfx)   /* X-form: gpr[RD] = ~gpr[RA] + gpr[RB] + 1; +CR0 if Rc, +XER_OV if OE */ \
  X(andx)    /* X-form: gpr[RA] = gpr[RS] & gpr[RB]; +CR0 if Rc; no XER, no exceptions */ \
  X(andi_rc) /* D-form: gpr[RA] = gpr[RS] & UIMM; always +CR0; no XER, no exceptions */ \
  X(xorx)    /* X-form: gpr[RA] = gpr[RS] ^ gpr[RB]; +CR0 if Rc; no XER, no exceptions */ \
  X(slwx)    /* X-form: gpr[RA] = gpr[RS] << (gpr[RB]&0x3f); +CR0 if Rc; no exceptions */ \
  X(srwx)    /* X-form: gpr[RA] = gpr[RS] >> (gpr[RB]&0x3f); +CR0 if Rc; no exceptions */ \
  X(cmp)     /* X-form: CR[CRFD] = cmp(s32 RA, s32 RB); CR-only, reads XER_SO; no GPR write */ \
  X(rlwimix) /* M-form: gpr[RA] = (gpr[RA]&~m)|(rotl(RS,SH)&m); +CR0 if Rc; no exceptions */

// CIR_SPECIALIZED_LS_OPS — Tier-3 D-form integer load/store. Membership (ALL must hold; verified
// against PPCTables.cpp + Interpreter_LoadStore.cpp):
//   - FL_LOADSTORE, NOT FL_USE_FPU, NOT FL_FLOAT_*, primary-opcode D-form (canEndBlock == false, so
//     write_pc is ALWAYS false for these).
//   - Eligible ONLY because jo.memcheck is OFF on the App-Store jitless config: with memcheck off the
//     DoJit guard `(jo.memcheck && FL_LOADSTORE)` is false and ShouldHandleFPExceptionForInstruction
//     is false (integer LS), so the GENERIC path ALSO routes them through the plain Interpret<false>
//     trampoline — NOT InterpretAndCheckExceptions. Specialized-vs-generic is therefore identical BY
//     CONSTRUCTION (same GetInterpreterOp handler, same trampoline contract): a DSI raised inside the
//     MMU access sits in ppc_state.Exceptions identically either way, since neither path calls
//     CheckExceptions (it is serviced at the next block boundary). NOT safe to double-run (stores
//     write memory, loads can read MMIO) => single-run validation only. Excludes lmw/stmw (System,
//     11 cycles), string ops, lwarx/stwcx (reservation), eciwx/ecowx, and all FP load/stores.
#define CIR_SPECIALIZED_LS_OPS(X)                                                                  \
  X(lwz)  /* D-form: gpr[RD] = Read_U32(EA); RA-base */                                            \
  X(lwzu) /* D-form update: gpr[RD] = Read_U32(EA_U); gpr[RA] = EA on no-DSI */                    \
  X(lhz)  /* D-form: gpr[RD] = Read_U16(EA) */                                                     \
  X(lhzu) /* D-form update: gpr[RD] = Read_U16(EA_U); gpr[RA] = EA on no-DSI */                    \
  X(lha)  /* D-form: gpr[RD] = sext16(Read_U16(EA)) */                                             \
  X(lhau) /* D-form update: gpr[RD] = sext16(Read_U16(EA_U)); gpr[RA] = EA on no-DSI */            \
  X(lbz)  /* D-form: gpr[RD] = Read_U8(EA) */                                                      \
  X(lbzu) /* D-form update: gpr[RD] = Read_U8(EA_U); gpr[RA] = EA on no-DSI */                     \
  X(stw)  /* D-form: Write_U32(gpr[RS], EA) */                                                     \
  X(stwu) /* D-form update: Write_U32(gpr[RS], EA_U); gpr[RA] = EA on no-DSI */                    \
  X(sth)  /* D-form: Write_U16(gpr[RS], EA) */                                                     \
  X(sthu) /* D-form update: Write_U16(gpr[RS], EA_U); gpr[RA] = EA on no-DSI */                    \
  X(stb)  /* D-form: Write_U8(gpr[RS], EA) */                                                      \
  X(stbu) /* D-form update: Write_U8(gpr[RS], EA_U); gpr[RA] = EA on no-DSI */

// CIR_SPECIALIZED_FP_LS_OPS — Tier-3 FP load/store (D-form + X-form indexed). The FP analogue of
// CIR_SPECIALIZED_LS_OPS, broken out as a SEPARATE list because it is gated on its own default-OFF flag
// (s_specialized_fp_ls / MAIN_CIR_SPECIALIZED_FP_LS) so it can be A/B-tested independently of the
// default-ON integer specialization. Membership (ALL must hold; verified against Interpreter.h handler
// declarations — every name below is a real `static void Interpreter::<name>(Interpreter&,
// UGeckoInstruction)`):
//   - FL_LOADSTORE + FL_USE_FPU + FL_FLOAT_* (an FPR load/store), canEndBlock == false (so write_pc is
//     ALWAYS false for these).
//   - Eligible ONLY because on the App-Store jitless config jo.memcheck is OFF and BOTH jo.fp_exceptions
//     and jo.div_by_zero_exceptions are OFF, so ShouldHandleFPExceptionForInstruction returns false. With
//     all three off the DoJit guard `(jo.memcheck && FL_LOADSTORE) || (!canEndBlock &&
//     ShouldHandleFPExceptionForInstruction)` is false, so the GENERIC path ALSO routes these through the
//     plain Interpret<false> trampoline — NOT InterpretAndCheckExceptions. Specialized-vs-generic is
//     therefore identical BY CONSTRUCTION (same GetInterpreterOp handler, same trampoline contract): a DSI
//     raised inside the MMU access sits in ppc_state.Exceptions identically either way, deferred to the
//     next block boundary (neither path calls CheckExceptions). CheckFPU is still emitted ONCE per block
//     at the first FP instruction, independent of specialization. When fp-exceptions or memcheck are ON
//     these take the DoJit `if` branch and are never specialized — so specialization only ever happens in
//     the else branch where the generic path uses Interpret. NOT safe to double-run (stores write memory,
//     loads can read MMIO) => single-run validation only (IsLoadStoreSpecOp returns true for these).
//   - Excludes paired-single quantized loads/stores (psq_l/psq_st: a different GQR/quantization handler
//     family) — deliberately out of scope for this change.
#define CIR_SPECIALIZED_FP_LS_OPS(X)                                                                \
  X(lfs)    /* D-form: ps0(FD) = double(Read_U32(EA)) (single->double widen); RA-base */            \
  X(lfsu)   /* D-form update: ps0(FD) = double(Read_U32(EA_U)); gpr[RA] = EA on no-DSI */           \
  X(lfd)    /* D-form: riPS0(FD) = Read_U64(EA) (raw double load) */                                \
  X(lfdu)   /* D-form update: riPS0(FD) = Read_U64(EA_U); gpr[RA] = EA on no-DSI */                 \
  X(stfs)   /* D-form: Write_U32(ConvertToSingle(riPS0(FS)), EA) */                                 \
  X(stfsu)  /* D-form update: Write_U32(single(FS), EA_U); gpr[RA] = EA on no-DSI */                \
  X(stfd)   /* D-form: Write_U64(riPS0(FS), EA) (raw double store) */                               \
  X(stfdu)  /* D-form update: Write_U64(riPS0(FS), EA_U); gpr[RA] = EA on no-DSI */                 \
  X(lfsx)   /* X-form indexed: ps0(FD) = double(Read_U32(EA)); EA = (RA?gpr[RA]:0)+gpr[RB] */       \
  X(lfsux)  /* X-form indexed update: ps0(FD) = double(Read_U32(EA_U)); gpr[RA] = EA on no-DSI */   \
  X(lfdx)   /* X-form indexed: riPS0(FD) = Read_U64(EA) */                                          \
  X(lfdux)  /* X-form indexed update: riPS0(FD) = Read_U64(EA_U); gpr[RA] = EA on no-DSI */         \
  X(stfsx)  /* X-form indexed: Write_U32(single(FS), EA) */                                         \
  X(stfsux) /* X-form indexed update: Write_U32(single(FS), EA_U); gpr[RA] = EA on no-DSI */        \
  X(stfdx)  /* X-form indexed: Write_U64(riPS0(FS), EA) */                                          \
  X(stfdux) /* X-form indexed update: Write_U64(riPS0(FS), EA_U); gpr[RA] = EA on no-DSI */         \
  X(stfiwx) /* X-form indexed: Write_U32(low 32 bits of riPS0(FS), EA) (store-int-from-FPR) */

// CIR_SPECIALIZED_PSQ_OPS — Tier-3 paired-single QUANTIZED load/store (D-form + primary-4 indexed). The psq
// analogue of CIR_SPECIALIZED_FP_LS_OPS, broken out as a SEPARATE list because it is gated on its own
// default-OFF flag (s_specialized_psq / MAIN_CIR_SPECIALIZED_PSQ) so it can be A/B-tested independently of
// both the default-ON integer specialization and the FP-LS flag. Membership (ALL must hold; verified against
// Interpreter.h handler declarations — every name below is a real `static void Interpreter::<name>(
// Interpreter&, UGeckoInstruction)`; all 8 candidates have real handlers, none dropped):
//   - FL_LOADSTORE + FL_USE_FPU (a quantized paired-single FPR load/store), canEndBlock == false (so
//     write_pc is ALWAYS false for these).
//   - Eligible ONLY because on the App-Store jitless config jo.memcheck is OFF and BOTH jo.fp_exceptions and
//     jo.div_by_zero_exceptions are OFF, so ShouldHandleFPExceptionForInstruction returns false. With all
//     three off the DoJit guard `(jo.memcheck && FL_LOADSTORE) || (!canEndBlock &&
//     ShouldHandleFPExceptionForInstruction)` is false, so the GENERIC path ALSO routes these through the
//     plain Interpret<false> trampoline — NOT InterpretAndCheckExceptions. The HID2.LSQE privilege check and
//     the GQR dequantize/quantize both live INSIDE the handler (Interpreter::psq_l etc.); specialization
//     just calls that SAME handler by a direct, inlinable pointer instead of via the indirect operands.func.
//     Specialized-vs-generic is therefore identical BY CONSTRUCTION (same GetInterpreterOp handler, same
//     trampoline contract): a DSI raised inside the MMU access sits in ppc_state.Exceptions identically
//     either way, deferred to the next block boundary (neither path calls CheckExceptions). CheckFPU is
//     still emitted ONCE per block at the first FP instruction, independent of specialization. When
//     fp-exceptions or memcheck are ON these take the DoJit `if` branch and are never specialized — so
//     specialization only ever happens in the else branch where the generic path uses Interpret. NOT safe to
//     double-run (psq_st writes memory, psq_l can read MMIO) => single-run validation only (IsLoadStoreSpecOp
//     returns true for these).
//   - ORTHOGONAL to the MAIN_CIR_PSQ_FASTPATH compute opt inside the handler body (and to PS_NEON): this
//     list only governs how the handler is CALLED, so all three compose.
#define CIR_SPECIALIZED_PSQ_OPS(X)                                                                 \
  X(psq_l)    /* D-form: dequantize 1-2 paired singles from EA into ps0/ps1(FD) via GQR[I]; RA-base */ \
  X(psq_lu)   /* D-form update: dequantize from EA_U into ps(FD); gpr[RA] = EA on no-DSI */         \
  X(psq_st)   /* D-form: quantize ps0/ps1(FS) to EA via GQR[I]; RA-base */                          \
  X(psq_stu)  /* D-form update: quantize ps(FS) to EA_U; gpr[RA] = EA on no-DSI */                  \
  X(psq_lx)   /* primary-4 indexed: dequantize from EA = (RA?gpr[RA]:0)+gpr[RB] into ps(FD) */      \
  X(psq_lux)  /* primary-4 indexed update: dequantize from EA_U into ps(FD); gpr[RA] = EA on no-DSI */ \
  X(psq_stx)  /* primary-4 indexed: quantize ps(FS) to EA = (RA?gpr[RA]:0)+gpr[RB] */               \
  X(psq_stux) /* primary-4 indexed update: quantize ps(FS) to EA_U; gpr[RA] = EA on no-DSI */

// CIR_SPECIALIZED_FP_ARITH_OPS — FP arithmetic / compare / FPSCR ops (NON load/store). The arithmetic
// analogue of CIR_SPECIALIZED_FP_LS_OPS, gated on its own default-OFF flag (s_specialized_fp_arith /
// MAIN_CIR_SPECIALIZED_FP_ARITH) so it can be A/B-tested independently. Membership (ALL must hold; verified
// against Interpreter.h handler declarations — every name below is a real `static void Interpreter::<name>(
// Interpreter&, UGeckoInstruction)`):
//   - FL_USE_FPU but NOT FL_LOADSTORE: side effects confined to the FPR file + FPSCR + (for compares/mffsx/
//     mcrfs) CR/GPR. canEndBlock == false (so write_pc is ALWAYS false for these).
//   - Eligible because with both jo.fp_exceptions and jo.div_by_zero_exceptions off (the App-Store jitless
//     default) ShouldHandleFPExceptionForInstruction returns false, so the DoJit guard `(!canEndBlock &&
//     ShouldHandleFPExceptionForInstruction)` is false and the generic path ALSO routes these through plain
//     Interpret<false> (NOT InterpretAndCheckExceptions). Specialized-vs-generic is identical BY CONSTRUCTION
//     (same Interpreter::name handler, same trampoline contract). When fp-exceptions are ON these are lowered
//     as InterpretChk and the pass auto-skips them (over-inclusion is safe). CheckFPU is still emitted once
//     per block, untouched.
//   - SAFE TO DOUBLE-RUN in validate (register/FPSCR-only, idempotent, no memory write, no MMIO read), so
//     these are deliberately NOT added to IsLoadStoreSpecOp — they take the ALU double-run validate path.
#define CIR_SPECIALIZED_FP_ARITH_OPS(X)                                                            \
  X(faddx)    X(faddsx)  X(fsubx)   X(fsubsx)                                                       \
  X(fmulx)    X(fmulsx)  X(fdivx)   X(fdivsx)                                                       \
  X(fmaddx)   X(fmaddsx) X(fmsubx)  X(fmsubsx)                                                      \
  X(fnmaddx)  X(fnmaddsx) X(fnmsubx) X(fnmsubsx)                                                    \
  X(fresx)    X(frsqrtex) X(fselx)  X(fmrx)                                                         \
  X(fnegx)    X(fabsx)   X(fnabsx)  X(frspx)                                                        \
  X(fctiwx)   X(fctiwzx) X(fcmpu)   X(fcmpo)                                                        \
  X(mtfsb0x)  X(mtfsb1x) X(mtfsfix) X(mtfsfx)                                                       \
  X(mffsx)    X(mcrfs)

// CIR_SPECIALIZED_PS_ARITH_OPS — paired-single ARITHMETIC ops (NON load/store; psq_l/psq_st live in the PSQ
// list). Same regime/flag (s_specialized_fp_arith) and same double-run-safe rationale as
// CIR_SPECIALIZED_FP_ARITH_OPS. All FL_USE_FPU + NOT FL_LOADSTORE, canEndBlock == false. Membership verified
// against Interpreter.h (every name is a real `static void Interpreter::<name>(Interpreter&,
// UGeckoInstruction)`).
#define CIR_SPECIALIZED_PS_ARITH_OPS(X)                                                            \
  X(ps_add)     X(ps_sub)     X(ps_mul)     X(ps_div)                                               \
  X(ps_madd)    X(ps_msub)    X(ps_nmadd)   X(ps_nmsub)                                             \
  X(ps_sum0)    X(ps_sum1)    X(ps_muls0)   X(ps_muls1)                                             \
  X(ps_madds0)  X(ps_madds1)  X(ps_merge00) X(ps_merge01)                                           \
  X(ps_merge10) X(ps_merge11) X(ps_res)     X(ps_rsqrte)                                            \
  X(ps_sel)     X(ps_neg)     X(ps_abs)     X(ps_nabs)                                              \
  X(ps_mr)      X(ps_cmpu0)   X(ps_cmpo0)   X(ps_cmpu1)                                             \
  X(ps_cmpo1)

// Combined list driving the op-id enum, the emit site, the dispatch switch, and IsSpecializedOp.
// ALU entries first so their enum ids stay stable across LS additions; integer LS next, then FP LS, then
// psq LS, then FP arith, then PS arith (each appended last so all existing enum ids are unchanged).
#define CIR_SPECIALIZED_OP_LIST(X)                                                                 \
  CIR_SPECIALIZED_ALU_OPS(X)                                                                       \
  CIR_SPECIALIZED_LS_OPS(X)                                                                        \
  CIR_SPECIALIZED_FP_LS_OPS(X)                                                                     \
  CIR_SPECIALIZED_PSQ_OPS(X)                                                                       \
  CIR_SPECIALIZED_FP_ARITH_OPS(X)                                                                  \
  CIR_SPECIALIZED_PS_ARITH_OPS(X)

// iCube: compact op-id stored in the specialized-only operand payload (SpecializedInterpretOperands)
// so ExecuteOneBlock can dispatch via a switch/jump-table keyed on the id instead of a linear chain
// of callback-pointer compares. The enum is X-macro-generated from the same combined list, so it can
// never drift from the emit/dispatch sites. CIR_SPEC_OP_COUNT bounds the table.
enum class CirSpecOp : u16
{
#define CIR_ENUM(name) name,
  CIR_SPECIALIZED_OP_LIST(CIR_ENUM)
#undef CIR_ENUM
      CIR_SPEC_OP_COUNT
};

// True if this opcode's chosen interpreter handler is on the specialized whitelist.
static bool IsSpecializedOp(Interpreter::Instruction func)
{
#define CIR_CHECK(name)                                                                            \
  if (func == &Interpreter::name)                                                                  \
    return true;
  CIR_SPECIALIZED_OP_LIST(CIR_CHECK)
#undef CIR_CHECK
  return false;
}

// Map a whitelisted handler pointer to its compact op-id (emit-time only; not on the hot path).
static CirSpecOp SpecOpId(Interpreter::Instruction func)
{
#define CIR_ID(name)                                                                               \
  if (func == &Interpreter::name)                                                                  \
    return CirSpecOp::name;
  CIR_SPECIALIZED_OP_LIST(CIR_ID)
#undef CIR_ID
  return CirSpecOp::CIR_SPEC_OP_COUNT;  // unreachable: callers gate on IsSpecializedOp first
}

// iCube: true IFF this opcode's chosen interpreter handler is an FP load/store on the FP-LS whitelist
// (CIR_SPECIALIZED_FP_LS_OPS). The emit site uses this to pick WHICH flag gates specialization: FP-LS on
// the default-OFF s_specialized_fp_ls, every other specialized op (ALU + integer LS) on the default-ON
// s_specialized_ops. Generated from the same X-macro so it can never drift from the list. Emit-time only.
static bool IsFpLsSpecializedOp(Interpreter::Instruction func)
{
#define CIR_FP_CHECK(name)                                                                         \
  if (func == &Interpreter::name)                                                                  \
    return true;
  CIR_SPECIALIZED_FP_LS_OPS(CIR_FP_CHECK)
#undef CIR_FP_CHECK
  return false;
}

// iCube: true IFF this opcode's chosen interpreter handler is a paired-single quantized load/store on the
// psq whitelist (CIR_SPECIALIZED_PSQ_OPS). The emit site uses this to pick WHICH flag gates specialization:
// psq on the default-OFF s_specialized_psq, every other specialized op (ALU + integer LS) on the default-ON
// s_specialized_ops, FP-LS on s_specialized_fp_ls. The three whitelists are DISJOINT (distinct mnemonics),
// so the nested gate ternary is unambiguous. Generated from the same X-macro so it can never drift from the
// list. Emit-time only.
static bool IsPsqSpecializedOp(Interpreter::Instruction func)
{
#define CIR_PSQ_CHECK(name)                                                                        \
  if (func == &Interpreter::name)                                                                  \
    return true;
  CIR_SPECIALIZED_PSQ_OPS(CIR_PSQ_CHECK)
#undef CIR_PSQ_CHECK
  return false;
}

// iCube: true IFF this opcode's chosen interpreter handler is an FP or paired-single ARITHMETIC op on the
// arith whitelists (CIR_SPECIALIZED_FP_ARITH_OPS / CIR_SPECIALIZED_PS_ARITH_OPS). The emit site uses this to
// pick WHICH flag gates specialization: FP/PS arith on the default-OFF s_specialized_fp_arith, every other
// specialized op on its own flag. The four whitelists are DISJOINT (distinct mnemonics), so the nested gate
// ternary is unambiguous. Generated from the same X-macros so it can never drift. Emit-time only.
static bool IsFpArithSpecializedOp(Interpreter::Instruction func)
{
#define CIR_FP_ARITH_CHECK(name)                                                                   \
  if (func == &Interpreter::name)                                                                  \
    return true;
  CIR_SPECIALIZED_FP_ARITH_OPS(CIR_FP_ARITH_CHECK)
  CIR_SPECIALIZED_PS_ARITH_OPS(CIR_FP_ARITH_CHECK)
#undef CIR_FP_ARITH_CHECK
  return false;
}

// iCube: dead CR-flag elimination predicate. True IFF this op writes CR fields that are ALL discardable
// AND the Rc bit is the genuine mechanism that controls that CR write — so clearing the Rc bit in a copy
// of the instruction word skips the dead CR computation while leaving the GPR/XER result identical.
//
// The FL_RC_BIT/FL_RC_BIT_F guard is LOAD-BEARING, not cosmetic (PPCAnalyst.cpp:616-619): only ops
// carrying one of those flags have their CR0/CR1 gated on inst.Rc, and only for those ops is instruction
// bit 0 actually the Rc bit. The always-record ops (andi./andis. -> FL_SET_CR0, compares -> FL_SET_CRn)
// would (a) still compute CR0/CRn regardless of bit 0 AND (b) have their immediate's LSB silently
// corrupted if we cleared "Rc". For those, crOut can be fully discardable, so deadCR alone would
// wrongly fire — the flag check is what excludes them. We also require inst.Rc == 1 (clearing an already-
// 0 bit is a no-op the validate harness would needlessly double-run) and a non-empty crOut.
static bool DeadFlagElimApplies(const PPCAnalyst::CodeOp& op)
{
  const auto cr_out = op.crOut;
  if (cr_out.Count() == 0)
    return false;  // op writes no CR field; nothing to eliminate
  if ((cr_out & ~op.crDiscardable) != BitSet8{})
    return false;  // some written CR field is LIVE downstream — must keep computing it
  if (op.inst.Rc == 0)
    return false;  // record bit already clear: CR not being written via Rc anyway
  // Only ops whose CR write is gated on the Rc bit (and whose bit 0 IS the Rc bit) are safe to rewrite.
  const u64 flags = op.opinfo->flags;
  return (flags & (FL_RC_BIT | FL_RC_BIT_F)) != 0;
}

// iCube: dead-FPRF elimination predicate. True IFF this op PRODUCES an FPRF (op.outputFPRF, from
// FL_SET_FPRF) that PPCAnalyst's back-to-front pass proved DEAD (op.wantsFPRF == false — overwritten
// before any read, and the analyzer forces it LIVE across every exception/block-exit boundary via
// may_exit_block, so a dead FPRF can never be observed). This is the exact FP analogue of the JIT's own
// wantsFPRF optimization. Compares (fcmpo/fcmpu, ps_cmp*) are EXCLUDED via FL_READ_FPRF: they (a) write
// the FPCC subfield DIRECTLY (bypassing UpdateFPRF*, so the hint could not skip them anyway) and (b)
// also write CR — excluding them keeps every wrapped op pure-arithmetic (touches only FPRs + FPSCR),
// which keeps the validate harness's "everything except FPRF matches" scope clean. The FL_READ_FPRF
// gate is also what makes the partial-FPCC-overwrite hazard safe: a compare carries FL_READ_FPRF, so it
// never kills upstream FPRF liveness in the analyzer — only a full-FPRF-overwriting helper op does — so
// outputFPRF && !wantsFPRF is never true for an op whose FPRF partially survives.
static bool FPRFElimApplies(const PPCAnalyst::CodeOp& op)
{
  if (!op.outputFPRF)
    return false;  // op produces no FPRF; nothing to eliminate
  if (op.wantsFPRF)
    return false;  // the FPRF this op produces is LIVE downstream — must keep computing it
  return (op.opinfo->flags & FL_READ_FPRF) == 0;  // exclude compares (write FPCC directly + write CR)
}

// iCube: hot-block profiler (MAIN_CIR_PROFILE, default OFF). Read once in Init. When false the
// once-per-block hook in EndBlock/LinkBlock is a single predicted-not-taken bool test and the
// per-INSTRUCTION dispatch in ExecuteOneBlock is byte-for-byte untouched.
static bool s_cir_profile = false;
// iCube: MemoryManager handle used ONLY at report-build time (BuildHotBlocksReport, which runs when
// the user taps Copy State — never on the hot path) to read guest instruction words for disassembling
// the top hot blocks. Captured in Init from m_system.GetMemory() (the manager OBJECT is stable for the
// session; we re-check GetRamSizeReal() each read rather than caching the raw m_ram pointer, which can
// go null). Mirrors the s_validate_instance pattern: a static free function has no `this`, so it needs
// a file-static handle to reach emulator state. NEVER touched on the per-block accumulation path.
static Memory::MemoryManager* s_profile_memory = nullptr;

// iCube: dead CR-flag elimination (MAIN_CIR_DEAD_FLAG_ELIM). Read once in Init. When true, DoJit skips
// the CR computation for an Rc-form op whose ENTIRE crOut is discardable (proven dead by PPCAnalyst) by
// emitting the op with the Rc bit cleared in a LOCAL copy of its instruction word — the same handler then
// computes the identical GPR result minus the dead flag. Default OFF: when false NO instruction word is
// ever rewritten and the emitted callback stream is byte-identical to the flag-off baseline.
static bool s_dead_flag_elim = false;
// iCube: when true, every eliminated op double-runs (reference Rc-set vs eliminated Rc-cleared) and asserts
// every LIVE (non-crOut) CR field matches. Default OFF; correctness passes only. See InterpretDeadFlagValidate.
static bool s_dead_flag_elim_validate = false;
// iCube: dead-FPRF elimination (MAIN_CIR_DEAD_FPRF_ELIM). Read once in Init. When true, DoJit wraps an
// arithmetic FP/PS op whose FPRF is proven dead (FPRFElimApplies) in InterpretFPRFElim, which suppresses
// the UpdateFPRF* classify for that one handler call. Default OFF: when false NO op is wrapped and the
// emitted callback stream is byte-identical to the flag-off baseline (the hint is never set true).
static bool s_dead_fprf_elim = false;
// iCube: when true, every FPRF-eliminated op double-runs (FPRF computed vs skipped) and asserts the FPRs
// and all non-FPRF FPSCR bits match. Default OFF; correctness passes only. See InterpretFPRFElimValidate.
static bool s_dead_fprf_elim_validate = false;

// iCube: counted-store-loop (memset) fast-path (MAIN_CIR_STORE_LOOP_FF). Read once in Init. When OFF
// (default) the DoJit recognizer never runs and NO StoreLoopFill callback is emitted, so the callback
// stream is byte-for-byte identical to the flag-off baseline. When ON, a recognized "M*stb + addi +
// bdnz" memset loop emits a StoreLoopFill callback alongside the unchanged store records. UNVALIDATED
// on-device — gated for A/B.
static bool s_store_loop_ff = false;
// iCube: validate twin (MAIN_CIR_STORE_LOOP_FF_VALIDATE). When ON, StoreLoopFill sequences a real
// per-store reference run against the bulk fill on a snapshot and asserts equivalence. Default OFF;
// correctness passes only.
static bool s_store_loop_ff_validate = false;
// iCube: emulator handles for the StoreLoopFill static callback (a free function has no `this`). Set in
// Init ONLY when the store-loop fast-path is on; left null otherwise so the flag-off path can never
// touch them. Mirrors the s_profile_memory pattern (one-per-System, stable for the session). The MMU is
// the translation/reference-store engine; Memory resolves the host RAM pointer for the bulk range; the
// JitInterface invalidates the icache over the filled range (SMC coherency).
static PowerPC::MMU* s_store_loop_mmu = nullptr;
static Memory::MemoryManager* s_store_loop_memory = nullptr;
static JitInterface* s_store_loop_jit = nullptr;

// iCube: cache-management loop fast-forward (MAIN_CIR_CACHE_LOOP_FF). Read once in Init. When OFF
// (default) the DoJit recognizer never runs and NO CacheLoopFlush callback is emitted, so the callback
// stream is byte-for-byte identical to the flag-off baseline. When ON, a recognized "dcbX 0,rB + addi
// rB,rB,STRIDE + bdnz" per-line cache-invalidation loop emits a CacheLoopFlush callback alongside the
// unchanged dcbX records. Targets the hot Chibi-Robo dcbf/dcbi CTR loops (block 0x80162fc4 runs 14.6M
// times) that, on the App-Store jitless config (!m_enable_dcache), do nothing but per-line
// JitInterface::InvalidateICacheLine. UNVALIDATED on-device — gated for A/B.
static bool s_cache_loop_ff = false;
// iCube: validate twin (MAIN_CIR_CACHE_LOOP_FF_VALIDATE). When ON, CacheLoopFlush runs a real per-line
// reference loop against the fast-forward on a snapshot and asserts equivalence. Default OFF;
// correctness passes only.
static bool s_cache_loop_ff_validate = false;
// Direct block cache handle for the static CacheLoopFlush callback.
// Set in Init ONLY when the cache-loop fast-path is on; left null otherwise so the flag-off path can
// never touch it. Unlike StoreLoopFill, this path touches NO guest memory (it only invalidates ICache
// lines), so it needs no MMU/Memory handle — InvalidateICacheLine is the entire fast-forwarded effect.
static JitBaseBlockCache* s_cache_loop_jit = nullptr;

namespace
{
// Flycast/PPSSPP-style fixed open-addressing hot-block table. Sized once at first use for a game's
// working set (a few thousand blocks; we reserve 16384 slots, a power of two for mask-indexing).
// NEVER rehashes/reallocates, so the CPU thread writing and the report thread reading can coexist
// lock-free without UB (a torn read of a u64 counter is harmless for a perf report). Keyed by block
// ENTRY guest PC. O(1) amortized insert: a linear probe in a slot array that is never resized.
struct CIRBlockProfile
{
  static constexpr u32 kSlots = 1u << 14;  // 16384
  static constexpr u32 kMask = kSlots - 1;
  static constexpr u32 kEmpty = 0xFFFFFFFFu;  // sentinel; guest PC 0xFFFFFFFF is not a real entry

  struct Slot
  {
    u32 pc;            // entry guest PC, or kEmpty
    u32 _pad;
    u64 run_count;
    u64 total_cycles;
  };

  std::vector<Slot> slots;
  u64 grand_total_cycles = 0;
  u64 grand_total_runs = 0;

  void EnsureAllocated()
  {
    if (slots.empty())
      slots.assign(kSlots, Slot{kEmpty, 0, 0, 0});
  }

  // Per-block O(1) record. Called at most once per block execution from the terminal callback,
  // guarded by s_cir_profile, on the CPU emulation thread only.
  void Record(u32 entry_pc, u32 cycles)
  {
    EnsureAllocated();
    u32 idx = (entry_pc * 2654435761u) & kMask;  // Knuth multiplicative hash
    // Linear probe. The table is pre-sized far above a typical working set, so probes stay short;
    // if the table is pathologically full we just charge the grand totals and skip the per-block
    // slot (the report degrades gracefully rather than spinning or reallocating).
    for (u32 i = 0; i <= kMask; ++i)
    {
      Slot& s = slots[idx];
      if (s.pc == entry_pc)
      {
        s.run_count += 1;
        s.total_cycles += cycles;
        break;
      }
      if (s.pc == kEmpty)
      {
        s.pc = entry_pc;
        s.run_count = 1;
        s.total_cycles = cycles;
        break;
      }
      idx = (idx + 1) & kMask;
    }
    grand_total_cycles += cycles;
    grand_total_runs += 1;
  }

  void Clear()
  {
    if (!slots.empty())
      std::fill(slots.begin(), slots.end(), Slot{kEmpty, 0, 0, 0});
    grand_total_cycles = 0;
    grand_total_runs = 0;
  }
};

// File-static instance. Default-constructed empty; only allocated when profiling actually records.
CIRBlockProfile s_block_profile;

// iCube: report-time guest-code reader. Bounds-checks `addr` against the live MEM1/EXRAM sizes BEFORE
// reading so we never trip a PanicAlert (GetSpanForAddress/GetPointerForRange/Read_U32 all panic on a
// bad address). Returns false (and leaves *out untouched) when the address is unreadable — game not
// running (GetRamSizeReal()==0), unmapped, or a partial word at a region's tail. On success *out holds
// the instruction word in NATIVE order (Read_U32 does the big-endian swap32), exactly what
// GekkoDisassembler::Disassemble expects. Read-only; called only from BuildHotBlocksReport.
static bool CIR_TryReadGuestU32(u32 addr, u32* out)
{
  Memory::MemoryManager* mem = s_profile_memory;
  if (!mem)
    return false;
  // Mirror GetSpanForAddress's region math (MEM1 then EXRAM) but WITHOUT its panic-on-miss, and
  // require a full 4-byte word inside one region (no straddle past the tail).
  const u32 masked = addr & 0x3FFFFFFFu;
  const u32 ram_real = mem->GetRamSizeReal();
  if (ram_real >= 4 && masked <= ram_real - 4)
  {
    *out = mem->Read_U32(addr);  // panic path unreachable: range pre-validated above
    return true;
  }
  if ((masked >> 28) == 0x1u)
  {
    const u32 exram_real = mem->GetExRamSizeReal();
    const u32 exoff = masked & mem->GetExRamMask();
    if (exram_real >= 4 && exoff <= exram_real - 4)
    {
      *out = mem->Read_U32(addr);  // panic path unreachable: range pre-validated above
      return true;
    }
  }
  return false;
}

// iCube: true if `op`'s primary opcode is a control-flow instruction that terminates a CIR block, so
// the disassembler can stop right after emitting it (a block is a straight run ending at its first
// taken/considered branch). Primary 16 = bc/bcx, 18 = b/bx, 19 = bclr/bcctr (and other CR-logical/
// branch-to-register forms). Over-continuing past a rare primary-19 CR op would just print one extra
// line; under-stopping never happens for the real branch encodings, which is what we care about.
static bool CIR_IsBlockTerminator(u32 op)
{
  const u32 primary = (op >> 26) & 0x3Fu;
  return primary == 16 || primary == 18 || primary == 19;
}

// iCube: dispatch-class taxonomy for the profiler's DISPATCH CLASS DENSITY summary. Report-time ONLY.
// Buckets a guest instruction by primary (and, for X-form, sub-) opcode into the classes that matter for
// the CIR's per-op dispatch cost: integer ALU/LS take the specialized direct jump-table (one direct,
// inlinable call), while FP load/store, FP arithmetic, and paired-single ops are NOT on the specialized
// whitelist and go through the generic Interpret<> trampoline — an EXTRA indirect operands.func call per
// op (the "2-call tax" this profile is meant to size). Coarse family classification (no dependency on the
// handler-table internals); the FP/PS buckets are exact by opcode.
enum class CIRDispClass
{
  IntAluOrOther,  // integer ALU / system / misc — hot ones are specialized (direct dispatch)
  IntLoadStore,   // integer D-form load/store — specialized (direct dispatch)
  FpLoadStore,    // lfs/lfd/stfs/stfd (+ u / indexed forms) — GENERIC (2-call tax)
  FpArith,        // primary 59/63 FP arithmetic + compare — GENERIC (2-call tax + CheckFPU)
  PairedSingle,   // primary 4 ps_*, 56/57/60/61 psq_l/st — GENERIC (2-call tax)
  Branch,         // 16/18/19 control flow (block terminators)
  COUNT
};
static const char* CIR_DispClassName(CIRDispClass c)
{
  switch (c)
  {
  case CIRDispClass::IntAluOrOther: return "int ALU/other  (specialized)";
  case CIRDispClass::IntLoadStore:  return "int load/store (specialized)";
  case CIRDispClass::FpLoadStore:   return "FP load/store  (GENERIC 2-call)";
  case CIRDispClass::FpArith:       return "FP arithmetic  (GENERIC 2-call)";
  case CIRDispClass::PairedSingle:  return "paired-single  (GENERIC 2-call)";
  case CIRDispClass::Branch:        return "branch/terminal";
  default:                          return "?";
  }
}
static CIRDispClass CIR_ClassifyOp(u32 op)
{
  const u32 primary = (op >> 26) & 0x3Fu;
  switch (primary)
  {
  case 16: case 18: case 19:
    return CIRDispClass::Branch;
  case 4: case 56: case 57: case 60: case 61:  // ps_* and psq_l/lu/st/stu
    return CIRDispClass::PairedSingle;
  case 48: case 49: case 50: case 51:          // lfs/lfsu/lfd/lfdu
  case 52: case 53: case 54: case 55:          // stfs/stfsu/stfd/stfdu
    return CIRDispClass::FpLoadStore;
  case 59: case 63:                            // FP single / double arith + compare
    return CIRDispClass::FpArith;
  case 32: case 33: case 34: case 35: case 36: case 37: case 38: case 39:
  case 40: case 41: case 42: case 43: case 44: case 45: case 46: case 47:  // integer D-form LS
    return CIRDispClass::IntLoadStore;
  case 31:
  {
    // X-form: split out the FP load/store indexed ops (exact); everything else -> int ALU/other.
    switch ((op >> 1) & 0x3FFu)
    {
    case 535: case 567: case 599: case 631:            // lfsx/lfsux/lfdx/lfdux
    case 663: case 695: case 727: case 759: case 983:  // stfsx/stfsux/stfdx/stfdux/stfiwx
      return CIRDispClass::FpLoadStore;
    default:
      return CIRDispClass::IntAluOrOther;
    }
  }
  default:
    return CIRDispClass::IntAluOrOther;
  }
}

// iCube: PER-OPCODE FP/PS CENSUS (Target B). The DISPATCH CLASS DENSITY table above buckets by the raw
// opcode word and calls every FP/PS op "GENERIC (2-call)". That label is WRONG on the shipping config and
// the error is large: the direct-pointer load/store path (MAIN_CIR_PIC_LOADSTORE, default **true**) is
// emitted FIRST at the emit site and supersedes specialization, and CI_ClassifyLoadStore covers primary
// 48-55 (lfs/lfd/stfs/stfd +u) and 56/57/60/61 + primary-4 indexed (psq_l/psq_st +u/+x). So FP and psq
// LOAD/STORES already take a single direct call, not the generic trampoline. Only FP arithmetic
// (primary 59/63) and paired-single ARITHMETIC (primary 4 non-psq) are genuinely generic, and only while
// s_specialized_fp_arith is off.
//
// This census resolves each walked instruction to the SAME handler the emit site uses
// (Interpreter::GetInterpreterOp) and mirrors the emit-site precedence exactly:
//   1. PIC   — direct-pointer load/store fast path wins first (needs !canEndBlock)
//   2. SPEC  — IsSpecializedOp + that op's own gating flag (the four whitelists are disjoint)
//   3. GEN   — the generic Interpret<> trampoline, i.e. the real 2-call tax
// so the output says what the emitter ACTUALLY did, per opcode, weighted by dynamic run count.
//
// ASSUMPTION, stated in the report: the PIC verdict uses the load_store_fast value captured from the last
// DoJit (s_report_ls_fast). That already folds in !jo.memcheck / !m_enable_dcache / msr.DR, so it is the
// real value rather than an inference, but it is the LAST block compiled, not a per-block record.
enum class CIRDispatchPath
{
  Pic,
  Specialized,
  Generic
};
static const char* CIR_DispatchPathName(CIRDispatchPath p)
{
  switch (p)
  {
  case CIRDispatchPath::Pic:         return "PIC-direct";
  case CIRDispatchPath::Specialized: return "specialized";
  default:                           return "GENERIC-2call";
  }
}

// Captured in DoJit (compile-time, cold) so the report can tell PIC-eligible from not without guessing.
static bool s_report_ls_fast = false;

// Hoisted above the census (definition of CI_ClassifyLoadStore stays at its original site, further
// down): the census must ask the SAME question the emit site asks, so it calls that function rather
// than re-deriving PIC coverage from primary opcodes, which would silently drift from it.
struct CI_LoadStoreForm
{
  CIMemKind kind;
  bool indexed;
  bool update;
};
std::optional<CI_LoadStoreForm> CI_ClassifyLoadStore(UGeckoInstruction inst);

struct CIRCensusRow
{
  const char* name;
  CIRDispatchPath path;
  CIRDispClass cls;
  u64 runs;
};
// Small fixed table keyed by (primary, subop) — FP/PS opcode space is tiny and this is report-time only.
struct CIRCensus
{
  static constexpr u32 kMax = 96;
  CIRCensusRow rows[kMax];
  u32 count = 0;
  u64 total_fp_ps = 0;
  void Add(const char* name, CIRDispatchPath path, CIRDispClass cls, u64 runs)
  {
    total_fp_ps += runs;
    for (u32 i = 0; i < count; ++i)
    {
      if (rows[i].name == name || (rows[i].name && name && std::strcmp(rows[i].name, name) == 0))
      {
        rows[i].runs += runs;
        return;
      }
    }
    if (count < kMax)
      rows[count++] = CIRCensusRow{name, path, cls, runs};
  }
};

// Resolve one instruction word to the path the emit site would have chosen for it.
static CIRDispatchPath CIR_ResolveDispatchPath(UGeckoInstruction inst, u32 pc)
{
  const GekkoOPInfo* info = PPCTables::GetOpInfo(inst, pc);
  const bool can_end_block = info != nullptr && (info->type == OpType::Branch ||
                                                 (info->flags & FL_ENDBLOCK) != 0);
  if (s_report_ls_fast && !can_end_block && CI_ClassifyLoadStore(inst).has_value())
    return CIRDispatchPath::Pic;
  const auto func = Interpreter::GetInterpreterOp(inst);
  if (IsSpecializedOp(func))
  {
    const bool gated_on = IsFpLsSpecializedOp(func) ?
                              s_specialized_fp_ls :
                              (IsPsqSpecializedOp(func) ?
                                   s_specialized_psq :
                                   (IsFpArithSpecializedOp(func) ? s_specialized_fp_arith :
                                                                   s_specialized_ops));
    if (gated_on)
      return CIRDispatchPath::Specialized;
  }
  return CIRDispatchPath::Generic;
}

// iCube: walk one profiled block from entry_pc (stopping after the first block-terminator, same shape as
// CIR_AppendBlockDisasm) and add `runs` to the per-class instruction-execution tally for each instruction.
// Report-time only; bounded by kMaxInsts. Unreadable words end the walk (rest of the block is gone).
// `census`, when non-null, additionally tallies every FP/PS instruction by exact opcode and actual path.
static void CIR_AccumulateBlockClasses(u32 entry_pc, u64 runs, u64* class_runs, u64* total_runs,
                                       CIRCensus* census = nullptr)
{
  constexpr u32 kMaxInsts = 32;
  u32 addr = entry_pc;
  for (u32 i = 0; i < kMaxInsts; ++i, addr += 4)
  {
    u32 op = 0;
    if (!CIR_TryReadGuestU32(addr, &op))
      break;
    const CIRDispClass c = CIR_ClassifyOp(op);
    class_runs[static_cast<int>(c)] += runs;
    *total_runs += runs;
    if (census != nullptr &&
        (c == CIRDispClass::FpLoadStore || c == CIRDispClass::FpArith ||
         c == CIRDispClass::PairedSingle))
    {
      const UGeckoInstruction inst{op};
      const GekkoOPInfo* info = PPCTables::GetOpInfo(inst, addr);
      const char* name = (info != nullptr && info->opname != nullptr) ? info->opname : "<unknown>";
      census->Add(name, CIR_ResolveDispatchPath(inst, addr), c, runs);
    }
    if (CIR_IsBlockTerminator(op))
      break;
  }
}

// iCube: append the PPC disassembly of a block to the report. Report-time ONLY (Copy State); never on
// the accumulation hot path. Walks up to kMaxInsts words from entry_pc, stopping after the first
// block-terminating branch. Each readable word is rendered "    0xADDR: 0xOPCODE  mnemonic operands";
// an unreadable word prints "    0xADDR: <unreadable>" and ends the walk (the rest of the block lives in
// the same region, so one miss means the block is gone/invalid). The short lwz/cmpw/bne-to-self shape of
// an idle poll the idle-detector missed is meant to be obvious at a glance here.
static void CIR_AppendBlockDisasm(std::ostringstream& out, u32 entry_pc)
{
  constexpr u32 kMaxInsts = 12;
  if (!s_profile_memory)
  {
    out << "        <disasm unavailable: profiler memory handle not set>\n";
    return;
  }
  u32 addr = entry_pc;
  for (u32 i = 0; i < kMaxInsts; ++i, addr += 4)
  {
    u32 op = 0;
    if (!CIR_TryReadGuestU32(addr, &op))
    {
      char miss[64];
      snprintf(miss, sizeof(miss), "        0x%08x: <unreadable>\n", addr);
      out << miss;
      break;
    }
    const std::string text = Common::GekkoDisassembler::Disassemble(op, addr);
    char line[160];
    snprintf(line, sizeof(line), "        0x%08x: 0x%08x  %s\n", addr, op, text.c_str());
    out << line;
    if (CIR_IsBlockTerminator(op))
      break;
  }
}
}  // namespace

namespace CIRProfiler
{
void Reset()
{
  s_block_profile.Clear();
}

std::string BuildHotBlocksReport(u32 top_n)
{
  if (!s_cir_profile)
    return "(CIR profiler off — set Main.Core.CIRProfile=true / icube.cirProfile and reboot game)\n";

  // Snapshot non-empty slots. The table never reallocates, so this read is safe even while the CPU
  // thread keeps writing; we tolerate a slightly inconsistent instant (a perf report, not ledger).
  struct Entry
  {
    u32 pc;
    u64 runs;
    u64 cycles;
  };
  std::vector<Entry> entries;
  const u64 grand_cycles = s_block_profile.grand_total_cycles;
  if (s_block_profile.slots.empty() || grand_cycles == 0)
    return "(CIR profiler on, no blocks recorded yet)\n";

  entries.reserve(1024);
  for (const auto& s : s_block_profile.slots)
  {
    if (s.pc != CIRBlockProfile::kEmpty && s.run_count != 0)
      entries.push_back({s.pc, s.run_count, s.total_cycles});
  }
  if (entries.empty())
    return "(CIR profiler on, no blocks recorded yet)\n";

  std::sort(entries.begin(), entries.end(),
            [](const Entry& a, const Entry& b) { return a.cycles > b.cycles; });

  const u32 n = std::min<u32>(top_n, static_cast<u32>(entries.size()));
  std::ostringstream out;
  out << "  unique_blocks=" << entries.size() << " total_block_runs="
      << s_block_profile.grand_total_runs << " total_cycles=" << grand_cycles << "\n";
  out << "  dyn_link_hits=" << s_dyn_hits << " dyn_link_misses=" << s_dyn_misses
      << " (blr/bctr/bcx-fallthrough exits served from the inline cache vs dispatcher)\n";
  // iCube: dyn-link MISS CENSUS. The aggregate rate above does not say WHY the cache misses, and the
  // why picks the fix — see the counter declarations. Only the `pc` column is addressable by a better
  // cache structure.
  if (s_dyn_hits != 0 || s_dyn_misses != 0)
  {
    out << "  -- DYN-LINK MISS CENSUS (profiler-gated) --\n";
    out << "     exit          hits           miss:cold      miss:pc        miss:gen       "
           "miss:flags     hit%\n";
    for (u32 k = 0; k < kCIRDynKinds; ++k)
    {
      const u64 h = s_dyn_hits_by_kind[k];
      const u64* m = s_dyn_miss_by_kind_reason[k];
      const u64 tot = h + m[0] + m[1] + m[2] + m[3];
      if (tot == 0)
        continue;
      char line[224];
      snprintf(line, sizeof(line),
               "     %-12s %14llu %14llu %14llu %14llu %14llu  %5.1f%%\n", CIR_DynExitKindName(k),
               static_cast<unsigned long long>(h), static_cast<unsigned long long>(m[0]),
               static_cast<unsigned long long>(m[1]), static_cast<unsigned long long>(m[2]),
               static_cast<unsigned long long>(m[3]),
               100.0 * static_cast<double>(h) / static_cast<double>(tot));
      out << line;
    }
    u64 pc_total = 0, gen_total = 0, cold_total = 0;
    for (u32 k = 0; k < kCIRDynKinds; ++k)
    {
      cold_total += s_dyn_miss_by_kind_reason[k][0];
      pc_total += s_dyn_miss_by_kind_reason[k][1];
      gen_total += s_dyn_miss_by_kind_reason[k][2];
    }
    if (s_dyn_target_cache)
    {
      char gl[176];
      snprintf(gl, sizeof(gl),
               "     global target cache: %llu hits (%.1f%% of all hits) - keyed by target pc, not by "
               "exit site\n",
               static_cast<unsigned long long>(s_dyn_global_hits),
               100.0 * static_cast<double>(s_dyn_global_hits) /
                   static_cast<double>(s_dyn_hits != 0 ? s_dyn_hits : 1));
      out << gl;
    }
    const double dm = static_cast<double>(s_dyn_misses != 0 ? s_dyn_misses : 1);
    char sum[256];
    snprintf(sum, sizeof(sum),
             "     of all misses: cold %.1f%%  pc-changed %.1f%%  generation %.1f%%  "
             "(only pc-changed is fixable by a better cache)\n",
             100.0 * static_cast<double>(cold_total) / dm,
             100.0 * static_cast<double>(pc_total) / dm,
             100.0 * static_cast<double>(gen_total) / dm);
    out << sum;
  }
  out << "  gp_fused_emitted=" << s_gp_fused_emitted << " gp_fused_runs=" << s_gp_fused_runs
      << " gp_fused_pairs=" << s_gp_fused_pairs << " gp_fused_fallbacks=" << s_gp_fused_fallbacks
      << " (gather-pipe copy fusion; the %cyc column CANNOT show this — it is static guest cycles)\n";
  out << Interpreter::BuildPsNeonReport();

  // iCube: DISPATCH CLASS DENSITY — the dynamic instruction mix, weighted by each block's run-count, so
  // it reflects what the CPU actually EXECUTES (not static code size). The FP load/store, FP arithmetic,
  // and paired-single classes go through the generic Interpret<> trampoline (an extra indirect call per
  // op vs the specialized direct jump-table); their combined % is the headroom a FP specialization /
  // fusion pass could remove from the per-op dispatch cost. Pair this with the Instruments self-time of
  // ExecuteOneBlock: if FP+PS is a large share AND self-time is high, the per-op call tax is the sink.
  {
    u64 class_runs[static_cast<int>(CIRDispClass::COUNT)] = {};
    u64 total_runs = 0;
    static CIRCensus census;  // report-time only; reset per report
    census = CIRCensus{};
    for (const auto& e : entries)
      CIR_AccumulateBlockClasses(e.pc, e.runs, class_runs, &total_runs, &census);
    if (total_runs != 0)
    {
      out << "  -- DISPATCH CLASS DENSITY (dynamic, run-count weighted) --\n";
      for (int c = 0; c < static_cast<int>(CIRDispClass::COUNT); ++c)
      {
        const double pct = 100.0 * static_cast<double>(class_runs[c]) / static_cast<double>(total_runs);
        char line[96];
        snprintf(line, sizeof(line), "     %-30s %14llu  %5.1f%%\n", CIR_DispClassName(CIRDispClass(c)),
                 static_cast<unsigned long long>(class_runs[c]), pct);
        out << line;
      }
      const u64 generic_fp_ps = class_runs[static_cast<int>(CIRDispClass::FpLoadStore)] +
                                class_runs[static_cast<int>(CIRDispClass::FpArith)] +
                                class_runs[static_cast<int>(CIRDispClass::PairedSingle)];
      const double generic_pct =
          100.0 * static_cast<double>(generic_fp_ps) / static_cast<double>(total_runs);
      char sum[128];
      snprintf(sum, sizeof(sum),
               "     GENERIC FP+PS (2-call tax, specialization/fusion candidates): %.1f%%\n",
               generic_pct);
      out << sum;

      // iCube: PER-OPCODE FP/PS CENSUS (Target B). The line above is a STATIC bucket and overstates the
      // real 2-call tax — see CIR_ResolveDispatchPath. This table is the authoritative version: every
      // FP/PS opcode the game actually executed, with the path the emitter actually chose for it.
      out << "  -- FP/PS PER-OPCODE CENSUS (dynamic, run-count weighted) --\n";
      {
        char fl[192];
        snprintf(fl, sizeof(fl),
                 "     flags: pic_loadstore=%d spec_ops=%d spec_fp_ls=%d spec_psq=%d "
                 "spec_fp_arith=%d (ls_fast=%d)\n",
                 s_pic_loadstore ? 1 : 0, s_specialized_ops ? 1 : 0, s_specialized_fp_ls ? 1 : 0,
                 s_specialized_psq ? 1 : 0, s_specialized_fp_arith ? 1 : 0, s_report_ls_fast ? 1 : 0);
        out << fl;
      }
      // Sort by runs, descending (insertion sort; the table is tiny).
      for (u32 i = 1; i < census.count; ++i)
      {
        CIRCensusRow key = census.rows[i];
        int j = static_cast<int>(i) - 1;
        while (j >= 0 && census.rows[j].runs < key.runs)
        {
          census.rows[j + 1] = census.rows[j];
          --j;
        }
        census.rows[j + 1] = key;
      }
      u64 path_runs[3] = {};
      out << "     opcode           path            runs           %all   class\n";
      for (u32 i = 0; i < census.count; ++i)
      {
        const CIRCensusRow& r = census.rows[i];
        path_runs[static_cast<int>(r.path)] += r.runs;
        char line[160];
        snprintf(line, sizeof(line), "     %-16s %-14s %14llu  %5.2f%%  %s\n", r.name,
                 CIR_DispatchPathName(r.path), static_cast<unsigned long long>(r.runs),
                 100.0 * static_cast<double>(r.runs) / static_cast<double>(total_runs),
                 CIR_DispClassName(r.cls));
        out << line;
      }
      char tot[224];
      snprintf(tot, sizeof(tot),
               "     TOTALS  PIC-direct %.2f%%  specialized %.2f%%  GENERIC-2call %.2f%%  "
               "(of all executed instructions)\n",
               100.0 * static_cast<double>(path_runs[0]) / static_cast<double>(total_runs),
               100.0 * static_cast<double>(path_runs[1]) / static_cast<double>(total_runs),
               100.0 * static_cast<double>(path_runs[2]) / static_cast<double>(total_runs));
      out << tot;
      out << "     ^ GENERIC-2call is the ONLY bucket specialization can still remove. An opcode that is\n"
             "       GENERIC while its whitelist flag is off is a FLAG FLIP, not new code; one that is\n"
             "       GENERIC with the flag ON is genuinely missing from the whitelists.\n";
    }
  }

  out << "  rank  entry_pc    runs         cycles        cyc/run   %cyc  hint\n";
  for (u32 i = 0; i < n; ++i)
  {
    const Entry& e = entries[i];
    const double pct = 100.0 * static_cast<double>(e.cycles) / static_cast<double>(grand_cycles);
    const double cyc_per_run =
        e.runs ? static_cast<double>(e.cycles) / static_cast<double>(e.runs) : 0.0;
    // Spin/idle-loop hint the idle detector may have missed: a block that runs a huge number of
    // times for a tiny per-run cycle cost is almost certainly a wait/poll loop. Thresholds are
    // heuristic (Flycast-style): >=50k runs AND <=8 cycles/run.
    const bool is_spin = (e.runs >= 50000 && cyc_per_run <= 8.0);
    const char* hint = is_spin ? "SPIN?" : "";
    char line[160];
    snprintf(line, sizeof(line), "  %4u  0x%08x  %10llu  %12llu  %8.2f  %5.1f  %s\n", i + 1, e.pc,
             static_cast<unsigned long long>(e.runs),
             static_cast<unsigned long long>(e.cycles), cyc_per_run, pct, hint);
    out << line;
    // iCube: for the top 10 ranked blocks (and any flagged SPIN?), append the PPC disassembly of the
    // block so we can classify what the hot/spin code actually does (idle-wait vs memory-heavy vs
    // compute vs dispatch-bound). Report-time only — runs when the user taps Copy State, NOT on the
    // per-block accumulation hot path (which is byte-identical to before this change). Read-only guest
    // memory with full bounds-checking; unreadable words print <unreadable> and never crash the report.
    if (i < 10 || is_spin)
      CIR_AppendBlockDisasm(out, e.pc);
  }
  return std::move(out).str();
}
}  // namespace CIRProfiler

// iCube: counted-store-loop (memset) recognizer (MAIN_CIR_STORE_LOOP_FF). Result of scanning a built
// CIR block for the EXACT memset shape. matched==false leaves the block untouched (normal per-store).
namespace
{
struct StoreLoopMatch
{
  bool matched = false;
  u32 reg_s = 0;   // value-source GPR (stb rS); the byte filled is GPR[rS] & 0xFF
  u32 reg_b = 0;   // base GPR (stb base + addi target); rB != 0, rB != rS
  u32 stride = 0;  // M: bytes per iteration == addi immediate == number of stb records
};

// Recognize EXACTLY: M consecutive `stb rS,k(rB)` for k in {0..M-1} (each offset once, same rS, same
// rB), then `addi rB,rB,M`, then a `bdnz` self-loop back to block start. rS/rB loop-invariant: rS != rB,
// rB != 0, and no instruction writes any GPR except rB by that one addi. No other instructions. Anything
// not matching => matched=false. Conservative by construction: every deviation bails.
static StoreLoopMatch RecognizeStoreLoop(const PPCAnalyst::CodeOp* code, u32 num_insts, u32 block_start)
{
  StoreLoopMatch m;
  // Need at least 1 stb + addi + bdnz = 3 instructions.
  if (num_insts < 3)
    return m;

  const u32 store_count = num_insts - 2;  // M
  const PPCAnalyst::CodeOp& addi_op = code[num_insts - 2];
  const PPCAnalyst::CodeOp& br_op = code[num_insts - 1];

  // --- Terminator must be a plain bdnz self-loop (decrement CTR, branch if CTR!=0, NO condition). ---
  const UGeckoInstruction br = br_op.inst;
  if (br.OPCD != 16)  // bcx
    return m;
  if (br.LK != 0)  // bdnzl writes LR — not loop-invariant
    return m;
  // BO = decrement (clear DONT_DECREMENT), branch-if-CTR!=0 (clear BRANCH_IF_CTR_0), don't-check-cond
  // (set DONT_CHECK_CONDITION). Excludes bdz / bdnzt / bdnzf / plain conditional branches.
  if ((br.BO & BO_DONT_DECREMENT_FLAG) != 0)
    return m;
  if ((br.BO & BO_BRANCH_IF_CTR_0) != 0)
    return m;
  if ((br.BO & BO_DONT_CHECK_CONDITION) == 0)
    return m;
  if (br_op.branchTo != block_start)  // must loop back to the first stb
    return m;

  // --- addi rB,rB,M : OPCD 14, RA==RD (in-place increment of the base), immediate == M. ---
  const UGeckoInstruction ai = addi_op.inst;
  if (ai.OPCD != 14)  // addi/li
    return m;
  const u32 reg_b = ai.RD;
  if (reg_b == 0)  // RA==0 in addi means "li" (no base reg); the base must be a real GPR
    return m;
  if (ai.RA != reg_b)  // must read+write the SAME base register
    return m;
  if (static_cast<u32>(static_cast<s32>(ai.SIMM_16)) != store_count)  // immediate must equal M
    return m;

  // --- M stores: each `stb rS,k(rB)` for k in {0..M-1}, same rS, same rB (==reg_b), rS != rB, rB != 0.
  u32 reg_s = 0;
  bool reg_s_set = false;
  // Track which offsets 0..M-1 we have seen (M <= num_insts <= code-buffer cap, well under 64).
  u64 seen_offsets = 0;
  if (store_count == 0 || store_count > 60)
    return m;
  for (u32 i = 0; i < store_count; ++i)
  {
    const UGeckoInstruction st = code[i].inst;
    if (st.OPCD != 38)  // stb (NOT stbu=39, NOT any other store/update form)
      return m;
    if (st.RA != reg_b)  // base must be rB
      return m;
    const u32 cur_s = st.RS;
    if (!reg_s_set)
    {
      reg_s = cur_s;
      reg_s_set = true;
    }
    else if (cur_s != reg_s)  // value source must be loop-invariant across all stores
    {
      return m;
    }
    const s32 off = static_cast<s32>(st.SIMM_16);
    if (off < 0 || static_cast<u32>(off) >= store_count)  // offsets must lie in {0..M-1}
      return m;
    const u64 bit = 1ull << static_cast<u32>(off);
    if (seen_offsets & bit)  // each offset exactly once (gap-free, overlap-free tiling)
      return m;
    seen_offsets |= bit;
  }
  // Every offset 0..M-1 present exactly once.
  if (seen_offsets != ((store_count >= 64) ? ~0ull : ((1ull << store_count) - 1)))
    return m;

  if (reg_s == reg_b)  // value source and base must differ (rS write would not be loop-invariant)
    return m;
  if (reg_b == 0)
    return m;

  // Loop-invariance: the ONLY GPR written anywhere in the block is rB, and only by that one addi. The
  // stores write memory, not GPRs; the bdnz writes only CTR. Verify via regsOut: addi writes {rB}; every
  // store and the branch write no GPR. (regsOut is the analyzer's per-op GPR write set.)
  for (u32 i = 0; i < store_count; ++i)
  {
    if (code[i].regsOut != BitSet32{})  // a stb writes no GPR
      return m;
  }
  if (addi_op.regsOut != BitSet32{static_cast<int>(reg_b)})  // addi writes exactly rB
    return m;
  if (br_op.regsOut != BitSet32{})  // bdnz writes no GPR
    return m;

  m.matched = true;
  m.reg_s = reg_s;
  m.reg_b = reg_b;
  m.stride = store_count;
  return m;
}
}  // namespace

// iCube: cache-management loop fast-forward recognizer (MAIN_CIR_CACHE_LOOP_FF). Result of scanning a
// built CIR block for the EXACT per-line cache-invalidation shape. matched==false leaves the block
// untouched (normal per-op dispatch).
namespace
{
struct CacheLoopMatch
{
  bool matched = false;
  // X-form subopcode of the cache op (dcbst=54, dcbf=86, dcbi=470). Kept as a plain u32 here (this free
  // function has no access to the private nested CacheLoopFlushOperands::CacheOp); DoJit converts it to
  // the enum at the emission site. The subopcode VALUES are the enum values (see CacheLoopFlushOperands).
  u32 sub = 0;
  u32 reg_b = 0;   // EA-base GPR (dcbX rB + addi target); rB != 0
  u32 stride = 0;  // bytes per iteration == addi immediate (STRIDE > 0)
};

// X-form subopcodes recognized as cache-management ops. Local copies of the
// CacheLoopFlushOperands::CacheOp values (which are private to CachedInterpreter); the values are the
// architectural subopcodes, so they are stable.
static constexpr u32 kSubDcbst = 54;
static constexpr u32 kSubDcbf = 86;
static constexpr u32 kSubDcbi = 470;

// Recognize EXACTLY a 3-instruction CTR self-loop: `dcbX 0,rB` (one of dcbf/dcbi/dcbst, rA==0 form),
// then `addi rB,rB,STRIDE` (STRIDE > 0), then a `bdnz` self-loop back to block start. rB loop-invariant
// except for that one addi; the dcbX writes no GPR/CR, the bdnz writes only CTR. Anything not matching =>
// matched=false. As conservative as RecognizeStoreLoop: every deviation bails.
//
// We require the dcbX's rA==0 form (the common `dcbX 0,rB` the hot Chibi-Robo blocks use), so the
// effective address is exactly gpr[rB] (Helper_Get_EA_X with RA==0) and the per-line addresses are
// gpr[rB] + i*STRIDE. Bailing on rA!=0 keeps the EA single-register and the advance unambiguous.
static CacheLoopMatch RecognizeCacheLoop(const PPCAnalyst::CodeOp* code, u32 num_insts, u32 block_start)
{
  CacheLoopMatch m;
  // Exactly dcbX + addi + bdnz = 3 instructions, no more, no fewer.
  if (num_insts != 3)
    return m;

  const PPCAnalyst::CodeOp& cache_op = code[0];
  const PPCAnalyst::CodeOp& addi_op = code[1];
  const PPCAnalyst::CodeOp& br_op = code[2];

  // --- Cache op must be dcbf/dcbi/dcbst: X-form, primary opcode 31, subopcode {54,86,470}. ---
  const UGeckoInstruction ci = cache_op.inst;
  if (ci.OPCD != 31)
    return m;
  const u32 sub = ci.SUBOP10;  // bits 1..10
  if (sub != kSubDcbst && sub != kSubDcbf && sub != kSubDcbi)
    return m;
  // Require the rA==0 form so EA == gpr[rB] exactly (Helper_Get_EA_X). The RA field of an X-form dcbX
  // is the high half of the 5-bit register pair; for dcbX the architectural EA base is (rA?gpr[rA]:0)+
  // gpr[rB]. rA!=0 would mean a two-register EA — bail (conservative; the hot blocks are all dcbX 0,rB).
  if (ci.RA != 0)
    return m;
  const u32 reg_b = ci.RB;
  if (reg_b == 0)  // rB==0 would make EA constant (no advancing base) — not the loop shape we fuse
    return m;

  // --- Terminator must be a plain bdnz self-loop (decrement CTR, branch if CTR!=0, NO condition). ---
  const UGeckoInstruction br = br_op.inst;
  if (br.OPCD != 16)  // bcx
    return m;
  if (br.LK != 0)  // bdnzl writes LR — not loop-invariant
    return m;
  // BO = decrement (clear DONT_DECREMENT), branch-if-CTR!=0 (clear BRANCH_IF_CTR_0), don't-check-cond
  // (set DONT_CHECK_CONDITION). Excludes bdz / bdnzt / bdnzf / plain conditional branches.
  if ((br.BO & BO_DONT_DECREMENT_FLAG) != 0)
    return m;
  if ((br.BO & BO_BRANCH_IF_CTR_0) != 0)
    return m;
  if ((br.BO & BO_DONT_CHECK_CONDITION) == 0)
    return m;
  if (br_op.branchTo != block_start)  // must loop back to the dcbX
    return m;

  // --- addi rB,rB,STRIDE : OPCD 14, RA==RD==reg_b (in-place increment of the EA base), STRIDE > 0. ---
  const UGeckoInstruction ai = addi_op.inst;
  if (ai.OPCD != 14)  // addi/li
    return m;
  if (ai.RD != reg_b)  // addi target must be the EA base register
    return m;
  if (ai.RA != reg_b)  // must read+write the SAME base register (RA==0 would be "li", not an increment)
    return m;
  const s32 stride = static_cast<s32>(ai.SIMM_16);
  if (stride <= 0)  // stride must be a positive forward step
    return m;

  // Loop-invariance: the ONLY GPR written anywhere in the block is rB, and only by that one addi. The
  // dcbX writes no GPR (FL_IN_A0B|FL_LOADSTORE, no FL_OUT, no FL_SET_CR) and no CR; the bdnz writes only
  // CTR. Verify via regsOut/crOut (the analyzer's per-op write sets).
  if (cache_op.regsOut != BitSet32{})  // dcbX writes no GPR
    return m;
  if (cache_op.crOut != BitSet8{})  // dcbX writes no CR
    return m;
  if (addi_op.regsOut != BitSet32{static_cast<int>(reg_b)})  // addi writes exactly rB
    return m;
  if (br_op.regsOut != BitSet32{})  // bdnz writes no GPR
    return m;

  m.matched = true;
  m.sub = sub;
  m.reg_b = reg_b;
  m.stride = static_cast<u32>(stride);
  return m;
}
}  // namespace

// iCube: emit-time mapping from an instruction to its direct-pointer handler. nullopt = not covered
// (stays on the generic / specialized paths). rA == 0 forms are left out so the handlers never test
// for it (dcbz excepted, see LoadStoreFast).
namespace
{
std::optional<CI_LoadStoreForm> CI_ClassifyLoadStore(UGeckoInstruction inst)
{
  std::optional<CI_LoadStoreForm> form;
  // clang-format off
  switch (inst.OPCD)
  {
  case 32: form = {CIMemKind::LWZ, false, false}; break;
  case 33: form = {CIMemKind::LWZ, false, true}; break;
  case 34: form = {CIMemKind::LBZ, false, false}; break;
  case 35: form = {CIMemKind::LBZ, false, true}; break;
  case 36: form = {CIMemKind::STW, false, false}; break;
  case 37: form = {CIMemKind::STW, false, true}; break;
  case 38: form = {CIMemKind::STB, false, false}; break;
  case 39: form = {CIMemKind::STB, false, true}; break;
  case 40: form = {CIMemKind::LHZ, false, false}; break;
  case 41: form = {CIMemKind::LHZ, false, true}; break;
  case 42: form = {CIMemKind::LHA, false, false}; break;
  case 43: form = {CIMemKind::LHA, false, true}; break;
  case 44: form = {CIMemKind::STH, false, false}; break;
  case 45: form = {CIMemKind::STH, false, true}; break;
  case 46: form = {CIMemKind::LMW, false, false}; break;
  case 47: form = {CIMemKind::STMW, false, false}; break;
  case 48: form = {CIMemKind::LFS, false, false}; break;
  case 49: form = {CIMemKind::LFS, false, true}; break;
  case 50: form = {CIMemKind::LFD, false, false}; break;
  case 51: form = {CIMemKind::LFD, false, true}; break;
  case 52: form = {CIMemKind::STFS, false, false}; break;
  case 53: form = {CIMemKind::STFS, false, true}; break;
  case 54: form = {CIMemKind::STFD, false, false}; break;
  case 55: form = {CIMemKind::STFD, false, true}; break;
  case 56: form = {CIMemKind::PSQL, false, false}; break;
  case 57: form = {CIMemKind::PSQL, false, true}; break;
  case 60: form = {CIMemKind::PSQST, false, false}; break;
  case 61: form = {CIMemKind::PSQST, false, true}; break;
  case 4:
  {
    // The indexed psq forms decode on a 6-bit sub-opcode; ask the interpreter's own table.
    const auto func = Interpreter::GetInterpreterOp(inst);
    if (func == Interpreter::psq_lx) form = {CIMemKind::PSQL, true, false};
    else if (func == Interpreter::psq_lux) form = {CIMemKind::PSQL, true, true};
    else if (func == Interpreter::psq_stx) form = {CIMemKind::PSQST, true, false};
    else if (func == Interpreter::psq_stux) form = {CIMemKind::PSQST, true, true};
    break;
  }
  case 31:
    switch (inst.SUBOP10)
    {
    case 23: form = {CIMemKind::LWZ, true, false}; break;
    case 55: form = {CIMemKind::LWZ, true, true}; break;
    case 87: form = {CIMemKind::LBZ, true, false}; break;
    case 119: form = {CIMemKind::LBZ, true, true}; break;
    case 279: form = {CIMemKind::LHZ, true, false}; break;
    case 311: form = {CIMemKind::LHZ, true, true}; break;
    case 343: form = {CIMemKind::LHA, true, false}; break;
    case 375: form = {CIMemKind::LHA, true, true}; break;
    case 151: form = {CIMemKind::STW, true, false}; break;
    case 183: form = {CIMemKind::STW, true, true}; break;
    case 215: form = {CIMemKind::STB, true, false}; break;
    case 247: form = {CIMemKind::STB, true, true}; break;
    case 407: form = {CIMemKind::STH, true, false}; break;
    case 439: form = {CIMemKind::STH, true, true}; break;
    case 534: form = {CIMemKind::LWBR, true, false}; break;
    case 790: form = {CIMemKind::LHBR, true, false}; break;
    case 662: form = {CIMemKind::STWBR, true, false}; break;
    case 918: form = {CIMemKind::STHBR, true, false}; break;
    case 535: form = {CIMemKind::LFS, true, false}; break;
    case 567: form = {CIMemKind::LFS, true, true}; break;
    case 599: form = {CIMemKind::LFD, true, false}; break;
    case 631: form = {CIMemKind::LFD, true, true}; break;
    case 663: form = {CIMemKind::STFS, true, false}; break;
    case 695: form = {CIMemKind::STFS, true, true}; break;
    case 727: form = {CIMemKind::STFD, true, false}; break;
    case 759: form = {CIMemKind::STFD, true, true}; break;
    case 983: form = {CIMemKind::STFIW, true, false}; break;
    case 1014: form = {CIMemKind::DCBZ, true, false}; break;
    default: break;
    }
    break;
  default:
    break;
  }
  // clang-format on
  if (form && inst.RA == 0 && form->kind != CIMemKind::DCBZ)
    return std::nullopt;
  return form;
}
}  // namespace

void CachedInterpreter::Init()
{
  // Same order as Jit64/JitArm64::Init (RefreshConfig derives jo.fastmem from jo.fastmem_arena). The
  // direct-pointer load/store path itself no longer depends on the arena: it resolves pages through
  // Memory's BAT page tables, which exist whether or not the reservation succeeded.
  InitFastmemArena();
  RefreshConfig();
  s_pic_loadstore = Config::Get(Config::MAIN_CIR_PIC_LOADSTORE);
  {
    auto& memory = m_system.GetMemory();
    s_logical_pages = reinterpret_cast<const void* const*>(memory.GetLogicalPageMappingsBase());
    s_dbat_table = &m_system.GetMMU().GetDBATTable();
    s_gpfifo = &m_system.GetGPFifo();
    s_low_dcbz_hack = Config::Get(Config::MAIN_LOW_DCBZ_HACK);
    s_interpreter = &m_system.GetInterpreter();
  }
  s_mem_microops = Config::Get(Config::MAIN_CIR_MEM_MICROOPS);
  s_long_blocks = Config::Get(Config::MAIN_CIR_LONG_BLOCKS);
  s_quantized_stores = Config::Get(Config::MAIN_CIR_QUANTIZED_STORES);
  s_quantized_loads = Config::Get(Config::MAIN_CIR_QUANTIZED_LOADS);
  s_poll_counters = Config::Get(Config::MAIN_CIR_POLL_COUNTERS);
  s_load_fusion.words = Config::Get(Config::MAIN_CIR_LOAD_COMPARE_FUSION);
  s_load_fusion.narrow = Config::Get(Config::MAIN_CIR_NARROW_LOAD_FUSION);
  s_compare_return_fusion = Config::Get(Config::MAIN_CIR_COMPARE_RETURN_FUSION);
  s_load_fusion.unsigned_words = Config::Get(Config::MAIN_CIR_UNSIGNED_LOAD_FUSION);
  s_load_fusion.indexed_returns = Config::Get(Config::MAIN_CIR_INDEXED_RETURN_FUSION);
  s_load_fusion.ordered = Config::Get(Config::MAIN_CIR_ORDERED_LOAD_FUSION);
  s_load_fusion.signed_registers = Config::Get(Config::MAIN_CIR_SIGNED_REGISTER_FUSION);
  s_gpr_countdowns = Config::Get(Config::MAIN_RELAXED_IDLE_DETECTION);
  s_skip_cache_hints = Config::Get(Config::MAIN_CIR_SKIP_CACHE_HINTS);
  s_psq_address_fusion = Config::Get(Config::MAIN_CIR_PSQ_ADDRESS_FUSION);
  s_matrix_loads = Config::Get(Config::MAIN_CIR_MATRIX_LOADS);
  s_register_bursts = Config::Get(Config::MAIN_CIR_REGISTER_BURSTS);
  s_micro_pairs = Config::Get(Config::MAIN_CIR_MICRO_PAIRS);
  s_gp_copy_fusion = Config::Get(Config::MAIN_CIR_GP_COPY_FUSION);
  s_chain_links = Config::Get(Config::MAIN_CIR_RECORD_CHAINING);
  SetChainingEnabled(s_chain_links);
  s_specialized_ops = Config::Get(Config::MAIN_CIR_SPECIALIZED_OPS);
  s_specialized_ops_validate = Config::Get(Config::MAIN_CIR_SPECIALIZED_OPS_VALIDATE);
  // iCube: FP load/store specialization (default OFF; independent A/B toggle). Read once at codegen time.
  // When off the FP-LS emit branch is never taken, so the callback stream is byte-identical to baseline.
  // Reuses s_specialized_ops_validate for its single-run validation (no separate FP-LS validate flag).
  s_specialized_fp_ls = Config::Get(Config::MAIN_CIR_SPECIALIZED_FP_LS);
  // iCube: psq load/store DISPATCH specialization (default OFF; independent A/B toggle). Read once at codegen
  // time. When off the psq emit branch is never taken, so the callback stream is byte-identical to baseline.
  // Reuses s_specialized_ops_validate for its single-run validation (no separate psq validate flag).
  // ORTHOGONAL to MAIN_CIR_PSQ_FASTPATH (a compute opt inside the handler) — this only changes the call.
  s_specialized_psq = Config::Get(Config::MAIN_CIR_SPECIALIZED_PSQ);
  // iCube: FP + paired-single ARITHMETIC dispatch specialization (default OFF; independent A/B toggle). Read
  // once at codegen time. When off the FP/PS-arith emit branch is never taken, so the callback stream is
  // byte-identical to baseline. Register/FPSCR-only + idempotent => double-run-validate-safe (NOT in
  // IsLoadStoreSpecOp); the double-run check reuses s_specialized_ops_validate (no separate validate read).
  s_specialized_fp_arith = Config::Get(Config::MAIN_CIR_SPECIALIZED_FP_ARITH);
  s_microop_fusion = Config::Get(Config::MAIN_CIR_MICROOP_FUSION);
  s_microop_fusion_validate = Config::Get(Config::MAIN_CIR_MICROOP_FUSION_VALIDATE);
  s_block_linking = Config::Get(Config::MAIN_CIR_BLOCK_LINKING);
  s_block_linking_validate = Config::Get(Config::MAIN_CIR_BLOCK_LINKING_VALIDATE);
  s_validate_instance = s_block_linking_validate ? this : nullptr;
  s_dyn_linking = s_block_linking && Config::Get(Config::MAIN_CIR_DYN_LINKING);
  s_dyn_fill_slot = nullptr;
  ++s_dyn_generation;
  s_dyn_target_cache = Config::Get(Config::MAIN_CIR_DYN_TARGET_CACHE);
  std::memset(s_target_cache, 0, sizeof(s_target_cache));
  s_dyn_global_hits = 0;
  s_dyn_hits = 0;
  s_dyn_misses = 0;
  std::memset(s_dyn_hits_by_kind, 0, sizeof(s_dyn_hits_by_kind));
  std::memset(s_dyn_miss_by_kind_reason, 0, sizeof(s_dyn_miss_by_kind_reason));
  s_gp_fused_emitted = 0;
  s_gp_fused_runs = 0;
  s_gp_fused_pairs = 0;
  s_gp_fused_fallbacks = 0;
  // iCube: default false (no hints; the fast state). Flip ON only to A/B the +33%-by-removal finding.
  s_prefetch_enabled = Config::Get(Config::MAIN_CACHED_INTERPRETER_PREFETCH);
  // iCube Phase-0 gate-0 secondary knobs (default 0 = inert). Lazily allocate the thrash scratch only
  // when the knob is on, so the off path adds zero footprint. Process-lifetime; intentionally not freed.
  s_tape_prefetch_dist = Config::Get(Config::MAIN_CIR_TAPE_PREFETCH_DIST);
  s_tape_thrash_stride = Config::Get(Config::MAIN_CIR_TAPE_THRASH_STRIDE);
  if (s_tape_thrash_stride > 0 && s_tape_thrash_scratch == nullptr)
    s_tape_thrash_scratch = new u8[CIR_THRASH_SCRATCH_SIZE]();
  // iCube: hot-block profiler (default OFF). Read once; clear counters so each game boot starts fresh.
  // When ON, allocate the slot table HERE (before emulation starts, before any cross-thread report
  // read can fire) rather than lazily on the first Record() on the CPU thread — closes the (tiny)
  // race window between the first-block allocation and a Copy-State reader.
  s_cir_profile = Config::Get(Config::MAIN_CIR_PROFILE);
  s_link_instrumented = s_cir_profile || s_block_linking_validate;
  // iCube: dead CR-flag elimination (default OFF). Read once at codegen time. When off DoJit never clears
  // an Rc bit, so the emitted stream is byte-identical to the flag-off baseline.
  s_dead_flag_elim = Config::Get(Config::MAIN_CIR_DEAD_FLAG_ELIM);
  s_dead_flag_elim_validate = Config::Get(Config::MAIN_CIR_DEAD_FLAG_ELIM_VALIDATE);
  // iCube: dead-FPRF elimination (default OFF). Read once at codegen time. When off DoJit never wraps an
  // FP op, so the emitted stream is byte-identical to the flag-off baseline and the hint is never set.
  s_dead_fprf_elim = Config::Get(Config::MAIN_CIR_DEAD_FPRF_ELIM);
  s_dead_fprf_elim_validate = Config::Get(Config::MAIN_CIR_DEAD_FPRF_ELIM_VALIDATE);
  // iCube: psq FLOAT fast-path (default OFF). Read once here and stashed via the PowerPC accessors so the
  // generic psq Helper_Dequantize/Helper_Quantize handlers can consult them per-execution without a
  // Config::Get on the hot path. When off the handlers run only the unchanged generic switch.
  PowerPC::SetPsqFastpathEnabled(Config::Get(Config::MAIN_CIR_PSQ_FASTPATH));
  PowerPC::SetPsqFastpathValidate(Config::Get(Config::MAIN_CIR_PSQ_FASTPATH_VALIDATE));
  // iCube: refresh the shared NEON paired-single fast-path flags per game-boot (the handlers live in
  // Interpreter_Paired.cpp and are reached from the CIR's Interpret dispatch). Previously read once per
  // app process via a function-local static, so the toggle appeared inert until a full app restart.
  Interpreter::RefreshNeonPairedConfig();
  // iCube: counted-store-loop (memset) fast-path (default OFF). Read once. Capture the MMU/Memory/
  // JitInterface handles for the StoreLoopFill static callback ONLY when the feature is on, so the
  // flag-off path leaves them null and is byte-identical to baseline. One-per-System, set at boot.
  s_store_loop_ff = Config::Get(Config::MAIN_CIR_STORE_LOOP_FF);
  s_store_loop_ff_validate = Config::Get(Config::MAIN_CIR_STORE_LOOP_FF_VALIDATE);
  s_store_loop_mmu = s_store_loop_ff ? &m_system.GetMMU() : nullptr;
  s_store_loop_memory = s_store_loop_ff ? &m_system.GetMemory() : nullptr;
  s_store_loop_jit = s_store_loop_ff ? &m_system.GetJitInterface() : nullptr;
  // iCube: cache-management loop fast-forward (default OFF). Read once. Capture the JitInterface handle
  // for the CacheLoopFlush static callback ONLY when the feature is on, so the flag-off path leaves it
  // null and is byte-identical to baseline. This path touches no guest memory (only ICache lines), so
  // it needs no MMU/Memory handle. One-per-System, set at boot.
  s_cache_loop_ff = Config::Get(Config::MAIN_CIR_CACHE_LOOP_FF);
  s_cache_loop_ff_validate = Config::Get(Config::MAIN_CIR_CACHE_LOOP_FF_VALIDATE);
  s_cache_loop_jit = s_cache_loop_ff ? &m_block_cache : nullptr;
  s_block_profile.Clear();
  if (s_cir_profile)
    s_block_profile.EnsureAllocated();
  // iCube: capture the MemoryManager handle for the report-time block disassembler (see
  // s_profile_memory). Set only when profiling is on, so the profiler-disabled path leaves it null and
  // the report builder's disasm append is fully inert. Boot-time one-shot write; never on the hot path.
  s_profile_memory = s_cir_profile ? &m_system.GetMemory() : nullptr;

  AllocCodeSpace(CODE_SIZE);
  ResetFreeMemoryRanges();

  // iCube: drive upstream link bookkeeping from the flag. When OFF this stays false and the CIR is
  // byte-for-byte the stock 2509 path (no LinkBlock trampolines emitted, FinalizeBlock(block_link=
  // false) records no links). When ON, FinalizeBlock populates links_to/linkData and calls LinkBlock/
  // UnlinkBlock; DestroyBlock unlinks on every block-freeing path (Clear/ErasePhysicalRange/
  // EraseSingleBlock all funnel through it), so a stale rel can never survive a block destruction.
  jo.enableBlocklink = s_block_linking;

  m_block_cache.Init();

  code_block.m_stats = &js.st;
  code_block.m_gpa = &js.gpa;
  code_block.m_fpa = &js.fpa;
}

void CachedInterpreter::Shutdown()
{
  m_block_cache.Shutdown();
}

// iCube: the single source of dispatch for specialized ops. Given an already-decoded CirSpecOp `id`,
// the live `ppc_state`, and a SpecializedInterpretOperands `ops`, runs the same per-op handler the
// generic path would have run — but by its compile-time-constant pointer Interpreter::name(...), so
// the call is DIRECT and inlinable (ZERO indirect calls, exactly the property of the prior per-op
// compare-chain). The `switch` lowers to a jump-table: one indirect *branch* (not an indirect call),
// replacing the old chain's 2*N pointer compares. The caller does the write_pc pc/npc writes and the
// return-distance/advancement, so this macro is identical whether invoked inline in ExecuteOneBlock
// or inside the InterpretSpecialized callback — they can never diverge.
#define CIR_SPEC_CASE(name)                                                                        \
  case CirSpecOp::name:                                                                            \
    Interpreter::name(cir_spec_ops.interpreter, cir_spec_ops.inst);                                \
    break;
#define CIR_SPEC_SWITCH(id_expr, ops_expr)                                                         \
  do                                                                                               \
  {                                                                                                \
    const SpecializedInterpretOperands& cir_spec_ops = (ops_expr);                                 \
    switch (id_expr)                                                                                \
    {                                                                                              \
      CIR_SPECIALIZED_OP_LIST(CIR_SPEC_CASE)                                                        \
    default:                                                                                       \
      break;                                                                                       \
    }                                                                                              \
  } while (0)

// iCube: block-linking safety guard. Caps consecutive linked hops per dispatcher entry so an opt-in
// linked chain can never spin unbounded between CoreTiming::Advance() round-trips (the wake-race at a
// high emulated clock). 256 is well above any real static-branch chain length, so the common case
// never trips it; it only bounds the pathological case. Reset point is implicit: linked_hops is a
// local in ExecuteOneBlock, which IS the dispatcher entry, so it is zeroed on every (re-)entry.
static constexpr u32 CIR_MAX_LINKED_HOPS = 256;

void CachedInterpreter::ExecuteOneBlock(const CPU::State* state_ptr)
{
  const u8* normal_entry = m_block_cache.Dispatch();
  if (!normal_entry)
  {
    Jit(m_ppc_state.pc);
    return;
  }

  auto& ppc_state = m_ppc_state;
  // iCube: dynamic-link fill. If the previous block's LinkBlock missed its inline cache it published
  // its slot; the dispatcher has just resolved the successor for the CURRENT pc/feature_flags, so
  // record exactly that pairing. Self-consistent even if an exception moved pc in between: a wrong
  // guess costs one future miss, never a wrong stream. Any DestroyBlock since the miss cleared the
  // slot (BumpDynLinkGeneration), so this can never write into freed tape.
  if (s_dyn_fill_slot != nullptr) [[unlikely]]
  {
    auto* slot = static_cast<LinkBlockOperands*>(s_dyn_fill_slot);
    s_dyn_fill_slot = nullptr;
    const u8* site = reinterpret_cast<const u8*>(slot) - sizeof(AnyCallback);
    slot->dyn_pc = ppc_state.pc;
    slot->dyn_flags = static_cast<u32>(ppc_state.feature_flags);
    slot->dyn_generation = s_dyn_generation;
    slot->dyn_rel = static_cast<s32>(normal_entry - site);
  }
  // iCube: fill the GLOBAL indirect-target cache (MAIN_CIR_DYN_TARGET_CACHE). Done on EVERY dispatcher
  // entry, not only after a published miss, so the table is warm for exits that have never missed yet.
  // One tag write per dispatch, which is noise next to the dispatch itself.
  if (s_dyn_target_cache)
  {
    CIRTargetCacheEntry& slot = s_target_cache[CIR_TargetCacheIndex(ppc_state.pc)];
    slot.pc = ppc_state.pc;
    slot.flags = static_cast<u32>(ppc_state.feature_flags);
    slot.generation = s_dyn_generation;
    slot.entry = normal_entry;
  }
  // iCube: block-linking safety guards, reset on each dispatcher entry (this function) and consumed by
  // LinkBlock, which follows links with tail calls the loop below never sees.
  s_linked_hops = 0;
  // One pair of host register hints per dispatcher entry, independent of guest dcbt/dcbtst.
#if defined(__GNUC__) || defined(__clang__)
  if (s_prefetch_enabled)
  {
    __builtin_prefetch(&ppc_state.gpr[0], 0, 3);
    __builtin_prefetch(&ppc_state.ps[0], 0, 3);
  }
#endif
  // iCube Phase-0 gate-0 SECONDARY discriminators (default-off; hoisted so the off path pays one
  // predicted-not-taken branch per op and nothing else). Does NOT touch normal_entry/payload advance
  // math, so dispatch correctness and block-linking are untouched.
  const bool tape_instrument = (s_tape_prefetch_dist != 0) || (s_tape_thrash_stride != 0);
  while (true)
  {
    if (tape_instrument) [[unlikely]]
    {
      if (s_tape_prefetch_dist != 0)
        __builtin_prefetch(normal_entry + s_tape_prefetch_dist, 0 /*read*/, 1 /*low temporal*/);
      if (s_tape_thrash_stride != 0 && s_tape_thrash_scratch != nullptr)
      {
        s_tape_thrash_idx = (s_tape_thrash_idx + static_cast<u32>(s_tape_thrash_stride)) &
                            (CIR_THRASH_SCRATCH_SIZE - 1);
        s_tape_thrash_sink = s_tape_thrash_scratch[s_tape_thrash_idx];
      }
    }
    // iCube: chain-capable records (tagged slot) are by far the most common. Enter the chain and let
    // its records tail-call each other; the last one returns the distance from this head record.
    // They never end a block, so the distance is never 0.
    const auto slot = *reinterpret_cast<const std::uintptr_t*>(normal_entry);
    if ((slot & CHAIN_TAG) != 0) [[likely]]
    {
      s_chain_base = normal_entry;
      const s32 distance = reinterpret_cast<AnyCallback>(slot - CHAIN_TAG)(
          ppc_state, normal_entry + sizeof(AnyCallback));
      // 0: the chain reached a LinkBlock that did not follow (slice over, unlinked, guard tripped).
      if (distance == 0)
        break;
      normal_entry += distance;
      continue;
    }
    const auto callback = reinterpret_cast<AnyCallback>(slot);
    const u8* payload = normal_entry + sizeof(callback);
    // Direct dispatch to the most commonly used callbacks for better performance
    // (Non-terminal generic records are chain-capable now, see InterpretChained; Interpret<false> is
    // no longer emitted.)
    if (callback == AnyCallbackCast(Interpret<true>))
    {
      Interpret<true>(ppc_state, *reinterpret_cast<const InterpretOperands*>(payload));
      normal_entry = payload + sizeof(InterpretOperands);
    }
    // iCube: specialized hot-op dispatch (only emitted when MAIN_CIR_SPECIALIZED_OPS is on; when off
    // neither marker callback value is ever written into the stream, so these two branches are dead
    // and the path below is never taken — flag-off behavior is byte-identical to stock 2509). We
    // recognize the marker (write_pc false/true), read the compact op-id from the payload, and
    // jump-table to the direct handler. This collapses the old chain's 2*N failing pointer compares
    // (N=29 with the LS ops added) to at most 2 marker compares + one jump-table branch, while
    // preserving the zero-indirect-CALL property. The [[likely]] generic fast path above is untouched
    // and still tested first.
    else if (callback == reinterpret_cast<AnyCallback>(CallbackCast(InterpretSpecialized<false>)))
    {
      const auto& ops = *reinterpret_cast<const SpecializedInterpretOperands*>(payload);
      const auto id = static_cast<CirSpecOp>(ops.op_id);
      CIR_SPEC_SWITCH(id, ops);
      normal_entry = payload + sizeof(SpecializedInterpretOperands);
    }
    else if (callback == reinterpret_cast<AnyCallback>(CallbackCast(InterpretSpecialized<true>)))
    {
      const auto& ops = *reinterpret_cast<const SpecializedInterpretOperands*>(payload);
      ppc_state.pc = ops.current_pc;
      ppc_state.npc = ops.current_pc + 4;
      const auto id = static_cast<CirSpecOp>(ops.op_id);
      CIR_SPEC_SWITCH(id, ops);
      normal_entry = payload + sizeof(SpecializedInterpretOperands);
    }
    else
    {
      if (const auto distance = callback(ppc_state, payload))
        normal_entry += distance;
      else
        break;
    }
  }
}

void CachedInterpreter::Run()
{
  auto& core_timing = m_system.GetCoreTiming();

  const CPU::State* state_ptr = m_system.GetCPU().GetStatePtr();
  while (*state_ptr == CPU::State::Running)
  {
    // Start new timing slice
    // NOTE: Exceptions may change PC
    core_timing.Advance();

    do
    {
      ExecuteOneBlock(state_ptr);
    } while (m_ppc_state.downcount > 0 && *state_ptr == CPU::State::Running);
  }
}

void CachedInterpreter::SingleStep()
{
  // Enter new timing slice
  m_system.GetCoreTiming().Advance();
  // iCube: thread the run-state pointer through for the block-linking safety guard (same source Run()
  // uses). On a single step a linked chain cannot form across the one block, so the guard is inert here.
  ExecuteOneBlock(m_system.GetCPU().GetStatePtr());
}

s32 CachedInterpreter::StartProfiledBlock(PowerPC::PowerPCState& ppc_state,
                                          const StartProfiledBlockOperands& operands)
{
  JitBlock::ProfileData::BeginProfiling(operands.profile_data);
  return sizeof(AnyCallback) + sizeof(operands);
}

template <bool profiled>
s32 CachedInterpreter::EndBlock(PowerPC::PowerPCState& ppc_state,
                                const EndBlockOperands<profiled>& operands)
{
  ppc_state.pc = ppc_state.npc;
  ppc_state.downcount -= operands.downcount;
  // iCube WIN#3: only touch the PMC when the game actually configured it (MMCR0/MMCR1 non-zero).
  // Most titles never enable the performance monitor, so this skips the update entirely while
  // staying bit-accurate for the titles that do — strictly better than the old default-off skip flag.
  if (PowerPC::PerformanceMonitorActive(ppc_state))
    PowerPC::UpdatePerformanceMonitor(operands.downcount, operands.num_load_stores,
                                      operands.num_fp_inst, ppc_state);
  // iCube: hot-block profiler (MAIN_CIR_PROFILE, default OFF). Once-per-block, gated on a single
  // predicted-not-taken bool — the per-instruction Interpret<> path is untouched. operands.downcount
  // is the SAME emulated-cycle count already charged to ppc_state.downcount; no new timing.
  if (s_cir_profile) [[unlikely]]
    s_block_profile.Record(operands.entry_pc, operands.downcount);
  if constexpr (profiled)
    JitBlock::ProfileData::EndProfiling(operands.profile_data, operands.downcount);
  return 0;
}

// iCube: block-linking trampoline. See header. Composes with the specialized-op prototype: those
// flags only change which per-INSTRUCTION callback is emitted; this changes only the block TERMINAL.
// They never touch the same operand and ExecuteOneBlock dispatches LinkBlock through the unchanged
// generic indirect tail, so the two features are orthogonal and may be enabled together.
template <bool instrumented, int edge, bool tail, int terminal>
s32 CachedInterpreter::LinkBlock(PowerPC::PowerPCState& ppc_state, const void* payload)
{
  const auto& operands = *static_cast<const LinkBlockOperands*>(payload);
  const u8* const callback_site = static_cast<const u8*>(payload) - sizeof(AnyCallback);
  // (0) The folded terminal: exactly what InterpretBclr / InterpretBx leave in npc and LR for an
  // unconditional blr / b / bl (their pc write is dead: step (1) overwrites it).
  if constexpr (terminal == 1)
  {
    ppc_state.npc = LR(ppc_state) & ~u32{3};
  }
  else if constexpr (terminal >= 2)
  {
    if constexpr (terminal == 3)
      LR(ppc_state) = operands.lr_value;
    ppc_state.npc = operands.expected_pc;
  }
  // (1) End-of-block accounting — IDENTICAL to EndBlock<false>. Must run on EVERY exit (linked or
  // not) so pc/downcount/PMC bookkeeping is exactly what the unlinked path would have produced.
  ppc_state.pc = ppc_state.npc;
  ppc_state.downcount -= operands.downcount;
  // iCube WIN#3: PMC update gated on the game having configured the performance monitor (see EndBlock).
  if constexpr (instrumented)
  {
    if (PowerPC::PerformanceMonitorActive(ppc_state))
      PowerPC::UpdatePerformanceMonitor(operands.downcount, operands.num_load_stores,
                                        operands.num_fp_inst, ppc_state);
  }

  // iCube: hot-block profiler (MAIN_CIR_PROFILE, default OFF). This block executed regardless of
  // whether the link is followed below, so record here — once per block exit, mirroring EndBlock.
  // Gated on a single predicted-not-taken bool; never touches the per-instruction fast path.
  if constexpr (instrumented)
  {
    if (s_cir_profile) [[unlikely]]
      s_block_profile.Record(operands.entry_pc, operands.downcount);
  }

  // (2) Slice-boundary guard. If the timing slice is exhausted we MUST return to the dispatcher / Run
  // loop so CoreTiming::Advance() runs and services the decrementer + external interrupts (delivered
  // via CheckExternalExceptions once MSR.EE is set). Following a link here would starve timing and
  // miss interrupts — exactly the guard the evolved testflight LinkToBlockEndDistance dropped.
  if (ppc_state.downcount <= 0) [[unlikely]]
    return 0;

  // (3) Target guard. Only follow the link when the architectural next PC equals the STATIC branch
  // target this exit was compiled for. For an unconditional bx this always holds; for a conditional
  // bcx it holds only on the taken edge — the not-taken edge has npc == fallthrough != expected_pc
  // and correctly deopts to the dispatcher. Any computed/indirect divergence also deopts. Fail-safe:
  // a mismatch NEVER executes the wrong stream, it just costs one dispatcher round-trip.
  //
  // (4) Linkage. rel == 0 means the target is not (yet) compiled or has been unlinked/destroyed; the
  // upstream machinery sets it via WriteLinkBlock and clears it back to 0 on UnlinkBlock/DestroyBlock.
  // (No explicit zero-downcount/infinite-chain guard like the old rollback impl: every terminal that
  // reaches here is a branch the analyzer charges >=1 cycle, so a linked block's per-iteration
  // downcount is always >=1 and the slice bail in (2) terminates every chain in bounded steps.)
  //
  // iCube: when the static edge does not apply (blr/bctr exits carry expected_pc == UINT32_MAX, a
  // bcx fell through, or the static link is unpatched) consult the dynamic inline cache instead:
  // the last successor resolved by the dispatcher from THIS exit. Followed only when its pc,
  // feature_flags and generation all match the live state; a miss publishes the slot so the very
  // next dispatcher round-trip fills it. Fail-safe like the static path: a mismatch never executes
  // the wrong stream, it costs one dispatcher round-trip.
  // edge 2 has no static edge (expected_pc == UINT32_MAX, rel never patched); edge 1's terminal is
  // unconditional, so npc always equals expected_pc and only "not linked yet" sends it to the cache.
  s32 rel = edge == 2 ? 0 : operands.rel;
  if (edge == 2 || rel == 0 || (edge == 0 && ppc_state.pc != operands.expected_pc))
  {
    if (operands.dyn_rel == 0 || operands.dyn_pc != ppc_state.pc ||
        operands.dyn_generation != s_dyn_generation ||
        operands.dyn_flags != static_cast<u32>(ppc_state.feature_flags))
    {
      // iCube: the per-site slot missed. Before paying a dispatcher round-trip, consult the GLOBAL
      // target cache, which is keyed by the successor's pc rather than by this exit — the whole point,
      // since a multi-caller `blr` can never keep a per-site slot warm. Same three guards, so a
      // mismatch is still just a round-trip.
      if (s_dyn_target_cache)
      {
        const CIRTargetCacheEntry& g = s_target_cache[CIR_TargetCacheIndex(ppc_state.pc)];
        if (g.entry != nullptr && g.pc == ppc_state.pc && g.generation == s_dyn_generation &&
            g.flags == static_cast<u32>(ppc_state.feature_flags))
        {
          if constexpr (instrumented)
          {
            if (s_cir_profile) [[unlikely]]
            {
              ++s_dyn_hits;
              ++s_dyn_global_hits;
              ++s_dyn_hits_by_kind[operands.exit_kind < kCIRDynKinds ? operands.exit_kind :
                                                                       kCIRDynKinds - 1];
            }
          }
          rel = static_cast<s32>(g.entry - callback_site);
          goto cir_follow_link;
        }
      }
      if (s_dyn_linking)
      {
        if constexpr (instrumented)
        {
          if (s_cir_profile) [[unlikely]]
          {
            ++s_dyn_misses;
            // Attribute the miss. Order matters: cold first (an empty slot has no pc to compare),
            // then generation (a stale entry's pc is meaningless), then the real polymorphic miss.
            const u32 reason = operands.dyn_rel == 0                              ? 0u :
                               operands.dyn_generation != s_dyn_generation        ? 2u :
                               operands.dyn_pc != ppc_state.pc                    ? 1u :
                                                                                    3u;
            const u32 kind = operands.exit_kind < kCIRDynKinds ? operands.exit_kind :
                                                                 kCIRDynKinds - 1;
            ++s_dyn_miss_by_kind_reason[kind][reason];
          }
        }
        s_dyn_fill_slot = const_cast<LinkBlockOperands*>(&operands);
      }
      return 0;
    }
    if constexpr (instrumented)
    {
      if (s_cir_profile) [[unlikely]]
      {
        ++s_dyn_hits;
        ++s_dyn_hits_by_kind[operands.exit_kind < kCIRDynKinds ? operands.exit_kind :
                                                                 kCIRDynKinds - 1];
      }
    }
    rel = operands.dyn_rel;
  }

cir_follow_link:

  // (5) Optional self-validation. The strongest check (resolving GetBlockFromStartAddress(npc,
  // feature_flags) and asserting normalEntry == callback_site + rel) needs the block cache, which a
  // static callback can reach only through the singleton instance pointer recorded in Init. Gated and
  // [[unlikely]], so the fast path is untouched. This proves: (a) the dispatcher would resolve a block
  // right now, (b) its entry is exactly where rel points (rel is not stale and not off-by-one), and
  // (c) the target's feature_flags equal the running context's flags (no MSR/IR/DR divergence across
  // the link). Equivalent emit-time invariants are also asserted in WriteLinkBlock.
  if constexpr (instrumented)
  {
    if (s_block_linking_validate && s_validate_instance) [[unlikely]]
      ValidateLinkTarget(ppc_state, callback_site, rel);
  }

  // (6) Per-hop guard, formerly ExecuteOneBlock's (it no longer sees a followed link). The hop cap
  // bounds how long a chain of links can run before Run()'s loop re-checks the CPU state and the
  // slice: 256 short blocks is tens of microseconds, so a stop/pause request is still seen promptly
  // and the separate per-hop read of the CPU state is not needed. Returning 0 sends us to the
  // dispatcher, which resolves the same target from pc; downcount is untouched, so
  // interrupt/decrementer cadence is unchanged.
  if (++s_linked_hops >= CIR_MAX_LINKED_HOPS) [[unlikely]]
    return 0;

  // (7) Follow. The successor's first record is normally chain-capable: enter it with a tail call.
  // s_chain_base still names the head record ExecuteOneBlock entered, and the distance a chain
  // finally returns is measured from it, so a chain may span any number of linked blocks.
  const u8* const target = callback_site + rel;
  std::uintptr_t slot;
  std::memcpy(&slot, target, sizeof(slot));
  if constexpr (tail)
  {
    if ((slot & CHAIN_TAG) != 0) [[likely]]
    {
      CI_MUSTTAIL return reinterpret_cast<AnyCallback>(slot - CHAIN_TAG)(
          ppc_state, target + sizeof(AnyCallback));
    }
  }
  return static_cast<s32>(target - s_chain_base);
}

CachedInterpreter::AnyCallback CachedInterpreter::GetLinkBlockCallback(int edge, bool tail,
                                                                       bool instrumented,
                                                                       int terminal)
{
#define CI_LINK_FORM(EDGE, TERMINAL)                                                               \
  (instrumented ? (tail ? AnyCallback{LinkBlock<true, EDGE, true, TERMINAL>} :                     \
                          AnyCallback{LinkBlock<true, EDGE, false, TERMINAL>}) :                   \
                  (tail ? AnyCallback{LinkBlock<false, EDGE, true, TERMINAL>} :                    \
                          AnyCallback{LinkBlock<false, EDGE, false, TERMINAL>}))
  if (edge == 0 && terminal == 0)
    return CI_LINK_FORM(0, 0);
  if (edge == 1 && terminal == 0)
    return CI_LINK_FORM(1, 0);
  if (edge == 1 && terminal == 2)
    return CI_LINK_FORM(1, 2);
  if (edge == 1 && terminal == 3)
    return CI_LINK_FORM(1, 3);
  if (edge == 2 && terminal == 0)
    return CI_LINK_FORM(2, 0);
  if (edge == 2 && terminal == 1)
    return CI_LINK_FORM(2, 1);
#undef CI_LINK_FORM
  return nullptr;
}

bool CachedInterpreter::ExitIsLinkBlock(u32 link_target, bool dyn_linkable) const
{
  const bool link_ok = s_block_linking && !IsProfilingEnabled() && !IsDebuggingEnabled();
  return link_ok && (link_target != 0xFFFFFFFF || (s_dyn_linking && dyn_linkable));
}

void CachedInterpreter::ValidateLinkTarget(const PowerPC::PowerPCState& ppc_state,
                                           const u8* callback_site, s32 rel)
{
  JitBlock* expected = s_validate_instance->m_block_cache.GetBlockFromStartAddress(
      ppc_state.pc, ppc_state.feature_flags);
  ASSERT_MSG(DYNA_REC, expected != nullptr,
             "CIR link: dispatcher would NOT have resolved a block at pc {:#010x}", ppc_state.pc);
  if (expected)
  {
    ASSERT_MSG(DYNA_REC, expected->normalEntry == callback_site + rel,
               "CIR link: stale/wrong rel at pc {:#010x} (rel={}, target entry {} != {})",
               ppc_state.pc, rel, fmt::ptr(expected->normalEntry), fmt::ptr(callback_site + rel));
    ASSERT_MSG(DYNA_REC, expected->feature_flags == ppc_state.feature_flags,
               "CIR link: feature_flags divergence at pc {:#010x} (block {:#x} vs ctx {:#x})",
               ppc_state.pc, static_cast<u32>(expected->feature_flags),
               static_cast<u32>(ppc_state.feature_flags));
  }
}

void CachedInterpreter::BumpDynLinkGeneration()
{
  ++s_dyn_generation;
  s_dyn_fill_slot = nullptr;
}

s32 CachedInterpreter::LinkBlock(std::ostream& stream, const void* payload)
{
  const auto& operands = *static_cast<const LinkBlockOperands*>(payload);
  fmt::print(stream, "LinkBlock(downcount={}, expected_pc={:#010x}, rel={})\n", operands.downcount,
             operands.expected_pc, operands.rel);
  return sizeof(AnyCallback) + sizeof(operands);
}

void CachedInterpreter::PatchLinkBlockRel(u8* exit_ptrs, s32 rel)
{
  // The trampoline is laid out as [AnyCallback][LinkBlockOperands]; rel is the last field of the
  // operands. We mutate ONLY rel — never the callback pointer or the other (immutable) operands — so
  // a concurrent reader on the CPU thread either sees the old or the new rel, both of which are
  // self-consistent (LinkBlock re-validates downcount + npc regardless). On this single-CPU-thread
  // core the patch happens during codegen (Jit), with the CPU thread not executing this block.
  auto* operands = reinterpret_cast<LinkBlockOperands*>(exit_ptrs + sizeof(AnyCallback));
  operands->rel = rel;
}

// iCube 2026-09-17: conditional branch terminal. Chibi-Robo (core 5, Time Profiler) spent 8.2 % of the
// emulation thread inside Interpreter::bcx reached through the generic Interpret<true> record's
// indirect call. Same math as Interpreter::bcx (CTR decrement per BO, counter/condition tests, LK,
// AA/relative target) with the branch-watch hooks omitted — only emitted when debugging is off, so
// branch watch can never be recording. Payload and return are identical to Interpret<true>.
template <bool chain>
s32 CachedInterpreter::InterpretBcx(PowerPC::PowerPCState& ppc_state, const void* payload)
{
  const auto& operands = *static_cast<const InterpretOperands*>(payload);
  const UGeckoInstruction inst = operands.inst;
  ppc_state.pc = operands.current_pc;
  ppc_state.npc = operands.current_pc + 4;
  if ((inst.BO & BO_DONT_DECREMENT_FLAG) == 0)
    CTR(ppc_state)--;
  const bool true_false = ((inst.BO >> 3) & 1) != 0;
  const bool only_counter_check = ((inst.BO >> 4) & 1) != 0;
  const bool only_condition_check = ((inst.BO >> 2) & 1) != 0;
  const u32 ctr_check = ((CTR(ppc_state) != 0) ^ (inst.BO >> 1)) & 1;
  const bool counter = only_condition_check || ctr_check != 0;
  const bool condition = only_counter_check || (ppc_state.cr.GetBit(inst.BI) == u32(true_false));
  if (counter && condition)
  {
    if (inst.LK)
      LR(ppc_state) = ppc_state.pc + 4;
    u32 destination_addr = static_cast<u32>(static_cast<s32>(static_cast<s16>(inst.BD << 2)));
    if (!inst.AA)
      destination_addr += ppc_state.pc;
    ppc_state.npc = destination_addr;
  }
  CI_CHAIN_EXIT(chain, payload, sizeof(InterpretOperands));
}

s32 CachedInterpreter::InterpretBcx(std::ostream& stream, const void* payload)
{
  const auto& operands = *static_cast<const InterpretOperands*>(payload);
  stream << "InterpretBcx(pc=0x" << std::hex << operands.current_pc << ", inst=0x"
         << operands.inst.hex << std::dec << ")\n";
  return sizeof(AnyCallback) + sizeof(operands);
}

// iCube 2026-09-17: unconditional branch terminal (bx). Same as Interpreter::bx minus branch watch;
// Interpreter::m_end_block is the plain interpreter's loop flag and is never read by this tier.
template <bool chain>
s32 CachedInterpreter::InterpretBx(PowerPC::PowerPCState& ppc_state, const void* payload)
{
  const auto& operands = *static_cast<const InterpretOperands*>(payload);
  const UGeckoInstruction inst = operands.inst;
  ppc_state.pc = operands.current_pc;
  ppc_state.npc = operands.current_pc + 4;
  if (inst.LK)
    LR(ppc_state) = ppc_state.pc + 4;
  // LI is 24 bits; (LI << 2) sign-extended from 26 bits.
  u32 destination_addr = static_cast<u32>(static_cast<s32>(inst.LI << 8) >> 6);
  if (!inst.AA)
    destination_addr += ppc_state.pc;
  ppc_state.npc = destination_addr;
  CI_CHAIN_EXIT(chain, payload, sizeof(InterpretOperands));
}

s32 CachedInterpreter::InterpretBx(std::ostream& stream, const void* payload)
{
  const auto& operands = *static_cast<const InterpretOperands*>(payload);
  stream << "InterpretBx(pc=0x" << std::hex << operands.current_pc << ", inst=0x" << operands.inst.hex
         << std::dec << ")\n";
  return sizeof(AnyCallback) + sizeof(operands);
}

// iCube 2026-09-17: branch-to-link-register terminal (bclr/bclrl). Same as Interpreter::bclrx minus
// branch watch: XL-form BO_2/BI_2/LK_3 fields, CTR decrement per BO, counter/condition tests.
template <bool chain>
s32 CachedInterpreter::InterpretBclr(PowerPC::PowerPCState& ppc_state, const void* payload)
{
  const auto& operands = *static_cast<const InterpretOperands*>(payload);
  const UGeckoInstruction inst = operands.inst;
  ppc_state.pc = operands.current_pc;
  ppc_state.npc = operands.current_pc + 4;
  if ((inst.BO_2 & BO_DONT_DECREMENT_FLAG) == 0)
    CTR(ppc_state)--;
  const u32 counter = ((inst.BO_2 >> 2) | ((CTR(ppc_state) != 0) ^ (inst.BO_2 >> 1))) & 1;
  const u32 condition =
      ((inst.BO_2 >> 4) | (ppc_state.cr.GetBit(inst.BI_2) == ((inst.BO_2 >> 3) & 1))) & 1;
  if ((counter & condition) != 0)
  {
    const u32 destination_addr = LR(ppc_state) & (~3);
    ppc_state.npc = destination_addr;
    if (inst.LK_3)
      LR(ppc_state) = ppc_state.pc + 4;
  }
  CI_CHAIN_EXIT(chain, payload, sizeof(InterpretOperands));
}

// iCube 2026-09-17: bcctr terminal (bctr/bctrl: virtual calls, switch tables). Same math as
// Interpreter::bcctrx minus the branch-watch hooks; only emitted when debugging is off. bcctr with
// the decrement-CTR BO form is architecturally invalid and the generic handler only asserts on it,
// so no CTR update here either.
template <bool chain>
s32 CachedInterpreter::InterpretBcctr(PowerPC::PowerPCState& ppc_state, const void* payload)
{
  const auto& operands = *static_cast<const InterpretOperands*>(payload);
  const UGeckoInstruction inst = operands.inst;
  ppc_state.pc = operands.current_pc;
  ppc_state.npc = operands.current_pc + 4;
  const u32 condition =
      ((inst.BO_2 >> 4) | (ppc_state.cr.GetBit(inst.BI_2) == ((inst.BO_2 >> 3) & 1))) & 1;
  if (condition != 0)
  {
    ppc_state.npc = CTR(ppc_state) & (~3);
    if (inst.LK_3)
      LR(ppc_state) = ppc_state.pc + 4;
  }
  CI_CHAIN_EXIT(chain, payload, sizeof(InterpretOperands));
}

s32 CachedInterpreter::InterpretBcctr(std::ostream& stream, const void* payload)
{
  const auto& operands = *static_cast<const InterpretOperands*>(payload);
  stream << "InterpretBcctr(pc=0x" << std::hex << operands.current_pc << ", inst=0x"
         << operands.inst.hex << std::dec << ")\n";
  return sizeof(AnyCallback) + sizeof(operands);
}

s32 CachedInterpreter::InterpretBclr(std::ostream& stream, const void* payload)
{
  const auto& operands = *static_cast<const InterpretOperands*>(payload);
  stream << "InterpretBclr(pc=0x" << std::hex << operands.current_pc << ", inst=0x"
         << operands.inst.hex << std::dec << ")\n";
  return sizeof(AnyCallback) + sizeof(operands);
}

template <bool write_pc>
s32 CachedInterpreter::Interpret(PowerPC::PowerPCState& ppc_state,
                                 const InterpretOperands& operands)
{
  if constexpr (write_pc)
  {
    ppc_state.pc = operands.current_pc;
    ppc_state.npc = operands.current_pc + 4;
  }
  operands.func(operands.interpreter, operands.inst);
  return sizeof(AnyCallback) + sizeof(operands);
}

// True if the op-id is a Tier-3 load/store (vs a Tier-1 ALU op). LS ops are NOT safe to double-run
// (a store would double-write memory, a load could double-read MMIO), so the validate path uses
// single-run validation for them. Generated from CIR_SPECIALIZED_LS_OPS (integer), CIR_SPECIALIZED_FP_LS_OPS
// (FP), AND CIR_SPECIALIZED_PSQ_OPS (paired-single quantized) so it can't drift — CRITICAL: the FP-LS and
// psq ops MUST be here so they take the single-run validate path (psq_st double-writes memory, psq_l could
// double-read MMIO, exactly like the integer LS), and are NEVER routed to the double-run ALU path.
static bool IsLoadStoreSpecOp(CirSpecOp id)
{
  switch (id)
  {
#define CIR_LS_CASE(name)                                                                          \
  case CirSpecOp::name:                                                                            \
    return true;
    CIR_SPECIALIZED_LS_OPS(CIR_LS_CASE)
    CIR_SPECIALIZED_FP_LS_OPS(CIR_LS_CASE)
    CIR_SPECIALIZED_PSQ_OPS(CIR_LS_CASE)
#undef CIR_LS_CASE
  default:
    return false;
  }
}

// iCube: specialized dispatch callback. Two instantiations (write_pc false/true). On the fast path
// this is NOT called indirectly — ExecuteOneBlock recognizes the marker and inlines the same
// CIR_SPEC_SWITCH jump-table. This body exists as a correct STANDALONE callback (identical switch),
// so it is safe if ever reached through the generic indirect tail, and as the value the dispatch
// compares against. The ONLY behavioral difference from Interpret<write_pc> is that the per-op
// handler is invoked by its compile-time-constant pointer (direct/inlinable) via the switch instead
// of operands.func (indirect). write_pc pc/npc writes and the return distance are reproduced exactly.
template <bool write_pc>
s32 CachedInterpreter::InterpretSpecialized(PowerPC::PowerPCState& ppc_state,
                                            const SpecializedInterpretOperands& operands)
{
  const auto id = static_cast<CirSpecOp>(operands.op_id);
  const s32 specialized_distance = sizeof(AnyCallback) + sizeof(operands);

  if (s_specialized_ops_validate) [[unlikely]]
  {
    // Two validate regimes, keyed on the op category (the X-macro is still the single source of
    // truth — IsLoadStoreSpecOp is generated from CIR_SPECIALIZED_LS_OPS).
    if (IsLoadStoreSpecOp(id))
    {
      // SINGLE-RUN validation. A second/reference run is UNSAFE for load/stores: a store would
      // double-write memory and a load could double-read MMIO. Handler math is identical by
      // construction (the switch calls the SAME Interpreter::name GetInterpreterOp returned, and the
      // generic path also routes these through plain Interpret since memcheck is off), so there is
      // nothing to diff — we validate only the BOOKKEEPING contract: pc/npc behavior and the return
      // distance. write_pc is always false for these (D-form, canEndBlock == false), so pc/npc must
      // be UNCHANGED by the dispatch. We snapshot pc/npc AND Exceptions before the single live run
      // and assert pc/npc are untouched afterward; Exceptions is captured so a DSI raised inside the
      // MMU access is observed but explicitly NOT required to be clear (deferred to the block
      // boundary exactly as the generic path leaves it).
      // NOTE: write_pc is always false for these at emit time (D-form, canEndBlock == false). Both
      // if constexpr branches are kept for completeness/robustness, but only the !write_pc path runs.
      // saved_pc/saved_npc are read only in the !write_pc instantiation's assert; tag maybe_unused so
      // the write_pc==true instantiation (where the else-branch uses operands.current_pc) is clean.
      [[maybe_unused]] const u32 saved_pc = ppc_state.pc;
      [[maybe_unused]] const u32 saved_npc = ppc_state.npc;
      const u32 saved_exceptions = ppc_state.Exceptions;

      if constexpr (write_pc)
      {
        ppc_state.pc = operands.current_pc;
        ppc_state.npc = operands.current_pc + 4;
      }
      CIR_SPEC_SWITCH(id, operands);

      if constexpr (!write_pc)
      {
        ASSERT_MSG(DYNA_REC, ppc_state.pc == saved_pc && ppc_state.npc == saved_npc,
                   "CIR specialized LS op unexpectedly wrote pc/npc at pc {:#x} (pc {:#x}->{:#x}, "
                   "npc {:#x}->{:#x})",
                   operands.current_pc, saved_pc, ppc_state.pc, saved_npc, ppc_state.npc);
      }
      else
      {
        ASSERT_MSG(DYNA_REC,
                   ppc_state.pc == operands.current_pc && ppc_state.npc == operands.current_pc + 4,
                   "CIR specialized LS op pc/npc contract violated at pc {:#x}",
                   operands.current_pc);
      }
      // Exceptions is part of the validated state set: assert the dispatch only ever ADDS bits
      // (never clears a pending exception), matching the generic trampoline which never touches it.
      ASSERT_MSG(DYNA_REC, (ppc_state.Exceptions & saved_exceptions) == saved_exceptions,
                 "CIR specialized LS op cleared a pending exception at pc {:#x} ({:#x}->{:#x})",
                 operands.current_pc, saved_exceptions, ppc_state.Exceptions);
      return specialized_distance;
    }

    // DOUBLE-RUN validation for Tier-1 ALU ops (safe: side effects confined to the register file).
    // Run the generic Interpret<write_pc> on the live state, snapshot the result, restore, run the
    // specialized switch, and assert architectural state + return distance match. gpr/cr.fields are
    // C arrays; snapshot via std::array copies so we can compare with ==.
    std::array<u32, 32> saved_gpr;
    std::array<u64, 8> saved_cr;
    std::copy(std::begin(ppc_state.gpr), std::end(ppc_state.gpr), saved_gpr.begin());
    std::copy(std::begin(ppc_state.cr.fields), std::end(ppc_state.cr.fields), saved_cr.begin());
    // XER lives in the split fields xer_ca / xer_so_ov, NOT spr[SPR_XER] (only reconstructed on
    // mfspr). Watch the live fields so this is correct for ops that affect carry/overflow.
    const u8 saved_xer_ca = ppc_state.xer_ca;
    const u8 saved_xer_so_ov = ppc_state.xer_so_ov;
    const u32 saved_pc = ppc_state.pc;
    const u32 saved_npc = ppc_state.npc;
    // Snapshot Exceptions too so a stray bit from the reference run can neither leak into the
    // specialized run nor falsify the diff (ALU ops should never touch it, which the compare proves).
    const u32 saved_exceptions = ppc_state.Exceptions;

    // Generic reference run on the live state (exactly what the unspecialized block would have done,
    // using the same operands.func the emission site captured into the InterpretOperands prefix).
    const InterpretOperands& generic_operands = operands;
    const s32 generic_distance = Interpret<write_pc>(ppc_state, generic_operands);

    std::array<u32, 32> generic_gpr;
    std::array<u64, 8> generic_cr;
    std::copy(std::begin(ppc_state.gpr), std::end(ppc_state.gpr), generic_gpr.begin());
    std::copy(std::begin(ppc_state.cr.fields), std::end(ppc_state.cr.fields), generic_cr.begin());
    const u8 generic_xer_ca = ppc_state.xer_ca;
    const u8 generic_xer_so_ov = ppc_state.xer_so_ov;
    const u32 generic_pc = ppc_state.pc;
    const u32 generic_npc = ppc_state.npc;
    const u32 generic_exceptions = ppc_state.Exceptions;

    // Restore (including Exceptions) and run the specialized switch.
    std::copy(saved_gpr.begin(), saved_gpr.end(), std::begin(ppc_state.gpr));
    std::copy(saved_cr.begin(), saved_cr.end(), std::begin(ppc_state.cr.fields));
    ppc_state.xer_ca = saved_xer_ca;
    ppc_state.xer_so_ov = saved_xer_so_ov;
    ppc_state.pc = saved_pc;
    ppc_state.npc = saved_npc;
    ppc_state.Exceptions = saved_exceptions;

    if constexpr (write_pc)
    {
      ppc_state.pc = operands.current_pc;
      ppc_state.npc = operands.current_pc + 4;
    }
    CIR_SPEC_SWITCH(id, operands);

    std::array<u32, 32> spec_gpr;
    std::array<u64, 8> spec_cr;
    std::copy(std::begin(ppc_state.gpr), std::end(ppc_state.gpr), spec_gpr.begin());
    std::copy(std::begin(ppc_state.cr.fields), std::end(ppc_state.cr.fields), spec_cr.begin());

    // Distance is checked against its own analytic constant (NOT generic_distance): the specialized
    // payload is SpecializedInterpretOperands (larger than the generic InterpretOperands), so the two
    // distances legitimately differ — equating them would spuriously fire. Architectural-state
    // compares below are layout-independent and ARE compared against the generic run.
    ASSERT_MSG(DYNA_REC,
               specialized_distance ==
                   static_cast<s32>(sizeof(AnyCallback) + sizeof(SpecializedInterpretOperands)),
               "CIR specialized op return distance constant mismatch: {}", specialized_distance);
    // The generic distance is checked against ITS OWN base-payload constant — the two distances
    // legitimately differ (SpecializedInterpretOperands is larger than InterpretOperands), which is
    // exactly why specialized_distance is NOT compared to generic_distance. This also consumes
    // generic_distance (the reference run's return) so it is not a set-but-unused value.
    ASSERT_MSG(DYNA_REC,
               generic_distance ==
                   static_cast<s32>(sizeof(AnyCallback) + sizeof(InterpretOperands)),
               "CIR generic op return distance constant mismatch: {}", generic_distance);
    ASSERT_MSG(DYNA_REC, spec_gpr == generic_gpr, "CIR specialized op GPR mismatch at pc {:#x}",
               operands.current_pc);
    ASSERT_MSG(DYNA_REC, spec_cr == generic_cr, "CIR specialized op CR mismatch at pc {:#x}",
               operands.current_pc);
    ASSERT_MSG(DYNA_REC,
               ppc_state.xer_ca == generic_xer_ca && ppc_state.xer_so_ov == generic_xer_so_ov,
               "CIR specialized op XER mismatch at pc {:#x}", operands.current_pc);
    ASSERT_MSG(DYNA_REC, ppc_state.pc == generic_pc && ppc_state.npc == generic_npc,
               "CIR specialized op PC/NPC mismatch at pc {:#x}", operands.current_pc);
    ASSERT_MSG(DYNA_REC, ppc_state.Exceptions == generic_exceptions,
               "CIR specialized op Exceptions mismatch at pc {:#x} ({:#x} vs generic {:#x})",
               operands.current_pc, ppc_state.Exceptions, generic_exceptions);
    return specialized_distance;
  }

  if constexpr (write_pc)
  {
    ppc_state.pc = operands.current_pc;
    ppc_state.npc = operands.current_pc + 4;
  }
  CIR_SPEC_SWITCH(id, operands);
  return specialized_distance;
}

// iCube: direct records. See the declaration. The list is every op the specialized switch covered
// plus the common non-terminal leftovers (CR logic, mfcr/mtcrf, cache hints, ...); anything else keeps
// the generic InterpretChained record and its indirect call.
#define CIR_DIRECT_EXTRA_OPS(X)                                                                    \
  X(mfcr) X(mtcrf) X(mcrf) X(mcrxr) X(crand) X(crandc) X(creqv) X(crnand) X(crnor) X(cror)         \
  X(crorc) X(crxor) X(mftb) X(mfsr) X(mfsrin) X(dcbt) X(dcbtst) X(dcbf) X(dcbst) X(dcbi) X(icbi)   \
  X(eieio) X(sync)
#define CIR_DIRECT_OP_LIST(X)                                                                      \
  CIR_SPECIALIZED_OP_LIST(X)                                                                       \
  CIR_DIRECT_EXTRA_OPS(X)

template <void (*Handler)(Interpreter&, UGeckoInstruction), bool chain>
s32 CachedInterpreter::InterpretDirect(PowerPC::PowerPCState& ppc_state, const void* payload)
{
  const auto& operands = *static_cast<const InterpretOperands*>(payload);
  Handler(operands.interpreter, operands.inst);
  CI_CHAIN_EXIT(chain, payload, sizeof(InterpretOperands));
}

CachedInterpreter::AnyCallback
CachedInterpreter::GetInterpretDirectCallback(void (*func)(Interpreter&, UGeckoInstruction),
                                              bool chain)
{
#define CIR_DIRECT_PICK(name)                                                                      \
  if (func == &Interpreter::name)                                                                  \
    return chain ? AnyCallback{InterpretDirect<&Interpreter::name, true>} :                        \
                   AnyCallback{InterpretDirect<&Interpreter::name, false>};
  CIR_DIRECT_OP_LIST(CIR_DIRECT_PICK)
#undef CIR_DIRECT_PICK
  return nullptr;
}

std::vector<CachedInterpreter::AnyCallback> CachedInterpreter::GetInterpretDirectCallbacks()
{
  std::vector<AnyCallback> callbacks;
#define CIR_DIRECT_BOTH(name)                                                                      \
  callbacks.push_back(AnyCallback{InterpretDirect<&Interpreter::name, false>});                    \
  callbacks.push_back(AnyCallback{InterpretDirect<&Interpreter::name, true>});
  CIR_DIRECT_OP_LIST(CIR_DIRECT_BOTH)
#undef CIR_DIRECT_BOTH
#define CIR_NOFPRF_BOTH(name)                                                                      \
  callbacks.push_back(GetInterpretDirectNoFPRFCallback(&Interpreter::name, false));                \
  callbacks.push_back(GetInterpretDirectNoFPRFCallback(&Interpreter::name, true));
  CIR_SPECIALIZED_FP_ARITH_OPS(CIR_NOFPRF_BOTH)
  CIR_SPECIALIZED_PS_ARITH_OPS(CIR_NOFPRF_BOTH)
#undef CIR_NOFPRF_BOTH
  return callbacks;
}

template <bool write_pc>
s32 CachedInterpreter::InterpretAndCheckExceptions(
    PowerPC::PowerPCState& ppc_state, const InterpretAndCheckExceptionsOperands& operands)
{
  if constexpr (write_pc)
  {
    ppc_state.pc = operands.current_pc;
    ppc_state.npc = operands.current_pc + 4;
  }
  operands.func(operands.interpreter, operands.inst);

  if ((ppc_state.Exceptions & (EXCEPTION_DSI | EXCEPTION_PROGRAM)) != 0)
  {
    ppc_state.pc = operands.current_pc;
    ppc_state.downcount -= operands.downcount;
    operands.power_pc.CheckExceptions();
    return 0;
  }
  return sizeof(AnyCallback) + sizeof(operands);
}

// iCube: direct-pointer load/store handlers. See the declaration in CachedInterpreter.h for the contract.
// Every access the fast path serves is 1/2/4-byte aligned (or a whole 32-byte cache line), so it can
// never straddle a 128 KiB BAT page; the 8-byte and multi-word kinds check their span explicitly. FP
// kinds are bit-identical to Interpreter_LoadStore.cpp (lfs fills both halves with ConvertToDouble, lfd
// sets PS0 only, stfs stores ConvertToSingle(PS0), stfd/stfiwx store PS0 bits); FPU availability is the
// block-level CheckFPU's job, exactly as for the generic Interpret path these replace.
namespace
{
// Alignment the fast path requires of the effective address (mask of bits that must be clear).
constexpr u32 CI_AlignMask(CIMemKind kind)
{
  switch (kind)
  {
  case CIMemKind::LBZ:
  case CIMemKind::STB:
  case CIMemKind::DCBZ:
    return 0;
  case CIMemKind::LHZ:
  case CIMemKind::LHA:
  case CIMemKind::STH:
  case CIMemKind::LHBR:
  case CIMemKind::STHBR:
    return 0b1;
  default:
    return 0b11;
  }
}

// Byte and half stores are the ones a cache-inhibited BAT treats specially (MMU::WriteToHardware).
constexpr bool CI_IsSubWordStore(CIMemKind kind)
{
  return kind == CIMemKind::STB || kind == CIMemKind::STH || kind == CIMemKind::STHBR;
}

template <typename T>
inline T CI_ReadHost(const u8* p)
{
  T value;
  std::memcpy(&value, p, sizeof(T));
  return value;
}

template <typename T>
inline void CI_WriteHost(u8* p, T value)
{
  std::memcpy(p, &value, sizeof(T));
}
}  // namespace

namespace
{
// GX command streams are stores to the write-gather pipe: serve them without the generic handler's MMU
// walk. Returns false (nothing done) for anything that is not a plain, aligned, in-page pipe store.
// Callers only try this for non-update forms, which are the only ones that ever target the pipe.
template <CIMemKind kind>
inline bool CI_TryGatherPipeStore(PowerPC::PowerPCState& ppc_state, UGeckoInstruction inst, u32 ea)
{
  if constexpr (kind == CIMemKind::STW || kind == CIMemKind::STB || kind == CIMemKind::STH ||
                kind == CIMemKind::STFS || kind == CIMemKind::STFD)
  {
    constexpr u32 size = kind == CIMemKind::STB ? 1 :
                         kind == CIMemKind::STH ? 2 :
                         kind == CIMemKind::STFD ? 8 :
                                                   4;
    constexpr u32 gather_pipe_page_size = 0x1000;
    if ((ea & (gather_pipe_page_size - 1)) + size > gather_pipe_page_size ||
        (ea & CI_AlignMask(kind)) != 0 || !CI_IsGatherPipeWrite(ppc_state, ea))
    {
      return false;
    }
    // FastWriteN + FastCheckGatherPipe rather than WriteN: same append, same burst threshold, minus
    // WriteN's CompileExceptionCheck(FIFOWrite) probe, which only feeds a JIT-only recompile hint the
    // CachedInterpreter never reads (see the note in CI_SlowMem).
    if constexpr (kind == CIMemKind::STW)
      s_gpfifo->FastWrite32(ppc_state.gpr[inst.RS]);
    else if constexpr (kind == CIMemKind::STH)
      s_gpfifo->FastWrite16(static_cast<u16>(ppc_state.gpr[inst.RS]));
    else if constexpr (kind == CIMemKind::STB)
      s_gpfifo->FastWrite8(static_cast<u8>(ppc_state.gpr[inst.RS]));
    else if constexpr (kind == CIMemKind::STFS)
      s_gpfifo->FastWrite32(ConvertToSingle(ppc_state.ps[inst.FS].PS0AsU64()));
    else
      s_gpfifo->FastWrite64(ppc_state.ps[inst.FS].PS0AsU64());
    s_gpfifo->FastCheckGatherPipe();
    return true;
  }
  else
  {
    return false;
  }
}

// The same for the paired-single stores (psq_st / psq_stx): GX matrix and vertex data that games
// push through the pipe two floats at a time. Float store type only, with LSQE on; every other
// quantization type, a misaligned or page-straddling address, and anything that is not the pipe
// returns false and takes the generic handler. Callers only try this for the non-update forms.
inline bool CI_TryGatherPipePsqStore(PowerPC::PowerPCState& ppc_state, UGeckoInstruction inst,
                                     bool indexed, u32 ea)
{
  const bool single = (indexed ? inst.Wx : inst.W) != 0;
  const u32 size = single ? sizeof(u32) : 2 * sizeof(u32);
  constexpr u32 gather_pipe_page_size = 0x1000;
  if ((ea & (gather_pipe_page_size - 1)) + size > gather_pipe_page_size ||
      (ea & CI_AlignMask(CIMemKind::PSQST)) != 0 || HID2(ppc_state).LSQE == 0)
  {
    return false;
  }
  const UGQR gqr(ppc_state.spr[SPR_GQR0 + (indexed ? inst.Ix : inst.I)]);
  if (gqr.st_type != QUANTIZE_FLOAT || !CI_IsGatherPipeWrite(ppc_state, ea))
    return false;
  const auto& fs = ppc_state.ps[inst.RS];
  if (CI_GatherPipeAppendPsqFloat(ppc_state, fs.PS0AsU64(), fs.PS1AsU64(), single)) [[unlikely]]
    s_gpfifo->FastCheckGatherPipe();
  return true;
}
}  // namespace

// Everything the direct path declines. Takes only the record (so it can carry the chain on) and
// re-derives the effective address from the instruction word; this is the cold path.
template <CIMemKind kind, bool chain, bool checked>
[[gnu::noinline]] s32 CachedInterpreter::LoadStoreFastCold(PowerPC::PowerPCState& ppc_state,
                                                           const void* payload)
{
  using Record = std::conditional_t<checked, InterpretAndCheckExceptionsOperands, InterpretOperands>;
  const Record& operands = *static_cast<const Record*>(payload);
  if constexpr (kind == CIMemKind::STW || kind == CIMemKind::STB || kind == CIMemKind::STH ||
                kind == CIMemKind::STFS || kind == CIMemKind::STFD)
  {
    // Only the plain (non-update) forms ever target the gather pipe. rA != 0 (emitter).
    const UGeckoInstruction inst = operands.inst;
    const bool indexed = inst.OPCD == 31;
    const bool update = indexed ? ((inst.SUBOP10 >> 5) & 1) != 0 : (inst.OPCD & 1) != 0;
    const u32 ea = ppc_state.gpr[inst.RA] +
                   (indexed ? ppc_state.gpr[inst.RB] : static_cast<u32>(s32{inst.SIMM_16}));
    if (!update && CI_TryGatherPipeStore<kind>(ppc_state, inst, ea))
      CI_CHAIN_EXIT(chain, payload, sizeof(Record));
  }
  else if constexpr (kind == CIMemKind::PSQST)
  {
    // psq_st (60) / psq_stx (primary 4): the pipe has no host page, so these always land here.
    // The update forms (61, and psq_stux = sub-opcode 39 against psq_stx = 7) never target it.
    const UGeckoInstruction inst = operands.inst;
    const bool indexed = inst.OPCD == 4;
    const bool update = indexed ? (inst.SUBOP6 & 0x20) != 0 : (inst.OPCD & 1) != 0;
    const u32 ea = ppc_state.gpr[inst.RA] +
                   (indexed ? ppc_state.gpr[inst.RB] : static_cast<u32>(s32{inst.SIMM_12}));
    if (!update && CI_TryGatherPipePsqStore(ppc_state, inst, indexed, ea))
      CI_CHAIN_EXIT(chain, payload, sizeof(Record));
  }
  // The exact generic interpreter handler captured at emit time: DSI/alignment/MMIO semantics are
  // those of the generic path.
  operands.func(operands.interpreter, operands.inst);
  if constexpr (checked)
  {
    // InterpretAndCheckExceptions<false>: deliver the exception and end the block (a chain member
    // returning 0 ends the chain and the block, see ExecuteOneBlock).
    if ((ppc_state.Exceptions & (EXCEPTION_DSI | EXCEPTION_PROGRAM)) != 0)
    {
      ppc_state.pc = operands.current_pc;
      ppc_state.downcount -= operands.downcount;
      operands.power_pc.CheckExceptions();
      return 0;
    }
  }
  CI_CHAIN_EXIT(chain, payload, sizeof(Record));
}

template <CIMemKind kind, bool indexed, bool update, bool chain, bool checked, bool psq_address>
s32 CachedInterpreter::LoadStoreFast(PowerPC::PowerPCState& ppc_state, const void* payload)
{
  if constexpr (psq_address)
  {
    static_assert(kind == CIMemKind::PSQL && !indexed && !update && !checked);
    static_assert(sizeof(PsqAddressOperands) == 8 + sizeof(InterpretOperands));
    const auto& pair = *static_cast<const PsqAddressOperands*>(payload);
    ppc_state.gpr[pair.load.inst.RA] = ppc_state.gpr[pair.base] + pair.displacement;
    payload = &pair.load;
  }
  using Record = std::conditional_t<checked, InterpretAndCheckExceptionsOperands, InterpretOperands>;
  const UGeckoInstruction inst = static_cast<const InterpretOperands*>(payload)->inst;

  // rA != 0 is guaranteed by the emitter (rA == 0 forms stay on the generic handler), except for dcbz,
  // whose usual spelling is `dcbz 0, rB`.
  constexpr bool is_psq = kind == CIMemKind::PSQL || kind == CIMemKind::PSQST;
  u32 ea = indexed ? ppc_state.gpr[inst.RB] :
                     static_cast<u32>(is_psq ? s32{inst.SIMM_12} : s32{inst.SIMM_16});
  if constexpr (kind == CIMemKind::DCBZ)
    ea += inst.RA != 0 ? ppc_state.gpr[inst.RA] : 0;
  else
    ea += ppc_state.gpr[inst.RA];
  u8* const page = CI_PagePtr(ppc_state, ea);
  if (page == nullptr || (ea & CI_AlignMask(kind)) != 0) [[unlikely]]
  {
    CI_MUSTTAIL return LoadStoreFastCold<kind, chain, checked>(ppc_state, payload);
  }
  const u32 offset = ea & CI_PAGE_OFFSET_MASK;
  u8* const host = page + offset;

  if constexpr (CI_IsSubWordStore(kind))
  {
    if (CI_IsWriteInhibitedPage(ppc_state, ea)) [[unlikely]]
      CI_MUSTTAIL return LoadStoreFastCold<kind, chain, checked>(ppc_state, payload);
  }

  switch (kind)
  {
  case CIMemKind::LWZ:
    ppc_state.gpr[inst.RD] = Common::swap32(CI_ReadHost<u32>(host));
    break;
  case CIMemKind::LBZ:
    ppc_state.gpr[inst.RD] = *host;
    break;
  case CIMemKind::LHZ:
    ppc_state.gpr[inst.RD] = Common::swap16(CI_ReadHost<u16>(host));
    break;
  case CIMemKind::LHA:
    ppc_state.gpr[inst.RD] =
        static_cast<u32>(s32{static_cast<s16>(Common::swap16(CI_ReadHost<u16>(host)))});
    break;
  case CIMemKind::LWBR:
    ppc_state.gpr[inst.RD] = CI_ReadHost<u32>(host);
    break;
  case CIMemKind::LHBR:
    ppc_state.gpr[inst.RD] = CI_ReadHost<u16>(host);
    break;
  case CIMemKind::STW:
    CI_WriteHost<u32>(host, Common::swap32(ppc_state.gpr[inst.RS]));
    break;
  case CIMemKind::STB:
    *host = static_cast<u8>(ppc_state.gpr[inst.RS]);
    break;
  case CIMemKind::STH:
    CI_WriteHost<u16>(host, Common::swap16(static_cast<u16>(ppc_state.gpr[inst.RS])));
    break;
  case CIMemKind::STWBR:
    CI_WriteHost<u32>(host, ppc_state.gpr[inst.RS]);
    break;
  case CIMemKind::STHBR:
    CI_WriteHost<u16>(host, static_cast<u16>(ppc_state.gpr[inst.RS]));
    break;
  case CIMemKind::LFS:
    ppc_state.ps[inst.FD].Fill(ConvertToDouble(Common::swap32(CI_ReadHost<u32>(host))));
    break;
  case CIMemKind::STFS:
    CI_WriteHost<u32>(host, Common::swap32(ConvertToSingle(ppc_state.ps[inst.FS].PS0AsU64())));
    break;
  case CIMemKind::STFIW:
    CI_WriteHost<u32>(host, Common::swap32(static_cast<u32>(ppc_state.ps[inst.FS].PS0AsU64())));
    break;
  case CIMemKind::LFD:
  case CIMemKind::STFD:
    // The second word may sit on the next BAT page, which need not be host-contiguous.
    if (offset > PowerPC::BAT_PAGE_SIZE - sizeof(u64)) [[unlikely]]
      CI_MUSTTAIL return LoadStoreFastCold<kind, chain, checked>(ppc_state, payload);
    if constexpr (kind == CIMemKind::LFD)
      ppc_state.ps[inst.FD].SetPS0(Common::swap64(CI_ReadHost<u64>(host)));
    else
      CI_WriteHost<u64>(host, Common::swap64(ppc_state.ps[inst.FS].PS0AsU64()));
    break;
  case CIMemKind::LMW:
  case CIMemKind::STMW:
  {
    // inst.RD and inst.RS are the same field: the first register of the run r..r31.
    const u32 first = inst.RD;
    const u32 bytes = (32 - first) * sizeof(u32);
    if (offset + bytes > PowerPC::BAT_PAGE_SIZE || ppc_state.msr.LE) [[unlikely]]
      CI_MUSTTAIL return LoadStoreFastCold<kind, chain, checked>(ppc_state, payload);
    PowerPC::TransferRegisters<kind == CIMemKind::LMW>(&ppc_state.gpr[first], host, 32 - first,
                                                       s_register_bursts);
    break;
  }
  case CIMemKind::PSQL:
  case CIMemKind::PSQST:
  {
    // Use the live GQR. Integer pairs occupy at most one aligned word.
    const bool single = (indexed ? inst.Wx : inst.W) != 0;
    const UGQR gqr(ppc_state.spr[SPR_GQR0 + (indexed ? inst.Ix : inst.I)]);
    EQuantizeType type;
    if constexpr (kind == CIMemKind::PSQL)
      type = gqr.ld_type;
    else
      type = gqr.st_type;
    if constexpr (kind == CIMemKind::PSQL && !indexed && !update && !checked)
    {
      if (type != QUANTIZE_FLOAT && s_quantized_loads && HID2(ppc_state).LSQE &&
          !ppc_state.msr.LE && !(ppc_state.Exceptions & EXCEPTION_DSI))
      {
        double ps0, ps1;
        if (PowerPC::TryLoadQuantized(host, type, gqr.ld_scale, single, ps0, ps1))
        {
          ppc_state.ps[inst.RD].SetBoth(std::bit_cast<u64>(ps0), std::bit_cast<u64>(ps1));
          break;
        }
      }
    }
    if constexpr (kind == CIMemKind::PSQST && !indexed && !update && !checked)
    {
      if (type != QUANTIZE_FLOAT && s_quantized_stores && HID2(ppc_state).LSQE && !ppc_state.msr.LE &&
          !CI_IsWriteInhibitedPage(ppc_state, ea))
      {
        const auto& ps = ppc_state.ps[inst.RS];
        if (PowerPC::TryStoreQuantized(host, type, gqr.st_scale, single,
                                       std::bit_cast<double>(ps.PS0AsU64()),
                                       std::bit_cast<double>(ps.PS1AsU64())))
          break;
      }
    }
    if (HID2(ppc_state).LSQE == 0 || type != QUANTIZE_FLOAT ||
        (!single && offset > PowerPC::BAT_PAGE_SIZE - 2 * sizeof(u32))) [[unlikely]]
    {
      CI_MUSTTAIL return LoadStoreFastCold<kind, chain, checked>(ppc_state, payload);
    }
    if constexpr (kind == CIMemKind::PSQL)
    {
      // The u64 SetBoth overload is inline; the double one is an out-of-line call (a stack frame in
      // an otherwise leaf handler), and the bits are what we have anyway.
      const u64 ps0 = ConvertToDouble(Common::swap32(CI_ReadHost<u32>(host)));
      const u64 ps1 = single ? std::bit_cast<u64>(1.0) :
                               ConvertToDouble(Common::swap32(CI_ReadHost<u32>(host + sizeof(u32))));
      ppc_state.ps[inst.RD].SetBoth(ps0, ps1);
    }
    else
    {
      CI_WriteHost<u32>(host,
                        Common::swap32(ConvertToSingleFTZ(ppc_state.ps[inst.RS].PS0AsU64())));
      if (!single)
      {
        CI_WriteHost<u32>(host + sizeof(u32),
                          Common::swap32(ConvertToSingleFTZ(ppc_state.ps[inst.RS].PS1AsU64())));
      }
    }
    break;
  }
  case CIMemKind::DCBZ:
    // Interpreter::dcbz: alignment exception without HID0.DCE, and the low-MEM1 hack skips the clear.
    if (!HID0(ppc_state).DCE ||
        (s_low_dcbz_hack && ea >= 0x80000000 && ea < 0x80008000)) [[unlikely]]
    {
      CI_MUSTTAIL return LoadStoreFastCold<kind, chain, checked>(ppc_state, payload);
    }
    std::memset(page + (offset & ~u32{31}), 0, 32);
    break;
  }

  if constexpr (update)
    ppc_state.gpr[inst.RA] = ea;
  CI_CHAIN_EXIT(chain, payload, sizeof(Record));
}

// GNDE69 builds successive addresses with addi before psq_l. Fuse the dispatch, leaving
// the live GQR, alignment, page and cold-path decisions entirely with the existing load.
static bool CI_IsPsqAddressPair(UGeckoInstruction add, UGeckoInstruction load)
{
  return add.OPCD == 14 && add.RA != 0 && add.RD != 0 && load.OPCD == 56 &&
         load.RA == add.RD;
}

s32 CachedInterpreter::PsqAddressLoad(std::ostream& stream, const void* payload)
{
  const auto& pair = *static_cast<const PsqAddressOperands*>(payload);
  fmt::println(stream, "PsqAddressLoad(pc={:#010x}, base=r{}, offset={}, inst={:#010x})",
               pair.load.current_pc - 4, pair.base, static_cast<s32>(pair.displacement),
               pair.load.inst.hex);
  return sizeof(AnyCallback) + sizeof(pair);
}

s32 CachedInterpreter::LoadStoreFast(std::ostream& stream, const void* payload)
{
  const auto& operands = *static_cast<const InterpretOperands*>(payload);
  fmt::println(stream, "LoadStoreFast(pc={:#010x}, inst={:#010x})", operands.current_pc,
               operands.inst.hex);
  return sizeof(AnyCallback) + sizeof(operands);
}

s32 CachedInterpreter::LoadStoreFastChecked(std::ostream& stream, const void* payload)
{
  const auto& operands = *static_cast<const InterpretAndCheckExceptionsOperands*>(payload);
  fmt::println(stream, "LoadStoreFastChecked(pc={:#010x}, inst={:#010x}, downcount={})",
               operands.current_pc, operands.inst.hex, operands.downcount);
  return sizeof(AnyCallback) + sizeof(operands);
}

// Shared tail of BranchCond / CmpBranch: pick the successor record. Mid-block, taken falls into the
// exit records that follow and not-taken hops over them; as the last op it is a plain chain exit.
// Expects `taken`, `operands`, `payload`, and the template parameters mid_block / chain in scope.
#define CI_BRANCH_SUCCESSOR(OPERANDS)                                                              \
  do                                                                                               \
  {                                                                                                \
    if constexpr (mid_block)                                                                       \
    {                                                                                              \
      const u8* const ci_exits = static_cast<const u8*>(payload) + sizeof(OPERANDS);               \
      const u8* const ci_target = taken ? ci_exits : ci_exits + operands.skip;                     \
      std::uintptr_t ci_target_slot;                                                               \
      std::memcpy(&ci_target_slot, ci_target, sizeof(ci_target_slot));                             \
      if (s_chain_links && (ci_target_slot & CHAIN_TAG) != 0) [[likely]]                           \
      {                                                                                            \
        CI_MUSTTAIL return reinterpret_cast<AnyCallback>(ci_target_slot - CHAIN_TAG)(              \
            ppc_state, ci_target + sizeof(AnyCallback));                                           \
      }                                                                                            \
      return static_cast<s32>(ci_target - s_chain_base);                                           \
    }                                                                                              \
    else                                                                                           \
    {                                                                                              \
      CI_CHAIN_EXIT(chain, payload, sizeof(OPERANDS));                                             \
    }                                                                                              \
  } while (false)

// iCube: specialized conditional branch. See the declaration. State written is exactly what
// InterpretBcx / InterpretBclr write for the same instruction (pc, npc, CTR); LK forms and the
// CTR-and-condition forms stay on those handlers.
template <u32 cr_bit, bool dec_ctr, bool to_lr, bool mid_block, bool chain>
s32 CachedInterpreter::BranchCond(PowerPC::PowerPCState& ppc_state, const void* payload)
{
  const auto& operands = *static_cast<const CondBranchOperands*>(payload);
  const UGeckoInstruction inst = operands.inst;
  const u32 pc = operands.current_pc;
  // BO / BI sit in the same instruction bits for bc and bclr.
  const u32 bo = inst.BO;
  ppc_state.pc = pc;

  bool taken;
  if constexpr (dec_ctr)
  {
    const u32 ctr = --CTR(ppc_state);
    taken = (((ctr != 0) ^ (bo >> 1)) & 1) != 0;
  }
  else
  {
    const u64 cr = ppc_state.cr.fields[inst.BI >> 2];
    bool bit;
    if constexpr (cr_bit == 0)  // LT
      bit = ((cr >> PowerPC::CR_EMU_LT_BIT) & 1) != 0;
    else if constexpr (cr_bit == 1)  // GT
      bit = static_cast<s64>(cr) > 0;
    else if constexpr (cr_bit == 2)  // EQ
      bit = (cr & 0xFFFFFFFF) == 0;
    else  // SO
      bit = ((cr >> PowerPC::CR_EMU_SO_BIT) & 1) != 0;
    taken = bit == (((bo >> 3) & 1) != 0);
  }

  u32 destination;
  if constexpr (to_lr)
  {
    destination = LR(ppc_state) & ~u32{3};
  }
  else
  {
    destination = static_cast<u32>(s32{static_cast<s16>(inst.BD << 2)});
    if (!inst.AA)
      destination += pc;
  }
  ppc_state.npc = taken ? destination : pc + 4;
  CI_BRANCH_SUCCESSOR(CondBranchOperands);
}

namespace
{
template <CIMemKind kind, bool indexed, bool update>
inline bool CI_MicroMemAccess(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m);

// Non-updating displacement loads followed by a signed immediate comparison.
constexpr int CI_LoadBranchForm(MicroOpCode op, bool words, bool narrow)
{
  switch (op)
  {
  case MicroOpCode::MEM_LWZ:
    return words ? CI_CMP_LWZ : -1;
  case MicroOpCode::MEM_LBZ:
    return narrow ? CI_CMP_LBZ : -1;
  case MicroOpCode::MEM_LHZ:
    return narrow ? CI_CMP_LHZ : -1;
  case MicroOpCode::MEM_LHA:
    return narrow ? CI_CMP_LHA : -1;
  default:
    return -1;
  }
}

// Decide at emission time, after the branch has established the compare type. A register
// comparison can consume either side of the load. Keep its operand order for CR.LT and CR.GT.
constexpr int CI_FusedLoadForm(const MicroOp& load, const MicroOp& compare, int cmp, u32 cr_bit,
                               const CI_LoadFusionOptions& options)
{
  // SO comes from XER, independently of the loaded value.
  if (cr_bit > 2)
    return -1;
  const bool consumes_load = load.rd == compare.ra || load.rd == compare.rb;
  if (load.op == MicroOpCode::MEM_LWZ && consumes_load)
  {
    if (cmp == 0 && options.signed_registers)
      return CI_CMP_LWZ_RR;
    if (cmp == 1 && (cr_bit == 2 ? options.unsigned_words : options.ordered))
      return CI_CMPL_LWZ_RR;
  }
  if (cr_bit != 2)
    return -1;
  if (cmp == 2 && load.rd == compare.ra)
    return CI_LoadBranchForm(load.op, options.words, options.narrow);
  if (options.unsigned_words && cmp == 3 && load.op == MicroOpCode::MEM_LWZ &&
      load.rd == compare.ra)
    return CI_CMPL_LWZ_IMM;
  if (options.indexed_returns && cmp == CI_CMPL_RETURN && load.op == MicroOpCode::MEM_LWZX &&
      consumes_load)
    return CI_CMPL_LWZX_RETURN;
  return -1;
}

// Each specialization uses the same load and comparison on a RAM hit and on an interpreter miss.
template <int cmp>
struct CI_BranchLoad
{
  static constexpr int compare = cmp == CI_CMPL_LWZX_RETURN ? CI_CMPL_RETURN :
                                 cmp == CI_CMP_LWZ_RR       ? 0 :
                                 cmp == CI_CMPL_LWZ_RR      ? 1 :
                                 cmp == CI_CMPL_LWZ_IMM     ? 3 :
                                                              2;
  static constexpr bool indexed = cmp == CI_CMPL_LWZX_RETURN;
  static constexpr auto kind = cmp == CI_CMP_LBZ ? CIMemKind::LBZ :
                               cmp == CI_CMP_LHZ ? CIMemKind::LHZ :
                               cmp == CI_CMP_LHA ? CIMemKind::LHA :
                                                   CIMemKind::LWZ;

  static MicroOpPayload Payload(const auto& operands)
  {
    const UGeckoInstruction inst{operands.load_inst};
    const u8 rd = compare == 0 || compare == 1 || compare == CI_CMPL_RETURN ?
                      static_cast<u8>(inst.RD) :
                      operands.ra;
    return {rd, operands.load_ra, static_cast<u8>(inst.RB), 0, operands.load_inst};
  }
};
}

template <int cmp, u32 cr_bit, bool mid_block, bool chain>
s32 CachedInterpreter::CmpBranch(PowerPC::PowerPCState& ppc_state, const void* payload)
{
  const auto& operands = *static_cast<const CmpBranchOperands*>(payload);
  const UGeckoInstruction inst = operands.inst;
  const u32 pc = operands.current_pc;

  constexpr bool with_load = cmp >= CI_CMP_LWZ && cmp < CI_CMP_FORM_COUNT;
  using Load = CI_BranchLoad<cmp>;
  if constexpr (with_load)
  {
    const MicroOpPayload load = Load::Payload(operands);
    if (!CI_MicroMemAccess<Load::kind, Load::indexed, false>(ppc_state, load)) [[unlikely]]
      CI_MUSTTAIL return CmpBranchSlow<cmp, cr_bit, mid_block, chain>(ppc_state, payload);
  }
  constexpr int compare = with_load ? Load::compare : cmp;

  // The compare, exactly as the CMP_* micro-ops do it.
  bool less;
  bool greater;
  if constexpr (compare == 0 || compare == 2 || compare == CI_CMP_IMM_RETURN)
  {
    const s32 a = static_cast<s32>(ppc_state.gpr[operands.ra]);
    const s32 b = compare == 0 ? static_cast<s32>(ppc_state.gpr[operands.rb]) :
                                 s32{static_cast<s16>(operands.imm & 0xFFFF)};
    less = a < b;
    greater = a > b;
  }
  else
  {
    const u32 a = ppc_state.gpr[operands.ra];
    const u32 b = (compare == 1 || compare == CI_CMPL_RETURN) ? ppc_state.gpr[operands.rb] :
                                                                (operands.imm & 0xFFFFu);
    less = a < b;
    greater = a > b;
  }
  CI_WriteCompare(ppc_state, operands.crfd, less, greater);

  // The branch, exactly as BranchCond does it, from the comparison just made.
  ppc_state.pc = pc;
  bool bit;
  if constexpr (cr_bit == 0)
    bit = less;
  else if constexpr (cr_bit == 1)
    bit = greater;
  else if constexpr (cr_bit == 2)
    bit = !less && !greater;
  else
    bit = ppc_state.GetXER_SO() != 0;
  const bool taken = bit == (((inst.BO >> 3) & 1) != 0);
  u32 destination;
  if constexpr (compare == CI_CMPL_RETURN || compare == CI_CMP_IMM_RETURN)
    destination = LR(ppc_state) & ~u32{3};
  else
  {
    destination = static_cast<u32>(s32{static_cast<s16>(inst.BD << 2)});
    if (!inst.AA)
      destination += pc;
  }
  ppc_state.npc = taken ? destination : pc + 4;
  CI_BRANCH_SUCCESSOR(CmpBranchOperands);
}

s32 CachedInterpreter::CmpBranch(std::ostream& stream, const void* payload)
{
  const auto& operands = *static_cast<const CmpBranchOperands*>(payload);
  if (operands.load_inst)
  {
    const UGeckoInstruction load{operands.load_inst};
    if (load.OPCD == 31)
    {
      fmt::print(stream, "lwzx r{}, r{}, r{} [{:#010x}] + ", u32(load.RD), u32(load.RA),
                 u32(load.RB), load.hex);
    }
    else
    {
      const char* name = load.OPCD == 32 ? "lwz" :
                         load.OPCD == 34 ? "lbz" :
                         load.OPCD == 40 ? "lhz" :
                                           "lha";
      fmt::print(stream, "{} r{}, {}(r{}) [{:#010x}] + ", name, u32(load.RD),
                 static_cast<s16>(load.hex), operands.load_ra, load.hex);
    }
  }
  fmt::println(stream, "CmpBranch(pc={:#010x}, inst={:#010x}, ra={}, rb={}, crfd={}, imm={:#x})",
               operands.current_pc, operands.inst.hex, operands.ra, operands.rb, operands.crfd,
               operands.imm);
  return sizeof(AnyCallback) + sizeof(operands);
}

CachedInterpreter::AnyCallback CachedInterpreter::GetCmpBranchCallback(int cmp, u32 cr_bit,
                                                                       bool mid_block, bool chain)
{
#define CI_CB_FORM(CMP, BIT)                                                                       \
  (mid_block ? AnyCallback{CmpBranch<CMP, BIT, true, false>} :                                     \
   chain     ? AnyCallback{CmpBranch<CMP, BIT, false, true>} :                                     \
               AnyCallback{CmpBranch<CMP, BIT, false, false>})
#define CI_CB_BITS(CMP)                                                                            \
  switch (cr_bit & 3)                                                                              \
  {                                                                                                \
  case 0:                                                                                          \
    return CI_CB_FORM(CMP, 0);                                                                     \
  case 1:                                                                                          \
    return CI_CB_FORM(CMP, 1);                                                                     \
  case 2:                                                                                          \
    return CI_CB_FORM(CMP, 2);                                                                     \
  default:                                                                                         \
    return CI_CB_FORM(CMP, 3);                                                                     \
  }
  switch (cmp)
  {
  case 0:
    CI_CB_BITS(0)
  case 1:
    CI_CB_BITS(1)
  case 2:
    CI_CB_BITS(2)
  case CI_CMPL_RETURN:
    return CI_CB_FORM(CI_CMPL_RETURN, 2);
  case CI_CMP_IMM_RETURN:
    return CI_CB_FORM(CI_CMP_IMM_RETURN, 2);
  case CI_CMP_LWZ:
    return CI_CB_FORM(CI_CMP_LWZ, 2);
  case CI_CMP_LBZ:
    return CI_CB_FORM(CI_CMP_LBZ, 2);
  case CI_CMP_LHZ:
    return CI_CB_FORM(CI_CMP_LHZ, 2);
  case CI_CMP_LHA:
    return CI_CB_FORM(CI_CMP_LHA, 2);
  case CI_CMPL_LWZ_IMM:
    return CI_CB_FORM(CI_CMPL_LWZ_IMM, 2);
  case CI_CMP_LWZ_RR:
    if (cr_bit == 0)
      return CI_CB_FORM(CI_CMP_LWZ_RR, 0);
    if (cr_bit == 1)
      return CI_CB_FORM(CI_CMP_LWZ_RR, 1);
    return CI_CB_FORM(CI_CMP_LWZ_RR, 2);
  case CI_CMPL_LWZ_RR:
    if (cr_bit == 0)
      return CI_CB_FORM(CI_CMPL_LWZ_RR, 0);
    if (cr_bit == 1)
      return CI_CB_FORM(CI_CMPL_LWZ_RR, 1);
    return CI_CB_FORM(CI_CMPL_LWZ_RR, 2);
  case CI_CMPL_LWZX_RETURN:
    return CI_CB_FORM(CI_CMPL_LWZX_RETURN, 2);
  default:
    CI_CB_BITS(3)
  }
#undef CI_CB_BITS
#undef CI_CB_FORM
}

s32 CachedInterpreter::BranchCond(std::ostream& stream, const void* payload)
{
  const auto& operands = *static_cast<const CondBranchOperands*>(payload);
  fmt::println(stream, "BranchCond(pc={:#010x}, inst={:#010x}, skip={})", operands.current_pc,
               operands.inst.hex, operands.skip);
  return sizeof(AnyCallback) + sizeof(operands);
}

CachedInterpreter::AnyCallback CachedInterpreter::GetBranchCondCallback(u32 cr_bit, bool dec_ctr,
                                                                        bool to_lr, bool mid_block,
                                                                        bool chain)
{
#define CI_BC_FORM(BIT, CTRF, LRF)                                                                 \
  (mid_block ? AnyCallback{BranchCond<BIT, CTRF, LRF, true, false>} :                             \
   chain     ? AnyCallback{BranchCond<BIT, CTRF, LRF, false, true>} :                             \
               AnyCallback{BranchCond<BIT, CTRF, LRF, false, false>})
#define CI_BC_TARGET(BIT, CTRF) (to_lr ? CI_BC_FORM(BIT, CTRF, true) : CI_BC_FORM(BIT, CTRF, false))
  if (dec_ctr)
    return CI_BC_TARGET(0, true);
  switch (cr_bit & 3)
  {
  case 0:
    return CI_BC_TARGET(0, false);
  case 1:
    return CI_BC_TARGET(1, false);
  case 2:
    return CI_BC_TARGET(2, false);
  default:
    return CI_BC_TARGET(3, false);
  }
#undef CI_BC_TARGET
#undef CI_BC_FORM
}

// iCube: long blocks. See the declaration. The continue target is chosen at run time, so like
// LinkBlock it tests the target's tag itself instead of relying on an emit-time patch; the fall-in
// path (the block ends here) is the ordinary chain exit into the exit records.
template <bool chain>
s32 CachedInterpreter::ContinueIfNpc(PowerPC::PowerPCState& ppc_state, const void* payload)
{
  const auto& operands = *static_cast<const ContinueIfNpcOperands*>(payload);
  if (ppc_state.npc == operands.continue_pc)
  {
    const u8* const target =
        static_cast<const u8*>(payload) + sizeof(ContinueIfNpcOperands) + operands.skip;
    std::uintptr_t slot;
    std::memcpy(&slot, target, sizeof(slot));
    if (s_chain_links && (slot & CHAIN_TAG) != 0) [[likely]]
    {
      CI_MUSTTAIL return reinterpret_cast<AnyCallback>(slot - CHAIN_TAG)(
          ppc_state, target + sizeof(AnyCallback));
    }
    return static_cast<s32>(target - s_chain_base);
  }
  CI_CHAIN_EXIT(chain, payload, sizeof(ContinueIfNpcOperands));
}

s32 CachedInterpreter::ContinueIfNpc(std::ostream& stream, const void* payload)
{
  const auto& operands = *static_cast<const ContinueIfNpcOperands*>(payload);
  fmt::println(stream, "ContinueIfNpc(continue_pc={:#010x}, skip={})", operands.continue_pc,
               operands.skip);
  return sizeof(AnyCallback) + sizeof(operands);
}

// iCube: chain-capable CheckFPU (first FP instruction of a block) and non-profiled EndBlock, so an FP
// block is one chain and a terminal can fall into its EndBlock without the executor.
template <bool chain>
s32 CachedInterpreter::CheckFPUChained(PowerPC::PowerPCState& ppc_state, const void* payload)
{
  if (CheckFPU(ppc_state, *static_cast<const CheckHaltOperands*>(payload)) == 0) [[unlikely]]
    return 0;
  CI_CHAIN_EXIT(chain, payload, sizeof(CheckHaltOperands));
}

s32 CachedInterpreter::EndBlockChained(PowerPC::PowerPCState& ppc_state, const void* payload)
{
  return EndBlock<false>(ppc_state, *static_cast<const EndBlockOperands<false>*>(payload));
}

template <bool chain>
s32 CachedInterpreter::ExecuteFusedPsqSeqChained(PowerPC::PowerPCState& ppc_state,
                                                 const void* payload)
{
  ExecuteFusedPsqSeq<false>(ppc_state, *static_cast<const ExecuteFusedPsqSeqOperands*>(payload));
  CI_CHAIN_EXIT(chain, payload, sizeof(ExecuteFusedPsqSeqOperands));
}

template <bool chain>
s32 CachedInterpreter::ExecuteFusedGpCopyChained(PowerPC::PowerPCState& ppc_state,
                                                 const void* payload)
{
  ExecuteFusedGpCopy<false>(ppc_state, *static_cast<const ExecuteFusedGpCopyOperands*>(payload));
  CI_CHAIN_EXIT(chain, payload, sizeof(ExecuteFusedGpCopyOperands));
}

// iCube: chain-capable form of the generic non-terminal record (Interpret<false>).
template <bool chain>
s32 CachedInterpreter::InterpretChained(PowerPC::PowerPCState& ppc_state, const void* payload)
{
  const auto& operands = *static_cast<const InterpretOperands*>(payload);
  operands.func(operands.interpreter, operands.inst);
  CI_CHAIN_EXIT(chain, payload, sizeof(InterpretOperands));
}


CachedInterpreter::AnyCallback CachedInterpreter::GetLoadStoreFastCallback(CIMemKind kind,
                                                                           bool indexed, bool update,
                                                                           bool chain, bool checked)
{
#define CI_LS_PICK(K, X, U)                                                                        \
  return checked ? (chain ? AnyCallback{LoadStoreFast<CIMemKind::K, X, U, true, true>} :           \
                            AnyCallback{LoadStoreFast<CIMemKind::K, X, U, false, true>}) :         \
                   (chain ? AnyCallback{LoadStoreFast<CIMemKind::K, X, U, true, false>} :          \
                            AnyCallback{LoadStoreFast<CIMemKind::K, X, U, false, false>})
#define CI_LS_FORMS(K)                                                                             \
  case CIMemKind::K:                                                                               \
    if (indexed)                                                                                   \
    {                                                                                              \
      if (update)                                                                                  \
        CI_LS_PICK(K, true, true);                                                                 \
      CI_LS_PICK(K, true, false);                                                                  \
    }                                                                                              \
    if (update)                                                                                    \
      CI_LS_PICK(K, false, true);                                                                  \
    CI_LS_PICK(K, false, false)
  switch (kind)
  {
    CI_LS_FORMS(LWZ);
    CI_LS_FORMS(LBZ);
    CI_LS_FORMS(LHZ);
    CI_LS_FORMS(LHA);
    CI_LS_FORMS(STW);
    CI_LS_FORMS(STB);
    CI_LS_FORMS(STH);
    CI_LS_FORMS(LFS);
    CI_LS_FORMS(LFD);
    CI_LS_FORMS(STFS);
    CI_LS_FORMS(STFD);
    CI_LS_FORMS(PSQL);
    CI_LS_FORMS(PSQST);
  case CIMemKind::LWBR:
    if (!indexed || update)
      return nullptr;
    CI_LS_PICK(LWBR, true, false);
  case CIMemKind::LHBR:
    if (!indexed || update)
      return nullptr;
    CI_LS_PICK(LHBR, true, false);
  case CIMemKind::STWBR:
    if (!indexed || update)
      return nullptr;
    CI_LS_PICK(STWBR, true, false);
  case CIMemKind::STHBR:
    if (!indexed || update)
      return nullptr;
    CI_LS_PICK(STHBR, true, false);
  case CIMemKind::STFIW:
    if (!indexed || update)
      return nullptr;
    CI_LS_PICK(STFIW, true, false);
  case CIMemKind::DCBZ:
    if (!indexed || update)
      return nullptr;
    CI_LS_PICK(DCBZ, true, false);
  case CIMemKind::LMW:
    if (indexed || update)
      return nullptr;
    CI_LS_PICK(LMW, false, false);
  case CIMemKind::STMW:
    if (indexed || update)
      return nullptr;
    CI_LS_PICK(STMW, false, false);
  }
#undef CI_LS_FORMS
#undef CI_LS_PICK
  return nullptr;
}

// iCube: integer load/stores as micro-ops, so a load or store no longer ends a fused run. Same page
// lookup and the same fall-back rules as LoadStoreFast.
namespace
{
template <bool indexed>
inline u32 CI_MicroMemEA(const PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m)
{
  return ppc_state.gpr[m.ra] + (indexed ? ppc_state.gpr[m.rb] :
                                          static_cast<u32>(s32{static_cast<s16>(m.imm)}));
}

// Returns false, with no side effect, when the access cannot take the direct path (MMIO, gather pipe,
// unaligned, ...): the caller then leaves through a tail call to CI_SlowMem. The handler itself makes
// no call, so it has no stack frame.
template <CIMemKind kind, bool indexed, bool update>
inline bool CI_MicroMemAccess(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m)
{
  const u32 ea = CI_MicroMemEA<indexed>(ppc_state, m);
  u8* const page = CI_PagePtr(ppc_state, ea);
  if (page == nullptr || (ea & CI_AlignMask(kind)) != 0) [[unlikely]]
    return false;
  if constexpr (CI_IsSubWordStore(kind))
  {
    if (CI_IsWriteInhibitedPage(ppc_state, ea)) [[unlikely]]
      return false;
  }
  u8* const host = page + (ea & CI_PAGE_OFFSET_MASK);
  switch (kind)
  {
  case CIMemKind::LWZ:
    ppc_state.gpr[m.rd] = Common::swap32(CI_ReadHost<u32>(host));
    break;
  case CIMemKind::LBZ:
    ppc_state.gpr[m.rd] = *host;
    break;
  case CIMemKind::LHZ:
    ppc_state.gpr[m.rd] = Common::swap16(CI_ReadHost<u16>(host));
    break;
  case CIMemKind::LHA:
    ppc_state.gpr[m.rd] =
        static_cast<u32>(s32{static_cast<s16>(Common::swap16(CI_ReadHost<u16>(host)))});
    break;
  case CIMemKind::STW:
    CI_WriteHost<u32>(host, Common::swap32(ppc_state.gpr[m.rd]));
    break;
  case CIMemKind::STB:
    *host = static_cast<u8>(ppc_state.gpr[m.rd]);
    break;
  case CIMemKind::STH:
    CI_WriteHost<u16>(host, Common::swap16(static_cast<u16>(ppc_state.gpr[m.rd])));
    break;
  default:
    break;
  }
  if constexpr (update)
    ppc_state.gpr[m.ra] = ea;
  return true;
}

// The slow side of a memory micro-op. Gather-pipe stores (GX command streams, so not rare) are served
// right here with the inlined fast write; everything else runs the generic interpreter handler, which
// is always correct. Out of line on purpose: this is where the calls live.
template <CIMemKind kind, bool indexed, bool update>
[[gnu::noinline]] void CI_SlowMem(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m)
{
  if constexpr (!update &&
                (kind == CIMemKind::STW || kind == CIMemKind::STH || kind == CIMemKind::STB))
  {
    const u32 ea = CI_MicroMemEA<indexed>(ppc_state, m);
    int stored;
    if constexpr (kind == CIMemKind::STW)
      stored = CI_GatherPipeFastStore<u32>(ppc_state, ea, ppc_state.gpr[m.rd]);
    else if constexpr (kind == CIMemKind::STH)
      stored = CI_GatherPipeFastStore<u16>(ppc_state, ea, static_cast<u16>(ppc_state.gpr[m.rd]));
    else
      stored = CI_GatherPipeFastStore<u8>(ppc_state, ea, static_cast<u8>(ppc_state.gpr[m.rd]));
    // FastCheckGatherPipe, not CheckGatherPipe: the only thing the latter adds is
    // JitInterface::CompileExceptionCheck(FIFOWrite), which exists so a JIT can recompile the
    // storing block with an external-exception check after the FIFO write. It is pure overhead here
    // — the CachedInterpreter never reads js.fifoWriteAddresses, and inside a fused micro-op run
    // ppc_state.pc is the RUN's first instruction, not the store, so the probe's opcode test
    // rejects it and it re-runs its CPUThreadGuard + HostRead<u32> + GetOpInfo on EVERY 32-byte
    // burst, forever. Jit64/JitArm64 call FastCheckGatherPipe for the same reason. The pipe's own
    // semantics (UpdateGatherPipe at the 32-byte threshold) are identical either way.
    if (stored == 2)
      s_gpfifo->FastCheckGatherPipe();
    if (stored != 0)
      return;
  }
  const UGeckoInstruction inst{m.imm};
  Interpreter::GetInterpreterOp(inst)(*s_interpreter, inst);
}

}  // namespace

// Keep the interpreter call and its addressable load payload off the direct RAM path.
// Reuse the original compare/branch callback after exactly one interpreter load.
template <int cmp, u32 cr_bit, bool mid_block, bool chain>
[[gnu::noinline]] s32 CachedInterpreter::CmpBranchSlow(PowerPC::PowerPCState& ppc_state,
                                                       const void* payload)
{
  const auto& operands = *static_cast<const CmpBranchOperands*>(payload);
  using Load = CI_BranchLoad<cmp>;
  CI_SlowMem<Load::kind, Load::indexed, false>(ppc_state, Load::Payload(operands));
  CI_MUSTTAIL return CmpBranch<Load::compare, cr_bit, mid_block, chain>(ppc_state, payload);
}

// iCube WIN#2: micro-op fusion engine (MAIN_CIR_MICROOP_FUSION). CI_SetPCForMicroOps mirrors the
// Interpret<write_pc> pc/npc contract; ExecuteMicroOps enters the tail-call threaded handlers below.
// Only reached when the flag emitted an ExecuteMicroOps callback (flag-off: never).
template <bool write_pc>
static inline void CI_SetPCForMicroOps(PowerPC::PowerPCState& ppc_state, u32 pc)
{
  if constexpr (write_pc)
  {
    ppc_state.pc = pc;
    ppc_state.npc = pc + 4;
  }
}

// iCube: micro-ops are DIRECT-THREADED tape records: one small function per micro-op whose address sits
// in the record's own callback slot, followed by an 8-byte MicroOpPayload, each ending in a guaranteed
// tail call to the next record (CI_CHAIN_EXIT). A fused run is therefore just consecutive records: no
// run entry, no END sentinel, no opcode table lookup on the hot path. This is the shape a computed
// goto is supposed to compile to, but LLVM only splits a shared indirect branch back into its
// predecessors below 16 of them (tail-dup-pred-size); with 57 handlers every op funnelled through ONE
// `br`, i.e. one branch-predictor entry for the whole micro-op mix. ppc_state / mp / operands stay in
// x0-x2 for the whole run and no handler has a prologue. Each handler reproduces its interpreter op's
// GPR/CR0/XER side effects byte-exactly (see the CI_* helpers). A nested struct so the handlers can
// name CachedInterpreter's private record types.
#define CI_MICRO_NEXT() CI_CHAIN_EXIT(chain, payload, sizeof(MicroOpPayload))
#define CI_MICRO_MEM(NAME, KIND, INDEXED, UPDATE)                                                  \
  template <bool chain>                                                                            \
  static s32 NAME(PowerPC::PowerPCState& ppc_state, const void* payload)                           \
  {                                                                                                \
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);                        \
    if (!CI_MicroMemAccess<CIMemKind::KIND, INDEXED, UPDATE>(ppc_state, m)) [[unlikely]]           \
      CI_MUSTTAIL return MemSlow<CIMemKind::KIND, INDEXED, UPDATE, chain>(ppc_state, payload);     \
    CI_MICRO_NEXT();                                                                               \
  }

struct CachedInterpreter::MicroOpHandlers
{
  // [chain][MicroOpCode]; defined below in enum order. The emitter writes table[0][op] and lets
  // WriteChainable patch in table[1][op] when the next record is chain-capable.
  static const AnyCallback table[2][static_cast<size_t>(MicroOpCode::COUNT)];

  static inline void CONST32_body(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m)
  {
    ppc_state.gpr[m.rd] = m.imm;
  }
  template <bool chain>
  static s32 CONST32(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    CONST32_body(ppc_state, *static_cast<const MicroOpPayload*>(payload));
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 CMP_S_RR(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const s32 a = s32(ppc_state.gpr[m.ra]);
    const s32 b = s32(ppc_state.gpr[m.rb]);
    CI_WriteCompare(ppc_state, m.rd, a < b, a > b);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 CMPL_U_RR(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 a = ppc_state.gpr[m.ra];
    const u32 b = ppc_state.gpr[m.rb];
    CI_WriteCompare(ppc_state, m.rd, a < b, a > b);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 CMP_S_IMM(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const s32 a = s32(ppc_state.gpr[m.ra]);
    const s32 b = s32(s16(m.imm & 0xFFFF));
    CI_WriteCompare(ppc_state, m.rd, a < b, a > b);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 CMPL_U_IMM(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 a = ppc_state.gpr[m.ra];
    const u32 b = m.imm & 0xFFFFu;
    CI_WriteCompare(ppc_state, m.rd, a < b, a > b);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 CONST32_ADDRA(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 ra_val = ppc_state.gpr[m.ra];
    const s32 hi = static_cast<s16>(static_cast<u32>(m.imm) >> 16);
    const u32 lo = m.imm & 0xFFFFu;
    const u32 upper_add = ra_val + (static_cast<u32>(hi) << 16);
    ppc_state.gpr[m.rd] = upper_add | lo;
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 ADDI(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 ra_val = (m.ra == 0) ? 0u : ppc_state.gpr[m.ra];
    const s32 simm = static_cast<s32>(static_cast<s16>(m.imm & 0xFFFF));
    ppc_state.gpr[m.rd] = ra_val + static_cast<u32>(simm);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 ADDIS(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 ra_val = (m.ra == 0) ? 0u : ppc_state.gpr[m.ra];
    const s32 simm = static_cast<s32>(static_cast<s16>(m.imm & 0xFFFF));
    ppc_state.gpr[m.rd] = ra_val + (static_cast<u32>(simm) << 16);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 ORI(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 rs_val = ppc_state.gpr[m.ra];
    const u32 ui = m.imm & 0xFFFFu;
    ppc_state.gpr[m.rd] = rs_val | ui;
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 ORIS(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 rs_val = ppc_state.gpr[m.ra];
    const u32 ui = (m.imm & 0xFFFFu) << 16;
    ppc_state.gpr[m.rd] = rs_val | ui;
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 XORI(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 rs_val = ppc_state.gpr[m.ra];
    const u32 ui = m.imm & 0xFFFFu;
    ppc_state.gpr[m.rd] = rs_val ^ ui;
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 XORIS(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 rs_val = ppc_state.gpr[m.ra];
    const u32 ui = (m.imm & 0xFFFFu) << 16;
    ppc_state.gpr[m.rd] = rs_val ^ ui;
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 ANDI(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 rs_val = ppc_state.gpr[m.ra];
    const u32 ui = m.imm & 0xFFFFu;
    ppc_state.gpr[m.rd] = rs_val & ui;
    CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 ANDIS(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 rs_val = ppc_state.gpr[m.ra];
    const u32 ui = (m.imm & 0xFFFFu) << 16;
    ppc_state.gpr[m.rd] = rs_val & ui;
    CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
    CI_MICRO_NEXT();
  }

  static inline void RLWINM_IMM_body(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m)
  {
    // rb = SH, imm = the MB..ME mask, both decoded by the packer.
    const u32 result = std::rotl(ppc_state.gpr[m.ra], m.rb) & m.imm;
    ppc_state.gpr[m.rd] = result;
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
  }
  template <bool chain>
  static s32 RLWINM_IMM(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    RLWINM_IMM_body(ppc_state, *static_cast<const MicroOpPayload*>(payload));
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 AND_RR(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 rs_val = ppc_state.gpr[m.ra];
    const u32 rb_val = ppc_state.gpr[m.rb];
    ppc_state.gpr[m.rd] = rs_val & rb_val;
    if (m.rc)
      CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
    CI_MICRO_NEXT();
  }

  static inline void OR_RR_body(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m)
  {
    const u32 rs_val = ppc_state.gpr[m.ra];
    const u32 rb_val = ppc_state.gpr[m.rb];
    ppc_state.gpr[m.rd] = rs_val | rb_val;
    if (m.rc)
      CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
  }
  template <bool chain>
  static s32 OR_RR(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    OR_RR_body(ppc_state, *static_cast<const MicroOpPayload*>(payload));
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 XOR_RR(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 rs_val = ppc_state.gpr[m.ra];
    const u32 rb_val = ppc_state.gpr[m.rb];
    ppc_state.gpr[m.rd] = rs_val ^ rb_val;
    if (m.rc)
      CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 RLWIMI_IMM(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    // rb = SH, imm = the MB..ME mask, both decoded by the packer.
    const u32 mask = m.imm;
    const u32 result = (ppc_state.gpr[m.rd] & ~mask) | (std::rotl(ppc_state.gpr[m.ra], m.rb) & mask);
    ppc_state.gpr[m.rd] = result;
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 RLWNM_VAR(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 rs_val = ppc_state.gpr[m.ra];
    const u32 rb_val = ppc_state.gpr[m.rb] & 31u; // shift is low 5 bits of RB
    const u32 mb = (m.imm >> 5) & 31u;
    const u32 me = (m.imm >> 10) & 31u;
    const u32 mask = MakeRotationMask(mb, me);
    ppc_state.gpr[m.rd] = std::rotl(rs_val, rb_val) & mask;
    if (m.rc)
      CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 ANDC_RR(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 rs_val = ppc_state.gpr[m.ra];
    const u32 rb_val = ppc_state.gpr[m.rb];
    ppc_state.gpr[m.rd] = rs_val & ~rb_val;
    if (m.rc)
      CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 ORC_RR(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 rs_val = ppc_state.gpr[m.ra];
    const u32 rb_val = ppc_state.gpr[m.rb];
    ppc_state.gpr[m.rd] = rs_val | ~rb_val;
    if (m.rc)
      CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 NAND_RR(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 rs_val = ppc_state.gpr[m.ra];
    const u32 rb_val = ppc_state.gpr[m.rb];
    ppc_state.gpr[m.rd] = ~(rs_val & rb_val);
    if (m.rc)
      CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 NOR_RR(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 rs_val = ppc_state.gpr[m.ra];
    const u32 rb_val = ppc_state.gpr[m.rb];
    ppc_state.gpr[m.rd] = ~(rs_val | rb_val);
    if (m.rc)
      CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 EQV_RR(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 rs_val = ppc_state.gpr[m.ra];
    const u32 rb_val = ppc_state.gpr[m.rb];
    ppc_state.gpr[m.rd] = ~(rs_val ^ rb_val);
    if (m.rc)
      CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 CNTLZW(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    ppc_state.gpr[m.rd] = static_cast<u32>(std::countl_zero(ppc_state.gpr[m.ra]));
    if (m.rc)
      CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 EXTSB(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    ppc_state.gpr[m.rd] = static_cast<u32>(static_cast<s32>(static_cast<s8>(ppc_state.gpr[m.ra])));
    if (m.rc)
      CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 EXTSH(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    ppc_state.gpr[m.rd] = static_cast<u32>(static_cast<s32>(static_cast<s16>(ppc_state.gpr[m.ra])));
    if (m.rc)
      CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 SLW_VAR(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 amount = ppc_state.gpr[m.rb];
    ppc_state.gpr[m.rd] = (amount & 0x20u) ? 0u : (ppc_state.gpr[m.ra] << (amount & 0x1fu));
    if (m.rc)
      CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 SRW_VAR(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 amount = ppc_state.gpr[m.rb];
    ppc_state.gpr[m.rd] = (amount & 0x20u) ? 0u : (ppc_state.gpr[m.ra] >> (amount & 0x1fu));
    if (m.rc)
      CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 SRAW_VAR(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 rb_val = ppc_state.gpr[m.rb];
    if (rb_val & 0x20u)
    {
      if (ppc_state.gpr[m.ra] & 0x80000000u)
      {
        ppc_state.gpr[m.rd] = 0xFFFFFFFFu;
        ppc_state.SetCarry(1);
      }
      else
      {
        ppc_state.gpr[m.rd] = 0x00000000u;
        ppc_state.SetCarry(0);
      }
    }
    else
    {
      const u32 amount = rb_val & 0x1fu;
      const s32 rrs = static_cast<s32>(ppc_state.gpr[m.ra]);
      ppc_state.gpr[m.rd] = static_cast<u32>(rrs >> amount);
      ppc_state.SetCarry(rrs < 0 && amount > 0 && (static_cast<u32>(rrs) << (32 - amount)) != 0);
    }
    if (m.rc)
      CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 SRAWI_IMM(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 amount = m.imm & 31u;
    const s32 rrs = static_cast<s32>(ppc_state.gpr[m.ra]);
    ppc_state.gpr[m.rd] = static_cast<u32>(rrs >> amount);
    ppc_state.SetCarry(rrs < 0 && amount > 0 && (static_cast<u32>(rrs) << (32 - amount)) != 0);
    if (m.rc)
      CI_UpdateCR0(ppc_state, ppc_state.gpr[m.rd]);
    CI_MICRO_NEXT();
  }

  static inline void ADD_RR_body(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m)
  {
    const u32 a = ppc_state.gpr[m.ra];
    const u32 b = ppc_state.gpr[m.rb];
    const u32 result = a + b;
    ppc_state.gpr[m.rd] = result;
    if ((m.imm & 1u) != 0)
      ppc_state.SetXER_OV(CI_HasAddOverflowed(a, b, result));
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
  }
  template <bool chain>
  static s32 ADD_RR(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    ADD_RR_body(ppc_state, *static_cast<const MicroOpPayload*>(payload));
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 ADDC_RR(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 a = ppc_state.gpr[m.ra];
    const u32 b = ppc_state.gpr[m.rb];
    const u32 result = a + b;
    ppc_state.gpr[m.rd] = result;
    ppc_state.SetCarry(CI_Helper_Carry(a, b));
    if ((m.imm & 1u) != 0)
      ppc_state.SetXER_OV(CI_HasAddOverflowed(a, b, result));
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 ADDE_RR(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 carry = ppc_state.GetCarry();
    const u32 a = ppc_state.gpr[m.ra];
    const u32 b = ppc_state.gpr[m.rb];
    const u32 result = a + b + carry;
    ppc_state.gpr[m.rd] = result;
    ppc_state.SetCarry(CI_Helper_Carry(a, b) || (carry != 0 && CI_Helper_Carry(a + b, carry)));
    if ((m.imm & 1u) != 0)
      ppc_state.SetXER_OV(CI_HasAddOverflowed(a, b, result));
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 ADDME(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 carry = ppc_state.GetCarry();
    const u32 a = ppc_state.gpr[m.ra];
    const u32 b = 0xFFFFFFFFu;
    const u32 result = a + b + carry;
    ppc_state.gpr[m.rd] = result;
    ppc_state.SetCarry(CI_Helper_Carry(a, carry - 1));
    if ((m.imm & 1u) != 0)
      ppc_state.SetXER_OV(CI_HasAddOverflowed(a, b, result));
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 ADDZE(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 carry = ppc_state.GetCarry();
    const u32 a = ppc_state.gpr[m.ra];
    const u32 result = a + carry;
    ppc_state.gpr[m.rd] = result;
    ppc_state.SetCarry(CI_Helper_Carry(a, carry));
    if ((m.imm & 1u) != 0)
      ppc_state.SetXER_OV(CI_HasAddOverflowed(a, 0, result));
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 SUBF_RR(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 a = ~ppc_state.gpr[m.ra];
    const u32 b = ppc_state.gpr[m.rb];
    const u32 result = a + b + 1u;
    ppc_state.gpr[m.rd] = result;
    if ((m.imm & 1u) != 0)
      ppc_state.SetXER_OV(CI_HasAddOverflowed(a, b, result));
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 SUBFC_RR(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 a = ~ppc_state.gpr[m.ra];
    const u32 b = ppc_state.gpr[m.rb];
    const u32 result = a + b + 1u;
    ppc_state.gpr[m.rd] = result;
    ppc_state.SetCarry(a == 0xFFFFFFFFu || CI_Helper_Carry(b, a + 1u));
    if ((m.imm & 1u) != 0)
      ppc_state.SetXER_OV(CI_HasAddOverflowed(a, b, result));
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 SUBFE_RR(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 a = ~ppc_state.gpr[m.ra];
    const u32 b = ppc_state.gpr[m.rb];
    const u32 carry = ppc_state.GetCarry();
    const u32 result = a + b + carry;
    ppc_state.gpr[m.rd] = result;
    ppc_state.SetCarry(CI_Helper_Carry(a, b) || CI_Helper_Carry(a + b, carry));
    if ((m.imm & 1u) != 0)
      ppc_state.SetXER_OV(CI_HasAddOverflowed(a, b, result));
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 SUBFME(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 a = ~ppc_state.gpr[m.ra];
    const u32 b = 0xFFFFFFFFu;
    const u32 carry = ppc_state.GetCarry();
    const u32 result = a + b + carry;
    ppc_state.gpr[m.rd] = result;
    ppc_state.SetCarry(CI_Helper_Carry(a, carry - 1));
    if ((m.imm & 1u) != 0)
      ppc_state.SetXER_OV(CI_HasAddOverflowed(a, b, result));
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 SUBFZE(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 a = ~ppc_state.gpr[m.ra];
    const u32 carry = ppc_state.GetCarry();
    const u32 result = a + carry;
    ppc_state.gpr[m.rd] = result;
    ppc_state.SetCarry(CI_Helper_Carry(a, carry));
    if ((m.imm & 1u) != 0)
      ppc_state.SetXER_OV(CI_HasAddOverflowed(a, 0, result));
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 NOP(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 MULLI(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    // Wrapping multiply: same low 32 bits as the interpreter's s32 * s32.
    ppc_state.gpr[m.rd] = ppc_state.gpr[m.ra] * m.imm;
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 SUBFIC(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 a = ppc_state.gpr[m.ra];
    ppc_state.gpr[m.rd] = m.imm - a;
    ppc_state.SetCarry(a == 0 || CI_Helper_Carry(0 - a, m.imm));
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 ADDIC(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 a = ppc_state.gpr[m.ra];
    const u32 result = a + m.imm;
    ppc_state.gpr[m.rd] = result;
    ppc_state.SetCarry(CI_Helper_Carry(a, m.imm));
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 NEG(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 a = ppc_state.gpr[m.ra];
    const u32 result = ~a + 1;
    ppc_state.gpr[m.rd] = result;
    if ((m.imm & 1u) != 0)
      ppc_state.SetXER_OV(a == 0x80000000);
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 MULLW(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const s64 product = s64{static_cast<s32>(ppc_state.gpr[m.ra])} *
                        s64{static_cast<s32>(ppc_state.gpr[m.rb])};
    const u32 result = static_cast<u32>(product);
    ppc_state.gpr[m.rd] = result;
    if ((m.imm & 1u) != 0)
      ppc_state.SetXER_OV(product < -0x80000000LL || product > 0x7FFFFFFFLL);
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 MULHW(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const s64 product = s64{static_cast<s32>(ppc_state.gpr[m.ra])} *
                        s64{static_cast<s32>(ppc_state.gpr[m.rb])};
    const u32 result = static_cast<u32>(product >> 32);
    ppc_state.gpr[m.rd] = result;
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 MULHWU(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u64 product = u64{ppc_state.gpr[m.ra]} * u64{ppc_state.gpr[m.rb]};
    const u32 result = static_cast<u32>(product >> 32);
    ppc_state.gpr[m.rd] = result;
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 DIVW(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const s32 a = static_cast<s32>(ppc_state.gpr[m.ra]);
    const s32 b = static_cast<s32>(ppc_state.gpr[m.rb]);
    const bool overflow = b == 0 || (static_cast<u32>(a) == 0x80000000 && b == -1);
    const u32 result = overflow ? (a < 0 ? UINT32_MAX : 0) : static_cast<u32>(a / b);
    ppc_state.gpr[m.rd] = result;
    if ((m.imm & 1u) != 0)
      ppc_state.SetXER_OV(overflow);
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  template <bool chain>
  static s32 DIVWU(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const MicroOpPayload& m = *static_cast<const MicroOpPayload*>(payload);
    const u32 a = ppc_state.gpr[m.ra];
    const u32 b = ppc_state.gpr[m.rb];
    const bool overflow = b == 0;
    const u32 result = overflow ? 0 : a / b;
    ppc_state.gpr[m.rd] = result;
    if ((m.imm & 1u) != 0)
      ppc_state.SetXER_OV(overflow);
    if (m.rc)
      CI_UpdateCR0(ppc_state, result);
    CI_MICRO_NEXT();
  }

  static inline void MFSPR_RAW_body(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m)
  {
    ppc_state.gpr[m.rd] = ppc_state.spr[m.imm];
  }
  template <bool chain>
  static s32 MFSPR_RAW(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    MFSPR_RAW_body(ppc_state, *static_cast<const MicroOpPayload*>(payload));
    CI_MICRO_NEXT();
  }

  static inline void MTSPR_RAW_body(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m)
  {
    ppc_state.spr[m.imm] = ppc_state.gpr[m.rd];
  }
  template <bool chain>
  static s32 MTSPR_RAW(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    MTSPR_RAW_body(ppc_state, *static_cast<const MicroOpPayload*>(payload));
    CI_MICRO_NEXT();
  }

  static inline void CONST_SPR_body(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m)
  {
    ppc_state.spr[m.rd] = m.imm;
  }
  template <bool chain>
  static s32 CONST_SPR(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    CONST_SPR_body(ppc_state, *static_cast<const MicroOpPayload*>(payload));
    CI_MICRO_NEXT();
  }

  static inline void ADD_IMM32_body(PowerPC::PowerPCState& ppc_state, const MicroOpPayload& m)
  {
    ppc_state.gpr[m.rd] = ppc_state.gpr[m.ra] + m.imm;
  }
  template <bool chain>
  static s32 ADD_IMM32(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    ADD_IMM32_body(ppc_state, *static_cast<const MicroOpPayload*>(payload));
    CI_MICRO_NEXT();
  }

  CI_MICRO_MEM(MEM_LWZ, LWZ, false, false)
  CI_MICRO_MEM(MEM_LBZ, LBZ, false, false)
  CI_MICRO_MEM(MEM_LHZ, LHZ, false, false)
  CI_MICRO_MEM(MEM_LHA, LHA, false, false)
  CI_MICRO_MEM(MEM_STW, STW, false, false)
  CI_MICRO_MEM(MEM_STB, STB, false, false)
  CI_MICRO_MEM(MEM_STH, STH, false, false)
  CI_MICRO_MEM(MEM_LWZX, LWZ, true, false)
  CI_MICRO_MEM(MEM_LBZX, LBZ, true, false)
  CI_MICRO_MEM(MEM_LHZX, LHZ, true, false)
  CI_MICRO_MEM(MEM_LHAX, LHA, true, false)
  CI_MICRO_MEM(MEM_STWX, STW, true, false)
  CI_MICRO_MEM(MEM_STBX, STB, true, false)
  CI_MICRO_MEM(MEM_STHX, STH, true, false)
  CI_MICRO_MEM(MEM_LWZU, LWZ, false, true)
  CI_MICRO_MEM(MEM_LBZU, LBZ, false, true)
  CI_MICRO_MEM(MEM_LHZU, LHZ, false, true)
  CI_MICRO_MEM(MEM_LHAU, LHA, false, true)
  CI_MICRO_MEM(MEM_STWU, STW, false, true)
  CI_MICRO_MEM(MEM_STBU, STB, false, true)
  CI_MICRO_MEM(MEM_STHU, STH, false, true)
  CI_MICRO_MEM(MEM_LWZUX, LWZ, true, true)
  CI_MICRO_MEM(MEM_LBZUX, LBZ, true, true)
  CI_MICRO_MEM(MEM_LHZUX, LHZ, true, true)
  CI_MICRO_MEM(MEM_LHAUX, LHA, true, true)
  CI_MICRO_MEM(MEM_STWUX, STW, true, true)
  CI_MICRO_MEM(MEM_STBUX, STB, true, true)
  CI_MICRO_MEM(MEM_STHUX, STH, true, true)

  // iCube: fused pairs. Two adjacent micro-ops in ONE record (two 8-byte payloads), so the pair costs
  // one dispatch instead of two; in a flat profile of tiny handlers the dispatch IS most of the cost.
  // Bodies are the very same inline functions the single handlers run. A memory op that cannot take
  // the direct path leaves through a tail call that finishes the pair via CI_SlowMem.
  using Body = void (*)(PowerPC::PowerPCState&, const MicroOpPayload&);
  static constexpr std::size_t kPairSize = 2 * sizeof(MicroOpPayload);
  template <CIMemKind second, bool chain>
  [[gnu::noinline]] static s32 PairSlowSecond(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    CI_SlowMem<second, false, false>(ppc_state, static_cast<const MicroOpPayload*>(payload)[1]);
    CI_CHAIN_EXIT(chain, payload, kPairSize);
  }
  template <CIMemKind first, Body second, bool chain>
  [[gnu::noinline]] static s32 PairSlowFirstThen(PowerPC::PowerPCState& ppc_state,
                                                 const void* payload)
  {
    const auto* const p = static_cast<const MicroOpPayload*>(payload);
    CI_SlowMem<first, false, false>(ppc_state, p[0]);
    second(ppc_state, p[1]);
    CI_CHAIN_EXIT(chain, payload, kPairSize);
  }
  // Nothing of the pair has run yet. The second access gets the direct path again if it can.
  template <CIMemKind first, CIMemKind second, bool chain>
  [[gnu::noinline]] static s32 PairSlowFirstThenMem(PowerPC::PowerPCState& ppc_state,
                                                    const void* payload)
  {
    const auto* const p = static_cast<const MicroOpPayload*>(payload);
    CI_SlowMem<first, false, false>(ppc_state, p[0]);
    if (!CI_MicroMemAccess<second, false, false>(ppc_state, p[1]))
      CI_SlowMem<second, false, false>(ppc_state, p[1]);
    CI_CHAIN_EXIT(chain, payload, kPairSize);
  }

  template <Body first, Body second, bool chain>
  static s32 PairAA(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const auto* const p = static_cast<const MicroOpPayload*>(payload);
    first(ppc_state, p[0]);
    second(ppc_state, p[1]);
    CI_CHAIN_EXIT(chain, payload, kPairSize);
  }
  template <Body first, CIMemKind second, bool chain>
  static s32 PairAM(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const auto* const p = static_cast<const MicroOpPayload*>(payload);
    first(ppc_state, p[0]);
    if (!CI_MicroMemAccess<second, false, false>(ppc_state, p[1])) [[unlikely]]
      CI_MUSTTAIL return PairSlowSecond<second, chain>(ppc_state, payload);
    CI_CHAIN_EXIT(chain, payload, kPairSize);
  }
  template <CIMemKind first, Body second, bool chain>
  static s32 PairMA(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const auto* const p = static_cast<const MicroOpPayload*>(payload);
    if (!CI_MicroMemAccess<first, false, false>(ppc_state, p[0])) [[unlikely]]
      CI_MUSTTAIL return PairSlowFirstThen<first, second, chain>(ppc_state, payload);
    second(ppc_state, p[1]);
    CI_CHAIN_EXIT(chain, payload, kPairSize);
  }
  template <CIMemKind first, CIMemKind second, bool chain>
  static s32 PairMM(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    const auto* const p = static_cast<const MicroOpPayload*>(payload);
    if (!CI_MicroMemAccess<first, false, false>(ppc_state, p[0])) [[unlikely]]
      CI_MUSTTAIL return PairSlowFirstThenMem<first, second, chain>(ppc_state, payload);
    if (!CI_MicroMemAccess<second, false, false>(ppc_state, p[1])) [[unlikely]]
      CI_MUSTTAIL return PairSlowSecond<second, chain>(ppc_state, payload);
    CI_CHAIN_EXIT(chain, payload, kPairSize);
  }
  // Null when (a, b) is not a fused pair.
  static AnyCallback GetPair(MicroOpCode a, MicroOpCode b, bool chain);

  // The memory micro-op cannot take the direct path: CI_SlowMem, then carry on. Same signature, so
  // both hops are tail calls and the hot handlers never make a call.
  template <CIMemKind kind, bool indexed, bool update, bool chain>
  [[gnu::noinline]] static s32 MemSlow(PowerPC::PowerPCState& ppc_state, const void* payload)
  {
    CI_SlowMem<kind, indexed, update>(ppc_state, *static_cast<const MicroOpPayload*>(payload));
    CI_MICRO_NEXT();
  }
};

#undef CI_MICRO_MEM
#undef CI_MICRO_NEXT

const CachedInterpreter::AnyCallback
    CachedInterpreter::MicroOpHandlers::table[2][static_cast<size_t>(MicroOpCode::COUNT)] = {
        {
            &MicroOpHandlers::CONST32<false>,
            &MicroOpHandlers::CONST32_ADDRA<false>,
            &MicroOpHandlers::ADDI<false>,
            &MicroOpHandlers::ADDIS<false>,
            &MicroOpHandlers::ORI<false>,
            &MicroOpHandlers::ORIS<false>,
            &MicroOpHandlers::XORI<false>,
            &MicroOpHandlers::XORIS<false>,
            &MicroOpHandlers::ANDI<false>,
            &MicroOpHandlers::ANDIS<false>,
            &MicroOpHandlers::RLWINM_IMM<false>,
            &MicroOpHandlers::AND_RR<false>,
            &MicroOpHandlers::OR_RR<false>,
            &MicroOpHandlers::XOR_RR<false>,
            &MicroOpHandlers::RLWIMI_IMM<false>,
            &MicroOpHandlers::RLWNM_VAR<false>,
            &MicroOpHandlers::ANDC_RR<false>,
            &MicroOpHandlers::ORC_RR<false>,
            &MicroOpHandlers::NAND_RR<false>,
            &MicroOpHandlers::NOR_RR<false>,
            &MicroOpHandlers::EQV_RR<false>,
            &MicroOpHandlers::CNTLZW<false>,
            &MicroOpHandlers::EXTSB<false>,
            &MicroOpHandlers::EXTSH<false>,
            &MicroOpHandlers::SLW_VAR<false>,
            &MicroOpHandlers::SRW_VAR<false>,
            &MicroOpHandlers::SRAW_VAR<false>,
            &MicroOpHandlers::SRAWI_IMM<false>,
            &MicroOpHandlers::ADD_RR<false>,
            &MicroOpHandlers::ADDC_RR<false>,
            &MicroOpHandlers::ADDE_RR<false>,
            &MicroOpHandlers::ADDME<false>,
            &MicroOpHandlers::ADDZE<false>,
            &MicroOpHandlers::SUBF_RR<false>,
            &MicroOpHandlers::SUBFC_RR<false>,
            &MicroOpHandlers::SUBFE_RR<false>,
            &MicroOpHandlers::SUBFME<false>,
            &MicroOpHandlers::SUBFZE<false>,
            &MicroOpHandlers::CMP_S_RR<false>,
            &MicroOpHandlers::CMPL_U_RR<false>,
            &MicroOpHandlers::CMP_S_IMM<false>,
            &MicroOpHandlers::CMPL_U_IMM<false>,
            &MicroOpHandlers::MULLI<false>,
            &MicroOpHandlers::SUBFIC<false>,
            &MicroOpHandlers::ADDIC<false>,
            &MicroOpHandlers::NEG<false>,
            &MicroOpHandlers::MULLW<false>,
            &MicroOpHandlers::MULHW<false>,
            &MicroOpHandlers::MULHWU<false>,
            &MicroOpHandlers::DIVW<false>,
            &MicroOpHandlers::DIVWU<false>,
            &MicroOpHandlers::MFSPR_RAW<false>,
            &MicroOpHandlers::MTSPR_RAW<false>,
            &MicroOpHandlers::ADD_IMM32<false>,
            &MicroOpHandlers::CONST_SPR<false>,
            &MicroOpHandlers::MEM_LWZ<false>,
            &MicroOpHandlers::MEM_LBZ<false>,
            &MicroOpHandlers::MEM_LHZ<false>,
            &MicroOpHandlers::MEM_LHA<false>,
            &MicroOpHandlers::MEM_STW<false>,
            &MicroOpHandlers::MEM_STB<false>,
            &MicroOpHandlers::MEM_STH<false>,
            &MicroOpHandlers::MEM_LWZX<false>,
            &MicroOpHandlers::MEM_LBZX<false>,
            &MicroOpHandlers::MEM_LHZX<false>,
            &MicroOpHandlers::MEM_LHAX<false>,
            &MicroOpHandlers::MEM_STWX<false>,
            &MicroOpHandlers::MEM_STBX<false>,
            &MicroOpHandlers::MEM_STHX<false>,
            &MicroOpHandlers::MEM_LWZU<false>,
            &MicroOpHandlers::MEM_LBZU<false>,
            &MicroOpHandlers::MEM_LHZU<false>,
            &MicroOpHandlers::MEM_LHAU<false>,
            &MicroOpHandlers::MEM_STWU<false>,
            &MicroOpHandlers::MEM_STBU<false>,
            &MicroOpHandlers::MEM_STHU<false>,
            &MicroOpHandlers::MEM_LWZUX<false>,
            &MicroOpHandlers::MEM_LBZUX<false>,
            &MicroOpHandlers::MEM_LHZUX<false>,
            &MicroOpHandlers::MEM_LHAUX<false>,
            &MicroOpHandlers::MEM_STWUX<false>,
            &MicroOpHandlers::MEM_STBUX<false>,
            &MicroOpHandlers::MEM_STHUX<false>,
            &MicroOpHandlers::NOP<false>,
        },
        {
            &MicroOpHandlers::CONST32<true>,
            &MicroOpHandlers::CONST32_ADDRA<true>,
            &MicroOpHandlers::ADDI<true>,
            &MicroOpHandlers::ADDIS<true>,
            &MicroOpHandlers::ORI<true>,
            &MicroOpHandlers::ORIS<true>,
            &MicroOpHandlers::XORI<true>,
            &MicroOpHandlers::XORIS<true>,
            &MicroOpHandlers::ANDI<true>,
            &MicroOpHandlers::ANDIS<true>,
            &MicroOpHandlers::RLWINM_IMM<true>,
            &MicroOpHandlers::AND_RR<true>,
            &MicroOpHandlers::OR_RR<true>,
            &MicroOpHandlers::XOR_RR<true>,
            &MicroOpHandlers::RLWIMI_IMM<true>,
            &MicroOpHandlers::RLWNM_VAR<true>,
            &MicroOpHandlers::ANDC_RR<true>,
            &MicroOpHandlers::ORC_RR<true>,
            &MicroOpHandlers::NAND_RR<true>,
            &MicroOpHandlers::NOR_RR<true>,
            &MicroOpHandlers::EQV_RR<true>,
            &MicroOpHandlers::CNTLZW<true>,
            &MicroOpHandlers::EXTSB<true>,
            &MicroOpHandlers::EXTSH<true>,
            &MicroOpHandlers::SLW_VAR<true>,
            &MicroOpHandlers::SRW_VAR<true>,
            &MicroOpHandlers::SRAW_VAR<true>,
            &MicroOpHandlers::SRAWI_IMM<true>,
            &MicroOpHandlers::ADD_RR<true>,
            &MicroOpHandlers::ADDC_RR<true>,
            &MicroOpHandlers::ADDE_RR<true>,
            &MicroOpHandlers::ADDME<true>,
            &MicroOpHandlers::ADDZE<true>,
            &MicroOpHandlers::SUBF_RR<true>,
            &MicroOpHandlers::SUBFC_RR<true>,
            &MicroOpHandlers::SUBFE_RR<true>,
            &MicroOpHandlers::SUBFME<true>,
            &MicroOpHandlers::SUBFZE<true>,
            &MicroOpHandlers::CMP_S_RR<true>,
            &MicroOpHandlers::CMPL_U_RR<true>,
            &MicroOpHandlers::CMP_S_IMM<true>,
            &MicroOpHandlers::CMPL_U_IMM<true>,
            &MicroOpHandlers::MULLI<true>,
            &MicroOpHandlers::SUBFIC<true>,
            &MicroOpHandlers::ADDIC<true>,
            &MicroOpHandlers::NEG<true>,
            &MicroOpHandlers::MULLW<true>,
            &MicroOpHandlers::MULHW<true>,
            &MicroOpHandlers::MULHWU<true>,
            &MicroOpHandlers::DIVW<true>,
            &MicroOpHandlers::DIVWU<true>,
            &MicroOpHandlers::MFSPR_RAW<true>,
            &MicroOpHandlers::MTSPR_RAW<true>,
            &MicroOpHandlers::ADD_IMM32<true>,
            &MicroOpHandlers::CONST_SPR<true>,
            &MicroOpHandlers::MEM_LWZ<true>,
            &MicroOpHandlers::MEM_LBZ<true>,
            &MicroOpHandlers::MEM_LHZ<true>,
            &MicroOpHandlers::MEM_LHA<true>,
            &MicroOpHandlers::MEM_STW<true>,
            &MicroOpHandlers::MEM_STB<true>,
            &MicroOpHandlers::MEM_STH<true>,
            &MicroOpHandlers::MEM_LWZX<true>,
            &MicroOpHandlers::MEM_LBZX<true>,
            &MicroOpHandlers::MEM_LHZX<true>,
            &MicroOpHandlers::MEM_LHAX<true>,
            &MicroOpHandlers::MEM_STWX<true>,
            &MicroOpHandlers::MEM_STBX<true>,
            &MicroOpHandlers::MEM_STHX<true>,
            &MicroOpHandlers::MEM_LWZU<true>,
            &MicroOpHandlers::MEM_LBZU<true>,
            &MicroOpHandlers::MEM_LHZU<true>,
            &MicroOpHandlers::MEM_LHAU<true>,
            &MicroOpHandlers::MEM_STWU<true>,
            &MicroOpHandlers::MEM_STBU<true>,
            &MicroOpHandlers::MEM_STHU<true>,
            &MicroOpHandlers::MEM_LWZUX<true>,
            &MicroOpHandlers::MEM_LBZUX<true>,
            &MicroOpHandlers::MEM_LHZUX<true>,
            &MicroOpHandlers::MEM_LHAUX<true>,
            &MicroOpHandlers::MEM_STWUX<true>,
            &MicroOpHandlers::MEM_STBUX<true>,
            &MicroOpHandlers::MEM_STHUX<true>,
            &MicroOpHandlers::NOP<true>,
        },
};

// The ops that take part in fused pairs: the hottest simple ops and the plain D-form loads/stores.
// (Two copies of each list: the preprocessor will not expand a macro inside itself.)
#define CI_PAIR_ALU_1(X, ...)                                                                      \
  X(CONST32, __VA_ARGS__) X(ADD_IMM32, __VA_ARGS__) X(RLWINM_IMM, __VA_ARGS__)                     \
  X(OR_RR, __VA_ARGS__) X(ADD_RR, __VA_ARGS__) X(MFSPR_RAW, __VA_ARGS__)                           \
  X(MTSPR_RAW, __VA_ARGS__) X(CONST_SPR, __VA_ARGS__)
#define CI_PAIR_ALU_2(X, ...)                                                                      \
  X(CONST32, __VA_ARGS__) X(ADD_IMM32, __VA_ARGS__) X(RLWINM_IMM, __VA_ARGS__)                     \
  X(OR_RR, __VA_ARGS__) X(ADD_RR, __VA_ARGS__) X(MFSPR_RAW, __VA_ARGS__)                           \
  X(MTSPR_RAW, __VA_ARGS__) X(CONST_SPR, __VA_ARGS__)
#define CI_PAIR_MEM_1(X, ...)                                                                      \
  X(LWZ, __VA_ARGS__) X(STW, __VA_ARGS__) X(LBZ, __VA_ARGS__) X(STB, __VA_ARGS__)
#define CI_PAIR_MEM_2(X, ...)                                                                      \
  X(LWZ, __VA_ARGS__) X(STW, __VA_ARGS__) X(LBZ, __VA_ARGS__) X(STB, __VA_ARGS__)

CachedInterpreter::AnyCallback CachedInterpreter::MicroOpHandlers::GetPair(MicroOpCode a,
                                                                           MicroOpCode b, bool chain)
{
#define CI_PICK(FORM, ...)                                                                         \
  return chain ? AnyCallback{FORM<__VA_ARGS__, true>} : AnyCallback{FORM<__VA_ARGS__, false>};
#define CI_CELL_AA(B, A)                                                                           \
  if (a == MicroOpCode::A && b == MicroOpCode::B)                                                  \
    CI_PICK(PairAA, &A##_body, &B##_body)
#define CI_ROW_AA(A, ...) CI_PAIR_ALU_2(CI_CELL_AA, A)
  CI_PAIR_ALU_1(CI_ROW_AA)
#define CI_CELL_AM(B, A)                                                                           \
  if (a == MicroOpCode::A && b == MicroOpCode::MEM_##B)                                            \
    CI_PICK(PairAM, &A##_body, CIMemKind::B)
#define CI_ROW_AM(A, ...) CI_PAIR_MEM_2(CI_CELL_AM, A)
  CI_PAIR_ALU_1(CI_ROW_AM)
#define CI_CELL_MA(B, A)                                                                           \
  if (a == MicroOpCode::MEM_##A && b == MicroOpCode::B)                                            \
    CI_PICK(PairMA, CIMemKind::A, &B##_body)
#define CI_ROW_MA(A, ...) CI_PAIR_ALU_2(CI_CELL_MA, A)
  CI_PAIR_MEM_1(CI_ROW_MA)
#define CI_CELL_MM(B, A)                                                                           \
  if (a == MicroOpCode::MEM_##A && b == MicroOpCode::MEM_##B)                                      \
    CI_PICK(PairMM, CIMemKind::A, CIMemKind::B)
#define CI_ROW_MM(A, ...) CI_PAIR_MEM_2(CI_CELL_MM, A)
  CI_PAIR_MEM_1(CI_ROW_MM)
#undef CI_ROW_MM
#undef CI_CELL_MM
#undef CI_ROW_MA
#undef CI_CELL_MA
#undef CI_ROW_AM
#undef CI_CELL_AM
#undef CI_ROW_AA
#undef CI_CELL_AA
#undef CI_PICK
  return nullptr;
}

std::vector<CachedInterpreter::AnyCallback> CachedInterpreter::GetMicroOpPairCallbacks()
{
  std::vector<AnyCallback> callbacks;
  for (u32 a = 0; a < static_cast<u32>(MicroOpCode::COUNT); ++a)
  {
    for (u32 b = 0; b < static_cast<u32>(MicroOpCode::COUNT); ++b)
    {
      for (const bool chain : {false, true})
      {
        if (const AnyCallback pair = MicroOpHandlers::GetPair(static_cast<MicroOpCode>(a),
                                                              static_cast<MicroOpCode>(b), chain))
        {
          callbacks.push_back(pair);
        }
      }
    }
  }
  return callbacks;
}

std::span<const CachedInterpreter::AnyCallback> CachedInterpreter::GetMicroOpCallbacks()
{
  return {MicroOpHandlers::table[0], 2 * static_cast<size_t>(MicroOpCode::COUNT)};
}

// Runs a packed run outside the tape (the fusion validate harness): the same handlers, unchained, one
// after the other. Their return value (a tape distance) is meaningless here and ignored.
void CachedInterpreter::RunMicroOps(PowerPC::PowerPCState& ppc_state,
                                    const ExecuteMicroOpsOperands& operands)
{
  for (u32 i = 0; i < operands.count; ++i)
  {
    const MicroOp& op = operands.ops[i];
    const MicroOpPayload record = {op.rd, op.ra, op.rb, op.rc, op.imm};
    MicroOpHandlers::table[0][static_cast<size_t>(op.op)](ppc_state, &record);
  }
}

// iCube: paired-single sequence fusion (MAIN_CIR_MICROOP_FUSION extension). Invokes the same
// Interpreter:: handlers the generic path would, in program order, with one callback overhead.
template <bool write_pc>
s32 CachedInterpreter::ExecuteFusedPsqSeq(PowerPC::PowerPCState& ppc_state,
                                          const ExecuteFusedPsqSeqOperands& operands)
{
  if constexpr (write_pc)
  {
    ppc_state.pc = operands.current_pc;
    ppc_state.npc = operands.current_pc + 4;
  }

  // Every instruction of the run executes, unconditionally. These runs are only emitted in DoJit's
  // memcheck-off / fp-exceptions-off branch, where the unfused form of each instruction is a plain
  // Interpret record that checks nothing, so none of them can raise a DSI or program exception that
  // would have to stop the run. This loop used to `break` on `ppc_state.Exceptions != 0`, which is
  // also true while a decrementer or external interrupt is merely PENDING (raised asynchronously,
  // and left set until the next block boundary or until the guest re-enables MSR.EE). A run that
  // started in that window executed its first instruction and silently skipped the ps_mul / ps_madd
  // behind it: a matrix-vector product with terms missing. That was the single-frame background
  // dropouts in New Super Mario Bros. Wii and Paper Mario TTYD, and Kirby Air Ride's
  // `vlAbs(&param->up)>Epsilon` camera assertion.
  for (u32 k = 0; k < operands.count; ++k)
  {
    const UGeckoInstruction inst = operands.inst[k];
    const auto func = Interpreter::GetInterpreterOp(inst);
    func(operands.interpreter, inst);
  }

  return sizeof(AnyCallback) + sizeof(operands);
}

// iCube: gather-pipe copy fusion (MAIN_CIR_GP_COPY_FUSION). See the payload contract in the header.
//
// Correctness, in the order the guards are written:
//   * The store address is classified ONCE, by the same CI_IsGatherPipeWrite the unfused store uses,
//     which is MMU::WriteToHardware's own test (BAT-translate under MSR.DR — an emit-time constant
//     for this path — then the masked physical compare). rb is not written by the run, so the store
//     EA is the same for all `count` stores: one classification is all of them.
//   * The whole load span [load_min, load_max] must resolve inside ONE mapped BAT page. ra is not
//     written by the run either, so every load in the run is inside that page.
//   * Once both hold, no instruction in the run can fault: a gather-pipe store never raises a DSI
//     (it does not reach the MMIO/unmapped path at all) and every load is inside a mapped page. That
//     is what makes it safe to run the whole record without a per-instruction exception check —
//     exactly the property the guards are there to establish. If either guard fails, NOTHING has
//     happened yet and the pairs run one at a time through the unchanged micro-op handlers, so a
//     faulting store faults at its own instruction with the same state as unfused.
//   * The pipe's side effects are NOT batched: CI_GatherPipeCopyBytes appends one byte at a time and
//     runs the burst check at the identical store boundaries (see its comment).
template <bool write_pc>
s32 CachedInterpreter::ExecuteFusedGpCopy(PowerPC::PowerPCState& ppc_state,
                                          const ExecuteFusedGpCopyOperands& operands)
{
  static_assert(sizeof(ExecuteFusedGpCopyOperands) % alignof(AnyCallback) == 0,
                "a record payload must keep the tape callback-aligned");
  static_assert(std::is_trivially_copyable_v<ExecuteFusedGpCopyOperands>);
  if constexpr (write_pc)
  {
    ppc_state.pc = operands.current_pc;
    ppc_state.npc = operands.current_pc + 4;
  }

  const u32 store_ea = ppc_state.gpr[operands.rb] + static_cast<u32>(s32{operands.store_off});
  const u32 load_base = ppc_state.gpr[operands.ra];
  const u32 span_first = load_base + static_cast<u32>(s32{operands.load_min});
  const u32 span_last = load_base + static_cast<u32>(s32{operands.load_max});
  const u8* const page = CI_PagePtr(ppc_state, span_first);
  if (page == nullptr ||
      (span_first >> PowerPC::BAT_INDEX_SHIFT) != (span_last >> PowerPC::BAT_INDEX_SHIFT) ||
      !CI_IsGatherPipeWrite(ppc_state, store_ea)) [[unlikely]]
  {
    if (s_cir_profile) [[unlikely]]
      ++s_gp_fused_fallbacks;
    for (u32 k = 0; k < operands.count; ++k)
    {
      const MicroOpPayload load{operands.dest[k], operands.ra, 0, 0,
                                CI_MakeDForm(34, operands.dest[k], operands.ra,
                                             operands.load_off[k])};
      if (!CI_MicroMemAccess<CIMemKind::LBZ, false, false>(ppc_state, load)) [[unlikely]]
        CI_SlowMem<CIMemKind::LBZ, false, false>(ppc_state, load);
      const MicroOpPayload store{operands.dest[k], operands.rb, 0, 0,
                                 CI_MakeDForm(38, operands.dest[k], operands.rb,
                                              operands.store_off)};
      if (!CI_MicroMemAccess<CIMemKind::STB, false, false>(ppc_state, store)) [[unlikely]]
        CI_SlowMem<CIMemKind::STB, false, false>(ppc_state, store);
    }
    return sizeof(AnyCallback) + sizeof(operands);
  }

  if (s_cir_profile) [[unlikely]]
  {
    ++s_gp_fused_runs;
    s_gp_fused_pairs += operands.count;
  }
  CI_GatherPipeCopyBytes(ppc_state, page, load_base, operands.load_off, operands.dest,
                         operands.count, [] { s_gpfifo->FastCheckGatherPipe(); });
  return sizeof(AnyCallback) + sizeof(operands);
}

// iCube WIN#2 validate (MAIN_CIR_MICROOP_FUSION_VALIDATE). Direct analogue of InterpretSpecialized's
// double-run ALU validate (see ~line 680): the reference here is the REAL generic Interpreter:: handlers
// for the ORIGINAL consumed instructions — NOT the MicroOps — so it catches the case where the fused
// handler's hand-rolled CR0/XER/GPR math diverges from the true interpreter (the Luigi's-Mansion class).
// All packed ops are pure-register (is_simple_mop excludes FL_LOADSTORE/FL_USE_FPU), so double-running
// is side-effect-safe. Run order mirrors specialized: snapshot -> generic reference on live -> capture
// -> restore -> fused dispatch (the SHIPPING path, committed last) -> capture -> assert-compare.
template <bool write_pc>
s32 CachedInterpreter::ExecuteMicroOpsValidate(PowerPC::PowerPCState& ppc_state,
                                               const ExecuteMicroOpsValidateOperands& operands)
{
  const s32 validate_distance = sizeof(AnyCallback) + sizeof(operands);

  // Snapshot the full validated state set (same set the specialized ALU validate uses).
  std::array<u32, 32> saved_gpr;
  std::array<u64, 8> saved_cr;
  std::copy(std::begin(ppc_state.gpr), std::end(ppc_state.gpr), saved_gpr.begin());
  std::copy(std::begin(ppc_state.cr.fields), std::end(ppc_state.cr.fields), saved_cr.begin());
  const u8 saved_xer_ca = ppc_state.xer_ca;
  const u8 saved_xer_so_ov = ppc_state.xer_so_ov;
  const u32 saved_pc = ppc_state.pc;
  const u32 saved_npc = ppc_state.npc;
  const u32 saved_exceptions = ppc_state.Exceptions;

  // GENERIC REFERENCE RUN on the live state: the actual Interpreter:: handlers for the original
  // consumed instructions, in program order. write_pc mirrors Interpret<write_pc> (pc/npc set ONCE at
  // the block-start contract, exactly as the fused CI_SetPCForMicroOps does — not per sub-op).
  if constexpr (write_pc)
  {
    ppc_state.pc = operands.current_pc;
    ppc_state.npc = operands.current_pc + 4;
  }
  for (u32 k = 0; k < operands.generic_count; ++k)
    operands.generic_func[k](*operands.interpreter, operands.generic_inst[k]);

  std::array<u32, 32> generic_gpr;
  std::array<u64, 8> generic_cr;
  std::copy(std::begin(ppc_state.gpr), std::end(ppc_state.gpr), generic_gpr.begin());
  std::copy(std::begin(ppc_state.cr.fields), std::end(ppc_state.cr.fields), generic_cr.begin());
  const u8 generic_xer_ca = ppc_state.xer_ca;
  const u8 generic_xer_so_ov = ppc_state.xer_so_ov;
  const u32 generic_pc = ppc_state.pc;
  const u32 generic_npc = ppc_state.npc;
  const u32 generic_exceptions = ppc_state.Exceptions;

  // Restore the pre-run state (including Exceptions) so the fused run starts from identical inputs.
  std::copy(saved_gpr.begin(), saved_gpr.end(), std::begin(ppc_state.gpr));
  std::copy(saved_cr.begin(), saved_cr.end(), std::begin(ppc_state.cr.fields));
  ppc_state.xer_ca = saved_xer_ca;
  ppc_state.xer_so_ov = saved_xer_so_ov;
  ppc_state.pc = saved_pc;
  ppc_state.npc = saved_npc;
  ppc_state.Exceptions = saved_exceptions;

  // FUSED RUN — the SHIPPING path, run LAST so its result is what stays committed (exactly as the
  // specialized validate leaves the specialized result committed). Reuse the real ExecuteMicroOps by
  // forwarding the fused half of the payload, so the dispatch under test is byte-identical to ship.
  ExecuteMicroOpsOperands fused{};
  fused.count = operands.count;
  fused.current_pc = operands.current_pc;
  std::copy(std::begin(operands.ops), std::begin(operands.ops) + operands.count, std::begin(fused.ops));
  CI_SetPCForMicroOps<write_pc>(ppc_state, fused.current_pc);
  RunMicroOps(ppc_state, fused);

  std::array<u32, 32> fused_gpr;
  std::array<u64, 8> fused_cr;
  std::copy(std::begin(ppc_state.gpr), std::end(ppc_state.gpr), fused_gpr.begin());
  std::copy(std::begin(ppc_state.cr.fields), std::end(ppc_state.cr.fields), fused_cr.begin());

  ASSERT_MSG(DYNA_REC, fused_gpr == generic_gpr,
             "CIR micro-op fusion GPR mismatch at pc {:#x} (count={}, generic_count={})",
             operands.current_pc, operands.count, operands.generic_count);
  // iCube: compare CR field-by-field, EXCLUDING any fields the packer dead-flag-eliminated
  // (MAIN_CIR_DEAD_FLAG_ELIM). Those fields are computed by the generic reference (original Rc-set
  // instructions) but deliberately skipped by the fused run, and PPCAnalyst proved them dead — so a
  // difference there is expected. elim_cr_mask is zero when dead-flag-elim is off, making this the
  // identical all-8-field compare as before. A divergence in any NON-eliminated (live) field still fires.
  const u8 elim_cr_mask = static_cast<u8>(operands.elim_cr_mask);
  for (u32 k = 0; k < 8; ++k)
  {
    if ((elim_cr_mask >> k) & 1u)
      continue;
    ASSERT_MSG(DYNA_REC, fused_cr[k] == generic_cr[k],
               "CIR micro-op fusion CR{} mismatch at pc {:#x} (fused={:#x} vs generic={:#x}, "
               "elim_mask={:#04x})",
               k, operands.current_pc, fused_cr[k], generic_cr[k], elim_cr_mask);
  }
  ASSERT_MSG(DYNA_REC,
             ppc_state.xer_ca == generic_xer_ca && ppc_state.xer_so_ov == generic_xer_so_ov,
             "CIR micro-op fusion XER mismatch at pc {:#x}", operands.current_pc);
  ASSERT_MSG(DYNA_REC, ppc_state.pc == generic_pc && ppc_state.npc == generic_npc,
             "CIR micro-op fusion PC/NPC mismatch at pc {:#x}", operands.current_pc);
  ASSERT_MSG(DYNA_REC, ppc_state.Exceptions == generic_exceptions,
             "CIR micro-op fusion Exceptions mismatch at pc {:#x} ({:#x} vs generic {:#x})",
             operands.current_pc, ppc_state.Exceptions, generic_exceptions);

  return validate_distance;
}

template <bool write_pc>
s32 CachedInterpreter::ExecuteMicroOpsValidate(std::ostream& stream,
                                               const ExecuteMicroOpsValidateOperands& operands)
{
  fmt::print(stream, "MicroOpsValidate (count={}, generic_count={}) at PC={:#010x}\n", operands.count,
             operands.generic_count, operands.current_pc);
  return sizeof(AnyCallback) + sizeof(operands);
}

// iCube: dead CR-flag elimination validate (MAIN_CIR_DEAD_FLAG_ELIM_VALIDATE). Direct analogue of the
// micro-op fusion / specialized-ops double-run, specialized to the single-op flag-skip transform. The
// transform only ever clears the Rc bit on an op whose ENTIRE crOut PPCAnalyst proved discardable; this
// harness double-runs the op (reference Rc-set CR vs eliminated Rc-cleared) and asserts every CR field
// OUTSIDE that crOut mask — i.e. every LIVE field read by the block continuation — is byte-identical.
// Run order mirrors the other validates: snapshot -> reference on live -> capture -> restore -> eliminated
// (the SHIPPING path, committed last) -> capture -> assert. GPR/XER/pc/npc/Exceptions are identical by
// construction (Rc 0/1 select the same opcode-keyed handler and the same GPR/XER math), so the diff is
// scoped to CR — the only field the transform touches. write_pc mirrors Interpret<write_pc>.
template <bool write_pc>
s32 CachedInterpreter::InterpretDeadFlagValidate(PowerPC::PowerPCState& ppc_state,
                                                 const InterpretDeadFlagValidateOperands& operands)
{
  const s32 validate_distance = sizeof(AnyCallback) + sizeof(operands);

  if constexpr (write_pc)
  {
    ppc_state.pc = operands.current_pc;
    ppc_state.npc = operands.current_pc + 4;
  }

  // Snapshot the CR (the only field the transform can perturb) plus the bookkeeping the reference run
  // mutates, so the eliminated run starts from byte-identical inputs.
  std::array<u64, 8> saved_cr;
  std::copy(std::begin(ppc_state.cr.fields), std::end(ppc_state.cr.fields), saved_cr.begin());
  std::array<u32, 32> saved_gpr;
  std::copy(std::begin(ppc_state.gpr), std::end(ppc_state.gpr), saved_gpr.begin());
  const u8 saved_xer_ca = ppc_state.xer_ca;
  const u8 saved_xer_so_ov = ppc_state.xer_so_ov;
  const u32 saved_pc = ppc_state.pc;
  const u32 saved_npc = ppc_state.npc;
  const u32 saved_exceptions = ppc_state.Exceptions;

  // REFERENCE RUN: the ORIGINAL (Rc-set) instruction, so the genuine CR result is computed.
  operands.func(operands.interpreter, operands.ref_inst);
  std::array<u64, 8> ref_cr;
  std::copy(std::begin(ppc_state.cr.fields), std::end(ppc_state.cr.fields), ref_cr.begin());

  // Restore to the pre-run state so the eliminated run sees identical inputs.
  std::copy(saved_cr.begin(), saved_cr.end(), std::begin(ppc_state.cr.fields));
  std::copy(saved_gpr.begin(), saved_gpr.end(), std::begin(ppc_state.gpr));
  ppc_state.xer_ca = saved_xer_ca;
  ppc_state.xer_so_ov = saved_xer_so_ov;
  ppc_state.pc = saved_pc;
  ppc_state.npc = saved_npc;
  ppc_state.Exceptions = saved_exceptions;

  // ELIMINATED RUN — the SHIPPING path, run LAST so its result stays committed. operands.inst already has
  // the Rc bit cleared, so the dead CR field(s) are NOT computed.
  operands.func(operands.interpreter, operands.inst);

  // Assert every CR field OUTSIDE the eliminated mask (the live/continuation-read fields) matches the
  // reference. The masked fields are exactly op.crOut, all proven discardable, so a divergence there is
  // expected and ignored; a divergence ANYWHERE else means a live flag was wrongly eliminated.
  const u8 elim_mask = operands.elim_cr_mask;
  for (u32 k = 0; k < 8; ++k)
  {
    if ((elim_mask >> k) & 1u)
      continue;  // this field was eliminated on purpose (proven dead) — allowed to differ
    ASSERT_MSG(DYNA_REC, ppc_state.cr.fields[k] == ref_cr[k],
               "CIR dead-flag-elim LIVE CR{} divergence at pc {:#010x} (elim={:#x} vs ref={:#x}, "
               "elim_mask={:#04x})",
               k, operands.current_pc, ppc_state.cr.fields[k], ref_cr[k], elim_mask);
  }

  return validate_distance;
}

template <bool write_pc>
s32 CachedInterpreter::InterpretDeadFlagValidate(std::ostream& stream,
                                                 const InterpretDeadFlagValidateOperands& operands)
{
  fmt::print(stream, "InterpretDeadFlagValidate(elim_mask={:#04x}) at PC={:#010x}\n",
             operands.elim_cr_mask, operands.current_pc);
  return sizeof(AnyCallback) + sizeof(operands);
}

// iCube: RAII guard for the dead-FPRF elimination hint. Sets PowerPC::SetDeadFPRFElimHint(true) on entry
// and unconditionally restores it to false on scope exit, so even if the handler throws/early-returns
// through a CheckExceptions path the hint can never be stranded true into the next op. Single CPU thread,
// so no re-entrancy; this is cheap insurance against a stuck-true corrupting every subsequent FP op.
namespace
{
struct DeadFPRFHintGuard
{
  DeadFPRFHintGuard() { PowerPC::SetDeadFPRFElimHint(true); }
  ~DeadFPRFHintGuard() { PowerPC::SetDeadFPRFElimHint(false); }
  DeadFPRFHintGuard(const DeadFPRFHintGuard&) = delete;
  DeadFPRFHintGuard& operator=(const DeadFPRFHintGuard&) = delete;
};
}  // namespace

// iCube: dead-FPRF elimination (MAIN_CIR_DEAD_FPRF_ELIM). Identical to Interpret<write_pc> except the
// handler runs inside the DeadFPRFHintGuard window, so UpdateFPRFSingle/Double early-return and the dead
// FPRF classify is skipped. func is the SAME opcode-keyed handler the generic path would call; the only
// difference is the FPRF write is suppressed. Numeric result / rounding / exceptions / all other FPSCR
// bits are untouched (the helpers do nothing but write FPRF). Off-path never emits this callback.
template <bool write_pc>
s32 CachedInterpreter::InterpretFPRFElim(PowerPC::PowerPCState& ppc_state,
                                         const InterpretOperands& operands)
{
  if constexpr (write_pc)
  {
    ppc_state.pc = operands.current_pc;
    ppc_state.npc = operands.current_pc + 4;
  }
  {
    const DeadFPRFHintGuard guard;
    operands.func(operands.interpreter, operands.inst);
  }
  return sizeof(AnyCallback) + sizeof(operands);
}

// iCube: direct, chain-capable form of InterpretFPRFElim. The old record was written with a plain
// Write, so with dead-FPRF elimination on EVERY qualifying FP op ended the chain and went back through
// the executor, and it called the handler through a pointer.
template <void (*Handler)(Interpreter&, UGeckoInstruction), bool chain>
s32 CachedInterpreter::InterpretDirectNoFPRF(PowerPC::PowerPCState& ppc_state, const void* payload)
{
  const auto& operands = *static_cast<const InterpretOperands*>(payload);
  {
    const DeadFPRFHintGuard guard;
    Handler(operands.interpreter, operands.inst);
  }
  CI_CHAIN_EXIT(chain, payload, sizeof(InterpretOperands));
}

CachedInterpreter::AnyCallback
CachedInterpreter::GetInterpretDirectNoFPRFCallback(void (*func)(Interpreter&, UGeckoInstruction),
                                                    bool chain)
{
#define CIR_NOFPRF_PICK(name)                                                                      \
  if (func == &Interpreter::name)                                                                  \
    return chain ? AnyCallback{InterpretDirectNoFPRF<&Interpreter::name, true>} :                  \
                   AnyCallback{InterpretDirectNoFPRF<&Interpreter::name, false>};
  CIR_SPECIALIZED_FP_ARITH_OPS(CIR_NOFPRF_PICK)
  CIR_SPECIALIZED_PS_ARITH_OPS(CIR_NOFPRF_PICK)
#undef CIR_NOFPRF_PICK
  return nullptr;
}

template <bool write_pc>
s32 CachedInterpreter::InterpretFPRFElim(std::ostream& stream, const InterpretOperands& operands)
{
  fmt::print(stream, "InterpretFPRFElim at PC={:#010x}\n", operands.current_pc);
  return sizeof(AnyCallback) + sizeof(operands);
}

// iCube: dead-FPRF elimination VALIDATE harness (MAIN_CIR_DEAD_FPRF_ELIM_VALIDATE). Double-runs the SAME
// op: first the REFERENCE (hint OFF -> FPRF computed) on the live state, snapshotting the FPRs + full
// FPSCR; then it restores the inputs and runs the ELIMINATED form (hint ON -> FPRF skipped), the SHIPPING
// path committed LAST. It then asserts the FPRs and every FPSCR bit OUTSIDE the FPRF field are byte-
// identical between the two runs — the FPRF field is the ONLY thing the elimination is allowed to perturb.
// A divergence in a result register, an exception/rounding bit, or any non-FPRF FPSCR state means a
// mis-applied elimination (eliminating a live FPRF would NOT be caught here directly — that is caught by
// the analyzer's wantsFPRF liveness — but a transform that wrongly touches non-FPRF state IS caught). The
// op writes only FPRs + FPSCR (compares, which also write CR, are excluded at emit via FL_READ_FPRF), so
// snapshotting GPR/CR/etc. is unnecessary; we still snapshot/restore the few input-affecting scalars the
// reference run could mutate so the eliminated run sees identical inputs. write_pc mirrors Interpret.
template <bool write_pc>
s32 CachedInterpreter::InterpretFPRFElimValidate(PowerPC::PowerPCState& ppc_state,
                                                 const InterpretOperands& operands)
{
  const s32 validate_distance = sizeof(AnyCallback) + sizeof(operands);

  if constexpr (write_pc)
  {
    ppc_state.pc = operands.current_pc;
    ppc_state.npc = operands.current_pc + 4;
  }

  // Snapshot all state the op (or the reference run) can perturb, so the eliminated run starts from
  // byte-identical inputs. FPRs and FPSCR are the op's outputs; pc/npc/Exceptions guard the exception
  // accounting some FP handlers touch.
  std::array<PowerPC::PairedSingle, 32> saved_ps;
  std::copy(std::begin(ppc_state.ps), std::end(ppc_state.ps), saved_ps.begin());
  const u32 saved_fpscr = ppc_state.fpscr.Hex;
  const u32 saved_pc = ppc_state.pc;
  const u32 saved_npc = ppc_state.npc;
  const u32 saved_exceptions = ppc_state.Exceptions;

  // REFERENCE RUN: hint OFF -> the genuine FPRF is computed. Capture the resulting FPRs + FPSCR.
  {
    PowerPC::SetDeadFPRFElimHint(false);
    operands.func(operands.interpreter, operands.inst);
  }
  std::array<PowerPC::PairedSingle, 32> ref_ps;
  std::copy(std::begin(ppc_state.ps), std::end(ppc_state.ps), ref_ps.begin());
  const u32 ref_fpscr = ppc_state.fpscr.Hex;

  // Restore to the pre-run state so the eliminated run sees identical inputs.
  std::copy(saved_ps.begin(), saved_ps.end(), std::begin(ppc_state.ps));
  ppc_state.fpscr.Hex = saved_fpscr;
  ppc_state.pc = saved_pc;
  ppc_state.npc = saved_npc;
  ppc_state.Exceptions = saved_exceptions;

  // ELIMINATED RUN — the SHIPPING path, run LAST so its result stays committed. Hint ON -> FPRF skipped.
  {
    const DeadFPRFHintGuard guard;
    operands.func(operands.interpreter, operands.inst);
  }

  // Assert every FPR matches the reference: the eliminated form must NOT perturb any numeric result.
  for (u32 k = 0; k < 32; ++k)
  {
    ASSERT_MSG(DYNA_REC,
               ppc_state.ps[k].ps0 == ref_ps[k].ps0 && ppc_state.ps[k].ps1 == ref_ps[k].ps1,
               "CIR dead-FPRF-elim FPR{} divergence at pc {:#010x} (elim ps0={:#018x} ps1={:#018x} "
               "vs ref ps0={:#018x} ps1={:#018x})",
               k, operands.current_pc, ppc_state.ps[k].ps0, ppc_state.ps[k].ps1, ref_ps[k].ps0,
               ref_ps[k].ps1);
  }
  // Assert every FPSCR bit OUTSIDE the FPRF field matches the reference. FPRF (bits 12-16) is the ONLY
  // field the elimination is allowed to differ on; a divergence in any other bit (exception/rounding/
  // summary) is a mis-applied transform.
  const u32 elim_fpscr = ppc_state.fpscr.Hex;
  ASSERT_MSG(DYNA_REC, (elim_fpscr & ~FPRF_MASK) == (ref_fpscr & ~FPRF_MASK),
             "CIR dead-FPRF-elim non-FPRF FPSCR divergence at pc {:#010x} (elim={:#010x} vs "
             "ref={:#010x}, FPRF_MASK={:#010x})",
             operands.current_pc, elim_fpscr, ref_fpscr, FPRF_MASK);

  return validate_distance;
}

template <bool write_pc>
s32 CachedInterpreter::InterpretFPRFElimValidate(std::ostream& stream,
                                                 const InterpretOperands& operands)
{
  fmt::print(stream, "InterpretFPRFElimValidate at PC={:#010x}\n", operands.current_pc);
  return sizeof(AnyCallback) + sizeof(operands);
}

s32 CachedInterpreter::HLEFunction(PowerPC::PowerPCState& ppc_state,
                                   const HLEFunctionOperands& operands)
{
  const auto& [system, current_pc, hook_index] = operands;
  ppc_state.pc = current_pc;
  HLE::Execute(Core::CPUThreadGuard{system}, current_pc, hook_index);
  return sizeof(AnyCallback) + sizeof(operands);
}

s32 CachedInterpreter::WriteBrokenBlockNPC(PowerPC::PowerPCState& ppc_state,
                                           const WriteBrokenBlockNPCOperands& operands)
{
  const auto& [current_pc] = operands;
  ppc_state.npc = current_pc;
  return sizeof(AnyCallback) + sizeof(operands);
}

s32 CachedInterpreter::CheckFPU(PowerPC::PowerPCState& ppc_state, const CheckHaltOperands& operands)
{
  const auto& [power_pc, current_pc, downcount] = operands;
  if (!ppc_state.msr.FP)
  {
    ppc_state.pc = current_pc;
    ppc_state.downcount -= downcount;
    ppc_state.Exceptions |= EXCEPTION_FPU_UNAVAILABLE;
    power_pc.CheckExceptions();
    return 0;
  }
  return sizeof(AnyCallback) + sizeof(operands);
}

s32 CachedInterpreter::CheckBreakpoint(PowerPC::PowerPCState& ppc_state,
                                       const CheckHaltOperands& operands)
{
  const auto& [power_pc, current_pc, downcount] = operands;
  ppc_state.pc = current_pc;
  if (power_pc.CheckAndHandleBreakPoints())
  {
    // Accessing PowerPCState through power_pc instead of ppc_state produces better assembly.
    power_pc.GetPPCState().downcount -= downcount;
    return 0;
  }
  return sizeof(AnyCallback) + sizeof(operands);
}

s32 CachedInterpreter::CheckIdle(PowerPC::PowerPCState& ppc_state,
                                 const CheckIdleOperands& operands)
{
  const auto& [core_timing, idle_pc] = operands;
  if (ppc_state.npc == idle_pc)
    core_timing.Idle();
  return sizeof(AnyCallback) + sizeof(operands);
}

template <bool chain>
s32 CachedInterpreter::UpdatePollCounter(PowerPC::PowerPCState& ppc_state, const void* payload)
{
  const auto& operands = *static_cast<const UpdatePollCounterOperands*>(payload);
  const u32 ea = ppc_state.gpr[1] + s32{operands.load.inst.SIMM_16};
  u32& reg = ppc_state.gpr[operands.reg];
  if (ppc_state.msr.LE || ppc_state.Exceptions || CI_IsWriteInhibitedPage(ppc_state, ea) ||
      !CIR::IncrementPollCounter(CI_PagePtr(ppc_state, ea), ea & CI_PAGE_OFFSET_MASK, reg))
  {
    // Preserve the ordinary unchecked handlers, including any MMIO and cold paths.
    LoadStoreFast<CIMemKind::LWZ, false, false, false, false>(ppc_state, &operands.load);
    ++reg;
    LoadStoreFast<CIMemKind::STW, false, false, false, false>(ppc_state, &operands.store);
  }
  CI_CHAIN_EXIT(chain, payload, sizeof(operands));
}

s32 CachedInterpreter::FastForwardGprCountdown(PowerPC::PowerPCState& ppc_state,
                                               const GprCountdownOperands& operands)
{
  if (!PowerPC::PerformanceMonitorActive(ppc_state))
    CIR::AdvanceGprCountdown(ppc_state.gpr[operands.reg], ppc_state.downcount, operands.ticks);
  return sizeof(AnyCallback) + sizeof(operands);
}

template <bool chain>
s32 CachedInterpreter::LoadPsqMatrix(PowerPC::PowerPCState& ppc_state, const void* payload)
{
  const auto& operands = *static_cast<const LoadPsqMatrixOperands*>(payload);
  const UGeckoInstruction first{operands.loads[0]};
  const u32 base = ppc_state.gpr[first.RA];
#if defined(__aarch64__)
  const u8* page = CI_PagePtr(ppc_state, base);
  const u32 offset = base & CI_PAGE_OFFSET_MASK;
  if (page && CIR::MatrixSpan(offset, PowerPC::BAT_PAGE_SIZE, ppc_state.spr[SPR_GQR0],
                              HID2(ppc_state).LSQE && !ppc_state.msr.LE && !ppc_state.Exceptions))
  {
    CIR::LoadMatrix(
        page + offset, [&](u32 i, u64 a, u64 b) { ppc_state.ps[first.FD + i].SetBoth(a, b); },
        ConvertToDouble);
    for (u32 i = 1; i < 8; ++i)
      ppc_state.gpr[UGeckoInstruction{operands.loads[i]}.RA] = base + i * 8;
    CI_CHAIN_EXIT(chain, payload, sizeof(operands));
  }
#endif
  // The span can cross into another mapping or change GQR after compilation.
  // Reproduce the original unchecked sequence, including each address write.
  for (u32 i = 0; i < 8; ++i)
  {
    const UGeckoInstruction inst{operands.loads[i]};
    if (i)
      ppc_state.gpr[inst.RA] = base + i * 8;
    // A synthetic record on the stack has no tape-relative successor. Invoke the
    // ordinary load directly and advance the chain once, from the matrix record.
    Interpreter::GetInterpreterOp(inst)(operands.interpreter, inst);
  }
  CI_CHAIN_EXIT(chain, payload, sizeof(operands));
}

// Fast-forward CTR-only tight idle loops: when at the loop branch PC, charge only complete iterations within the current slice.
s32 CachedInterpreter::FastForwardCtrIdle(PowerPC::PowerPCState& ppc_state,
                                          const CheckCtrIdleOperands& operands)
{
  if (ppc_state.npc == operands.idle_pc && !PowerPC::PerformanceMonitorActive(ppc_state))
    CIR::AdvanceDelay(CTR(ppc_state), ppc_state.downcount, ppc_state.npc,
                      operands.fallthrough_pc, operands.ticks);
  return sizeof(AnyCallback) + sizeof(operands);
}

// iCube: counted-store-loop (memset) fast-path handler (MAIN_CIR_STORE_LOOP_FF). Emitted alongside the
// recognized loop's records, BEFORE the first stb. Runs once on the first dispatch into the block. Bulk-
// fills the first (count-1) strides directly into host RAM after a per-page RAM-not-MMIO contiguity
// guard over the WHOLE filled range, then leaves exactly one iteration (CTR=1, rB at base+(count-1)*M)
// for the real stb/addi/bdnz records to execute — so the final store goes through the genuine faulting
// path and rB/CTR/npc/downcount end EXACTLY as the unfused loop. On ANY guard failure (range not
// contiguous normal RAM, count<=1, overflow) it bails (returns the normal record distance) and the real
// per-store loop runs unchanged, which correctly handles MMIO + per-store faults + CTR-underflow.
namespace
{
// Per-page translation guard: resolve a host pointer for the ENTIRE guest range [base, base+total) and
// require it to be contiguous normal RAM. Walks every page boundary (a guest-virtually contiguous range
// can map to physically discontiguous pages), translating each via MMU::GetTranslatedAddress (which
// honors MSR.DR / BAT / page tables), requiring physical contiguity, then resolving the single host
// pointer for the physical base with a panic-free region pre-check before GetPointerForRange (which
// PanicAlerts on a bad/oversized address). Returns nullptr on ANY failure (MMIO, unmapped, page-cross
// out of RAM, non-contiguous) => caller bails to the per-store records. total must be >= 1.
static u8* ResolveContiguousRamRange(PowerPC::MMU& mmu, Memory::MemoryManager& memory, u32 base,
                                     u32 total)
{
  constexpr u32 kPageSize = 0x1000;  // 4 KiB; conservative page granularity for the contiguity walk.

  // Translate the first byte. nullopt => not mapped for data access (or faults) => bail.
  const std::optional<u32> first_phys_opt = mmu.GetTranslatedAddress(base);
  if (!first_phys_opt)
    return nullptr;
  const u32 first_phys = *first_phys_opt;

  // Walk each subsequent page start, requiring physical contiguity with the first page.
  const u32 last = base + (total - 1);  // inclusive; total>=1 so no underflow
  // Guard against a wrapped range (base + total overflowing the 32-bit guest space).
  if (last < base)
    return nullptr;
  for (u32 page_base = (base & ~(kPageSize - 1)) + kPageSize; page_base != 0 && page_base <= last;
       page_base += kPageSize)
  {
    const std::optional<u32> phys_opt = mmu.GetTranslatedAddress(page_base);
    if (!phys_opt)
      return nullptr;
    // Physical address of this page must equal first_phys + (page_base - base-rounded). Compute the
    // expected physical for page_base relative to the first translated byte.
    const u32 expected_phys = first_phys + (page_base - base);
    if (*phys_opt != expected_phys)
      return nullptr;  // virtually contiguous but physically discontiguous => not safe to bulk-fill
  }

  // Panic-free region pre-check on the PHYSICAL base (mirror GetSpanForAddress's region math without its
  // panic-on-miss), requiring the full [first_phys, first_phys+total) to fit inside ONE normal-RAM
  // region (MEM1 or EXRAM). This is what excludes MMIO (e.g. the GX FIFO at 0xCC008000) and any range
  // straddling a region tail — neither reaches the RAM branches below.
  const u32 masked = first_phys & 0x3FFFFFFFu;
  const u32 ram_real = memory.GetRamSizeReal();
  bool in_ram = false;
  if (ram_real >= total && masked <= ram_real - total)
  {
    in_ram = true;  // wholly inside MEM1
  }
  else if ((masked >> 28) == 0x1u)
  {
    const u32 exram_real = memory.GetExRamSizeReal();
    const u32 exoff = masked & memory.GetExRamMask();
    if (exram_real >= total && exoff <= exram_real - total)
      in_ram = true;  // wholly inside EXRAM
  }
  if (!in_ram)
    return nullptr;

  // Safe now: the range is validated to fit one region, so GetPointerForRange will not panic.
  return memory.GetPointerForRange(first_phys, total);
}
}  // namespace

s32 CachedInterpreter::StoreLoopFill(PowerPC::PowerPCState& ppc_state,
                                     const StoreLoopFillOperands& operands)
{
  const auto& [interpreter, reg_s, reg_b, stride, current_pc, per_iter_cycles] = operands;
  const s32 normal_distance = sizeof(AnyCallback) + sizeof(operands);

  const u32 count = CTR(ppc_state);
  // count <= 1: nothing to pre-fill (the single real iteration does everything; count==0 underflows to
  // a 2^32-iteration loop on real hardware, which we deliberately do NOT optimize). Bail to the records.
  if (count <= 1)
    return normal_distance;

  const u32 bulk_count = count - 1;  // iterations we bulk-fill; the records run the last one.
  // Overflow guard on total = bulk_count * stride (32-bit guest space). stride is small (M <= 60).
  if (stride != 0 && bulk_count > (0xFFFFFFFFu / stride))
    return normal_distance;
  const u32 total = bulk_count * stride;
  if (total == 0)
    return normal_distance;

  const u32 base = ppc_state.gpr[reg_b];
  const u8 value = static_cast<u8>(ppc_state.gpr[reg_s] & 0xFFu);

  PowerPC::MMU* const mmu = s_store_loop_mmu;
  Memory::MemoryManager* const memory = s_store_loop_memory;
  JitInterface* const jit = s_store_loop_jit;
  if (!mmu || !memory || !jit)  // handles only set when the feature is on; defensive
    return normal_distance;

  // --- RAM-not-MMIO guard (load-bearing): host pointer for the WHOLE [base, base+total) range. ---
  u8* const host = ResolveContiguousRamRange(*mmu, *memory, base, total);
  if (host == nullptr)
    return normal_distance;  // not contiguous normal RAM => run the real per-store loop unchanged.

  // --- Validate twin (MAIN_CIR_STORE_LOOP_FF_VALIDATE): sequence a real per-store reference run against
  // the bulk fill on a snapshot and assert equivalence. Memory can't be written twice, so: snapshot the
  // range + (rB,CTR); run the authoritative per-store loop (mmu Write_U8, exactly the loop's stores);
  // capture the reference (range, rB, CTR); restore; run the bulk path; compare. Trap on mismatch.
  if (s_store_loop_ff_validate) [[unlikely]]
  {
    std::vector<u8> before(total);
    std::memcpy(before.data(), host, total);

    // Reference: emulate bulk_count iterations of "M*stb(value) ; rB += M" via the real MMU store path.
    u32 ref_b = base;
    for (u32 it = 0; it < bulk_count; ++it)
    {
      for (u32 k = 0; k < stride; ++k)
        mmu->Write<u8>(value, ref_b + k);  // 2512: Write_U8 became Write<u8>
      ref_b += stride;
    }
    std::vector<u8> ref_range(total);
    std::memcpy(ref_range.data(), host, total);
    const u32 ref_rb = ref_b;  // base + bulk_count*stride

    // Restore memory so the bulk fill is the live write (no double-write commit).
    std::memcpy(host, before.data(), total);

    // Bulk path.
    std::memset(host, value, total);

    // Compare the filled range and the post-state rB the bulk path will commit.
    ASSERT_MSG(DYNA_REC, std::memcmp(host, ref_range.data(), total) == 0,
               "CIR store-loop validate: bulk range mismatch at pc {:#010x} (base {:#010x} total {})",
               current_pc, base, total);
    ASSERT_MSG(DYNA_REC, (base + total) == ref_rb,
               "CIR store-loop validate: rB mismatch at pc {:#010x} (bulk {:#010x} vs ref {:#010x})",
               current_pc, base + total, ref_rb);
  }
  else
  {
    std::memset(host, value, total);
  }

  // --- SMC / code coherency: the fill may overwrite cached code. Invalidate over the EFFECTIVE range
  // (InvalidateICache translates internally). ---
  jit->InvalidateICache(base, total, true);

  // --- Exact post-state: rB advanced by the bulk-filled bytes; leave CTR=1 so the real bdnz decrements
  // 1->0 and exits after the records run the FINAL iteration; reconcile downcount for the skipped
  // iterations (the records' EndBlock charges the final one). pc/npc are NOT written here (this is not a
  // terminal; write_pc is always false for this callback) — the records' stb/addi/bdnz set npc. ---
  ppc_state.gpr[reg_b] = base + total;  // base + (count-1)*stride
  CTR(ppc_state) = 1;
  ppc_state.downcount -= static_cast<s32>(bulk_count * per_iter_cycles);

  return normal_distance;
}

s32 CachedInterpreter::StoreLoopFill(std::ostream& stream, const StoreLoopFillOperands& operands)
{
  fmt::print(stream, "StoreLoopFill(rS=r{}, rB=r{}, M={}) at PC={:#010x}\n", operands.reg_s,
             operands.reg_b, operands.stride, operands.current_pc);
  return sizeof(AnyCallback) + sizeof(operands);
}

s32 CachedInterpreter::CacheLoopFlush(PowerPC::PowerPCState& ppc_state,
                                      const CacheLoopFlushOperands& operands)
{
  using CacheOp = CacheLoopFlushOperands::CacheOp;
  const auto& [kind, reg_b, stride, current_pc, per_iter_cycles] = operands;
  const s32 normal_distance = sizeof(AnyCallback) + sizeof(operands);

  // --- !m_enable_dcache gate (load-bearing): on the App-Store jitless config dcbf/dcbi/dcbst do NOTHING
  // but call JitInterface::InvalidateICacheLine(EA) and return (Interpreter_LoadStore.cpp). That is the
  // entire effect we fast-forward. When dcache emulation is ON, the same ops do a real D-cache
  // flush/invalidate via the MMU — NOT idempotent, NOT a pure ICache invalidate — so we MUST NOT
  // fast-forward; bail to the records (CTR untouched => the real loop runs exactly as unfused). ---
  if (ppc_state.m_enable_dcache)
    return normal_distance;

  // --- dcbi privilege gate: dcbi is a supervisor instruction. In user mode (msr.PR set) the real op
  // raises a PrivilegedInstruction program exception BEFORE touching the cache (Interpreter::dcbi). We
  // do not reproduce that fault here; bail to the records so the genuine dcbi raises it. dcbf/dcbst are
  // unprivileged, so they are unaffected by PR. ---
  if (kind == CacheOp::Dcbi && ppc_state.msr.PR)
    return normal_distance;

  const u32 count = CTR(ppc_state);
  // count <= 1: nothing to fast-forward (the single real iteration does everything; count==0 underflows
  // to a 2^32-iteration loop on real hardware, which we deliberately do NOT optimize). Bail to records.
  if (count <= 1)
    return normal_distance;

  if (!s_cache_loop_jit || stride != 32 || !per_iter_cycles || ppc_state.downcount <= 0 ||
      PowerPC::PerformanceMonitorActive(ppc_state))
    return normal_distance;

  // Keep one real iteration for NPC/exit bookkeeping and never cross an event.
  const u32 budget = static_cast<u32>(ppc_state.downcount) / per_iter_cycles;
  if (budget < 2)
    return normal_distance;
  const u32 bulk_count = std::min(count - 1, budget - 1);
  const u32 base = ppc_state.gpr[reg_b];
  if (bulk_count > (0xffffffffu - base) / stride ||
      !s_cache_loop_jit->IsICacheRangeEmpty(base, bulk_count))
    return normal_distance;

  if (s_cache_loop_ff_validate) [[unlikely]]
  {
    u32 reference = base;
    const u32 exceptions = ppc_state.Exceptions;
    for (u32 i = 0; i < bulk_count; ++i, reference += stride)
      s_cache_loop_jit->InvalidateICacheLine(reference);
    ASSERT_MSG(DYNA_REC, reference == base + bulk_count * stride &&
                            ppc_state.Exceptions == exceptions && CTR(ppc_state) == count,
               "Cache loop reference mismatch at {:#010x}", current_pc);
  }

  ppc_state.gpr[reg_b] = base + bulk_count * stride;
  CTR(ppc_state) = count - bulk_count;
  ppc_state.downcount -= static_cast<s32>(bulk_count * per_iter_cycles);

  return normal_distance;
}

s32 CachedInterpreter::CacheLoopFlush(std::ostream& stream, const CacheLoopFlushOperands& operands)
{
  const char* name = operands.kind == CacheLoopFlushOperands::CacheOp::Dcbi ?
                         "dcbi" :
                         (operands.kind == CacheLoopFlushOperands::CacheOp::Dcbst ? "dcbst" : "dcbf");
  fmt::print(stream, "CacheLoopFlush({} rB=r{}, stride={}) at PC={:#010x}\n", name, operands.reg_b,
             operands.stride, operands.current_pc);
  return sizeof(AnyCallback) + sizeof(operands);
}

bool CachedInterpreter::HandleFunctionHooking(u32 address)
{
  // CachedInterpreter inherits from JitBase and is considered a JIT by relevant code.
  // (see JitInterface and how m_mode is set within PowerPC.cpp)
  const auto result = HLE::TryReplaceFunction(m_ppc_symbol_db, address, PowerPC::CoreMode::JIT);
  if (!result)
    return false;

  Write(HLEFunction, {m_system, address, result.hook_index});

  if (result.type != HLE::HookType::Replace)
    return false;

  js.downcountAmount += js.st.numCycles;
  WriteEndBlock();
  return true;
}

void CachedInterpreter::WriteEndBlock(u32 link_target, bool dyn_linkable, bool always_taken,
                                      int merged_terminal, u32 lr_value, u32 exit_kind)
{
  // iCube: linkable IFF all hold: feature on; not profiling (the link trampoline is unprofiled);
  // not debugging (breakpoints/stepping must round-trip the dispatcher so a single ExecuteOneBlock
  // never runs a whole chain past a breakpoint); and the terminal is a STATIC direct branch
  // (link_target != UINT32_MAX). The last gate is the EE/MSR-safety invariant: only bx/bcx set a real
  // op.branchTo (PPCAnalyst.cpp), so sc/rfi/bclr/bcctr/broken-block/HLE-replace (all UINT32_MAX or
  // never passing a target) are excluded and keep their plain EndBlock — we never link past a terminal
  // that can change MSR/feature_flags or toggle EE without the dispatcher getting a turn.
  // iCube: a blr/bctr terminal (dyn_linkable) gets the same trampoline with expected_pc = UINT32_MAX
  // (the static edge never matches) purely for its dynamic inline cache; no LinkData is recorded
  // for it, so the upstream linker never sees it.
  const bool link_ok = s_block_linking && !IsProfilingEnabled() && !IsDebuggingEnabled();
  const bool linkable = link_ok && link_target != 0xFFFFFFFF;
  const bool dyn_only = link_ok && s_dyn_linking && dyn_linkable && !linkable;

  if (!linkable && !dyn_only)
  {
    // iCube: 4th field is the block ENTRY PC (js.blockStart) for the hot-block profiler. Written
    // unconditionally (the slot was formerly anonymous padding); zero layout/size delta.
    if (IsProfilingEnabled())
    {
      Write(EndBlock<true>,
            {{js.downcountAmount, js.numLoadStoreInst, js.numFloatingPointInst, js.blockStart},
             js.curBlock->profile_data.get()});
    }
    else
    {
      // Chain-capable (always returns 0), so the terminal before it falls straight in.
      const EndBlockOperands<false> operands = {js.downcountAmount, js.numLoadStoreInst,
                                                js.numFloatingPointInst, js.blockStart};
      WriteChainable(AnyCallback{EndBlockChained}, &operands, sizeof(operands), 0, 0, 0);
    }
    return;
  }

  // Emit the link trampoline. rel starts at 0 (unlinked); the upstream machinery patches it via
  // CachedInterpreterBlockCache::WriteLinkBlock once the target block exists, and clears it back to 0
  // on UnlinkBlock/DestroyBlock. expected_pc is the static target; npc must equal it at runtime to
  // follow the link.
  const LinkBlockOperands operands = {js.downcountAmount,
                                      js.numLoadStoreInst,
                                      js.numFloatingPointInst,
                                      link_target,
                                      static_cast<u32>(js.curBlock->feature_flags),
                                      0,
                                      js.blockStart,  // iCube: entry PC for the hot-block profiler
                                      0,
                                      0,
                                      0,
                                      0,  // iCube: dynamic inline cache starts empty
                                      exit_kind,
                                      lr_value};
  // exitPtrs must point at the AnyCallback slot (start of this callback), so WriteLinkBlock can
  // compute rel = dest->normalEntry - exitPtrs and LinkBlock recovers the same callback_site.
  u8* const callback_site = GetWritableCodePtr();
  // Chain-capable so the terminal before it falls straight in; it has no chaining variant of its own
  // (its successor is chosen at run time), hence the empty patch.
  const int edge = dyn_only ? 2 : (always_taken ? 1 : 0);
  // The perfmon state is a block-cache feature flag (PowerPC::MMCRUpdated), like the JITs' jo use.
  const bool instrumented =
      s_link_instrumented || (js.curBlock->feature_flags & FEATURE_FLAG_PERFMON) != 0;
  const AnyCallback link = GetLinkBlockCallback(edge, s_chain_links, instrumented, merged_terminal);
  ASSERT_MSG(DYNA_REC, link != nullptr, "No LinkBlock form for edge {} terminal {}", edge,
             merged_terminal);
  WriteChainable(link, &operands, sizeof(operands), 0, 0, 0);
  if (dyn_only)
    return;

  // Record the exit so the upstream linker (FinalizeBlock(block_link) -> LinkBlock -> LinkBlockExits)
  // resolves and patches it, and so DestroyBlock -> UnlinkBlock unpatches it on invalidation. One
  // LinkData per block (single static target) — deliberately NOT the old two-slot-per-exit scheme
  // that mismatched WriteLinkBlock's clear/set discrimination.
  JitBlock::LinkData ld{};
  ld.exitPtrs = callback_site;
#ifdef _M_ARM_64
  ld.exitFarcode = nullptr;
#endif
  ld.exitAddress = link_target;
  ld.linkStatus = false;
  ld.call = false;
  js.curBlock->linkData.push_back(ld);
}

bool CachedInterpreter::SetEmitterStateToFreeCodeRegion()
{
  const auto free = m_free_ranges.by_size_begin();
  if (free == m_free_ranges.by_size_end())
  {
    WARN_LOG_FMT(DYNA_REC, "Failed to find free memory region in code region.");
    return false;
  }
  SetCodePtr(free.from(), free.to());
  return true;
}

void CachedInterpreter::FreeRanges()
{
  // iCube: this is the moment destroyed tape becomes REUSABLE, and a pending dynamic-link fill may
  // still point into it. A block can be invalidated while it is running (icbi / REL loading in Wii
  // titles and GoldenEye: Rogue Agent); it then runs on to its own LinkBlock, misses (its links were
  // cleared) and publishes s_dyn_fill_slot INSIDE its already-destroyed tape, after DestroyBlock's
  // generation bump. The next Jit() would hand that tape to a new block and the fill in
  // ExecuteOneBlock would then write dyn_pc / dyn_flags / dyn_rel over the new block's records:
  // a callback slot whose upper half is a guest pc, i.e. a jump to garbage. Drop the pending fill
  // (and every cached dynamic link) before any range is reused.
  if (!m_block_cache.GetRangesToFree().empty())
    BumpDynLinkGeneration();
  for (const auto& [from, to] : m_block_cache.GetRangesToFree())
    m_free_ranges.insert(from, to);
  m_block_cache.ClearRangesToFree();
}

void CachedInterpreter::ResetFreeMemoryRanges()
{
  m_free_ranges.clear();
  m_free_ranges.insert(region, region + region_size);
}

void CachedInterpreter::Jit(u32 em_address)
{
  Jit(em_address, true);
}

void CachedInterpreter::Jit(u32 em_address, bool clear_cache_and_retry_on_failure)
{
  if (IsAlmostFull() || SConfig::GetInstance().bJITNoBlockCache)
  {
    ClearCache();
  }
  FreeRanges();

  // iCube: long blocks. Off while debugging so every branch still round-trips the dispatcher
  // (breakpoints / stepping), exactly like the JITs' SetOptimizationEnabled.
  if (s_long_blocks && !IsDebuggingEnabled())
  {
    analyzer.SetOption(PPCAnalyst::PPCAnalyzer::OPTION_CONDITIONAL_CONTINUE);
    analyzer.SetOption(PPCAnalyst::PPCAnalyzer::OPTION_BRANCH_FOLLOW);
  }
  else
  {
    analyzer.ClearOption(PPCAnalyst::PPCAnalyzer::OPTION_CONDITIONAL_CONTINUE);
    analyzer.ClearOption(PPCAnalyst::PPCAnalyzer::OPTION_BRANCH_FOLLOW);
  }
  const u32 nextPC =
      analyzer.Analyze(em_address, &code_block, &m_code_buffer, m_code_buffer.size());
  if (code_block.m_memory_exception)
  {
    // Address of instruction could not be translated
    m_ppc_state.npc = nextPC;
    m_ppc_state.Exceptions |= EXCEPTION_ISI;
    m_system.GetPowerPC().CheckExceptions();
    WARN_LOG_FMT(POWERPC, "ISI exception at {:#010x}", nextPC);
    return;
  }

  if (SetEmitterStateToFreeCodeRegion())
  {
    JitBlock* b = m_block_cache.AllocateBlock(em_address);
    b->normalEntry = b->near_begin = GetWritableCodePtr();

    if (DoJit(em_address, b, nextPC))
    {
      // Record what memory region was used so we know what to free if this block gets invalidated.
      b->near_end = GetWritableCodePtr();
      b->far_begin = b->far_end = nullptr;

      // Mark the memory region that this code block uses in the RangeSizeSet.
      if (b->near_begin != b->near_end)
        m_free_ranges.erase(b->near_begin, b->near_end);

      m_block_cache.FinalizeBlock(*b, jo.enableBlocklink, code_block, m_code_buffer);

#ifdef JIT_LOG_GENERATED_CODE
      LogGeneratedCode();
#endif

      return;
    }
  }

  if (clear_cache_and_retry_on_failure)
  {
    WARN_LOG_FMT(DYNA_REC, "flushing code caches, please report if this happens a lot");
    ClearCache();
    Jit(em_address, false);
    return;
  }

  PanicAlertFmtT("JIT failed to find code space after a cache clear. This should never happen. "
                 "Please report this incident on the bug tracker. Dolphin will now exit.");
  std::exit(-1);
}

bool CachedInterpreter::DoJit(u32 em_address, JitBlock* b, u32 nextPC)
{
  js.blockStart = em_address;
  js.firstFPInstructionFound = false;
  js.fifoBytesSinceCheck = 0;
  js.downcountAmount = 0;
  js.numLoadStoreInst = 0;
  js.numFloatingPointInst = 0;
  // iCube: a chain of records never reaches back into the previous block's tape.
  ResetChain();
  js.curBlock = b;

  auto& interpreter = m_system.GetInterpreter();
  auto& power_pc = m_system.GetPowerPC();
  auto& cpu = m_system.GetCPU();
  auto& breakpoints = power_pc.GetBreakPoints();

  if (IsProfilingEnabled())
    Write(StartProfiledBlock, {js.curBlock->profile_data.get()});

  // iCube: counted-store-loop (memset) fast-path recognition (MAIN_CIR_STORE_LOOP_FF, default OFF).
  // Scan the WHOLE built block once for the exact "M*stb + addi + bdnz self-loop" shape. On match,
  // before emitting the first stb record we emit a StoreLoopFill callback ALONGSIDE the unchanged
  // records (emit-alongside, like FastForwardCtrIdle). The records are kept verbatim, so a runtime guard
  // failure (range not contiguous normal RAM) or count==0 just runs the real loop. When OFF, the
  // recognizer never runs and nothing is emitted -> byte-identical to baseline. We disable the fast path
  // when debugging is on (the records must stay singly-steppable / breakpointable) — the callback would
  // bulk-fill across instruction boundaries a breakpoint inside the loop could otherwise catch.
  // The bulk fill writes host RAM directly, so like the direct-pointer load/stores it must stay off
  // when stores have to be observed (memchecks / MMU mode) or go through the emulated d-cache.
  // iCube: with long blocks the loop's bdnz is no longer the last instruction of the block, so the
  // loop recognizers look at the block up to and including its FIRST branch. Both fast paths leave the
  // records in place and let them run the final iteration, whose not-taken bdnz then simply carries
  // on into the rest of the block.
  u32 loop_prefix_len = code_block.m_num_instructions;
  for (u32 k = 0; k < code_block.m_num_instructions; ++k)
  {
    if (m_code_buffer[k].canEndBlock)
    {
      loop_prefix_len = k + 1;
      break;
    }
  }
  // GNDE69 has short GPR delay loops as well as genuine polling loops. Only collapse a
  // straight-line block prefix. The ordinary translation still owns both instructions.
  const bool observable = IsDebuggingEnabled() || IsProfilingEnabled() || s_cir_profile ||
                          s_microop_fusion_validate || s_specialized_ops_validate ||
                          s_dead_flag_elim_validate || s_dead_fprf_elim_validate ||
                          s_block_linking_validate;
  if (s_gpr_countdowns && !observable && loop_prefix_len == 2)
  {
    const auto& dec = m_code_buffer[0];
    const auto& branch = m_code_buffer[1];
    if (!dec.skip && !branch.skip && dec.address == em_address && branch.address == em_address + 4 &&
        CIR::IsGprCountdown(dec.inst.hex, branch.inst.hex) &&
        !HLE::TryReplaceFunction(m_ppc_symbol_db, dec.address, PowerPC::CoreMode::JIT) &&
        !HLE::TryReplaceFunction(m_ppc_symbol_db, branch.address, PowerPC::CoreMode::JIT))
    {
      const u32 ticks = dec.opinfo->num_cycles + branch.opinfo->num_cycles;
      Write(FastForwardGprCountdown, {dec.inst.RD, ticks});
    }
  }

  StoreLoopMatch store_loop;
  u32 store_loop_per_iter = 0;
  if (s_store_loop_ff && !IsDebuggingEnabled() && !jo.memcheck && !m_ppc_state.m_enable_dcache)
  {
    store_loop = RecognizeStoreLoop(m_code_buffer.data(), loop_prefix_len, js.blockStart);
    if (store_loop.matched)
    {
      // per-iteration emulated cycles = sum of every op's num_cycles (== js.downcountAmount at the bdnz,
      // which the normal path charges once per dispatch == once per loop iteration).
      for (u32 k = 0; k < loop_prefix_len; ++k)
        store_loop_per_iter += m_code_buffer[k].opinfo->num_cycles;
      // Log ONCE that only this exact shape is covered (no silent cap; stw/other shapes are future work).
      static bool logged_once = false;
      if (!logged_once)
      {
        logged_once = true;
        INFO_LOG_FMT(DYNA_REC,
                     "iCube CIR store-loop fast-path: recognized memset loop at {:#010x} "
                     "(M={} stb, rS=r{}, rB=r{}); only this exact stb+addi+bdnz shape is covered.",
                     js.blockStart, store_loop.stride, store_loop.reg_s, store_loop.reg_b);
      }
    }
  }

  // iCube: cache-management loop fast-forward recognition (MAIN_CIR_CACHE_LOOP_FF, default OFF). Scan the
  // WHOLE built block once for the exact "dcbX 0,rB + addi rB,rB,STRIDE + bdnz self-loop" shape. On
  // match, before emitting the first dcbX record we emit a CacheLoopFlush callback ALONGSIDE the
  // unchanged records (emit-alongside, exactly like StoreLoopFill). The records are kept verbatim, so a
  // runtime guard failure (m_enable_dcache on, dcbi while msr.PR, or count<=1) just runs the real loop.
  // When OFF, the recognizer never runs and nothing is emitted -> byte-identical to baseline. Disabled
  // when debugging is on (the records must stay singly-steppable / breakpointable) — the callback would
  // fast-forward across instruction boundaries a breakpoint inside the loop could otherwise catch. The
  // store-loop and cache-loop shapes are mutually exclusive (stb vs dcbX), so at most one matches.
  CacheLoopMatch cache_loop;
  u32 cache_loop_per_iter = 0;
  if (s_cache_loop_ff && !IsDebuggingEnabled() && !IsProfilingEnabled() && !s_cir_profile)
  {
    cache_loop = RecognizeCacheLoop(m_code_buffer.data(), loop_prefix_len, js.blockStart);
    if (cache_loop.matched)
    {
      for (u32 k = 0; k < loop_prefix_len; ++k)
      {
        const auto& op = m_code_buffer[k];
        if (op.skip || HLE::GetHookByAddress(op.address))
          cache_loop.matched = false;
      }
    }
    if (cache_loop.matched)
    {
      // per-iteration emulated cycles = sum of every op's num_cycles (== js.downcountAmount at the bdnz,
      // which the normal path charges once per dispatch == once per loop iteration).
      for (u32 k = 0; k < loop_prefix_len; ++k)
        cache_loop_per_iter += m_code_buffer[k].opinfo->num_cycles;
      // Log ONCE that only this exact shape is covered.
      static bool logged_once = false;
      if (!logged_once)
      {
        logged_once = true;
        INFO_LOG_FMT(DYNA_REC,
                     "iCube CIR cache-loop fast-path: recognized per-line cache-invalidation loop at "
                     "{:#010x} (stride={}, rB=r{}); only this exact dcbX+addi+bdnz shape is covered.",
                     js.blockStart, cache_loop.stride, cache_loop.reg_b);
      }
    }
  }

  // iCube: the last micro-op record written, so a bc that directly follows the compare feeding it can
  // take that record back and write one fused CmpBranch instead (see emit_fused / BranchCond below).
  u8* last_micro_record = nullptr;
  MicroOp last_micro{};
  u8* compare_load_record = nullptr;
  MicroOp compare_load{};
  u32 last_micro_index = 0;

  // iCube: the direct-pointer load/store handlers bypass the MMU, so they are off whenever an access
  // must be observed (memchecks / MMU mode) or routed through the emulated d-cache.
  const bool load_store_fast = s_pic_loadstore && !jo.memcheck && !m_ppc_state.m_enable_dcache &&
                               m_ppc_state.msr.DR;
  // iCube: captured for the report-time FP/PS census so it can tell PIC-eligible from not without
  // re-deriving jo/msr state it cannot see. Compile-time (cold), one bool store per block.
  s_report_ls_fast = load_store_fast;
  // MMU-mode titles set jo.memcheck only so faults are delivered; the direct path is still exact for
  // BAT-mapped pages. Watchpoints and pause-on-panic need every access observed, so they keep it off.
  const bool load_store_fast_mmu = s_pic_loadstore && jo.memcheck && m_system.IsMMUMode() &&
                                   !m_system.IsPauseOnPanicMode() &&
                                   !m_system.GetPowerPC().GetMemChecks().HasAny() &&
                                   !m_ppc_state.m_enable_dcache && m_ppc_state.msr.DR;
  for (u32 i = 0; i < code_block.m_num_instructions; i++)
  {
    PPCAnalyst::CodeOp& op = m_code_buffer[i];
    js.op = &op;

    js.compilerPC = op.address;
    js.instructionsLeft = (code_block.m_num_instructions - 1) - i;
    js.downcountAmount += op.opinfo->num_cycles;
    if (op.opinfo->flags & FL_LOADSTORE)
      ++js.numLoadStoreInst;
    if (op.opinfo->flags & FL_USE_FPU)
      ++js.numFloatingPointInst;

    if (HandleFunctionHooking(js.compilerPC))
      break;

    // Keep the hook lookup and cycle debit even for empty handlers. Guest cache hints
    // are independent of host register prefetch. Never fuse across an omitted record.
    if (!op.skip && !op.canEndBlock && !observable &&
        (CIR::IsEmptyBarrier(op.inst.hex) || (s_skip_cache_hints && CIR::IsCacheHint(op.inst.hex))))
    {
      last_micro_record = nullptr;
      continue;
    }

    if (!op.skip)
    {
      // iCube: emit the counted-store-loop fill callback ALONGSIDE the records, immediately before the
      // first stb (i == 0). The unchanged stb/addi/bdnz records that follow run the FINAL iteration; the
      // handler bulk-fills the first count-1 strides and reconciles CTR/rB/downcount (see StoreLoopFill).
      if (store_loop.matched && i == 0)
      {
        Write(StoreLoopFill, {interpreter, store_loop.reg_s, store_loop.reg_b, store_loop.stride,
                              js.compilerPC, store_loop_per_iter});
      }
      // iCube: emit the cache-management loop fast-forward callback ALONGSIDE the records, immediately
      // before the first dcbX. Always execute at least one iteration with the original records.
      if (cache_loop.matched && i == 0)
      {
        Write(CacheLoopFlush, {static_cast<CacheLoopFlushOperands::CacheOp>(cache_loop.sub),
                               cache_loop.reg_b, cache_loop.stride, js.compilerPC, cache_loop_per_iter});
      }
      if (IsDebuggingEnabled() && !cpu.IsStepping() &&
          breakpoints.IsAddressBreakPoint(js.compilerPC))
      {
        Write(CheckBreakpoint, {power_pc, js.compilerPC, js.downcountAmount});
      }
      if (!js.firstFPInstructionFound && (op.opinfo->flags & FL_USE_FPU) != 0)
      {
        const CheckHaltOperands fpu_operands = {power_pc, js.compilerPC, js.downcountAmount};
        WriteChainable(AnyCallback{CheckFPUChained<false>}, AnyCallback{CheckFPUChained<true>},
                       &fpu_operands, sizeof(fpu_operands));
        js.firstFPInstructionFound = true;
      }

      // Instruction may cause a DSI Exception or Program Exception.
      // iCube: long blocks. A canEndBlock op that is not the last instruction only exists under the
      // analyzer options above: a conditional branch / trap the block continues past, or a followed
      // unconditional branch. A mid-block tw/twi must deliver its program exception itself, which is
      // exactly what the exception-checking record does.
      const bool mid_block_terminal =
          op.canEndBlock && i + 1 < code_block.m_num_instructions;
      // Set when this op was emitted as a mid-block BranchCond, which needs its `skip` patched once
      // the exit records that follow it are written (it replaces ContinueIfNpc).
      u8* cond_branch_record = nullptr;
      std::size_t cond_branch_size = 0;  // its operand size (CondBranchOperands or CmpBranchOperands)
      // An unconditional blr / b / bl that ends the block and whose exit is a LinkBlock is folded into
      // that LinkBlock (1 = blr, 2 = b, 3 = bl; see LinkBlock's `terminal`). Idle-loop branches exit
      // through a plain EndBlock and debugging wants the generic branch handlers, so both keep theirs.
      int merged_terminal = 0;
      if (op.canEndBlock && !mid_block_terminal && !op.skip && !IsDebuggingEnabled() &&
          !op.branchIsIdleLoop && !op.branchIsCtrIdleLoop)
      {
        const bool plain_blr = op.inst.OPCD == 19 && op.inst.SUBOP10 == 16 && !op.inst.LK_3 &&
                               (op.inst.BO_2 & BO_DONT_DECREMENT_FLAG) != 0 &&
                               (op.inst.BO_2 & BO_DONT_CHECK_CONDITION) != 0;
        if (op.inst.OPCD == 18 && ExitIsLinkBlock(op.branchTo, false))
          merged_terminal = op.inst.LK ? 3 : 2;
        else if (plain_blr && op.branchTo == 0xFFFFFFFF && ExitIsLinkBlock(0xFFFFFFFF, true))
          merged_terminal = 1;
      }
      const bool mid_block_trap =
          mid_block_terminal && (op.inst.OPCD == 3 || (op.inst.OPCD == 31 && op.inst.SUBOP10 == 4));
      if ((jo.memcheck && (op.opinfo->flags & FL_LOADSTORE) != 0) ||
          (!op.canEndBlock && ShouldHandleFPExceptionForInstruction(&op)) || mid_block_trap)
      {
        const InterpretAndCheckExceptionsOperands operands = {
            {interpreter, Interpreter::GetInterpreterOp(op.inst), js.compilerPC, op.inst},
            power_pc,
            js.downcountAmount};
        // iCube: MMU-mode titles get the direct-pointer load/store too, in its `checked` form.
        const auto fast = load_store_fast_mmu && !op.canEndBlock ? CI_ClassifyLoadStore(op.inst) :
                                                                   std::nullopt;
        const AnyCallback unchained =
            fast ? GetLoadStoreFastCallback(fast->kind, fast->indexed, fast->update, false, true) :
                   nullptr;
        if (unchained != nullptr)
        {
          WriteChainable(unchained,
                         GetLoadStoreFastCallback(fast->kind, fast->indexed, fast->update, true, true),
                         &operands, sizeof(operands));
        }
        else
        {
          Write(op.canEndBlock ? CallbackCast(InterpretAndCheckExceptions<true>) :
                                 CallbackCast(InterpretAndCheckExceptions<false>),
                operands);
        }
      }
      else
      {
        // The NFS retrace and draw-done loops have live stack counters. Coalesce one update
        // only. Still execute every getter, synchronization, retry limit and branch.
        if (s_poll_counters && load_store_fast && !observable && op.inst.OPCD == 32 &&
            !op.canEndBlock && i + 2 < code_block.m_num_instructions)
        {
          const auto& add = m_code_buffer[i + 1];
          const auto& store = m_code_buffer[i + 2];
          if (!add.skip && !store.skip && !add.canEndBlock && !store.canEndBlock &&
              add.address == op.address + 4 && store.address == op.address + 8 &&
              CIR::IsPollCounter(op.inst.hex, add.inst.hex, store.inst.hex) &&
              !HLE::TryReplaceFunction(m_ppc_symbol_db, add.address, PowerPC::CoreMode::JIT) &&
              !HLE::TryReplaceFunction(m_ppc_symbol_db, store.address, PowerPC::CoreMode::JIT))
          {
            const UpdatePollCounterOperands counter{
                op.address, op.inst.RD,
                {interpreter, Interpreter::GetInterpreterOp(op.inst), op.address, op.inst},
                {interpreter, Interpreter::GetInterpreterOp(store.inst), store.address, store.inst}};
            static_assert(sizeof(counter) % alignof(AnyCallback) == 0);
            WriteChainable(AnyCallback{UpdatePollCounter<false>}, AnyCallback{UpdatePollCounter<true>},
                           &counter, sizeof(counter));
            js.downcountAmount += add.opinfo->num_cycles + store.opinfo->num_cycles;
            ++js.numLoadStoreInst;
            last_micro_record = nullptr;
            i += 2;
            continue;
          }
        }

        // iCube WIN#2: micro-op fusion + CONST32 folding (MAIN_CIR_MICROOP_FUSION). Tried FIRST, gated
        // entirely on the flag — when OFF this whole block is skipped and DoJit is byte-identical to
        // upstream. Recognizes (a) the addis/ori CONST32 idiom and (b) runs of fusable pure-register
        // integer/immediate ALU ops, emitting ONE ExecuteMicroOps callback for the run. On success it
        // advances `i` to the LAST consumed op and `continue`s, so the outer loop's ++i lands on the
        // next unconsumed op. CRITICAL re-graft vs the good branch: we HARD-STOP before packing any
        // op.canEndBlock terminal (never pack-then-break), so a terminal always gets its own iteration
        // and the WIN#4 WriteEndBlock(op.branchTo) / idle-loop handling below still fires unchanged.
        // FL_LOADSTORE/FL_USE_FPU and op.skip ops are excluded by is_simple_mop, so numLoadStore/numFP
        // accounting is untouched. Cycle accounting: the outer loop already charged op[i]; the fusion
        // code charges each ADDITIONAL consumed op exactly once (guarded by `if (j != i)` / the fold
        // loops' explicit `+=`), so the slice downcount matches the unfused path op-for-op.
        if (s_microop_fusion && !op.canEndBlock)
        {
#if defined(__aarch64__)
          // The normal first-FP guard was emitted above. Leave it in place even when
          // this load starts the run. Do not absorb hooks, observers or block exits.
          if (s_matrix_loads && load_store_fast && !observable && js.firstFPInstructionFound &&
              i + 14 < code_block.m_num_instructions && CIR::MatrixStart(op.inst.hex))
          {
            LoadPsqMatrixOperands matrix{interpreter, op.address, {op.inst.hex}};
            u32 extra_cycles = 0;
            u32 k = 1;
            for (; k < 8; ++k)
            {
              auto& add = m_code_buffer[i + 2 * k - 1];
              auto& load = m_code_buffer[i + 2 * k];
              if (add.skip || load.skip || add.canEndBlock || load.canEndBlock ||
                  add.address != op.address + k * 8 - 4 || load.address != op.address + k * 8 ||
                  !CIR::MatrixStep(op.inst.hex, k, add.inst.hex, load.inst.hex) ||
                  ShouldHandleFPExceptionForInstruction(&load) ||
                  HLE::TryReplaceFunction(m_ppc_symbol_db, add.address, PowerPC::CoreMode::JIT) ||
                  HLE::TryReplaceFunction(m_ppc_symbol_db, load.address, PowerPC::CoreMode::JIT))
                break;
              matrix.loads[k] = load.inst.hex;
              extra_cycles += add.opinfo->num_cycles + load.opinfo->num_cycles;
            }
            if (k == 8)
            {
              static_assert(sizeof(matrix) % alignof(AnyCallback) == 0);
              WriteChainable(AnyCallback{LoadPsqMatrix<false>}, AnyCallback{LoadPsqMatrix<true>},
                             &matrix, sizeof(matrix));
              js.downcountAmount += extra_cycles;
              js.numLoadStoreInst += 7;
              js.numFloatingPointInst += 7;
              last_micro_record = nullptr;
              i += 14;
              continue;
            }
          }
#endif

          // The first FP operation must retain its normal FPU check. Only fuse subsequent
          // accesses in the unchecked RAM path, and never consume a hook or a block boundary.
          if (s_psq_address_fusion && load_store_fast && !observable && js.firstFPInstructionFound &&
              op.inst.OPCD == 14 && i + 1 < code_block.m_num_instructions)
          {
            auto& load = m_code_buffer[i + 1];
            if (!load.skip && !load.canEndBlock && load.address == op.address + 4 &&
                CI_IsPsqAddressPair(op.inst, load.inst) && !ShouldHandleFPExceptionForInstruction(&load) &&
                !HLE::TryReplaceFunction(m_ppc_symbol_db, load.address, PowerPC::CoreMode::JIT))
            {
              const PsqAddressOperands pair{
                  op.inst.RA, static_cast<u32>(s32{op.inst.SIMM_16}),
                  {interpreter, Interpreter::GetInterpreterOp(load.inst), load.address, load.inst}};
              WriteChainable(PsqAddressCallback<false>(), PsqAddressCallback<true>(),
                             &pair, sizeof(pair));
              js.downcountAmount += load.opinfo->num_cycles;
              ++js.numLoadStoreInst;
              ++js.numFloatingPointInst;
              last_micro_record = nullptr;
              ++i;
              continue;
            }
          }

          // iCube: gather-pipe copy fusion (MAIN_CIR_GP_COPY_FUSION). Need for Speed: Underground's
          // rank-2 block 0x8025e1c8 — 16.5% of all emulated cycles under the CachedInterpreter — is
          // a GX display-list push: runs of `lbz rD,k(rA) ; stb rD,-0x8000(rB)` where the STORE
          // displacement never moves, because every store hits the one write-gather-pipe address.
          // Fusing the run lets the record resolve the load page and classify the store address once
          // instead of per byte. Same gates as the memory micro-ops (that is what makes MSR.DR an
          // emit-time constant and lets the handler use the direct page tables), and off under the
          // fusion validate harness for the same reason mem_micro_op is: its reference double-run
          // cannot repeat an MMIO access, and a gather-pipe store is one.
          const auto gp_pair_at = [&](u32 k) -> std::optional<std::pair<u32, u32>> {
            // Returns (dest, load_displacement) when code[k]/code[k+1] are an lbz/stb pair that
            // feeds the store from the load, both plain D-form with a non-zero base.
            if (k + 1 >= code_block.m_num_instructions)
              return std::nullopt;
            const PPCAnalyst::CodeOp& l = m_code_buffer[k];
            const PPCAnalyst::CodeOp& s = m_code_buffer[k + 1];
            if (l.skip || s.skip || l.canEndBlock || s.canEndBlock)
              return std::nullopt;
            if (l.inst.OPCD != 34 || s.inst.OPCD != 38)  // lbz / stb, never the update forms
              return std::nullopt;
            if (l.inst.RA == 0 || s.inst.RA == 0)  // rA == 0 forms keep the generic handler
              return std::nullopt;
            if (s.inst.RS != l.inst.RD)  // the store must consume the byte the load just produced
              return std::nullopt;
            return std::make_pair(u32{l.inst.RD}, u32{static_cast<u16>(l.inst.SIMM_16)});
          };
          if (s_gp_copy_fusion && load_store_fast && s_mem_microops && !s_microop_fusion_validate)
          {
            if (const auto head = gp_pair_at(i))
            {
              const u32 ra = m_code_buffer[i].inst.RA;
              const u32 rb = m_code_buffer[i + 1].inst.RA;
              const s16 store_off = static_cast<s16>(m_code_buffer[i + 1].inst.SIMM_16);
              ExecuteFusedGpCopyOperands fop{};
              fop.current_pc = js.compilerPC;
              fop.ra = static_cast<u8>(ra);
              fop.rb = static_cast<u8>(rb);
              fop.store_off = store_off;
              u32 pairs = 0;
              for (u32 k = i; pairs < ExecuteFusedGpCopyOperands::kMaxPairs; k += 2)
              {
                const auto pair = gp_pair_at(k);
                if (!pair)
                  break;
                const PPCAnalyst::CodeOp& l = m_code_buffer[k];
                const PPCAnalyst::CodeOp& s = m_code_buffer[k + 1];
                // One base pair and ONE store displacement for the whole run (a constant store
                // offset is the pipe signature; a memcpy walks it), and neither base may be
                // clobbered by the run, or the EAs would move under the single resolution above.
                if (l.inst.RA != ra || s.inst.RA != rb ||
                    static_cast<s16>(s.inst.SIMM_16) != store_off)
                  break;
                if (pair->first == ra || pair->first == rb)
                  break;
                fop.dest[pairs] = static_cast<u8>(pair->first);
                fop.load_off[pairs] = static_cast<s16>(l.inst.SIMM_16);
                ++pairs;
              }
              // Minimum run length. MEASURED, not guessed: with the threshold at 4 this matcher
              // emitted ZERO records on NFS: Underground, the title it was written for. Its rank-2
              // block (0x8025e288, 137M runs, 5.8% of emulated cycles) is
              //   lbz r0,0(r10) / stb r0,-0x8000(r8)
              //   lbz r9,2(r10) / stb r9,-0x8000(r8)
              //   lbz r0,3(r10) / stb r0,-0x8000(r8)
              //   lbz r0,8(r29) / addi / addi / addi / cmpw / blt
              // — exactly THREE pipe pairs before the run breaks on a load with a different base
              // and no store. Three still amortizes: the guards are one page resolve, one BAT
              // compare and one gather-pipe classify, against three MMIO stores that would each
              // pay full translation plus MMU::WriteToHardware. Two does not, so the floor stays
              // above it.
              if (pairs >= 3)
              {
                if (s_cir_profile) [[unlikely]]
                  ++s_gp_fused_emitted;
                fop.count = static_cast<u16>(pairs);
                fop.load_min = fop.load_off[0];
                fop.load_max = fop.load_off[0];
                for (u32 k = 1; k < pairs; ++k)
                {
                  fop.load_min = std::min(fop.load_min, fop.load_off[k]);
                  fop.load_max = std::max(fop.load_max, fop.load_off[k]);
                }
                // Charge every consumed op but op[i] itself, which the loop top already charged —
                // the same accounting emit_psq_seq does, so the slice downcount is op-for-op equal
                // to the unfused path.
                for (u32 k = 1; k < pairs * 2; ++k)
                  js.downcountAmount += m_code_buffer[i + k].opinfo->num_cycles;
                WriteChainable(AnyCallback{ExecuteFusedGpCopyChained<false>},
                               AnyCallback{ExecuteFusedGpCopyChained<true>}, &fop, sizeof(fop));
                i += pairs * 2 - 1;
                continue;
              }
            }
          }

          // iCube: paired-single sequence fusion (F-Zero rank-1 block 0x8006e204 pattern). Fuses
          // consecutive psq_l / ps_mul / ps_madd into one callback when the register dependencies
          // match, cutting per-op dispatch overhead on FP-heavy titles. Gated on the same flag as
          // integer micro-op fusion; only runs in this fp-exceptions-off / memcheck-off else branch.
          auto is_psq_l_dform = [](const UGeckoInstruction& ins) { return ins.OPCD == 56; };
          auto is_ps_mul = [](const UGeckoInstruction& ins) {
            return ins.OPCD == 4 && ins.SUBOP10 == 25;
          };
          auto is_ps_madd = [](const UGeckoInstruction& ins) {
            return ins.OPCD == 4 && ins.SUBOP10 == 29;
          };
          auto psq_seq_fusible = [&](const PPCAnalyst::CodeOp& c) {
            return !c.skip && !c.canEndBlock &&
                   (is_psq_l_dform(c.inst) || is_ps_mul(c.inst) || is_ps_madd(c.inst));
          };
          auto emit_psq_seq = [&](u32 last_idx, u32 fuse_count) {
            ExecuteFusedPsqSeqOperands fop{interpreter, fuse_count, {}, js.compilerPC};
            for (u32 k = 0; k < fuse_count; ++k)
            {
              fop.inst[k] = m_code_buffer[i + k].inst;
              if (k != 0)
                js.downcountAmount += m_code_buffer[i + k].opinfo->num_cycles;
            }
            WriteChainable(AnyCallback{ExecuteFusedPsqSeqChained<false>},
                           AnyCallback{ExecuteFusedPsqSeqChained<true>}, &fop, sizeof(fop));
            i += fuse_count - 1;
          };

          if (is_psq_l_dform(op.inst))
          {
            // psq_l + psq_l + ps_mul (rank-1 F-Zero hot block: mul uses first load's RD)
            if (i + 2 < code_block.m_num_instructions)
            {
              const PPCAnalyst::CodeOp& op1 = m_code_buffer[i + 1];
              const PPCAnalyst::CodeOp& op2 = m_code_buffer[i + 2];
              if (psq_seq_fusible(op) && psq_seq_fusible(op1) && psq_seq_fusible(op2) &&
                  is_psq_l_dform(op1.inst) && is_ps_mul(op2.inst) && op2.inst.FA == op.inst.RD)
              {
                emit_psq_seq(i + 2, 3);
                continue;
              }
            }
            // psq_l + ps_mul + ps_madd (load, in-place mul, accumulate)
            if (i + 2 < code_block.m_num_instructions)
            {
              const PPCAnalyst::CodeOp& op1 = m_code_buffer[i + 1];
              const PPCAnalyst::CodeOp& op2 = m_code_buffer[i + 2];
              if (psq_seq_fusible(op) && psq_seq_fusible(op1) && psq_seq_fusible(op2) &&
                  is_ps_mul(op1.inst) && is_ps_madd(op2.inst) && op1.inst.FA == op.inst.RD &&
                  op1.inst.FD == op.inst.RD && op2.inst.FC == op.inst.RD)
              {
                emit_psq_seq(i + 2, 3);
                continue;
              }
            }
            // psq_l + ps_mul (consecutive load then in-place multiply)
            if (i + 1 < code_block.m_num_instructions)
            {
              const PPCAnalyst::CodeOp& op1 = m_code_buffer[i + 1];
              if (psq_seq_fusible(op) && psq_seq_fusible(op1) && is_ps_mul(op1.inst) &&
                  op1.inst.FA == op.inst.RD)
              {
                emit_psq_seq(i + 1, 2);
                continue;
              }
            }
          }
          else if (is_ps_mul(op.inst) && i + 1 < code_block.m_num_instructions)
          {
            // ps_mul + ps_madd (in-place mul then accumulate into same register)
            const PPCAnalyst::CodeOp& op1 = m_code_buffer[i + 1];
            if (psq_seq_fusible(op) && psq_seq_fusible(op1) && is_ps_madd(op1.inst) &&
                op1.inst.FC == op.inst.FD)
            {
              emit_psq_seq(i + 1, 2);
              continue;
            }
          }

          auto is_simple_mop = [](const UGeckoInstruction& ins) -> bool {
            switch (ins.OPCD)
            {
            case 7:   // mulli
            case 8:   // subfic
            case 10:  // cmpli
            case 11:  // cmpi
            case 12:  // addic
            case 13:  // addic.
            case 14:  // addi
            case 15:  // addis
            case 20:  // rlwimix
            case 21:  // rlwinm / rlwinm.
            case 23:  // rlwnmx
            case 24:  // ori
            case 25:  // oris
            case 26:  // xori
            case 27:  // xoris
            case 28:  // andi.
            case 29:  // andis.
              return true;
            case 31:  // X-form logical reg-reg and/or/xor + arithmetic
              switch (ins.SUBOP10)
              {
              case 0:    // cmp
              case 32:   // cmpl
              case 28:   // andx
              case 444:  // orx
              case 316:  // xorx
              case 60:   // andcx
              case 412:  // orcx
              case 476:  // nandx
              case 124:  // norx
              case 284:  // eqvx
              case 266:  // addx
              case 778:  // addox
              case 10:   // addcx
              case 522:  // addcox
              case 138:  // addex
              case 650:  // addeox
              case 234:  // addmex
              case 746:  // addmeox
              case 202:  // addzex
              case 714:  // addzeox
              case 40:   // subfx
              case 552:  // subfox
              case 8:    // subfcx
              case 520:  // subfcox
              case 136:  // subfex
              case 648:  // subfeox
              case 232:  // subfmex
              case 744:  // subfmeox
              case 200:  // subfzex
              case 712:  // subfzeox
              case 26:   // cntlzwx
              case 954:  // extsbx
              case 922:  // extshx
              case 24:   // slwx
              case 536:  // srwx
              case 792:  // srawx
              case 824:  // srawix
              case 104:  // negx
              case 616:  // negox
              case 235:  // mullwx
              case 747:  // mullwox
              case 75:   // mulhwx
              case 11:   // mulhwux
              case 491:  // divwx
              case 1003: // divwox
              case 459:  // divwux
              case 971:  // divwuox
                return true;
              case 339:  // mfspr
              case 467:  // mtspr
              {
                // LR and CTR only: plain register moves with no side effect and no privilege check.
                // Same field decode as Interpreter::mfspr / mtspr.
                const u32 index = ((ins.SPR & 0x1F) << 5) + ((ins.SPR >> 5) & 0x1F);
                return index == SPR_LR || index == SPR_CTR;
              }
              default:
                return false;
              }
            default:
              return false;
            }
          };

          // iCube: dead CR-flag elimination inside the fusion packer. The fused path bakes the
          // record-bit decision into MicroOp.rc at EMIT time (the runtime ExecuteMicroOps reads mu.rc, not
          // inst.Rc), so the "clear Rc in the instruction word" mechanism the generic/specialized paths use
          // does NOT reach it — we instead clear mu.rc here. When the flag is on AND this specific packed
          // op's ENTIRE crOut is discardable AND its CR write is Rc-gated (DeadFlagElimApplies), the fused
          // handler skips the dead CR0 exactly as the generic path would. Keyed on the per-op CodeOp (each
          // packed original has its own liveness), NOT the outer op. When the flag is off this is byte-
          // identical to `static_cast<u8>(c.inst.Rc)`. NOTE: the fusion validate harness masks these out of
          // its CR compare (see emit_fused) so the two stay compatible. The packer carries no validate of
          // its own for the elimination — the fusion validate already double-runs the real interpreter for
          // the ORIGINAL (Rc-set) ops, which catches a wrongly-skipped live flag as a CR mismatch.
          auto rc_of = [&](const PPCAnalyst::CodeOp& c) -> u8 {
            if (s_dead_flag_elim && DeadFlagElimApplies(c))
              return 0;
            return static_cast<u8>(c.inst.Rc);
          };
          // Union of crOut fields the packer eliminated across this run; fed to the fusion validate so its
          // all-8-field CR compare excludes the (proven-dead) eliminated fields and does not false-fire.
          BitSet8 packed_elim_cr{};

          // iCube WIN#2 validate: single emit point for a fused run, so the lean-vs-validate choice
          // can't drift across the three packer sites (CONST32 / CONST32_ADDRA / ALU run). [first_idx,
          // last_idx] is the CONTIGUOUS, COMPLETE range of ORIGINAL consumed instructions (the packer
          // never skips-and-continues; every stop ends the run and the force-stop default backs the op
          // out of last_consumed). When validate is OFF this emits the byte-identical lean
          // ExecuteMicroOps; when ON it additionally captures each non-skip original (func, inst) as the
          // generic-interpreter reference and emits ExecuteMicroOpsValidate. All packed ops are
          // non-terminal (canEndBlock hard-stops the run), so write_pc is always false here.
          auto emit_fused = [&](const ExecuteMicroOpsOperands& mop, u32 first_idx, u32 last_idx) {
            if (!s_microop_fusion_validate)
            {
              // Close the run with the END sentinel and write only the used part of the record.
              // One direct-threaded record per micro-op; WriteChainable links each to the next.
              for (u32 k = 0; k < mop.count; ++k)
              {
                const MicroOp& packed = mop.ops[k];
                // Greedy pairing: this op and the next one as a single fused record when the pair
                // has one (s_micro_pairs: MAIN_CIR_MICRO_PAIRS).
                if (s_micro_pairs && k + 1 < mop.count)
                {
                  const MicroOp& next_packed = mop.ops[k + 1];
                  if (const AnyCallback pair =
                          MicroOpHandlers::GetPair(packed.op, next_packed.op, false))
                  {
                    const MicroOpPayload both[2] = {
                        {packed.rd, packed.ra, packed.rb, packed.rc, packed.imm},
                        {next_packed.rd, next_packed.ra, next_packed.rb, next_packed.rc,
                         next_packed.imm}};
                    last_micro_record = nullptr;  // not a lone compare: nothing for CmpBranch to fuse
                    WriteChainable(pair, MicroOpHandlers::GetPair(packed.op, next_packed.op, true),
                                   both, sizeof(both));
                    ++k;
                    continue;
                  }
                }
                const MicroOpPayload record = {packed.rd, packed.ra, packed.rb, packed.rc, packed.imm};
                const auto code = static_cast<size_t>(packed.op);
                // Only take back a standalone load from this same unchecked run.
                // A paired record or any intervening instrumentation breaks adjacency.
                compare_load_record = nullptr;
                if (s_micro_pairs && k > 0 && last_micro_record &&
                    (packed.op == MicroOpCode::CMP_S_IMM || packed.op == MicroOpCode::CMPL_U_IMM ||
                     packed.op == MicroOpCode::CMPL_U_RR || packed.op == MicroOpCode::CMP_S_RR) &&
                    last_micro_record + sizeof(AnyCallback) + sizeof(MicroOpPayload) ==
                        GetCodePtr())
                {
                  compare_load_record = last_micro_record;
                  compare_load = last_micro;
                }
                last_micro_record = GetWritableCodePtr();
                last_micro = packed;
                WriteChainable(MicroOpHandlers::table[0][code], MicroOpHandlers::table[1][code],
                               &record, sizeof(record));
              }
              last_micro_index = last_idx;
              return;
            }
            ExecuteMicroOpsValidateOperands vop{};
            vop.count = mop.count;
            std::copy(std::begin(mop.ops), std::begin(mop.ops) + mop.count, std::begin(vop.ops));
            vop.current_pc = mop.current_pc;
            vop.interpreter = &interpreter;
            vop.generic_count = 0;
            for (u32 g = first_idx; g <= last_idx &&
                                    vop.generic_count < ExecuteMicroOpsValidateOperands::kMaxOps;
                 ++g)
            {
              const PPCAnalyst::CodeOp& orig = m_code_buffer[g];
              if (orig.skip)
                continue;
              vop.generic_func[vop.generic_count] = Interpreter::GetInterpreterOp(orig.inst);
              vop.generic_inst[vop.generic_count] = orig.inst;
              ++vop.generic_count;
            }
            // iCube: exclude the dead-flag-eliminated CR fields from the validate CR compare (the fused
            // run skipped them; the generic reference computed them). Empty when dead-flag-elim is off.
            vop.elim_cr_mask = static_cast<u32>(static_cast<u8>(packed_elim_cr.m_val));
            Write(CallbackCast(ExecuteMicroOpsValidate<false>), vop);
          };

          // (a) CONST32: addis rt,r0,hi; ori rt,rt,lo  => rt = (hi<<16)|lo. Both ops are non-terminal
          // (ori never ends a block; addis here has RA==0). The next op (ori) must also be present and
          // non-LS/non-FP/non-skip. We never reach here if op.canEndBlock (guarded above).
          if (op.inst.OPCD == 15 /*addis*/ && op.inst.RA == 0 &&
              (i + 1) < code_block.m_num_instructions)
          {
            PPCAnalyst::CodeOp& op2 = m_code_buffer[i + 1];
            if (!op2.skip && (op2.opinfo->flags & (FL_LOADSTORE | FL_USE_FPU)) == 0 &&
                op2.inst.OPCD == 24 /*ori*/ && op2.inst.RA == op.inst.RD &&
                op2.inst.RS == op.inst.RD)
            {
              ExecuteMicroOpsOperands mop{};
              mop.count = 1;
              mop.current_pc = js.compilerPC;
              MicroOp& mu = mop.ops[0];
              mu.op = MicroOpCode::CONST32;
              mu.rd = op.inst.RD;
              const u32 hi = static_cast<u32>(static_cast<s16>(op.inst.SIMM_16));
              const u32 lo = static_cast<u32>(op2.inst.UIMM & 0xFFFFu);
              mu.imm = (hi << 16) | lo;

              js.downcountAmount += op2.opinfo->num_cycles;  // op[i] (addis) charged at loop top
              emit_fused(mop, i, i + 1);  // consumes addis (op[i]) + ori (op[i+1]); neither ends block
              i += 1;       // consume op2; outer ++i lands past it
              continue;
            }
          }

          // (b) CONST32_ADDRA: addis rt,ra,hi; ori rt,rt,lo  => rt = GPR[ra] + ((hi<<16)|lo).
          if (op.inst.OPCD == 15 /*addis*/ && op.inst.RA != 0 &&
              (i + 1) < code_block.m_num_instructions)
          {
            PPCAnalyst::CodeOp& op2 = m_code_buffer[i + 1];
            if (!op2.skip && (op2.opinfo->flags & (FL_LOADSTORE | FL_USE_FPU)) == 0 &&
                op2.inst.OPCD == 24 /*ori*/ && op2.inst.RA == op.inst.RD &&
                op2.inst.RS == op.inst.RD)
            {
              ExecuteMicroOpsOperands mop{};
              mop.count = 1;
              mop.current_pc = js.compilerPC;
              MicroOp& mu = mop.ops[0];
              mu.op = MicroOpCode::CONST32_ADDRA;
              mu.rd = op.inst.RD;
              mu.ra = op.inst.RA;
              const u32 hi = static_cast<u32>(static_cast<s16>(op.inst.SIMM_16));
              const u32 lo = static_cast<u32>(op2.inst.UIMM & 0xFFFFu);
              mu.imm = (hi << 16) | lo;

              js.downcountAmount += op2.opinfo->num_cycles;
              emit_fused(mop, i, i + 1);  // consumes addis (op[i]) + ori (op[i+1])
              i += 1;
              continue;
            }
          }

          // (c) Pack a run of simple ALU ops into one ExecuteMicroOps. We never start a run on a
          // terminal (guarded above) and HARD-STOP before packing any canEndBlock op, so the terminal
          // is left for its own iteration.
          // iCube: integer load/stores the direct-pointer path covers pack as MEM_* micro-ops, so a
          // load or store no longer ends the run (it used to cost a tape dispatch of its own AND split
          // the ALU run around it). Off under the validate harness: its reference double-run cannot
          // repeat an MMIO access.
          auto mem_micro_op = [&](const PPCAnalyst::CodeOp& c) -> std::optional<MicroOp> {
            if (!load_store_fast || !s_mem_microops || s_microop_fusion_validate || c.skip ||
                c.canEndBlock)
              return std::nullopt;
            const auto form = CI_ClassifyLoadStore(c.inst);
            if (!form)
              return std::nullopt;
            // D / X and plain / update forms are separate ops, laid out as four runs of the same
            // seven kinds (see enum class MicroOpCode).
            u32 kind_index;
            switch (form->kind)
            {
            case CIMemKind::LWZ: kind_index = 0; break;
            case CIMemKind::LBZ: kind_index = 1; break;
            case CIMemKind::LHZ: kind_index = 2; break;
            case CIMemKind::LHA: kind_index = 3; break;
            case CIMemKind::STW: kind_index = 4; break;
            case CIMemKind::STB: kind_index = 5; break;
            case CIMemKind::STH: kind_index = 6; break;
            default:
              return std::nullopt;
            }
            constexpr u32 kinds = 7;
            const MicroOpCode first = form->update ? MicroOpCode::MEM_LWZU : MicroOpCode::MEM_LWZ;
            const auto code = static_cast<MicroOpCode>(static_cast<u32>(first) +
                                                       (form->indexed ? kinds : 0) + kind_index);
            // rd doubles as RS for stores (same instruction field); imm keeps the whole word.
            return MicroOp{code,
                           static_cast<u8>(c.inst.RD),
                           static_cast<u8>(c.inst.RA),
                           static_cast<u8>(c.inst.RB),
                           0,
                           c.inst.hex};
          };

          if (is_simple_mop(op.inst) || mem_micro_op(op))
          {
            ExecuteMicroOpsOperands mop{};
            mop.count = 0;
            mop.current_pc = js.compilerPC;
            u32 last_consumed = i;

            for (u32 j = i; j < code_block.m_num_instructions &&
                            mop.count < ExecuteMicroOpsOperands::kMaxOps;
                 ++j)
            {
              PPCAnalyst::CodeOp& next = m_code_buffer[j];
              // Capture the primary op index BEFORE the ori/oris/xori/xoris fold loops advance j.
              // `next` is a reference bound at j==j_start and does NOT rebind when a fold mutates j, so
              // the post-switch cycle charge must key on j_start (not the moved j) to avoid charging
              // op[j_start] twice. Folded ops are charged inside the fold loop; op[i] at the loop top.
              const u32 j_start = j;
              // iCube WIN#2 validate cap: the validate operands carry ONE (func,inst) reference slot per
              // ORIGINAL consumed instruction, and folds (ori/oris/xori/xoris) consume MANY originals per
              // MicroOp — so the consumed-original span (j - i + 1), NOT mop.count, is what can overflow
              // generic_func[kMaxOps]. GATED on the validate flag so the lean (fusion-on/validate-off)
              // shipping path is byte-identical to before — only a validate session pays the run-split.
              // The fold loops below carry the same (jj - i) bound, identically gated.
              if (s_microop_fusion_validate && (j - i) >= ExecuteMicroOpsValidateOperands::kMaxOps)
                break;  // consumed-original span is full; leave the rest for the next iteration
              if (const auto mem_op = mem_micro_op(next))
              {
                mop.ops[mop.count++] = *mem_op;
                // The loop top charged and counted op[i]; do the same for every further consumed op.
                if (j != i)
                {
                  js.downcountAmount += next.opinfo->num_cycles;
                  ++js.numLoadStoreInst;
                }
                last_consumed = j;
                continue;
              }
              if (next.skip || (next.opinfo->flags & (FL_LOADSTORE | FL_USE_FPU)) != 0 ||
                  !is_simple_mop(next.inst) || next.canEndBlock)
              {
                break;  // hard stop: terminal / uncovered LS / FP / skip / non-simple ends the run
              }
              MicroOp& mu = mop.ops[mop.count++];
              switch (next.inst.OPCD)
              {
              case 10:  // cmpli
              {
                mu.op = MicroOpCode::CMPL_U_IMM;
                mu.rd = next.inst.CRFD;
                mu.ra = next.inst.RA;
                mu.rb = 0;
                mu.rc = 0;
                mu.imm = next.inst.UIMM;
                goto end_pack_switch;
              }
              case 11:  // cmpi
              {
                mu.op = MicroOpCode::CMP_S_IMM;
                mu.rd = next.inst.CRFD;
                mu.ra = next.inst.RA;
                mu.rb = 0;
                mu.rc = 0;
                mu.imm = static_cast<u16>(next.inst.SIMM_16);  // keep 16-bit immediate
                goto end_pack_switch;
              }
              case 7:  // mulli
                mu.op = MicroOpCode::MULLI;
                mu.rd = next.inst.RD;
                mu.ra = next.inst.RA;
                mu.imm = static_cast<u32>(next.inst.SIMM_16);
                break;
              case 8:  // subfic
                mu.op = MicroOpCode::SUBFIC;
                mu.rd = next.inst.RD;
                mu.ra = next.inst.RA;
                mu.imm = static_cast<u32>(next.inst.SIMM_16);
                break;
              case 12:  // addic
              case 13:  // addic. (always records; bit 0 is immediate data, not Rc)
                mu.op = MicroOpCode::ADDIC;
                mu.rd = next.inst.RD;
                mu.ra = next.inst.RA;
                mu.rc = next.inst.OPCD == 13 ? 1 : 0;
                mu.imm = static_cast<u32>(next.inst.SIMM_16);
                break;
              case 14:  // addi
                if (next.inst.RA == 0)
                {
                  // li: a plain constant, so the handler needs no rA == 0 test.
                  mu.op = MicroOpCode::CONST32;
                  mu.rd = next.inst.RD;
                  mu.imm = static_cast<u32>(s32{next.inst.SIMM_16});
                  break;
                }
                // rA != 0: the sign-extended immediate is precomputed, the handler is one add.
                mu.op = MicroOpCode::ADD_IMM32;
                mu.rd = next.inst.RD;
                mu.ra = next.inst.RA;
                mu.imm = static_cast<u32>(s32{next.inst.SIMM_16});
                break;
              case 15:  // addis
                if (next.inst.RA == 0)
                {
                  mu.op = MicroOpCode::CONST32;  // lis
                  mu.rd = next.inst.RD;
                  mu.imm = static_cast<u32>(s32{next.inst.SIMM_16}) << 16;
                  break;
                }
                mu.op = MicroOpCode::ADD_IMM32;
                mu.rd = next.inst.RD;
                mu.ra = next.inst.RA;
                mu.imm = static_cast<u32>(s32{next.inst.SIMM_16}) << 16;
                break;
              case 20:  // rlwimix
                mu.op = MicroOpCode::RLWIMI_IMM;
                mu.rd = next.inst.RA;  // destination RA
                mu.ra = next.inst.RS;  // source RS
                // The rotate amount and the MB..ME mask are constants: decode them once, here.
                mu.rb = static_cast<u8>(next.inst.SH & 31u);
                mu.rc = rc_of(next);
                mu.imm = MakeRotationMask(next.inst.MB & 31u, next.inst.ME & 31u);
                break;
              case 21:  // rlwinm/rlwinm.
                mu.op = MicroOpCode::RLWINM_IMM;
                mu.rd = next.inst.RA;  // destination RA
                mu.ra = next.inst.RS;  // source RS
                mu.rb = static_cast<u8>(next.inst.SH & 31u);
                mu.rc = rc_of(next);
                mu.imm = MakeRotationMask(next.inst.MB & 31u, next.inst.ME & 31u);
                {
                  // NOP elimination: rlwinm rA,rA,0,0,31 with Rc==0
                  const bool is_identity = (next.inst.SH & 31u) == 0 && (next.inst.MB & 31u) == 0 &&
                                           (next.inst.ME & 31u) == 31 &&
                                           next.inst.RA == next.inst.RS && next.inst.Rc == 0;
                  if (is_identity)
                  {
                    --mop.count;  // drop this op from the batch
                    goto end_pack_switch;
                  }
                }
                break;
              case 23:  // rlwnmx
                mu.op = MicroOpCode::RLWNM_VAR;
                mu.rd = next.inst.RA;  // destination RA
                mu.ra = next.inst.RS;  // source RS
                mu.rb = next.inst.RB;  // variable shift from RB
                mu.rc = rc_of(next);
                // Pack MB/ME into imm: [5..9]=MB, [10..14]=ME (SH is variable from RB)
                mu.imm = ((static_cast<u32>(next.inst.MB) & 31u) << 5) |
                         ((static_cast<u32>(next.inst.ME) & 31u) << 10);
                break;
              case 24:  // ori
                mu.op = MicroOpCode::ORI;
                mu.rd = next.inst.RA;  // destination is RA
                mu.ra = next.inst.RS;  // source is RS
                mu.imm = static_cast<u32>(next.inst.UIMM);
                {
                  // NOP elimination: ori rA,rA,0
                  if (next.inst.RA == next.inst.RS && (next.inst.UIMM & 0xFFFFu) == 0)
                  {
                    --mop.count;
                    goto end_pack_switch;
                  }
                  // Fold consecutive ori RA, RA, uimm
                  const u8 rt = next.inst.RA;
                  const u8 rs = next.inst.RS;
                  u32 combined = mu.imm & 0xFFFFu;
                  u32 jj = j + 1;
                  // (jj - i) bound: keep the consumed-original span within the validate reference array.
                  // GATED on the validate flag so the lean shipping fold is byte-identical to before.
                  while (jj < code_block.m_num_instructions &&
                         (!s_microop_fusion_validate ||
                          (jj - i) < ExecuteMicroOpsValidateOperands::kMaxOps))
                  {
                    PPCAnalyst::CodeOp& n2 = m_code_buffer[jj];
                    if (n2.skip || (n2.opinfo->flags & (FL_LOADSTORE | FL_USE_FPU)) != 0 ||
                        !is_simple_mop(n2.inst) || n2.canEndBlock)
                      break;
                    if (n2.inst.OPCD != 24 /*ori*/ || n2.inst.RA != rt || n2.inst.RS != rs)
                      break;
                    combined |= static_cast<u32>(n2.inst.UIMM & 0xFFFFu);
                    js.downcountAmount += n2.opinfo->num_cycles;
                    j = jj;  // consume
                    ++jj;
                  }
                  mu.imm = combined;
                }
                break;
              case 25:  // oris
                mu.op = MicroOpCode::ORIS;
                mu.rd = next.inst.RA;  // destination is RA
                mu.ra = next.inst.RS;  // source is RS
                mu.imm = static_cast<u32>(next.inst.UIMM);
                {
                  // NOP elimination: oris rA,rA,0
                  if (next.inst.RA == next.inst.RS && (next.inst.UIMM & 0xFFFFu) == 0)
                  {
                    --mop.count;
                    goto end_pack_switch;
                  }
                  // Fold consecutive oris RA, RA, uimm
                  const u8 rt = next.inst.RA;
                  const u8 rs = next.inst.RS;
                  u32 combined = mu.imm & 0xFFFFu;
                  u32 jj = j + 1;
                  // (jj - i) bound: keep the consumed-original span within the validate reference array.
                  // GATED on the validate flag so the lean shipping fold is byte-identical to before.
                  while (jj < code_block.m_num_instructions &&
                         (!s_microop_fusion_validate ||
                          (jj - i) < ExecuteMicroOpsValidateOperands::kMaxOps))
                  {
                    PPCAnalyst::CodeOp& n2 = m_code_buffer[jj];
                    if (n2.skip || (n2.opinfo->flags & (FL_LOADSTORE | FL_USE_FPU)) != 0 ||
                        !is_simple_mop(n2.inst) || n2.canEndBlock)
                      break;
                    if (n2.inst.OPCD != 25 /*oris*/ || n2.inst.RA != rt || n2.inst.RS != rs)
                      break;
                    combined |= static_cast<u32>(n2.inst.UIMM & 0xFFFFu);
                    js.downcountAmount += n2.opinfo->num_cycles;
                    j = jj;
                    ++jj;
                  }
                  mu.imm = combined;
                }
                break;
              case 26:  // xori
                mu.op = MicroOpCode::XORI;
                mu.rd = next.inst.RA;  // destination is RA
                mu.ra = next.inst.RS;  // source is RS
                mu.imm = static_cast<u32>(next.inst.UIMM);
                {
                  // NOP elimination: xori rA,rA,0
                  if (next.inst.RA == next.inst.RS && (next.inst.UIMM & 0xFFFFu) == 0)
                  {
                    --mop.count;
                    goto end_pack_switch;
                  }
                  // Fold consecutive xori RA, RA, uimm
                  const u8 rt = next.inst.RA;
                  const u8 rs = next.inst.RS;
                  u32 combined = mu.imm & 0xFFFFu;
                  u32 jj = j + 1;
                  // (jj - i) bound: keep the consumed-original span within the validate reference array.
                  // GATED on the validate flag so the lean shipping fold is byte-identical to before.
                  while (jj < code_block.m_num_instructions &&
                         (!s_microop_fusion_validate ||
                          (jj - i) < ExecuteMicroOpsValidateOperands::kMaxOps))
                  {
                    PPCAnalyst::CodeOp& n2 = m_code_buffer[jj];
                    if (n2.skip || (n2.opinfo->flags & (FL_LOADSTORE | FL_USE_FPU)) != 0 ||
                        !is_simple_mop(n2.inst) || n2.canEndBlock)
                      break;
                    if (n2.inst.OPCD != 26 /*xori*/ || n2.inst.RA != rt || n2.inst.RS != rs)
                      break;
                    combined ^= static_cast<u32>(n2.inst.UIMM & 0xFFFFu);
                    js.downcountAmount += n2.opinfo->num_cycles;
                    j = jj;
                    ++jj;
                  }
                  mu.imm = combined;
                }
                break;
              case 27:  // xoris
                mu.op = MicroOpCode::XORIS;
                mu.rd = next.inst.RA;  // destination is RA
                mu.ra = next.inst.RS;  // source is RS
                mu.imm = static_cast<u32>(next.inst.UIMM);
                {
                  // NOP elimination: xoris rA,rA,0
                  if (next.inst.RA == next.inst.RS && (next.inst.UIMM & 0xFFFFu) == 0)
                  {
                    --mop.count;
                    goto end_pack_switch;
                  }
                  // Fold consecutive xoris RA, RA, uimm
                  const u8 rt = next.inst.RA;
                  const u8 rs = next.inst.RS;
                  u32 combined = mu.imm & 0xFFFFu;
                  u32 jj = j + 1;
                  // (jj - i) bound: keep the consumed-original span within the validate reference array.
                  // GATED on the validate flag so the lean shipping fold is byte-identical to before.
                  while (jj < code_block.m_num_instructions &&
                         (!s_microop_fusion_validate ||
                          (jj - i) < ExecuteMicroOpsValidateOperands::kMaxOps))
                  {
                    PPCAnalyst::CodeOp& n2 = m_code_buffer[jj];
                    if (n2.skip || (n2.opinfo->flags & (FL_LOADSTORE | FL_USE_FPU)) != 0 ||
                        !is_simple_mop(n2.inst) || n2.canEndBlock)
                      break;
                    if (n2.inst.OPCD != 27 /*xoris*/ || n2.inst.RA != rt || n2.inst.RS != rs)
                      break;
                    combined ^= static_cast<u32>(n2.inst.UIMM & 0xFFFFu);
                    js.downcountAmount += n2.opinfo->num_cycles;
                    j = jj;
                    ++jj;
                  }
                  mu.imm = combined;
                }
                break;
              case 28:  // andi.
                mu.op = MicroOpCode::ANDI;
                mu.rd = next.inst.RA;  // destination is RA (recording variant)
                mu.ra = next.inst.RS;  // source is RS
                mu.imm = static_cast<u32>(next.inst.UIMM);
                break;
              case 29:  // andis.
                mu.op = MicroOpCode::ANDIS;
                mu.rd = next.inst.RA;  // destination is RA (recording variant)
                mu.ra = next.inst.RS;  // source is RS
                mu.imm = static_cast<u32>(next.inst.UIMM);
                break;
              case 31:  // X-form logicals/shifts/misc
              {
                switch (next.inst.SUBOP10)
                {
                case 0:  // cmp
                {
                  mu.op = MicroOpCode::CMP_S_RR;
                  mu.rd = next.inst.CRFD;
                  mu.ra = next.inst.RA;
                  mu.rb = next.inst.RB;
                  mu.rc = 0;
                  mu.imm = 0;
                  goto end_pack_switch;
                }
                case 32:  // cmpl
                {
                  mu.op = MicroOpCode::CMPL_U_RR;
                  mu.rd = next.inst.CRFD;
                  mu.ra = next.inst.RA;
                  mu.rb = next.inst.RB;
                  mu.rc = 0;
                  mu.imm = 0;
                  goto end_pack_switch;
                }
                case 28:  // andx
                  mu.op = MicroOpCode::AND_RR;
                  break;
                case 444:  // orx
                  mu.op = MicroOpCode::OR_RR;
                  break;
                case 316:  // xorx
                  mu.op = MicroOpCode::XOR_RR;
                  break;
                case 60:  // andcx
                  mu.op = MicroOpCode::ANDC_RR;
                  break;
                case 412:  // orcx
                  mu.op = MicroOpCode::ORC_RR;
                  break;
                case 476:  // nandx
                  mu.op = MicroOpCode::NAND_RR;
                  break;
                case 124:  // norx
                  mu.op = MicroOpCode::NOR_RR;
                  break;
                case 284:  // eqvx
                  mu.op = MicroOpCode::EQV_RR;
                  break;
                case 104:  // negx
                case 616:  // negox (OE)
                {
                  mu.op = MicroOpCode::NEG;
                  mu.rd = next.inst.RD;
                  mu.ra = next.inst.RA;
                  mu.rc = rc_of(next);
                  mu.imm = (next.inst.SUBOP10 == 616) ? 1u : 0u;  // imm bit0 -> OE
                  goto end_pack_switch;
                }
                case 235:  // mullwx
                case 747:  // mullwox (OE)
                case 491:  // divwx
                case 1003: // divwox (OE)
                case 459:  // divwux
                case 971:  // divwuox (OE)
                case 75:   // mulhwx
                case 11:   // mulhwux
                {
                  const u32 subop = next.inst.SUBOP10;
                  const u32 base = subop & 0x1FF;  // strip the OE bit
                  mu.op = base == 235 ? MicroOpCode::MULLW :
                          base == 491 ? MicroOpCode::DIVW :
                          base == 459 ? MicroOpCode::DIVWU :
                          base == 75  ? MicroOpCode::MULHW :
                                        MicroOpCode::MULHWU;
                  mu.rd = next.inst.RD;
                  mu.ra = next.inst.RA;
                  mu.rb = next.inst.RB;
                  mu.rc = rc_of(next);
                  mu.imm = (subop & 0x200) != 0 ? 1u : 0u;  // imm bit0 -> OE (never set for mulhw*)
                  goto end_pack_switch;
                }
                case 339:  // mfspr (LR/CTR only, see is_simple_mop)
                case 467:  // mtspr (LR/CTR only)
                {
                  mu.op = next.inst.SUBOP10 == 339 ? MicroOpCode::MFSPR_RAW : MicroOpCode::MTSPR_RAW;
                  mu.rd = next.inst.RD;  // RS for mtspr: same field
                  mu.imm = ((next.inst.SPR & 0x1F) << 5) + ((next.inst.SPR >> 5) & 0x1F);
                  goto end_pack_switch;
                }
                case 266:  // addx
                case 778:  // addox (OE)
                {
                  mu.op = MicroOpCode::ADD_RR;
                  mu.rd = next.inst.RD;
                  mu.ra = next.inst.RA;
                  mu.rb = next.inst.RB;
                  mu.rc = rc_of(next);
                  mu.imm = (next.inst.SUBOP10 == 778) ? 1u : 0u;  // imm bit0 -> OE
                  goto end_pack_switch;
                }
                case 10:   // addcx
                case 522:  // addcox (OE)
                {
                  mu.op = MicroOpCode::ADDC_RR;
                  mu.rd = next.inst.RD;
                  mu.ra = next.inst.RA;
                  mu.rb = next.inst.RB;
                  mu.rc = rc_of(next);
                  mu.imm = (next.inst.SUBOP10 == 522) ? 1u : 0u;
                  goto end_pack_switch;
                }
                case 138:  // addex
                case 650:  // addeox (OE)
                {
                  mu.op = MicroOpCode::ADDE_RR;
                  mu.rd = next.inst.RD;
                  mu.ra = next.inst.RA;
                  mu.rb = next.inst.RB;
                  mu.rc = rc_of(next);
                  mu.imm = (next.inst.SUBOP10 == 650) ? 1u : 0u;
                  goto end_pack_switch;
                }
                case 234:  // addmex
                case 746:  // addmeox (OE)
                {
                  mu.op = MicroOpCode::ADDME;
                  mu.rd = next.inst.RD;
                  mu.ra = next.inst.RA;
                  mu.rb = 0;
                  mu.rc = rc_of(next);
                  mu.imm = (next.inst.SUBOP10 == 746) ? 1u : 0u;
                  goto end_pack_switch;
                }
                case 202:  // addzex
                case 714:  // addzeox (OE)
                {
                  mu.op = MicroOpCode::ADDZE;
                  mu.rd = next.inst.RD;
                  mu.ra = next.inst.RA;
                  mu.rb = 0;
                  mu.rc = rc_of(next);
                  mu.imm = (next.inst.SUBOP10 == 714) ? 1u : 0u;
                  goto end_pack_switch;
                }
                case 40:   // subfx
                case 552:  // subfox (OE)
                {
                  mu.op = MicroOpCode::SUBF_RR;
                  mu.rd = next.inst.RD;
                  mu.ra = next.inst.RA;
                  mu.rb = next.inst.RB;
                  mu.rc = rc_of(next);
                  mu.imm = (next.inst.SUBOP10 == 552) ? 1u : 0u;
                  goto end_pack_switch;
                }
                case 8:    // subfcx
                case 520:  // subfcox (OE)
                {
                  mu.op = MicroOpCode::SUBFC_RR;
                  mu.rd = next.inst.RD;
                  mu.ra = next.inst.RA;
                  mu.rb = next.inst.RB;
                  mu.rc = rc_of(next);
                  mu.imm = (next.inst.SUBOP10 == 520) ? 1u : 0u;
                  goto end_pack_switch;
                }
                case 136:  // subfex
                case 648:  // subfeox (OE)
                {
                  mu.op = MicroOpCode::SUBFE_RR;
                  mu.rd = next.inst.RD;
                  mu.ra = next.inst.RA;
                  mu.rb = next.inst.RB;
                  mu.rc = rc_of(next);
                  mu.imm = (next.inst.SUBOP10 == 648) ? 1u : 0u;
                  goto end_pack_switch;
                }
                case 232:  // subfmex
                case 744:  // subfmeox (OE)
                {
                  mu.op = MicroOpCode::SUBFME;
                  mu.rd = next.inst.RD;
                  mu.ra = next.inst.RA;
                  mu.rb = 0;
                  mu.rc = rc_of(next);
                  mu.imm = (next.inst.SUBOP10 == 744) ? 1u : 0u;
                  goto end_pack_switch;
                }
                case 200:  // subfzex
                case 712:  // subfzeox (OE)
                {
                  mu.op = MicroOpCode::SUBFZE;
                  mu.rd = next.inst.RD;
                  mu.ra = next.inst.RA;
                  mu.rb = 0;
                  mu.rc = rc_of(next);
                  mu.imm = (next.inst.SUBOP10 == 712) ? 1u : 0u;
                  goto end_pack_switch;
                }
                case 26:  // cntlzwx
                  mu.op = MicroOpCode::CNTLZW;
                  mu.rd = next.inst.RA;
                  mu.ra = next.inst.RS;
                  mu.rb = 0;
                  mu.rc = rc_of(next);
                  mu.imm = 0;
                  goto end_pack_switch;
                case 954:  // extsbx
                  mu.op = MicroOpCode::EXTSB;
                  mu.rd = next.inst.RA;
                  mu.ra = next.inst.RS;
                  mu.rb = 0;
                  mu.rc = rc_of(next);
                  mu.imm = 0;
                  goto end_pack_switch;
                case 922:  // extshx
                  mu.op = MicroOpCode::EXTSH;
                  mu.rd = next.inst.RA;
                  mu.ra = next.inst.RS;
                  mu.rb = 0;
                  mu.rc = rc_of(next);
                  mu.imm = 0;
                  goto end_pack_switch;
                case 24:  // slwx
                  mu.op = MicroOpCode::SLW_VAR;
                  mu.rd = next.inst.RA;
                  mu.ra = next.inst.RS;
                  mu.rb = next.inst.RB;
                  mu.rc = rc_of(next);
                  mu.imm = 0;
                  goto end_pack_switch;
                case 536:  // srwx
                  mu.op = MicroOpCode::SRW_VAR;
                  mu.rd = next.inst.RA;
                  mu.ra = next.inst.RS;
                  mu.rb = next.inst.RB;
                  mu.rc = rc_of(next);
                  mu.imm = 0;
                  goto end_pack_switch;
                case 792:  // srawx
                  mu.op = MicroOpCode::SRAW_VAR;
                  mu.rd = next.inst.RA;
                  mu.ra = next.inst.RS;
                  mu.rb = next.inst.RB;
                  mu.rc = rc_of(next);
                  mu.imm = 0;
                  goto end_pack_switch;
                case 824:  // srawix
                  mu.op = MicroOpCode::SRAWI_IMM;
                  mu.rd = next.inst.RA;
                  mu.ra = next.inst.RS;
                  mu.rb = 0;
                  mu.rc = rc_of(next);
                  mu.imm = static_cast<u32>(next.inst.SH & 31u);
                  goto end_pack_switch;
                default:
                  // Not supported; undo reservation and stop packing.
                  --mop.count;
                  j = code_block.m_num_instructions;  // force stop
                  goto end_pack_switch;
                }
                // Common reg-reg logicals fallthrough: set standard fields.
                mu.rd = next.inst.RA;
                mu.ra = next.inst.RS;
                mu.rb = next.inst.RB;
                mu.rc = rc_of(next);
                mu.imm = 0;
                break;
              }
              default:
                --mop.count;
                j = code_block.m_num_instructions;  // force stop
                break;
              }
            end_pack_switch:

              // iCube: record the CR fields this packed op had its record bit eliminated on (rc_of cleared
              // mu.rc), so the fusion validate can exclude them from its all-8-field CR compare. Keyed on
              // the per-op CodeOp (`next` == op[j_start]); only when the op was actually committed
              // (j < num: the force-stop default sets j = num and backed the op out). When the flag is off
              // DeadFlagElimApplies is bypassed and this stays empty — byte-identical to before.
              if (s_dead_flag_elim && j < code_block.m_num_instructions && DeadFlagElimApplies(next))
                packed_elim_cr |= next.crOut;

              // Charge cycles for every consumed op AFTER op[i] (charged at the loop top). Key on
              // j_start, NOT the post-fold j: `next` == op[j_start], and the fold loops already charged
              // op[j_start+1..j]. The `j < num` half suppresses the force-stop default (j set to num).
              if (j_start != i && j < code_block.m_num_instructions)
                js.downcountAmount += next.opinfo->num_cycles;

              if (j < code_block.m_num_instructions)
                last_consumed = j;
            }

            if (mop.count > 0)
            {
              // All packed ops are non-terminal (canEndBlock hard-stopped the run), so write_pc is
              // always false here. Emit one callback for the consumed run [i..last_consumed].
              emit_fused(mop, i, last_consumed);
              i = last_consumed;  // outer ++i advances to the next unconsumed op
              continue;
            }
            // mop.count == 0: either nothing matched (last_consumed == i -> fall through to the generic
            // paths so op[i] is still emitted exactly once) or we consumed a run of pure NOP-eliminated
            // ops (last_consumed > i). In the latter case the ops are correctly elided AND already
            // charged in the packer, so skip them via i = last_consumed; continue; (re-emitting them
            // through the generic path would double-charge and re-execute them).
            if (last_consumed > i)
            {
              // With validate ON, still emit a (count==0) validate callback so the generic reference
              // runs the original NOP-eliminated ops and asserts they truly produce no state change —
              // i.e. the elision was sound. With validate OFF this elides silently (lean path).
              if (s_microop_fusion_validate)
                emit_fused(mop, i, last_consumed);  // mop.count == 0; generic-only reference
              i = last_consumed;
              continue;
            }
          }
        }

        // iCube: dead CR-flag elimination (MAIN_CIR_DEAD_FLAG_ELIM). The generic Interpret and the
        // specialized dispatch both decide "set CR0/CR1" by reading inst.Rc at RUNTIME (the specialized
        // switch calls the SAME opcode-keyed Interpreter::name handler the generic path would), so clearing
        // the Rc bit in the LOCAL operand instruction word makes BOTH skip the dead CR with the identical
        // battle-tested handler — no new handlers, no flag math. We NEVER mutate op.inst / m_code_buffer
        // (that would corrupt analysis/fusion/disasm); only this local copy is touched. func is keyed on
        // the ORIGINAL op.inst (opcode-identical for Rc 0/1). DeadFlagElimApplies enforces the FL_RC_BIT/
        // FL_RC_BIT_F guard, so always-record ops (andi./compares, whose bit 0 is immediate data, not Rc)
        // are excluded — clearing their "Rc" would corrupt the immediate AND not skip the CR. The PIC path
        // below is load/store-only (DeadFlagElimApplies is false for it), so it is unaffected. This op is
        // NOT on the InterpretAndCheckExceptions path (that branch is taken earlier, above the fusion
        // block) — and crDiscardable is reset at every canCauseException op anyway, so deadCR is false
        // there by construction. When the flag is off, dead is always false and inst == op.inst -> the
        // emitted stream is byte-identical to the flag-off baseline.
        const bool dead = s_dead_flag_elim && DeadFlagElimApplies(op);
        UGeckoInstruction elim_inst = op.inst;
        if (dead)
          elim_inst.Rc = 0;
        const auto func = Interpreter::GetInterpreterOp(op.inst);
        const InterpretOperands operands = {interpreter, func, js.compilerPC, elim_inst};
        bool emitted = false;
        // iCube: direct-pointer load/store (MAIN_CIR_PIC_LOADSTORE). Emitted FIRST and supersedes the
        // specialized path for the ops it covers. The handler is picked here, per opcode/form, so the
        // record is a plain InterpretOperands. Reaching this branch already implies !jo.memcheck (the
        // exception-path branch above diverts every FL_LOADSTORE op otherwise: MMU-mode titles and
        // watchpoints keep the generic handler); load_store_fast adds the accurate-d-cache gate.
        if (!emitted && load_store_fast && !op.canEndBlock)
        {
          if (const auto fast = CI_ClassifyLoadStore(op.inst))
          {
            const AnyCallback unchained =
                GetLoadStoreFastCallback(fast->kind, fast->indexed, fast->update, false, false);
            if (unchained != nullptr)
            {
              WriteChainable(unchained,
                             GetLoadStoreFastCallback(fast->kind, fast->indexed, fast->update, true,
                                                      false),
                             &operands, sizeof(operands));
              emitted = true;
            }
          }
        }
        // iCube: dead CR-flag elimination VALIDATE harness (MAIN_CIR_DEAD_FLAG_ELIM_VALIDATE). When BOTH
        // the elim flag and its validate flag are on, every eliminated op is emitted as a
        // InterpretDeadFlagValidate callback that double-runs (reference Rc-set inst vs the eliminated
        // Rc-cleared inst, the latter committed last = shipping behavior) and asserts every LIVE (non-
        // crOut) CR field matches — catching a wrongly-eliminated live flag. This supersedes the
        // specialized/generic emission for the op so the validation actually runs. Gated on `dead`, so
        // only the ops the shipping path would have eliminated pay the double-run; everything else takes
        // the unchanged paths below. Default OFF: when the validate flag is off this branch is never taken
        // and the eliminated op flows through the specialized/generic Interpret path with elim_inst.
        if (!emitted && dead && s_dead_flag_elim_validate)
        {
          // Aggregate-init the InterpretOperands base (copy-constructs its reference member) plus the two
          // added fields, mirroring SpecializedInterpretOperands' {operands, op_id} pattern. operands
          // carries the ELIMINATED (Rc-cleared) inst (the shipping run); ref_inst is the original Rc-set
          // inst (the CR reference); elim_cr_mask = op.crOut, the fields allowed to differ (all dead).
          const InterpretDeadFlagValidateOperands vop = {operands, op.inst,
                                                         static_cast<u32>(op.crOut.m_val)};
          Write(op.canEndBlock ? CallbackCast(InterpretDeadFlagValidate<true>) :
                                 CallbackCast(InterpretDeadFlagValidate<false>),
                vop);
          emitted = true;
        }
        // iCube: dead-FPRF elimination (MAIN_CIR_DEAD_FPRF_ELIM). For an arithmetic FP/PS op whose FPRF is
        // proven dead (FPRFElimApplies), emit InterpretFPRFElim — identical to the generic Interpret but
        // the handler runs inside the dead-FPRF hint window so UpdateFPRF*'s classify is skipped. `operands`
        // already carries elim_inst (with the Rc bit cleared if dead-CR elim also applied), so the two
        // eliminations COMPOSE: a `.`-form FP op with both CR1 and FPRF dead skips both. FP arithmetic ops
        // are never on the specialized whitelist or the integer-only PIC path, so this would otherwise fall
        // through to the generic Interpret below; emitting here supersedes that. When the validate flag is
        // on, route to the double-run harness instead (committed-last shipping run = the eliminated form).
        // Default OFF: when s_dead_fprf_elim is false no FP op is ever wrapped, so the stream is byte-
        // identical to the flag-off baseline AND the hint is never set true (the helpers never early-return).
        if (!emitted && s_dead_fprf_elim && FPRFElimApplies(op))
        {
          if (s_dead_fprf_elim_validate)
          {
            Write(op.canEndBlock ? CallbackCast(InterpretFPRFElimValidate<true>) :
                                   CallbackCast(InterpretFPRFElimValidate<false>),
                  operands);
          }
          else if (const AnyCallback direct =
                       op.canEndBlock ? nullptr : GetInterpretDirectNoFPRFCallback(func, false))
          {
            WriteChainable(direct, GetInterpretDirectNoFPRFCallback(func, true), &operands,
                           sizeof(operands));
          }
          else
          {
            Write(op.canEndBlock ? CallbackCast(InterpretFPRFElim<true>) :
                                   CallbackCast(InterpretFPRFElim<false>),
                  operands);
          }
          emitted = true;
        }
        // iCube: route whitelisted hot ops to the specialized dispatch. We emit ONE of two marker
        // callbacks (write_pc false/true) plus a SpecializedInterpretOperands payload that carries the
        // InterpretOperands prefix verbatim and the compact op-id ExecuteOneBlock jump-tables on.
        // write_pc == op.canEndBlock, matching the generic Interpret selection. Cold/non-whitelisted
        // ops fall through to the unchanged generic emission below.
        //
        // FOUR INDEPENDENT FLAGS gate this (the four whitelists are DISJOINT, so the nested ternary is
        // unambiguous): FP load/stores (IsFpLsSpecializedOp) are gated on the default-OFF s_specialized_fp_ls
        // (MAIN_CIR_SPECIALIZED_FP_LS); paired-single quantized load/stores (IsPsqSpecializedOp) are gated on
        // the default-OFF s_specialized_psq (MAIN_CIR_SPECIALIZED_PSQ); FP + paired-single ARITHMETIC ops
        // (IsFpArithSpecializedOp) are gated on the default-OFF s_specialized_fp_arith
        // (MAIN_CIR_SPECIALIZED_FP_ARITH); every other specialized op (ALU +
        // integer LS) is gated on the default-ON s_specialized_ops. So integer specialization stays on by
        // default while FP-LS, psq, and FP/PS arith stay opt-in/A/B-able. When the relevant flag is OFF the op's marker
        // callback is never written and it falls through to the generic Interpret emit, so the flag-off
        // callback stream is byte-identical to stock. Because this whole block is inside the DoJit ELSE
        // branch (fp-exceptions+memcheck off), FP-LS/psq specialize ONLY when the generic path would have
        // used Interpret<write_pc> — so specialized ≡ generic by construction. (psq dispatch specialization
        // is ORTHOGONAL to MAIN_CIR_PSQ_FASTPATH, which optimizes COMPUTE inside the handler body.)
        if (!emitted && IsSpecializedOp(func) &&
            (IsFpLsSpecializedOp(func) ?
                 s_specialized_fp_ls :
                 (IsPsqSpecializedOp(func) ?
                      s_specialized_psq :
                      (IsFpArithSpecializedOp(func) ? s_specialized_fp_arith : s_specialized_ops))))
        {
          const SpecializedInterpretOperands spec_operands = {operands,
                                                              static_cast<u16>(SpecOpId(func))};
          if (!op.canEndBlock && !s_specialized_ops_validate)
          {
            // The direct record replaces the op-id switch for every op on the specialized list.
            WriteChainable(GetInterpretDirectCallback(func, false),
                           GetInterpretDirectCallback(func, true), &operands, sizeof(operands));
          }
          else
          {
            Write(op.canEndBlock ? CallbackCast(InterpretSpecialized<true>) :
                                   CallbackCast(InterpretSpecialized<false>),
                  spec_operands);
          }
          emitted = true;
        }
        if (!emitted)
        {
          // iCube 2026-09-17: bcx (primary opcode 16) terminals take the inline conditional-branch
          // handler unless debugging is on (branch watch needs the generic Interpreter::bcx).
          // iCube: bc / bclr that test exactly one thing (a CR bit, or the CTR) and do not link get
          // the specialized branch. Mid-block (long blocks) it also does ContinueIfNpc's job, so no
          // such record follows; an idle-loop branch always leaves the block and takes the plain form.
          const bool is_bc = op.inst.OPCD == 16;
          const bool is_bclr = op.inst.OPCD == 19 && op.inst.SUBOP10 == 16;
          const bool bo_checks_ctr = (op.inst.BO & BO_DONT_DECREMENT_FLAG) == 0;
          const bool bo_checks_cond = (op.inst.BO & BO_DONT_CHECK_CONDITION) == 0;
          if (op.canEndBlock && (is_bc || is_bclr) && !IsDebuggingEnabled() && !op.inst.LK &&
              bo_checks_ctr != bo_checks_cond)
          {
            const bool merged_continue =
                mid_block_terminal && !op.branchIsIdleLoop && !op.branchIsCtrIdleLoop;
            const u32 cr_bit = op.inst.BI & 3;
            // Fuse with the compare in front of it: the previous INSTRUCTION is a compare on the CR
            // field this branch tests, and its micro-op is the last thing on the tape.
            int fused_cmp = -1;
            if (bo_checks_cond && i > 0 && last_micro_record != nullptr &&
                (is_bc || (s_compare_return_fusion && is_bclr && cr_bit == 2 &&
                           (last_micro.op == MicroOpCode::CMPL_U_RR ||
                            last_micro.op == MicroOpCode::CMP_S_IMM))) &&
                last_micro_index == i - 1 && !m_code_buffer[i - 1].skip &&
                last_micro_record + sizeof(AnyCallback) + sizeof(MicroOpPayload) == GetCodePtr() &&
                last_micro.rd == (op.inst.BI >> 2))
            {
              switch (last_micro.op)
              {
              case MicroOpCode::CMP_S_RR: fused_cmp = 0; break;
              case MicroOpCode::CMPL_U_RR: fused_cmp = is_bclr ? CI_CMPL_RETURN : 1; break;
              case MicroOpCode::CMP_S_IMM: fused_cmp = is_bclr ? CI_CMP_IMM_RETURN : 2; break;
              case MicroOpCode::CMPL_U_IMM: fused_cmp = 3; break;
              default: break;
              }
            }
            if (fused_cmp >= 0)
            {
              const int compare_load_form =
                  compare_load_record ?
                      CI_FusedLoadForm(compare_load, last_micro, fused_cmp, cr_bit, s_load_fusion) :
                      -1;
              const bool with_load = compare_load_form >= 0;
              if (with_load)
                fused_cmp = compare_load_form;
              RewindTo(with_load ? compare_load_record : last_micro_record);
              last_micro_record = nullptr;
              const CmpBranchOperands fused_operands = {js.compilerPC, op.inst, 0,
                                                        last_micro.ra,  last_micro.rb,
                                                        last_micro.rd,  with_load ? compare_load.ra : u8{0},
                                                        last_micro.imm, with_load ? compare_load.imm : 0};
              cond_branch_record = merged_continue ? GetWritableCodePtr() : nullptr;
              cond_branch_size = sizeof(fused_operands);
              WriteChainable(GetCmpBranchCallback(fused_cmp, cr_bit, merged_continue, false),
                             GetCmpBranchCallback(fused_cmp, cr_bit, merged_continue, true),
                             &fused_operands, sizeof(fused_operands));
            }
            else
            {
              const CondBranchOperands branch_operands = {js.compilerPC, op.inst, 0, 0};
              cond_branch_record = merged_continue ? GetWritableCodePtr() : nullptr;
              cond_branch_size = sizeof(branch_operands);
              WriteChainable(
                  GetBranchCondCallback(cr_bit, bo_checks_ctr, is_bclr, merged_continue, false),
                  GetBranchCondCallback(cr_bit, bo_checks_ctr, is_bclr, merged_continue, true),
                  &branch_operands, sizeof(branch_operands));
            }
          }
          else if (merged_terminal != 0)
          {
            // Folded into the LinkBlock that WriteEndBlock emits below: no terminal record.
          }
          else if (mid_block_terminal && op.inst.OPCD == 18 && !IsDebuggingEnabled() &&
                   !op.branchIsIdleLoop && !op.branchIsCtrIdleLoop)
          {
            // A followed b / bl: the block simply carries on at the target, and nothing downstream
            // reads pc or npc before the next terminal rewrites them. All that is left of the
            // instruction is bl's LR write.
            if (op.inst.LK)
            {
              const MicroOpPayload record = {static_cast<u8>(SPR_LR), 0, 0, 0, js.compilerPC + 4};
              const auto code = static_cast<size_t>(MicroOpCode::CONST_SPR);
              WriteChainable(MicroOpHandlers::table[0][code], MicroOpHandlers::table[1][code],
                             &record, sizeof(record));
            }
          }
          else if (op.canEndBlock && op.inst.OPCD == 16 && !IsDebuggingEnabled())
            WriteChainable(AnyCallback{InterpretBcx<false>}, AnyCallback{InterpretBcx<true>}, &operands,
                           sizeof(operands));
          else if (op.canEndBlock && op.inst.OPCD == 18 && !IsDebuggingEnabled())
            WriteChainable(AnyCallback{InterpretBx<false>}, AnyCallback{InterpretBx<true>}, &operands,
                           sizeof(operands));
          else if (op.canEndBlock && op.inst.OPCD == 19 && op.inst.SUBOP10 == 16 &&
                   !IsDebuggingEnabled())
            WriteChainable(AnyCallback{InterpretBclr<false>}, AnyCallback{InterpretBclr<true>}, &operands,
                           sizeof(operands));
          else if (op.canEndBlock && op.inst.OPCD == 19 && op.inst.SUBOP10 == 528 &&
                   !IsDebuggingEnabled())
            WriteChainable(AnyCallback{InterpretBcctr<false>}, AnyCallback{InterpretBcctr<true>}, &operands,
                           sizeof(operands));
          else if (op.canEndBlock)
            Write(CallbackCast(Interpret<true>), operands);
          else if (const AnyCallback direct = GetInterpretDirectCallback(func, false))
            WriteChainable(direct, GetInterpretDirectCallback(func, true), &operands,
                           sizeof(operands));
          else
            WriteChainable(AnyCallback{InterpretChained<false>}, AnyCallback{InterpretChained<true>},
                           &operands, sizeof(operands));
        }
      }

      // iCube: long blocks. Decide what follows a mid-block terminal:
      //  - idle-loop branches always leave (as in the JITs), so they keep the plain exit below and
      //    whatever the analyzer appended after them is never reached;
      //  - a branch that always goes on (followed b/bl, always-taken bc, tw/twi, whose trap already
      //    left through the exception check) needs no exit records at all;
      //  - anything else is conditional: ContinueIfNpc guards the exit records.
      const bool idle_branch = op.branchIsIdleLoop || op.branchIsCtrIdleLoop;
      const bool always_continues =
          mid_block_terminal && !idle_branch &&
          (mid_block_trap || op.inst.OPCD == 18 ||
           (op.inst.OPCD == 16 && (op.inst.BO & BO_DONT_DECREMENT_FLAG) != 0 &&
            (op.inst.BO & BO_DONT_CHECK_CONDITION) != 0));
      if (always_continues)
        continue;
      u8* continue_record = nullptr;
      if (mid_block_terminal && !idle_branch && cond_branch_record == nullptr)
      {
        continue_record = GetWritableCodePtr();
        const ContinueIfNpcOperands continue_operands = {m_code_buffer[i + 1].address, 0};
        WriteChainable(AnyCallback{ContinueIfNpc<false>}, AnyCallback{ContinueIfNpc<true>},
                       &continue_operands, sizeof(continue_operands));
      }
      if (op.branchIsIdleLoop)
        Write(CheckIdle, {m_system.GetCoreTiming(), js.blockStart});
      // A counted delay may consume only the remaining budget for this slice.
      if (op.branchIsCtrIdleLoop && !IsProfilingEnabled() && !IsDebuggingEnabled() &&
          !HLE::TryReplaceFunction(m_ppc_symbol_db, js.blockStart, PowerPC::CoreMode::JIT) &&
          !HLE::TryReplaceFunction(m_ppc_symbol_db, op.address, PowerPC::CoreMode::JIT))
      {
        const u32 fallthrough_pc = op.address + 4;
        Write(FastForwardCtrIdle, {js.downcountAmount, js.blockStart, fallthrough_pc});
      }
      if (op.canEndBlock)
      {
        // iCube: pass the STATIC branch target for linking. Exclude idle-loop terminals: their
        // preceding idle or counted-delay handler can consume the remaining slice, so a
        // link would bail anyway — keep them on the plain EndBlock path for clarity. Non-static
        // terminals carry branchTo==UINT32_MAX and so are not linkable inside WriteEndBlock.
        const bool idle_terminal = op.branchIsIdleLoop || op.branchIsCtrIdleLoop;
        // iCube: blr/bctr (bclr/bcctr: primary 19, sub 16/528) never touch MSR, so their computed
        // successor may be followed through the dynamic inline cache. sc/rfi/mtmsr/isync and broken
        // blocks stay on the plain EndBlock path.
        const bool dyn_terminal = !idle_terminal && op.inst.OPCD == 19 &&
                                  (op.inst.SUBOP10 == 16 || op.inst.SUBOP10 == 528);
        // b / bl: the static target is the only possible npc. The same holds for the exit of a
        // mid-block bc, which is only reached when the branch was taken.
        const bool always_taken =
            op.inst.OPCD == 18 || (op.inst.OPCD == 16 && mid_block_terminal && !idle_terminal);
        // iCube: tag the terminal kind for the dyn-link miss census. The cache is MONOMORPHIC (one
        // last-successor slot per exit), so which terminal misses tells you which fix applies: a
        // `blr` that misses on pc is a multi-caller return (wants a return-address stack), a `bctr`
        // that misses on pc is polymorphic indirect dispatch (wants an N-way cache), and a miss on
        // generation is invalidation churn, which is neither.
        const u32 exit_kind =
            idle_terminal ? 5 :
            (op.inst.OPCD == 19 && op.inst.SUBOP10 == 16) ? 3 :
            (op.inst.OPCD == 19 && op.inst.SUBOP10 == 528) ? 4 :
            (op.inst.OPCD == 18) ? 0 :
            (op.inst.OPCD == 16) ? (mid_block_terminal ? 1 : 2) : 5;
        WriteEndBlock(idle_terminal ? 0xFFFFFFFF : op.branchTo, dyn_terminal, always_taken,
                      merged_terminal, js.compilerPC + 4, exit_kind);
      }
      if (cond_branch_record != nullptr && !HasWriteFailed())
      {
        // `skip` sits at the same offset in both record types.
        static_assert(offsetof(CondBranchOperands, skip) == offsetof(CmpBranchOperands, skip));
        u8* const exits_begin = cond_branch_record + sizeof(AnyCallback) + cond_branch_size;
        const u32 skip = static_cast<u32>(GetCodePtr() - exits_begin);
        std::memcpy(cond_branch_record + sizeof(AnyCallback) + offsetof(CondBranchOperands, skip),
                    &skip, sizeof(skip));
      }
      if (continue_record != nullptr && !HasWriteFailed())
      {
        // The exit records are in place: tell ContinueIfNpc how far to hop over them.
        u8* const exits_begin = continue_record + sizeof(AnyCallback) + sizeof(ContinueIfNpcOperands);
        const u32 skip = static_cast<u32>(GetCodePtr() - exits_begin);
        std::memcpy(continue_record + sizeof(AnyCallback) + offsetof(ContinueIfNpcOperands, skip),
                    &skip, sizeof(skip));
      }
    }
  }
  if (code_block.m_broken)
  {
    Write(WriteBrokenBlockNPC, {nextPC});
    WriteEndBlock();  // broken block: npc forced to nextPC, not a static target -> plain EndBlock
  }

  if (HasWriteFailed())
  {
    WARN_LOG_FMT(DYNA_REC, "JIT ran out of space in code region during code generation.");
    return false;
  }
  return true;
}

void CachedInterpreter::EraseSingleBlock(const JitBlock& block)
{
  m_block_cache.EraseSingleBlock(block);
  FreeRanges();
}

std::vector<JitBase::MemoryStats> CachedInterpreter::GetMemoryStats() const
{
  return {{"free", m_free_ranges.get_stats()}};
}

std::size_t CachedInterpreter::DisassembleNearCode(const JitBlock& block,
                                                   std::ostream& stream) const
{
  return Disassemble(block, stream);
}

std::size_t CachedInterpreter::DisassembleFarCode(const JitBlock& block, std::ostream& stream) const
{
  stream << "N/A\n";
  return 0;
}

void CachedInterpreter::ClearCache()
{
  // The whole tape is about to be reused: no pending dynamic-link fill may survive (see FreeRanges).
  BumpDynLinkGeneration();
  m_block_cache.Clear();
  m_block_cache.ClearRangesToFree();
  ClearCodeSpace();
  ResetFreeMemoryRanges();
  RefreshConfig();
  Host_JitCacheInvalidation();
}

void CachedInterpreter::LogGeneratedCode() const
{
  std::ostringstream stream;

  stream << "\nPPC Code Buffer:\n";
  for (const PPCAnalyst::CodeOp& op :
       std::span{m_code_buffer.data(), code_block.m_num_instructions})
  {
    fmt::print(stream, "0x{:08x}\t\t{}\n", op.address,
               Common::GekkoDisassembler::Disassemble(op.inst.hex, op.address));
  }

  stream << "\nHost Code:\n";
  Disassemble(*js.curBlock, stream);

  // TODO C++20: std::ostringstream::view()
  DEBUG_LOG_FMT(DYNA_REC, "{}", std::move(stream).str());
}

// iCube: gather-pipe store self-test. See the contract on CIRSelfTest::RunGatherPipeSelfTest in the
// header. The point of the exercise is that the SHIPPING kernel (CI_GatherPipeCopyBytes — the one
// ExecuteFusedGpCopy calls) is what runs here, against an independent literal transcription of
// GPFifoManager::FastWrite8 + CheckGatherPipe + UpdateGatherPipe, so the test cannot pass by
// agreeing with itself. Everything runs on a scratch PowerPCState and a scratch pipe: no live
// emulation state is touched and nothing reaches the real GPFifoManager, the CP FIFO or the GPU.
namespace CIRSelfTest
{
namespace
{
using Burst = std::array<u8, GPFifo::GATHER_PIPE_SIZE>;

// Everything the two paths have to agree on, store by store.
struct Trace
{
  std::vector<Burst> bursts;         // the 32-byte chunks handed to UpdateGatherPipe, in order
  std::vector<u32> burst_after;      // 0-based index of the store whose append triggered each burst
  std::vector<std::size_t> pending;  // pipe byte count after EVERY store, bursts included
  std::array<u32, 32> gpr{};         // the GPR side of the fused `lbz`
};

// The unoptimized path, transcribed from Core/HW/GPFifo.cpp: Write8 is FastWrite8 then
// CheckGatherPipe; CheckGatherPipe is "if count >= GATHER_PIPE_SIZE, UpdateGatherPipe";
// UpdateGatherPipe bursts 32 bytes at a time and memmoves the spill back to the front.
void ReferenceRun(Trace& trace, u8* pipe, std::size_t preload, const u8* source,
                  const std::vector<u32>& value_index, const std::vector<u8>& dest)
{
  u8* ptr = pipe + preload;
  for (u32 k = 0; k < value_index.size(); ++k)
  {
    const u8 value = source[value_index[k]];
    trace.gpr[dest[k]] = value;

    *ptr = value;  // FastWrite8
    ptr += sizeof(u8);

    std::size_t count = static_cast<std::size_t>(ptr - pipe);  // CheckGatherPipe
    if (count >= GPFifo::GATHER_PIPE_SIZE)
    {
      std::size_t processed = 0;
      for (; count >= GPFifo::GATHER_PIPE_SIZE; processed += GPFifo::GATHER_PIPE_SIZE)
      {
        Burst chunk{};
        std::memcpy(chunk.data(), pipe + processed, GPFifo::GATHER_PIPE_SIZE);
        trace.bursts.push_back(chunk);
        trace.burst_after.push_back(k);
        count -= GPFifo::GATHER_PIPE_SIZE;
      }
      std::memmove(pipe, pipe + processed, count);
      ptr = pipe + count;
    }
    trace.pending.push_back(static_cast<std::size_t>(ptr - pipe));
  }
}

// Stands in for GPFifoManager::UpdateGatherPipe, which is all FastCheckGatherPipe does once the pipe
// is full: burst 32 bytes at a time, keep the spill, rewind gather_pipe_ptr. Recording the chunk
// replaces CopyToEmu + GatherPipeBursted — the only part that would reach the GPU.
void ScratchUpdateGatherPipe(PowerPC::PowerPCState& state, Trace& trace, u32 store_index)
{
  u8* const base = state.gather_pipe_base_ptr;
  std::size_t count = static_cast<std::size_t>(state.gather_pipe_ptr - base);
  std::size_t processed = 0;
  for (; count >= GPFifo::GATHER_PIPE_SIZE; processed += GPFifo::GATHER_PIPE_SIZE)
  {
    Burst chunk{};
    std::memcpy(chunk.data(), base + processed, GPFifo::GATHER_PIPE_SIZE);
    trace.bursts.push_back(chunk);
    trace.burst_after.push_back(store_index);
    count -= GPFifo::GATHER_PIPE_SIZE;
  }
  std::memmove(base, base + processed, count);
  state.gather_pipe_ptr = base + count;
}

struct Case
{
  const char* name;
  std::size_t preload;       // bytes already sitting in the pipe when the run starts
  std::vector<s16> offsets;  // the run's lbz displacements, in program order (empty = 0..31)
};
}  // namespace

std::string RunGatherPipeSelfTest()
{
  std::string out;
  u32 failures = 0;
  const auto check = [&](bool ok, const std::string& line) {
    if (!ok)
      ++failures;
    out += fmt::format("{} {}\n", ok ? "ok  " : "FAIL", line);
  };

  // --- 1. The address classifier, against the mask MMU::WriteToHardware uses. -------------------
  // The low 12 bits are deliberately ignored: 750CL section 9.4.2 / Dolphin bug 8386 (Pac-Man
  // World 3) — a noncacheable store matching WPAR[GB_ADDR] with a nonzero tail still lands in the
  // pipe, so narrowing this mask would silently drop those stores on the floor.
  struct AddrCase
  {
    u32 physical;
    bool expected;
  };
  static constexpr AddrCase kAddrCases[] = {
      {GPFifo::GATHER_PIPE_PHYSICAL_ADDRESS, true},
      {GPFifo::GATHER_PIPE_PHYSICAL_ADDRESS + 1, true},  // Pac-Man World 3's misaligned tail
      {GPFifo::GATHER_PIPE_PHYSICAL_ADDRESS + 0xFFF, true},
      {GPFifo::GATHER_PIPE_PHYSICAL_ADDRESS + 0x1000, false},
      {GPFifo::GATHER_PIPE_PHYSICAL_ADDRESS - 1, false},
      {0x0C000000, false},
      {0xCC008000, false},  // an EFFECTIVE address: it must be BAT-translated before it can match
  };
  for (const AddrCase& c : kAddrCases)
  {
    const bool got = CI_GatherPipePhysicalMatch(c.physical);
    check(got == c.expected,
          fmt::format("classify {:#010x} -> {} (expected {})", c.physical, got, c.expected));
  }

  // --- 2. The byte kernel, against the transcribed GPFifoManager. -------------------------------
  // A 128 KiB scratch "page" (one BAT page, which is what the fused record's span guard bounds)
  // filled with a non-repeating pattern, so a dropped or reordered byte cannot alias a correct one.
  std::vector<u8> source(PowerPC::BAT_PAGE_SIZE);
  for (std::size_t i = 0; i < source.size(); ++i)
    source[i] = static_cast<u8>((i * 7 + (i >> 5) * 31 + 1) & 0xFF);

  const std::vector<Case> cases = {
      // The Need for Speed: Underground shape — a SCATTER of byte offsets, not a contiguous copy.
      {"nfs-scatter", 0, {0, 2, 3, 4, 6, 7, 8, 10, 11, 12, 14, 15, 16, 18, 19, 20, 22, 23}},
      {"short-no-burst", 0, {0, 1, 2, 3, 4, 5, 6, 7}},
      {"exactly-one-burst", 0, {}},       // 32 sequential offsets: bursts on the last store
      {"burst-on-first-store", 31, {}},   // pipe one byte short: bursts on store 0
      {"burst-mid-run", 7, {}},           // 32 stores from a 7-byte head: bursts at store 24
      {"negative-displacements", 0, {-8, -7, -6, -5, -4, -3, -2, -1, 0, 1, 2, 3}},
  };

  for (const Case& c : cases)
  {
    std::vector<s16> offsets = c.offsets;
    if (offsets.empty())
    {
      for (s16 k = 0; k < 32; ++k)
        offsets.push_back(k);
    }
    const u32 count = static_cast<u32>(offsets.size());
    // Displacements are relative to a base far enough inside the page that the negative ones stay
    // inside it — exactly the span guard ExecuteFusedGpCopy enforces at run time.
    const u32 load_base = 0x4000;
    std::vector<u32> value_index;
    std::vector<u8> dest;
    for (u32 k = 0; k < count; ++k)
    {
      value_index.push_back((load_base + static_cast<u32>(s32{offsets[k]})) &
                            (PowerPC::BAT_PAGE_SIZE - 1));
      // Reuse two registers the way the real NFS loop reuses r0 and r9.
      dest.push_back(static_cast<u8>((k % 2) == 0 ? 0 : 9));
    }

    Trace reference;
    {
      std::vector<u8> pipe(GPFifo::GATHER_PIPE_EXTRA_SIZE, 0);
      ReferenceRun(reference, pipe.data(), c.preload, source.data(), value_index, dest);
    }

    // (a) the shipping kernel driven ONE store at a time, so the pipe pointer after every single
    //     store is observable: a deferred, batched or reordered burst check cannot hide here.
    Trace per_store;
    {
      auto state = std::make_unique<PowerPC::PowerPCState>();
      std::vector<u8> pipe(GPFifo::GATHER_PIPE_EXTRA_SIZE, 0);
      state->gather_pipe_base_ptr = pipe.data();
      state->gather_pipe_ptr = pipe.data() + c.preload;
      for (u32 k = 0; k < count; ++k)
      {
        CI_GatherPipeCopyBytes(*state, source.data(), load_base, &offsets[k], &dest[k], 1,
                               [&] { ScratchUpdateGatherPipe(*state, per_store, k); });
        per_store.pending.push_back(
            static_cast<std::size_t>(state->gather_pipe_ptr - state->gather_pipe_base_ptr));
      }
      std::copy_n(std::begin(state->gpr), per_store.gpr.size(), per_store.gpr.begin());
    }

    // (b) the shipping kernel driven over the WHOLE run in ONE call — the way the fused record runs
    //     it — which exercises the in-loop flush and the pointer publish/reload around it. The burst
    //     index is recovered exactly: the pipe is flushed at exactly 32 bytes and rewinds to 0, so
    //     after the n-th burst (n from 0) the bytes consumed are (n + 1) * 32 = preload + appended.
    Trace fused;
    std::size_t fused_final_pending = 0;
    {
      auto state = std::make_unique<PowerPC::PowerPCState>();
      std::vector<u8> pipe(GPFifo::GATHER_PIPE_EXTRA_SIZE, 0);
      state->gather_pipe_base_ptr = pipe.data();
      state->gather_pipe_ptr = pipe.data() + c.preload;
      u32 burst_seq = 0;
      const auto flush = [&] {
        const std::size_t consumed =
            static_cast<std::size_t>(burst_seq + 1) * GPFifo::GATHER_PIPE_SIZE;
        const u32 store_index = static_cast<u32>(consumed - c.preload - 1);
        ++burst_seq;
        ScratchUpdateGatherPipe(*state, fused, store_index);
      };
      CI_GatherPipeCopyBytes(*state, source.data(), load_base, offsets.data(), dest.data(), count,
                             flush);
      std::copy_n(std::begin(state->gpr), fused.gpr.size(), fused.gpr.begin());
      fused_final_pending =
          static_cast<std::size_t>(state->gather_pipe_ptr - state->gather_pipe_base_ptr);
    }

    const std::size_t reference_final =
        reference.pending.empty() ? c.preload : reference.pending.back();
    check(per_store.bursts == reference.bursts && per_store.burst_after == reference.burst_after &&
              per_store.pending == reference.pending && per_store.gpr == reference.gpr,
          fmt::format("{}: per-store pipe pointer, burst payloads, burst store-indices and GPR "
                      "writes all match GPFifoManager::Write8 ({} stores, preload {})",
                      c.name, count, c.preload));
    check(fused.bursts == reference.bursts,
          fmt::format("{}: one-call fused run hands the FIFO byte-identical bursts ({} burst(s))",
                      c.name, reference.bursts.size()));
    check(fused.burst_after == reference.burst_after,
          fmt::format("{}: one-call fused run fires each burst on the same store index", c.name));
    check(fused.gpr == reference.gpr,
          fmt::format("{}: one-call fused run leaves the same GPR values", c.name));
    check(fused_final_pending == reference_final,
          fmt::format("{}: one-call fused run leaves {} pending byte(s) (reference {})", c.name,
                      fused_final_pending, reference_final));
  }

  // --- 3. Paired-single stores (psq_st / psq_stx, float type), against two Write32 calls. --------
  // The generic handler converts each lane with ConvertToSingleFTZ and hands the MMU a u64 (or a
  // u32 when W is set); MMU::Write<u64> is two 4-byte WriteToHardware calls, and for the pipe each
  // is GPFifoManager::Write32 = FastWrite32 + CheckGatherPipe. The shipping kernel appends both
  // words and checks once, so what has to match is what the FIFO is handed (the burst payloads, in
  // order) and the pipe byte count after every instruction.
  struct PsqStore
  {
    u64 ps0;
    u64 ps1;
    bool single;
  };
  struct PsqCase
  {
    const char* name;
    std::size_t preload;
    std::vector<PsqStore> stores;
  };
  const auto bits = [](double d) { return std::bit_cast<u64>(d); };
  // Lanes the float conversion treats differently: ordinary values, both zeros, infinity, a NaN,
  // and doubles around the exponent (896) below which ConvertToSingleFTZ flushes to a signed zero.
  const std::vector<u64> lanes = {
      bits(1.0),         bits(-2.5),        bits(0.0),         bits(-0.0),
      bits(3.14159265),  bits(-1.0e-30),    0x7FF0000000000000, 0x7FF8000000000001,
      0x0000000000000001, 0x3800000000000000, 0x3810000000000000, 0xB80FFFFFFFFFFFFF,
      0x47EFFFFFE0000000, bits(-65536.75),
  };
  const auto make_stores = [&](u32 count, u32 single_every) {
    std::vector<PsqStore> stores;
    for (u32 k = 0; k < count; ++k)
    {
      stores.push_back({lanes[(k * 2) % lanes.size()], lanes[(k * 2 + 1) % lanes.size()],
                        single_every != 0 && (k % single_every) == single_every - 1});
    }
    return stores;
  };
  const std::vector<PsqCase> psq_cases = {
      // GXLoadPosMtxImm: a command byte and a 32-bit header already in the pipe, then six pairs.
      {"psq-matrix-load", 5, make_stores(6, 0)},
      {"psq-pair-fills-exactly", 24, make_stores(1, 0)},
      {"psq-pair-straddles-burst", 28, make_stores(1, 0)},
      {"psq-pair-from-odd-count", 29, make_stores(3, 0)},
      {"psq-single-from-31", 31, make_stores(1, 1)},
      {"psq-singles", 0, make_stores(9, 1)},
      {"psq-mixed-long", 3, make_stores(28, 3)},
  };

  for (const PsqCase& c : psq_cases)
  {
    const u32 count = static_cast<u32>(c.stores.size());

    Trace reference;
    {
      std::vector<u8> pipe(GPFifo::GATHER_PIPE_EXTRA_SIZE, 0);
      u8* ptr = pipe.data() + c.preload;
      const auto write32 = [&](u32 value, u32 store_index) {
        const u32 be = Common::swap32(value);  // FastWrite32
        std::memcpy(ptr, &be, sizeof(u32));
        ptr += sizeof(u32);
        std::size_t pending = static_cast<std::size_t>(ptr - pipe.data());  // CheckGatherPipe
        if (pending >= GPFifo::GATHER_PIPE_SIZE)
        {
          std::size_t processed = 0;
          for (; pending >= GPFifo::GATHER_PIPE_SIZE; processed += GPFifo::GATHER_PIPE_SIZE)
          {
            Burst chunk{};
            std::memcpy(chunk.data(), pipe.data() + processed, GPFifo::GATHER_PIPE_SIZE);
            reference.bursts.push_back(chunk);
            reference.burst_after.push_back(store_index);
            pending -= GPFifo::GATHER_PIPE_SIZE;
          }
          std::memmove(pipe.data(), pipe.data() + processed, pending);
          ptr = pipe.data() + pending;
        }
      };
      for (u32 k = 0; k < count; ++k)
      {
        write32(ConvertToSingleFTZ(c.stores[k].ps0), k);
        if (!c.stores[k].single)
          write32(ConvertToSingleFTZ(c.stores[k].ps1), k);
        reference.pending.push_back(static_cast<std::size_t>(ptr - pipe.data()));
      }
    }

    Trace fast;
    {
      auto state = std::make_unique<PowerPC::PowerPCState>();
      std::vector<u8> pipe(GPFifo::GATHER_PIPE_EXTRA_SIZE, 0);
      state->gather_pipe_base_ptr = pipe.data();
      state->gather_pipe_ptr = pipe.data() + c.preload;
      for (u32 k = 0; k < count; ++k)
      {
        if (CI_GatherPipeAppendPsqFloat(*state, c.stores[k].ps0, c.stores[k].ps1,
                                        c.stores[k].single))
        {
          ScratchUpdateGatherPipe(*state, fast, k);
        }
        fast.pending.push_back(
            static_cast<std::size_t>(state->gather_pipe_ptr - state->gather_pipe_base_ptr));
      }
    }

    check(fast.bursts == reference.bursts,
          fmt::format("{}: psq float stores hand the FIFO byte-identical bursts ({} store(s), "
                      "preload {}, {} burst(s))",
                      c.name, count, c.preload, reference.bursts.size()));
    check(fast.burst_after == reference.burst_after,
          fmt::format("{}: each burst fires on the same instruction", c.name));
    check(fast.pending == reference.pending,
          fmt::format("{}: pipe byte count matches after every instruction", c.name));
  }

  out += fmt::format("{}: {} failure(s)\n", failures == 0 ? "PASS" : "FAIL", failures);
  return out;
}
}  // namespace CIRSelfTest
