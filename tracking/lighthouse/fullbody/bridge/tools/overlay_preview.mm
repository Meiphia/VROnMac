// Offscreen preview of the overlay compositor: renders a few scripted frames to PNG files.
//   clang++ -std=c++17 -fobjc-arc -I../third_party tools/overlay_preview.mm src/overlay.mm -framework ... -o build/overlay-preview
//   build/overlay-preview OUTPUT_DIR
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <Metal/Metal.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include "../src/overlay.h"
#include <cmath>
#include <unistd.h>
#include <string>
#include <vector>

static XrPosef Pose(float qx, float qy, float qz, float qw, float x, float y, float z) { return { { qx, qy, qz, qw }, { x, y, z } }; }

static XrQuaternionf LookQuat(float dx, float dy, float dz) // -Z along (dx,dy,dz), +Y roughly up
{
	float l = std::sqrt(dx * dx + dy * dy + dz * dz);
	float Zx = -dx / l, Zy = -dy / l, Zz = -dz / l;
	float Xx = 0 * Zz - 1 * Zy * 0, Xy, Xz; // X = up x Z
	Xx = 1 * Zz - 0 * Zy; Xy = 0 * Zx - 0 * Zz; Xz = 0 * Zy - 1 * Zx;
	float xl = std::sqrt(Xx * Xx + Xy * Xy + Xz * Xz); Xx /= xl; Xy /= xl; Xz /= xl;
	float Yx = Zy * Xz - Zz * Xy, Yy = Zz * Xx - Zx * Xz, Yz = Zx * Xy - Zy * Xx;
	float m00 = Xx, m01 = Yx, m02 = Zx, m10 = Xy, m11 = Yy, m12 = Zy, m20 = Xz, m21 = Yz, m22 = Zz;
	float tr = m00 + m11 + m22, x, y, z, w;
	if (tr > 0) { float s = std::sqrt(tr + 1) * 2; w = .25f * s; x = (m21 - m12) / s; y = (m02 - m20) / s; z = (m10 - m01) / s; }
	else if (m00 > m11 && m00 > m22) { float s = std::sqrt(1 + m00 - m11 - m22) * 2; w = (m21 - m12) / s; x = .25f * s; y = (m01 + m10) / s; z = (m02 + m20) / s; }
	else if (m11 > m22) { float s = std::sqrt(1 + m11 - m00 - m22) * 2; w = (m02 - m20) / s; x = (m01 + m10) / s; y = .25f * s; z = (m12 + m21) / s; }
	else { float s = std::sqrt(1 + m22 - m00 - m11) * 2; w = (m10 - m01) / s; x = (m02 + m20) / s; y = (m12 + m21) / s; z = .25f * s; }
	return { x, y, z, w };
}

