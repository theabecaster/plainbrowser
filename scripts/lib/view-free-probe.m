// The view-free probe (fix-layout-zombie, 2026-12-16): injected into the package tests' xctest
// processes by scripts/test.sh when PLAIN_VIEW_PROBE=1 (scripts/check.sh --merge sets it), never
// into the app or its build products. Inert until the ShellUITests bundle loads; from then on it
// logs every UIView freed off the main thread, and every UIView freed while Core Animation commits
// on the main thread's run loop, with its class and the stack that freed it ("VIEWPROBE" lines).
// Why: ShellUITests' process died four times (2026-12-11 to 12-16) on a message to a freed UIView,
// a layer's delegate, in -[UIView(CALayerDelegate) layoutSublayersOfLayer:] during a commit; this
// names the view and who freed it the next time. Built by test.sh into build/test only.
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <execinfo.h>
#import <mach-o/dyld.h>
#import <objc/runtime.h>
#import <pthread.h>
#import <stdatomic.h>

static IMP originalDealloc;
static atomic_int enabled;
static atomic_int inCommit;
static atomic_int logged;
// Enough to name a pattern; a run that frees views in commits by the thousand stays readable.
static const int maxLines = 300;

static void logFree(id view, const char *why) {
    if (atomic_fetch_add(&logged, 1) >= maxLines) return;
    void *frames[24];
    int n = backtrace(frames, 24);
    char **symbols = backtrace_symbols(frames, n);
    NSMutableString *stack = [NSMutableString string];
    for (int i = 2; i < n; i++) [stack appendFormat:@" | %s", symbols[i]];
    free(symbols);
    fprintf(stderr, "VIEWPROBE %s %s%s\n", why, object_getClassName(view), stack.UTF8String);
}

static void probeDealloc(id self, SEL _cmd) {
    if (atomic_load(&enabled)) {
        if (!pthread_main_np()) logFree(self, "freed-off-main");
        else if (atomic_load(&inCommit)) logFree(self, "freed-in-commit");
    }
    ((void (*)(id, SEL))originalDealloc)(self, _cmd);
}

// Core Animation commits from its own run loop observer at order 2000000: one just before it and
// one just after mark the commit.
static void addCommitMarks(void) {
    CFRunLoopActivity when = kCFRunLoopBeforeWaiting | kCFRunLoopExit;
    CFRunLoopObserverRef before = CFRunLoopObserverCreateWithHandler(NULL, when, true, 1999999, ^(CFRunLoopObserverRef o, CFRunLoopActivity a) {
        atomic_store(&inCommit, 1);
    });
    CFRunLoopObserverRef after = CFRunLoopObserverCreateWithHandler(NULL, when, true, 2000001, ^(CFRunLoopObserverRef o, CFRunLoopActivity a) {
        atomic_store(&inCommit, 0);
    });
    CFRunLoopAddObserver(CFRunLoopGetMain(), before, kCFRunLoopCommonModes);
    CFRunLoopAddObserver(CFRunLoopGetMain(), after, kCFRunLoopCommonModes);
}

static void imageAdded(const struct mach_header *header, intptr_t slide) {
    Dl_info info;
    if (atomic_load(&enabled) || !dladdr(header, &info) || !info.dli_fname) return;
    if (!strstr(info.dli_fname, "/ShellUITests.xctest/")) return;
    Method m = class_getInstanceMethod([UIView class], sel_registerName("dealloc"));
    originalDealloc = method_setImplementation(m, (IMP)probeDealloc);
    if (pthread_main_np()) addCommitMarks();
    else dispatch_async(dispatch_get_main_queue(), ^{ addCommitMarks(); });
    atomic_store(&enabled, 1);
    fprintf(stderr, "VIEWPROBE on in ShellUITests\n");
}

__attribute__((constructor)) static void start(void) {
    _dyld_register_func_for_add_image(imageAdded);
}
