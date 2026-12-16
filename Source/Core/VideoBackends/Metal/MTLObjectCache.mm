// Copyright 2022 Dolphin Emulator Project
// SPDX-License-Identifier: GPL-2.0-or-later

#include "VideoBackends/Metal/MTLObjectCache.h"

#include <algorithm>
#include <cerrno>
#include <cstdio>
#include <map>
#include <mutex>
#include <optional>
#include <shared_mutex>

#include <sys/stat.h>

#include "Common/Assert.h"
#include "Common/Config/Config.h"
#include "Common/Logging/Log.h"
#include "Common/MsgHandler.h"

#include "Core/Config/GraphicsSettings.h"

#include "VideoBackends/Metal/MTLPipeline.h"
#include "VideoBackends/Metal/MTLUtil.h"
#include "VideoBackends/Metal/MTLVertexFormat.h"
#include "VideoBackends/Metal/VideoBackend.h"

#include "VideoCommon/AbstractPipeline.h"
#include "VideoCommon/NativeVertexFormat.h"
#include "VideoCommon/ShaderGenCommon.h"
#include "VideoCommon/VertexShaderGen.h"
#include "VideoCommon/VideoBackendBase.h"
#include "VideoCommon/VideoConfig.h"

MRCOwned<id<MTLDevice>> Metal::g_device;
MRCOwned<id<MTLCommandQueue>> Metal::g_queue;
std::unique_ptr<Metal::ObjectCache> Metal::g_object_cache;

// Serializes background flushes with publication and destruction of the cache.
static std::mutex s_object_cache_lifetime_mutex;

static void SetupDepthStencil(
    MRCOwned<id<MTLDepthStencilState>> (&dss)[Metal::DepthStencilSelector::N_VALUES]);

void Metal::ObjectCache::Initialize(MRCOwned<id<MTLDevice>> device)
{
  std::lock_guard lock(s_object_cache_lifetime_mutex);
  g_device = std::move(device);
  g_queue = MRCTransfer([g_device newCommandQueue]);
  g_object_cache = std::unique_ptr<ObjectCache>(new ObjectCache);
}

void Metal::ObjectCache::Shutdown()
{
  std::lock_guard lock(s_object_cache_lifetime_mutex);
  g_object_cache.reset();
  g_queue = nullptr;
  g_device = nullptr;
}

// MARK: Depth Stencil State

// clang-format off

static MTLCompareFunction Convert(CompareMode mode)
{
  const bool invert_depth = !g_backend_info.bSupportsReversedDepthRange;
  switch (mode)
  {
  case CompareMode::Never:   return MTLCompareFunctionNever;
  case CompareMode::Less:    return invert_depth ? MTLCompareFunctionGreater
                                                 : MTLCompareFunctionLess;
  case CompareMode::Equal:   return MTLCompareFunctionEqual;
  case CompareMode::LEqual:  return invert_depth ? MTLCompareFunctionGreaterEqual
                                                 : MTLCompareFunctionLessEqual;
  case CompareMode::Greater: return invert_depth ? MTLCompareFunctionLess
                                                 : MTLCompareFunctionGreater;
  case CompareMode::NEqual:  return MTLCompareFunctionNotEqual;
  case CompareMode::GEqual:  return invert_depth ? MTLCompareFunctionLessEqual
                                                 : MTLCompareFunctionGreaterEqual;
  case CompareMode::Always:  return MTLCompareFunctionAlways;
  }
}

static const char* to_string(MTLCompareFunction compare)
{
  switch (compare)
  {
  case MTLCompareFunctionNever:        return "Never";
  case MTLCompareFunctionGreater:      return "Greater";
  case MTLCompareFunctionEqual:        return "Equal";
  case MTLCompareFunctionGreaterEqual: return "GEqual";
  case MTLCompareFunctionLess:         return "Less";
  case MTLCompareFunctionNotEqual:     return "NEqual";
  case MTLCompareFunctionLessEqual:    return "LEqual";
  case MTLCompareFunctionAlways:       return "Always";
  }
}

// clang-format on

