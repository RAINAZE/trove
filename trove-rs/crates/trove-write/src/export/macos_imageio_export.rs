//! Apple ImageIO export and high-quality scaling.

use super::{encode_webp_lossless_rgba, fit_dims};
use std::ffi::{c_void, CStr};
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::sync::OnceLock;

type CFTypeRef = *const c_void;
type CFAllocatorRef = *const c_void;
type CFURLRef = *const c_void;
type CFStringRef = *const c_void;
type CFDictionaryRef = *const c_void;
type CFNumberRef = *const c_void;
type CFMutableDataRef = *mut c_void;
type CFDataRef = *const c_void;
type CFIndex = isize;
type CGImageSourceRef = *const c_void;
type CGImageDestinationRef = *mut c_void;
type CGImageRef = *const c_void;
type CGColorSpaceRef = *const c_void;
type CGContextRef = *const c_void;

const K_CF_STRING_ENCODING_UTF8: u32 = 0x0800_0100;
const K_CF_NUMBER_FLOAT64_TYPE: CFIndex = 6;
const K_CF_NUMBER_INT_TYPE: CFIndex = 9;
const K_CG_IMAGE_ALPHA_PREMULTIPLIED_LAST: u32 = 1;
const K_CG_IMAGE_ALPHA_NONE_SKIP_LAST: u32 = 5;
const K_CG_BITMAP_FLOAT_COMPONENTS: u32 = 1 << 8;
#[cfg(target_endian = "little")]
const K_CG_BITMAP_BYTE_ORDER_16_HOST: u32 = 1 << 12;
#[cfg(target_endian = "big")]
const K_CG_BITMAP_BYTE_ORDER_16_HOST: u32 = 3 << 12;
const K_CG_BITMAP_BYTE_ORDER_32_BIG: u32 = 4 << 12;
const K_CG_INTERPOLATION_HIGH: i32 = 3;

#[repr(C)]
#[derive(Clone, Copy)]
struct CGPoint {
    x: f64,
    y: f64,
}
#[repr(C)]
#[derive(Clone, Copy)]
struct CGSize {
    width: f64,
    height: f64,
}
#[repr(C)]
#[derive(Clone, Copy)]
struct CGRect {
    origin: CGPoint,
    size: CGSize,
}

#[link(name = "CoreFoundation", kind = "framework")]
extern "C" {
    static kCFBooleanTrue: CFTypeRef;
    static kCFBooleanFalse: CFTypeRef;
    static kCFNull: CFTypeRef;
    static kCFTypeDictionaryKeyCallBacks: c_void;
    static kCFTypeDictionaryValueCallBacks: c_void;

    fn CFURLCreateFromFileSystemRepresentation(
        allocator: CFAllocatorRef,
        buffer: *const u8,
        buf_len: CFIndex,
        is_directory: u8,
    ) -> CFURLRef;
    fn CFStringCreateWithCString(
        alloc: CFAllocatorRef,
        c_str: *const i8,
        encoding: u32,
    ) -> CFStringRef;
    fn CFNumberCreate(
        allocator: CFAllocatorRef,
        the_type: CFIndex,
        value_ptr: *const c_void,
    ) -> CFNumberRef;
    fn CFNumberGetValue(number: CFNumberRef, the_type: CFIndex, value_ptr: *mut c_void) -> u8;
    fn CFDictionaryCreateMutable(
        allocator: CFAllocatorRef,
        capacity: CFIndex,
        key_callbacks: *const c_void,
        value_callbacks: *const c_void,
    ) -> *mut c_void;
    fn CFDictionaryCreateMutableCopy(
        allocator: CFAllocatorRef,
        capacity: CFIndex,
        the_dict: CFDictionaryRef,
    ) -> *mut c_void;
    fn CFDictionarySetValue(the_dict: *mut c_void, key: *const c_void, value: *const c_void);
    fn CFDictionaryRemoveValue(the_dict: *mut c_void, key: *const c_void);
    fn CFDictionaryGetValue(the_dict: CFDictionaryRef, key: *const c_void) -> *const c_void;
    fn CFDataCreateMutable(allocator: CFAllocatorRef, capacity: CFIndex) -> CFMutableDataRef;
    fn CFDataGetLength(the_data: CFDataRef) -> CFIndex;
    fn CFDataGetBytePtr(the_data: CFDataRef) -> *const u8;
    fn CFRelease(cf: CFTypeRef);
}

#[link(name = "ImageIO", kind = "framework")]
extern "C" {
    static kCGImageSourceThumbnailMaxPixelSize: CFStringRef;
    static kCGImageSourceCreateThumbnailFromImageAlways: CFStringRef;
    static kCGImageSourceCreateThumbnailWithTransform: CFStringRef;
    static kCGImageSourceShouldCache: CFStringRef;

    static kCGImagePropertyPixelWidth: CFStringRef;
    static kCGImagePropertyPixelHeight: CFStringRef;
    static kCGImagePropertyOrientation: CFStringRef;
    static kCGImagePropertyDepth: CFStringRef;
    static kCGImagePropertyProfileName: CFStringRef;
    static kCGImagePropertyExifDictionary: CFStringRef;
    static kCGImagePropertyGPSDictionary: CFStringRef;
    static kCGImagePropertyIPTCDictionary: CFStringRef;
    static kCGImagePropertyTIFFDictionary: CFStringRef;

    static kCGImagePropertyGIFDictionary: CFStringRef;
    static kCGImagePropertyGIFLoopCount: CFStringRef;
    static kCGImagePropertyGIFDelayTime: CFStringRef;
    static kCGImagePropertyGIFUnclampedDelayTime: CFStringRef;

    static kCGImagePropertyPNGDictionary: CFStringRef;
    static kCGImagePropertyAPNGLoopCount: CFStringRef;
    static kCGImagePropertyAPNGDelayTime: CFStringRef;
    static kCGImagePropertyAPNGUnclampedDelayTime: CFStringRef;

    static kCGImagePropertyHEICSDictionary: CFStringRef;
    static kCGImagePropertyHEICSLoopCount: CFStringRef;
    static kCGImagePropertyHEICSDelayTime: CFStringRef;
    static kCGImagePropertyHEICSUnclampedDelayTime: CFStringRef;

    static kCGImagePropertyWebPDictionary: CFStringRef;
    static kCGImagePropertyWebPLoopCount: CFStringRef;
    static kCGImagePropertyWebPDelayTime: CFStringRef;
    static kCGImagePropertyWebPUnclampedDelayTime: CFStringRef;

    static kCGImageAuxiliaryDataTypeHDRGainMap: CFStringRef;

    static kCGImageDestinationLossyCompressionQuality: CFStringRef;
    static kCGImageDestinationImageMaxPixelSize: CFStringRef;
    static kCGImageDestinationPreserveGainMap: CFStringRef;
    static kCGImageMetadataShouldExcludeGPS: CFStringRef;
    static kCGImageMetadataShouldExcludeXMP: CFStringRef;

    fn CGImageSourceCreateWithURL(url: CFURLRef, options: CFDictionaryRef) -> CGImageSourceRef;
    fn CGImageSourceGetCount(isrc: CGImageSourceRef) -> usize;
    fn CGImageSourceGetPrimaryImageIndex(isrc: CGImageSourceRef) -> usize;
    fn CGImageSourceCopyProperties(
        isrc: CGImageSourceRef,
        options: CFDictionaryRef,
    ) -> CFDictionaryRef;
    fn CGImageSourceCopyPropertiesAtIndex(
        isrc: CGImageSourceRef,
        index: usize,
        options: CFDictionaryRef,
    ) -> CFDictionaryRef;
    fn CGImageSourceCopyAuxiliaryDataInfoAtIndex(
        isrc: CGImageSourceRef,
        index: usize,
        auxiliary_image_data_type: CFStringRef,
    ) -> CFDictionaryRef;
    fn CGImageSourceCreateThumbnailAtIndex(
        isrc: CGImageSourceRef,
        index: usize,
        options: CFDictionaryRef,
    ) -> CGImageRef;
    fn CGImageSourceCreateImageAtIndex(
        isrc: CGImageSourceRef,
        index: usize,
        options: CFDictionaryRef,
    ) -> CGImageRef;
    fn CGImageDestinationCreateWithData(
        data: CFMutableDataRef,
        uti: CFStringRef,
        count: usize,
        options: CFDictionaryRef,
    ) -> CGImageDestinationRef;
    fn CGImageDestinationSetProperties(idst: CGImageDestinationRef, properties: CFDictionaryRef);
    fn CGImageDestinationAddImage(
        idst: CGImageDestinationRef,
        image: CGImageRef,
        properties: CFDictionaryRef,
    );
    fn CGImageDestinationAddImageFromSource(
        idst: CGImageDestinationRef,
        isrc: CGImageSourceRef,
        index: usize,
        properties: CFDictionaryRef,
    );
    fn CGImageDestinationFinalize(idst: CGImageDestinationRef) -> u8;
}

