// VRonMac overlay system (see overlay.h).
//
//   - Wrist widget: on the inside of a wrist, fades in when you turn it towards your face. Shows the
//     time, game frame rate / freeze state, headset/Mac/tracker batteries, Wi-Fi and stream stats,
//     and buttons to add window or display panels, hide/show panels, bring them in front of you,
//     and force-quit a frozen game.
//   - Panels: live ScreenCaptureKit captures of a Mac window or display. Point with a controller to
//     move the Mac cursor, trigger = click (twice = double click), B/Y = right click, thumbstick =
//     scroll. Grip = grab: move it, thumbstick pushes/pulls, grab with both hands to resize. The
//     toolbar under a panel anchors it to the world, a hand or your head, resizes, changes opacity
//     and closes it.
//   - Waiting room: a dim environment with a status card while no game frames arrive (replaces the
//     old red/blue test pattern).
//
// Rendering: each host frame the newest game image is rotationally re-projected to the current
// eye pose (it was rendered for an older one), then the panels are drawn on top.

#import <ApplicationServices/ApplicationServices.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreText/CoreText.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreWLAN/CoreWLAN.h>
#import <Foundation/Foundation.h>
#import <IOKit/ps/IOPSKeys.h>
#import <IOKit/ps/IOPowerSources.h>
#import <Metal/Metal.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>

#include "overlay.h"
#include "../../common/vrcm_protocol.h"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <ctime>
#include <dirent.h>
#include <map>
#include <mutex>
#include <string>
#include <sys/stat.h>
#include <thread>
#include <unistd.h>
#include <vector>

// =====================================================================================
// Math
// =====================================================================================
namespace {

struct V3 {
	float x = 0, y = 0, z = 0;
};
static inline V3 operator+(V3 a, V3 b) { return { a.x + b.x, a.y + b.y, a.z + b.z }; }
static inline V3 operator-(V3 a, V3 b) { return { a.x - b.x, a.y - b.y, a.z - b.z }; }
static inline V3 operator*(V3 a, float s) { return { a.x * s, a.y * s, a.z * s }; }
static inline float Dot(V3 a, V3 b) { return a.x * b.x + a.y * b.y + a.z * b.z; }
static inline V3 Cross(V3 a, V3 b) { return { a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x }; }
static inline float Len(V3 a) { return std::sqrt(Dot(a, a)); }
static inline V3 Norm(V3 a)
{
	float l = Len(a);
	return l > 1e-6f ? a * (1.f / l) : V3{ 0, 0, -1 };
}

struct Q {
	float x = 0, y = 0, z = 0, w = 1;
};
static inline Q Mul(Q a, Q b)
{
	return { a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y, a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
		a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w, a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z };
}
static inline Q Conj(Q q) { return { -q.x, -q.y, -q.z, q.w }; }
static inline V3 Rot(Q q, V3 v)
{
	V3 u{ q.x, q.y, q.z };
	V3 t = Cross(u, v) * 2.f;
	return v + t * q.w + Cross(u, t);
}
static inline Q QNorm(Q q)
{
	float l = std::sqrt(q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w);
	if (l < 1e-6f)
		return {};
	return { q.x / l, q.y / l, q.z / l, q.w / l };
}
static Q FromAxes(V3 X, V3 Y, V3 Z) // rotation whose columns are X, Y, Z
{
	float m00 = X.x, m01 = Y.x, m02 = Z.x, m10 = X.y, m11 = Y.y, m12 = Z.y, m20 = X.z, m21 = Y.z, m22 = Z.z;
	float tr = m00 + m11 + m22;
	Q q;
	if (tr > 0) {
		float s = std::sqrt(tr + 1.f) * 2.f;
		q = { (m21 - m12) / s, (m02 - m20) / s, (m10 - m01) / s, 0.25f * s };
	} else if (m00 > m11 && m00 > m22) {
		float s = std::sqrt(1.f + m00 - m11 - m22) * 2.f;
		q = { 0.25f * s, (m01 + m10) / s, (m02 + m20) / s, (m21 - m12) / s };
	} else if (m11 > m22) {
		float s = std::sqrt(1.f + m11 - m00 - m22) * 2.f;
		q = { (m01 + m10) / s, 0.25f * s, (m12 + m21) / s, (m02 - m20) / s };
	} else {
		float s = std::sqrt(1.f + m22 - m00 - m11) * 2.f;
		q = { (m02 + m20) / s, (m12 + m21) / s, 0.25f * s, (m10 - m01) / s };
	}
	return QNorm(q);
}
static Q YawFacing(V3 towards) // rotation about +Y whose +Z points along `towards` (flattened)
{
	float yaw = std::atan2(towards.x, towards.z);
	return { 0, std::sin(yaw * 0.5f), 0, std::cos(yaw * 0.5f) };
}

struct P {
	Q q;
	V3 p;
};
static inline P Compose(const P& a, const P& b) { return { QNorm(Mul(a.q, b.q)), a.p + Rot(a.q, b.p) }; }
static inline P Inverse(const P& a)
{
	Q c = Conj(a.q);
	return { c, Rot(c, a.p * -1.f) };
}
static inline P FromXr(const XrPosef& x)
{
	return { { x.orientation.x, x.orientation.y, x.orientation.z, x.orientation.w }, { x.position.x, x.position.y, x.position.z } };
}
static inline V3 Fwd(const P& p) { return Rot(p.q, { 0, 0, -1 }); }
static inline V3 Normal(const P& p) { return Rot(p.q, { 0, 0, 1 }); }

struct M3 {
	float m[3][3];
};
static M3 ToM3(Q q)
{
	M3 r;
	float x = q.x, y = q.y, z = q.z, w = q.w;
	r.m[0][0] = 1 - 2 * (y * y + z * z), r.m[0][1] = 2 * (x * y - z * w), r.m[0][2] = 2 * (x * z + y * w);
	r.m[1][0] = 2 * (x * y + z * w), r.m[1][1] = 1 - 2 * (x * x + z * z), r.m[1][2] = 2 * (y * z - x * w);
	r.m[2][0] = 2 * (x * z - y * w), r.m[2][1] = 2 * (y * z + x * w), r.m[2][2] = 1 - 2 * (x * x + y * y);
	return r;
}

struct M4 {
	float m[16] = {}; // column-major
};
static M4 Mul(const M4& a, const M4& b)
{
	M4 r;
	for (int c = 0; c < 4; c++)
		for (int rr = 0; rr < 4; rr++) {
			float s = 0;
			for (int k = 0; k < 4; k++)
				s += a.m[k * 4 + rr] * b.m[c * 4 + k];
			r.m[c * 4 + rr] = s;
		}
	return r;
}
static M4 Model(const P& p, float sx, float sy, float sz = 1.f)
{
	V3 X = Rot(p.q, { 1, 0, 0 }) * sx, Y = Rot(p.q, { 0, 1, 0 }) * sy, Z = Rot(p.q, { 0, 0, 1 }) * sz;
	M4 r;
	r.m[0] = X.x, r.m[1] = X.y, r.m[2] = X.z;
	r.m[4] = Y.x, r.m[5] = Y.y, r.m[6] = Y.z;
	r.m[8] = Z.x, r.m[9] = Z.y, r.m[10] = Z.z;
	r.m[12] = p.p.x, r.m[13] = p.p.y, r.m[14] = p.p.z, r.m[15] = 1;
	return r;
}
static M4 Projection(const XrFovf& f, float n = 0.02f, float fa = 200.f)
{
	float l = std::tan(f.angleLeft), r = std::tan(f.angleRight), u = std::tan(f.angleUp), d = std::tan(f.angleDown);
	M4 m;
	m.m[0] = 2.f / (r - l);
	m.m[5] = 2.f / (u - d);
	m.m[8] = (r + l) / (r - l);
	m.m[9] = (u + d) / (u - d);
	m.m[10] = -fa / (fa - n);
	m.m[11] = -1;
	m.m[14] = -fa * n / (fa - n);
	return m;
}

// =====================================================================================
// Shaders
// =====================================================================================
static const char* kShaderSource = R"METAL(
#include <metal_stdlib>
using namespace metal;

struct WarpU {
	float4 r0, r1, r2;   // rows of guestRot^T * targetRot (target eye -> game eye)
	float4 t0, t1, t2;   // rows of targetRot (target eye -> world)
	float4 tgtTan;       // tan(left), tan(right), tan(up), tan(down) of the target view
	float4 srcTan;       // same for the game image
	float4 eyePos;
	int4 flags;          // x: game image present
};
struct FsOut { float4 pos [[position]]; float2 uv; };

vertex FsOut fs_vert(uint vid [[vertex_id]]) {
	float2 p = float2(float((vid << 1) & 2), float(vid & 2));
	FsOut o;
	o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);
	o.uv = float2(p.x, 1.0 - p.y);
	return o;
}

// Calm "waiting room": dusk gradient, soft floor glow and a faint grid that only exists near your
// feet. Everything is low-frequency on purpose: the frame is re-encoded every refresh and decoded
// on the Quest, and fine detail that shifts with head motion (like a grid running to the horizon)
// costs the headset decoder far more than a game scene. Linear colour.
// Derivatives are taken before any branching so they stay well defined.
float3 envColor(float3 d, float3 eye) {
	float h = d.y;
	float3 top = float3(0.006, 0.007, 0.016);
	float3 hor = float3(0.034, 0.029, 0.058);
	float3 sky = mix(hor, top, smoothstep(0.0, 0.5, h));
	float ey = eye.y > 0.05 ? eye.y : 1.6;
	float t = ey / max(-h, 0.004);
	float2 p = eye.xz + d.xz * t;
	float2 q = p - eye.xz;
	float r2 = dot(q, q);
	// 1 m grid, wide soft lines, gone by ~2.5 m and wherever it would alias
	float2 w = max(fwidth(p), float2(1e-4));
	float2 g = abs(fract(p - 0.5) - 0.5) / max(w * 2.5, float2(0.02));
	float line = (1.0 - saturate(min(g.x, g.y))) * saturate(1.0 - length(w) * 12.0) * exp(-r2 * 0.35);
	float3 floorc = float3(0.014, 0.013, 0.024);
	float3 fl = mix(hor * 0.9, floorc, smoothstep(0.0, -0.25, h));
	fl += float3(0.045, 0.036, 0.09) * exp(-r2 * 0.25);
	fl += float3(0.10, 0.085, 0.20) * line * 0.5;
	return h < 0.0 ? fl : sky;
}

fragment float4 warp_frag(FsOut in [[stage_in]], constant WarpU& u [[buffer(0)]],
                          texture2d<float> guest [[texture(0)]], sampler s [[sampler(0)]]) {
	float3 v = float3(mix(u.tgtTan.x, u.tgtTan.y, in.uv.x), mix(u.tgtTan.z, u.tgtTan.w, in.uv.y), -1.0);
	if (u.flags.x == 0) {
		float3 w = normalize(float3(dot(u.t0.xyz, v), dot(u.t1.xyz, v), dot(u.t2.xyz, v)));
		return float4(envColor(w, u.eyePos.xyz), 1.0);
	}
	float3 d = float3(dot(u.r0.xyz, v), dot(u.r1.xyz, v), dot(u.r2.xyz, v));
	if (d.z > -1e-4) return float4(0.0, 0.0, 0.0, 1.0);
	float2 g = d.xy / -d.z;
	float2 uv = float2((g.x - u.srcTan.x) / (u.srcTan.y - u.srcTan.x), (u.srcTan.z - g.y) / (u.srcTan.z - u.srcTan.w));
	return float4(guest.sample(s, uv).rgb, 1.0);
}

struct QuadU {
	float4x4 mvp;
	float4 color;   // linear, straight alpha (modes 2/3)
	float4 params;  // x mode (0 capture, 1 UI premultiplied, 2 solid, 3 dot), y opacity, z corner radius (height units), w aspect (w/h)
};
struct QOut { float4 pos [[position]]; float2 uv; };

vertex QOut quad_vert(uint vid [[vertex_id]], constant QuadU& u [[buffer(0)]]) {
	float2 c = float2(float(vid & 1), float((vid >> 1) & 1));
	QOut o;
	o.pos = u.mvp * float4(c.x - 0.5, c.y - 0.5, 0.0, 1.0);
	o.uv = float2(c.x, 1.0 - c.y);
	return o;
}

float3 s2l(float3 c) { return mix(c / 12.92, pow((c + 0.055) / 1.055, 2.4), step(0.04045, c)); }

fragment float4 quad_frag(QOut in [[stage_in]], constant QuadU& u [[buffer(0)]],
                          texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) {
	int mode = int(u.params.x + 0.5);
	float4 c;
	if (mode == 2) {
		c = float4(u.color.rgb * u.color.a, u.color.a);
	} else if (mode == 3) {
		float r = length(in.uv - 0.5) * 2.0;
		float a = u.color.a * (1.0 - smoothstep(0.7, 1.0, r));
		float ring = smoothstep(0.55, 0.7, r) * (1.0 - smoothstep(0.85, 1.0, r));
		float3 rgb = mix(u.color.rgb, float3(0.02), ring * 0.6);
		c = float4(rgb * a, a);
	} else {
		float4 tc = t.sample(s, in.uv);
		if (mode == 0) c = float4(s2l(tc.rgb), 1.0);
		else c = tc.a > 0.0 ? float4(s2l(tc.rgb / tc.a) * tc.a, tc.a) : float4(0.0);
	}
	if (u.params.z > 0.0) {
		float2 size = float2(u.params.w, 1.0);
		float2 p = (in.uv - 0.5) * size;
		float r = u.params.z;
		float2 q = abs(p) - (size * 0.5 - r);
		float dist = length(max(q, float2(0.0))) + min(max(q.x, q.y), 0.0) - r;
		float aa = max(fwidth(dist), 1e-5);
		c *= saturate(0.5 - dist / aa);
	}
	return c * u.params.y;
}
)METAL";