static void
SetupDepthStencil(MRCOwned<id<MTLDepthStencilState>> (&dss)[Metal::DepthStencilSelector::N_VALUES])
{
  auto desc = MRCTransfer([MTLDepthStencilDescriptor new]);
  Metal::DepthStencilSelector sel;
  for (size_t i = 0; i < std::size(dss); ++i)
  {
    sel.value = i;
    MTLCompareFunction mcompare = Convert(sel.CompareMode());
    [desc setDepthWriteEnabled:sel.UpdateEnable()];
    [desc setDepthCompareFunction:mcompare];
    [desc setLabel:[NSString stringWithFormat:@"DSS %s%s", to_string(mcompare),
                                              sel.UpdateEnable() ? "+Write" : ""]];
    dss[i] = MRCTransfer([Metal::g_device newDepthStencilStateWithDescriptor:desc]);
  }
}

// MARK: Samplers

// clang-format off

static MTLSamplerMinMagFilter ConvertMinMag(FilterMode filter)
{
  switch (filter)
  {
  case FilterMode::Linear: return MTLSamplerMinMagFilterLinear;
  case FilterMode::Near:   return MTLSamplerMinMagFilterNearest;
  }
}

static MTLSamplerMipFilter ConvertMip(FilterMode filter)
{
  switch (filter)
  {
  case FilterMode::Linear: return MTLSamplerMipFilterLinear;
  case FilterMode::Near:   return MTLSamplerMipFilterNearest;
  }
}

static MTLSamplerAddressMode Convert(WrapMode wrap)
{
  switch (wrap)
  {
  case WrapMode::Clamp:  return MTLSamplerAddressModeClampToEdge;
  case WrapMode::Mirror: return MTLSamplerAddressModeMirrorRepeat;
  case WrapMode::Repeat: return MTLSamplerAddressModeRepeat;
  }
}

static const char* to_string(FilterMode filter)
{
  switch (filter)
  {
  case FilterMode::Linear: return "Ln";
  case FilterMode::Near:   return "Pt";
  }
}
static const char* to_string(WrapMode wrap)
{
  switch (wrap)
  {
  case WrapMode::Clamp:  return "C";
  case WrapMode::Mirror: return "M";
  case WrapMode::Repeat: return "R";
  }
}

// clang-format on

MRCOwned<id<MTLSamplerState>> Metal::ObjectCache::CreateSampler(SamplerSelector sel)
{
  @autoreleasepool
  {
    auto desc = MRCTransfer([MTLSamplerDescriptor new]);
    [desc setMinFilter:ConvertMinMag(sel.MinFilter())];
    [desc setMagFilter:ConvertMinMag(sel.MagFilter())];
    [desc setMipFilter:ConvertMip(sel.MipFilter())];
    [desc setSAddressMode:Convert(sel.WrapU())];
    [desc setTAddressMode:Convert(sel.WrapV())];
    [desc setMaxAnisotropy:1 << sel.AnisotropicFiltering()];
    [desc setLabel:MRCTransfer([[NSString alloc]
                       initWithFormat:@"%s%s%s %s%s%d", to_string(sel.MinFilter()),
                                      to_string(sel.MagFilter()), to_string(sel.MipFilter()),
                                      to_string(sel.WrapU()), to_string(sel.WrapV()),
                                      1 << sel.AnisotropicFiltering()])];
    return MRCTransfer([Metal::g_device newSamplerStateWithDescriptor:desc]);
  }
}

void Metal::ObjectCache::ReloadSamplers()
{
  for (auto& sampler : m_samplers)
    sampler = nullptr;
}

// MARK: Pipelines

static MTLPrimitiveTopologyClass GetClass(PrimitiveType prim)
{
  switch (prim)
  {
  case PrimitiveType::Points:
    return MTLPrimitiveTopologyClassPoint;
  case PrimitiveType::Lines:
    return MTLPrimitiveTopologyClassLine;
  case PrimitiveType::Triangles:
  case PrimitiveType::TriangleStrip:
    return MTLPrimitiveTopologyClassTriangle;
  }
}

static MTLPrimitiveType Convert(PrimitiveType prim)
{
  // clang-format off
  switch (prim)
  {
  case PrimitiveType::Points:        return MTLPrimitiveTypePoint;
  case PrimitiveType::Lines:         return MTLPrimitiveTypeLine;
  case PrimitiveType::Triangles:     return MTLPrimitiveTypeTriangle;
  case PrimitiveType::TriangleStrip: return MTLPrimitiveTypeTriangleStrip;
  }
  // clang-format on
}

static MTLCullMode Convert(CullMode cull)
{
  switch (cull)
  {
  case CullMode::None:
  case CullMode::All:  // Handled by VertexLoaderManager::RunVertices
    return MTLCullModeNone;
  case CullMode::Front:
    return MTLCullModeFront;
  case CullMode::Back:
    return MTLCullModeBack;
  }
}