#[link(name = "CoreGraphics", kind = "framework")]
extern "C" {
    static kCGColorSpaceSRGB: CFStringRef;
    static kCGColorSpaceDisplayP3: CFStringRef;
    static kCGColorSpaceExtendedSRGB: CFStringRef;
    static kCGColorSpaceExtendedDisplayP3: CFStringRef;

    fn CGColorSpaceCreateWithName(name: CFStringRef) -> CGColorSpaceRef;
    fn CGColorSpaceCreateDeviceRGB() -> CGColorSpaceRef;
    fn CGColorSpaceRetain(space: CGColorSpaceRef) -> CGColorSpaceRef;
    fn CGColorSpaceGetModel(space: CGColorSpaceRef) -> i32;
    fn CGColorSpaceUsesITUR_2100TF(space: CGColorSpaceRef) -> bool;
    fn CGColorSpaceUsesExtendedRange(space: CGColorSpaceRef) -> bool;
    fn CGColorSpaceRelease(space: CGColorSpaceRef);
    fn CGImageGetColorSpace(image: CGImageRef) -> CGColorSpaceRef;
    fn CGImageGetBitsPerComponent(image: CGImageRef) -> usize;
    fn CGImageGetWidth(image: CGImageRef) -> usize;
    fn CGImageGetHeight(image: CGImageRef) -> usize;
    fn CGImageRelease(image: CGImageRef);
    fn CGBitmapContextCreate(
        data: *mut c_void,
        width: usize,
        height: usize,
        bits_per_component: usize,
        bytes_per_row: usize,
        space: CGColorSpaceRef,
        bitmap_info: u32,
    ) -> CGContextRef;
    fn CGBitmapContextCreateImage(c: CGContextRef) -> CGImageRef;
    fn CGContextSetInterpolationQuality(c: CGContextRef, quality: i32);
    fn CGContextSetRGBFillColor(c: CGContextRef, red: f64, green: f64, blue: f64, alpha: f64);
    fn CGContextFillRect(c: CGContextRef, rect: CGRect);
    fn CGContextDrawImage(c: CGContextRef, rect: CGRect, image: CGImageRef);
    fn CGContextRelease(c: CGContextRef);
}

struct CfOwned(CFTypeRef);
impl CfOwned {
    fn new(ptr: CFTypeRef) -> Option<Self> {
        if ptr.is_null() {
            None
        } else {
            Some(Self(ptr))
        }
    }
    fn as_ptr(&self) -> CFTypeRef {
        self.0
    }
}
impl Drop for CfOwned {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe { CFRelease(self.0) };
        }
    }
}

struct CgImageOwned(CGImageRef);
impl Drop for CgImageOwned {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe { CGImageRelease(self.0) };
        }
    }
}

struct CgColorSpaceOwned(CGColorSpaceRef);
impl Drop for CgColorSpaceOwned {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe { CGColorSpaceRelease(self.0) };
        }
    }
}

struct CgContextOwned(CGContextRef);
impl Drop for CgContextOwned {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe { CGContextRelease(self.0) };
        }
    }
}

fn dict_get_i32(dict: CFDictionaryRef, key: CFStringRef) -> Option<i32> {
    let val = unsafe { CFDictionaryGetValue(dict, key) };
    if val.is_null() {
        return None;
    }
    let mut out: i32 = 0;
    let ok = unsafe {
        CFNumberGetValue(
            val,
            K_CF_NUMBER_INT_TYPE,
            &mut out as *mut i32 as *mut c_void,
        )
    };
    if ok != 0 {
        Some(out)
    } else {
        None
    }
}

fn dict_get_f64(dict: CFDictionaryRef, key: CFStringRef) -> Option<f64> {
    let val = unsafe { CFDictionaryGetValue(dict, key) };
    if val.is_null() {
        return None;
    }
    let mut out: f64 = 0.0;
    let ok = unsafe {
        CFNumberGetValue(
            val,
            K_CF_NUMBER_FLOAT64_TYPE,
            &mut out as *mut f64 as *mut c_void,
        )
    };
    if ok != 0 && out.is_finite() {
        Some(out)
    } else {
        None
    }
}

fn cf_number_i32(val: i32) -> Option<CfOwned> {
    CfOwned::new(unsafe {
        CFNumberCreate(
            std::ptr::null(),
            K_CF_NUMBER_INT_TYPE,
            &val as *const i32 as *const c_void,
        )
    })
}

fn cf_number_f64(val: f64) -> Option<CfOwned> {
    CfOwned::new(unsafe {
        CFNumberCreate(
            std::ptr::null(),
            K_CF_NUMBER_FLOAT64_TYPE,
            &val as *const f64 as *const c_void,
        )
    })
}

fn cf_mutable_dict(cap: CFIndex) -> Option<CfOwned> {
    CfOwned::new(unsafe {
        CFDictionaryCreateMutable(
            std::ptr::null(),
            cap,
            std::ptr::addr_of!(kCFTypeDictionaryKeyCallBacks),
            std::ptr::addr_of!(kCFTypeDictionaryValueCallBacks),
        ) as CFTypeRef
    })
}

fn uti_for_format(fmt: &str) -> Option<&'static str> {
    match fmt {
        "jpeg" => Some("public.jpeg\0"),
        "png" => Some("public.png\0"),
        "heic" | "heic10" => Some("public.heic\0"),
        "heics" => Some("public.heics\0"),
        "avif" => Some("public.avif\0"),
        "tiff" => Some("public.tiff\0"),
        "bmp" => Some("com.microsoft.bmp\0"),
        "gif" => Some("com.compuserve.gif\0"),
        "webp" => Some("org.webmproject.webp\0"),
        _ => None,
    }
}

/// Weak-resolve an exported `const CFStringRef` symbol from loaded macOS frameworks
/// (macOS 14/15 ImageIO HDR keys) via `dlsym(RTLD_DEFAULT, ...)` so binaries built for
/// macOS 13.0 never emit hard Mach-O bindings for symbols absent on older OS releases.
pub(super) fn lookup_cfstring_symbol(sym_cstr: &CStr) -> Option<CFStringRef> {
    let sym_addr = unsafe { libc::dlsym(libc::RTLD_DEFAULT, sym_cstr.as_ptr()) };
    if sym_addr.is_null() {
        return None;
    }
    let val = unsafe { *(sym_addr as *const CFStringRef) };
    if val.is_null() {
        None
    } else {
        Some(val)
    }
}

#[inline]
fn cached_cfstring_symbol(cell: &OnceLock<Option<usize>>, sym_cstr: &CStr) -> Option<CFStringRef> {
    let addr = *cell.get_or_init(|| lookup_cfstring_symbol(sym_cstr).map(|p| p as usize));
    addr.map(|p| p as CFStringRef)
}

