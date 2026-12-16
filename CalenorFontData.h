#import <Foundation/Foundation.h>

/// Lazily inflate one font. No temporary files or external font folder required.
NSData * _Nullable CalenorCopyBundledFontData(NSString * _Nonnull filename);
