// Private macOS API declarations used by vscreen. Nothing else lives here.
// CGVirtualDisplay* follow the DeskPad / Chromium (virtual_display_mac_util) declarations.
#pragma once

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ApplicationServices/ApplicationServices.h>
#include <spawn.h>

NS_ASSUME_NONNULL_BEGIN

@class CGVirtualDisplay;

@interface CGVirtualDisplayDescriptor : NSObject
@property (retain, nonatomic, nullable) dispatch_queue_t queue;
@property (retain, nonatomic) NSString *name;
@property (nonatomic) unsigned int maxPixelsWide;
@property (nonatomic) unsigned int maxPixelsHigh;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) unsigned int serialNum;
@property (nonatomic) unsigned int productID;
@property (nonatomic) unsigned int vendorID;
@property (nonatomic) CGPoint redPrimary;
@property (nonatomic) CGPoint greenPrimary;
@property (nonatomic) CGPoint bluePrimary;
@property (nonatomic) CGPoint whitePoint;
@property (copy, nonatomic, nullable) void (^terminationHandler)(id _Nullable, CGVirtualDisplay * _Nullable);
@end

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)refreshRate;
@property (readonly, nonatomic) unsigned int width;
@property (readonly, nonatomic) unsigned int height;
@property (readonly, nonatomic) double refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property (retain, nonatomic) NSArray<CGVirtualDisplayMode *> *modes;
@property (nonatomic) unsigned int hiDPI;
@end

@interface CGVirtualDisplay : NSObject
- (nullable instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@property (readonly, nonatomic) unsigned int displayID;
@property (readonly, nonatomic) unsigned int hiDPI;
@property (readonly, nonatomic) NSArray<CGVirtualDisplayMode *> *modes;
@end

// libSystem (private): a child spawned with disclaim=1 is its own TCC-responsible process.
int responsibility_spawnattrs_setdisclaim(posix_spawnattr_t _Nullable * _Nonnull attrs, int disclaim);
// libSystem (private): the pid TCC attributes this pid's requests to.
pid_t responsibility_get_pid_responsible_for_pid(pid_t pid);

// HIServices (private): the CGWindowID behind an AXWindow element.
AXError _AXUIElementGetWindow(AXUIElementRef element, CGWindowID *windowID);

int sandbox_check(pid_t pid, const char *_Nullable operation, int type, ...);
int vscreen_sandbox_check_any(pid_t pid);
int vscreen_sandbox_check_path(pid_t pid, const char *operation, const char *path);

int sandbox_check_by_audit_token(audit_token_t token, const char *_Nullable operation, int type, ...);
int vscreen_peer_token(int fd, audit_token_t *token);
int vscreen_sandbox_check_token_any(const audit_token_t *token);
int vscreen_sandbox_check_token_path(const audit_token_t *token, const char *operation, const char *path);
pid_t vscreen_audit_token_pid(const audit_token_t *token);
int vscreen_audit_token_pidversion(const audit_token_t *token);
int vscreen_pid_version(pid_t pid, int *version);

NS_ASSUME_NONNULL_END