/// macOS 14.0+ `kCGImageSourceDecodeRequest`
fn sym_decode_request() -> Option<CFStringRef> {
    static CELL: OnceLock<Option<usize>> = OnceLock::new();
    cached_cfstring_symbol(&CELL, c"kCGImageSourceDecodeRequest")
}

/// macOS 14.0+ `kCGImageSourceDecodeToHDR`
fn sym_decode_to_hdr() -> Option<CFStringRef> {
    static CELL: OnceLock<Option<usize>> = OnceLock::new();
    cached_cfstring_symbol(&CELL, c"kCGImageSourceDecodeToHDR")
}

/// macOS 15.0+ `kCGImageAuxiliaryDataTypeISOGainMap`
fn sym_aux_iso_gain_map() -> Option<CFStringRef> {
    static CELL: OnceLock<Option<usize>> = OnceLock::new();
    cached_cfstring_symbol(&CELL, c"kCGImageAuxiliaryDataTypeISOGainMap")
}

/// macOS 15.0+ `kCGImageDestinationEncodeRequest`
fn sym_encode_request() -> Option<CFStringRef> {
    static CELL: OnceLock<Option<usize>> = OnceLock::new();
    cached_cfstring_symbol(&CELL, c"kCGImageDestinationEncodeRequest")
}

/// macOS 15.0+ `kCGImageDestinationEncodeToISOHDR`
fn sym_encode_to_iso_hdr() -> Option<CFStringRef> {
    static CELL: OnceLock<Option<usize>> = OnceLock::new();
    cached_cfstring_symbol(&CELL, c"kCGImageDestinationEncodeToISOHDR")
}

/// macOS 15.0+ `kCGImageDestinationEncodeToISOGainmap`
fn sym_encode_to_iso_gainmap() -> Option<CFStringRef> {
    static CELL: OnceLock<Option<usize>> = OnceLock::new();
    cached_cfstring_symbol(&CELL, c"kCGImageDestinationEncodeToISOGainmap")
}

fn source_has_gain_map(src: CGImageSourceRef, index: usize) -> bool {
    let hdr = CfOwned::new(unsafe {
        CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, index, kCGImageAuxiliaryDataTypeHDRGainMap)
            as CFTypeRef
    });
    if hdr.is_some() {
        return true;
    }
    if let Some(iso_key) = sym_aux_iso_gain_map() {
        let iso = CfOwned::new(unsafe {
            CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, index, iso_key) as CFTypeRef
        });
        return iso.is_some();
    }
    false
}

fn extract_loop_count(container_props: Option<CFDictionaryRef>) -> i32 {
    let Some(props) = container_props else {
        return 0;
    };
    let pairs = unsafe {
        [
            (kCGImagePropertyGIFDictionary, kCGImagePropertyGIFLoopCount),
            (kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGLoopCount),
            (
                kCGImagePropertyHEICSDictionary,
                kCGImagePropertyHEICSLoopCount,
            ),
            (
                kCGImagePropertyWebPDictionary,
                kCGImagePropertyWebPLoopCount,
            ),
        ]
    };
    for (dict_key, loop_key) in pairs {
        let sub = unsafe { CFDictionaryGetValue(props, dict_key) };
        if !sub.is_null() {
            if let Some(lc) = dict_get_i32(sub, loop_key) {
                return lc.max(0);
            }
        }
    }
    0
}

fn extract_frame_delay_sec(frame_props: Option<CFDictionaryRef>) -> f64 {
    let Some(props) = frame_props else {
        return 0.1;
    };
    let triples = unsafe {
        [
            (
                kCGImagePropertyGIFDictionary,
                kCGImagePropertyGIFUnclampedDelayTime,
                kCGImagePropertyGIFDelayTime,
            ),
            (
                kCGImagePropertyPNGDictionary,
                kCGImagePropertyAPNGUnclampedDelayTime,
                kCGImagePropertyAPNGDelayTime,
            ),
            (
                kCGImagePropertyHEICSDictionary,
                kCGImagePropertyHEICSUnclampedDelayTime,
                kCGImagePropertyHEICSDelayTime,
            ),
            (
                kCGImagePropertyWebPDictionary,
                kCGImagePropertyWebPUnclampedDelayTime,
                kCGImagePropertyWebPDelayTime,
            ),
        ]
    };
    for (dict_key, unclamped_key, clamped_key) in triples {
        let sub = unsafe { CFDictionaryGetValue(props, dict_key) };
        if !sub.is_null() {
            if let Some(d) = dict_get_f64(sub, unclamped_key) {
                if d > 0.0 {
                    return d;
                }
            }
            if let Some(d) = dict_get_f64(sub, clamped_key) {
                if d > 0.0 {
                    return d;
                }
            }
        }
    }
    0.1
}

/// Decode a single frame from `CGImageSource` with EXIF transform applied and optional HDR headroom.
fn decode_frame(
    src: CGImageSourceRef,
    index: usize,
    orient: u16,
    decode_max_dim: i32,
    decode_hdr: bool,
) -> Option<CgImageOwned> {
    let opts = cf_mutable_dict(6)?;
    unsafe {
        CFDictionarySetValue(
            opts.as_ptr() as *mut c_void,
            kCGImageSourceShouldCache,
            kCFBooleanFalse,
        );
        if decode_hdr {
            if let (Some(req_k), Some(hdr_v)) = (sym_decode_request(), sym_decode_to_hdr()) {
                CFDictionarySetValue(opts.as_ptr() as *mut c_void, req_k, hdr_v);
            }
        }
    }
    let raw = if decode_max_dim > 0 {
        let max_num = cf_number_i32(decode_max_dim)?;
        unsafe {
            CFDictionarySetValue(
                opts.as_ptr() as *mut c_void,
                kCGImageSourceThumbnailMaxPixelSize,
                max_num.as_ptr(),
            );
            CFDictionarySetValue(
                opts.as_ptr() as *mut c_void,
                kCGImageSourceCreateThumbnailFromImageAlways,
                kCFBooleanTrue,
            );
            CFDictionarySetValue(
                opts.as_ptr() as *mut c_void,
                kCGImageSourceCreateThumbnailWithTransform,
                kCFBooleanTrue,
            );
            let thumb = CGImageSourceCreateThumbnailAtIndex(src, index, opts.as_ptr());
            if !thumb.is_null() {
                thumb
            } else {
                CGImageSourceCreateImageAtIndex(src, index, opts.as_ptr())
            }
        }
    } else if orient > 1 {
        unsafe {
            CFDictionarySetValue(
                opts.as_ptr() as *mut c_void,
                kCGImageSourceCreateThumbnailFromImageAlways,
                kCFBooleanTrue,
            );
            CFDictionarySetValue(
                opts.as_ptr() as *mut c_void,
                kCGImageSourceCreateThumbnailWithTransform,
                kCFBooleanTrue,
            );
            let thumb = CGImageSourceCreateThumbnailAtIndex(src, index, opts.as_ptr());
            if !thumb.is_null() {
                thumb
            } else {
                CGImageSourceCreateImageAtIndex(src, index, opts.as_ptr())
            }
        }
    } else {
        unsafe { CGImageSourceCreateImageAtIndex(src, index, opts.as_ptr()) }
    };
    if raw.is_null() {
        None
    } else {
        Some(CgImageOwned(raw))
    }
}

enum RenderedBuffer {
    HighPrecision(CgImageOwned),
    Rgba8 { image: CgImageOwned, bytes: Vec<u8> },
}

