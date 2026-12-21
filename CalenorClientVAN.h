#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface CalenorClientVANManager : NSObject
+ (instancetype)shared;
- (NSArray<NSDictionary<NSString *, id> *> *)packs;
- (NSString *)activeID;
- (NSString *)pendingID;
- (void)selectPendingPackID:(nullable NSString *)packID;
- (NSDictionary<NSString *, id> *)importArchiveAtURL:(NSURL *)url;
- (NSDictionary<NSString *, id> *)deletePackID:(NSString *)packID;
- (NSDictionary<NSString *, id> *)restoreOriginal;
- (NSDictionary<NSString *, id> *)applyPendingIfNeeded;
- (nullable NSString *)basePackPath;
@end

@interface CalenorClientVANViewController : UIViewController <UIDocumentPickerDelegate>
@end

NS_ASSUME_NONNULL_END