static MTLBlendFactor Convert(DstBlendFactor factor, bool use_dual_src)
{
  // clang-format off
  switch (factor)
  {
  case DstBlendFactor::Zero:        return MTLBlendFactorZero;
  case DstBlendFactor::One:         return MTLBlendFactorOne;
  case DstBlendFactor::SrcClr:      return MTLBlendFactorSourceColor;
  case DstBlendFactor::InvSrcClr:   return MTLBlendFactorOneMinusSourceColor;
  case DstBlendFactor::SrcAlpha:    return use_dual_src ? MTLBlendFactorSource1Alpha
                                                      : MTLBlendFactorSourceAlpha;
  case DstBlendFactor::InvSrcAlpha: return use_dual_src ? MTLBlendFactorOneMinusSource1Alpha
                                                      : MTLBlendFactorOneMinusSourceAlpha;
  case DstBlendFactor::DstAlpha:    return MTLBlendFactorDestinationAlpha;
  case DstBlendFactor::InvDstAlpha: return MTLBlendFactorOneMinusDestinationAlpha;
  }
  // clang-format on
}

static MTLBlendFactor Convert(SrcBlendFactor factor, bool use_dual_src)
{
  // clang-format off
  switch (factor)
  {
  case SrcBlendFactor::Zero:        return MTLBlendFactorZero;
  case SrcBlendFactor::One:         return MTLBlendFactorOne;
  case SrcBlendFactor::DstClr:      return MTLBlendFactorDestinationColor;
  case SrcBlendFactor::InvDstClr:   return MTLBlendFactorOneMinusDestinationColor;
  case SrcBlendFactor::SrcAlpha:    return use_dual_src ? MTLBlendFactorSource1Alpha
                                                      : MTLBlendFactorSourceAlpha;
  case SrcBlendFactor::InvSrcAlpha: return use_dual_src ? MTLBlendFactorOneMinusSource1Alpha
                                                      : MTLBlendFactorOneMinusSourceAlpha;
  case SrcBlendFactor::DstAlpha:    return MTLBlendFactorDestinationAlpha;
  case SrcBlendFactor::InvDstAlpha: return MTLBlendFactorOneMinusDestinationAlpha;
  }
  // clang-format on
}

class Metal::ObjectCache::Internal
{
public:
  using StoredPipeline = std::pair<MRCOwned<id<MTLRenderPipelineState>>, PipelineReflection>;
  /// Holds only the things that are actually used in a Metal pipeline
  struct PipelineID
  {
    struct VertexAttribute
    {
      // Just hold the things that might differ while using the same shader
      // (Really only a thing for ubershaders)
      u8 offset : 6;
      u8 components : 2;
      VertexAttribute() = default;
      explicit VertexAttribute(AttributeFormat format)
          : offset(format.offset), components(format.components - 1)
      {
        if (!format.enable)
          offset = 0x3F;  // Set it to something unlikely
      }
    };
    template <size_t N>
    static void CopyAll(std::array<VertexAttribute, N>& output,
                        const std::array<AttributeFormat, N>& input)
    {
      for (size_t i = 0; i < N; ++i)
        output[i] = VertexAttribute(input[i]);
    }
    PipelineID(const AbstractPipelineConfig& cfg)
    {
      memset(this, 0, sizeof(*this));
      if (const NativeVertexFormat* v = cfg.vertex_format)
      {
        const PortableVertexDeclaration& decl = v->GetVertexDeclaration();
        v_stride = v->GetVertexStride();
        v_position = VertexAttribute(decl.position);
        CopyAll(v_normals, decl.normals);
        CopyAll(v_colors, decl.colors);
        CopyAll(v_texcoords, decl.texcoords);
        v_posmtx = VertexAttribute(decl.posmtx);
      }
      vertex_shader = static_cast<const Shader*>(cfg.vertex_shader);
      fragment_shader = static_cast<const Shader*>(cfg.pixel_shader);
      framebuffer.color_texture_format = cfg.framebuffer_state.color_texture_format.Value();
      framebuffer.depth_texture_format = cfg.framebuffer_state.depth_texture_format.Value();
      framebuffer.samples = cfg.framebuffer_state.samples.Value();
      framebuffer.additional_color_attachment_count =
          cfg.framebuffer_state.additional_color_attachment_count.Value();
      blend.color_update = cfg.blending_state.color_update.Value();
      blend.alpha_update = cfg.blending_state.alpha_update.Value();
      if (cfg.blending_state.blend_enable)
      {
        // clang-format off
        blend.blend_enable = true;
        blend.use_dual_src     = cfg.blending_state.use_dual_src.Value();
        blend.src_factor      = cfg.blending_state.src_factor.Value();
        blend.dst_factor      = cfg.blending_state.dst_factor.Value();
        blend.src_factor_alpha = cfg.blending_state.src_factor_alpha.Value();
        blend.dst_factor_alpha = cfg.blending_state.dst_factor_alpha.Value();
        blend.subtract       = cfg.blending_state.subtract.Value();
        blend.subtract_alpha  = cfg.blending_state.subtract_alpha.Value();
        // clang-format on
      }

      if (cfg.usage != AbstractPipelineUsage::GXUber)
      {
        if (cfg.rasterization_state.primitive == PrimitiveType::Points)
          is_points = true;
        else if (cfg.rasterization_state.primitive == PrimitiveType::Lines)
          is_lines = true;
      }
    }
    PipelineID() { memset(this, 0, sizeof(*this)); }
    PipelineID(const PipelineID& other) { memcpy(this, &other, sizeof(*this)); }
    PipelineID& operator=(const PipelineID& other)
    {
      memcpy(this, &other, sizeof(*this));
      return *this;
    }
    bool operator<(const PipelineID& other) const
    {
      return memcmp(this, &other, sizeof(*this)) < 0;
    }
    bool operator==(const PipelineID& other) const
    {
      return memcmp(this, &other, sizeof(*this)) == 0;
    }

