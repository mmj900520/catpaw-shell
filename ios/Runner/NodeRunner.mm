#import "NodeRunner.h"
#include <NodeMobile/NodeMobile.h>
#include <stdlib.h>
#include <string.h>

@implementation NodeRunner

+ (void)startEngineWithArguments:(NSArray<NSString *> *)arguments {
  // NodeMobile can only be started once per process.
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    NSThread *thread = [[NSThread alloc] initWithBlock:^{
      int argc = (int)arguments.count;
      char **argv = (char **)calloc(argc + 1, sizeof(char *));
      for (int i = 0; i < argc; i++) {
        argv[i] = strdup(arguments[i].UTF8String);
      }
      argv[argc] = NULL;
      // Blocks until the Node event loop exits.
      node_start(argc, argv);
      for (int i = 0; i < argc; i++) free(argv[i]);
      free(argv);
    }];
    thread.name = @"catpaw-node";
    thread.stackSize = 8 * 1024 * 1024;
    [thread start];
  });
}

@end
