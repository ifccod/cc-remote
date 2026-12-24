#import "AudioPlayer.h"

BOOL CCAudioStart(AVAudioEngine *engine, AVAudioPlayerNode *node, AVAudioFormat *format) {
    @try {
        [engine attachNode:node];
        [engine connect:node to:engine.mainMixerNode format:format];
        return [engine startAndReturnError:nil];
    } @catch (NSException *e) {
        NSLog(@"CC audio start: %@", e.reason);
        return NO;
    }
}

BOOL CCAudioPlay(AVAudioPlayerNode *node) {
    @try {
        [node play];
        return YES;
    } @catch (NSException *e) {
        NSLog(@"CC audio play: %@", e.reason);
        return NO;
    }
}
