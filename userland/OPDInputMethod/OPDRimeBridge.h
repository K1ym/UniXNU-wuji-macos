// SPDX-License-Identifier: BSD-2-Clause-Patent
// Objective-C++ bridge wrapping librime (Rime 1.18+) for OPDInputMethod.app (Phase 1 A1).

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface OPDRimeState : NSObject
@property (nonatomic, assign) BOOL isComposing;
@property (nonatomic, assign) BOOL isAsciiMode;
@property (nonatomic, copy) NSString *preedit;
@property (nonatomic, assign) NSInteger caretIndex;
@property (nonatomic, copy) NSArray<NSString *> *candidates;
@property (nonatomic, assign) NSInteger highlightedIndex;
@property (nonatomic, assign) NSInteger pageNo;
@property (nonatomic, assign) BOOL isLastPage;
@property (nonatomic, copy, nullable) NSString *commitText;
@property (nonatomic, copy) NSString *input;       // what was typed, as the engine keeps it: digits, chosen syllables, apostrophes
@property (nonatomic, assign) NSInteger start;     // where in it the part without a chosen candidate begins; from nine_start.lua
@end

@interface OPDRimeBridge : NSObject
@property (nonatomic) BOOL isCompiled;                                // all of it is in sharedDir/build. Nothing is compiled, copied or looked for anywhere else
@property (nonatomic, copy) NSString *engineDir;                      // fixed absolute directory holding librime.1.dylib and rime-plugins/librime-lua.dylib
@property (nonatomic, copy, readonly, nullable) NSString *refusal;    // why the system did not load the engine
- (instancetype)initWithSharedDataDir:(NSString *)sharedDir
                          userDataDir:(NSString *)userDir
                               logDir:(NSString *)logDir;
- (BOOL)start;
- (void)shutdown;
- (BOOL)selectSchema:(NSString *)schemaID;
- (BOOL)processKeyCode:(int)keyCode modifiers:(int)modifiers state:(OPDRimeState * _Nullable * _Nullable)outState;
- (BOOL)selectCandidateOnCurrentPage:(NSUInteger)index state:(OPDRimeState * _Nullable * _Nullable)outState;
- (BOOL)commitComposition:(OPDRimeState * _Nullable * _Nullable)outState;
- (OPDRimeState *)replaceInput:(NSString *)input;
- (OPDRimeState *)highlightFirst;
- (void)clearComposition;
- (void)setAsciiMode:(BOOL)ascii;
- (OPDRimeState *)snapshotStateWithCommit:(nullable NSString *)commit;
@end

NS_ASSUME_NONNULL_END
