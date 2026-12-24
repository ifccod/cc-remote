#import <AVFAudio/AVFAudio.h>

// AVAudioEngine 在输出设备变化时会抛 NSException，Swift 接不住，整个应用会退出。
// 这两个函数直接包住系统调用，出错只返回 NO。
BOOL CCAudioStart(AVAudioEngine *engine, AVAudioPlayerNode *node, AVAudioFormat *format);
BOOL CCAudioPlay(AVAudioPlayerNode *node);
