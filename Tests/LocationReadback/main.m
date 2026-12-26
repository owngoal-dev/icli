#import <CoreLocation/CoreLocation.h>
#import <Foundation/Foundation.h>
#include <assert.h>

// Deliver a fix synchronously or expose only the cached location. No system
// location manager is created, and a zero timeout exercises both exit paths.
static CLLocation *fix;
static BOOL cached;

@interface TestLocationManager : NSObject
@property(nonatomic, weak) id<CLLocationManagerDelegate> delegate;
@property CLLocationAccuracy desiredAccuracy;
@property CLLocationDistance distanceFilter;
@end

@implementation TestLocationManager
+ (BOOL)locationServicesEnabled { return YES; }
- (instancetype)initWithEffectiveBundlePath:(NSString *)path { (void)path; return [super init]; }
- (CLAuthorizationStatus)authorizationStatus { return kCLAuthorizationStatusAuthorizedAlways; }
- (CLLocation *)location { return fix; }
- (void)startUpdatingLocation {
    if (!cached) [self.delegate locationManager:(id)self didUpdateLocations:@[fix]];
}
- (void)stopUpdatingLocation {}
@end

#define CLLocationManager TestLocationManager
// This second authorization state is iOS-only. The fixture always returns Always.
#define kCLAuthorizationStatusAuthorizedWhenInUse kCLAuthorizationStatusAuthorizedAlways
#import "Location.m"
#undef kCLAuthorizationStatusAuthorizedWhenInUse
#undef CLLocationManager

static NSDictionary *readFix(double lat, double lon, BOOL match) {
    CLLocationSourceInformation *source = [[CLLocationSourceInformation alloc]
        initWithSoftwareSimulationState:YES andExternalAccessoryState:NO];
    fix = [[CLLocation alloc] initWithCoordinate:CLLocationCoordinate2DMake(lat, lon)
        altitude:0 horizontalAccuracy:3 verticalAccuracy:4 course:0 courseAccuracy:0
        speed:0 speedAccuracy:0 timestamp:[NSDate date] sourceInfo:source];
    char *json = icli_location_read_json(0, match, 0, 0);
    assert(json);
    NSData *data = [NSData dataWithBytes:json length:strlen(json)];
    free(json);
    NSDictionary *result = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    assert(result);
    return result;
}

int main(void) {
    @autoreleasepool {
        for (int i = 0; i < 2; ++i) {
            cached = i;
            NSDictionary *current = readFix(0, 0.001, NO);
            assert([current[@"fresh"] boolValue] && [current[@"simulated"] boolValue]);
            assert([current[@"longitude"] doubleValue] == 0.001);
            assert(readFix(0, 0.001, YES)[@"error"]);
            assert(readFix(-0.001, 0, YES)[@"error"]);
            assert(readFix(0, 1e-7, YES)[@"error"]);
            assert(!readFix(0, 0, YES)[@"error"]);
            assert(!readFix(5e-8, -5e-8, YES)[@"error"]);
        }
        puts("Location readback checks passed");
    }
    return 0;
}