/// Render `decoded` into `(dst_w, dst_h)` using a 3-tier precision cascade:
/// 1. 16-bit float (`rgba16Float`) when `prefer_float16` (HDR / 10-bit HEIC / AVIF / extended gamut)
/// 2. 16-bit integer (`rgba16`) preserving exact RGB ICC profile with zero 8-bit banding
/// 3. 8-bit RGBA (`rgba8`) when `force_rgba8` (GIF/BMP/VP8L) or exotic ICC fallback.
fn render_scaled_image(
    decoded: CGImageRef,
    dst_w: u32,
    dst_h: u32,
    opaque_fmt: bool,
    color_profile: &str,
    prefer_float16: bool,
    force_rgba8: bool,
) -> Result<RenderedBuffer, String> {
    let w_us = dst_w as usize;
    let h_us = dst_h as usize;
    let alpha_bits = if opaque_fmt {
        K_CG_IMAGE_ALPHA_NONE_SKIP_LAST
    } else {
        K_CG_IMAGE_ALPHA_PREMULTIPLIED_LAST
    };
    let rect = CGRect {
        origin: CGPoint { x: 0.0, y: 0.0 },
        size: CGSize {
            width: dst_w as f64,
            height: dst_h as f64,
        },
    };

    let pick_cs = |want_extended: bool| -> Option<CgColorSpaceOwned> {
        let raw_cs = unsafe {
            let chosen = match color_profile {
                "p3" => {
                    if want_extended {
                        CGColorSpaceCreateWithName(kCGColorSpaceExtendedDisplayP3)
                    } else {
                        CGColorSpaceCreateWithName(kCGColorSpaceDisplayP3)
                    }
                }
                "srgb" => {
                    if want_extended {
                        CGColorSpaceCreateWithName(kCGColorSpaceExtendedSRGB)
                    } else {
                        CGColorSpaceCreateWithName(kCGColorSpaceSRGB)
                    }
                }
                _ => {
                    let src_cs = CGImageGetColorSpace(decoded);
                    if !src_cs.is_null() && CGColorSpaceGetModel(src_cs) == 1 {
                        if want_extended
                            && !CGColorSpaceUsesExtendedRange(src_cs)
                            && !CGColorSpaceUsesITUR_2100TF(src_cs)
                        {
                            CGColorSpaceCreateWithName(kCGColorSpaceExtendedDisplayP3)
                        } else {
                            CGColorSpaceRetain(src_cs)
                        }
                    } else if want_extended {
                        CGColorSpaceCreateWithName(kCGColorSpaceExtendedDisplayP3)
                    } else {
                        CGColorSpaceCreateWithName(kCGColorSpaceSRGB)
                    }
                }
            };
            if chosen.is_null() {
                CGColorSpaceCreateDeviceRGB()
            } else {
                chosen
            }
        };
        if raw_cs.is_null() {
            None
        } else {
            Some(CgColorSpaceOwned(raw_cs))
        }
    };

    // Tier 1: 16-bit float (`rgba16Float`) for HDR / 10-bit / extended range fidelity
    if !force_rgba8 && prefer_float16 {
        let row_bytes = w_us
            .checked_mul(8)
            .ok_or_else(|| "目标 16-bit float 行字节溢出".to_string())?;
        let buf_len = row_bytes
            .checked_mul(h_us)
            .ok_or_else(|| "目标 16-bit float 缓冲区溢出".to_string())?;
        if let Some(cs) = pick_cs(true) {
            let mut f16_buf = vec![0u8; buf_len];
            let bitmap_info =
                alpha_bits | K_CG_BITMAP_FLOAT_COMPONENTS | K_CG_BITMAP_BYTE_ORDER_16_HOST;
            let raw_ctx = unsafe {
                CGBitmapContextCreate(
                    f16_buf.as_mut_ptr() as *mut c_void,
                    w_us,
                    h_us,
                    16,
                    row_bytes,
                    cs.0,
                    bitmap_info,
                )
            };
            if !raw_ctx.is_null() {
                let ctx = CgContextOwned(raw_ctx);
                unsafe {
                    CGContextSetInterpolationQuality(ctx.0, K_CG_INTERPOLATION_HIGH);
                    if opaque_fmt {
                        CGContextSetRGBFillColor(ctx.0, 1.0, 1.0, 1.0, 1.0);
                        CGContextFillRect(ctx.0, rect);
                    }
                    CGContextDrawImage(ctx.0, rect, decoded);
                }
                let raw_out = unsafe { CGBitmapContextCreateImage(ctx.0) };
                if !raw_out.is_null() {
                    return Ok(RenderedBuffer::HighPrecision(CgImageOwned(raw_out)));
                }
            }
        }
    }

    // Tier 2: 16-bit integer (`rgba16`) preserving exact RGB ICC profile with zero 8-bit banding
    if !force_rgba8 {
        let row_bytes = w_us
            .checked_mul(8)
            .ok_or_else(|| "目标 16-bit 行字节溢出".to_string())?;
        let buf_len = row_bytes
            .checked_mul(h_us)
            .ok_or_else(|| "目标 16-bit 缓冲区溢出".to_string())?;
        if let Some(cs) = pick_cs(false) {
            let mut u16_buf = vec![0u8; buf_len];
            let bitmap_info = alpha_bits | K_CG_BITMAP_BYTE_ORDER_16_HOST;
            let raw_ctx = unsafe {
                CGBitmapContextCreate(
                    u16_buf.as_mut_ptr() as *mut c_void,
                    w_us,
                    h_us,
                    16,
                    row_bytes,
                    cs.0,
                    bitmap_info,
                )
            };
            if !raw_ctx.is_null() {
                let ctx = CgContextOwned(raw_ctx);
                unsafe {
                    CGContextSetInterpolationQuality(ctx.0, K_CG_INTERPOLATION_HIGH);
                    if opaque_fmt {
                        CGContextSetRGBFillColor(ctx.0, 1.0, 1.0, 1.0, 1.0);
                        CGContextFillRect(ctx.0, rect);
                    }
                    CGContextDrawImage(ctx.0, rect, decoded);
                }
                let raw_out = unsafe { CGBitmapContextCreateImage(ctx.0) };
                if !raw_out.is_null() {
                    return Ok(RenderedBuffer::HighPrecision(CgImageOwned(raw_out)));
                }
            }
        }
    }

    // Tier 3: 8-bit RGBA (`rgba8`) for GIF / BMP / VP8L WebP / fallback
    let cs = pick_cs(false).ok_or_else(|| "无法创建目标色彩空间".to_string())?;
    let row_bytes = w_us
        .checked_mul(4)
        .ok_or_else(|| "目标图像行字节溢出".to_string())?;
    let buf_len = row_bytes
        .checked_mul(h_us)
        .ok_or_else(|| "目标图像缓冲区溢出".to_string())?;
    let mut rgba = vec![0u8; buf_len];
    let bitmap_info = alpha_bits | K_CG_BITMAP_BYTE_ORDER_32_BIG;
    let raw_ctx = unsafe {
        CGBitmapContextCreate(
            rgba.as_mut_ptr() as *mut c_void,
            w_us,
            h_us,
            8,
            row_bytes,
            cs.0,
            bitmap_info,
        )
    };
    if raw_ctx.is_null() {
        return Err("无法创建导出位图上下文".into());
    }
    let ctx = CgContextOwned(raw_ctx);
    unsafe {
        CGContextSetInterpolationQuality(ctx.0, K_CG_INTERPOLATION_HIGH);
        if opaque_fmt {
            CGContextSetRGBFillColor(ctx.0, 1.0, 1.0, 1.0, 1.0);
            CGContextFillRect(ctx.0, rect);
        }
        CGContextDrawImage(ctx.0, rect, decoded);
    }
    let raw_out = unsafe { CGBitmapContextCreateImage(ctx.0) };
    if raw_out.is_null() {
        return Err("无法从位图上下文生成 CGImage".into());
    }
    drop(ctx);
    Ok(RenderedBuffer::Rgba8 {
        image: CgImageOwned(raw_out),
        bytes: rgba,
    })
}

