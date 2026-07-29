#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT id _Nullable CDMCreateAdvancedBurnLayout(
    NSString *imagePath,
    NSString *subchannelPath,
    NSArray<NSDictionary<NSString *, id> *> *tracks,
    NSError **error
);

FOUNDATION_EXPORT id _Nullable CDMCreateCDTextBlock(
    NSDictionary<NSString *, id> *metadata,
    NSError **error
);

NS_ASSUME_NONNULL_END
