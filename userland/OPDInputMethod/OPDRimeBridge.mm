// SPDX-License-Identifier: BSD-2-Clause-Patent
// Objective-C++ bridge wrapping librime C API (rime_api.h) for OPDInputMethod.app.

#import "OPDRimeBridge.h"
#include <dlfcn.h>
#include <rime_api.h>
#include <string>

@implementation OPDRimeState
- (instancetype)init {
    self = [super init];
    if (self) {
        _preedit = @"";
        _input = @"";
        _candidates = @[];
        _isLastPage = YES;
    }
    return self;
}
@end

static NSString *const kDefaultEngineDir = @"/Library/Application Support/WujiTouch/engine";

@implementation OPDRimeBridge {
    NSString *_sharedDir;
    NSString *_userDir;
    NSString *_logDir;
    RimeApi *_api;
    RimeSessionId _session;
    BOOL _started;
}

- (instancetype)initWithSharedDataDir:(NSString *)sharedDir
                          userDataDir:(NSString *)userDir
                               logDir:(NSString *)logDir {
    self = [super init];
    if (self) {
        _sharedDir = [sharedDir copy];
        _userDir = [userDir copy];
        _logDir = [logDir copy];
        _engineDir = kDefaultEngineDir;
        _session = 0;
        _started = NO;
    }
    return self;
}

- (void)dealloc {
    [self shutdown];
}

/// Absolute paths only (no @rpath/@loader_path/@executable_path); librime discovers plugins via dladdr + "rime-plugins" beside librime.1.dylib.
- (BOOL)load {
    NSString *dir = _engineDir.length ? _engineDir : kDefaultEngineDir;
    NSString *libPath = [dir stringByAppendingPathComponent:@"librime.1.dylib"];
    NSString *luaPath = [[dir stringByAppendingPathComponent:@"rime-plugins"] stringByAppendingPathComponent:@"librime-lua.dylib"];
    void *library = dlopen(libPath.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
    if (!library) { _refusal = @(dlerror() ?: "dlopen librime.1.dylib failed"); return NO; }
    if (!dlopen(luaPath.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL)) { _refusal = @(dlerror() ?: "dlopen librime-lua.dylib failed"); return NO; }
    RimeApi *(*get)(void) = (RimeApi *(*)(void))dlsym(library, "rime_get_api");
    if (get) _api = get(); else _refusal = @(dlerror() ?: "no rime_get_api");
    return _api != nullptr;
}

static BOOL gDidSetup = NO;

- (BOOL)start {
    if (_started) return YES;
    if (!_api && ![self load]) return NO;

    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:_userDir withIntermediateDirectories:YES attributes:nil error:nil];
    if (!_isCompiled) [fm createDirectoryAtPath:_logDir withIntermediateDirectories:YES attributes:nil error:nil];

    RIME_STRUCT(RimeTraits, traits);
    traits.shared_data_dir = _sharedDir.fileSystemRepresentation;
    traits.user_data_dir = _userDir.fileSystemRepresentation;
    traits.log_dir = _isCompiled ? "" : _logDir.fileSystemRepresentation;   // "": stderr
    traits.distribution_name = "OPDInputMethod";
    traits.distribution_code_name = "OPDRime";
    traits.distribution_version = "1.0";
    traits.app_name = "rime.opd";

    std::string compiled = std::string(_sharedDir.fileSystemRepresentation) + "/build";
    if (_isCompiled) { traits.prebuilt_data_dir = traits.staging_dir = compiled.c_str(); traits.min_log_level = 2; }
    if (!gDidSetup) { _api->setup(&traits); gDidSetup = YES; }
    _api->initialize(&traits);
    if (!_isCompiled) { _api->start_maintenance(false); _api->join_maintenance_thread(); }

    _session = _api->create_session();
    if (_session == 0) { _api->finalize(); _refusal = @"create_session failed"; return NO; }
    _started = YES;
    return YES;
}

- (void)shutdown {
    if (!_started || !_api) return;
    if (_session != 0) {
        _api->destroy_session(_session);
        _session = 0;
    }
    _api->finalize();
    _started = NO;
}

