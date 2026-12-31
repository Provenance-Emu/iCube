// Copyright 2024 Dolphin Emulator Project
// SPDX-License-Identifier: GPL-2.0-or-later

#pragma once

#include <bit>
#include <cstddef>
#include <cstdint>
#include <iosfwd>
#include <type_traits>

#include "Common/Assert.h"
#include "Common/CodeBlock.h"
#include "Common/CommonTypes.h"

// iCube Phase-0 gate-0 DECISIVE discriminator: pad the dominant operand structs by N bytes at COMPILE
// TIME, then A/B 2-3 core builds (N=0/32/96). Advance-safe by construction: every ExecuteOneBlock advance
// is sizeof(Operands)-driven and every LinkBlock distance is computed from m_code positions, so a larger
// struct keeps both consistent — no runtime hazard. Set per build (edit this 0 -> 32 -> 96 and clean-rebuild
// the core). N must be a multiple of 8 so Write<Operands>'s `sizeof % alignof(AnyCallback) == 0` still holds.
// Defined in this lowest shared header (included by CachedInterpreter.h) so EVERY TU that sees the operand
// structs computes the same sizeof — mismatched layouts across TUs would be an ODR/crash hazard.
#ifndef CIR_TAPE_PAD_BYTES
#define CIR_TAPE_PAD_BYTES 0
#endif
static_assert(CIR_TAPE_PAD_BYTES % 8 == 0,
              "CIR_TAPE_PAD_BYTES must be a multiple of 8 (AnyCallback alignment)");

namespace PowerPC
{
struct PowerPCState;
}

class CachedInterpreterEmitter
{
protected:
  // The return value of most callbacks is the distance in memory to the next callback.
  // If a callback returns 0, the block will be exited. The return value is signed to
  // support block-linking. 32-bit return values seem to perform better than 64-bit ones.
  template <class Operands>
  using Callback = s32 (*)(PowerPC::PowerPCState& ppc_state, const Operands& operands);
  using AnyCallback = s32 (*)(PowerPC::PowerPCState& ppc_state, const void* operands);

  template <class Operands>
  static consteval Callback<Operands> CallbackCast(Callback<Operands> callback)
  {
    return callback;
  }
  template <class Operands>
  static AnyCallback AnyCallbackCast(Callback<Operands> callback)
  {
    return std::bit_cast<AnyCallback>(callback);
  }
  static consteval AnyCallback AnyCallbackCast(AnyCallback callback) { return callback; }

  // Disassemble callbacks will always return the distance to the next callback.
  template <class Operands>
  using Disassemble = s32 (*)(std::ostream& stream, const Operands& operands);
  using AnyDisassemble = s32 (*)(std::ostream& stream, const void* operands);

  template <class Operands>
  static AnyDisassemble AnyDisassembleCast(Disassemble<Operands> disassemble)
  {
    return std::bit_cast<AnyDisassemble>(disassemble);
  }
  static consteval AnyDisassemble AnyDisassembleCast(AnyDisassemble disassemble)
  {
    return disassemble;
  }

public:
  CachedInterpreterEmitter() = default;
  explicit CachedInterpreterEmitter(u8* begin, u8* end) : m_code(begin), m_code_end(end) {}

  template <class Operands>
  void Write(Callback<Operands> callback, const Operands& operands)
  {
    // I would use std::is_trivial_v, but almost every operands struct uses
    // references instead of pointers to make the callback functions nicer.
    static_assert(
        std::is_trivially_copyable_v<Operands> && std::is_trivially_destructible_v<Operands> &&
        alignof(Operands) <= alignof(AnyCallback) && sizeof(Operands) % alignof(AnyCallback) == 0);
    Write(AnyCallbackCast(callback), &operands, sizeof(Operands));
  }
  void Write(AnyCallback callback) { Write(callback, nullptr, 0); }
  // iCube: write only the first `size` bytes of `operands` (a record whose tail is an unused fixed
  // array). `size` must keep the stream aligned; the callback must return the same distance.
  template <class Operands>
  void WriteTruncated(Callback<Operands> callback, const Operands& operands, std::size_t size)
  {
    static_assert(std::is_trivially_copyable_v<Operands> &&
                  std::is_trivially_destructible_v<Operands> &&
                  alignof(Operands) <= alignof(AnyCallback));
    ASSERT(size <= sizeof(Operands) && size % alignof(AnyCallback) == 0);
    Write(AnyCallbackCast(callback), &operands, size);
  }

