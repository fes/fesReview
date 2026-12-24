#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>

// Winit owns the application delegate. Receive Finder documents on the main
// event loop without replacing that delegate or interfering with other events.
@interface FESDocumentReceiver : NSObject
@property (nonatomic, strong) NSMutableArray<NSString *> *paths;
@end
@implementation FESDocumentReceiver
- (void)install:(NSNotification *)notification {
    [NSAppleEventManager.sharedAppleEventManager setEventHandler:self
        andSelector:@selector(openDocuments:reply:) forEventClass:kCoreEventClass
        andEventID:kAEOpenDocuments];
}
- (void)openDocuments:(NSAppleEventDescriptor *)event reply:(NSAppleEventDescriptor *)reply {
    NSAppleEventDescriptor *list = [event paramDescriptorForKeyword:keyDirectObject];
    for (NSInteger i = 1; i <= list.numberOfItems; ++i) {
        NSURL *url = [[list descriptorAtIndex:i] coerceToDescriptorType:typeFileURL].fileURLValue;
        if (url.isFileURL && [url.pathExtension.lowercaseString isEqualToString:@"fesrev"]) {
            [self.paths addObject:url.path];
        }
    }
}
@end

static FESDocumentReceiver *receiver;
void fes_install_documents(void) {
    @autoreleasepool {
        receiver = [FESDocumentReceiver new];
        receiver.paths = [NSMutableArray array];
        [NSNotificationCenter.defaultCenter addObserver:receiver selector:@selector(install:)
            name:NSApplicationWillFinishLaunchingNotification object:nil];
        [receiver install:nil];
    }
}

void fes_next_document(void (*accept)(const char *)) {
    NSString *file = receiver.paths.firstObject;
    if (file != nil) {
        [receiver.paths removeObjectAtIndex:0];
        accept(file.fileSystemRepresentation);
    }
}
