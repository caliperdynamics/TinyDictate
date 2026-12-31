// Resolved via -Xcc -I"$TINYASR/include" so any TINYASR checkout works.
#include "tinyasr.h"
#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>

NSString *TinyDictateInstallTap(AVAudioNode *node, AVAudioFormat *format,
                                void (^block)(AVAudioPCMBuffer *, AVAudioTime *));