fn finalize_dest_bytes(
    dest: &CfOwned,
    cf_data: &CfOwned,
    uti_nul: &str,
) -> Result<Vec<u8>, String> {
    let ok = unsafe { CGImageDestinationFinalize(dest.as_ptr() as CGImageDestinationRef) };
    if ok == 0 {
        return Err(format!(
            "ImageIO 编码输出失败（{}）",
            uti_nul.trim_end_matches('\0')
        ));
    }
    let len = unsafe { CFDataGetLength(cf_data.as_ptr()) };
    if len <= 0 {
        return Err("ImageIO 编码输出为空".into());
    }
    let ptr = unsafe { CFDataGetBytePtr(cf_data.as_ptr()) };
    if ptr.is_null() {
        return Err("ImageIO 输出指针为空".into());
    }
    let slice = unsafe { std::slice::from_raw_parts(ptr, len as usize) };
    Ok(slice.to_vec())
}

/// Native Apple ImageIO path using `CGImageDestinationAddImageFromSource` +
/// `kCGImageDestinationPreserveGainMap` (+ `kCGImageDestinationImageMaxPixelSize` on downscale)
/// so HDR Gain Maps are preserved and proportionally scaled with full fidelity.
fn try_transcode_preserving_gain_map(
    src: CGImageSourceRef,
    primary_idx: usize,
    uti_nul: &str,
    target_fmt: &str,
    src_max_dim: u32,
    dst_max_dim: u32,
    quality: u8,
    strip_metadata: bool,
) -> Option<Vec<u8>> {
    let cf_data = CfOwned::new(unsafe { CFDataCreateMutable(std::ptr::null(), 0) as CFTypeRef })?;
    let cf_uti = CfOwned::new(unsafe {
        CFStringCreateWithCString(
            std::ptr::null(),
            uti_nul.as_ptr() as *const i8,
            K_CF_STRING_ENCODING_UTF8,
        )
    })?;
    let dest = CfOwned::new(unsafe {
        CGImageDestinationCreateWithData(
            cf_data.as_ptr() as CFMutableDataRef,
            cf_uti.as_ptr(),
            1,
            std::ptr::null(),
        ) as CFTypeRef
    })?;
    let props = cf_mutable_dict(12)?;
    let q_num = cf_number_f64((quality.clamp(1, 100) as f64) / 100.0)?;
    let max_px_num = if dst_max_dim > 0 && dst_max_dim < src_max_dim {
        cf_number_i32(dst_max_dim as i32)
    } else {
        None
    };
    let depth_num = if matches!(target_fmt, "heic10" | "avif") {
        cf_number_i32(10)
    } else {
        None
    };

    unsafe {
        CFDictionarySetValue(
            props.as_ptr() as *mut c_void,
            kCGImageDestinationPreserveGainMap,
            kCFBooleanTrue,
        );
        if matches!(target_fmt, "jpeg" | "heic" | "heic10" | "avif") {
            CFDictionarySetValue(
                props.as_ptr() as *mut c_void,
                kCGImageDestinationLossyCompressionQuality,
                q_num.as_ptr(),
            );
        }
        if let Some(ref mnum) = max_px_num {
            CFDictionarySetValue(
                props.as_ptr() as *mut c_void,
                kCGImageDestinationImageMaxPixelSize,
                mnum.as_ptr(),
            );
        }
        if let Some(ref dnum) = depth_num {
            CFDictionarySetValue(
                props.as_ptr() as *mut c_void,
                kCGImagePropertyDepth,
                dnum.as_ptr(),
            );
            if let (Some(req_k), Some(gm_v)) = (sym_encode_request(), sym_encode_to_iso_gainmap()) {
                CFDictionarySetValue(props.as_ptr() as *mut c_void, req_k, gm_v);
            }
        }
        if strip_metadata {
            CFDictionarySetValue(
                props.as_ptr() as *mut c_void,
                kCGImageMetadataShouldExcludeGPS,
                kCFBooleanTrue,
            );
            CFDictionarySetValue(
                props.as_ptr() as *mut c_void,
                kCGImageMetadataShouldExcludeXMP,
                kCFBooleanTrue,
            );
            CFDictionarySetValue(
                props.as_ptr() as *mut c_void,
                kCGImagePropertyExifDictionary,
                kCFNull,
            );
            CFDictionarySetValue(
                props.as_ptr() as *mut c_void,
                kCGImagePropertyGPSDictionary,
                kCFNull,
            );
            CFDictionarySetValue(
                props.as_ptr() as *mut c_void,
                kCGImagePropertyIPTCDictionary,
                kCFNull,
            );
            CFDictionarySetValue(
                props.as_ptr() as *mut c_void,
                kCGImagePropertyTIFFDictionary,
                kCFNull,
            );
        }
        CGImageDestinationAddImageFromSource(
            dest.as_ptr() as CGImageDestinationRef,
            src,
            primary_idx,
            props.as_ptr(),
        );
    }
    finalize_dest_bytes(&dest, &cf_data, uti_nul).ok()
}

/// Multi-frame animated transcode/resize preserving every frame, delay time, and loop count
/// for GIF, APNG (`png`), and HEICS (`heics`).
#[allow(clippy::too_many_arguments)]
fn transcode_animated_sequence(
    src: CGImageSourceRef,
    frame_count: usize,
    target_fmt: &str,
    uti_nul: &str,
    dst_w: u32,
    dst_h: u32,
    quality: u8,
    color_profile: &str,
    orient: u16,
) -> Result<Vec<u8>, String> {
    let cf_data = CfOwned::new(unsafe { CFDataCreateMutable(std::ptr::null(), 0) as CFTypeRef })
        .ok_or_else(|| "无法分配动图输出 CFMutableData".to_string())?;
    let cf_uti = CfOwned::new(unsafe {
        CFStringCreateWithCString(
            std::ptr::null(),
            uti_nul.as_ptr() as *const i8,
            K_CF_STRING_ENCODING_UTF8,
        )
    })
    .ok_or_else(|| "无法构造动图目标 UTI".to_string())?;

    let dest = CfOwned::new(unsafe {
        CGImageDestinationCreateWithData(
            cf_data.as_ptr() as CFMutableDataRef,
            cf_uti.as_ptr(),
            frame_count,
            std::ptr::null(),
        ) as CFTypeRef
    })
    .ok_or_else(|| {
        format!(
            "系统 ImageIO 不支持动图编码 {}",
            uti_nul.trim_end_matches('\0')
        )
    })?;

    let container_props =
        CfOwned::new(unsafe { CGImageSourceCopyProperties(src, std::ptr::null()) as CFTypeRef });
    let loop_count = extract_loop_count(container_props.as_ref().map(|p| p.as_ptr()));
    let (fmt_dict_key, loop_key, unclamped_key, delay_key) = unsafe {
        match target_fmt {
            "gif" => (
                kCGImagePropertyGIFDictionary,
                kCGImagePropertyGIFLoopCount,
                kCGImagePropertyGIFUnclampedDelayTime,
                kCGImagePropertyGIFDelayTime,
            ),
            "heics" => (
                kCGImagePropertyHEICSDictionary,
                kCGImagePropertyHEICSLoopCount,
                kCGImagePropertyHEICSUnclampedDelayTime,
                kCGImagePropertyHEICSDelayTime,
            ),
            _ => (
                kCGImagePropertyPNGDictionary,
                kCGImagePropertyAPNGLoopCount,
                kCGImagePropertyAPNGUnclampedDelayTime,
                kCGImagePropertyAPNGDelayTime,
            ),
        }
    };

    if let (Some(outer), Some(inner), Some(lc_num)) = (
        cf_mutable_dict(2),
        cf_mutable_dict(2),
        cf_number_i32(loop_count),
    ) {
        unsafe {
            CFDictionarySetValue(inner.as_ptr() as *mut c_void, loop_key, lc_num.as_ptr());
            CFDictionarySetValue(outer.as_ptr() as *mut c_void, fmt_dict_key, inner.as_ptr());
            CGImageDestinationSetProperties(dest.as_ptr() as CGImageDestinationRef, outer.as_ptr());
        }
    }

    let force_rgba8 = target_fmt == "gif";
    let q_num = if target_fmt == "heics" {
        cf_number_f64((quality.clamp(1, 100) as f64) / 100.0)
    } else {
        None
    };

    for idx in 0..frame_count {
        let fprops = CfOwned::new(unsafe {
            CGImageSourceCopyPropertiesAtIndex(src, idx, std::ptr::null()) as CFTypeRef
        });
        let delay_sec = extract_frame_delay_sec(fprops.as_ref().map(|p| p.as_ptr()));
        let frame_orient = fprops
            .as_ref()
            .and_then(|p| dict_get_i32(p.as_ptr(), unsafe { kCGImagePropertyOrientation }))
            .and_then(|v| u16::try_from(v).ok())
            .unwrap_or(orient);
        let decoded = decode_frame(src, idx, frame_orient, 0, false)
            .ok_or_else(|| format!("无法解码动图第 {idx} 帧"))?;
        let rendered = render_scaled_image(
            decoded.0,
            dst_w,
            dst_h,
            false,
            color_profile,
            false,
            force_rgba8,
        )?;
        let frame_cg = match &rendered {
            RenderedBuffer::HighPrecision(img) => img.0,
            RenderedBuffer::Rgba8 { image, .. } => image.0,
        };

        let outer_frame = cf_mutable_dict(3);
        let inner_delay = cf_mutable_dict(3);
        let d_num = cf_number_f64(delay_sec);
        let clamped_d = cf_number_f64(delay_sec.max(0.02));
        if let (Some(ref outer), Some(ref inner), Some(ref dn), Some(ref cdn)) =
            (&outer_frame, &inner_delay, &d_num, &clamped_d)
        {
            unsafe {
                CFDictionarySetValue(inner.as_ptr() as *mut c_void, unclamped_key, dn.as_ptr());
                CFDictionarySetValue(inner.as_ptr() as *mut c_void, delay_key, cdn.as_ptr());
                CFDictionarySetValue(outer.as_ptr() as *mut c_void, fmt_dict_key, inner.as_ptr());
                if let Some(ref qn) = q_num {
                    CFDictionarySetValue(
                        outer.as_ptr() as *mut c_void,
                        kCGImageDestinationLossyCompressionQuality,
                        qn.as_ptr(),
                    );
                }
                CGImageDestinationAddImage(
                    dest.as_ptr() as CGImageDestinationRef,
                    frame_cg,
                    outer.as_ptr(),
                );
            }
        } else {
            unsafe {
                CGImageDestinationAddImage(
                    dest.as_ptr() as CGImageDestinationRef,
                    frame_cg,
                    std::ptr::null(),
                );
            }
        }
    }

    finalize_dest_bytes(&dest, &cf_data, uti_nul)
}

