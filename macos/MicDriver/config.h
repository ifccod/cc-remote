// BlackHole v0.7.3（fd80bb0，GPL-3.0）的编译参数。BlackHole.c 保持上游原样，改动只放这里。
// 对外只有一个麦克风；写入口是隐藏的输出设备，CC 远程按 UID CCRemoteMic_2_UID 找到它并播放。
#define kDriver_Name "CCRemoteMic"
#define kPlugIn_BundleID "com.ifccod.lanremote.mic"
#define kPlugIn_Icon "none.icns"
#define kManufacturer_Name "CC Remote"
#define kHas_Driver_Name_Format false
#define kDevice_Name "CC 远程麦克风"
#define kDevice2_Name "CC 远程麦克风（写入）"
#define kDevice_IsHidden false
#define kDevice_HasInput true
#define kDevice_HasOutput false
#define kDevice2_IsHidden true
#define kDevice2_HasInput false
#define kDevice2_HasOutput true
#define kNumber_Of_Channels 1
#define kSampleRates 48000
#define kCanBeDefaultSystemDevice false
