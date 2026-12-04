#pragma once
// Frame watchdog and stall diagnostics for the Wine-side runtime.
//
// Normal operation: a 10 s performance heartbeat in vrconmac_xr.log.
// When xrEndFrame stops completing, the watchdog writes a stall report to
// vrconmac_watchdog.log (and mirrors short lines to vrconmac_xr.log). The
// report path is written to stay usable when the game is deadlocked on a
// process-wide lock: it does not allocate, does not use the CRT and writes
// with WriteFile on a handle opened at session start. It records
//   - the runtime stage that was active (Copy/Map/...),
//   - which thread holds the runtime lock and where,
//   - the owner of the Wine/Windows loader lock,
//   - whether the process heap, the CRT allocator and the loader lock are
//     still usable (a pre-created probe thread tries each),
//   - the instruction pointer and likely return addresses of the render,
//     input and frame-wait threads, and at the second snapshot of every
//     thread in the process.
// Addresses are printed as module+offset; module names come from the PE
// export directory in memory, so no loader-lock call is needed.

#include <atomic>
#include <cstdint>
#include <cstdlib>
#include <cstring>

namespace vrcm {

// ---------------------------------------------------------------------------
// Runtime lock with owner tracking (used by LOCK() in runtime.cpp)
// ---------------------------------------------------------------------------
struct RuntimeLockState {
	std::atomic<DWORD> owner{0};
	std::atomic<const char*> where{nullptr};
	std::atomic<uint64_t> sinceMs{0};
	std::atomic<DWORD> waiter{0};
	std::atomic<const char*> waiterWhere{nullptr};
	std::atomic<uint32_t> waiters{0};
	std::atomic<uint64_t> waitNsMax{0};
	int depth = 0; // only touched by the owner while holding the mutex
};

inline void AtomicMax(std::atomic<uint64_t>& a, uint64_t v)
{
	uint64_t cur = a.load(std::memory_order_relaxed);
	while (v > cur && !a.compare_exchange_weak(cur, v, std::memory_order_relaxed)) {}
}

// ---------------------------------------------------------------------------
// Allocation-free line formatting + raw file output
// ---------------------------------------------------------------------------
class RawLine {
public:
	RawLine& s(const char* t)
	{
		while (t && *t && n_ < sizeof(buf_) - 2) buf_[n_++] = *t++;
		return *this;
	}
	RawLine& u(uint64_t v)
	{
		char tmp[24]; int k = 0;
		do { tmp[k++] = char('0' + v % 10); v /= 10; } while (v && k < 24);
		while (k && n_ < sizeof(buf_) - 2) buf_[n_++] = tmp[--k];
		return *this;
	}
	RawLine& x(uint64_t v)
	{
		static const char* d = "0123456789abcdef";
		s("0x");
		char tmp[16]; int k = 0;
		do { tmp[k++] = d[v & 15]; v >>= 4; } while (v && k < 16);
		while (k && n_ < sizeof(buf_) - 2) buf_[n_++] = tmp[--k];
		return *this;
	}
	RawLine& c(char ch) { if (n_ < sizeof(buf_) - 2) buf_[n_++] = ch; return *this; }
	const char* str() { buf_[n_] = 0; return buf_; }
	size_t size() const { return n_; }
	void clear() { n_ = 0; }
	void finish() { buf_[n_++] = '\r'; buf_[n_++] = '\n'; }
	const char* data() const { return buf_; }
private:
	char buf_[600];
	size_t n_ = 0;
};

class FrameDiagnostics {
public:
	enum class Stage : uint64_t { Idle, Copy, Flush, Map, Unmap, BeginFrameBuffer, CommitFrame, Convert };
	enum class Role : int { Render = 0, Input = 1, Wait = 2, Count = 3 };

	class Operation {
	public:
		Operation(FrameDiagnostics& owner, Stage stage) : owner(owner)
		{
			owner.active.store((GetTickCount64() << 8) | static_cast<uint64_t>(stage));
		}
		~Operation() { owner.active.store(0); }
		Operation(const Operation&) = delete;
		Operation& operator=(const Operation&) = delete;
	private:
		FrameDiagnostics& owner;
	};

	// Optional hooks, set before Start(). tickAgeMs must be lock-free.
	int64_t (*tickAgeMs)() = nullptr;
	// Appends transport statistics to the heartbeat (normal CRT use is fine there).
	void (*heartbeatExtra)(char* buf, size_t cap) = nullptr;
	const RuntimeLockState* lockState = nullptr;