    u8 v_stride;
    VertexAttribute v_position;
    std::array<VertexAttribute, 3> v_normals;
    std::array<VertexAttribute, 2> v_colors;
    std::array<VertexAttribute, 8> v_texcoords;
    VertexAttribute v_posmtx;
    const Shader* vertex_shader;
    const Shader* fragment_shader;
    union
    {
      BlendingState blend;
      // Throw extras in bits we don't otherwise use
      BitField<30, 1, bool, u32> is_points;
      BitField<31, 1, bool, u32> is_lines;
    };
    FramebufferState framebuffer;
  };

  std::mutex m_mtx;
  std::condition_variable m_cv;
  std::map<PipelineID, StoredPipeline> m_pipelines;
  std::map<const Shader*, std::vector<PipelineID>> m_shaders;
  std::array<u32, 3> m_pipeline_counter;

#if TARGET_OS_IOS || TARGET_OS_TV
  MRCOwned<id<MTLBinaryArchive>> m_archive;
  MRCOwned<NSURL*> m_archive_url;
  std::shared_mutex m_archive_mutex;
  std::once_flag m_archive_open_once;
  bool m_loaded_archive = false;
  bool m_archive_dirty = false;
  // Set once a save shows the archive has outgrown kMaxArchiveBytes. Guarded by m_archive_mutex.
  bool m_archive_full = false;
  // Exists only while a save is inside serializeToURL. Guarded by m_archive_mutex.
  MRCOwned<NSURL*> m_archive_saving_url;
  MRCOwned<NSURL*> m_archive_lost_saves_url;

  // Metal serializes the whole archive through one in-memory buffer and indexes it with signed
  // 32-bit offsets, so an archive past 2 GiB crashes inside serializeToURL (ICUBE-XF, ICUBE-XK).
  // Nothing in MTLBinaryArchive reports its size or evicts entries, so the file on disk is the
  // only measure: past this size the archive stops growing and the next launch starts a new one.
  static constexpr unsigned long long kMaxArchiveBytes = 256ull * 1024 * 1024;

  // stat, not NSURL resource values: NSURL caches those until the run loop turns, and neither
  // the video thread nor a dispatch worker has one, so a second query would repeat the first.
  static unsigned long long ArchiveFileSize(NSURL* url)
  {
    struct stat info;
    if (stat([url fileSystemRepresentation], &info) != 0)
      return 0;
    return static_cast<unsigned long long>(info.st_size);
  }

  // The size limit did not end ICUBE-XF: a build that has it still faults inside serializeToURL,
  // on one device in sessions a minute apart, each loading the same file. A fault there cannot be
  // caught, so the only signal is a save that never returned. The first one costs the file. After
  // this many for one game the archive stays off, since a new file did not help either.
  // A save cut off because the app quit or was killed looks the same as a fault, so the count is
  // cleared once a file has been saved, loaded by a later launch and saved again: lost saves
  // only add up while no file survives that round trip.
  static constexpr int kMaxLostSaves = 2;

