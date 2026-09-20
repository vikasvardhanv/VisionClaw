#import "GlassesSDKWrapper.h"
#import <QCSDK/QCSDK.h>
#import "QCCentralManager.h"
#import <objc/runtime.h>

// Modbus CRC-16 lookup table matching QCSDK (NSData+CRC16Checksum.o)
static const uint16_t s_qc_crc16_table[256] = {
    0x0000, 0xC1C0, 0x81C1, 0x4001, 0xC301, 0x03C0, 0x0280, 0xC241,
    0xC601, 0x06C0, 0x0780, 0xC741, 0x0500, 0xC5C1, 0xC481, 0x0440,
    0xCC01, 0x0CC0, 0x0D80, 0xCD41, 0x0F00, 0xCFC1, 0xCE81, 0x0E40,
    0x0A00, 0xCAC1, 0xCB81, 0x0B40, 0xC901, 0x09C0, 0x0880, 0xC841,
    0xD801, 0x18C0, 0x1980, 0xD941, 0x1B00, 0xDBC1, 0xDA81, 0x1A40,
    0x1E00, 0xDEC1, 0xDF81, 0x1F40, 0xDD01, 0x1DC0, 0x1C80, 0xDC41,
    0x1400, 0xD4C1, 0xD581, 0x1540, 0xD701, 0x17C0, 0x1680, 0xD641,
    0xD201, 0x12C0, 0x1380, 0xD341, 0x1100, 0xD1C1, 0xD081, 0x1040,
    0xF001, 0x30C0, 0x3180, 0xF141, 0x3300, 0xF3C1, 0xF281, 0x3240,
    0x3600, 0xF6C1, 0xF781, 0x3740, 0xF501, 0x35C0, 0x3480, 0xF441,
    0x3C00, 0xFCC1, 0xFD81, 0x3D40, 0xFF01, 0x3FC0, 0x3E80, 0xFE41,
    0xFA01, 0x3AC0, 0x3B80, 0xFB41, 0x3900, 0xF9C1, 0xF881, 0x3840,
    0x2800, 0xE8C1, 0xE981, 0x2940, 0xEB01, 0x2BC0, 0x2A80, 0xEA41,
    0xEE01, 0x2EC0, 0x2F80, 0xEF41, 0x2D00, 0xEDC1, 0xEC81, 0x2C40,
    0xE401, 0x24C0, 0x2580, 0xE541, 0x2700, 0xE7C1, 0xE681, 0x2640,
    0x2200, 0xE2C1, 0xE381, 0x2340, 0xE101, 0x21C0, 0x2080, 0xE041,
    0xA001, 0x60C0, 0x6180, 0xA141, 0x6300, 0xA3C1, 0xA281, 0x6240,
    0x6600, 0xA6C1, 0xA781, 0x6740, 0xA501, 0x65C0, 0x6480, 0xA441,
    0x6C00, 0xACC1, 0xAD81, 0x6D40, 0xAF01, 0x6FC0, 0x6E80, 0xAE41,
    0xAA01, 0x6AC0, 0x6B80, 0xAB41, 0x6900, 0xA9C1, 0xA881, 0x6840,
    0x7800, 0xB8C1, 0xB981, 0x7940, 0xBB01, 0x7BC0, 0x7A80, 0xBA41,
    0xBE01, 0x7EC0, 0x7F80, 0xBF41, 0x7D00, 0xBDC1, 0xBC81, 0x7C40,
    0xB401, 0x74C0, 0x7580, 0xB541, 0x7700, 0xB7C1, 0xB681, 0x7640,
    0x7200, 0xB2C1, 0xB381, 0x7340, 0xB101, 0x71C0, 0x7080, 0xB041,
    0x5000, 0x90C1, 0x9181, 0x5140, 0x9301, 0x53C0, 0x5280, 0x9241,
    0x9601, 0x56C0, 0x5780, 0x9741, 0x5500, 0x95C1, 0x9481, 0x5440,
    0x9C01, 0x5CC0, 0x5D80, 0x9D41, 0x5F00, 0x9FC1, 0x9E81, 0x5E40,
    0x5A00, 0x9AC1, 0x9B81, 0x5B40, 0x9901, 0x59C0, 0x5880, 0x9841,
    0x8801, 0x48C0, 0x4980, 0x8941, 0x4B00, 0x8BC1, 0x8A81, 0x4A40,
    0x4E00, 0x8EC1, 0x8F81, 0x4F40, 0x8D01, 0x4DC0, 0x4C80, 0x8C41,
    0x4400, 0x84C1, 0x8581, 0x4540, 0x8701, 0x47C0, 0x4680, 0x8641,
    0x8201, 0x42C0, 0x4380, 0x8341, 0x4100, 0x81C1, 0x8081, 0x4040
};