#[allow(clippy::too_many_arguments)]
fn encode_cgimage_via_imageio(
    img: CGImageRef,
    uti_nul: &str,
    quality: Option<u8>,
    src_props: Option<CFDictionaryRef>,
    strip_metadata: bool,
    color_profile: &str,
    target_bit_depth: Option<i32>,
    hdr_encode_request: Option<CFStringRef>,
) -> Result<Vec<u8>, String> {
    let cf_data = CfOwned::new(unsafe { CFDataCreateMutable(std::ptr::null(), 0) as CFTypeRef })
        .ok_or_else(|| "无法分配 CFMutableData".to_string())?;
    let cf_uti = CfOwned::new(unsafe {
        CFStringCreateWithCString(
            std::ptr::null(),
            uti_nul.as_ptr() as *const i8,
            K_CF_STRING_ENCODING_UTF8,
        )
    })
    .ok_or_else(|| "无法构造目标格式 UTI".to_string())?;

    let dest = CfOwned::new(unsafe {
        CGImageDestinationCreateWithData(
            cf_data.as_ptr() as CFMutableDataRef,
            cf_uti.as_ptr(),
            1,
            std::ptr::null(),
        ) as CFTypeRef
    })
    .ok_or_else(|| {
        format!(
            "系统 ImageIO 不支持编码格式 {}",
            uti_nul.trim_end_matches('\0')
        )
    })?;

    let mdict = if !strip_metadata {
        if let Some(sp) = src_props {
            let mcopy = unsafe { CFDictionaryCreateMutableCopy(std::ptr::null(), 0, sp) };
            if !mcopy.is_null() {
                unsafe {
                    // Pixels are already upright & resized; clear stale geometry/profile tags.
                    CFDictionaryRemoveValue(mcopy, kCGImagePropertyOrientation);
                    CFDictionaryRemoveValue(mcopy, kCGImagePropertyPixelWidth);
                    CFDictionaryRemoveValue(mcopy, kCGImagePropertyPixelHeight);
                    if color_profile != "preserve" {
                        CFDictionaryRemoveValue(mcopy, kCGImagePropertyProfileName);
                    }
                }
                CfOwned::new(mcopy as CFTypeRef)
            } else {
                cf_mutable_dict(6)
            }
        } else {
            cf_mutable_dict(6)
        }
    } else {
        cf_mutable_dict(6)
    };

    let q_num_guard = quality.and_then(|q| cf_number_f64((q.clamp(1, 100) as f64) / 100.0));
    let depth_num_guard = target_bit_depth.and_then(cf_number_i32);

    if let Some(ref d) = mdict {
        let ptr = d.as_ptr() as *mut c_void;
        unsafe {
            if let Some(ref qn) = q_num_guard {
                CFDictionarySetValue(ptr, kCGImageDestinationLossyCompressionQuality, qn.as_ptr());
            }
            if let Some(ref dn) = depth_num_guard {
                CFDictionarySetValue(ptr, kCGImagePropertyDepth, dn.as_ptr());
            }
            if let Some(req) = hdr_encode_request {
                if let Some(req_k) = sym_encode_request() {
                    CFDictionarySetValue(ptr, req_k, req);
                }
            }
            if strip_metadata {
                CFDictionarySetValue(ptr, kCGImageMetadataShouldExcludeGPS, kCFBooleanTrue);
                CFDictionarySetValue(ptr, kCGImageMetadataShouldExcludeXMP, kCFBooleanTrue);
            }
        }
    }

    let props_ptr = mdict
        .as_ref()
        .map(|d| d.as_ptr())
        .unwrap_or(std::ptr::null());
    unsafe {
        CGImageDestinationAddImage(dest.as_ptr() as CGImageDestinationRef, img, props_ptr);
    }
    finalize_dest_bytes(&dest, &cf_data, uti_nul)
}