  static int ReadLostSaves(NSURL* url)
  {
    NSString* text = [NSString stringWithContentsOfURL:url
                                              encoding:NSUTF8StringEncoding
                                                 error:nullptr];
    return text ? std::max(0, [text intValue]) : 0;
  }

  bool EnsureArchive()
  {
    if (!Config::Get(Config::GFX_SHADER_CACHE))
      return false;

    // Leave initialization available when the renderer starts with caching disabled.
    std::call_once(m_archive_open_once, [this] {
      std::unique_lock lock(m_archive_mutex);
      @autoreleasepool
      {
        OpenArchive();
      }
    });
    return m_archive.Get() != nil && Config::Get(Config::GFX_SHADER_CACHE);
  }

  void OpenArchive()
  {
    const std::string path =
        GetDiskShaderCacheFileName(APIType::Metal, "pipelines-v1", true, false);
    m_archive_url = MRCRetain([NSURL fileURLWithPath:@(path.c_str())]);
    m_archive_saving_url = MRCRetain([m_archive_url URLByAppendingPathExtension:@"saving"]);
    m_archive_lost_saves_url = MRCRetain([m_archive_url URLByAppendingPathExtension:@"lost-saves"]);
    int lost_saves = ReadLostSaves(m_archive_lost_saves_url);
    if ([[NSFileManager defaultManager] fileExistsAtPath:[m_archive_saving_url path]])
    {
      // The last save crashed in serializeToURL or the process was killed during it. Loading the
      // same file would repeat it, so the archive starts over.
      lost_saves++;
      WARN_LOG_FMT(VIDEO, "Discarding the Metal pipeline archive: save {} never returned",
                   lost_saves);
      if (![[NSString stringWithFormat:@"%d", lost_saves] writeToURL:m_archive_lost_saves_url
                                                          atomically:YES
                                                            encoding:NSUTF8StringEncoding
                                                               error:nullptr])
      {
        // Uncounted, this lost save would be forgotten. The mark and the file stay, so the next
        // launch counts it, and the archive is off until then.
        WARN_LOG_FMT(VIDEO, "Couldn't record the lost Metal pipeline archive save");
        return;
      }
      [[NSFileManager defaultManager] removeItemAtURL:m_archive_url error:nullptr];
      [[NSFileManager defaultManager] removeItemAtURL:m_archive_saving_url error:nullptr];
    }
    if (lost_saves >= kMaxLostSaves)
    {
      // No archive: EnsureArchive reports false and pipelines compile as they did before it.
      WARN_LOG_FMT(VIDEO, "Metal pipeline archive is off for this game");
      return;
    }
    auto descriptor = MRCTransfer([MTLBinaryArchiveDescriptor new]);
    if (ArchiveFileSize(m_archive_url) > kMaxArchiveBytes)
    {
      WARN_LOG_FMT(VIDEO, "Discarding oversized Metal pipeline archive");
      [[NSFileManager defaultManager] removeItemAtURL:m_archive_url error:nullptr];
    }
    if ([[NSFileManager defaultManager] fileExistsAtPath:[m_archive_url path]])
    {
      [descriptor setUrl:m_archive_url];
      m_archive = MRCTransfer([g_device newBinaryArchiveWithDescriptor:descriptor error:nullptr]);
      m_loaded_archive = m_archive.Get() != nil;
    }
    if (!m_archive)
    {
      [descriptor setUrl:nil];
      m_archive = MRCTransfer([g_device newBinaryArchiveWithDescriptor:descriptor error:nullptr]);
    }
  }

  ~Internal() { SavePipelineArchive(); }