struct WarpU {
	float r0[4], r1[4], r2[4];
	float t0[4], t1[4], t2[4];
	float tgtTan[4];
	float srcTan[4];
	float eyePos[4];
	int32_t flags[4];
};
struct QuadU {
	float mvp[16];
	float color[4];
	float params[4];
};

// =====================================================================================
// 2D UI drawing (CoreGraphics, top-left origin, BGRA premultiplied sRGB)
// =====================================================================================
struct Rgba {
	CGFloat r, g, b, a;
};
static const Rgba kPanel{ 0.075, 0.072, 0.105, 0.90 };
static const Rgba kPanelHi{ 0.14, 0.13, 0.19, 0.95 };
static const Rgba kButton{ 0.17, 0.16, 0.24, 1.0 };
static const Rgba kButtonHover{ 0.30, 0.27, 0.45, 1.0 };
static const Rgba kButtonOn{ 0.48, 0.42, 0.82, 1.0 };
static const Rgba kText{ 0.94, 0.93, 0.98, 1.0 };
static const Rgba kTextDim{ 0.62, 0.60, 0.72, 1.0 };
static const Rgba kAccent{ 0.72, 0.64, 1.0, 1.0 };
static const Rgba kGood{ 0.50, 0.88, 0.66, 1.0 };
static const Rgba kWarn{ 1.0, 0.76, 0.38, 1.0 };
static const Rgba kBad{ 1.0, 0.44, 0.52, 1.0 };

class Canvas {
public:
	Canvas(int w, int h) : w_(w), h_(h), px_((size_t)w * h * 4)
	{
		CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
		ctx_ = CGBitmapContextCreate(px_.data(), w, h, 8, (size_t)w * 4, cs,
		    kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
		CGColorSpaceRelease(cs);
		CGContextTranslateCTM(ctx_, 0, h);
		CGContextScaleCTM(ctx_, 1, -1);
		CGContextSetShouldAntialias(ctx_, true);
		CGContextSetShouldSmoothFonts(ctx_, false);
	}
	~Canvas()
	{
		if (ctx_)
			CGContextRelease(ctx_);
		for (auto& f : fonts_)
			CFRelease(f.second);
	}
	int W() const { return w_; }
	int H() const { return h_; }
	const uint8_t* Pixels() const { return px_.data(); }

	void Clear() { CGContextClearRect(ctx_, CGRectMake(0, 0, w_, h_)); }

	void Fill(CGRect r, Rgba c, CGFloat radius)
	{
		CGContextSetRGBFillColor(ctx_, c.r, c.g, c.b, c.a);
		CGPathRef path = CGPathCreateWithRoundedRect(r, std::min(radius, r.size.width / 2), std::min(radius, r.size.height / 2), nullptr);
		CGContextAddPath(ctx_, path);
		CGContextFillPath(ctx_);
		CGPathRelease(path);
	}
	void Stroke(CGRect r, Rgba c, CGFloat radius, CGFloat width)
	{
		CGContextSetRGBStrokeColor(ctx_, c.r, c.g, c.b, c.a);
		CGContextSetLineWidth(ctx_, width);
		CGPathRef path = CGPathCreateWithRoundedRect(CGRectInset(r, width / 2, width / 2), radius, radius, nullptr);
		CGContextAddPath(ctx_, path);
		CGContextStrokePath(ctx_);
		CGPathRelease(path);
	}

	// Draws text with its baseline at y. align: 0 left, 1 centre, 2 right. Returns the width.
	CGFloat Text(const std::string& s, CGFloat x, CGFloat y, CGFloat size, bool bold, Rgba c, int align = 0, CGFloat maxWidth = 0)
	{
		if (s.empty())
			return 0;
		CTFontRef font = Font(size, bold);
		CGColorRef color = CGColorCreateSRGB(c.r, c.g, c.b, c.a);
		NSString* str = [NSString stringWithUTF8String:s.c_str()] ?: @"?";
		NSDictionary* attrs = @{ (id)kCTFontAttributeName : (__bridge id)font, (id)kCTForegroundColorAttributeName : (__bridge id)color };
		NSAttributedString* as = [[NSAttributedString alloc] initWithString:str attributes:attrs];
		CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)as);
		double width = CTLineGetTypographicBounds(line, nullptr, nullptr, nullptr);
		if (maxWidth > 0 && width > maxWidth) {
			NSAttributedString* dots = [[NSAttributedString alloc] initWithString:@"…" attributes:attrs];
			CTLineRef token = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)dots);
			CTLineRef cut = CTLineCreateTruncatedLine(line, maxWidth, kCTLineTruncationEnd, token);
			CFRelease(token);
			if (cut) {
				CFRelease(line);
				line = cut;
				width = CTLineGetTypographicBounds(line, nullptr, nullptr, nullptr);
			}
		}
		CGFloat px = align == 1 ? x - width / 2 : align == 2 ? x - width : x;
		CGContextSaveGState(ctx_);
		CGContextSetTextMatrix(ctx_, CGAffineTransformMakeScale(1, -1));
		CGContextSetTextPosition(ctx_, px, y);
		CTLineDraw(line, ctx_);
		CGContextRestoreGState(ctx_);
		CFRelease(line);
		CGColorRelease(color);
		return (CGFloat)width;
	}

	CGContextRef Ctx() { return ctx_; }

private:
	CTFontRef Font(CGFloat size, bool bold)
	{
		int key = (int)std::lround(size * 4) * 2 + (bold ? 1 : 0);
		auto it = fonts_.find(key);
		if (it != fonts_.end())
			return it->second;
		CTFontRef f = CTFontCreateUIFontForLanguage(bold ? kCTFontUIFontEmphasizedSystem : kCTFontUIFontSystem, size, nullptr);
		fonts_[key] = f;
		return f;
	}

	int w_, h_;
	std::vector<uint8_t> px_;
	CGContextRef ctx_ = nullptr;
	std::map<int, CTFontRef> fonts_;
};

struct UiButton {
	CGRect r;
	int id;
	bool hold = false;
};

// =====================================================================================
// Status sources
// =====================================================================================
struct TrackerInfo {
	std::string serial;
	int battery = -1;
	bool charging = false;
	bool tracked = false;
	bool reference = false;
};

struct Status {
	int hmdBattery = -1;
	bool hmdCharging = false;
	bool hmdKnown = false;
	int macBattery = -1;
	bool macCharging = false, macOnAC = false;
	int thermal = 0; // NSProcessInfoThermalState
	bool wifi = false;
	int wifiRssi = 0;
	double wifiTxMbps = 0;
	bool streaming = false;
	double streamMbps = -1, latencyMs = -1;
	std::string clientName;
	bool trackersRunning = false;
	std::string trackerPhase;
	std::vector<TrackerInfo> trackers;
};

static std::string ShellQuote(const std::string& s)
{
	std::string r = "'";
	for (char c : s)
		r += c == '\'' ? std::string("'\\''") : std::string(1, c);
	return r + "'";
}

static std::string RunCommand(const std::string& cmd)
{
	std::string out;
	FILE* f = popen(cmd.c_str(), "r");
	if (!f)
		return out;
	char buf[512];
	while (fgets(buf, sizeof(buf), f))
		out += buf;
	pclose(f);
	return out;
}

static NSDictionary* ReadJson(NSString* path)
{
	NSData* data = [NSData dataWithContentsOfFile:path];
	if (!data)
		return nil;
	id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
	return [obj isKindOfClass:[NSDictionary class]] ? obj : nil;
}

static double Num(id v, double fallback)
{
	return [v isKindOfClass:[NSNumber class]] ? [v doubleValue] : fallback;
}

class StatusPoller {
public:
	StatusPoller()
	{
		if (const char* s = getenv("VRONMAC_SESSION_DIR"))
			sessionDir_ = s;
		if (const char* s = getenv("VRONMAC_ADB"))
			adb_ = s;
		if (const char* s = getenv("VRONMAC_ADB_SERIAL"))
			serial_ = s;
		thread_ = std::thread([this] { Loop(); });
		if (!adb_.empty())
			adbThread_ = std::thread([this] { AdbLoop(); });
	}
	~StatusPoller()
	{
		quit_ = true;
		if (thread_.joinable())
			thread_.join();
		if (adbThread_.joinable())
			adbThread_.join();
	}
	Status Get()
	{
		std::lock_guard<std::mutex> l(m_);
		return s_;
	}

private:
	void Loop()
	{
		while (!quit_) {
			@autoreleasepool {
				Status n;
				PollMac(n);
				PollWifi(n);
				PollStream(n);
				PollTrackers(n);
				std::lock_guard<std::mutex> l(m_);
				n.hmdBattery = s_.hmdBattery;
				n.hmdCharging = s_.hmdCharging;
				n.hmdKnown = s_.hmdKnown;
				s_ = n;
			}
			for (int i = 0; i < 10 && !quit_; i++)
				usleep(100000);
		}
	}

	void AdbLoop()
	{
		while (!quit_) {
			std::string cmd = ShellQuote(adb_) + (serial_.empty() ? "" : " -s " + ShellQuote(serial_)) +
			    " shell dumpsys battery 2>/dev/null";
			std::string out = RunCommand(cmd);
			int level = -1, status = 0;
			const char* p = strstr(out.c_str(), "level:");
			if (p)
				level = atoi(p + 6);
			p = strstr(out.c_str(), "status:");
			if (p)
				status = atoi(p + 7);
			{
				std::lock_guard<std::mutex> l(m_);
				s_.hmdKnown = level >= 0;
				s_.hmdBattery = level;
				s_.hmdCharging = status == 2;
			}
			for (int i = 0; i < 600 && !quit_; i++) // every 60 s
				usleep(100000);
		}
	}

	void PollMac(Status& n)
	{
		CFTypeRef info = IOPSCopyPowerSourcesInfo();
		if (info) {
			CFArrayRef list = IOPSCopyPowerSourcesList(info);
			if (list) {
				for (CFIndex i = 0; i < CFArrayGetCount(list); i++) {
					CFDictionaryRef d = IOPSGetPowerSourceDescription(info, CFArrayGetValueAtIndex(list, i));
					if (!d)
						continue;
					NSDictionary* nd = (__bridge NSDictionary*)d;
					if (![nd[@kIOPSTypeKey] isEqual:@kIOPSInternalBatteryType])
						continue;
					double cur = Num(nd[@kIOPSCurrentCapacityKey], -1), max = Num(nd[@kIOPSMaxCapacityKey], 100);
					if (cur >= 0 && max > 0)
						n.macBattery = (int)std::lround(cur * 100.0 / max);
					n.macCharging = [nd[@kIOPSIsChargingKey] boolValue];
					n.macOnAC = [nd[@kIOPSPowerSourceStateKey] isEqual:@kIOPSACPowerValue];
				}
				CFRelease(list);
			}
			CFRelease(info);
		}
		n.thermal = (int)[[NSProcessInfo processInfo] thermalState];
	}

	void PollWifi(Status& n)
	{
		CWInterface* wifi = [[CWWiFiClient sharedWiFiClient] interface];
		if (wifi && wifi.powerOn) {
			NSInteger rssi = wifi.rssiValue;
			if (rssi != 0) {
				n.wifi = true;
				n.wifiRssi = (int)rssi;
				n.wifiTxMbps = wifi.transmitRate;
			}
		}
	}

	void PollStream(Status& n)
	{
		NSString* path = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/OXRSys/runtime_status.json"];
		NSDictionary* j = ReadJson(path);
		if (!j)
			return;
		double updated = Num(j[@"updated_at_unix_ms"], 0);
		double now = [[NSDate date] timeIntervalSince1970] * 1000.0;
		if (now - updated > 10000)
			return;
		n.streaming = [j[@"state"] isEqual:@"streaming"];
		if ([j[@"client_name"] isKindOfClass:[NSString class]])
			n.clientName = [j[@"client_name"] UTF8String];
		NSDictionary* st = j[@"streaming_stats"];
		if ([st isKindOfClass:[NSDictionary class]]) {
			n.streamMbps = Num(st[@"current_bitrate_mbps"], -1);
			NSDictionary* lat = st[@"latency_ms"];
			if ([lat isKindOfClass:[NSDictionary class]]) {
				double s = Num(lat[@"server_pipeline"], -1), c = Num(lat[@"client_pipeline"], -1);
				if (s >= 0 && c >= 0)
					n.latencyMs = s + c;
			}
		}
	}

