#pragma once

#include <wincodec.h>

namespace tv {
#if defined(__MINGW32__)
// Some MinGW versions lack the SDK's enum name for HighQualityCubic.
inline constexpr auto kIconScaling = static_cast<WICBitmapInterpolationMode>(0x4);
#else
inline constexpr auto kIconScaling = WICBitmapInterpolationModeHighQualityCubic;
#endif
}
