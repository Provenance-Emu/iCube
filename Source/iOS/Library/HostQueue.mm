// Copyright 2023 DolphiniOS Project
// SPDX-License-Identifier: GPL-2.0-or-later

#include "HostQueue.h"

#include <Foundation/Foundation.h>
#include <dispatch/dispatch.h>

#include <memory>

#include "Common/Assert.h"
#include "Common/Event.h"

#include "Core/Core.h"

static dispatch_queue_t s_host_queue;
static dispatch_once_t s_host_queue_once;
static void* s_host_queue_key = &s_host_queue_key;

static bool IsOnHostQueue()
{
  return dispatch_get_specific(s_host_queue_key) != nullptr;
}

dispatch_queue_t DOLHostQueueGetUnderlyingQueue()
{
  dispatch_once(&s_host_queue_once, ^{
    s_host_queue =
        dispatch_queue_create("me.oatmealdome.DolphiniOS.host-queue", DISPATCH_QUEUE_SERIAL);
    dispatch_queue_set_specific(s_host_queue, s_host_queue_key, s_host_queue_key, nullptr);
  });

  return s_host_queue;
}

void DOLHostQueueExecuteBlock(void (^block)(void))
{
  Core::DeclareAsHostThread();

  block();

  Core::UndeclareAsHostThread();
}

void DOLHostQueueRunSync(void (^block)(void))
{
  if (!Core::IsHostThread())
  {
    // Both sides own the event. Common::Event::Set() sets the flag first and only then locks the
    // event's mutex and signals its condition variable, so a waiter can return while Set() is still
    // running. With the event on this stack, Set() then wrote into whatever frame the caller pushed
    // next: ICUBE-19V, where the session wait in EmulationCoordinator read a pointer whose upper
    // word had been incremented by 0x100.
    auto sync_event = std::make_shared<Common::Event>();

    dispatch_async(DOLHostQueueGetUnderlyingQueue(), ^{
      DOLHostQueueExecuteBlock(block);

      sync_event->Set();
    });

    sync_event->Wait();
  }
  else
  {
    block();
  }
}

void DOLHostQueueRunAsync(void (^block)(void))
{
  // Main thread is declared as the host thread on iOS, but host-queue work must still
  // be dispatched asynchronously. Only reject reentrant calls from within the queue.
  ASSERT(!IsOnHostQueue());

  dispatch_async(DOLHostQueueGetUnderlyingQueue(), ^{
    DOLHostQueueExecuteBlock(block);
  });
}
