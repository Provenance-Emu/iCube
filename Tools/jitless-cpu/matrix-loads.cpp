// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

// ARM64 host, run from repository root with the fmt submodule checked out.
// clang++ -D_M_ARM_64=1 -O3 -std=c++23 -ISource/Core -IExternals/fmt/fmt/include
// Tools/jitless-cpu/matrix-loads.cpp
#include <array>
#include <cassert>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <random>

#include "Common/Swap.h"
#include "Core/PowerPC/CachedInterpreter/CIRMatrix.h"
#include "Core/PowerPC/Interpreter/Interpreter_FPUtils.h"

using Bytes = std::array<u8, 64>;
using Results = std::array<u64, 16>;

static void Scalar(const Bytes &bytes, Results &out) {
  for (int i = 0; i < 16; ++i) {
    u32 value;
    std::memcpy(&value, bytes.data() + 4 * i, sizeof(value));
    out[i] = ConvertToDouble(Common::swap32(value));
  }
}

static void Vector(const Bytes &bytes, Results &out) {
  CIR::LoadMatrix(
      bytes.data(),
      [&](u32 i, u64 a, u64 b) {
        out[2 * i] = a;
        out[2 * i + 1] = b;
      },
      ConvertToDouble);
}

static void Check() {
  const u32 first = 0xe0c90000;
  assert(CIR::MatrixStart(first));
  for (u32 invalid :
       {0xe0000000u, 0xe0c98000u, 0xe0c91000u, 0xe0c90004u, 0xe3290000u})
    assert(!CIR::MatrixStart(invalid));
  for (u32 k = 1; k < 8; k++) {
    const u32 tmp = k == 7 ? 9 : 10 + k % 2;
    const u32 add = 0x38090000 | tmp << 21 | k * 8;
    const u32 load = 0xe0000000 | (6 + k) << 21 | tmp << 16;
    assert(CIR::MatrixStep(first, k, add, load));
    for (u32 bit = 1; bit; bit <<= 1) {
      assert(!CIR::MatrixStep(first, k, add ^ bit, load));
      assert(!CIR::MatrixStep(first, k, add, load ^ bit));
    }
  }
  assert(!CIR::MatrixStep(first, 1, 0x39290008, 0xe0e90000));
  assert(CIR::MatrixSpan(64, 128, 0, true));
  assert(!CIR::MatrixSpan(68, 128, 0, true));
  assert(!CIR::MatrixSpan(2, 128, 0, true));
  assert(!CIR::MatrixSpan(8, 128, 1, true));
  assert(!CIR::MatrixSpan(8, 128, 0, false));

  std::mt19937 gen(0x1024);
  for (int n = 0; n < 65536; ++n) {
    Bytes b;
    for (int j = 0; j < 16; ++j) {
      const u32 edge[] = {0u,         0x80000000, 1,          0x807fffff,
                          0x00800000, 0x7f800000, 0xff800001, 0x7fc00123};
      u32 bits = Common::swap32(static_cast<u32>(n == 0 ? edge[j % 8] : gen()));
      std::memcpy(b.data() + j * 4, &bits, 4);
    }
    Results a, v;
    Scalar(b, a);
    Vector(b, v);
    assert(a == v);
  }
}

int main() {
  Check();
  Bytes b{};
  Results out{};
  for (int i = 0; i < 16; i++)
    b[i * 4] = i % 5 == 0 ? 0x80 : 0x3f;
  for (auto fn : {Scalar, Vector, Vector, Scalar, Scalar, Vector}) {
    constexpr int rounds = 1000000;
    const auto start = std::chrono::steady_clock::now();
    for (int i = 0; i < rounds; ++i) {
      b[7] = static_cast<u8>(i);
      fn(b, out);
      asm volatile("" : : "r"(out.data()) : "memory");
    }
    const auto elapsed = std::chrono::steady_clock::now() - start;
    std::printf("%s %.2f ns/matrix\n", fn == Scalar ? "scalar" : "neon",
                std::chrono::duration<double, std::nano>(elapsed).count() /
                    rounds);
  }
}
