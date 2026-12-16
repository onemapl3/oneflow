// Register the simulator launch hook without adding a dependency to the app's screens or release entry point.
#if DEBUG
#import <UIKit/UIKit.h>
#import "PubFlow-Swift.h"

@interface PFHostLaunchObserver : NSObject
@end

@implementation PFHostLaunchObserver
+ (void)load {
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(didLaunch:)
                                               name:UIApplicationDidFinishLaunchingNotification object:nil];
}
+ (void)didLaunch:(NSNotification *)notification {
    [PublisherHost debugLaunch];
}
@end
#endif
