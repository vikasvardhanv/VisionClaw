#import <Foundation/Foundation.h>
#import <CoreBluetooth/CoreBluetooth.h>

NS_ASSUME_NONNULL_BEGIN

// NSNotification names for QCSDKManagerDelegate callbacks
extern NSString *const GlassesSDKDidReceiveAIImageNotification;
extern NSString *const GlassesSDKDidUpdateBatteryNotification;
extern NSString *const GlassesSDKDidUpdateMediaNotification;

// Notification userInfo keys
extern NSString *const GlassesSDKImageDataKey;
extern NSString *const GlassesSDKBatteryLevelKey;
extern NSString *const GlassesSDKChargingKey;
extern NSString *const GlassesSDKPhotoCountKey;
extern NSString *const GlassesSDKVideoCountKey;
extern NSString *const GlassesSDKAudioCountKey;
extern NSString *const GlassesSDKMediaTypeKey;

/// ObjC wrapper around QCSDK.framework for safe Swift interop.
/// Swift's automatic ObjC API translation renames many SDK methods —
/// this wrapper calls them by exact ObjC selector to avoid translation issues.
/// NS_SWIFT_NAME prevents Swift from auto-renaming these methods.
@interface GlassesSDKWrapper : NSObject

+ (instancetype)shared;

- (void)registerPeripheral:(CBPeripheral *)peripheral
                completion:(void (^)(BOOL success))completion
    NS_SWIFT_NAME(registerPeripheral(_:completion:));

- (void)unregisterPeripheral:(CBPeripheral *)peripheral
    NS_SWIFT_NAME(unregisterPeripheral(_:));

- (void)openWifi:(void (^)(NSString * _Nullable ssid,
                             NSString * _Nullable password,
                             NSInteger errorCode))completion
    NS_SWIFT_NAME(openWifi(_:));

- (void)getDeviceWifiIP:(void (^)(NSString * _Nullable ip))completion
    NS_SWIFT_NAME(getDeviceWifiIP(_:));

- (void)getDeviceConfig:(void (^)(BOOL success,
                                   NSString * _Nullable errorMessage,
                                   NSString * _Nullable configDescription))completion
    NS_SWIFT_NAME(getDeviceConfig(_:));

- (void)getDeviceMac:(void (^)(NSString * _Nullable mac))completion
    NS_SWIFT_NAME(getDeviceMac(_:));

- (void)getDeviceMedia:(void (^)(NSInteger photoCount,
                                  NSInteger videoCount,
                                  NSInteger audioCount,
                                  NSInteger totalSize))completion
    NS_SWIFT_NAME(getDeviceMedia(_:));

- (void)getDeviceBattery:(void (^)(NSInteger level, BOOL charging))completion
    NS_SWIFT_NAME(getDeviceBattery(_:));

- (void)getDeviceVersion:(void (^)(NSString *hwVer, NSString *fwVer,
                                    NSString *wifiFw, NSString *btFw))completion
    NS_SWIFT_NAME(getDeviceVersion(_:));

- (void)setDeviceMode:(NSInteger)mode
           completion:(void (^)(BOOL success, NSInteger errorCode))completion
    NS_SWIFT_NAME(setDeviceMode(_:completion:));

- (void)deleteAllMedia:(void (^)(BOOL success))completion
    NS_SWIFT_NAME(deleteAllMedia(_:));

- (void)getThumbnail:(NSInteger)pocket
          completion:(void (^)(NSData * _Nullable data,
                                NSInteger width, NSInteger height))completion
    NS_SWIFT_NAME(getThumbnail(_:completion:));

- (void)setupDateTime:(void (^)(BOOL success))completion
    NS_SWIFT_NAME(setupDateTime(_:));

- (void)isPeripheralFreeNow:(void (^)(BOOL free))completion
    NS_SWIFT_NAME(isPeripheralFreeNow(_:));

@end

NS_ASSUME_NONNULL_END