	void PollTrackers(Status& n)
	{
		if (sessionDir_.empty())
			return;
		DIR* d = opendir(sessionDir_.c_str());
		if (!d)
			return;
		std::string best;
		time_t bestTime = 0;
		while (dirent* e = readdir(d)) {
			if (strncmp(e->d_name, "Tracking-", 9))
				continue;
			std::string f = sessionDir_ + "/" + e->d_name + "/status.json";
			struct stat st;
			if (stat(f.c_str(), &st) == 0 && st.st_mtime > bestTime) {
				bestTime = st.st_mtime;
				best = f;
			}
		}
		closedir(d);
		if (best.empty() || time(nullptr) - bestTime > 5)
			return;
		NSDictionary* j = ReadJson([NSString stringWithUTF8String:best.c_str()]);
		if (!j)
			return;
		n.trackersRunning = true;
		if ([j[@"phase"] isKindOfClass:[NSString class]])
			n.trackerPhase = [j[@"phase"] UTF8String];
		NSArray* list = j[@"trackers"];
		if ([list isKindOfClass:[NSArray class]]) {
			for (NSDictionary* t in list) {
				if (![t isKindOfClass:[NSDictionary class]] || ![t[@"serial"] isKindOfClass:[NSString class]])
					continue;
				TrackerInfo ti;
				ti.serial = [t[@"serial"] UTF8String];
				ti.battery = (int)Num(t[@"battery"], -1);
				ti.charging = [t[@"charging"] boolValue];
				ti.tracked = [t[@"tracked"] boolValue];
				ti.reference = [t[@"reference"] boolValue];
				n.trackers.push_back(ti);
			}
		} else if ([j[@"discoveredSerials"] isKindOfClass:[NSArray class]]) {
			for (NSString* s in j[@"discoveredSerials"])
				if ([s isKindOfClass:[NSString class]]) {
					TrackerInfo ti;
					ti.serial = [s UTF8String];
					n.trackers.push_back(ti);
				}
		}
	}

	std::string sessionDir_, adb_, serial_;
	std::thread thread_, adbThread_;
	std::atomic<bool> quit_{ false };
	std::mutex m_;
	Status s_;
};

// =====================================================================================
// Input injection (needs Accessibility permission for the VRonMac app)
// =====================================================================================
static bool AccessibilityTrusted(bool prompt)
{
	if (AXIsProcessTrusted())
		return true;
	if (prompt) {
		NSDictionary* opts = @{ (__bridge id)kAXTrustedCheckOptionPrompt : @YES };
		AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
	}
	return false;
}

static void PostMouse(CGEventType type, CGPoint p, CGMouseButton button, int clicks = 1)
{
	CGEventRef e = CGEventCreateMouseEvent(nullptr, type, p, button);
	if (!e)
		return;
	if (clicks > 1)
		CGEventSetIntegerValueField(e, kCGMouseEventClickState, clicks);
	CGEventPost(kCGHIDEventTap, e);
	CFRelease(e);
}

static void PostScroll(int dy, int dx)
{
	CGEventRef e = CGEventCreateScrollWheelEvent2(nullptr, kCGScrollEventUnitPixel, 2, dy, dx, 0);
	if (!e)
		return;
	CGEventPost(kCGHIDEventTap, e);
	CFRelease(e);
}

static bool WindowBounds(uint32_t windowID, CGRect& out)
{
	CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionIncludingWindow, windowID);
	if (!list)
		return false;
	bool ok = false;
	if (CFArrayGetCount(list) > 0) {
		CFDictionaryRef d = (CFDictionaryRef)CFArrayGetValueAtIndex(list, 0);
		CFDictionaryRef b = (CFDictionaryRef)CFDictionaryGetValue(d, kCGWindowBounds);
		if (b && CGRectMakeWithDictionaryRepresentation(b, &out))
			ok = true;
	}
	CFRelease(list);
	return ok;
}

} // namespace

// =====================================================================================
// Capture (ScreenCaptureKit)
// =====================================================================================
@interface VRMCapture : NSObject <SCStreamOutput, SCStreamDelegate>
- (void)startWithFilter:(SCContentFilter*)filter width:(size_t)w height:(size_t)h fps:(int)fps;
- (void)resizeTo:(size_t)w height:(size_t)h;
- (void)stop;
- (CVPixelBufferRef)copyLatestNewerThan:(uint64_t)serial serial:(uint64_t*)outSerial CF_RETURNS_RETAINED;
@property(atomic) BOOL failed;
@property(atomic) BOOL stopped;
@end

@implementation VRMCapture {
	SCStream* _stream;
	SCStreamConfiguration* _config;
	dispatch_queue_t _queue;
	std::mutex _m;
	CVPixelBufferRef _latest;
	uint64_t _serial;
}

- (instancetype)init
{
	if ((self = [super init])) {
		_queue = dispatch_queue_create("vronmac.capture", DISPATCH_QUEUE_SERIAL);
		_latest = nullptr;
		_serial = 0;
	}
	return self;
}

- (void)dealloc
{
	if (_latest)
		CVPixelBufferRelease(_latest);
}

- (void)startWithFilter:(SCContentFilter*)filter width:(size_t)w height:(size_t)h fps:(int)fps
{
	SCStreamConfiguration* cfg = [[SCStreamConfiguration alloc] init];
	cfg.width = std::max<size_t>(16, w);
	cfg.height = std::max<size_t>(16, h);
	cfg.minimumFrameInterval = CMTimeMake(1, std::max(1, fps));
	cfg.pixelFormat = kCVPixelFormatType_32BGRA;
	cfg.queueDepth = 4;
	cfg.showsCursor = YES;
	cfg.capturesAudio = NO;
	_config = cfg;
	_stream = [[SCStream alloc] initWithFilter:filter configuration:cfg delegate:self];
	NSError* err = nil;
	if (![_stream addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:_queue error:&err]) {
		printf("[overlay] capture output failed: %s\n", err.localizedDescription.UTF8String);
		self.failed = YES;
		return;
	}
	[_stream startCaptureWithCompletionHandler:^(NSError* e) {
		if (e) {
			printf("[overlay] capture start failed: %s\n", e.localizedDescription.UTF8String);
			self.failed = YES;
		}
	}];
}

- (void)resizeTo:(size_t)w height:(size_t)h
{
	if (!_stream || !_config)
		return;
	_config.width = std::max<size_t>(16, w);
	_config.height = std::max<size_t>(16, h);
	[_stream updateConfiguration:_config completionHandler:nil];
}

- (void)stop
{
	self.stopped = YES;
	if (_stream)
		[_stream stopCaptureWithCompletionHandler:nil];
	_stream = nil;
}

- (void)stream:(SCStream*)stream didStopWithError:(NSError*)error
{
	printf("[overlay] capture stopped: %s\n", error.localizedDescription.UTF8String);
	self.failed = YES;
}

- (void)stream:(SCStream*)stream didOutputSampleBuffer:(CMSampleBufferRef)sb ofType:(SCStreamOutputType)type
{
	if (type != SCStreamOutputTypeScreen || !CMSampleBufferIsValid(sb))
		return;
	CFArrayRef atts = CMSampleBufferGetSampleAttachmentsArray(sb, false);
	if (atts && CFArrayGetCount(atts) > 0) {
		NSDictionary* d = (__bridge NSDictionary*)CFArrayGetValueAtIndex(atts, 0);
		NSNumber* status = d[SCStreamFrameInfoStatus];
		if (status && status.integerValue != SCFrameStatusComplete)
			return;
	}
	CVImageBufferRef pb = CMSampleBufferGetImageBuffer(sb);
	if (!pb)
		return;
	CVPixelBufferRetain(pb);
	std::lock_guard<std::mutex> l(_m);
	if (_latest)
		CVPixelBufferRelease(_latest);
	_latest = pb;
	_serial++;
}

- (CVPixelBufferRef)copyLatestNewerThan:(uint64_t)serial serial:(uint64_t*)outSerial
{
	std::lock_guard<std::mutex> l(_m);
	if (!_latest || _serial == serial)
		return nullptr;
	*outSerial = _serial;
	return CVPixelBufferRetain(_latest);
}
@end

// =====================================================================================
// Overlay
// =====================================================================================
namespace {

enum class Kind { Wrist, Picker, Capture, Waiting };
enum Anchor { kWorld = 0, kLeftHand = 1, kRightHand = 2, kHead = 3 };

// Button ids
enum {
	B_ADD_WINDOW = 100, B_ADD_DISPLAY, B_TOGGLE, B_FORCE_QUIT, B_BRING,
	B_PICK_CLOSE = 200, B_PICK_REFRESH, B_PICK_WINDOWS, B_PICK_DISPLAYS,
	B_ROW = 1000,
	T_WORLD = 0, T_LEFT, T_RIGHT, T_HEAD, T_SMALLER, T_LARGER, T_OPACITY, T_CLOSE,
};

static const float kToolbarW = 0.30f, kToolbarH = 0.036f, kHoldSeconds = 1.5f;

typedef id<MTLTexture> MtlTex; // Panel has a member called `id`

struct Panel {
	int id = 0;
	Kind kind = Kind::Capture;
	int anchor = kWorld;
	P local;
	float width = 0.5f, aspect = 0.6f; // height / width
	float opacity = 1.f;
	bool grabbable = true;
	float fade = 1.f;

	MtlTex tex = nil;
	bool mipsDirty = false;

	std::unique_ptr<Canvas> canvas;
	std::string sig; // what the canvas currently shows; redraw only when it changes
	std::vector<UiButton> buttons;
	int hover = -1;
	bool dirty = true;
	double nextRedraw = 0;

	VRMCapture* cap = nil;
	uint64_t capSerial = 0;
	CVPixelBufferRef pending = nullptr;
	uint32_t windowID = 0;
	CGDirectDisplayID displayID = 0;
	std::string title;
	CGRect lastBounds = CGRectZero;
	double nextBoundsCheck = 0;
	double captureScale = 2.0;

	std::unique_ptr<Canvas> tb;
	MtlTex tbTex = nil;
	bool tbMipsDirty = false, tbDirty = true;
	std::vector<UiButton> tbButtons;
	int tbHover = -1;
	double toolbarUntil = 0;

	// per frame
	P world;
	bool visible = false;
	P tbWorld;
	bool tbVisible = false;

