#include "IcliInterfaceGeometry.h"
#include <math.h>
#include <stddef.h>

static _Thread_local bool hasOverride;
static _Thread_local IcliInterfaceGeometry currentOverride;

bool icli_interface_geometry_valid(IcliInterfaceGeometry g) {
    double dims[] = {g.width, g.height, g.reference_width, g.reference_height, g.scale};
    for (size_t i = 0; i < 5; i++) if (!isfinite(dims[i]) || dims[i] <= 0) return false;
    if (g.orientation != 0 && g.orientation != 90 && g.orientation != 180 && g.orientation != 270) return false;
    bool side = g.orientation == 90 || g.orientation == 270;
    double w = side ? g.reference_height : g.reference_width, h = side ? g.reference_width : g.reference_height;
    return fabs(g.width / w - 1) <= 1e-9 && fabs(g.height / h - 1) <= 1e-9;
}
bool icli_interface_geometry_current(IcliInterfaceGeometry *g) { if (!hasOverride) return false; if (g) *g = currentOverride; return true; }
bool icli_interface_geometry_set(const IcliInterfaceGeometry *g) {
    if (g && !icli_interface_geometry_valid(*g)) return false;
    if (g) currentOverride = *g; hasOverride = g != NULL; return true;
}
IcliScreenMetrics icli_interface_geometry_metrics(IcliInterfaceGeometry g) { return (IcliScreenMetrics){g.width, g.height, g.scale, g.orientation}; }
void icli_interface_geometry_point_to_fixed(IcliInterfaceGeometry g, double x, double y, double *fx, double *fy) {
    if (g.orientation == 90) { *fx = y; *fy = g.reference_height - x; }
    else if (g.orientation == 180) { *fx = g.reference_width - x; *fy = g.reference_height - y; }
    else if (g.orientation == 270) { *fx = g.reference_width - y; *fy = x; }
    else { *fx = x; *fy = y; }
}
void icli_interface_geometry_fixed_to_point(IcliInterfaceGeometry g, double fx, double fy, double *x, double *y) {
    if (g.orientation == 90) { *x = g.reference_height - fy; *y = fx; }
    else if (g.orientation == 180) { *x = g.reference_width - fx; *y = g.reference_height - fy; }
    else if (g.orientation == 270) { *x = fy; *y = g.reference_width - fx; }
    else { *x = fx; *y = fy; }
}
void icli_interface_geometry_point_to_digitizer(IcliInterfaceGeometry g, double x, double y, double *nx, double *ny) {
    double fx, fy; icli_interface_geometry_point_to_fixed(g, x, y, &fx, &fy);
    *nx = fx / g.reference_width; *ny = fy / g.reference_height;
}
