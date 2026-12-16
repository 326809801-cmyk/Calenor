// Bundled fonts are part of the dylib; resolve only the requested style.
#import "CalenorFontManager.h"
#import "CalenorFontData.h"
#import "CalenorConfig.h"
#import <CoreText/CoreText.h>
#import <dlfcn.h>
#include <math.h>

static NSString *const kCalenorLyricFontKey = @"lyric_font";
NSNotificationName const CalenorLyricFontDidChangeNotification = @"CalenorLyricFontDidChange";

static NSDictionary<NSString *, NSArray<NSString *> *> *sCalenorFontMap(void) {
    static NSDictionary *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        map = @{
            @"系统默认": @[],
            @"宋体": @[@"SongtiSC-Regular", @"STSongti-SC-Regular", @"Songti SC"],
            @"楷体": @[@"KaitiSC-Regular", @"STKaitiSC-Regular", @"Kaiti SC"],
            @"行楷": @[@"XingkaiSC-Regular", @"STXingkaiSC-Regular", @"Xingkai SC"],
            @"圆体": @[@"YuantiSC-Regular", @"STYuanti-SC-Regular", @"Yuanti SC"],
            @"快乐体": @[@"HappyZcool-2016"],
            @"方圆体": @[@"AlimamaFangYuanTiVF-Thin", @"Alimama FangYuanTi VF"],
            @"大楷": @[@"AlimamaDongFangDaKai", @"Alimama DongFangDaKai"],
            @"黄油体": @[@"zcoolqingkehuangyouti-Regular", @"zcoolqingkehuangyouti"],
            @"文艺体": @[@"zcoolwenyiti"],
        };
    });
    return map;
}

static NSDictionary<NSString *, NSString *> *bundledFiles(void) {
    static NSDictionary *files;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ files = @{@"快乐体": @"HappyZcool.ttf", @"方圆体": @"AlimamaFangYuanTi.ttf",
        @"大楷": @"AlimamaDongFangDaKai.ttf", @"黄油体": @"zcoolqingkehuangyouti.ttf", @"文艺体": @"zcoolwenyiti.ttf"}; });
    return files;
}

static NSString *systemSubstitute(NSString *display) {
    if ([display isEqualToString:@"宋体"] || [display isEqualToString:@"楷体"]) return @"大楷";
    if ([display isEqualToString:@"行楷"]) return @"文艺体";
    if ([display isEqualToString:@"圆体"]) return @"方圆体";
    return nil;
}

@implementation CalenorFontManager {
    NSCache<NSString *, UIFont *> *_cache;
    NSMutableDictionary<NSString *, NSString *> *_postscriptNames;
    NSMutableDictionary<NSString *, NSString *> *_resolvedStyles;
    NSMutableDictionary<NSString *, NSNumber *> *_lastFailures;
}

+ (instancetype)shared {
    static CalenorFontManager *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ instance = [CalenorFontManager new]; });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _cache = [NSCache new]; _cache.countLimit = 64;
        _postscriptNames = [NSMutableDictionary new];
        _resolvedStyles = [NSMutableDictionary new];
        _lastFailures = [NSMutableDictionary new];
    }
    return self;
}

+ (NSArray<NSString *> *)displayNames {
    return @[@"系统默认", @"宋体", @"楷体", @"行楷", @"圆体", @"快乐体", @"方圆体", @"大楷", @"黄油体", @"文艺体"];
}

+ (NSString *)internalNameForDisplay:(NSString *)display { return sCalenorFontMap()[display].firstObject ?: @""; }

- (nullable UIFont *)availableFont:(NSString *)display size:(CGFloat)size {
    for (NSString *name in sCalenorFontMap()[display]) {
        UIFont *font = [UIFont fontWithName:name size:size];
        if (font) return font;
        // Family lookup happens after registration, avoiding stale global snapshots.
        for (NSString *postscript in [UIFont fontNamesForFamilyName:name]) {
            font = [UIFont fontWithName:postscript size:size];
            if (font) return font;
        }
    }
    return nil;
}

- (nullable UIFont *)registerData:(NSData *)data size:(CGFloat)size {
    if (!data.length) return nil;
    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)data);
    CGFontRef graphics = provider ? CGFontCreateWithDataProvider(provider) : NULL;
    if (provider) CGDataProviderRelease(provider);
    if (!graphics) return nil;
    NSString *postscript = CFBridgingRelease(CGFontCopyPostScriptName(graphics));
    CFErrorRef error = NULL;
    BOOL registered = CTFontManagerRegisterGraphicsFont(graphics, &error);
    BOOL existing = error && CFErrorGetCode(error) == kCTFontManagerErrorAlreadyRegistered;
    if (error) CFRelease(error);
    UIFont *font = nil;
    if ((registered || existing) && postscript.length) {
        font = [UIFont fontWithName:postscript size:size];
    }
    CGFontRelease(graphics);
    return font;
}