	~Panel()
	{
		if (pending)
			CVPixelBufferRelease(pending);
		if (cap)
			[cap stop];
	}
};

struct Hit {
	int panel = -1;
	bool toolbar = false;
	float u = 0, v = 0, t = 1e9f;
	V3 point;
};

struct HandState {
	bool trig = false, sq = false, secondary = false;
	enum Owner { None, Game, Overlay } trigOwner = None, sqOwner = None, secOwner = None;
	Hit hit;
	int grab = -1;        // panel id grabbed by this hand
	bool scaling = false; // second hand on a panel the other hand holds
	P grabOffset;
	float scaleD0 = 1, scaleW0 = 0.5f;
	int pressPanel = -1;
	bool pressToolbar = false;
	int pressButton = -1;
	double pressTime = 0;
	bool mouseDown = false, rightDown = false;
	CGPoint lastMouse{ -1, -1 };
	double lastClickTime = 0;
	CGPoint lastClickPoint{ 0, 0 };
	int clickCount = 0;
	double scrollAccum = 0;
};

struct Config {
	int wristHand = 0;     // 0 left, 1 right
	bool wristInner = true;
	float wristOffset[3] = { 0.035f, 0.0f, 0.10f };
	float wristWidth = 0.12f;
	int captureFps = 30;
	int maxCaptureEdge = 2560;
};

static Config LoadConfig()
{
	Config c;
	NSString* dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/VRonMac"];
	NSString* path = [dir stringByAppendingPathComponent:@"overlay.json"];
	NSDictionary* j = ReadJson(path);
	if (!j) {
		[[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
		NSDictionary* def = @{
			@"wristHand" : @"left",
			@"wristFace" : @"inner",
			@"wristOffset" : @[ @0.035, @0.0, @0.10 ],
			@"wristWidth" : @0.12,
			@"captureFps" : @30,
			@"maxCaptureEdge" : @2560,
		};
		NSData* data = [NSJSONSerialization dataWithJSONObject:def options:NSJSONWritingPrettyPrinted error:nil];
		[data writeToFile:path atomically:YES];
		return c;
	}
	if ([j[@"wristHand"] isEqual:@"right"])
		c.wristHand = 1;
	if ([j[@"wristFace"] isEqual:@"outer"])
		c.wristInner = false;
	NSArray* off = j[@"wristOffset"];
	if ([off isKindOfClass:[NSArray class]] && off.count == 3)
		for (int i = 0; i < 3; i++)
			c.wristOffset[i] = (float)Num(off[i], c.wristOffset[i]);
	c.wristWidth = std::clamp((float)Num(j[@"wristWidth"], c.wristWidth), 0.06f, 0.3f);
	c.captureFps = std::clamp((int)Num(j[@"captureFps"], c.captureFps), 5, 120);
	c.maxCaptureEdge = std::clamp((int)Num(j[@"maxCaptureEdge"], c.maxCaptureEdge), 640, 4096);
	return c;
}

static std::string Fmt(const char* f, ...) __attribute__((format(printf, 1, 2)));
static std::string Fmt(const char* f, ...)
{
	char buf[512];
	va_list ap;
	va_start(ap, f);
	vsnprintf(buf, sizeof(buf), f, ap);
	va_end(ap);
	return buf;
}

class OverlayImpl : public OverlaySystem {
public:
	OverlayImpl(id<MTLDevice> dev, id<MTLCommandQueue> queue, MTLPixelFormat fmt) : dev_(dev), queue_(queue), fmt_(fmt) {}
	~OverlayImpl() override
	{
		panels_.clear();
		if (texCache_)
			CFRelease(texCache_);
	}

	bool Init()
	{
		NSError* err = nil;
		id<MTLLibrary> lib = [dev_ newLibraryWithSource:[NSString stringWithUTF8String:kShaderSource] options:nil error:&err];
		if (!lib) {
			printf("[overlay] shader compile failed: %s\n", err.localizedDescription.UTF8String);
			return false;
		}
		MTLRenderPipelineDescriptor* d = [[MTLRenderPipelineDescriptor alloc] init];
		d.vertexFunction = [lib newFunctionWithName:@"fs_vert"];
		d.fragmentFunction = [lib newFunctionWithName:@"warp_frag"];
		d.colorAttachments[0].pixelFormat = fmt_;
		warp_ = [dev_ newRenderPipelineStateWithDescriptor:d error:&err];
		d.vertexFunction = [lib newFunctionWithName:@"quad_vert"];
		d.fragmentFunction = [lib newFunctionWithName:@"quad_frag"];
		d.colorAttachments[0].blendingEnabled = YES;
		d.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne;
		d.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
		d.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
		d.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
		quad_ = [dev_ newRenderPipelineStateWithDescriptor:d error:&err];
		if (!warp_ || !quad_) {
			printf("[overlay] pipeline failed: %s\n", err.localizedDescription.UTF8String);
			return false;
		}
		MTLSamplerDescriptor* sd = [[MTLSamplerDescriptor alloc] init];
		sd.minFilter = MTLSamplerMinMagFilterLinear;
		sd.magFilter = MTLSamplerMinMagFilterLinear;
		sd.mipFilter = MTLSamplerMipFilterLinear;
		sd.maxAnisotropy = 8;
		sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
		sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
		sampler_ = [dev_ newSamplerStateWithDescriptor:sd];
		CVMetalTextureCacheCreate(kCFAllocatorDefault, nullptr, dev_, nullptr, &texCache_);
		dummy_ = MakeTexture(4, 4, MTLPixelFormatBGRA8Unorm, false, MTLStorageModeShared);

		cfg_ = LoadConfig();
		CGMainDisplayID(); // connects this process to the window server (needed by ScreenCaptureKit)

		auto wrist = std::make_unique<Panel>();
		wrist->id = nextId_++;
		wrist->kind = Kind::Wrist;
		wrist->anchor = cfg_.wristHand == 0 ? kLeftHand : kRightHand;
		wrist->local = WristLocal();
		wrist->width = cfg_.wristWidth;
		wrist->canvas = std::make_unique<Canvas>(960, 600);
		wrist->aspect = 600.f / 960.f;
		wrist->grabbable = false;
		wrist->fade = 0;
		wristId_ = wrist->id;
		panels_.push_back(std::move(wrist));

		printf("[overlay] ready: wrist widget on the %s %s wrist; settings in ~/Library/Application Support/VRonMac/overlay.json\n",
		    cfg_.wristInner ? "inside of the" : "outside of the", cfg_.wristHand == 0 ? "left" : "right");
		return true;
	}

	// ---------------------------------------------------------------------------------
	OverlayMask Update(const OverlayFrameInput& in) override
	{
		@autoreleasepool {
			return UpdateImpl(in);
		}
	}

	bool WantsComposite() const override { return wantsComposite_; }

	bool UploadGuest(int eye, const uint8_t* rgba, uint32_t w, uint32_t h, uint32_t stride, const XrPosef& pose, const XrFovf& fov) override
	{
		if (eye < 0 || eye > 1 || !rgba || !w || !h)
			return false;
		if (!guest_[eye] || guest_[eye].width != w || guest_[eye].height != h)
			guest_[eye] = MakeTexture(w, h, MTLPixelFormatRGBA8Unorm_sRGB, false, MTLStorageModeShared);
		if (!guest_[eye])
			return false;
		[guest_[eye] replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:rgba bytesPerRow:stride];
		guestPose_[eye] = FromXr(pose);
		guestFov_[eye] = fov;
		return true;
	}

	bool RenderEyes(void* const targets[2], const OverlayEyeView views[2], bool showGuest) override
	{
		@autoreleasepool {
			return RenderImpl(targets, views, showGuest);
		}
	}

private:
	// ---------------------------------------------------------------------------------
	// Helpers
	id<MTLTexture> MakeTexture(uint32_t w, uint32_t h, MTLPixelFormat f, bool mips, MTLStorageMode mode)
	{
		MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:mips];
		d.usage = MTLTextureUsageShaderRead;
		d.storageMode = mode;
		return [dev_ newTextureWithDescriptor:d];
	}

	void UploadCanvas(Canvas& c, id<MTLTexture> __strong& tex, bool& mipsDirty)
	{
		if (!tex || tex.width != (NSUInteger)c.W() || tex.height != (NSUInteger)c.H())
			tex = MakeTexture(c.W(), c.H(), MTLPixelFormatBGRA8Unorm, true, MTLStorageModeShared);
		[tex replaceRegion:MTLRegionMake2D(0, 0, c.W(), c.H()) mipmapLevel:0 withBytes:c.Pixels() bytesPerRow:(NSUInteger)c.W() * 4];
		mipsDirty = true;
	}

	Panel* Find(int id)
	{
		for (auto& p : panels_)
			if (p->id == id)
				return p.get();
		return nullptr;
	}

	P WristLocal() const
	{
		// Grip space: +X points out of the left palm / into the right palm (both: to the right with
		// hands held forward), -Z runs from pinky to thumb, the wrist is towards +Z.
		float s = cfg_.wristHand == 0 ? 1.f : -1.f; // palm side
		if (!cfg_.wristInner)
			s = -s;
		V3 Z{ s, 0, 0 }, Y{ 0, 0, -1 };
		V3 X = Cross(Y, Z);
		return { FromAxes(X, Y, Z), { s * std::fabs(cfg_.wristOffset[0]), cfg_.wristOffset[1], cfg_.wristOffset[2] } };
	}

	bool AnchorPose(int anchor, P& out) const
	{
		switch (anchor) {
		case kWorld:
			out = P{};
			return true;
		case kLeftHand:
		case kRightHand: {
			const OverlayHandInput& h = in_.hands[anchor == kLeftHand ? 0 : 1];
			if (!h.gripValid)
				return false;
			out = FromXr(h.grip);
			return true;
		}
		case kHead:
			if (!in_.headValid)
				return false;
			out = FromXr(in_.head);
			return true;
		}
		return false;
	}

	P InFrontOfHead(float dist, float down = 0.08f, float side = 0) const
	{
		P head = FromXr(in_.head);
		V3 f = Fwd(head);
		f.y = 0;
		if (Len(f) < 1e-3f)
			f = { 0, 0, -1 };
		f = Norm(f);
		V3 right = Cross(f, { 0, 1, 0 });
		P r;
		r.p = head.p + f * dist + right * side + V3{ 0, -down, 0 };
		r.q = YawFacing(f * -1.f);
		return r;
	}

	void Toast(const std::string& s)
	{
		toast_ = s;
		toastUntil_ = in_.timeSec + 6.0;
		printf("[overlay] %s\n", s.c_str());
		if (Panel* w = Find(wristId_))
			w->dirty = true;
	}

	// ---------------------------------------------------------------------------------
	OverlayMask UpdateImpl(const OverlayFrameInput& in)
	{
		double prevTime = in_.timeSec;
		in_ = in;
		double dt = prevTime > 0 ? std::clamp(in.timeSec - prevTime, 0.0, 0.1) : 0.0;
		status_ = poller_.Get();
		OverlayMask mask;

		bool stalledNow = in.stalledSeconds > 0;
		if (stalledNow != lastStalled_ || (int)in.stalledSeconds != lastStalledWhole_) {
			lastStalled_ = stalledNow;
			lastStalledWhole_ = (int)in.stalledSeconds;
			if (Panel* w = Find(wristId_))
				w->dirty = true;
		}

		UpdateWaiting(in);
		UpdateCaptures();
		{
			std::lock_guard<std::mutex> l(contentMutex_);
			if (contentChanged_)
				if (Panel* pk = pickerId_ ? Find(pickerId_) : nullptr)
					pk->dirty = true;
		}

		// World poses
		for (auto& p : panels_) {
			P a;
			p->visible = false;
			p->tbVisible = false;
			if (!AnchorPose(p->anchor, a))
				continue;
			p->world = Compose(a, p->local);
			if (p->kind == Kind::Capture && hidden_)
				continue;
			p->visible = true;
		}

		// Wrist visibility: face normal pointing at the eyes
		if (Panel* w = Find(wristId_)) {
			bool show = false;
			if (w->visible && in.headValid) {
				V3 toHead = FromXr(in.head).p - w->world.p;
				float dist = Len(toHead);
				float facing = Dot(Normal(w->world), Norm(toHead));
				bool wasShown = w->fade > 0.5f || wristHeld_;
				show = dist < 0.8f && facing > (wasShown ? 0.42f : 0.62f);
			}
			bool beingUsed = false;
			for (auto& hs : hands_)
				if (hs.hit.panel == w->id || hs.pressPanel == w->id)
					beingUsed = true;
			wristHeld_ = beingUsed && w->fade > 0.2f;
			if (wristHeld_)
				show = true;
			float target = show ? 1.f : 0.f;
			float speed = (float)dt * 7.f;
			w->fade = w->fade < target ? std::min(target, w->fade + speed) : std::max(target, w->fade - speed);
			w->visible = w->visible && w->fade > 0.01f;
			if (w->visible && in.timeSec >= w->nextRedraw)
				w->dirty = true;
		}

		// Toolbars follow their panel
		for (auto& p : panels_) {
			if (p->kind != Kind::Capture || !p->visible)
				continue;
			p->tbVisible = in.timeSec < p->toolbarUntil;
			float h = p->width * p->aspect;
			p->tbWorld = Compose(p->world, P{ {}, { 0, -(h * 0.5f + 0.012f + kToolbarH * 0.5f), 0.002f } });
		}

		// Hands
		for (int h = 0; h < 2; h++)
			UpdateHand(h, dt, mask.hand[h]);

		// Redraw UI
		for (auto& p : panels_) {
			if (p->canvas && p->visible && (p->dirty || (p->kind != Kind::Capture && in.timeSec >= p->nextRedraw))) {
				std::string sig = Signature(*p);
				if (p->dirty || sig != p->sig || !p->tex) {
					DrawPanel(*p);
					UploadCanvas(*p->canvas, p->tex, p->mipsDirty);
					p->sig = sig;
				}
				p->dirty = false;
				p->nextRedraw = in.timeSec + 0.5;
			}
			if (p->kind == Kind::Capture && p->tbVisible && p->tbDirty) {
				if (!p->tb)
					p->tb = std::make_unique<Canvas>(1000, 120);
				DrawToolbar(*p);
				UploadCanvas(*p->tb, p->tbTex, p->tbMipsDirty);
				p->tbDirty = false;
			}
		}

		bool any = !in.guestFresh;
		for (auto& p : panels_)
			if (p->visible && (p->kind != Kind::Wrist || p->fade > 0.01f))
				any = true;
		for (auto& hs : hands_)
			if (hs.hit.panel >= 0 || hs.grab >= 0)
				any = true;
		wantsComposite_ = any;
		return mask;
	}

	void UpdateWaiting(const OverlayFrameInput& in)
	{
		Panel* w = waitingId_ ? Find(waitingId_) : nullptr;
		if (in.guestFresh) {
			if (w) {
				panels_.erase(std::remove_if(panels_.begin(), panels_.end(), [&](auto& p) { return p->id == waitingId_; }), panels_.end());
				waitingId_ = 0;
			}
			return;
		}
		if (!w) {
			if (!in.headValid)
				return;
			auto p = std::make_unique<Panel>();
			p->id = nextId_++;
			p->kind = Kind::Waiting;
			p->anchor = kWorld;
			p->width = 0.9f;
			p->canvas = std::make_unique<Canvas>(1200, 420);
			p->aspect = 420.f / 1200.f;
			p->local = InFrontOfHead(1.4f, 0.05f);
			waitingId_ = p->id;
			panels_.push_back(std::move(p));
		}
	}

	// ---------------------------------------------------------------------------------
	// Ray casting
	Hit Cast(int hand)
	{
		Hit best;
		const OverlayHandInput& h = in_.hands[hand];
		if (!h.active || !h.aimValid)
			return best;
		P aim = FromXr(h.aim);
		V3 o = aim.p, d = Fwd(aim);
		auto test = [&](const P& pose, float w, float hgt, int id, bool toolbar) {
			P inv = Inverse(pose);
			V3 lo = Rot(inv.q, o - pose.p);
			V3 ld = Rot(inv.q, d);
			if (std::fabs(ld.z) < 1e-5f)
				return;
			float t = -lo.z / ld.z;
			if (t <= 0.f || t > 5.f || t >= best.t)
				return;
			V3 lp = lo + ld * t;
			if (std::fabs(lp.x) > w * 0.5f || std::fabs(lp.y) > hgt * 0.5f)
				return;
			best.panel = id;
			best.toolbar = toolbar;
			best.t = t;
			best.u = lp.x / w + 0.5f;
			best.v = 0.5f - lp.y / hgt;
			best.point = o + d * t;
		};
		for (auto& p : panels_) {
			if (!p->visible)
				continue;
			if (p->kind == Kind::Wrist && (p->fade < 0.5f || (p->anchor == kLeftHand ? 0 : 1) == hand))
				continue;
			test(p->world, p->width, p->width * p->aspect, p->id, false);
			if (p->tbVisible)
				test(p->tbWorld, kToolbarW, kToolbarH, p->id, true);
		}
		return best;
	}

	static int ButtonAt(const std::vector<UiButton>& bs, float x, float y)
	{
		for (auto& b : bs)
			if (CGRectContainsPoint(b.r, CGPointMake(x, y)))
				return b.id;
		return -1;
	}
	static const UiButton* ButtonById(const std::vector<UiButton>& bs, int id)
	{
		for (auto& b : bs)
			if (b.id == id)
				return &b;
		return nullptr;
	}

	CGPoint DesktopPoint(Panel& p, float u, float v)
	{
		CGRect b = CGRectZero;
		if (p.windowID) {
			if (!WindowBounds(p.windowID, b))
				b = p.lastBounds;
		} else if (p.displayID) {
			b = CGDisplayBounds(p.displayID);
		}
		return CGPointMake(b.origin.x + u * b.size.width, b.origin.y + v * b.size.height);
	}

	void UpdateHand(int h, double dt, OverlayHandMask& mask)
	{
		HandState& s = hands_[h];
		const OverlayHandInput& in = in_.hands[h];
		bool trig = in.trigger > (s.trig ? 0.35f : 0.7f);
		bool sq = in.squeeze > (s.sq ? 0.35f : 0.7f);
		bool sec = (in.buttons & VRCM_BTN_SECONDARY_CLICK) != 0;
		bool trigPress = trig && !s.trig, trigRelease = !trig && s.trig;
		bool sqPress = sq && !s.sq, sqRelease = !sq && s.sq;
		bool secPress = sec && !s.secondary, secRelease = !sec && s.secondary;
		s.trig = trig;
		s.sq = sq;
		s.secondary = sec;

		Hit prevHit = s.hit;
		s.hit = s.grab >= 0 ? Hit{} : Cast(h);
		if (s.grab >= 0) {
			// keep the ray on the grabbed panel for the laser
			s.hit = Cast(h);
			if (s.hit.panel != s.grab)
				s.hit = Hit{};
		}
		Panel* hp = s.hit.panel >= 0 ? Find(s.hit.panel) : nullptr;

		// hover bookkeeping (UI redraws)
		auto setHover = [&](Panel* p, bool toolbar, int button) {
			if (!p)
				return;
			if (toolbar) {
				if (p->tbHover != button) {
					p->tbHover = button;
					p->tbDirty = true;
				}
			} else if (p->hover != button) {
				p->hover = button;
				p->dirty = true;
			}
		};
		if (prevHit.panel >= 0 && (prevHit.panel != s.hit.panel || prevHit.toolbar != s.hit.toolbar))
			setHover(Find(prevHit.panel), prevHit.toolbar, -1);

		// ---- ownership of trigger / grip / B-Y presses ----
		if (trigPress)
			s.trigOwner = hp ? HandState::Overlay : HandState::Game;
		if (sqPress)
			s.sqOwner = hp && hp->grabbable ? HandState::Overlay : HandState::Game;
		if (secPress)
			s.secOwner = hp && hp->kind == Kind::Capture && !s.hit.toolbar ? HandState::Overlay : HandState::Game;

		// ---- grabbing ----
		if (sqPress && s.sqOwner == HandState::Overlay && hp) {
			HandState& o = hands_[1 - h];
			P aim = FromXr(in.aim);
			if (o.grab == hp->id && !o.scaling) {
				s.grab = hp->id;
				s.scaling = true;
				s.scaleD0 = std::max(0.02f, Len(aim.p - FromXr(in_.hands[1 - h].aim).p));
				s.scaleW0 = hp->width;
			} else {
				s.grab = hp->id;
				s.scaling = false;
				s.grabOffset = Compose(Inverse(aim), hp->world);
			}
		}
		if (s.grab >= 0 && (sqRelease || !in.aimValid)) {
			Panel* gp = Find(s.grab);
			HandState& o = hands_[1 - h];
			if (!s.scaling && o.grab == s.grab && o.scaling && gp) {
				// the other hand takes over moving the panel
				o.scaling = false;
				o.grabOffset = Compose(Inverse(FromXr(in_.hands[1 - h].aim)), gp->world);
			}
			if (gp && !s.scaling)
				SetWorld(*gp, gp->world);
			s.grab = -1;
			s.scaling = false;
		}
		if (s.grab >= 0) {
			Panel* gp = Find(s.grab);
			if (!gp) {
				s.grab = -1;
			} else if (s.scaling) {
				float d = Len(FromXr(in.aim).p - FromXr(in_.hands[1 - h].aim).p);
				float nw = std::clamp(s.scaleW0 * d / s.scaleD0, 0.08f, 4.f);
				if (std::fabs(nw - gp->width) > 1e-4f) {
					gp->width = nw;
					ResizeCapture(*gp);
				}
			} else {
				float sy = std::fabs(in.stickY) > 0.25f ? in.stickY : 0.f;
				if (sy != 0.f) {
					V3 pos = s.grabOffset.p;
					float dist = Len(pos);
					float nd = std::clamp(dist * (1.f + sy * 1.4f * (float)dt), 0.12f, 8.f);
					s.grabOffset.p = dist > 1e-4f ? pos * (nd / dist) : pos;
				}
				P world = Compose(FromXr(in.aim), s.grabOffset);
				SetWorld(*gp, world);
				gp->world = world;
				if (gp->kind == Kind::Capture)
					gp->toolbarUntil = in_.timeSec + 1.5;
			}
		}

		// ---- pointing / clicking ----
		if (hp && s.grab < 0) {
			float px = 0, py = 0;
			if (s.hit.toolbar) {
				hp->toolbarUntil = in_.timeSec + 1.5;
				px = s.hit.u * 1000.f;
				py = s.hit.v * 120.f;
				setHover(hp, true, ButtonAt(hp->tbButtons, px, py));
			} else if (hp->kind == Kind::Capture) {
				hp->toolbarUntil = in_.timeSec + 1.5;
			} else if (hp->canvas) {
				px = s.hit.u * hp->canvas->W();
				py = s.hit.v * hp->canvas->H();
				setHover(hp, false, ButtonAt(hp->buttons, px, py));
			}

			if (hp->kind == Kind::Capture && !s.hit.toolbar)
				PointAtCapture(*hp, s, trigPress, trigRelease, secPress, secRelease, in, dt);

			if (trigPress && (s.hit.toolbar || hp->kind != Kind::Capture)) {
				s.pressPanel = hp->id;
				s.pressToolbar = s.hit.toolbar;
				s.pressButton = s.hit.toolbar ? hp->tbHover : hp->hover;
				s.pressTime = in_.timeSec;
			}
			// scrolling lists
			if (hp->kind == Kind::Picker && std::fabs(in.stickY) > 0.3f) {
				pickerScroll_ -= in.stickY * 8.f * (float)dt;
				hp->dirty = true;
			}
		}
		// releasing the mouse even if the ray left the panel
		if ((trigRelease || !hp) && s.mouseDown) {
			PostMouse(kCGEventLeftMouseUp, s.lastMouse, kCGMouseButtonLeft, s.clickCount);
			s.mouseDown = false;
		}
		if ((secRelease || !hp) && s.rightDown) {
			PostMouse(kCGEventRightMouseUp, s.lastMouse, kCGMouseButtonRight);
			s.rightDown = false;
		}

		// held / released UI buttons
		if (s.pressPanel >= 0) {
			Panel* pp = Find(s.pressPanel);
			const auto& bs = pp ? (s.pressToolbar ? pp->tbButtons : pp->buttons) : std::vector<UiButton>{};
			const UiButton* b = ButtonById(bs, s.pressButton);
			bool over = pp && hp == pp && s.hit.toolbar == s.pressToolbar && (s.pressToolbar ? pp->tbHover : pp->hover) == s.pressButton;
			if (b && b->hold) {
				if (pp)
					pp->dirty = true;
				if (over && trig && in_.timeSec - s.pressTime >= kHoldSeconds) {
					Activate(*pp, s.pressToolbar, s.pressButton);
					s.pressPanel = -1;
				} else if (!trig || !over) {
					s.pressPanel = -1;
				}
			} else if (trigRelease) {
				if (b && over)
					Activate(*pp, s.pressToolbar, s.pressButton);
				s.pressPanel = -1;
			}
			if (!trig && s.pressPanel >= 0)
				s.pressPanel = -1;
		}

		if (!trig)
			s.trigOwner = HandState::None;
		if (!sq)
			s.sqOwner = HandState::None;
		if (!sec)
			s.secOwner = HandState::None;

		// ---- what the game must not see ----
		// (re-resolve: a button above may have closed the panel)
		hp = s.hit.panel >= 0 ? Find(s.hit.panel) : nullptr;
		bool pointing = hp != nullptr;
		mask.trigger = s.trigOwner == HandState::Overlay || (pointing && !trig);
		mask.squeeze = s.sqOwner == HandState::Overlay || s.grab >= 0 || (pointing && !sq);
		mask.stick = pointing || s.grab >= 0;
		mask.secondary = s.secOwner == HandState::Overlay || (pointing && hp && hp->kind == Kind::Capture && !sec);
	}

	void PointAtCapture(Panel& p, HandState& s, bool trigPress, bool trigRelease, bool secPress, bool secRelease,
	    const OverlayHandInput& in, double dt)
	{
		int h = (int)(&s - hands_);
		CGPoint pt = DesktopPoint(p, s.hit.u, s.hit.v);
		bool moved = std::fabs(pt.x - s.lastMouse.x) >= 1 || std::fabs(pt.y - s.lastMouse.y) >= 1;
		if (!AccessibilityTrusted(false)) {
			if (trigPress || secPress) {
				AccessibilityTrusted(!axPrompted_);
				axPrompted_ = true;
				Toast("Allow VRonMac in Privacy & Security > Accessibility to click windows.");
			}
			return;
		}
		mousePanel_[h] = p.id;
		if (moved) {
			CGEventType t = s.mouseDown ? kCGEventLeftMouseDragged : s.rightDown ? kCGEventRightMouseDragged : kCGEventMouseMoved;
			PostMouse(t, pt, s.rightDown && !s.mouseDown ? kCGMouseButtonRight : kCGMouseButtonLeft);
			s.lastMouse = pt;
		}
		if (trigPress) {
			bool again = in_.timeSec - s.lastClickTime < 0.4 && std::fabs(pt.x - s.lastClickPoint.x) < 6 &&
			    std::fabs(pt.y - s.lastClickPoint.y) < 6;
			s.clickCount = again ? std::min(3, s.clickCount + 1) : 1;
			s.lastClickTime = in_.timeSec;
			s.lastClickPoint = pt;
			PostMouse(kCGEventLeftMouseDown, pt, kCGMouseButtonLeft, s.clickCount);
			s.mouseDown = true;
			s.lastMouse = pt;
		} else if (trigRelease && s.mouseDown) {
			PostMouse(kCGEventLeftMouseUp, pt, kCGMouseButtonLeft, s.clickCount);
			s.mouseDown = false;
		}
		if (secPress) {
			PostMouse(kCGEventRightMouseDown, pt, kCGMouseButtonRight);
			s.rightDown = true;
		} else if (secRelease && s.rightDown) {
			PostMouse(kCGEventRightMouseUp, pt, kCGMouseButtonRight);
			s.rightDown = false;
		}
		float sy = std::fabs(in.stickY) > 0.2f ? in.stickY : 0.f;
		float sx = std::fabs(in.stickX) > 0.5f ? in.stickX : 0.f;
		if (sy != 0.f || sx != 0.f) {
			s.scrollAccum += 1.0;
			int dy = (int)std::lround(sy * std::fabs(sy) * 1400.0 * dt);
			int dx = (int)std::lround(-sx * std::fabs(sx) * 900.0 * dt);
			if (dy || dx)
				PostScroll(dy, dx);
		}
	}

	void SetWorld(Panel& p, const P& world)
	{
		P a;
		if (AnchorPose(p.anchor, a))
			p.local = Compose(Inverse(a), world);
	}

	// ---------------------------------------------------------------------------------
	// Actions
	void Activate(Panel& p, bool toolbar, int id)
	{
		if (toolbar) {
			switch (id) {
			case T_WORLD:
			case T_LEFT:
			case T_RIGHT:
			case T_HEAD: {
				int anchor = id == T_WORLD ? kWorld : id == T_LEFT ? kLeftHand : id == T_RIGHT ? kRightHand : kHead;
				P a;
				if (anchor != p.anchor && AnchorPose(anchor, a)) {
					p.anchor = anchor;
					p.local = Compose(Inverse(a), p.world);
				}
				break;
			}
			case T_SMALLER:
				p.width = std::max(0.08f, p.width / 1.18f);
				ResizeCapture(p);
				break;
			case T_LARGER:
				p.width = std::min(4.f, p.width * 1.18f);
				ResizeCapture(p);
				break;
			case T_OPACITY:
				p.opacity = p.opacity > 0.9f ? 0.75f : p.opacity > 0.6f ? 0.5f : 1.f;
				break;
			case T_CLOSE:
				ClosePanel(p.id);
				return;
			}
			p.tbDirty = true;
			return;
		}
		switch (id) {
		case B_ADD_WINDOW:
			OpenPicker(false);
			break;
		case B_ADD_DISPLAY:
			OpenPicker(true);
			break;
		case B_TOGGLE:
			hidden_ = !hidden_;
			break;
		case B_BRING: {
			int i = 0, n = 0;
			for (auto& q : panels_)
				if (q->kind == Kind::Capture && q->anchor == kWorld)
					n++;
			for (auto& q : panels_)
				if (q->kind == Kind::Capture && q->anchor == kWorld) {
					float side = (i - (n - 1) * 0.5f) * 0.55f;
					P w = InFrontOfHead(0.8f + 0.02f * i, 0.05f, side);
					w.q = YawFacing((FromXr(in_.head).p - w.p));
					q->local = w;
					i++;
				}
			hidden_ = false;
			break;
		}
		case B_FORCE_QUIT:
			ForceQuitGame();
			break;
		case B_PICK_CLOSE:
			ClosePanel(p.id);
			pickerId_ = 0;
			return;
		case B_PICK_REFRESH:
			RefreshContent();
			break;
		case B_PICK_WINDOWS:
			pickDisplays_ = false;
			pickerScroll_ = 0;
			break;
		case B_PICK_DISPLAYS:
			pickDisplays_ = true;
			pickerScroll_ = 0;
			break;
		default:
			if (id >= B_ROW) {
				int row = id - B_ROW;
				SpawnCapture(row, pickDisplays_);
				ClosePanel(p.id);
				pickerId_ = 0;
				return;
			}
		}
		p.dirty = true;
		if (Panel* w = Find(wristId_))
			w->dirty = true;
	}

	void ClosePanel(int id)
	{
		for (auto& hs : hands_) {
			if (hs.grab == id)
				hs.grab = -1;
			if (hs.pressPanel == id)
				hs.pressPanel = -1;
			if (hs.hit.panel == id)
				hs.hit = Hit{};
		}
		panels_.erase(std::remove_if(panels_.begin(), panels_.end(), [&](auto& p) { return p->id == id; }), panels_.end());
		if (Panel* w = Find(wristId_))
			w->dirty = true;
	}

	void ForceQuitGame()
	{
		std::string name;
		for (char c : in_.guestName)
			if (isalnum((unsigned char)c) || c == ' ' || c == '_' || c == '-')
				name += c;
		if (name.empty())
			name = "VRChat";
		Toast("Force-quitting " + name + "…");
		std::string cmd = "/usr/bin/pkill -9 -f " + ShellQuote(name + "\\.exe") + " >/dev/null 2>&1";
		std::thread([cmd] { system(cmd.c_str()); }).detach();
	}

	// ---------------------------------------------------------------------------------
	// Capture management
	void RefreshContent()
	{
		{
			std::lock_guard<std::mutex> l(contentMutex_);
			contentLoading_ = true;
		}
		[SCShareableContent getShareableContentExcludingDesktopWindows:YES
		                                           onScreenWindowsOnly:YES
		                                             completionHandler:^(SCShareableContent* content, NSError* error) {
			                                             std::lock_guard<std::mutex> l(contentMutex_);
			                                             contentLoading_ = false;
			                                             contentChanged_ = true;
			                                             if (error || !content) {
				                                             contentError_ = error ? error.localizedDescription.UTF8String : "unavailable";
				                                             windows_ = @[];
				                                             displays_ = @[];
				                                             return;
			                                             }
			                                             contentError_.clear();
			                                             pid_t self = getpid();
			                                             NSMutableArray* wins = [NSMutableArray array];
			                                             for (SCWindow* w in content.windows) {
				                                             if (w.windowLayer != 0 || !w.owningApplication)
					                                             continue;
				                                             if (w.owningApplication.processID == self)
					                                             continue;
				                                             if (w.frame.size.width < 120 || w.frame.size.height < 80)
					                                             continue;
				                                             [wins addObject:w];
			                                             }
			                                             [wins sortUsingComparator:^NSComparisonResult(SCWindow* a, SCWindow* b) {
				                                             NSComparisonResult r = [a.owningApplication.applicationName
				                                                 localizedCaseInsensitiveCompare:b.owningApplication.applicationName];
				                                             return r != NSOrderedSame ? r : [(a.title ?: @"") localizedCaseInsensitiveCompare:(b.title ?: @"")];
			                                             }];
			                                             windows_ = wins;
			                                             displays_ = content.displays ?: @[];
		                                             }];
	}

	void OpenPicker(bool displays)
	{
		pickDisplays_ = displays;
		pickerScroll_ = 0;
		RefreshContent();
		Panel* p = pickerId_ ? Find(pickerId_) : nullptr;
		if (!p) {
			auto np = std::make_unique<Panel>();
			np->id = nextId_++;
			np->kind = Kind::Picker;
			np->width = 0.42f;
			np->canvas = std::make_unique<Canvas>(1000, 1100);
			np->aspect = 1100.f / 1000.f;
			pickerId_ = np->id;
			p = np.get();
			panels_.push_back(std::move(np));
		}
		p->anchor = kWorld;
		p->local = InFrontOfHead(0.65f, 0.12f);
		p->dirty = true;
	}

	void SpawnCapture(int row, bool display)
	{
		SCContentFilter* filter = nil;
		std::string title;
		uint32_t windowID = 0;
		CGDirectDisplayID displayID = 0;
		CGSize size;
		{
			std::lock_guard<std::mutex> l(contentMutex_);
			if (display) {
				if (row < 0 || row >= (int)displays_.count)
					return;
				SCDisplay* d = displays_[row];
				filter = [[SCContentFilter alloc] initWithDisplay:d excludingWindows:@[]];
				displayID = d.displayID;
				size = CGSizeMake(d.width, d.height);
				title = Fmt("Display %d", row + 1);
			} else {
				if (row < 0 || row >= (int)windows_.count)
					return;
				SCWindow* w = windows_[row];
				filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:w];
				windowID = w.windowID;
				size = w.frame.size;
				NSString* app = w.owningApplication.applicationName ?: @"";
				title = std::string(app.UTF8String) + (w.title.length ? std::string(" — ") + w.title.UTF8String : "");
			}
		}
		double scale = 2.0;
		if (@available(macOS 14.0, *)) {
			SCShareableContentInfo* info = [SCShareableContent infoForFilter:filter];
			if (info.pointPixelScale > 0)
				scale = info.pointPixelScale;
		}
		auto p = std::make_unique<Panel>();
		p->id = nextId_++;
		p->kind = Kind::Capture;
		p->title = title;
		p->windowID = windowID;
		p->displayID = displayID;
		p->captureScale = scale;
		p->lastBounds = CGRectMake(0, 0, size.width, size.height);
		if (windowID)
			WindowBounds(windowID, p->lastBounds);
		p->aspect = size.width > 0 ? (float)(size.height / size.width) : 0.6f;
		p->width = display ? 1.1f : std::clamp((float)size.width / 1600.f, 0.35f, 0.9f);
		int count = 0;
		for (auto& q : panels_)
			if (q->kind == Kind::Capture)
				count++;
		P w = InFrontOfHead(0.85f, 0.05f, (count % 3 - 1) * 0.12f);
		p->anchor = kWorld;
		p->local = w;
		p->cap = [[VRMCapture alloc] init];
		size_t cw, ch;
		CaptureSize(*p, size, cw, ch);
		[p->cap startWithFilter:filter width:cw height:ch fps:cfg_.captureFps];
		p->toolbarUntil = in_.timeSec + 3.0;
		hidden_ = false;
		printf("[overlay] capturing '%s' at %zux%zu\n", title.c_str(), cw, ch);
		panels_.push_back(std::move(p));
	}

	void CaptureSize(const Panel& p, CGSize points, size_t& w, size_t& h) const
	{
		double pw = points.width * p.captureScale, ph = points.height * p.captureScale;
		double s = std::min(1.0, (double)cfg_.maxCaptureEdge / std::max(1.0, std::max(pw, ph)));
		w = (size_t)std::max(16.0, std::round(pw * s)) & ~(size_t)1;
		h = (size_t)std::max(16.0, std::round(ph * s)) & ~(size_t)1;
	}

	void ResizeCapture(Panel& p) { p.tbDirty = true; }

	void UpdateCaptures()
	{
		std::vector<int> dead;
		for (auto& p : panels_) {
			if (p->kind != Kind::Capture || !p->cap)
				continue;
			if (p->cap.failed) {
				dead.push_back(p->id);
				Toast("Stopped capturing " + p->title + ".");
				continue;
			}
			uint64_t serial = p->capSerial;
			CVPixelBufferRef pb = [p->cap copyLatestNewerThan:p->capSerial serial:&serial];
			if (pb) {
				if (p->pending)
					CVPixelBufferRelease(p->pending);
				p->pending = pb;
				p->capSerial = serial;
				size_t w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb);
				if (w && h)
					p->aspect = (float)h / (float)w;
			}
			// Follow window resizes so the capture stays sharp and clicks land correctly.
			if (p->windowID && in_.timeSec >= p->nextBoundsCheck) {
				p->nextBoundsCheck = in_.timeSec + 1.0;
				CGRect b;
				if (WindowBounds(p->windowID, b)) {
					if (std::fabs(b.size.width - p->lastBounds.size.width) > 2 || std::fabs(b.size.height - p->lastBounds.size.height) > 2) {
						size_t cw, ch;
						CaptureSize(*p, b.size, cw, ch);
						[p->cap resizeTo:cw height:ch];
					}
					p->lastBounds = b;
				}
			}
		}
		for (int id : dead)
			ClosePanel(id);
	}