static uint16_t qc_data_crc16Checksum(NSData *self, SEL _cmd) {
    const uint8_t *bytes = (const uint8_t *)self.bytes;
    NSUInteger length = self.length;
    uint16_t crc = 0xFFFF;
    for (NSUInteger i = 0; i < length; i++) {
        uint8_t byte = bytes[i];
        crc = (crc >> 8) ^ s_qc_crc16_table[(crc & 0xFF) ^ byte];
    }
    return crc;
}

@interface NSData (QCCRC16ChecksumCategory)
- (uint16_t)crc16Checksum;
@end

@implementation NSData (QCCRC16ChecksumCategory)
- (uint16_t)crc16Checksum {
    return qc_data_crc16Checksum(self, _cmd);
}
@end

// NSNotification names for forwarding QCSDKManagerDelegate callbacks to Swift
NSString *const GlassesSDKDidReceiveAIImageNotification = @"GlassesSDKDidReceiveAIImageNotification";
NSString *const GlassesSDKDidUpdateBatteryNotification = @"GlassesSDKDidUpdateBatteryNotification";
NSString *const GlassesSDKDidUpdateMediaNotification = @"GlassesSDKDidUpdateMediaNotification";

// Notification userInfo keys
NSString *const GlassesSDKImageDataKey = @"imageData";
NSString *const GlassesSDKBatteryLevelKey = @"batteryLevel";
NSString *const GlassesSDKChargingKey = @"charging";
NSString *const GlassesSDKPhotoCountKey = @"photoCount";
NSString *const GlassesSDKVideoCountKey = @"videoCount";
NSString *const GlassesSDKAudioCountKey = @"audioCount";
NSString *const GlassesSDKMediaTypeKey = @"mediaType";

@interface GlassesSDKWrapper () <QCSDKManagerDelegate>
@end

@implementation GlassesSDKWrapper

+ (void)load {
    SEL sel = @selector(crc16Checksum);
    if (!class_getInstanceMethod([NSData class], sel)) {
        class_addMethod([NSData class], sel, (IMP)qc_data_crc16Checksum, "S16@0:8");
    }
}

+ (instancetype)shared {
    static GlassesSDKWrapper *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ instance = [[GlassesSDKWrapper alloc] init]; });
    return instance;
}

- (void)registerPeripheral:(CBPeripheral *)peripheral
                completion:(void (^)(BOOL success))completion {
    // Set delegate so we receive AI image data, battery, media updates
    [QCSDKManager shareInstance].delegate = self;
    [[QCSDKManager shareInstance] addPeripheral:peripheral
                                      finished:^(BOOL success) {
        if (success) {
            NSLog(@"[GlassesSDKWrapper] Peripheral registered — delegate active");
        }
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(success);
            });
        }
    }];
}

- (void)unregisterPeripheral:(CBPeripheral *)peripheral {
    [[QCSDKManager shareInstance] removePeripheral:peripheral];
}

- (void)openWifi:(void (^)(NSString * _Nullable ssid,
                              NSString * _Nullable password,
                              NSInteger errorCode))completion {
    // QCSDK requires checking peripheral free first
    if (![QCSDKCmdCreator isPeripheralFreeNow]) {
        if (completion) completion(nil, nil, -1); // busy
        return;
    }
    [QCSDKCmdCreator openWifiWithMode:QCOperatorDeviceModeTransfer
                              success:^(NSString *ssid, NSString *password) {
        if (completion) completion(ssid, password, 0); // success code 0
    } fail:^(NSInteger code) {
        if (completion) completion(nil, nil, code);
    }];
}

- (void)getDeviceWifiIP:(void (^)(NSString * _Nullable ip))completion {
    [QCSDKCmdCreator getDeviceWifiIPSuccess:^(NSString * _Nullable ip) {
        if (completion) completion(ip);
    } failed:^{
        if (completion) completion(nil);
    }];
}

- (void)getDeviceConfig:(void (^)(BOOL success,
                                    NSString * _Nullable errorMessage,
                                    NSString * _Nullable configDescription))completion {
    [QCSDKCmdCreator getDeviceConfigWithFinished:^(BOOL success, NSError * _Nullable error, id _Nullable configData) {
        NSString *errorMsg = error ? error.localizedDescription : nil;
        NSString *configDesc = nil;
        if (configData) {
            if ([configData isKindOfClass:[NSData class]]) {
                configDesc = [NSString stringWithFormat:@"<config %lu bytes>", (unsigned long)[(NSData *)configData length]];
            } else if ([configData isKindOfClass:[NSDictionary class]]) {
                configDesc = [NSString stringWithFormat:@"<config dict %lu keys>", (unsigned long)[(NSDictionary *)configData count]];
            } else {
                configDesc = [NSString stringWithFormat:@"<config %@>", [configData class]];
            }
        }
        if (completion) completion(success, errorMsg, configDesc);
    }];
}

- (NSString *)cleanIpString:(NSString *)raw {
    return raw;
}