  void SavePipelineArchive()
  {
    std::unique_lock lock(m_archive_mutex);
    if (!m_archive_dirty || !Config::Get(Config::GFX_SHADER_CACHE))
      return;

    @autoreleasepool
    {
      // Preserve the previous session's cache if serialization is interrupted.
      NSURL* temp = [[m_archive_url URLByDeletingLastPathComponent]
          URLByAppendingPathComponent:[[NSUUID UUID] UUIDString]];
      NSError* error = nil;
      // Left behind only if serializeToURL does not return; OpenArchive counts it on next launch.
      // Without the mark a fault in there would go uncounted, so no mark, no save; the archive
      // stays dirty and the next flush tries again.
      if (![[NSData data] writeToURL:m_archive_saving_url atomically:NO])
      {
        WARN_LOG_FMT(VIDEO, "Couldn't mark the Metal pipeline archive save; skipping it");
        return;
      }
      const bool serialized = [m_archive serializeToURL:temp error:&error];
      [[NSFileManager defaultManager] removeItemAtURL:m_archive_saving_url error:nullptr];
      if (!serialized)
      {
        WARN_LOG_FMT(VIDEO, "Couldn't serialize Metal pipeline archive: {}",
                     error ? [[error localizedDescription] UTF8String] : "unknown error");
      }
      else if (std::rename([temp fileSystemRepresentation],
                           [m_archive_url fileSystemRepresentation]) != 0)
      {
        const int rename_error = errno;
        WARN_LOG_FMT(VIDEO, "Couldn't replace Metal pipeline archive (errno {})", rename_error);
      }
      else
      {
        m_archive_dirty = false;
        // This file came off disk and went back: the round trip that clears the lost-save count.
        if (m_loaded_archive)
        {
          [[NSFileManager defaultManager] removeItemAtURL:m_archive_lost_saves_url error:nullptr];
        }
        // Keep serving hits from it for this session, but harvest nothing more.
        if (ArchiveFileSize(m_archive_url) > kMaxArchiveBytes)
          m_archive_full = true;
        return;
      }

      // Discard the failed write and retry on the next background flush or shutdown.
      [[NSFileManager defaultManager] removeItemAtURL:temp error:nullptr];
    }
  }
#endif

  id<MTLRenderPipelineState> NewRenderPipeline(MTLRenderPipelineDescriptor* desc,
                                               MTLRenderPipelineReflection** reflection,
                                               NSError** error)
  {
#if TARGET_OS_IOS || TARGET_OS_TV
    if (EnsureArchive())
    {
      if (m_loaded_archive)
      {
        std::shared_lock lock(m_archive_mutex);
        desc.binaryArchives = @[ m_archive.Get() ];
        if (auto hit = [g_device
                newRenderPipelineStateWithDescriptor:desc
                                             options:MTLPipelineOptionArgumentInfo |
                                                     MTLPipelineOptionFailOnBinaryArchiveMiss
                                          reflection:reflection
                                               error:nullptr])
          return hit;
        desc.binaryArchives = nil;
      }
      {
        std::unique_lock lock(m_archive_mutex);
        if (!m_archive_full &&
            [m_archive addRenderPipelineFunctionsWithDescriptor:desc error:nullptr])
        {
          m_archive_dirty = true;
        }
      }
      // Use newly harvested functions too. Release the read lock before retrying
      // without the archive if the driver rejects it.
      {
        std::shared_lock lock(m_archive_mutex);
        desc.binaryArchives = @[ m_archive.Get() ];
        if (auto pipeline =
                [g_device newRenderPipelineStateWithDescriptor:desc
                                                       options:MTLPipelineOptionArgumentInfo
                                                    reflection:reflection
                                                         error:nullptr])
          return pipeline;
        desc.binaryArchives = nil;
      }
    }
#endif
    return [g_device newRenderPipelineStateWithDescriptor:desc
                                                  options:MTLPipelineOptionArgumentInfo
                                               reflection:reflection
                                                    error:error];
  }