	// Everything a panel's text depends on, so unchanged panels skip the CoreText redraw.
	std::string Signature(const Panel& p)
	{
		std::string s = Fmt("%d|%d|%d|%d|%.0f|%d|", p.hover, (int)in_.stalledSeconds, in_.guestConnected, in_.guestFresh,
		    in_.guestFps, hidden_);
		if (p.kind == Kind::Wrist) {
			time_t now = time(nullptr);
			s += Fmt("%ld|%d%d|%d%d|%d|%d|%.0f|%d|%.0f|%.0f|%d|", (long)(now / 60), status_.hmdBattery, status_.hmdCharging,
			    status_.macBattery, status_.macCharging || status_.macOnAC, status_.thermal, status_.wifiRssi, status_.wifiTxMbps,
			    status_.streaming, status_.streamMbps, status_.latencyMs, (int)panels_.size());
			s += status_.trackerPhase + "|" + status_.clientName + "|";
			for (auto& t : status_.trackers)
				s += Fmt("%s%d%d%d;", t.serial.c_str(), t.battery, t.charging, t.tracked);
			if (in_.timeSec < toastUntil_)
				s += toast_;
			for (auto& hs : hands_)
				if (hs.pressPanel == p.id)
					s += Fmt("hold%.2f", in_.timeSec - hs.pressTime); // hold progress animates
		} else if (p.kind == Kind::Waiting) {
			s += Fmt("%d|%.0f|%.0f|", (int)(in_.timeSec * 2) % 4, status_.streamMbps, status_.latencyMs) + status_.clientName;
		} else {
			s += Fmt("%.2f", in_.timeSec); // picker: always redraw when asked
		}
		return s;
	}

