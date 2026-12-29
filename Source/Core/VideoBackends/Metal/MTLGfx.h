// Copyright 2022 Dolphin Emulator Project
// SPDX-License-Identifier: GPL-2.0-or-later

#pragma once

#include <memory>

#include <Metal/Metal.h>
#include <QuartzCore/QuartzCore.h>

#include "VideoCommon/AbstractGfx.h"

#include "VideoBackends/Metal/MRCHelpers.h"

namespace Metal
{
class Framebuffer;
class SpatialUpscaler;
class Texture;

// iCube: adds a completed command buffer's GPU time to the per-frame totals Gfx reports to
// PerformanceMetrics::SetGPUFrameTimes. upscale marks the MetalFX share. Any thread.
struct GPUTimeWindow;
std::shared_ptr<GPUTimeWindow> CurrentGPUTimeWindow();
void AddGPUTime(const std::shared_ptr<GPUTimeWindow>& window, id<MTLCommandBuffer> buffer,
                bool upscale);

class Gfx final : public ::AbstractGfx
{
public:
  Gfx(MRCOwned<CAMetalLayer*> layer);
  ~Gfx() override;

  bool IsHeadless() const override;

  std::unique_ptr<AbstractTexture> CreateTexture(const TextureConfig& config,
                                                 std::string_view name) override;
  std::unique_ptr<AbstractStagingTexture>
  CreateStagingTexture(StagingTextureType type, const TextureConfig& config) override;
  std::unique_ptr<AbstractFramebuffer>
  CreateFramebuffer(AbstractTexture* color_attachment, AbstractTexture* depth_attachment,
                    std::vector<AbstractTexture*> additional_color_attachments) override;

  std::unique_ptr<AbstractShader>
  CreateShaderFromSource(ShaderStage stage, std::string_view source,
                         VideoCommon::ShaderIncluder* shader_includer,
                         std::string_view name) override;
  std::unique_ptr<AbstractShader> CreateShaderFromBinary(ShaderStage stage, const void* data,
                                                         size_t length,
                                                         std::string_view name) override;
  std::unique_ptr<AbstractShader> CreateShaderFromMSL(ShaderStage stage, std::string msl,
                                                      std::string_view glsl, std::string_view name);
  std::unique_ptr<NativeVertexFormat>
  CreateNativeVertexFormat(const PortableVertexDeclaration& vtx_decl) override;
  std::unique_ptr<AbstractPipeline> CreatePipeline(const AbstractPipelineConfig& config,
                                                   const void* cache_data = nullptr,
                                                   size_t cache_data_length = 0) override;

  void Flush() override;
  void WaitForGPUIdle() override;
  void OnConfigChanged(u32 bits) override;

  void ClearRegion(const MathUtil::Rectangle<int>& target_rc, bool color_enable, bool alpha_enable,
                   bool z_enable, u32 color, u32 z) override;

  void SetPipeline(const AbstractPipeline* pipeline) override;
  void SetFramebuffer(AbstractFramebuffer* framebuffer) override;
  void SetAndDiscardFramebuffer(AbstractFramebuffer* framebuffer) override;
  void SetAndClearFramebuffer(AbstractFramebuffer* framebuffer, const ClearColor& color_value = {},
                              float depth_value = 0.0f) override;
  void SetScissorRect(const MathUtil::Rectangle<int>& rc) override;
  void SetTexture(u32 index, const AbstractTexture* texture) override;
  void SetSamplerState(u32 index, const SamplerState& state) override;
  void SetComputeImageTexture(u32 index, AbstractTexture* texture, bool read, bool write) override;
  void UnbindTexture(const AbstractTexture* texture) override;
  void SetViewport(float x, float y, float width, float height, float near_depth,
                   float far_depth) override;
  void Draw(u32 base_vertex, u32 num_vertices) override;
  void DrawIndexed(u32 base_index, u32 num_indices, u32 base_vertex) override;
  void DispatchComputeShader(const AbstractShader* shader, u32 groupsize_x, u32 groupsize_y,
                             u32 groupsize_z, u32 groups_x, u32 groups_y, u32 groups_z) override;
  bool BindBackbuffer(const ClearColor& clear_color = {}) override;
  void PresentBackbuffer() override;
  const AbstractTexture* UpscaleForPresent(const AbstractTexture* source_texture,
                                           const MathUtil::Rectangle<int>& source_rc,
                                           u32 out_width, u32 out_height) override;

  SurfaceInfo GetSurfaceInfo() const override;

  // Compute-shader EFB/XFB acceleration (iCube native-Metal moat).
  // Gated behind Config::GFX_USE_COMPUTE_EFBXFB at the VideoCommon call sites.
  bool TryComputeBlitRGBA8(AbstractTexture* dst, const MathUtil::Rectangle<int>& dst_rc,
                           const AbstractTexture* src,
                           const MathUtil::Rectangle<int>& src_rc) override;
  void GenerateMipmaps(AbstractTexture* texture) override;
  bool TryComputeResolveDepth(AbstractTexture* dst, const MathUtil::Rectangle<int>& dst_rc,
                              const AbstractTexture* src,
                              const MathUtil::Rectangle<int>& src_rc) override;
  bool TryComputeScaleRGBA8(AbstractTexture* dst, const MathUtil::Rectangle<int>& dst_rc,
                            const AbstractTexture* src, const MathUtil::Rectangle<int>& src_rc,
                            u32 scale_x, u32 scale_y) override;
  bool TryComputeGammaRGBA8(AbstractTexture* dst, const MathUtil::Rectangle<int>& dst_rc,
                            const AbstractTexture* src, const MathUtil::Rectangle<int>& src_rc,
                            float gamma_rcp) override;

private:
  MRCOwned<CAMetalLayer*> m_layer;
  MRCOwned<id<CAMetalDrawable>> m_drawable;
  MRCOwned<id<MTLTexture>> m_postprocess_texture;
  std::unique_ptr<Texture> m_bb_texture;
  std::unique_ptr<Framebuffer> m_backbuffer;
#ifdef ICUBE_METALFX
  // iCube MetalFX: created on first use where the device supports it.
  std::unique_ptr<SpatialUpscaler> m_upscaler;
  bool m_upscaler_unsupported = false;
#endif
  u32 m_texture_counter = 0;
  u32 m_staging_texture_counter = 0;
  std::array<u32, 4> m_shader_counter = {};

  // Cached compute pipelines for the EFB/XFB acceleration path (lazily created on first use).
  std::unique_ptr<AbstractShader> m_resolve_ms_cs;
  std::unique_ptr<AbstractShader> m_depth_resolve_ms_cs;
  std::unique_ptr<AbstractShader> m_rgba8_blit_cs;
  std::unique_ptr<AbstractShader> m_rgba8_scale_cs;
  std::unique_ptr<AbstractShader> m_rgba8_down2x_cs;
  std::unique_ptr<AbstractShader> m_rgba8_gamma_cs;

  void CheckForSurfaceChange();
  void CheckForSurfaceResize();
  void SetupSurface();
};
}  // namespace Metal
