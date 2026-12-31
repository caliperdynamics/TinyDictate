#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>

// AVAudioNode.installTap raises an Objective-C exception on a format mismatch,
// which Swift cannot catch. Return the reason instead of aborting the app.
NSString *TinyDictateInstallTap(AVAudioNode *node, AVAudioFormat *format,
                                           void (^block)(AVAudioPCMBuffer *, AVAudioTime *)) {
    @try {
        [node installTapOnBus:0 bufferSize:1024 format:format block:block];
        return nil;
    } @catch (NSException *exception) {
        return exception.reason ?: exception.name;
    }
}