	// ---------------------------------------------------------------------------------
	// UI drawing
	void DrawPanel(Panel& p)
	{
		switch (p.kind) {
		case Kind::Wrist:
			DrawWrist(p);
			break;
		case Kind::Picker:
			DrawPicker(p);
			break;
		case Kind::Waiting:
			DrawWaiting(p);
			break;
		default:
			break;
		}
	}

	void Button(Panel& p, Canvas& c, std::vector<UiButton>& out, CGRect r, int id, const std::string& label, bool on = false,
	    bool enabled = true, bool hold = false, int hoverId = -2, Rgba tint = kButton, CGFloat fontScale = 0.40)
	{
		int hover = hoverId == -2 ? p.hover : hoverId;
		bool hot = enabled && hover == id;
		Rgba bg = !enabled ? Rgba{ 0.12, 0.115, 0.16, 1 } : on ? kButtonOn : hot ? kButtonHover : tint;
		c.Fill(r, bg, r.size.height * 0.28);
		if (hold && enabled) {
			for (auto& hs : hands_)
				if (hs.pressPanel == p.id && hs.pressButton == id) {
					float f = std::clamp((float)((in_.timeSec - hs.pressTime) / kHoldSeconds), 0.f, 1.f);
					CGRect pr = r;
					pr.size.width *= f;
					c.Fill(pr, Rgba{ 1.0, 0.44, 0.52, 0.55 }, r.size.height * 0.28);
				}
		}
		CGFloat fs = r.size.height * fontScale;
		c.Text(label, CGRectGetMidX(r), CGRectGetMidY(r) + fs * 0.42, fs, true, enabled ? kText : kTextDim, 1, r.size.width - 12);
		if (enabled)
			out.push_back({ r, id, hold });
	}