pub(super) fn transcode_and_scale(
    src_path: &Path,
    target_fmt: &str,
    max_size: Option<u32>,
    quality: u8,
    strip_metadata: bool,
    color_profile: &str,
) -> Result<super::TranscodeOutput, String> {
    let bytes = src_path.as_os_str().as_bytes();
    if bytes.is_empty() {
        return Err("源文件路径为空".into());
    }
    let url = CfOwned::new(unsafe {
        CFURLCreateFromFileSystemRepresentation(
            std::ptr::null(),
            bytes.as_ptr(),
            bytes.len() as CFIndex,
            0,
        )
    })
    .ok_or_else(|| "无法创建源文件 CFURL".to_string())?;
    let src = CfOwned::new(unsafe { CGImageSourceCreateWithURL(url.as_ptr(), std::ptr::null()) })
        .ok_or_else(|| format!("ImageIO 无法打开源文件：{}", src_path.display()))?;

    let total_frames = unsafe { CGImageSourceGetCount(src.as_ptr()) };
    let primary_idx = if total_frames > 1 {
        let idx = unsafe { CGImageSourceGetPrimaryImageIndex(src.as_ptr()) };
        if idx < total_frames {
            idx
        } else {
            0
        }
    } else {
        0
    };

    // Read visual dimensions (with EXIF orientation) and source metadata dictionary
    let mut src_w = 0u32;
    let mut src_h = 0u32;
    let mut orient = 1u16;
    let src_props = CfOwned::new(unsafe {
        CGImageSourceCopyPropertiesAtIndex(src.as_ptr(), primary_idx, std::ptr::null())
    });
    if let Some(ref props) = src_props {
        let pw = dict_get_i32(props.as_ptr(), unsafe { kCGImagePropertyPixelWidth })
            .unwrap_or(0)
            .max(0) as u32;
        let ph = dict_get_i32(props.as_ptr(), unsafe { kCGImagePropertyPixelHeight })
            .unwrap_or(0)
            .max(0) as u32;
        orient = dict_get_i32(props.as_ptr(), unsafe { kCGImagePropertyOrientation })
            .and_then(|v| u16::try_from(v).ok())
            .unwrap_or(1);
        if matches!(orient, 5..=8) {
            src_w = ph;
            src_h = pw;
        } else {
            src_w = pw;
            src_h = ph;
        }
    }

    // Multi-frame animation path: preserve ALL frames, per-frame delays, and loop count
    // for GIF / APNG (`png`) / HEICS (`heics`).
    if total_frames > 1
        && total_frames <= super::MAX_ANIM_EXPORT_FRAMES
        && matches!(target_fmt, "gif" | "png" | "heics")
    {
        let first = decode_frame(src.as_ptr(), 0, orient, 0, false)
            .ok_or_else(|| format!("无法解码动图首帧：{}", src_path.display()))?;
        if src_w == 0 || src_h == 0 {
            src_w = unsafe { CGImageGetWidth(first.0) } as u32;
            src_h = unsafe { CGImageGetHeight(first.0) } as u32;
        }
        drop(first);
        let (dst_w, dst_h) = fit_dims(src_w, src_h, max_size);
        if dst_w > 0 && dst_h > 0 {
            if let Some(uti) = uti_for_format(target_fmt) {
                let encoded = transcode_animated_sequence(
                    src.as_ptr(),
                    total_frames,
                    target_fmt,
                    uti,
                    dst_w,
                    dst_h,
                    quality,
                    color_profile,
                    orient,
                )?;
                return Ok(super::TranscodeOutput {
                    data: encoded,
                    src_dims: (src_w, src_h),
                    dst_dims: (dst_w, dst_h),
                    webp_vp8l_fallback: false,
                });
            }
        }
    }

    let has_gain_map = source_has_gain_map(src.as_ptr(), primary_idx);

    // Native HDR Gain Map preservation path (macOS 15+ `kCGImageDestinationPreserveGainMap`
    // + proportional Gain Map scaling via `kCGImageDestinationImageMaxPixelSize`).
    if total_frames <= 1
        && has_gain_map
        && color_profile == "preserve"
        && matches!(target_fmt, "jpeg" | "heic" | "heic10" | "avif")
        && src_w > 0
        && src_h > 0
    {
        let (dst_w, dst_h) = fit_dims(src_w, src_h, max_size);
        if let Some(uti) = uti_for_format(target_fmt) {
            if let Some(encoded) = try_transcode_preserving_gain_map(
                src.as_ptr(),
                primary_idx,
                uti,
                target_fmt,
                src_w.max(src_h),
                dst_w.max(dst_h),
                quality,
                strip_metadata,
            ) {
                return Ok(super::TranscodeOutput {
                    data: encoded,
                    src_dims: (src_w, src_h),
                    dst_dims: (dst_w, dst_h),
                    webp_vp8l_fallback: false,
                });
            }
        }
    }

    // Decode with EXIF transform applied (+ HDR headroom when source is HDR / >8bpc).
    let preliminary_target = if src_w > 0 && src_h > 0 {
        fit_dims(src_w, src_h, max_size)
    } else {
        (0, 0)
    };
    let decode_max_dim: i32 = if preliminary_target.0 > 0 && preliminary_target.1 > 0 {
        preliminary_target.0.max(preliminary_target.1) as i32
    } else if let Some(m) = max_size {
        m as i32
    } else {
        0
    };
    let target_supports_hdr = matches!(
        target_fmt,
        "heic" | "heic10" | "avif" | "png" | "tiff" | "jpeg"
    );
    let src_depth = src_props
        .as_ref()
        .and_then(|p| dict_get_i32(p.as_ptr(), unsafe { kCGImagePropertyDepth }))
        .unwrap_or(8);
    let decode_hdr = target_supports_hdr && (has_gain_map || src_depth > 8);

    let decoded = decode_frame(
        src.as_ptr(),
        primary_idx,
        orient,
        decode_max_dim,
        decode_hdr,
    )
    .or_else(|| decode_frame(src.as_ptr(), primary_idx, orient, decode_max_dim, false))
    .ok_or_else(|| format!("无法解码源图片：{}", src_path.display()))?;

    let dec_w = unsafe { CGImageGetWidth(decoded.0) } as u32;
    let dec_h = unsafe { CGImageGetHeight(decoded.0) } as u32;
    if dec_w == 0 || dec_h == 0 {
        return Err("解码后的图片尺寸为 0".into());
    }
    if src_w == 0 || src_h == 0 {
        src_w = dec_w;
        src_h = dec_h;
    }
    let (dst_w, dst_h) = fit_dims(src_w, src_h, max_size);

    let dec_bpc = unsafe { CGImageGetBitsPerComponent(decoded.0) };
    let dec_is_hdr = unsafe {
        let scs = CGImageGetColorSpace(decoded.0);
        has_gain_map
            || (!scs.is_null()
                && (CGColorSpaceUsesITUR_2100TF(scs) || CGColorSpaceUsesExtendedRange(scs)))
    };
    let prefer_float16 =
        dec_is_hdr || dec_bpc > 8 || src_depth > 8 || matches!(target_fmt, "heic10" | "avif");
    let opaque_fmt = matches!(target_fmt, "jpeg" | "bmp");
    let force_rgba8 = matches!(target_fmt, "webp" | "gif" | "bmp");

    let rendered = render_scaled_image(
        decoded.0,
        dst_w,
        dst_h,
        opaque_fmt,
        color_profile,
        prefer_float16,
        force_rgba8,
    )?;
    let sp_opt = src_props.as_ref().map(|p| p.as_ptr());

    if target_fmt == "webp" {
        let (out_img, mut rgba) = match rendered {
            RenderedBuffer::Rgba8 { image, bytes } => (image, bytes),
            RenderedBuffer::HighPrecision(_) => {
                return Err("WebP 编码需要 8-bit RGBA 缓冲区".into());
            }
        };
        if let Some(uti) = uti_for_format("webp") {
            if let Ok(encoded) = encode_cgimage_via_imageio(
                out_img.0,
                uti,
                Some(quality),
                sp_opt,
                strip_metadata,
                color_profile,
                None,
                None,
            ) {
                return Ok(super::TranscodeOutput {
                    data: encoded,
                    src_dims: (src_w, src_h),
                    dst_dims: (dst_w, dst_h),
                    webp_vp8l_fallback: false,
                });
            }
        }
        drop(out_img);
        for px in rgba.chunks_exact_mut(4) {
            let a = px[3];
            if a > 0 && a < 255 {
                let af = a as u32;
                px[0] = ((px[0] as u32 * 255 + af / 2) / af).min(255) as u8;
                px[1] = ((px[1] as u32 * 255 + af / 2) / af).min(255) as u8;
                px[2] = ((px[2] as u32 * 255 + af / 2) / af).min(255) as u8;
            }
        }
        let encoded = encode_webp_lossless_rgba(&rgba, dst_w, dst_h)?;
        return Ok(super::TranscodeOutput {
            data: encoded,
            src_dims: (src_w, src_h),
            dst_dims: (dst_w, dst_h),
            webp_vp8l_fallback: true,
        });
    }

    let out_img = match rendered {
        RenderedBuffer::HighPrecision(img) => img,
        RenderedBuffer::Rgba8 { image, .. } => image,
    };
    let uti =
        uti_for_format(target_fmt).ok_or_else(|| format!("不支持的目标编码格式：{target_fmt}"))?;
    let lossy_q = match target_fmt {
        "jpeg" | "heic" | "heic10" | "heics" | "avif" => Some(quality),
        _ => None,
    };
    let target_depth = match target_fmt {
        "heic10" | "avif" => Some(10),
        "heic" if dec_bpc > 8 || src_depth > 8 || dec_is_hdr => Some(10),
        _ => None,
    };

    // For HDR output into GainMap/ISO-HDR capable formats, try ISO GainMap -> ISO HDR -> standard encode.
    if dec_is_hdr && matches!(target_fmt, "heic" | "heic10" | "avif" | "jpeg") {
        let mut hdr_modes: Vec<Option<CFStringRef>> = Vec::with_capacity(3);
        if sym_encode_request().is_some() {
            if let Some(gm) = sym_encode_to_iso_gainmap() {
                hdr_modes.push(Some(gm));
            }
            if let Some(iso) = sym_encode_to_iso_hdr() {
                hdr_modes.push(Some(iso));
            }
        }
        hdr_modes.push(None);
        let mut last_err = String::new();
        for req in hdr_modes {
            match encode_cgimage_via_imageio(
                out_img.0,
                uti,
                lossy_q,
                sp_opt,
                strip_metadata,
                color_profile,
                target_depth,
                req,
            ) {
                Ok(encoded) => {
                    return Ok(super::TranscodeOutput {
                        data: encoded,
                        src_dims: (src_w, src_h),
                        dst_dims: (dst_w, dst_h),
                        webp_vp8l_fallback: false,
                    });
                }
                Err(e) => last_err = e,
            }
        }
        return Err(last_err);
    }

    let encoded = encode_cgimage_via_imageio(
        out_img.0,
        uti,
        lossy_q,
        sp_opt,
        strip_metadata,
        color_profile,
        target_depth,
        None,
    )
    .or_else(|_| {
        // Graceful fallback if target encoder rejects explicit depth hint on 8-bit source
        encode_cgimage_via_imageio(
            out_img.0,
            uti,
            lossy_q,
            sp_opt,
            strip_metadata,
            color_profile,
            None,
            None,
        )
    })?;
    Ok(super::TranscodeOutput {
        data: encoded,
        src_dims: (src_w, src_h),
        dst_dims: (dst_w, dst_h),
        webp_vp8l_fallback: false,
    })
}

