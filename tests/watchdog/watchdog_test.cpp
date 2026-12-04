// Exercises the frame watchdog under Wine: stall detection, lock reporting, probes and
// thread capture. Usage: watchdog_test.exe <gpu|heap|loader> <output-dir>
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <cstdio>
#include <cstring>

#define VLOG(...) (std::printf(__VA_ARGS__), std::printf("\n"), std::fflush(stdout))
#include "../../runtime/src/frame_diagnostics.h"

using namespace vrcm;

static HANDLE g_release;
static RuntimeLockState g_lock;

static DWORD WINAPI HoldHeap(void*)
{
	HeapLock(GetProcessHeap());
	WaitForSingleObject(g_release, INFINITE);
	HeapUnlock(GetProcessHeap());
	return 0;
}

static DWORD WINAPI HoldLoader(void*)
{
	const uint8_t* peb = *(const uint8_t* const*)((const uint8_t*)NtCurrentTeb() + 0x60);
	CRITICAL_SECTION* cs = *(CRITICAL_SECTION* const*)(peb + 0x110);
	EnterCriticalSection(cs);
	WaitForSingleObject(g_release, INFINITE);
	LeaveCriticalSection(cs);
	return 0;
}

__attribute__((noinline)) static void StuckInGpu(FrameDiagnostics& d)
{
	FrameDiagnostics::Operation op(d, FrameDiagnostics::Stage::Map);
	g_lock.owner = GetCurrentThreadId();
	g_lock.where = "rt_xrEndFrame";
	g_lock.sinceMs = GetTickCount64();
	WaitForSingleObject(g_release, 16000);
	g_lock.owner = 0;
}

int main(int argc, char** argv)
{
	if (argc < 3) return 2;
	g_release = CreateEventW(nullptr, TRUE, FALSE, nullptr);
	FrameDiagnostics& d = FrameDiagnostics::Shared();
	d.lockState = &g_lock;
	d.tickAgeMs = [] { return (int64_t)5; };
	d.Start(argv[2]);
	d.RegisterThread(FrameDiagnostics::Role::Render);
	for (int i = 0; i < 40; i++) { Sleep(25); d.FrameCompleted(); }
	HANDLE holder = nullptr;
	if (!strcmp(argv[1], "heap")) holder = CreateThread(nullptr, 0, HoldHeap, nullptr, 0, nullptr);
	if (!strcmp(argv[1], "loader")) holder = CreateThread(nullptr, 0, HoldLoader, nullptr, 0, nullptr);
	Sleep(100);
	StuckInGpu(d); // ~16 s: first snapshot at 3 s, full snapshot at 12 s
	SetEvent(g_release);
	if (holder) WaitForSingleObject(holder, 5000);
	for (int i = 0; i < 20; i++) { Sleep(25); d.FrameCompleted(); }
	Sleep(600);
	d.Stop();
	std::printf("done\n");
	return 0;
}