	static std::string BatteryText(int pct, bool charging)
	{
		if (pct < 0)
			return "—";
		return Fmt("%d%%%s", pct, charging ? " ⚡" : "");
	}
	static Rgba BatteryColor(int pct)
	{
		return pct < 0 ? kTextDim : pct <= 15 ? kBad : pct <= 30 ? kWarn : kGood;
	}

	void DrawWrist(Panel& p)
	{
		Canvas& c = *p.canvas;
		c.Clear();
		p.buttons.clear();
		const CGFloat W = c.W(), H = c.H(), m = 26;
		c.Fill(CGRectMake(0, 0, W, H), kPanel, 46);
		c.Stroke(CGRectMake(0, 0, W, H), Rgba{ 1, 1, 1, 0.08 }, 46, 3);

		// Time + game state
		time_t now = time(nullptr);
		struct tm lt;
		localtime_r(&now, &lt);
		char clock[16];
		strftime(clock, sizeof(clock), "%H:%M", &lt);
		c.Text(clock, m + 6, 92, 78, true, kText);

		std::string game;
		Rgba gameColor = kTextDim;
		if (in_.stalledSeconds > 0) {
			game = Fmt("Game frozen · %ds", (int)in_.stalledSeconds);
			gameColor = kBad;
		} else if (in_.guestFresh) {
			game = Fmt("%s · %.0f fps", in_.guestName.empty() ? "Game" : in_.guestName.c_str(), in_.guestFps);
			gameColor = in_.guestFps >= 30 ? kGood : in_.guestFps >= 18 ? kWarn : kBad;
		} else if (in_.guestConnected) {
			game = "Game connected";
		} else {
			game = "No game running";
		}
		c.Text(game, W - m - 6, 58, 30, true, gameColor, 2, 520);
		std::string sub;
		if (status_.streaming && status_.latencyMs >= 0)
			sub = Fmt("Stream %.0f Mbps · %.0f ms", status_.streamMbps, status_.latencyMs);
		else if (!status_.clientName.empty())
			sub = status_.clientName;
		else
			sub = "Headset stream idle";
		c.Text(sub, W - m - 6, 96, 25, false, kTextDim, 2, 520);

		// Battery row
		CGFloat y = 128;
		c.Fill(CGRectMake(m, y, W - 2 * m, 132), kPanelHi, 26);
		struct Chip {
			std::string label;
			int pct;
			bool charging;
			bool dim;
		};
		std::vector<Chip> chips;
		chips.push_back({ "Headset", status_.hmdKnown ? status_.hmdBattery : -1, status_.hmdCharging, false });
		if (status_.macBattery >= 0)
			chips.push_back({ "Mac", status_.macBattery, status_.macCharging || status_.macOnAC, false });
		for (auto& t : status_.trackers) {
			std::string tail = t.serial.size() > 4 ? t.serial.substr(t.serial.size() - 4) : t.serial;
			chips.push_back({ (t.reference ? "Ref " : "Tracker ") + tail, t.battery, t.charging, !t.tracked });
			if (chips.size() >= 6)
				break;
		}
		int n = (int)chips.size();
		CGFloat cw = (W - 2 * m - 20) / std::max(1, n);
		for (int i = 0; i < n; i++) {
			CGFloat cx = m + 10 + cw * i + cw / 2;
			c.Text(chips[i].label, cx, y + 44, 22, false, chips[i].dim ? kTextDim : kTextDim, 1, cw - 8);
			c.Text(BatteryText(chips[i].pct, chips[i].charging), cx, y + 98, 40, true,
			    chips[i].dim ? kTextDim : BatteryColor(chips[i].pct), 1, cw - 8);
		}

		// Network / system line
		y = 296;
		std::string net = status_.wifi ? Fmt("Wi-Fi %d dBm · %.0f Mbps link", status_.wifiRssi, status_.wifiTxMbps) : "Wi-Fi off";
		Rgba netColor = !status_.wifi ? kWarn : status_.wifiRssi >= -60 ? kText : status_.wifiRssi >= -70 ? kWarn : kBad;
		c.Text(net, m + 8, y, 27, false, netColor, 0, W * 0.55);
		std::string sys;
		Rgba sysColor = kTextDim;
		if (status_.thermal >= 2) {
			sys = status_.thermal >= 3 ? "Mac thermal: critical" : "Mac thermal: hot";
			sysColor = status_.thermal >= 3 ? kBad : kWarn;
		} else if (status_.trackersRunning) {
			sys = "Trackers: " + status_.trackerPhase;
		} else {
			sys = "Trackers off";
		}
		c.Text(sys, W - m - 8, y, 27, false, sysColor, 2, W * 0.42);

		// Toast / hint
		y = 344;
		if (!toast_.empty() && in_.timeSec < toastUntil_)
			c.Text(toast_, W / 2, y, 24, false, kAccent, 1, W - 2 * m);
		else
			c.Text("Point with your other hand · trigger to press", W / 2, y, 22, false, Rgba{ 0.5, 0.48, 0.6, 1 }, 1, W - 2 * m);

		// Buttons
		CGFloat by = 376, bh = 88, gap = 14;
		int captures = 0;
		for (auto& q : panels_)
			if (q->kind == Kind::Capture)
				captures++;
		CGFloat bw = (W - 2 * m - 2 * gap) / 3;
		Button(p, c, p.buttons, CGRectMake(m, by, bw, bh), B_ADD_WINDOW, "+ Window");
		Button(p, c, p.buttons, CGRectMake(m + bw + gap, by, bw, bh), B_ADD_DISPLAY, "+ Display");
		Button(p, c, p.buttons, CGRectMake(m + 2 * (bw + gap), by, bw, bh), B_TOGGLE,
		    hidden_ ? Fmt("Show (%d)", captures) : Fmt("Hide (%d)", captures), hidden_, captures > 0);
		by += bh + gap;
		bool canQuit = in_.stalledSeconds >= 15;
		CGFloat bw2 = (W - 2 * m - gap) / 2;
		Button(p, c, p.buttons, CGRectMake(m, by, bw2, bh), B_BRING, "Bring panels here", false, captures > 0);
		Button(p, c, p.buttons, CGRectMake(m + bw2 + gap, by, bw2, bh), B_FORCE_QUIT,
		    canQuit ? "Hold: force-quit game" : in_.stalledSeconds > 0 ? "Saving freeze logs…" : "Force-quit (if frozen)", false, canQuit,
		    true, -2, Rgba{ 0.36, 0.14, 0.20, 1 });
	}

	void DrawPicker(Panel& p)
	{
		Canvas& c = *p.canvas;
		c.Clear();
		p.buttons.clear();
		const CGFloat W = c.W(), H = c.H(), m = 34;
		c.Fill(CGRectMake(0, 0, W, H), kPanel, 44);
		c.Stroke(CGRectMake(0, 0, W, H), Rgba{ 1, 1, 1, 0.08 }, 44, 3);
		c.Text(pickDisplays_ ? "Add a display" : "Add a window", m, 82, 46, true, kText);
		Button(p, c, p.buttons, CGRectMake(W - m - 150, 34, 150, 66), B_PICK_CLOSE, "Close");
		Button(p, c, p.buttons, CGRectMake(m, 120, 220, 66), B_PICK_WINDOWS, "Windows", !pickDisplays_);
		Button(p, c, p.buttons, CGRectMake(m + 234, 120, 220, 66), B_PICK_DISPLAYS, "Displays", pickDisplays_);
		Button(p, c, p.buttons, CGRectMake(W - m - 190, 120, 190, 66), B_PICK_REFRESH, "Refresh");

		std::vector<std::pair<std::string, std::string>> rows;
		std::string err;
		bool loading;
		{
			std::lock_guard<std::mutex> l(contentMutex_);
			loading = contentLoading_;
			err = contentError_;
			if (pickDisplays_) {
				int i = 0;
				for (SCDisplay* d in displays_)
					rows.push_back({ Fmt("Display %d", ++i), Fmt("%ld × %ld", (long)d.width, (long)d.height) });
			} else {
				for (SCWindow* w in windows_) {
					NSString* app = w.owningApplication.applicationName ?: @"?";
					rows.push_back({ app.UTF8String, w.title.length ? w.title.UTF8String : "(untitled)" });
				}
			}
		}
		CGFloat top = 214, rowH = 100;
		int visible = (int)((H - top - 30) / rowH);
		int maxScroll = std::max(0, (int)rows.size() - visible);
		pickerScroll_ = std::clamp(pickerScroll_, 0.f, (float)maxScroll);
		int first = (int)pickerScroll_;
		if (!err.empty()) {
			c.Text("Screen capture isn't available.", W / 2, top + 80, 32, true, kWarn, 1, W - 2 * m);
			c.Text("Allow VRonMac in Privacy & Security > Screen & System Audio Recording,", W / 2, top + 130, 24, false, kTextDim, 1, W - 2 * m);
			c.Text("then press Refresh.", W / 2, top + 166, 24, false, kTextDim, 1, W - 2 * m);
		} else if (rows.empty()) {
			c.Text(loading ? "Looking for windows…" : "Nothing to show.", W / 2, top + 80, 30, false, kTextDim, 1);
		}
		for (int i = first; i < (int)rows.size() && i < first + visible; i++) {
			CGRect r = CGRectMake(m, top + (i - first) * rowH, W - 2 * m, rowH - 12);
			int id = B_ROW + i;
			bool hot = p.hover == id;
			c.Fill(r, hot ? kButtonHover : kButton, 22);
			c.Text(rows[i].first, r.origin.x + 26, r.origin.y + 40, 27, true, kText, 0, r.size.width - 52);
			c.Text(rows[i].second, r.origin.x + 26, r.origin.y + 74, 23, false, kTextDim, 0, r.size.width - 52);
			p.buttons.push_back({ r, id });
		}
		if (maxScroll > 0) {
			CGFloat trackH = H - top - 30, barH = std::max<CGFloat>(60, trackH * visible / rows.size());
			CGFloat barY = top + (trackH - barH) * (pickerScroll_ / maxScroll);
			c.Fill(CGRectMake(W - 18, barY, 8, barH), Rgba{ 1, 1, 1, 0.25 }, 4);
		}
		std::lock_guard<std::mutex> l(contentMutex_);
		contentChanged_ = false;
	}

	void DrawWaiting(Panel& p)
	{
		Canvas& c = *p.canvas;
		c.Clear();
		p.buttons.clear();
		const CGFloat W = c.W(), H = c.H();
		c.Fill(CGRectMake(0, 0, W, H), Rgba{ 0.06, 0.055, 0.09, 0.78 }, 60);
		c.Text("VRonMac", W / 2, 110, 64, true, kText, 1);
		std::string line;
		Rgba col = kTextDim;
		if (in_.stalledSeconds > 0) {
			line = Fmt("The game stopped sending frames %d s ago", (int)in_.stalledSeconds);
			col = kWarn;
		} else if (in_.guestConnected) {
			line = "Game connected — loading…";
			col = kAccent;
		} else {
			line = "Waiting for the game";
		}
		// small animated dots
		int dots = (int)(in_.timeSec * 2) % 4;
		if (!in_.guestConnected && in_.stalledSeconds <= 0)
			line += std::string(dots, '.');
		c.Text(line, W / 2, 196, 38, false, col, 1, W - 80);
		std::string hint = in_.stalledSeconds >= 15 ? "Turn your wrist to open the overlay — you can force-quit the game there."
		                                             : "Turn your wrist towards you to open the overlay.";
		c.Text(hint, W / 2, 286, 28, false, Rgba{ 0.55, 0.53, 0.66, 1 }, 1, W - 80);
		if (status_.streaming && status_.latencyMs >= 0)
			c.Text(Fmt("%s · %.0f Mbps · %.0f ms", status_.clientName.c_str(), status_.streamMbps, status_.latencyMs), W / 2, 350, 24,
			    false, Rgba{ 0.45, 0.43, 0.55, 1 }, 1, W - 80);
		p.nextRedraw = in_.timeSec + 0.5;
	}

	void DrawToolbar(Panel& p)
	{
		Canvas& c = *p.tb;
		c.Clear();
		p.tbButtons.clear();
		const CGFloat W = c.W(), H = c.H();
		c.Fill(CGRectMake(0, 0, W, H), kPanel, 40);
		struct B {
			int id;
			const char* label;
			bool on;
			CGFloat w;
		};
		std::string op = Fmt("%d%%", (int)std::lround(p.opacity * 100));
		B bs[] = { { T_WORLD, "World", p.anchor == kWorld, 132 }, { T_LEFT, "L hand", p.anchor == kLeftHand, 132 },
			{ T_RIGHT, "R hand", p.anchor == kRightHand, 132 }, { T_HEAD, "Head", p.anchor == kHead, 112 },
			{ T_SMALLER, "−", false, 76 }, { T_LARGER, "+", false, 76 }, { T_OPACITY, op.c_str(), false, 120 },
			{ T_CLOSE, "✕", false, 76 } };
		CGFloat total = 0, gap = 10;
		for (auto& b : bs)
			total += b.w + gap;
		CGFloat x = (W - total + gap) / 2;
		for (auto& b : bs) {
			CGRect r = CGRectMake(x, 14, b.w, H - 28);
			Button(p, c, p.tbButtons, r, b.id, b.label, b.on, true, false, p.tbHover,
			    b.id == T_CLOSE ? Rgba{ 0.36, 0.14, 0.20, 1 } : kButton, 0.34);
			x += b.w + gap;
			if (b.id == T_HEAD || b.id == T_LARGER)
				x += 14;
		}
	}