#[cfg(test)]
pub(super) fn test_supports_destination_uti(uti_nul: &str) -> bool {
    let Some(cf_data) =
        CfOwned::new(unsafe { CFDataCreateMutable(std::ptr::null(), 0) as CFTypeRef })
    else {
        return false;
    };
    let Some(cf_uti) = CfOwned::new(unsafe {
        CFStringCreateWithCString(
            std::ptr::null(),
            uti_nul.as_ptr() as *const i8,
            K_CF_STRING_ENCODING_UTF8,
        )
    }) else {
        return false;
    };
    CfOwned::new(unsafe {
        CGImageDestinationCreateWithData(
            cf_data.as_ptr() as CFMutableDataRef,
            cf_uti.as_ptr(),
            1,
            std::ptr::null(),
        ) as CFTypeRef
    })
    .is_some()
}

#[cfg(test)]
pub(super) fn test_inspect_image(path: &Path) -> Option<(usize, usize, usize, usize)> {
    let pbytes = path.as_os_str().as_bytes();
    let url = CfOwned::new(unsafe {
        CFURLCreateFromFileSystemRepresentation(
            std::ptr::null(),
            pbytes.as_ptr(),
            pbytes.len() as CFIndex,
            0,
        )
    })?;
    let src = CfOwned::new(unsafe { CGImageSourceCreateWithURL(url.as_ptr(), std::ptr::null()) })?;
    let count = unsafe { CGImageSourceGetCount(src.as_ptr()) };
    if count == 0 {
        return None;
    }
    let raw_img = unsafe { CGImageSourceCreateImageAtIndex(src.as_ptr(), 0, std::ptr::null()) };
    if raw_img.is_null() {
        return None;
    }
    let img = CgImageOwned(raw_img);
    let w = unsafe { CGImageGetWidth(img.0) };
    let h = unsafe { CGImageGetHeight(img.0) };
    let bpc = unsafe { CGImageGetBitsPerComponent(img.0) };
    Some((count, w, h, bpc))
}

#[cfg(test)]
pub(super) fn test_write_animated_gif(dst: &Path, frame_paths: &[&Path]) -> Result<(), String> {
    let cf_data = CfOwned::new(unsafe { CFDataCreateMutable(std::ptr::null(), 0) as CFTypeRef })
        .ok_or_else(|| "alloc data".to_string())?;
    let cf_uti = CfOwned::new(unsafe {
        CFStringCreateWithCString(
            std::ptr::null(),
            "com.compuserve.gif\0".as_ptr() as *const i8,
            K_CF_STRING_ENCODING_UTF8,
        )
    })
    .ok_or_else(|| "gif uti".to_string())?;
    let dest = CfOwned::new(unsafe {
        CGImageDestinationCreateWithData(
            cf_data.as_ptr() as CFMutableDataRef,
            cf_uti.as_ptr(),
            frame_paths.len(),
            std::ptr::null(),
        ) as CFTypeRef
    })
    .ok_or_else(|| "create gif dest".to_string())?;

    // Container loopCount = 0 (infinite)
    if let (Some(c_outer), Some(c_inner), Some(zero)) =
        (cf_mutable_dict(2), cf_mutable_dict(2), cf_number_i32(0))
    {
        unsafe {
            CFDictionarySetValue(
                c_inner.as_ptr() as *mut c_void,
                kCGImagePropertyGIFLoopCount,
                zero.as_ptr(),
            );
            CFDictionarySetValue(
                c_outer.as_ptr() as *mut c_void,
                kCGImagePropertyGIFDictionary,
                c_inner.as_ptr(),
            );
            CGImageDestinationSetProperties(
                dest.as_ptr() as CGImageDestinationRef,
                c_outer.as_ptr(),
            );
        }
    }

    for fp in frame_paths {
        let pbytes = fp.as_os_str().as_bytes();
        let url = CfOwned::new(unsafe {
            CFURLCreateFromFileSystemRepresentation(
                std::ptr::null(),
                pbytes.as_ptr(),
                pbytes.len() as CFIndex,
                0,
            )
        })
        .ok_or_else(|| "frame url".to_string())?;
        let src =
            CfOwned::new(unsafe { CGImageSourceCreateWithURL(url.as_ptr(), std::ptr::null()) })
                .ok_or_else(|| "frame src".to_string())?;
        let raw_img = unsafe { CGImageSourceCreateImageAtIndex(src.as_ptr(), 0, std::ptr::null()) };
        if raw_img.is_null() {
            return Err("frame img".to_string());
        }
        let img = CgImageOwned(raw_img);
        if let (Some(f_outer), Some(f_inner), Some(dn)) =
            (cf_mutable_dict(2), cf_mutable_dict(2), cf_number_f64(0.08))
        {
            unsafe {
                CFDictionarySetValue(
                    f_inner.as_ptr() as *mut c_void,
                    kCGImagePropertyGIFUnclampedDelayTime,
                    dn.as_ptr(),
                );
                CFDictionarySetValue(
                    f_inner.as_ptr() as *mut c_void,
                    kCGImagePropertyGIFDelayTime,
                    dn.as_ptr(),
                );
                CFDictionarySetValue(
                    f_outer.as_ptr() as *mut c_void,
                    kCGImagePropertyGIFDictionary,
                    f_inner.as_ptr(),
                );
                CGImageDestinationAddImage(
                    dest.as_ptr() as CGImageDestinationRef,
                    img.0,
                    f_outer.as_ptr(),
                );
            }
        }
    }
    let bytes = finalize_dest_bytes(&dest, &cf_data, "com.compuserve.gif\0")?;
    std::fs::write(dst, bytes).map_err(|e| e.to_string())
}
