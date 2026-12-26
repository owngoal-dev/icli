#import "IcliPrivate.h"
#import "IcliJSON.h"
#import <CoreLocation/CoreLocation.h>

static char *sendAll(NSArray<NSString *> *selectors, CLLocation *location) {
    static id manager; static dispatch_once_t once;
    dispatch_once(&once, ^{ manager = [NSClassFromString(@"CLSimulationManager") new]; });
    if (!manager) return icli_err_json(@"CoreLocation's location simulation is unavailable on this device");
    for (NSString *name in selectors) {
        if (![manager respondsToSelector:NSSelectorFromString(name)])
            return icli_err_json([NSString stringWithFormat:@"CoreLocation's location simulation does not support %@", name]);
    }
    for (NSString *name in selectors) {
        SEL sel = NSSelectorFromString(name);
        if ([name hasSuffix:@":"]) ((void (*)(id, SEL, id))objc_msgSend)(manager, sel, location);
        else ((void (*)(id, SEL))objc_msgSend)(manager, sel);
    }
    return icli_json(@{});
}
char *icli_location_simulate_json(double lat, double lon, double alt, double hacc, double vacc, double speed, double course) {
    if (![CLLocationManager locationServicesEnabled]) return icli_err_json(@"Location Services are turned off");
    CLLocation *loc = [[CLLocation alloc] initWithCoordinate:CLLocationCoordinate2DMake(lat, lon) altitude:alt
                                          horizontalAccuracy:hacc verticalAccuracy:vacc course:course speed:speed timestamp:[NSDate date]];
    return sendAll(@[@"stopLocationSimulation", @"clearSimulatedLocations", @"appendSimulatedLocation:", @"flush", @"startLocationSimulation"], loc);
}
char *icli_location_clear_json(void) { return sendAll(@[@"stopLocationSimulation", @"clearSimulatedLocations", @"flush"], nil); }

bool icli_location_services_enabled(void) { return [CLLocationManager locationServicesEnabled]; }
bool icli_location_services_set(bool enabled) {
    SEL sel = NSSelectorFromString(@"setLocationServicesEnabled:");
    if (![CLLocationManager respondsToSelector:sel]) return false;
    ((void (*)(Class, SEL, BOOL))objc_msgSend)(CLLocationManager.class, sel, enabled);
    return true;
}

@interface IcliLocationReader : NSObject <CLLocationManagerDelegate>
@property (nonatomic, strong) CLLocation *latest;
@property (nonatomic, strong) NSError *error;
@end
@implementation IcliLocationReader
- (void)locationManager:(CLLocationManager *)m didUpdateLocations:(NSArray<CLLocation *> *)ls { (void)m; self.latest = ls.lastObject; }
- (void)locationManager:(CLLocationManager *)m didFailWithError:(NSError *)e { (void)m; self.error = e; }
@end

// Bare executables lack location authorization; borrow an authorized System Services bundle (iOS 15 lacks initWithEffectiveBundlePath:).
static CLLocationManager *systemServiceManager(NSString **bundlePath) {
    SEL byPath = NSSelectorFromString(@"initWithEffectiveBundlePath:"), byBundle = NSSelectorFromString(@"initWithEffectiveBundle:");
    BOOL hasPath = [CLLocationManager instancesRespondToSelector:byPath];
    if (!hasPath && ![CLLocationManager instancesRespondToSelector:byBundle]) return nil;
    for (NSString *name in @[@"SystemCustomization", @"TimeZone", @"CompassCalibration"]) {
        NSString *path = [NSString stringWithFormat:@"/System/Library/LocationBundles/%@.bundle", name];
        id arg = hasPath ? path : [NSBundle bundleWithPath:path];
        if (!arg) continue;
        typedef id (*InitManagerFn)(__attribute__((ns_consumed)) id, SEL, id) NS_RETURNS_RETAINED;
        CLLocationManager *mgr = ((InitManagerFn)objc_msgSend)([CLLocationManager alloc], hasPath ? byPath : byBundle, arg);
        CLAuthorizationStatus st = mgr.authorizationStatus;
        if (st == kCLAuthorizationStatusAuthorizedAlways || st == kCLAuthorizationStatusAuthorizedWhenInUse) { *bundlePath = path; return mgr; }
    }
    return nil;
}

char *icli_location_read_json(double timeout, bool match, double latitude, double longitude) {
    if (![CLLocationManager locationServicesEnabled]) return icli_err_json(@"Location Services are turned off");
    NSString *bundlePath = nil;
    CLLocationManager *mgr = systemServiceManager(&bundlePath);
    if (!mgr) return icli_err_json(@"no System Services location bundle is authorized to read the location");
    IcliLocationReader *reader = [IcliLocationReader new];
    mgr.delegate = reader; mgr.desiredAccuracy = kCLLocationAccuracyBest; mgr.distanceFilter = kCLDistanceFilterNone;
    NSDate *start = [NSDate date], *deadline = [start dateByAddingTimeInterval:timeout];
    BOOL (^fresh)(CLLocation *) = ^BOOL(CLLocation *l) { return l && [l.timestamp timeIntervalSinceDate:start] >= -1; };
    BOOL (^satisfied)(CLLocation *) = ^BOOL(CLLocation *l) {
        return fresh(l) && (!match || (fabs(l.coordinate.latitude - latitude) < 1e-7 && fabs(l.coordinate.longitude - longitude) < 1e-7));
    };
#if TARGET_OS_TV
    SEL updating = NSSelectorFromString(@"startUpdatingLocation");
    if ([mgr respondsToSelector:updating]) ((void (*)(id, SEL))objc_msgSend)(mgr, updating);
    else [mgr requestLocation];
#else
    [mgr startUpdatingLocation];
#endif
    while (!satisfied(reader.latest) && reader.error.code != kCLErrorDenied && deadline.timeIntervalSinceNow > 0)
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:MIN(0.1, deadline.timeIntervalSinceNow)]];
    [mgr stopUpdatingLocation]; mgr.delegate = nil;
    CLLocation *loc = reader.latest ?: mgr.location;
    if (reader.error.code == kCLErrorDenied) return icli_err_json(@"locationd denied access to the location");
    if (!loc) return icli_err_json([NSString stringWithFormat:@"no location within %g s", timeout]);
    // The wait can time out with a fresh fix from the previous simulation.
    if (match && !satisfied(loc)) return icli_err_json(@"locationd did not apply the simulated location");
    NSISO8601DateFormatter *fmt = [NSISO8601DateFormatter new];
    fmt.formatOptions |= NSISO8601DateFormatWithFractionalSeconds;
    return icli_json(@{
        @"latitude": @(loc.coordinate.latitude), @"longitude": @(loc.coordinate.longitude), @"altitude": @(loc.altitude),
        @"horizontal_accuracy": @(loc.horizontalAccuracy), @"vertical_accuracy": @(loc.verticalAccuracy),
        @"speed": @(loc.speed), @"course": @(loc.course), @"timestamp": [fmt stringFromDate:loc.timestamp],
        @"age_seconds": @(MAX(0, -loc.timestamp.timeIntervalSinceNow)), @"fresh": @(fresh(loc)),
        @"simulated": @(loc.sourceInformation.isSimulatedBySoftware), @"client": bundlePath,
    });
}