  // iCube: record chaining. A chain-capable record has CHAIN_TAG set in its callback slot and comes in
  // two variants: `unchained` returns to the executor, `chained` tail-calls the record that follows it.
  // A record is written unchained; when the NEXT record written is chain-capable too and nothing was
  // emitted in between, the previous one is patched to continue into it, so a whole run of records
  // executes without coming back to the executor loop. The patch is `patch_size` bytes of
  // `patch_value` at `patch_offset` from the start of the record (its callback slot); a fused micro-op
  // run chains by swapping its END sentinel instead of its entry callback.
  static constexpr std::uintptr_t CHAIN_TAG = 1;
  void WriteChainable(AnyCallback unchained, const void* operands, std::size_t size,
                      std::size_t patch_offset, u64 patch_value, std::size_t patch_size);
  void WriteChainable(AnyCallback unchained, AnyCallback chained, const void* operands,
                      std::size_t size)
  {
    WriteChainable(unchained, operands, size, 0, reinterpret_cast<std::uintptr_t>(chained) | CHAIN_TAG,
                   sizeof(AnyCallback));
  }
  void SetChainingEnabled(bool enabled) { m_chaining_enabled = enabled; }
  // Forget the previous record, e.g. at the start of a block.
  void ResetChain() { m_chain_prev_end = nullptr; }
  // Take back the most recent record(s) so something else can be written in their place (emit-time
  // fusion of a record with the one after it). A predecessor already patched to chain into `to`
  // stays valid as long as what is written there next is chain-capable too.
  void RewindTo(u8* to)
  {
    m_code = to;
    ResetChain();
  }

  const u8* GetCodePtr() const { return m_code; }
  u8* GetWritableCodePtr() { return m_code; }
  const u8* GetCodeEnd() const { return m_code_end; }
  u8* GetWritableCodeEnd() { return m_code_end; }
  // Should be checked after a block of code has been generated to see if the code has been
  // successfully written to memory. Do not call the generated code when this returns true!
  bool HasWriteFailed() const { return m_write_failed; }

  void SetCodePtr(u8* begin, u8* end)
  {
    m_code = begin;
    m_code_end = end;
    m_write_failed = false;
    ResetChain();
  }

  ptrdiff_t GetWritableRegionDiff() { return 0; }
  void SetWritableRegionDiff(ptrdiff_t diff) {}

  static s32 PoisonCallback(PowerPC::PowerPCState& ppc_state, const void* operands);
  static s32 PoisonCallback(std::ostream& stream, const void* operands);

protected:
  // Blocks can be emitted into lower holes or rewound during fusion. The current
  // cursor alone therefore cannot bound the stale callbacks on a cache clear.
  u8* m_written_end = nullptr;

private:
  void Write(AnyCallback callback, const void* operands, std::size_t size);

  // Pointer to memory where code will be emitted to.
  u8* m_code = nullptr;
  // Pointer past the end of the memory region we're allowed to emit to.
  // Writes that would reach this memory are refused and will set the m_write_failed flag instead.
  u8* m_code_end = nullptr;
  // Set to true when a write request happens that would write past m_code_end.
  // Must be cleared with SetCodePtr() afterwards.
  bool m_write_failed = false;

  // iCube: the last chain-capable record written, and how to make it continue into a successor.
  bool m_chaining_enabled = false;
  u8* m_chain_prev_end = nullptr;
  u8* m_chain_patch_addr = nullptr;
  u64 m_chain_patch_value = 0;
  std::size_t m_chain_patch_size = 0;
};

class CachedInterpreterCodeBlock : public Common::CodeBlock<CachedInterpreterEmitter, false>
{
public:
  void AllocCodeSpace(std::size_t size)
  {
    m_written_end = nullptr;
    Common::CodeBlock<CachedInterpreterEmitter, false>::AllocCodeSpace(size);
  }

private:
  void PoisonMemory() override;
};