	// ---------------------------------------------------------------------------------
	// Rendering
	struct Item {
		float dist;
		M4 model;
		id<MTLTexture> tex;
		int mode;
		float color[4];
		float opacity;
		float radius;
		float aspect;
	};

	void AddLaser(std::vector<Item>& items, V3 a, V3 b, V3 eye, const float color[4])
	{
		V3 axis = b - a;
		float len = Len(axis);
		if (len < 1e-3f)
			return;
		V3 mid = (a + b) * 0.5f;
		V3 side = Norm(Cross(axis, eye - mid)) * 0.0022f;
		V3 Y = axis;
		V3 Z = Norm(Cross(side, Y));
		Item it{};
		it.dist = Len(mid - eye);
		it.model.m[0] = side.x, it.model.m[1] = side.y, it.model.m[2] = side.z;
		it.model.m[4] = Y.x, it.model.m[5] = Y.y, it.model.m[6] = Y.z;
		it.model.m[8] = Z.x, it.model.m[9] = Z.y, it.model.m[10] = Z.z;
		it.model.m[12] = mid.x, it.model.m[13] = mid.y, it.model.m[14] = mid.z, it.model.m[15] = 1;
		it.tex = dummy_;
		it.mode = 2;
		memcpy(it.color, color, sizeof(it.color));
		it.opacity = 1;
		items.push_back(it);
	}

	bool RenderImpl(void* const targets[2], const OverlayEyeView views[2], bool showGuest)
	{
		id<MTLCommandBuffer> cb = [queue_ commandBuffer];
		std::vector<CVMetalTextureRef> holds;
		std::vector<CVPixelBufferRef> pbs;

		// Bring new capture frames in (mipmapped copies keep text from shimmering at a distance)
		id<MTLBlitCommandEncoder> blit = nil;
		auto Blit = [&]() {
			if (!blit)
				blit = [cb blitCommandEncoder];
			return blit;
		};
		for (auto& p : panels_) {
			if (p->pending) {
				CVPixelBufferRef pb = p->pending;
				p->pending = nullptr;
				size_t w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb);
				CVMetalTextureRef cvt = nullptr;
				if (texCache_ && CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, texCache_, pb, nullptr,
				                     MTLPixelFormatBGRA8Unorm, w, h, 0, &cvt) == kCVReturnSuccess && cvt) {
					id<MTLTexture> src = CVMetalTextureGetTexture(cvt);
					if (!p->tex || p->tex.width != w || p->tex.height != h)
						p->tex = MakeTexture((uint32_t)w, (uint32_t)h, MTLPixelFormatBGRA8Unorm, true, MTLStorageModePrivate);
					if (src && p->tex) {
						[Blit() copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
						                 sourceSize:MTLSizeMake(w, h, 1) toTexture:p->tex destinationSlice:0
						           destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
						p->mipsDirty = true;
					}
					holds.push_back(cvt);
				}
				pbs.push_back(pb);
			}
			if (p->mipsDirty && p->tex) {
				[Blit() generateMipmapsForTexture:p->tex];
				p->mipsDirty = false;
			}
			if (p->tbMipsDirty && p->tbTex) {
				[Blit() generateMipmapsForTexture:p->tbTex];
				p->tbMipsDirty = false;
			}
		}
		if (blit)
			[blit endEncoding];

		// Draw list (eye-independent), back to front from the head
		V3 head = in_.headValid ? FromXr(in_.head).p : V3{};
		std::vector<Item> items;
		for (auto& p : panels_) {
			if (!p->visible || !p->tex)
				continue;
			float alpha = p->opacity * (p->kind == Kind::Wrist ? p->fade : 1.f);
			if (alpha <= 0.01f)
				continue;
			float h = p->width * p->aspect;
			Item it{};
			it.dist = Len(p->world.p - head);
			it.model = Model(p->world, p->width, h);
			it.tex = p->tex;
			it.mode = p->kind == Kind::Capture ? 0 : 1;
			it.opacity = alpha;
			it.radius = p->kind == Kind::Capture ? 0.012f / std::max(h, 1e-3f) : 0.f;
			it.aspect = 1.f / std::max(p->aspect, 1e-3f);
			items.push_back(it);
			if (p->kind == Kind::Capture && p->tbVisible && p->tbTex) {
				Item tb{};
				tb.dist = it.dist - 0.001f;
				tb.model = Model(p->tbWorld, kToolbarW, kToolbarH);
				tb.tex = p->tbTex;
				tb.mode = 1;
				tb.opacity = 1;
				items.push_back(tb);
			}
		}
		std::sort(items.begin(), items.end(), [](const Item& a, const Item& b) { return a.dist > b.dist; });

		// Hand markers and aiming rays. In the waiting room nothing else shows where your hands are;
		// in-game the game draws them, so only the pointing hand gets a faint ray while the wrist
		// widget (or the picker) is open.
		Panel* wristP = Find(wristId_);
		bool wristOpen = wristP && wristP->visible && wristP->fade > 0.3f;
		int wristHand = wristP && wristP->anchor == kLeftHand ? 0 : 1;
		bool waiting = waitingId_ != 0;
		for (int h = 0; h < 2; h++) {
			const OverlayHandInput& in = in_.hands[h];
			if (!in.active || !in.aimValid)
				continue;
			P aim = FromXr(in.aim);
			if (waiting && in.gripValid) {
				P g = FromXr(in.grip);
				g.q = YawFacing(head - g.p);
				Item it{};
				it.model = Model(g, 0.045f, 0.045f);
				it.tex = dummy_;
				it.mode = 3;
				float c[4] = { 0.62f, 0.55f, 1.0f, 0.75f };
				memcpy(it.color, c, sizeof(c));
				it.opacity = 1;
				items.push_back(it);
			}
			bool aimingAid = waiting || (wristOpen && h != wristHand) || pickerId_ != 0;
			if (hands_[h].hit.panel < 0 && aimingAid) {
				float rc[4] = { 0.80f, 0.76f, 1.0f, 0.28f };
				V3 a = aim.p + Fwd(aim) * 0.02f;
				V3 b = aim.p + Fwd(aim) * 0.45f;
				AddLaser(items, a, b, head, rc);
				P tip = aim;
				tip.p = b;
				tip.q = YawFacing(head - b);
				Item it{};
				it.model = Model(tip, 0.008f, 0.008f);
				it.tex = dummy_;
				it.mode = 3;
				float dc[4] = { 0.85f, 0.80f, 1.0f, 0.5f };
				memcpy(it.color, dc, sizeof(dc));
				it.opacity = 1;
				items.push_back(it);
			}
		}

		// lasers + cursors on top
		for (int h = 0; h < 2; h++) {
			const HandState& s = hands_[h];
			if (s.hit.panel < 0)
				continue;
			const OverlayHandInput& in = in_.hands[h];
			V3 a = FromXr(in.aim).p;
			bool pressing = s.trig;
			float lc[4] = { 0.80f, 0.76f, 1.0f, pressing ? 0.85f : 0.45f };
			AddLaser(items, a + Fwd(FromXr(in.aim)) * 0.02f, s.hit.point, head, lc);
			Panel* p = Find(s.hit.panel);
			if (p) {
				P dot = s.hit.toolbar ? p->tbWorld : p->world;
				dot.p = s.hit.point + Normal(dot) * 0.002f;
				Item it{};
				it.dist = 0;
				it.model = Model(dot, 0.011f, 0.011f);
				it.tex = dummy_;
				it.mode = 3;
				float dc[4] = { pressing ? 0.72f : 1.f, pressing ? 0.64f : 1.f, 1.f, 0.95f };
				memcpy(it.color, dc, sizeof(dc));
				it.opacity = 1;
				items.push_back(it);
			}
		}

		for (int e = 0; e < 2; e++) {
			id<MTLTexture> target = (__bridge id<MTLTexture>)targets[e];
			if (!target)
				continue;
			MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
			rp.colorAttachments[0].texture = target;
			rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
			rp.colorAttachments[0].storeAction = MTLStoreActionStore;
			id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];

			P eye = FromXr(views[e].pose);
			const XrFovf& f = views[e].fov;
			WarpU wu{};
			M3 rt = ToM3(eye.q);
			bool haveGuest = showGuest && guest_[e];
			if (haveGuest) {
				M3 rg = ToM3(guestPose_[e].q);
				float* rows[3] = { wu.r0, wu.r1, wu.r2 };
				for (int i = 0; i < 3; i++)
					for (int j = 0; j < 3; j++) {
						float s = 0;
						for (int k = 0; k < 3; k++)
							s += rg.m[k][i] * rt.m[k][j];
						rows[i][j] = s;
					}
				const XrFovf& gf = guestFov_[e];
				wu.srcTan[0] = std::tan(gf.angleLeft), wu.srcTan[1] = std::tan(gf.angleRight);
				wu.srcTan[2] = std::tan(gf.angleUp), wu.srcTan[3] = std::tan(gf.angleDown);
			}
			float* trows[3] = { wu.t0, wu.t1, wu.t2 };
			for (int i = 0; i < 3; i++)
				for (int j = 0; j < 3; j++)
					trows[i][j] = rt.m[i][j];
			wu.tgtTan[0] = std::tan(f.angleLeft), wu.tgtTan[1] = std::tan(f.angleRight);
			wu.tgtTan[2] = std::tan(f.angleUp), wu.tgtTan[3] = std::tan(f.angleDown);
			wu.eyePos[0] = eye.p.x, wu.eyePos[1] = eye.p.y, wu.eyePos[2] = eye.p.z;
			wu.flags[0] = haveGuest ? 1 : 0;

			[enc setRenderPipelineState:warp_];
			[enc setFragmentBytes:&wu length:sizeof(wu) atIndex:0];
			[enc setFragmentTexture:haveGuest ? guest_[e] : dummy_ atIndex:0];
			[enc setFragmentSamplerState:sampler_ atIndex:0];
			[enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];

			if (!items.empty()) {
				M4 vp = Mul(Projection(f), Model(Inverse(eye), 1, 1));
				[enc setRenderPipelineState:quad_];
				[enc setFragmentSamplerState:sampler_ atIndex:0];
				for (auto& it : items) {
					QuadU qu{};
					M4 mvp = Mul(vp, it.model);
					memcpy(qu.mvp, mvp.m, sizeof(qu.mvp));
					memcpy(qu.color, it.color, sizeof(qu.color));
					qu.params[0] = (float)it.mode;
					qu.params[1] = it.opacity;
					qu.params[2] = it.radius;
					qu.params[3] = it.aspect;
					[enc setVertexBytes:&qu length:sizeof(qu) atIndex:0];
					[enc setFragmentBytes:&qu length:sizeof(qu) atIndex:0];
					[enc setFragmentTexture:it.tex ?: dummy_ atIndex:0];
					[enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
				}
			}
			[enc endEncoding];
		}
		[cb commit];
		[cb waitUntilCompleted];
		for (auto t : holds)
			CFRelease(t);
		for (auto pb : pbs)
			CVPixelBufferRelease(pb);
		if (texCache_)
			CVMetalTextureCacheFlush(texCache_, 0);
		return cb.status == MTLCommandBufferStatusCompleted;
	}

	// ---------------------------------------------------------------------------------
	id<MTLDevice> dev_;
	id<MTLCommandQueue> queue_;
	MTLPixelFormat fmt_;
	id<MTLRenderPipelineState> warp_ = nil, quad_ = nil;
	id<MTLSamplerState> sampler_ = nil;
	id<MTLTexture> dummy_ = nil;
	CVMetalTextureCacheRef texCache_ = nullptr;

	id<MTLTexture> guest_[2] = { nil, nil };
	P guestPose_[2];
	XrFovf guestFov_[2] = {};

	Config cfg_;
	StatusPoller poller_;
	Status status_;
	OverlayFrameInput in_;
	std::vector<std::unique_ptr<Panel>> panels_;
	HandState hands_[2];
	int mousePanel_[2] = { -1, -1 };
	int nextId_ = 1, wristId_ = 0, pickerId_ = 0, waitingId_ = 0;
	bool hidden_ = false, wantsComposite_ = true, wristHeld_ = false, axPrompted_ = false;
	bool lastStalled_ = false;
	int lastStalledWhole_ = 0;
	std::string toast_;
	double toastUntil_ = 0;

	std::mutex contentMutex_;
	NSArray<SCWindow*>* windows_ = @[];
	NSArray<SCDisplay*>* displays_ = @[];
	std::string contentError_;
	bool contentLoading_ = false, contentChanged_ = false;
	bool pickDisplays_ = false;
	float pickerScroll_ = 0;
};

} // namespace

std::unique_ptr<OverlaySystem> OverlaySystem::Create(void* mtlDevice, void* mtlQueue, int64_t targetFormat)
{
	auto o = std::make_unique<OverlayImpl>((__bridge id<MTLDevice>)mtlDevice, (__bridge id<MTLCommandQueue>)mtlQueue,
	    (MTLPixelFormat)targetFormat);
	if (!o->Init())
		return nullptr;
	return o;
}