	// Per-window statistics updated by the runtime.
	std::atomic<uint64_t> endFrameNsTotal{0}, endFrameNsMax{0}, endFrames{0};
	std::atomic<uint64_t> mapNsMax{0}, convertNsMax{0};
	std::atomic<uint64_t> stillDrawing{0}, blockingMaps{0}, shipped{0};

	// One instance for the process, intentionally never destroyed: a watchdog thread that is stuck
	// capturing a deadlocked thread must never touch freed memory.
	static FrameDiagnostics& Shared()
	{
		static FrameDiagnostics* instance = new FrameDiagnostics();
		return *instance;
	}

	void RegisterThread(Role role) { threads_[(int)role].store(GetCurrentThreadId(), std::memory_order_relaxed); }

	void Start(const char* dllDir)
	{
		Stop();
		completed.store(GetTickCount64());
		OpenRawLog(dllDir);
		stopEvent = CreateEventW(nullptr, TRUE, FALSE, nullptr);
		if (!probeEvent)
			probeEvent = CreateEventW(nullptr, FALSE, FALSE, nullptr);
		if (probeEvent && !probeThread_)
			probeThread_ = CreateThread(nullptr, 64 * 1024, ProbeMain, this, 0, &probeTid_);
		if (stopEvent)
			worker = CreateThread(nullptr, 256 * 1024, Run, this, 0, &workerTid_);
		if (worker) {
			VLOG("frame-watchdog enabled (stall reports -> vrconmac_watchdog.log)");
		} else {
			if (stopEvent) CloseHandle(stopEvent);
			stopEvent = nullptr;
			VLOG("frame-watchdog could not start");
		}
	}

	void Stop()
	{
		if (!worker)
			return;
		SetEvent(stopEvent);
		if (WaitForSingleObject(worker, 5000) != WAIT_OBJECT_0)
			VLOG("frame-watchdog: worker did not stop within 5 s (left running)");
		CloseHandle(worker);
		CloseHandle(stopEvent);
		worker = stopEvent = nullptr;
		// The probe thread is left parked (it may be stuck inside a probe); it is reused by the next Start().
	}

	void FrameCompleted() { completed.store(GetTickCount64()); }

private:
	static const char* Name(Stage stage)
	{
		switch (stage) {
		case Stage::Copy: return "D3D11 CopySubresourceRegion";
		case Stage::Flush: return "D3D11 Flush";
		case Stage::Map: return "D3D11 Map";
		case Stage::Unmap: return "D3D11 Unmap";
		case Stage::BeginFrameBuffer: return "bridge BeginFrame";
		case Stage::CommitFrame: return "bridge CommitFrame";
		case Stage::Convert: return "pixel conversion";
		default: return "none observed";
		}
	}
	static const char* RoleName(int r)
	{
		switch (r) {
		case 0: return "render (xrEndFrame)";
		case 1: return "input (xrSyncActions)";
		case 2: return "frame wait (xrWaitFrame)";
		default: return "?";
		}
	}