- (BOOL)selectSchema:(NSString *)schemaID {
    if (!_started || !_api || _session == 0) return NO;
    return _api->select_schema(_session, schemaID.UTF8String) ? YES : NO;
}

- (nullable NSString *)consumeCommitText {
    if (!_api || _session == 0) return nil;
    RIME_STRUCT(RimeCommit, commit);
    NSString *result = nil;
    if (_api->get_commit(_session, &commit) && commit.text) {
        result = [NSString stringWithUTF8String:commit.text];
    }
    _api->free_commit(&commit);
    return result;
}

- (OPDRimeState *)snapshotStateWithCommit:(nullable NSString *)commit {
    OPDRimeState *st = [[OPDRimeState alloc] init];
    st.commitText = commit;
    if (!_started || !_api || _session == 0) return st;

    RIME_STRUCT(RimeStatus, status);
    if (_api->get_status(_session, &status)) {
        st.isComposing = status.is_composing ? YES : NO;
        st.isAsciiMode = status.is_ascii_mode ? YES : NO;
    }
    _api->free_status(&status);

    RIME_STRUCT(RimeContext, ctx);
    if (_api->get_context(_session, &ctx)) {
        if (ctx.composition.length > 0 && ctx.composition.preedit) {
            st.preedit = [NSString stringWithUTF8String:ctx.composition.preedit] ?: @"";
            st.caretIndex = ctx.composition.cursor_pos;
        }
        st.pageNo = ctx.menu.page_no;
        st.isLastPage = ctx.menu.is_last_page ? YES : NO;
        st.highlightedIndex = ctx.menu.highlighted_candidate_index;
        NSMutableArray<NSString *> *arr = [NSMutableArray arrayWithCapacity:(NSUInteger)ctx.menu.num_candidates];
        for (int i = 0; i < ctx.menu.num_candidates; i++) {
            const char *txt = ctx.menu.candidates[i].text;
            if (txt) {
                NSString *s = [NSString stringWithUTF8String:txt];
                if (s) [arr addObject:s];
            }
        }
        st.candidates = arr;
    }
    _api->free_context(&ctx);
    st.input = @(_api->get_input(_session) ?: "");
    char start[16] = "";
    if (_api->get_property(_session, "nine_start", start, sizeof start)) st.start = atoi(start);
    return st;
}

- (OPDRimeState *)replaceInput:(NSString *)input {
    if (_started && _api && _session != 0) _api->set_input(_session, input.UTF8String);
    return [self snapshotStateWithCommit:nil];
}

- (OPDRimeState *)highlightFirst {
    if (_started && _api && _session != 0) _api->highlight_candidate(_session, 0);
    return [self snapshotStateWithCommit:nil];
}

- (BOOL)processKeyCode:(int)keyCode modifiers:(int)modifiers state:(OPDRimeState **)outState {
    if (!_started || !_api || _session == 0) return NO;
    Bool handled = _api->process_key(_session, keyCode, modifiers);
    NSString *commit = [self consumeCommitText];
    if (outState) {
        *outState = [self snapshotStateWithCommit:commit];
    }
    return handled ? YES : NO;
}

- (BOOL)selectCandidateOnCurrentPage:(NSUInteger)index state:(OPDRimeState **)outState {
    if (!_started || !_api || _session == 0) return NO;
    Bool ok = _api->select_candidate_on_current_page(_session, (size_t)index);
    NSString *commit = [self consumeCommitText];
    if (outState) {
        *outState = [self snapshotStateWithCommit:commit];
    }
    return ok ? YES : NO;
}

- (BOOL)commitComposition:(OPDRimeState **)outState {
    if (!_started || !_api || _session == 0) return NO;
    Bool ok = _api->commit_composition(_session);
    NSString *commit = [self consumeCommitText];
    if (outState) {
        *outState = [self snapshotStateWithCommit:commit];
    }
    return ok ? YES : NO;
}

- (void)clearComposition {
    if (!_started || !_api || _session == 0) return;
    _api->clear_composition(_session);
}

- (void)setAsciiMode:(BOOL)ascii {
    if (!_started || !_api || _session == 0) return;
    _api->set_option(_session, "ascii_mode", ascii ? True : False);
}

@end
