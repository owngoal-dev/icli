#import "IcliPrivate.h"
#import "IcliJSON.h"
#import <ImageIO/ImageIO.h>
#import <UIKit/UIKit.h>
#include <math.h>

char *icli_bootlogo_render_json(const char *mark_path, const char *output_path, bool dark, int width, int height, double mark_points) {
    if (!mark_path || !output_path) return icli_err_json(@"mark and output paths required");
    double scale = UIScreen.mainScreen.nativeScale;
    if (width <= 0 || height <= 0) {
        CGSize n = UIScreen.mainScreen.nativeBounds.size;
        width = (int)MIN(n.width, n.height); height = (int)MAX(n.width, n.height);
    }
    if (!isfinite(scale) || scale <= 0) scale = icli_screen_metrics().scale ?: 1;
    if (width <= 0 || height <= 0 || width > 16384 || height > 16384)
        return icli_err_json(@"screen pixel size unavailable; pass --width and --height");
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:@(mark_path)], NULL);
    CGImageRef mark = source ? CGImageSourceCreateImageAtIndex(source, 0, NULL) : NULL;
    if (source) CFRelease(source);
    if (!mark) return icli_err_json(@"mark image could not be decoded");
    size_t mw = CGImageGetWidth(mark), mh = CGImageGetHeight(mark);
    double maxSide = MIN(round((mark_points > 0 ? mark_points : 128) * scale), MIN(width, height));
    double fit = MIN(maxSide / mw, maxSide / mh), fw = floor(mw * fit), fh = floor(mh * fit);
    if (fw < 1 || fh < 1) { CGImageRelease(mark); return icli_err_json(@"mark image is too small to render"); }
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate(NULL, (size_t)width, (size_t)height, 8, (size_t)width * 4, cs, (CGBitmapInfo)kCGImageAlphaNoneSkipFirst);
    CGColorSpaceRelease(cs);
    if (!ctx) { CGImageRelease(mark); return icli_err_json(@"bitmap context allocation failed"); }
    double bg = dark ? 0 : 1;
    CGContextSetRGBFillColor(ctx, bg, bg, bg, 1);
    CGContextFillRect(ctx, CGRectMake(0, 0, width, height));
    CGContextSetInterpolationQuality(ctx, kCGInterpolationNone);
    CGContextDrawImage(ctx, CGRectMake(floor((width - fw) / 2), floor((height - fh) / 2), fw, fh), mark);
    CGImageRef image = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx); CGImageRelease(mark);
    if (!image) return icli_err_json(@"boot logo could not be rendered");
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef dst = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, CFSTR("public.jpeg-2000"), 1, NULL);
    BOOL encoded = NO;
    if (dst) {
        CGImageDestinationAddImage(dst, image, (__bridge CFDictionaryRef)@{(__bridge NSString *)kCGImageDestinationLossyCompressionQuality: @1.0});
        encoded = CGImageDestinationFinalize(dst); CFRelease(dst);
    }
    CGImageRelease(image);
    if (!encoded || data.length == 0) return icli_err_json(@"ImageIO could not encode JPEG 2000");
    NSError *error = nil;
    if (![data writeToFile:@(output_path) options:NSDataWritingAtomic error:&error])
        return icli_err_json(error.localizedDescription ?: @"boot logo could not be written");
    return icli_json(@{
        @"path": @(output_path), @"width": @(width), @"height": @(height), @"scale": @(scale),
        @"appearance": dark ? @"dark" : @"light", @"mark_pixels": @[@(fw), @(fh)],
        @"bytes": @(data.length), @"format": @"public.jpeg-2000",
    });
}
