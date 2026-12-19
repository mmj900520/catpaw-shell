#import <Foundation/Foundation.h>

@interface NodeRunner : NSObject
+ (void)startEngineWithArguments:(NSArray<NSString *> *)arguments;
/// YES while the Node thread is running. NodeMobile can only be
/// started once per process; if this returns NO after a start,
/// the app process must be restarted.
+ (BOOL)isRunning;
@end
