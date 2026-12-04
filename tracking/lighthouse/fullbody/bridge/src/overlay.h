// VRonMac overlay: wrist widget, status, and desktop/window panels composited by the bridge.
//
// The bridge normally forwards the game's eye images with the pose they were rendered at. When an
// overlay is visible (or no game frames are arriving), the bridge instead composites each host
// frame itself: the newest game image is rotationally re-projected to the current head pose, then
// the overlay quads are drawn on top at the current pose. That keeps panels and text steady at the
// headset rate even when the game runs at 20-30 fps.
#pragma once

#include <openxr/openxr.h>

#include <cstdint>
#include <memory>
#include <string>

struct OverlayHandInput {
	bool active = false, aimValid = false, gripValid = false;
	XrPosef aim{ { 0, 0, 0, 1 }, { 0, 0, 0 } };
	XrPosef grip{ { 0, 0, 0, 1 }, { 0, 0, 0 } };
	float trigger = 0, squeeze = 0, stickX = 0, stickY = 0;
	uint32_t buttons = 0; // VrcmButton bits
};

struct OverlayFrameInput {
	double timeSec = 0;   // monotonic seconds
	bool headValid = false;
	XrPosef head{ { 0, 0, 0, 1 }, { 0, 0, 0 } };
	OverlayHandInput hands[2]; // 0 left, 1 right

	// Game state for the wrist widget / waiting screen
	bool guestConnected = false;
	bool guestRunning = false;
	bool guestFresh = false;     // a recent game frame is available to show
	std::string guestName;
	double guestFps = 0;
	double stalledSeconds = 0;   // > 0 when a running game stopped delivering frames
};

struct OverlayHandMask {
	bool trigger = false, squeeze = false, stick = false, secondary = false;
	bool any() const { return trigger || squeeze || stick || secondary; }
};

// Inputs the overlay is consuming this frame; the bridge hides them from the game.
struct OverlayMask {
	OverlayHandMask hand[2];
};

struct OverlayEyeView {
	XrPosef pose;
	XrFovf fov;
};

class OverlaySystem {
public:
	// mtlDevice / mtlQueue: id<MTLDevice> / id<MTLCommandQueue>. targetFormat: MTLPixelFormat of the
	// swapchain images RenderEyes() draws into.
	static std::unique_ptr<OverlaySystem> Create(void* mtlDevice, void* mtlQueue, int64_t targetFormat);
	virtual ~OverlaySystem() = default;

	// Once per host frame, before the TICK is sent. Returns which hands the overlay is using.
	virtual OverlayMask Update(const OverlayFrameInput& in) = 0;
	// True when this frame should be composited by the bridge (something visible, or no game).
	virtual bool WantsComposite() const = 0;
	// Newest game image for an eye (RGBA8, sRGB-encoded) and the pose it was rendered with.
	virtual bool UploadGuest(int eye, const uint8_t* rgba, uint32_t w, uint32_t h, uint32_t stride,
	    const XrPosef& pose, const XrFovf& fov) = 0;
	// targets: id<MTLTexture> per eye. Blocks until the GPU has finished.
	virtual bool RenderEyes(void* const targets[2], const OverlayEyeView views[2], bool showGuest) = 0;
};
