#pragma once
#import <Foundation/Foundation.h>
#import <JavaScriptCore/JavaScriptCore.h>

// Declarations only; never reference JSC symbols directly so ld never links JavaScriptCore.
extern Class IcliProbeContextClass, IcliProbeValueClass;
id icli_probe_throw(JSContext *context, NSString *format, ...) NS_FORMAT_FUNCTION(2, 3); // returns nil

@protocol IcliProbeObjCHandleExports <JSExport>
@property (nonatomic, readonly) BOOL objcHandle, isClassHandle;
@property (nonatomic, readonly) NSString *className;
- (NSString *)toString;
- (JSValue *)plainValue;
JSExportAs(send, - (JSValue *)sendSelectorNamed:(NSString *)name arguments:(JSValue *)arguments);
@end

@interface IcliProbeObjCHandle : NSObject <IcliProbeObjCHandleExports>
@property (nonatomic, readonly, strong) id target;
+ (instancetype)handleFor:(id)target;
@end
