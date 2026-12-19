// Copyright 2026 iCube Project
// SPDX-License-Identifier: GPL-2.0-or-later

#include <gtest/gtest.h>

#include "VideoCommon/PixelShaderGen.h"
#include "VideoCommon/ShaderGenCommon.h"
#include "VideoCommon/UberShaderVertex.h"
#include "VideoCommon/VertexShaderGen.h"
#include "VideoCommon/VideoConfig.h"

namespace
{
class ShaderScaleTest : public testing::Test
{
protected:
  void SetUp() override
  {
    g_ActiveConfig = VideoConfig{};
    g_backend_info = BackendInfo{};
    g_backend_info.api_type = APIType::Metal;
    g_backend_info.bSupportsBitfield = true;
    g_backend_info.bSupportsTextureQueryLevels = true;
    g_ActiveConfig.iEFBScale = 1;
    g_ActiveConfig.bVertexRounding = true;
    g_ActiveConfig.bFastTextureSampling = false;
    g_ActiveConfig.bCopyEFBScaled = true;
  }

  void TearDown() override
  {
    g_ActiveConfig = saved_config;
    g_backend_info = saved_backend;
  }

private:
  const VideoConfig saved_config = g_ActiveConfig;
  const BackendInfo saved_backend = g_backend_info;
};

TEST_F(ShaderScaleTest, MetalKeepsHostKeyAndSelectsBehaviorAtDrawTime)
{
  const auto native = ShaderHostConfig::GetCurrent();
  EXPECT_TRUE(native.vertex_rounding);
  EXPECT_TRUE(native.manual_texture_sampling_custom_texture_sizes);
  for (const int scale : {2, 3, EFB_SCALE_AUTO_INTEGRAL, 1})
  {
    g_ActiveConfig.iEFBScale = scale;
    EXPECT_EQ(native.bits, ShaderHostConfig::GetCurrent().bits);
    EXPECT_EQ(scale != 1, g_ActiveConfig.UseVertexRounding());
    EXPECT_EQ(scale != 1, g_ActiveConfig.ManualTextureSamplingWithCustomTextureSizes());
  }

  g_ActiveConfig.bHiresTextures = true;
  EXPECT_TRUE(g_ActiveConfig.ManualTextureSamplingWithCustomTextureSizes());
  g_ActiveConfig.bFastTextureSampling = true;
  EXPECT_FALSE(ShaderHostConfig::GetCurrent().manual_texture_sampling_custom_texture_sizes);
  g_ActiveConfig.bVertexRounding = false;
  EXPECT_FALSE(ShaderHostConfig::GetCurrent().vertex_rounding);
}

TEST_F(ShaderScaleTest, ScaleOnlyChangesLeaveEveryMetalVariantWarm)
{
  for (const bool rounding : {false, true})
  {
    g_ActiveConfig.bVertexRounding = rounding;
    for (const bool fast : {false, true})
    {
      g_ActiveConfig.bFastTextureSampling = fast;
      for (const bool scaled_copies : {false, true})
      {
        g_ActiveConfig.bCopyEFBScaled = scaled_copies;
        g_ActiveConfig.iEFBScale = 1;
        const auto native = ShaderHostConfig::GetCurrent();
        for (const int scale : {2, 3, EFB_SCALE_AUTO_INTEGRAL})
        {
          g_ActiveConfig.iEFBScale = scale;
          EXPECT_EQ(native.bits, ShaderHostConfig::GetCurrent().bits);
        }
      }
    }
  }
}

TEST_F(ShaderScaleTest, MetalEmitsBothPathsAtNativeScale)
{
  const auto host = ShaderHostConfig::GetCurrent();
  const vertex_shader_uid_data uid{};
  const UberShader::vertex_ubershader_uid_data uber_uid{};
  const auto vs = GenerateVertexShaderCode(APIType::Metal, host, &uid, {});
  const auto uber = UberShader::GenVertexShader(APIType::Metal, host, &uber_uid);
  EXPECT_NE(vs.GetBuffer().find("use_vertex_rounding != 0u"), std::string::npos);
  EXPECT_NE(uber.GetBuffer().find("use_vertex_rounding != 0u"), std::string::npos);

  ShaderCode ps;
  WritePixelShaderCommonHeader(ps, APIType::Metal, host, false);
  EXPECT_NE(ps.GetBuffer().find("use_custom_texture_sizes == 0u"), std::string::npos);
  EXPECT_NE(ps.GetBuffer().find("use_custom_texture_sizes != 0u"), std::string::npos);
}

TEST_F(ShaderScaleTest, VulkanStillSpecializesByScale)
{
  g_backend_info.api_type = APIType::Vulkan;
  const auto native = ShaderHostConfig::GetCurrent();
  EXPECT_FALSE(native.vertex_rounding);
  EXPECT_FALSE(native.manual_texture_sampling_custom_texture_sizes);
  g_ActiveConfig.iEFBScale = 2;
  EXPECT_NE(native.bits, ShaderHostConfig::GetCurrent().bits);
}
}  // namespace
