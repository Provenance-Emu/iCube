"""Probe Metal compute lifetimes without a GPU, a game or the app."""
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

METAL = Path(__file__).resolve().parents[2] / "Source/Core/VideoBackends/Metal"


def run_probe(code, *options):
    with tempfile.TemporaryDirectory() as temp:
        exe = Path(temp) / "lifetime"
        subprocess.run(["c++", "-std=c++20", "-O2", "-I", str(METAL), *options,
                        "-", "-o", str(exe)], input=code, text=True, check=True)
        subprocess.run([exe], check=True)


class ComputeLifetimeTests(unittest.TestCase):
    @unittest.skipUnless(sys.platform == "darwin", "requires Apple's Metal framework")
    def test_descriptor_released_on_return(self):
        # Use the renderer's actual descriptor setup under its manual reference counting flags.
        source = (METAL / "MTLGfx.mm").read_text()
        setup = source[source.index("MTLComputePipelineReflection* reflection"):
                       source.index("[desc setComputeFunction:")]
        run_probe(DESCRIPTOR.replace("// SETUP", setup), "-x", "objective-c++",
                  "-fno-objc-arc", "-fobjc-weak", "-framework", "Metal", "-framework", "Foundation")

    def test_color_resolve_retires_with_renderer(self):
        # Compile the lazy creation path with a counted shader in place of the GPU.
        source = (METAL / "MTLGfx.mm").read_text()
        header = (METAL / "MTLGfx.h").read_text()
        fields = re.findall(r"std::unique_ptr<AbstractShader> \w+;", header)
        probe = RENDERER.replace("// FIELDS", "\n".join(fields))
        creation = source.index('"resolve_rgba8_ms"')
        begin = source.rindex("if (!", 0, creation)
        previous_line = source[:begin].rstrip().splitlines()[-1]
        if "static std::unique_ptr" in previous_line:
            begin = source.rindex(previous_line, 0, begin)
        end = source.index("SetComputeImageTexture(", creation)
        probe = probe.replace("// COLOR", source[begin:end])
        run_probe(probe, "-x", "c++")

    def test_depth_uses_raster_resolve(self):
        # The EFB depth copy is an R32F array. The raster shader selects the minimum
        # across samples. The old scalar compute kernel neither compiled nor matched it.
        self.assertNotIn("TryComputeResolveDepth(", (METAL / "MTLGfx.h").read_text())


DESCRIPTOR = r"""
#import <Metal/Metal.h>
#include "MRCHelpers.h"
#include <cstdio>

int main() {
  __weak MTLComputePipelineDescriptor* observed[128] = {};
  @autoreleasepool {
    for (auto& slot : observed) {
      // SETUP
      slot = static_cast<MTLComputePipelineDescriptor*>(desc);
      if (!slot)
        return 2;
    }
  }
  int live = 0;
  for (auto& slot : observed)
    live += slot != nil;
  std::printf("Live compute descriptors after 128 scopes: %d\n", live);
  return live != 0;
}
"""

RENDERER = r"""
#include <cstdio>
#include <memory>
enum class ShaderStage { Compute };
struct AbstractShader {
  static inline int created = 0, live = 0;
  AbstractShader() { ++created; ++live; }
  ~AbstractShader() { --live; }
};
struct Renderer {
  // FIELDS
  auto CreateShaderFromMSL(ShaderStage, const char*, const char*, const char*) {
    return std::make_unique<AbstractShader>();
  }
  bool color() {
    // COLOR
    return true;
  }
};
int main() {
  for (int session = 0; session < 64; ++session) {
    Renderer gfx;
    for (int i = 0; i < 4; ++i)
      if (!gfx.color())
        return 2;
  }
  std::printf("Resolve shaders created: %d, live: %d\n", AbstractShader::created, AbstractShader::live);
  return AbstractShader::created != 64 || AbstractShader::live != 0;
}
"""