- (nullable UIFont *)loadBundledStyle:(NSString *)display size:(CGFloat)size {
    NSString *file = bundledFiles()[display];
    if (!file) return nil;
    UIFont *font = [self registerData:CalenorCopyBundledFontData(file) size:size];
    if (font) return font;
    // Compatibility with old resource layouts if an embedded payload is unavailable.
    NSMutableArray<NSString *> *directories = [NSMutableArray array];
    Dl_info image = {0};
    if (dladdr((const void *)&CalenorCopyBundledFontData, &image) && image.dli_fname) {
        NSString *base = [[NSString stringWithUTF8String:image.dli_fname] stringByDeletingLastPathComponent];
        [directories addObject:[base stringByAppendingPathComponent:@"CalenorFonts"]];
        [directories addObject:[base stringByAppendingPathComponent:@"Calenor_resources/CalenorFonts"]];
    }
    for (NSBundle *bundle in @[[NSBundle bundleForClass:self.class], NSBundle.mainBundle]) {
        if (bundle.resourcePath) [directories addObject:[bundle.resourcePath stringByAppendingPathComponent:@"CalenorFonts"]];
    }
    [directories addObjectsFromArray:@[@"/Library/MobileSubstrate/DynamicLibraries/CalenorFonts",
                                     @"/var/jb/Library/MobileSubstrate/DynamicLibraries/CalenorFonts"]];
    for (NSString *directory in directories) {
        NSURL *url = [NSURL fileURLWithPath:[directory stringByAppendingPathComponent:file]];
        CFErrorRef error = NULL;
        CTFontManagerRegisterFontsForURL((__bridge CFURLRef)url, kCTFontManagerScopeProcess, &error);
        if (error) CFRelease(error);
        font = [self availableFont:display size:size];
        if (font) return font;
    }
    return nil;
}

- (nullable UIFont *)fontForDisplay:(NSString *)display size:(CGFloat)size {
    if (!display.length || [display isEqualToString:@"系统默认"] || !sCalenorFontMap()[display]) return nil;
    size = isfinite(size) ? MAX(1, MIN(256, size)) : 30;
    @synchronized (self) {
        NSString *key = [NSString stringWithFormat:@"%@#%.3f", display, (double)size];
        UIFont *font = [_cache objectForKey:key];
        if (font) return font;
        if (_postscriptNames[display]) font = [UIFont fontWithName:_postscriptNames[display] size:size];
        if (!font) font = [self availableFont:display size:size];
        if (!font) {
            NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
            if (_lastFailures[display] && now - _lastFailures[display].doubleValue < 2) return nil;
            font = [self loadBundledStyle:display size:size];
            NSString *fallback = systemSubstitute(display);
            if (!font && fallback) {
                font = [self fontForDisplay:fallback size:size];
                if (font) _resolvedStyles[display] = fallback;
            }
            if (!font) { _lastFailures[display] = @(now); return nil; }
        }
        _postscriptNames[display] = font.fontName;
        if (!_resolvedStyles[display]) _resolvedStyles[display] = display;
        [_cache setObject:font forKey:key];
        [_lastFailures removeObjectForKey:display];
        return font;
    }
}

- (BOOL)isDisplayAvailable:(NSString *)display {
    return [display isEqualToString:@"系统默认"] || [self fontForDisplay:display size:13.5] != nil;
}

- (NSString *)resolvedDisplayNameForDisplay:(NSString *)display {
    if ([display isEqualToString:@"系统默认"]) return display;
    [self fontForDisplay:display size:13.5];
    @synchronized (self) { return _resolvedStyles[display] ?: @""; }
}

- (NSString *)currentDisplayName {
    NSString *value = [[CalenorConfig shared] objectForKey:kCalenorLyricFontKey default:nil];
    return [value isKindOfClass:NSString.class] && sCalenorFontMap()[value] ? value : @"系统默认";
}

- (void)setCurrentDisplayName:(NSString *)display {
    if (!sCalenorFontMap()[display]) display = @"系统默认";
    [[CalenorConfig shared] setObject:display forKey:kCalenorLyricFontKey];
    [[CalenorConfig shared] saveNow];
    [NSNotificationCenter.defaultCenter postNotificationName:CalenorLyricFontDidChangeNotification object:nil];
}

@end