  StoredPipeline CreatePipeline(const AbstractPipelineConfig& config)
  {
    @autoreleasepool
    {
      ASSERT(!config.geometry_shader);
      auto desc = MRCTransfer([MTLRenderPipelineDescriptor new]);
      [desc setVertexFunction:static_cast<const Shader*>(config.vertex_shader)->GetShader()];
      [desc setFragmentFunction:static_cast<const Shader*>(config.pixel_shader)->GetShader()];
      if (config.usage == AbstractPipelineUsage::GXUber)
        [desc setLabel:[NSString stringWithFormat:@"GX Uber Pipeline %d", m_pipeline_counter[0]++]];
      else if (config.usage == AbstractPipelineUsage::GX)
        [desc setLabel:[NSString stringWithFormat:@"GX Pipeline %d", m_pipeline_counter[1]++]];
      else
        [desc setLabel:[NSString stringWithFormat:@"Utility Pipeline %d", m_pipeline_counter[2]++]];
      if (config.vertex_format)
        [desc setVertexDescriptor:static_cast<const VertexFormat*>(config.vertex_format)->Get()];
      RasterizationState rs = config.rasterization_state;
      if (config.usage != AbstractPipelineUsage::GXUber)
        [desc setInputPrimitiveTopology:GetClass(rs.primitive)];
      MTLRenderPipelineColorAttachmentDescriptor* color0 =
          [[desc colorAttachments] objectAtIndexedSubscript:0];
      BlendingState bs = config.blending_state;
      MTLColorWriteMask mask = MTLColorWriteMaskNone;
      if (bs.color_update)
        mask |= MTLColorWriteMaskRed | MTLColorWriteMaskGreen | MTLColorWriteMaskBlue;
      if (bs.alpha_update)
        mask |= MTLColorWriteMaskAlpha;
      [color0 setWriteMask:mask];
      if (bs.blend_enable)
      {
        // clang-format off
        [color0 setBlendingEnabled:YES];
        [color0 setSourceRGBBlendFactor:       Convert(bs.src_factor,      bs.use_dual_src)];
        [color0 setSourceAlphaBlendFactor:     Convert(bs.src_factor_alpha, bs.use_dual_src)];
        [color0 setDestinationRGBBlendFactor:  Convert(bs.dst_factor,      bs.use_dual_src)];
        [color0 setDestinationAlphaBlendFactor:Convert(bs.dst_factor_alpha, bs.use_dual_src)];
        [color0 setRgbBlendOperation:  bs.subtract      ? MTLBlendOperationReverseSubtract : MTLBlendOperationAdd];
        [color0 setAlphaBlendOperation:bs.subtract_alpha ? MTLBlendOperationReverseSubtract : MTLBlendOperationAdd];
        // clang-format on
      }
      FramebufferState fs = config.framebuffer_state;
      if (fs.color_texture_format == AbstractTextureFormat::Undefined &&
          fs.depth_texture_format == AbstractTextureFormat::Undefined)
      {
        // Intel HD 4000's Metal driver asserts if you try to make one of these
        PanicAlertFmt("Attempted to create pipeline with no render targets!");
      }
      [desc setRasterSampleCount:fs.samples];
      [color0 setPixelFormat:Util::FromAbstract(fs.color_texture_format)];
      if (u32 cnt = fs.additional_color_attachment_count)
      {
        for (u32 i = 0; i < cnt; i++)
          [[desc colorAttachments] setObject:color0 atIndexedSubscript:i + 1];
      }
      [desc setDepthAttachmentPixelFormat:Util::FromAbstract(fs.depth_texture_format)];
      if (Util::HasStencil(fs.depth_texture_format))
        [desc setStencilAttachmentPixelFormat:Util::FromAbstract(fs.depth_texture_format)];
      NSError* err = nullptr;
      MTLRenderPipelineReflection* reflection = nullptr;
      id<MTLRenderPipelineState> pipe = NewRenderPipeline(desc, &reflection, &err);
      if (err)
      {
        static int counter;
        std::string filename = VideoBackendBase::BadShaderFilename("pipeline", counter++);
        FILE* file = fopen(filename.c_str(), "w");
        if (file)
        {
          fmt::println(file, "=============== Error ===============");
          fmt::println(file, "{}", [[err localizedDescription] UTF8String]);
          fmt::println(file, "============== Pipeline =============");
          fmt::println(file, "VS: {}", [[[desc vertexFunction] label] UTF8String]);
          fmt::println(file, "PS: {}", [[[desc fragmentFunction] label] UTF8String]);
          fmt::println(file, "Color Format: {}", static_cast<u32>(fs.color_texture_format.Value()));
          fmt::println(file, "Depth Format: {}", static_cast<u32>(fs.depth_texture_format.Value()));
          fmt::println(file, "Sample Count: {}", fs.samples);
          if (u32 cnt = fs.additional_color_attachment_count)
            fmt::println(file, "Additional Color Attachments: {}", cnt);
          if (bs.color_update && bs.alpha_update)
            fmt::println(file, "Write Color, Alpha");
          else if (bs.color_update)
            fmt::println(file, "Write Color");
          else if (bs.alpha_update)
            fmt::println(file, "Write Alpha");
          else
            fmt::println(file, "Write None");
          if (bs.blend_enable)
          {
            auto print_blend = [file](const char* name, SrcBlendFactor src, DstBlendFactor dst,
                                      bool subtract) {
              if (subtract)
                fmt::println(file, "{}: dst * {} - src * {}", name, dst, src);
              else
                fmt::println(file, "{}: src * {} + dst * {}", name, src, dst);
            };
            print_blend("Color Blend", bs.src_factor, bs.dst_factor, bs.subtract);
            print_blend("Alpha Blend", bs.src_factor_alpha, bs.dst_factor_alpha, bs.subtract_alpha);
            fmt::println(file, "Blend Dual Source: {}", bs.use_dual_src ? "true" : "false");
          }
          else
          {
            fmt::println(file, "Blend Disabled");
          }
          if (const Shader* vs = static_cast<const Shader*>(config.vertex_shader))
          {
            fmt::println(file, "========= Vertex Shader MSL =========");
            fmt::println(file, "{}", vs->GetMSL());
          }
          if (const Shader* ps = static_cast<const Shader*>(config.pixel_shader))
          {
            fmt::println(file, "========== Pixel Shader MSL =========");
            fmt::println(file, "{}", ps->GetMSL());
          }
          fclose(file);
        }

        std::string file_msg = file ? fmt::format("Details were written to {}", filename) :
                                      "Failed to write detailed info";

        PanicAlertFmt("Failed to compile pipeline for {} and {}: {}\n{}",
                      [[[desc vertexFunction] label] UTF8String],
                      [[[desc fragmentFunction] label] UTF8String],
                      [[err localizedDescription] UTF8String], file_msg);
        return std::make_pair(nullptr, PipelineReflection());
      }

      return std::make_pair(MRCTransfer(pipe), PipelineReflection(reflection));
    }
  }