	// ---- raw log ----
	void OpenRawLog(const char* dllDir)
	{
		if (raw_ != INVALID_HANDLE_VALUE)
			return;
		char path[MAX_PATH];
		size_t n = 0;
		for (const char* p = dllDir; p && *p && n < MAX_PATH - 32; ++p) path[n++] = *p;
		const char* name = "\\vrconmac_watchdog.log";
		for (const char* p = name; *p; ++p) path[n++] = *p;
		path[n] = 0;
		raw_ = CreateFileA(path, GENERIC_WRITE, FILE_SHARE_READ, nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
	}
	void Raw(RawLine& line)
	{
		if (raw_ == INVALID_HANDLE_VALUE) return;
		RawLine out;
		SYSTEMTIME st; GetLocalTime(&st);
		out.c('[');
		Two(out, st.wHour); out.c(':'); Two(out, st.wMinute); out.c(':'); Two(out, st.wSecond);
		out.c('.'); Three(out, st.wMilliseconds); out.s("] ").s(line.str());
		out.finish();
		DWORD written = 0;
		WriteFile(raw_, out.data(), (DWORD)out.size(), &written, nullptr);
	}
	static void Two(RawLine& l, unsigned v) { l.c(char('0' + v / 10 % 10)).c(char('0' + v % 10)); }
	static void Three(RawLine& l, unsigned v) { l.c(char('0' + v / 100 % 10)); Two(l, v % 100); }

	// ---- lock-free address description ----
	static bool Readable(const void* p, size_t n)
	{
		MEMORY_BASIC_INFORMATION mbi;
		if (!VirtualQuery(p, &mbi, sizeof(mbi)) || mbi.State != MEM_COMMIT) return false;
		if (mbi.Protect & (PAGE_NOACCESS | PAGE_GUARD)) return false;
		return (const char*)p + n <= (const char*)mbi.BaseAddress + mbi.RegionSize;
	}
	static bool Executable(uint64_t a, MEMORY_BASIC_INFORMATION& mbi)
	{
		if (a < 0x10000 || !VirtualQuery((void*)a, &mbi, sizeof(mbi)) || mbi.State != MEM_COMMIT) return false;
		return (mbi.Protect & (PAGE_EXECUTE | PAGE_EXECUTE_READ | PAGE_EXECUTE_READWRITE | PAGE_EXECUTE_WRITECOPY)) != 0;
	}
	// Bytes before a return address look like a call instruction.
	static bool LooksLikeReturn(uint64_t a, const MEMORY_BASIC_INFORMATION& mbi)
	{
		const uint8_t* p = (const uint8_t*)a;
		if ((const uint8_t*)mbi.BaseAddress + 7 > p) return false;
		if (p[-5] == 0xE8) return true;                               // call rel32
		if (p[-6] == 0xFF && ((p[-5] >> 3) & 7) == 2) return true;     // call [rip+disp32] etc.
		if (p[-2] == 0xFF && ((p[-1] >> 3) & 7) == 2) return true;     // call reg / [reg]
		if (p[-3] == 0xFF && ((p[-2] >> 3) & 7) == 2) return true;     // call [reg+disp8]
		if (p[-7] == 0xFF && ((p[-6] >> 3) & 7) == 2) return true;     // call [reg+disp32]
		return false;
	}
	static void ModuleName(const uint8_t* base, RawLine& out)
	{
		if (!Readable(base, sizeof(IMAGE_DOS_HEADER))) { out.s("mem"); return; }
		auto* dos = (const IMAGE_DOS_HEADER*)base;
		if (dos->e_magic != IMAGE_DOS_SIGNATURE || dos->e_lfanew <= 0 || dos->e_lfanew > 4096) { out.s("mem"); return; }
		auto* nt = (const IMAGE_NT_HEADERS64*)(base + dos->e_lfanew);
		if (!Readable(nt, sizeof(*nt)) || nt->Signature != IMAGE_NT_SIGNATURE) { out.s("mem"); return; }
		const IMAGE_DATA_DIRECTORY& dir = nt->OptionalHeader.DataDirectory[IMAGE_DIRECTORY_ENTRY_EXPORT];
		uint32_t size = nt->OptionalHeader.SizeOfImage;
		if (dir.VirtualAddress && dir.VirtualAddress + sizeof(IMAGE_EXPORT_DIRECTORY) < size) {
			auto* ex = (const IMAGE_EXPORT_DIRECTORY*)(base + dir.VirtualAddress);
			if (Readable(ex, sizeof(*ex)) && ex->Name && ex->Name < size) {
				const char* name = (const char*)(base + ex->Name);
				if (Readable(name, 1)) {
					for (int i = 0; i < 48 && name[i] && Readable(name + i, 1); i++) out.c(name[i]);
					return;
				}
			}
		}
		out.s("pe");
	}
	static void Describe(uint64_t a, RawLine& out)
	{
		MEMORY_BASIC_INFORMATION mbi;
		if (!VirtualQuery((void*)a, &mbi, sizeof(mbi)) || mbi.State != MEM_COMMIT) { out.x(a); return; }
		const uint8_t* base = (const uint8_t*)mbi.AllocationBase;
		ModuleName(base, out);
		out.c('@').x((uint64_t)base).s("+").x(a - (uint64_t)base);
	}

	// ---- thread capture ----
	void CaptureThread(DWORD tid, const char* role, int maxFrames)
	{
		RawLine l;
		if (!tid || tid == workerTid_ || tid == probeTid_) return;
		l.s("thread ").u(tid).s(" ").s(role).s(": capturing...");
		Raw(l);
		HANDLE h = OpenThread(THREAD_SUSPEND_RESUME | THREAD_GET_CONTEXT | THREAD_QUERY_INFORMATION, FALSE, tid);
		if (!h) { l.clear(); l.s("thread ").u(tid).s(": OpenThread failed ").u(GetLastError()); Raw(l); return; }
		if (SuspendThread(h) == (DWORD)-1) {
			l.clear(); l.s("thread ").u(tid).s(": SuspendThread failed ").u(GetLastError()); Raw(l);
			CloseHandle(h); return;
		}
		ctx_.ContextFlags = CONTEXT_CONTROL | CONTEXT_INTEGER;
		BOOL ok = GetThreadContext(h, &ctx_);
		size_t words = 0;
		if (ok) {
			MEMORY_BASIC_INFORMATION mbi;
			uint64_t sp = ctx_.Rsp & ~7ull;
			if (VirtualQuery((void*)sp, &mbi, sizeof(mbi)) && mbi.State == MEM_COMMIT && !(mbi.Protect & (PAGE_NOACCESS | PAGE_GUARD))) {
				uint64_t end = (uint64_t)mbi.BaseAddress + mbi.RegionSize;
				words = (size_t)((end - sp) / 8);
				if (words > kStackWords) words = kStackWords;
				memcpy(stack_, (const void*)sp, words * 8);
			}
		}
		ResumeThread(h);
		CloseHandle(h);
		l.clear();
		if (!ok) { l.s("thread ").u(tid).s(": GetThreadContext failed ").u(GetLastError()); Raw(l); return; }
		l.s("thread ").u(tid).s(" ").s(role).s(" rip=");
		Describe(ctx_.Rip, l);
		l.s(" rsp=").x(ctx_.Rsp).s(" rax=").x(ctx_.Rax).s(" rcx=").x(ctx_.Rcx);
		Raw(l);
		int frames = 0;
		for (size_t i = 0; i < words && frames < maxFrames; i++) {
			MEMORY_BASIC_INFORMATION mbi;
			uint64_t v = stack_[i];
			if (!Executable(v, mbi) || !LooksLikeReturn(v, mbi)) continue;
			l.clear();
			l.s("    #").u(frames).s(" sp+").x(i * 8).s(" ");
			Describe(v, l);
			Raw(l);
			frames++;
		}
	}

	void CaptureAllThreads()
	{
		typedef LONG(NTAPI * QuerySystemInformation)(ULONG, PVOID, ULONG, PULONG);
		auto query = (QuerySystemInformation)GetProcAddress(GetModuleHandleA("ntdll.dll"), "NtQuerySystemInformation");
		RawLine l;
		if (!query) { l.s("all-threads: NtQuerySystemInformation unavailable"); Raw(l); return; }
		const ULONG cap = 8u << 20;
		uint8_t* buf = (uint8_t*)VirtualAlloc(nullptr, cap, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
		if (!buf) return;
		ULONG len = 0;
		if (query(5 /*SystemProcessInformation*/, buf, cap, &len) != 0) {
			l.s("all-threads: query failed"); Raw(l);
			VirtualFree(buf, 0, MEM_RELEASE); return;
		}
		const DWORD pid = GetCurrentProcessId();
		uint8_t* p = buf;
		for (int guard = 0; guard < 4096 && p + 0x100 <= buf + cap; guard++) {
			uint32_t next = *(uint32_t*)p;
			uint32_t count = *(uint32_t*)(p + 4);
			uint64_t procId = *(uint64_t*)(p + 0x50);
			if (procId == pid && count < 4096 && p + 0x100 + (size_t)count * 0x50 <= buf + cap) {
				l.s("all-threads: ").u(count).s(" threads");
				Raw(l);
				for (uint32_t t = 0; t < count; t++) {
					uint8_t* ti = p + 0x100 + (size_t)t * 0x50;
					uint64_t owner = *(uint64_t*)(ti + 40);
					DWORD tid = (DWORD)*(uint64_t*)(ti + 48);
					uint64_t start = *(uint64_t*)(ti + 32);
					if (owner != pid) continue;
					RawLine s; s.s("thread ").u(tid).s(" start="); Describe(start, s); Raw(s);
					CaptureThread(tid, "other", 8);
				}
				break;
			}
			if (!next) break;
			p += next;
		}
		VirtualFree(buf, 0, MEM_RELEASE);
	}

	// ---- lock / allocator probes ----
	static DWORD WINAPI ProbeMain(void* c) { static_cast<FrameDiagnostics*>(c)->Probe(); return 0; }
	void Probe()
	{
		wchar_t name[MAX_PATH];
		for (;;) {
			if (WaitForSingleObject(probeEvent, INFINITE) != WAIT_OBJECT_0) return;
			probeStage_.store(1);
			void* h = HeapAlloc(GetProcessHeap(), 0, 64);
			if (h) HeapFree(GetProcessHeap(), 0, h);
			probeStage_.store(2);
			void* m = malloc(64);
			free(m);
			probeStage_.store(3);
			GetModuleFileNameW(nullptr, name, MAX_PATH); // takes the loader lock in Wine
			probeStage_.store(4);
		}
	}
	// Returns true when every probe completed.
	bool RunProbes()
	{
		RawLine l;
		if (!probeThread_) { l.s("probes: probe thread unavailable"); Raw(l); return false; }
		int stage = probeStage_.load();
		if (stage != 0 && stage != 4) {
			l.s("probes: previous probe still stuck at: ").s(ProbeName(stage)); Raw(l);
			return false;
		}
		probeStage_.store(0);
		SetEvent(probeEvent);
		for (int i = 0; i < 40 && probeStage_.load() != 4; i++) Sleep(25);
		stage = probeStage_.load();
		if (stage == 4) { l.s("probes: process heap, CRT malloc and loader lock all usable"); Raw(l); return true; }
		l.s("probes: BLOCKED at ").s(ProbeName(stage)).s(" (a thread is holding that lock)");
		Raw(l);
		return false;
	}
	static const char* ProbeName(int stage)
	{
		switch (stage) {
		case 0: return "probe start (thread not scheduled)";
		case 1: return "HeapAlloc(process heap)";
		case 2: return "CRT malloc";
		case 3: return "loader lock (GetModuleFileNameW)";
		default: return "?";
		}
	}

	void ReportLoaderLock()
	{
		RawLine l;
		// PEB->LoaderLock (x64 offset 0x110) -> RTL_CRITICAL_SECTION; OwningThread at +0x10.
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Warray-bounds"
		const uint8_t* peb = *(const uint8_t* const*)((const uint8_t*)NtCurrentTeb() + 0x60); // TEB->ProcessEnvironmentBlock
#pragma GCC diagnostic pop
		const uint8_t* cs = Readable(peb + 0x110, 8) ? *(const uint8_t* const*)(peb + 0x110) : nullptr;
		if (!cs || !Readable(cs, 0x28)) { l.s("loader lock: not readable"); Raw(l); return; }
		volatile const LONG* lockCount = (volatile const LONG*)(cs + 0x08);
		volatile const LONG* recursion = (volatile const LONG*)(cs + 0x0C);
		uint64_t owner = *(volatile const uint64_t*)(cs + 0x10);
		l.s("loader lock: owner thread ").u(owner).s(" recursion ").u((uint64_t)(int64_t)*recursion)
		    .s(" lockcount ").u((uint64_t)(uint32_t)*lockCount);
		if (!owner) l.s(" (free)");
		Raw(l);
		if (owner && owner != workerTid_ && owner != probeTid_) CaptureThread((DWORD)owner, "loader-lock owner", 24);
	}

	void Report(uint64_t stallMs, bool full)
	{
		RawLine l;
		const uint64_t now = GetTickCount64();
		const uint64_t operation = active.load();
		const bool blocked = operation && now - (operation >> 8) >= 1000;
		l.s("=== STALL: no xrEndFrame completion for ").u(stallMs).s(" ms; active runtime stage: ")
		    .s(Name(blocked ? static_cast<Stage>(operation & 255) : Stage::Idle));
		if (blocked) l.s(" for ").u(now - (operation >> 8)).s(" ms");
		Raw(l);
		if (tickAgeMs) {
			l.clear(); l.s("bridge: last TICK received ").u((uint64_t)tickAgeMs()).s(" ms ago"); Raw(l);
		}
		if (lockState) {
			l.clear();
			DWORD owner = lockState->owner.load();
			const char* where = lockState->where.load();
			l.s("runtime lock: ");
			if (owner) l.s("held by thread ").u(owner).s(" in ").s(where ? where : "?").s(" for ").u(now - lockState->sinceMs.load()).s(" ms");
			else l.s("free");
			l.s("; waiters ").u(lockState->waiters.load());
			if (DWORD w = lockState->waiter.load()) l.s(" (last: thread ").u(w).s(" in ").s(lockState->waiterWhere.load() ? lockState->waiterWhere.load() : "?").s(")");
			Raw(l);
		}
		ReportLoaderLock();
		const bool probesOk = RunProbes();
		for (int r = 0; r < (int)Role::Count; r++) {
			DWORD tid = threads_[r].load();
			bool dup = false;
			for (int q = 0; q < r; q++) dup |= threads_[q].load() == tid;
			if (tid && !dup) CaptureThread(tid, RoleName(r), 24);
		}
		if (lockState && lockState->owner.load()) {
			DWORD owner = lockState->owner.load();
			bool known = false;
			for (int r = 0; r < (int)Role::Count; r++) known |= threads_[r].load() == owner;
			if (!known) CaptureThread(owner, "runtime-lock owner", 24);
		}
		if (full) {
			if (probesOk) CaptureAllThreads();
			else { l.clear(); l.s("all-threads: skipped because a process lock is blocked"); Raw(l); }
		}
		l.clear(); l.s("=== end of stall snapshot"); Raw(l);
	}

	static DWORD WINAPI Run(void* context)
	{
		static_cast<FrameDiagnostics*>(context)->Monitor();
		return 0;
	}

	void Heartbeat(uint64_t windowMs)
	{
		const uint64_t frames = endFrames.exchange(0);
		const uint64_t total = endFrameNsTotal.exchange(0);
		const uint64_t endMax = endFrameNsMax.exchange(0);
		const uint64_t mapMax = mapNsMax.exchange(0);
		const uint64_t convMax = convertNsMax.exchange(0);
		const uint64_t still = stillDrawing.exchange(0);
		const uint64_t blockingCount = blockingMaps.exchange(0);
		const uint64_t sent = shipped.exchange(0);
		const uint64_t lockMax = lockState ? const_cast<RuntimeLockState*>(lockState)->waitNsMax.exchange(0) : 0;
		char extra[256] = "";
		if (heartbeatExtra) heartbeatExtra(extra, sizeof(extra));
		VLOG("perf: %.1f fps, xrEndFrame avg %.2f / max %.2f ms, map max %.2f ms, convert max %.2f ms, "
		     "shipped %llu, gpu-not-ready skips %llu, blocking maps %llu, lock wait max %.2f ms, tick age %lld ms%s",
		    frames * 1000.0 / (double)(windowMs ? windowMs : 1), frames ? total / 1e6 / frames : 0.0, endMax / 1e6,
		    mapMax / 1e6, convMax / 1e6, (unsigned long long)sent, (unsigned long long)still,
		    (unsigned long long)blockingCount, lockMax / 1e6, (long long)(tickAgeMs ? tickAgeMs() : -1), extra);
	}

	void Monitor()
	{
		int reported = 0; // 0 none, 1 first snapshot, 2 full snapshot
		uint64_t lastHeartbeat = GetTickCount64();
		while (WaitForSingleObject(stopEvent, 250) == WAIT_TIMEOUT) {
			const uint64_t last = completed.load();
			const uint64_t now = GetTickCount64();
			const uint64_t stall = now - last;
			if (stall >= 3000) {
				if (reported == 0) {
					RawLine l; l.s("frame-watchdog: no xrEndFrame completion for ").u(stall).s(" ms, see vrconmac_watchdog.log");
					Raw(l);
					Report(stall, false);
					reported = 1;
					// Best-effort mirror into the main log; may block if the CRT is deadlocked.
					VLOG("frame-watchdog: no xrEndFrame completion for %llu ms; stall snapshot written to vrconmac_watchdog.log",
					    (unsigned long long)stall);
				} else if (reported == 1 && stall >= 12000) {
					Report(stall, true);
					reported = 2;
				}
			} else {
				if (reported) {
					RawLine l; l.s("frame-watchdog: xrEndFrame progress resumed"); Raw(l);
					VLOG("frame-watchdog: xrEndFrame progress resumed");
					reported = 0;
				}
				if (now - lastHeartbeat >= 10000) {
					Heartbeat(now - lastHeartbeat);
					lastHeartbeat = now;
				}
			}
		}
	}

	static const size_t kStackWords = 4096; // 32 KiB of stack per captured thread
	alignas(16) CONTEXT ctx_{};
	uint64_t stack_[kStackWords];
	std::atomic<DWORD> threads_[(int)Role::Count]{};
	std::atomic<int> probeStage_{0};
	std::atomic<uint64_t> active{0};
	std::atomic<uint64_t> completed{0};
	HANDLE raw_ = INVALID_HANDLE_VALUE;
	HANDLE stopEvent = nullptr;
	HANDLE probeEvent = nullptr;
	HANDLE worker = nullptr;
	HANDLE probeThread_ = nullptr;
	DWORD workerTid_ = 0, probeTid_ = 0;
};

} // namespace vrcm
