// EngineRun.mm — EngineRun.cs ported to NSTask (spec §5, do no harm): the
// engine runs off the UI thread, a new check cancels the running one, and a
// cancelled run's output never reaches the caller. The Windows job object
// (kill the whole tree on cancel/exit) maps to terminating the NSTask: the
// engine is a single process, and `--background` makes it lower its own
// CPU/IO priority, so no job plumbing is needed here.
//
// Engine discovery (replaces the bundled PyInstaller exe of the Windows
// plugin): the settings.json "engine" override first, then `deckcheck` on
// the app's PATH, then the usual install locations GUI apps don't have on
// PATH (Homebrew, /usr/local, pipx/pip --user, MacPorts).

#import <Foundation/Foundation.h>
#include "Deckcheck.h"

std::string dcFindEngine() {
    NSFileManager *fm = [NSFileManager defaultManager];
    auto executable = [&](NSString *p) {
        BOOL dir = NO;
        return p.length && [fm fileExistsAtPath:p isDirectory:&dir] && !dir &&
               [fm isExecutableFileAtPath:p];
    };

    std::string override_ = dcSettingsEngineOverride();
    if (!override_.empty()) {
        NSString *p = [[NSString stringWithUTF8String:override_.c_str()]
                       stringByExpandingTildeInPath];
        if (executable(p)) return p.UTF8String;
        return "";  // an explicit override that is wrong should fail loudly, not fall through
    }

    NSMutableArray<NSString *> *dirs = [NSMutableArray array];
    NSString *envPath = [NSProcessInfo processInfo].environment[@"PATH"];
    for (NSString *d in [envPath componentsSeparatedByString:@":"])
        if (d.length) [dirs addObject:d];
    NSString *home = NSHomeDirectory();
    for (NSString *d in @[ @"/opt/homebrew/bin", @"/usr/local/bin",
                           [home stringByAppendingPathComponent:@".local/bin"],
                           @"/opt/local/bin" ])
        if (![dirs containsObject:d]) [dirs addObject:d];

    for (NSString *dir in dirs) {
        NSString *p = [dir stringByAppendingPathComponent:@"deckcheck"];
        if (executable(p)) return p.UTF8String;
    }
    return "";
}

@interface DCEngineRunImpl : NSObject {
  @public
    NSTask *_task;          // guarded by @synchronized(self)
    BOOL _cancelled;        // guarded by @synchronized(self)
}
@end
@implementation DCEngineRunImpl
@end

DCEngineRun *DCEngineRun::start(const std::string &exe, const std::string &file,
                                const std::vector<std::string> &mainDecks,
                                std::function<void(const DCRunOutcome &)> done) {
    DCEngineRun *run = new DCEngineRun();
    DCEngineRunImpl *impl = [DCEngineRunImpl new];
    run->_impl = (void *)CFBridgingRetain(impl);

    NSString *exePath = [NSString stringWithUTF8String:exe.c_str()];
    NSString *filePath = [NSString stringWithUTF8String:file.c_str()];
    std::vector<std::string> decks = mainDecks;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        DCRunOutcome o;
        o.folder = filePath.stringByDeletingLastPathComponent.UTF8String;
        NSDate *clock = [NSDate date];
        NSTask *task = nil;
        @try {
            NSMutableArray<NSString *> *args =
                [NSMutableArray arrayWithObjects:@"--for", filePath.lastPathComponent, nil];
            for (const std::string &m : decks) {
                [args addObject:@"--main-deck"];
                [args addObject:[NSString stringWithUTF8String:m.c_str()]];
            }
            [args addObject:@"--format"];
            [args addObject:@"json"];
            [args addObject:@"--background"];  // the engine lowers its own priority

            task = [NSTask new];
            task.executableURL = [NSURL fileURLWithPath:exePath];
            task.arguments = args;
            task.currentDirectoryURL =
                [NSURL fileURLWithPath:[NSString stringWithUTF8String:o.folder.c_str()]];
            NSMutableDictionary *env =
                [[NSProcessInfo processInfo].environment mutableCopy];
            env[@"PYTHONIOENCODING"] = @"utf-8";
            task.environment = env;
            NSPipe *outPipe = [NSPipe pipe], *errPipe = [NSPipe pipe];
            task.standardOutput = outPipe;
            task.standardError = errPipe;

            @synchronized(impl) {
                if (impl->_cancelled) { o.cancelled = true; task = nil; }
                else {
                    NSError *launchError = nil;
                    if (![task launchAndReturnError:&launchError]) {
                        o.error = std::string("could not run the engine: ") +
                                  (launchError.localizedDescription.UTF8String ?: "launch failed");
                        task = nil;
                    } else {
                        impl->_task = task;
                    }
                }
            }
            if (task) {
                // Drain stderr concurrently so a chatty engine can't deadlock
                // against a full stdout pipe.
                __block NSData *errData = nil;
                dispatch_semaphore_t errDone = dispatch_semaphore_create(0);
                NSFileHandle *errHandle = errPipe.fileHandleForReading;
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                    errData = [errHandle readDataToEndOfFile];
                    dispatch_semaphore_signal(errDone);
                });
                NSData *outData = [outPipe.fileHandleForReading readDataToEndOfFile];
                [task waitUntilExit];
                dispatch_semaphore_wait(errDone, DISPATCH_TIME_FOREVER);

                @synchronized(impl) {
                    impl->_task = nil;
                    if (impl->_cancelled) o.cancelled = true;
                }
                if (!o.cancelled) {
                    int code = task.terminationStatus;
                    if (code == 0 || code == 1) {
                        std::string json((const char *)outData.bytes, outData.length);
                        std::string parseError;
                        if (dcParseFindings(json, &o.result, &parseError)) {
                            o.ok = true;
                            // Resolve paths here, off the UI thread: a model
                            // can have tens of thousands of findings (spec §5).
                            NSString *folder = [NSString stringWithUTF8String:o.folder.c_str()];
                            for (DCFinding &f : o.result.diagnostics)
                                f.path = [[folder stringByAppendingPathComponent:
                                           [NSString stringWithUTF8String:f.file.c_str()]]
                                          stringByStandardizingPath].UTF8String;
                            for (DCModel &m : o.result.models)
                                for (const std::string &f : m.reached)
                                    m.reachedPaths.push_back(
                                        [[folder stringByAppendingPathComponent:
                                          [NSString stringWithUTF8String:f.c_str()]]
                                         stringByStandardizingPath].UTF8String);
                        } else {
                            o.error = parseError;
                        }
                    } else {
                        NSString *err = [[NSString alloc] initWithData:errData
                                                              encoding:NSUTF8StringEncoding];
                        err = [err stringByTrimmingCharactersInSet:
                               [NSCharacterSet whitespaceAndNewlineCharacterSet]];
                        o.error = err.length ? err.UTF8String
                                 : "engine exited with code " + std::to_string(code);
                    }
                }
            }
        } @catch (NSException *e) {
            o.error = std::string("could not run the engine: ") +
                      (e.reason.UTF8String ?: "unknown error");
        }
        o.seconds = [[NSDate date] timeIntervalSinceDate:clock];
        dispatch_async(dispatch_get_main_queue(), ^{
            done(o);
            CFBridgingRelease(run->_impl);  // balances the retain in start()
            delete run;
        });
    });
    return run;
}

void DCEngineRun::cancel() {
    DCEngineRunImpl *impl = (__bridge DCEngineRunImpl *)_impl;
    @synchronized(impl) {
        impl->_cancelled = YES;
        if (impl->_task) {
            @try { [impl->_task terminate]; } @catch (NSException *) { }
        }
    }
}
