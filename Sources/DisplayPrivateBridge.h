#ifndef DisplayPrivateBridge_h
#define DisplayPrivateBridge_h

#import <CoreGraphics/CoreGraphics.h>
#include <stdbool.h>
#include <stdint.h>

CG_EXTERN CGError CGSConfigureDisplayEnabled(CGDisplayConfigRef __nullable config, CGDirectDisplayID display, bool enabled);
CG_EXTERN CGError CGSGetDisplayList(uint32_t maxDisplays, CGDirectDisplayID * __nullable displayList, uint32_t * __nullable displayCount);
CG_EXTERN CGError CGSGetCurrentDisplayMode(CGDirectDisplayID display, int32_t * __nonnull modeNum);
CG_EXTERN CGError CGSGetNumberOfDisplayModes(CGDirectDisplayID display, int32_t * __nonnull nModes);
CG_EXTERN CGError CGSGetDisplayModeDescriptionOfLength(CGDirectDisplayID display, int32_t idx, void * __nonnull mode, int32_t length);
CG_EXTERN CGError CGSConfigureDisplayMode(CGDisplayConfigRef __nullable config, CGDirectDisplayID display, int32_t modeNum);

// Apple Silicon SkyLight real-time output pixel-encoding / dynamic-range link control (HDMI YCbCr -> RGB 10-bit Full!)
typedef struct {
    uint32_t bitDepth;      // 8, 10, 12
    uint32_t range;         // 0 = Limited (16-235), 1 = Full (0-255)
    uint32_t eotf;          // 0 = SDR, 1 = HLG, 2 = HDR10 (PQ)
    uint32_t pixelEncoding; // 0 = RGB, 1 = YCbCr 4:4:4, 2 = YCbCr 4:2:2, 3 = YCbCr 4:2:0
} SLSLinkDescription;

CG_EXTERN void CGDisplayForceToGray(bool forceToGray);
CG_EXTERN bool CGDisplayUsesForceToGray(void);

// SymbolicHotKey management (for native F1/F2 / VK 144/145 / F14/F15 brightness key routing)
CG_EXTERN CGError CGSSetSymbolicHotKeyEnabled(int32_t hotKey, bool isEnabled);
CG_EXTERN bool CGSIsSymbolicHotKeyEnabled(int32_t hotKey);

#endif /* DisplayPrivateBridge_h */