static void Save(id<MTLTexture> t, const std::string& path)
{
	size_t w = t.width, h = t.height;
	std::vector<uint8_t> px(w * h * 4);
	[t getBytes:px.data() bytesPerRow:w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
	CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
	CGContextRef ctx = CGBitmapContextCreate(px.data(), w, h, 8, w * 4, cs, kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big);
	CGImageRef img = CGBitmapContextCreateImage(ctx);
	CFURLRef url = (__bridge CFURLRef)[NSURL fileURLWithPath:[NSString stringWithUTF8String:path.c_str()]];
	CGImageDestinationRef d = CGImageDestinationCreateWithURL(url, (__bridge CFStringRef)UTTypePNG.identifier, 1, nullptr);
	CGImageDestinationAddImage(d, img, nullptr);
	CGImageDestinationFinalize(d);
	CFRelease(d); CGImageRelease(img); CGContextRelease(ctx); CGColorSpaceRelease(cs);
	printf("wrote %s\n", path.c_str());
}

int main(int argc, char** argv)
{
	@autoreleasepool {
		std::string out = argc > 1 ? argv[1] : ".";
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		id<MTLCommandQueue> q = [dev newCommandQueue];
		auto ov = OverlaySystem::Create((__bridge void*)dev, (__bridge void*)q, MTLPixelFormatRGBA8Unorm_sRGB);
		if (!ov) { fprintf(stderr, "overlay init failed\n"); return 1; }
		const uint32_t W = 1200, H = 1200;
		id<MTLTexture> targets[2];
		for (int e = 0; e < 2; e++) {
			MTLTextureDescriptor* d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB width:W height:H mipmapped:NO];
			d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
			d.storageMode = MTLStorageModeShared;
			targets[e] = [dev newTextureWithDescriptor:d];
		}
		XrFovf fov{ -0.85f, 0.85f, 0.85f, -0.85f };
		XrQuaternionf look = LookQuat(0, -0.55f, -1);
		XrPosef head = Pose(look.x, look.y, look.z, look.w, 0, 1.6f, 0);
		OverlayEyeView views[2] = { { head, fov }, { head, fov } };
		void* tp[2] = { (__bridge void*)targets[0], (__bridge void*)targets[1] };

		OverlayFrameInput in;
		in.headValid = true;
		in.head = head;
		double t = 100;

		// 1) waiting room
		for (int i = 0; i < 4; i++) { in.timeSec = t += 0.05; ov->Update(in); }
		ov->RenderEyes(tp, views, false);
		Save(targets[0], out + "/1-waiting.png");

		// 2) a game frame + wrist widget turned towards the face, right hand pointing at it
		std::vector<uint8_t> game(W * H * 4);
		for (uint32_t y = 0; y < H; y++) for (uint32_t x = 0; x < W; x++) {
			uint8_t* p = &game[(y * W + x) * 4];
			bool grid = (x % 100) < 3 || (y % 100) < 3;
			p[0] = grid ? 240 : (uint8_t)(60 + x * 120 / W); p[1] = grid ? 240 : (uint8_t)(90 + y * 100 / H); p[2] = grid ? 240 : 150; p[3] = 255;
		}
		// game rendered 5 degrees to the left of the current pose (tests reprojection)
		XrQuaternionf old = LookQuat(-0.09f, -0.55f, -1);
		for (int e = 0; e < 2; e++)
			ov->UploadGuest(e, game.data(), W, H, W * 4, Pose(old.x, old.y, old.z, old.w, 0, 1.6f, 0), fov);
		in.guestConnected = in.guestRunning = in.guestFresh = true;
		in.guestName = "VRChat";
		in.guestFps = 27;
		// left grip: +X (palm) towards the head, -Z (fingers) up
		in.hands[0].active = in.hands[0].gripValid = in.hands[0].aimValid = true;
		in.hands[0].grip = Pose(0.5f, -0.5f, 0.5f, 0.5f, -0.02f, 1.47f, -0.36f);
		in.hands[0].aim = in.hands[0].grip;
		// right hand aiming at the widget
		XrQuaternionf aim = LookQuat(-0.21f, 0.05f, -0.25f);
		in.hands[1].active = in.hands[1].aimValid = in.hands[1].gripValid = true;
		in.hands[1].aim = Pose(aim.x, aim.y, aim.z, aim.w, 0.18f, 1.33f, -0.12f);
		in.hands[1].grip = in.hands[1].aim;
		for (int i = 0; i < 12; i++) { in.timeSec = t += 0.05; ov->Update(in); }
		ov->RenderEyes(tp, views, true);
		Save(targets[0], out + "/2-wrist.png");
		{
			XrQuaternionf zq = LookQuat(-0.02f, -0.23f, -0.325f);
			XrFovf zf{ -0.15f, 0.15f, 0.15f, -0.15f };
			OverlayEyeView zv[2] = { { Pose(zq.x, zq.y, zq.z, zq.w, 0, 1.6f, 0), zf }, { Pose(zq.x, zq.y, zq.z, zq.w, 0, 1.6f, 0), zf } };
			ov->RenderEyes(tp, zv, true);
			Save(targets[0], out + "/3-wrist-zoom.png");
		}
		printf("composite wanted: %d\n", ov->WantsComposite());

		// 4) press "+ Display" on the widget, then the first row of the picker
		auto press = [&](float px, float py, float pz, float dx, float dy, float dz) {
			XrQuaternionf a = LookQuat(dx, dy, dz);
			in.hands[1].aim = Pose(a.x, a.y, a.z, a.w, px, py, pz);
			in.hands[1].trigger = 0;
			for (int i = 0; i < 3; i++) { in.timeSec = t += 0.02; ov->Update(in); }
			in.hands[1].trigger = 1;
			for (int i = 0; i < 2; i++) { in.timeSec = t += 0.02; ov->Update(in); }
			in.hands[1].trigger = 0;
			for (int i = 0; i < 2; i++) { in.timeSec = t += 0.02; ov->Update(in); }
		};
		press(0.18f, 1.33f, -0.12f, -0.2f, 0.025f, -0.205f);
		for (int i = 0; i < 40; i++) { in.timeSec = t += 0.05; ov->Update(in); usleep(50000); }
		XrQuaternionf fq = LookQuat(0, -0.1f, -1);
		OverlayEyeView fv[2] = { { Pose(fq.x, fq.y, fq.z, fq.w, 0, 1.6f, 0), fov }, { Pose(fq.x, fq.y, fq.z, fq.w, 0, 1.6f, 0), fov } };
		ov->RenderEyes(tp, fv, true);
		Save(targets[0], out + "/4-picker.png");
		press(0.18f, 1.33f, -0.12f, -0.18f, 0.2727f, -0.53f);
		in.hands[1].aim = Pose(0, 0, 0, 1, 0.18f, 1.33f, -0.12f);
		for (int i = 0; i < 40; i++) { in.timeSec = t += 0.05; ov->Update(in); usleep(50000); if (i % 5 == 0) ov->RenderEyes(tp, fv, true); }
		ov->RenderEyes(tp, fv, true);
		Save(targets[0], out + "/5-capture.png");

		// 3) wrist turned away: nothing visible -> direct path
		in.hands[0].grip = Pose(0, 0, 0, 1, -0.02f, 1.47f, -0.36f);
		in.hands[1].aim = Pose(0, 0, 0, 1, 0.18f, 1.33f, -0.12f);
		for (int i = 0; i < 12; i++) { in.timeSec = t += 0.05; ov->Update(in); }
		printf("composite wanted after turning away: %d\n", ov->WantsComposite());
	}
	return 0;
}
