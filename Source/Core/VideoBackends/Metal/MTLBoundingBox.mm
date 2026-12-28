// Copyright 2022 Dolphin Emulator Project
// SPDX-License-Identifier: GPL-2.0-or-later

#include "VideoBackends/Metal/MTLBoundingBox.h"

#include "VideoBackends/Metal/MTLObjectCache.h"
#include "VideoBackends/Metal/MTLStateTracker.h"

#include "Core/Core.h"  // iCube bbox latch: Core::WantsDeterminism()

#include "VideoCommon/StallMetrics.h"
#include "VideoCommon/VideoConfig.h"  // iCube bbox latch: g_ActiveConfig.iBBoxSyncMode

static constexpr size_t BUFFER_SIZE = sizeof(BBoxType) * NUM_BBOX_VALUES;

Metal::BoundingBox::~BoundingBox()
{
  if (g_state_tracker)
    g_state_tracker->SetBBoxBuffer(nullptr, nullptr, nullptr);
}

bool Metal::BoundingBox::Initialize()
{
  const MTLResourceOptions gpu_options =
      MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked;
  const id<MTLDevice> dev = g_device;
  m_upload_fence = MRCTransfer([dev newFence]);
  [m_upload_fence setLabel:@"BBox Upload Fence"];
  m_download_fence = MRCTransfer([dev newFence]);
  [m_download_fence setLabel:@"BBox Download Fence"];
  m_gpu_buffer = MRCTransfer([dev newBufferWithLength:BUFFER_SIZE options:gpu_options]);
  [m_gpu_buffer setLabel:@"BBox Buffer"];
  m_cpu_buffer_ptr = static_cast<BBoxType*>([m_gpu_buffer contents]);
  g_state_tracker->SetBBoxBuffer(m_gpu_buffer, m_upload_fence, m_download_fence);
  return true;
}

std::vector<BBoxType> Metal::BoundingBox::Read(u32 index, u32 length, bool force_sync)
{
  @autoreleasepool
  {
    // iCube bbox latch: GFX_BBOX_SYNC_MODE supersedes the old bAsyncPresent branch here.
    //   Latched (0, default): serve a complete, GPU-quiesced 1-frame-stale snapshot from the ring,
    //                         no CPU stall, no torn read.
    //   ForceSync (1):        block on GPU completion and read the live buffer (exact same-frame).
    // force_sync (from save-state DoState) and WantsDeterminism (netplay/TAS) force the sync path
    // regardless of mode.
    const bool latched = (g_ActiveConfig.iBBoxSyncMode == 0) && !force_sync &&
                         !Core::WantsDeterminism();

    // A render pass unrelated to bbox can stay open if flushing could
    // produce no new bbox snapshot. Never defer a reset/upload or a draw
    // that might update bbox, and always submit on a cold ring.
    BBoxType snap[NUM_BBOX_VALUES];
    if (latched && !m_written_since_read && !g_state_tracker->HasPendingBBoxDraws() &&
        !g_state_tracker->GPUBusy() && g_state_tracker->ReadLatestBBoxSnapshot(snap))
    {
      return std::vector<BBoxType>(snap + index, snap + index + length);
    }

    g_state_tracker->EndRenderPass();
    g_state_tracker->FlushEncoders();
    g_state_tracker->NotifyOfCPUGPUSync();

    m_written_since_read = false;
    if (latched)
    {
      if (g_state_tracker->ReadLatestBBoxSnapshot(snap))
        return std::vector<BBoxType>(snap + index, snap + index + length);
      // Cold start / ring miss (nothing retired yet): fall through to a real sync this once.
    }

    // ForceSync, save-state, determinism, or cold-start fallthrough: block for exact values.
    {
      ICUBE_SCOPED_STALL(StallMetrics::Site::BBoxFlushWait, "bbox.flush.wait");
      g_state_tracker->WaitForFlushedEncoders();
    }
    return std::vector<BBoxType>(m_cpu_buffer_ptr + index, m_cpu_buffer_ptr + index + length);
  }
}

void Metal::BoundingBox::Write(u32 index, std::span<const BBoxType> values)
{
  m_written_since_read = true;
  const u32 size = values.size() * sizeof(BBoxType);
  if (!g_state_tracker->HasUnflushedData() && !g_state_tracker->GPUBusy())
  {
    // We can just write directly to the buffer!
    memcpy(m_cpu_buffer_ptr + index, values.data(), size);
  }
  else
  {
    @autoreleasepool
    {
      StateTracker::Map map = g_state_tracker->AllocateForTextureUpload(size);
      memcpy(map.cpu_buffer, values.data(), size);
      g_state_tracker->EndRenderPass();
      id<MTLBlitCommandEncoder> upload = [g_state_tracker->GetRenderCmdBuf() blitCommandEncoder];
      [upload setLabel:@"BBox Upload"];
      [upload waitForFence:m_download_fence];
      [upload copyFromBuffer:map.gpu_buffer
                sourceOffset:map.gpu_offset
                    toBuffer:m_gpu_buffer
           destinationOffset:index * sizeof(BBoxType)
                        size:size];
      [upload updateFence:m_upload_fence];
      [upload endEncoding];
    }
  }
}