- (void)getDeviceMac:(void (^)(NSString * _Nullable mac))completion {
    [QCSDKCmdCreator getDeviceMacAddressSuccess:^(NSString * _Nullable mac) {
        if (completion) completion(mac ?: @"00:00:00:00:00:00");
    } fail:^{
        if (completion) completion(@"00:00:00:00:00:00");
    }];
}

- (void)getDeviceMedia:(void (^)(NSInteger photoCount,
                                  NSInteger videoCount,
                                  NSInteger audioCount,
                                  NSInteger totalSize))completion {
    [QCSDKCmdCreator getDeviceMedia:^(NSInteger photo, NSInteger video, NSInteger audio, NSInteger type) {
        if (completion) completion(photo, video, audio, type);
    } fail:^{
        if (completion) completion(0, 0, 0, 0);
    }];
}

- (void)getDeviceBattery:(void (^)(NSInteger level, BOOL charging))completion {
    [QCSDKCmdCreator getDeviceBattery:^(NSInteger battery, BOOL charging) {
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(battery, charging);
            });
        }
    } fail:^{
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(100, NO); // fallback
            });
        }
    }];
}

- (void)getDeviceVersion:(void (^)(NSString *hwVer, NSString *fwVer,
                                    NSString *wifiFw, NSString *btFw))completion {
    [QCSDKCmdCreator getDeviceVersionInfoSuccess:^(NSString *hdVersion, NSString *firmVersion, NSString *hdWifiVersion, NSString *firmWifiVersion) {
        if (completion) completion(hdVersion ?: @"", firmVersion ?: @"", hdWifiVersion ?: @"", firmWifiVersion ?: @"");
    } fail:^{
        if (completion) completion(@"", @"", @"", @"");
    }];
}

- (void)setDeviceMode:(NSInteger)mode
           completion:(void (^)(BOOL success, NSInteger errorCode))completion {
    // QCOperatorDeviceMode enum: 1=photo, 2=video, 3=videostop, 4=transfer, 6=audio, 7=audiostop, etc.
    [QCSDKCmdCreator setDeviceMode:(QCOperatorDeviceMode)mode
                           success:^{
        if (completion) completion(YES, 0);
    } fail:^(NSInteger currentMode) {
        if (completion) completion(NO, currentMode);
    }];
}

- (void)deleteAllMedia:(void (^)(BOOL success))completion {
    [QCSDKCmdCreator deleleteAllMediasSuccess:^{
        if (completion) completion(YES);
    } fail:^{
        if (completion) completion(NO);
    }];
}

- (void)getThumbnail:(NSInteger)pocket
           completion:(void (^)(NSData * _Nullable data,
                                 NSInteger width, NSInteger height))completion {
    [QCSDKCmdCreator getThumbnail:pocket
                          success:^(NSData *data, NSInteger w, NSInteger h) {
        if (completion) completion(data, w, h);
    } fail:^{
        if (completion) completion(nil, 0, 0);
    }];
}

- (void)setupDateTime:(void (^)(BOOL success))completion {
    [QCSDKCmdCreator setupDeviceDateTime:^(BOOL success, NSError *error) {
        if (completion) completion(success);
    }];
}

- (void)isPeripheralFreeNow:(void (^)(BOOL free))completion {
    BOOL free = [QCSDKCmdCreator isPeripheralFreeNow];
    if (completion) completion(free);
}

#pragma mark - QCSDKManagerDelegate

- (void)didReceiveAIChatImageData:(NSData *)imageData {
    NSLog(@"[GlassesSDKWrapper] didReceiveAIChatImageData: %lu bytes", (unsigned long)imageData.length);
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:GlassesSDKDidReceiveAIImageNotification
                                                            object:self
                                                          userInfo:@{GlassesSDKImageDataKey: imageData}];
    });
}

- (void)didUpdateBatteryLevel:(NSInteger)battery charging:(BOOL)charging {
    NSLog(@"[GlassesSDKWrapper] didUpdateBatteryLevel: %ld%% charging:%d", (long)battery, charging);
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:GlassesSDKDidUpdateBatteryNotification
                                                            object:self
                                                          userInfo:@{
            GlassesSDKBatteryLevelKey: @(battery),
            GlassesSDKChargingKey: @(charging)
        }];
    });
}

- (void)didUpdateMediaWithPhotoCount:(NSInteger)photo
                          videoCount:(NSInteger)video
                          audioCount:(NSInteger)audio
                                type:(NSInteger)type {
    NSLog(@"[GlassesSDKWrapper] didUpdateMedia: photo=%ld video=%ld audio=%ld type=%ld",
          (long)photo, (long)video, (long)audio, (long)type);
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:GlassesSDKDidUpdateMediaNotification
                                                            object:self
                                                          userInfo:@{
            GlassesSDKPhotoCountKey: @(photo),
            GlassesSDKVideoCountKey: @(video),
            GlassesSDKAudioCountKey: @(audio),
            GlassesSDKMediaTypeKey: @(type)
        }];
    });
}

@end