  StoredPipeline GetOrCreatePipeline(const AbstractPipelineConfig& config)
  {
    std::unique_lock<std::mutex> lock(m_mtx);
    PipelineID pid(config);
    auto it = m_pipelines.find(pid);
    if (it != m_pipelines.end())
    {
      while (!it->second.first && !it->second.second.textures)
        m_cv.wait(lock);  // Wait for whoever's already compiling this
      return it->second;
    }
    // Reserve the spot now, so other threads know we're making it
    it = m_pipelines.insert({pid, {nullptr, PipelineReflection()}}).first;
    lock.unlock();
    StoredPipeline pipe = CreatePipeline(config);
    lock.lock();
    if (pipe.first)
      it->second = pipe;
    else
      it->second.second.textures = 1;  // Abuse this as a "failed to create pipeline" flag
    m_shaders[pid.vertex_shader].push_back(pid);
    m_shaders[pid.fragment_shader].push_back(pid);
    lock.unlock();
    m_cv.notify_all();  // Wake up anyone who might be waiting
    return pipe;
  }

  void ShaderDestroyed(const Shader* shader)
  {
    std::lock_guard<std::mutex> lock(m_mtx);
    auto it = m_shaders.find(shader);
    if (it == m_shaders.end())
      return;
    // It's unlikely, but if a shader is destroyed, a new one could be made with the same address
    // (Also, we know it won't be used anymore, so there's no reason to keep these around)
    for (const PipelineID& pid : it->second)
      m_pipelines.erase(pid);
    m_shaders.erase(it);
  }
};

void Metal::FlushPipelineArchive()
{
#if TARGET_OS_IOS || TARGET_OS_TV
  std::lock_guard lock(s_object_cache_lifetime_mutex);
  if (g_object_cache)
    g_object_cache->m_internal->SavePipelineArchive();
#endif
}

Metal::ObjectCache::ObjectCache()
{
  m_internal = std::make_unique<Internal>();
#if TARGET_OS_IOS || TARGET_OS_TV
  m_internal->EnsureArchive();
#endif
  SetupDepthStencil(m_dss);
}

// This is defined here instead of the header so that the definition of Internal is visible when
// m_internal is destroyed, preventing a compile error caused by calling unique_ptr's destructor
// with an incomplete type.
Metal::ObjectCache::~ObjectCache() = default;

std::unique_ptr<AbstractPipeline>
Metal::ObjectCache::CreatePipeline(const AbstractPipelineConfig& config)
{
  Internal::StoredPipeline pipeline = m_internal->GetOrCreatePipeline(config);
  if (!pipeline.first)
    return nullptr;
  return std::make_unique<Pipeline>(config, std::move(pipeline.first), pipeline.second,
                                    Convert(config.rasterization_state.primitive),
                                    Convert(config.rasterization_state.cull_mode),
                                    config.depth_state, config.usage);
}

void Metal::ObjectCache::ShaderDestroyed(const Shader* shader)
{
  m_internal->ShaderDestroyed(shader);
}
