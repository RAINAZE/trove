//! Pure-Rust zero-dependency XMP 2.0 / 3.0 Sidecar (M4 + v1.0) reader & atomic writer
//! (`xmp_mode = 'off' | 'read' | 'readwrite'`).
//!
//! Maps Lightroom / Adobe Bridge / Premiere / Darktable / Capture One / IPTC compatible fields:
//! - XMP 2.0 core: `xmp:Rating` (`-1`, `0..5`), `xmp:Label`, `xmpDM:good` (triage),
//!   `dc:subject` (`rdf:Bag`), `lr:hierarchicalSubject`, `dc:description`, `dc:title`
//! - XMP 3.0 extended creative standards:
//!   - `xmpMM:DocumentID`, `xmpMM:InstanceID`, `xmpMM:OriginalDocumentID`, `xmpMM:DerivedFrom` (`stRef:*`)
//!   - `xmpDM:Tracks` / `xmpDM:markers` (timeline markers / Premiere / Audition / Trove bookmarks)
//!   - `mwg-rs:Regions` (`mwg-rs:AppliedToDimensions` / `mwg-rs:RegionList` / `stArea:*` / `stDim:*`)
//!   - `iptcExt:DigitalSourceType` (bidirectional C2PA mapping), `iptcExt:DigitalImageGUID`,
//!     `iptcExt:Event`, `iptcExt:PersonInImage`, `iptcExt:OrganisationInImageName`, `dc:rights`
//!
//! Safety invariants:
//! - In-Place write helpers strictly require `is_in_place == true && xmp_mode == XmpMode::ReadWrite`.
//! - When updating an existing `.xmp` file, all other namespace declarations, attributes, and
//!   element blocks (e.g. `crs:*`, `exif:*`, `photoshop:*`, `xmpMM:History`, `iptcExt:LocationCreated`)
//!   are preserved intact, including nested `<rdf:Description>` structures, and written atomically.

use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::fs;
use std::path::{Path, PathBuf};

use crate::{write_atomic_bytes, StoreResult};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum XmpMode {
    #[default]
    Off,
    Read,
    ReadWrite,
}

impl XmpMode {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Off => "off",
            Self::Read => "read",
            Self::ReadWrite => "readwrite",
        }
    }

    pub fn parse(s: &str) -> Option<Self> {
        match s.trim().to_ascii_lowercase().as_str() {
            "off" | "" => Some(Self::Off),
            "read" => Some(Self::Read),
            "readwrite" | "read_write" | "rw" => Some(Self::ReadWrite),
            _ => None,
        }
    }
}

/// Lightroom / Adobe Bridge / Capture One / Darktable compatible XMP 2.0 fields.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct XmpSidecarData {
    #[serde(default)]
    pub rating: Option<u8>,
    #[serde(default)]
    pub subjects: Vec<String>,
    #[serde(default)]
    pub description: Option<String>,
    /// `xmp:Label` color label string (e.g. "Red", "Green", "Select").
    #[serde(default)]
    pub label: Option<String>,
    /// Pick / Reject triage flag (`0=none`, `1=pick`, `2=reject`; maps `xmpDM:good`, `lr:pick`, `xmp:Rating=-1`).
    #[serde(default)]
    pub triage: Option<u8>,
    /// `lr:hierarchicalSubject` paths (e.g. `"Nature|Landscape|Alps"`), mapped to `tag_parents`.
    #[serde(default)]
    pub hierarchical_subjects: Vec<String>,
    /// `dc:title` (`rdf:Alt` x-default title).
    #[serde(default)]
    pub title: Option<String>,
    /// `true` when the source XMP explicitly contained a `dc:subject` element (enables exact tag diff sync).
    #[serde(default)]
    pub has_subjects_block: bool,
}

impl XmpSidecarData {
    pub fn is_empty(&self) -> bool {
        self.rating.is_none()
            && self.subjects.is_empty()
            && self.description.as_deref().is_none_or(|d| d.is_empty())
            && self.label.as_deref().is_none_or(|l| l.is_empty())
            && self.triage.is_none()
            && self.hierarchical_subjects.is_empty()
            && self.title.as_deref().is_none_or(|t| t.is_empty())
    }
}

/// Official ISO 16684 / Adobe / MWG / IPTC XMP namespace URIs.
pub const NS_XMP: &str = "http://ns.adobe.com/xap/1.0/";
pub const NS_DC: &str = "http://purl.org/dc/elements/1.1/";
pub const NS_LR: &str = "http://ns.adobe.com/lightroom/1.0/";
pub const NS_XMP_MM: &str = "http://ns.adobe.com/xap/1.0/mm/";
pub const NS_ST_REF: &str = "http://ns.adobe.com/xap/1.0/sType/ResourceRef#";
pub const NS_XMP_DM: &str = "http://ns.adobe.com/xmp/1.0/DynamicMedia/";
pub const NS_MWG_RS: &str = "http://www.metadataworkinggroup.com/schemas/regions/";
pub const NS_ST_AREA: &str = "http://ns.adobe.com/xmp/sType/Area#";
pub const NS_ST_DIM: &str = "http://ns.adobe.com/xap/1.0/sType/Dimensions#";
pub const NS_IPTC_EXT: &str = "http://iptc.org/std/Iptc4xmpExt/2008-02-29/";
pub const IPTC_DIGITAL_SOURCE_TYPE_BASE: &str =
    "http://cv.iptc.org/newscodes/digitalsourcetype/";

/// `xmpMM:DerivedFrom` (`stRef:*`) lineage reference for derivative creative exports.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct XmpDerivedFrom {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub document_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub instance_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub original_document_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rendition_class: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub file_path: Option<String>,
}

impl XmpDerivedFrom {
    pub fn is_empty(&self) -> bool {
        self.document_id.as_deref().is_none_or(|s| s.trim().is_empty())
            && self.instance_id.as_deref().is_none_or(|s| s.trim().is_empty())
            && self
                .original_document_id
                .as_deref()
                .is_none_or(|s| s.trim().is_empty())
            && self
                .rendition_class
                .as_deref()
                .is_none_or(|s| s.trim().is_empty())
            && self.file_path.as_deref().is_none_or(|s| s.trim().is_empty())
    }
}

/// `xmpMM:*` Media Management identifiers and parent lineage.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct XmpMediaManagement {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub document_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub instance_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub original_document_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub derived_from: Option<XmpDerivedFrom>,
}

impl XmpMediaManagement {
    pub fn is_empty(&self) -> bool {
        self.document_id.as_deref().is_none_or(|s| s.trim().is_empty())
            && self.instance_id.as_deref().is_none_or(|s| s.trim().is_empty())
            && self
                .original_document_id
                .as_deref()
                .is_none_or(|s| s.trim().is_empty())
            && self.derived_from.as_ref().is_none_or(XmpDerivedFrom::is_empty)
    }
}

/// `xmpDM:markers` timeline marker (Premiere Pro / After Effects / Audition / Trove `video_bookmarks`).
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct XmpMarker {
    /// Start position in `frame_rate` units (or seconds when `frame_rate` is `"1"` / omitted).
    pub start_time: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub comment: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub marker_type: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub location: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cue_point_type: Option<String>,
    /// Enclosing `xmpDM:frameRate` (e.g. `"f24"`, `"f30"`, `"f254016000000"`, `"1"`, `"1/1000"`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub frame_rate: Option<String>,
    /// Enclosing `xmpDM:trackName` (e.g. `"Comment"`, `"Trove Bookmarks"`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub track_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub color: Option<String>,
}

impl XmpMarker {
    /// Parse an XMP Dynamic Media `xmpDM:frameRate` value into ticks-per-second.
    /// Supports Adobe `"f24"` / `"f29.97"` / `"f254016000000"`, fractional `"1/1000"` (`1000 Hz`),
    /// and plain numeric strings `"24"` / `"1"`.
    pub fn parse_frame_rate_hz(raw: &str) -> Option<f64> {
        let s = raw.trim();
        if s.is_empty() {
            return None;
        }
        if let Some(rest) = s.strip_prefix('f').or_else(|| s.strip_prefix('F')) {
            if let Some((num_s, den_s)) = rest.split_once('s') {
                let num: f64 = num_s.parse().ok()?;
                let den: f64 = den_s.parse().ok()?;
                if num.is_finite() && den.is_finite() && num > 0.0 && den > 0.0 {
                    return Some(num / den);
                }
                return None;
            }
            let v: f64 = rest.parse().ok()?;
            return (v.is_finite() && v > 0.0).then_some(v);
        }
        if let Some((num_s, den_s)) = s.split_once('/') {
            let num: f64 = num_s.trim().parse().ok()?;
            let den: f64 = den_s.trim().parse().ok()?;
            // "1/1000" (duration of 1 tick = 1ms) -> 1000 ticks/sec; "30000/1001" -> ~29.97 fps
            if num.is_finite() && den.is_finite() && num > 0.0 && den > 0.0 {
                return if num == 1.0 && den > 1.0 {
                    Some(den)
                } else {
                    Some(num / den)
                };
            }
            return None;
        }
        let v: f64 = s.parse().ok()?;
        (v.is_finite() && v > 0.0).then_some(v)
    }

    /// Convert `start_time` to seconds using `frame_rate` (defaults to 1.0 when omitted).
    pub fn start_seconds(&self) -> f64 {
        let hz = self
            .frame_rate
            .as_deref()
            .and_then(Self::parse_frame_rate_hz)
            .unwrap_or(1.0);
        self.start_time / hz
    }

    /// Convert `duration` to seconds using `frame_rate`.
    pub fn duration_seconds(&self) -> Option<f64> {
        let dur = self.duration?;
        let hz = self
            .frame_rate
            .as_deref()
            .and_then(Self::parse_frame_rate_hz)
            .unwrap_or(1.0);
        Some(dur / hz)
    }
}

/// `mwg-rs:AppliedToDimensions` (`stDim:*`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct XmpRegionDimensions {
    pub w: f64,
    pub h: f64,
    #[serde(default = "default_dim_unit")]
    pub unit: String,
}

fn default_dim_unit() -> String {
    "pixel".to_string()
}

/// `mwg-rs:Area` (`stArea:*`) normalized region geometry (`x, y` = center; `w, h` or `d`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct XmpRegionArea {
    pub x: f64,
    pub y: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub w: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub h: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub d: Option<f64>,
    #[serde(default = "default_area_unit")]
    pub unit: String,
}

fn default_area_unit() -> String {
    "normalized".to_string()
}

impl Default for XmpRegionArea {
    fn default() -> Self {
        Self {
            x: 0.5,
            y: 0.5,
            w: None,
            h: None,
            d: None,
            unit: default_area_unit(),
        }
    }
}

/// Single spatial region entry inside `mwg-rs:Regions / mwg-rs:RegionList`.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct XmpRegion {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    /// Standard MWG region types: `"Face"`, `"Focus"`, `"BarCode"`, `"Pet"`, or custom (e.g. `"Anchor"`).
    #[serde(default)]
    pub region_type: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    pub area: XmpRegionArea,
}

/// `iptcExt:*` (IPTC Photo Metadata Extension) + `dc:rights` provenance fields.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct XmpIptcExt {
    /// `iptcExt:DigitalSourceType` URI or code (maps bidirectionally with Trove C2PA source kinds).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub digital_source_type: Option<String>,
    /// `iptcExt:DigitalImageGUID`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub digital_image_guid: Option<String>,
    /// `iptcExt:Event` (`rdf:Alt`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub event: Option<String>,
    /// `iptcExt:PersonInImage` (`rdf:Bag`).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub persons_in_image: Vec<String>,
    /// `iptcExt:OrganisationInImageName` (`rdf:Bag`).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub organisations_in_image: Vec<String>,
    /// `dc:rights` (`rdf:Alt`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rights: Option<String>,
}

impl XmpIptcExt {
    pub fn is_empty(&self) -> bool {
        self.digital_source_type
            .as_deref()
            .is_none_or(|s| s.trim().is_empty())
            && self
                .digital_image_guid
                .as_deref()
                .is_none_or(|s| s.trim().is_empty())
            && self.event.as_deref().is_none_or(|s| s.trim().is_empty())
            && self.persons_in_image.is_empty()
            && self.organisations_in_image.is_empty()
            && self.rights.as_deref().is_none_or(|s| s.trim().is_empty())
    }

    /// Return the short IPTC DigitalSourceType code (stripping the `cv.iptc.org` URI prefix if present).
    pub fn normalized_digital_source_type_code(&self) -> Option<&str> {
        let raw = self.digital_source_type.as_deref()?.trim();
        if raw.is_empty() {
            return None;
        }
        let code = raw
            .rsplit('/')
            .next()
            .unwrap_or(raw)
            .trim();
        (!code.is_empty()).then_some(code)
    }

    /// Map `iptcExt:DigitalSourceType` to Trove C2PA provenance source kind.
    pub fn to_c2pa_source_kind(&self) -> Option<&'static str> {
        let code = self.normalized_digital_source_type_code()?;
        match code.to_ascii_lowercase().as_str() {
            "trainedalgorithmicmedia" | "algorithmicmedia" => Some("ai_generated"),
            "compositewithtrainedalgorithmicmedia" | "trainedalgorithmicdata" => Some("ai_assisted"),
            "digitalcapture"
            | "negativefilm"
            | "positivefilm"
            | "print"
            | "multiframecomputationalcapture" => Some("camera"),
            "digitalart" | "compositesynthetic" | "screencapture" => Some("digital_art"),
            "compositecapture" => Some("composite"),
            _ => None,
        }
    }

    /// Map a Trove C2PA provenance source kind to the canonical IPTC DigitalSourceType URI.
    pub fn digital_source_type_uri_for_c2pa(kind: &str) -> Option<&'static str> {
        match kind.trim().to_ascii_lowercase().as_str() {
            "ai_generated" | "trainedalgorithmicmedia" => {
                Some("http://cv.iptc.org/newscodes/digitalsourcetype/trainedAlgorithmicMedia")
            }
            "ai_assisted" | "compositewithtrainedalgorithmicmedia" => Some(
                "http://cv.iptc.org/newscodes/digitalsourcetype/compositeWithTrainedAlgorithmicMedia",
            ),
            "camera" | "digitalcapture" => {
                Some("http://cv.iptc.org/newscodes/digitalsourcetype/digitalCapture")
            }
            "digital_art" | "digitalart" => {
                Some("http://cv.iptc.org/newscodes/digitalsourcetype/digitalArt")
            }
            "composite" | "compositecapture" => {
                Some("http://cv.iptc.org/newscodes/digitalsourcetype/compositeCapture")
            }
            _ => None,
        }
    }
}

/// Full XMP 3.0 sidecar model extending [`XmpSidecarData`] with `xmpMM`, `xmpDM:markers`,
/// `mwg-rs:Regions`, and `iptcExt` + `dc:rights`.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct XmpSidecarV3Data {
    #[serde(flatten)]
    pub base: XmpSidecarData,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub media_management: Option<XmpMediaManagement>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub markers: Vec<XmpMarker>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub region_applied_to: Option<XmpRegionDimensions>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub regions: Vec<XmpRegion>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub iptc_ext: Option<XmpIptcExt>,
    /// When `true` and `markers` is empty, explicitly removes existing `xmpDM:Tracks`/`markers`.
    /// When `false` and `markers` is empty, preserves any existing third-party timeline tracks untouched.
    #[serde(default)]
    pub replace_markers: bool,
    /// When `true` and `regions` is empty, explicitly removes existing `mwg-rs:Regions`.
    /// When `false` and `regions` is empty, preserves any existing third-party regions untouched.
    #[serde(default)]
    pub replace_regions: bool,
}

impl XmpSidecarV3Data {
    pub fn from_v2(base: XmpSidecarData) -> Self {
        Self {
            base,
            ..Default::default()
        }
    }

    pub fn is_empty(&self) -> bool {
        self.base.is_empty()
            && self
                .media_management
                .as_ref()
                .is_none_or(XmpMediaManagement::is_empty)
            && self.markers.is_empty()
            && self.region_applied_to.is_none()
            && self.regions.is_empty()
            && self.iptc_ext.as_ref().is_none_or(XmpIptcExt::is_empty)
    }
}

/// Standard sidecar path `<stem>.xmp` adjacent to `asset_path` (Adobe Lightroom / Camera Raw).
pub fn sidecar_path_for(asset_path: &Path) -> PathBuf {
    asset_path.with_extension("xmp")
}

/// Alternate sidecar path `<file>.xmp` adjacent to `asset_path` (Darktable / DigiKam).
pub fn full_sidecar_path_for(asset_path: &Path) -> PathBuf {
    let mut os = asset_path.as_os_str().to_os_string();
    os.push(".xmp");
    PathBuf::from(os)
}

/// All candidate sidecar paths adjacent to `asset_path`: `<stem>.xmp`, `<file>.xmp`,
/// and uppercase `.XMP` variants.
fn sidecar_candidates_for(asset_path: &Path) -> [PathBuf; 4] {
    let stem_xmp = sidecar_path_for(asset_path);
    let full_xmp = full_sidecar_path_for(asset_path);
    let stem_upper = asset_path.with_extension("XMP");
    let mut full_upper = asset_path.as_os_str().to_os_string();
    full_upper.push(".XMP");
    [stem_xmp, full_xmp, stem_upper, PathBuf::from(full_upper)]
}

/// Find an existing `.xmp` sidecar adjacent to `asset_path`, checking `<stem>.xmp`,
/// `<file>.xmp`, and uppercase `.XMP` variants.
pub fn find_existing_sidecar(asset_path: &Path) -> Option<PathBuf> {
    sidecar_candidates_for(asset_path)
        .into_iter()
        .find(|p| p.is_file())
}

/// Choose the target sidecar path for writing: updates an existing `<stem>.xmp` or
/// `<file>.xmp` in-place, otherwise defaults to standard `<stem>.xmp`.
pub fn target_sidecar_path_for_write(asset_path: &Path) -> PathBuf {
    find_existing_sidecar(asset_path).unwrap_or_else(|| sidecar_path_for(asset_path))
}

/// Read and parse an XMP file from disk. Returns `Ok(None)` if the file does not exist
/// or is cloud-evicted (`SF_DATALESS` or `.icloud` placeholder) so passive reads never trigger iCloud downloads.
pub fn read_xmp_file(xmp_path: &Path) -> StoreResult<Option<XmpSidecarData>> {
    if crate::is_cloud_evicted_path(xmp_path) || !xmp_path.is_file() {
        return Ok(None);
    }
    let raw = fs::read_to_string(xmp_path)?;
    Ok(Some(parse_xmp_str(&raw)))
}

/// Return the modification time in nanoseconds of an existing sidecar file, or `0` if absent.
pub fn sidecar_mtime_ns_for_asset(asset_path: &Path) -> (Option<PathBuf>, i64) {
    let Some(path) = find_existing_sidecar(asset_path) else {
        return (None, 0);
    };
    let mtime_ns = fs::metadata(&path)
        .ok()
        .and_then(|md| md.modified().ok())
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_nanos().min(i64::MAX as u128) as i64)
        .unwrap_or(0);
    (Some(path), mtime_ns)
}

/// Locate and parse an existing `.xmp` sidecar for `asset_path`.
/// Skips cloud-evicted (`SF_DATALESS` or `.icloud` placeholder) sidecars without triggering download.
pub fn read_sidecar_for_asset(asset_path: &Path) -> StoreResult<Option<(PathBuf, XmpSidecarData)>> {
    let Some(path) = find_existing_sidecar(asset_path) else {
        return Ok(None);
    };
    if crate::is_cloud_evicted_path(&path) {
        return Ok(None);
    }
    let raw = fs::read_to_string(&path)?;
    Ok(Some((path, parse_xmp_str(&raw))))
}

/// Guard enforcing Trove's In-Place zero-pollution invariant:
/// sidecar write-back into a user directory is ONLY permitted when `is_in_place == true`
/// AND the library explicitly opted into `xmp_mode = "readwrite"`.
pub fn ensure_xmp_write_allowed(is_in_place: bool, xmp_mode: XmpMode) -> StoreResult<()> {
    if !is_in_place || xmp_mode != XmpMode::ReadWrite {
        return Err(crate::StoreError::InvalidArgument(format!(
            "refusing XMP sidecar write: requires In-Place mode with xmp_mode=\"readwrite\" (got is_in_place={is_in_place}, xmp_mode={:?})",
            xmp_mode.as_str()
        )));
    }
    Ok(())
}

fn ensure_no_evicted_sidecar(asset_path: &Path) -> StoreResult<()> {
    for cand in sidecar_candidates_for(asset_path) {
        if crate::is_cloud_evicted_path(&cand) {
            return Err(crate::StoreError::Io(std::io::Error::new(
                std::io::ErrorKind::WouldBlock,
                format!(
                    "existing XMP sidecar is cloud-evicted (dataless); hydrate before writing to preserve namespaces: {}",
                    cand.display()
                ),
            )));
        }
    }
    Ok(())
}

/// Read and parse an XMP 3.0 file from disk. Returns `Ok(None)` if the file does not exist
/// or is cloud-evicted (`SF_DATALESS` or `.icloud` placeholder).
pub fn read_xmp_v3_file(xmp_path: &Path) -> StoreResult<Option<XmpSidecarV3Data>> {
    if crate::is_cloud_evicted_path(xmp_path) || !xmp_path.is_file() {
        return Ok(None);
    }
    let raw = fs::read_to_string(xmp_path)?;
    Ok(Some(parse_xmp_v3_str(&raw)))
}

/// Locate and parse an existing XMP 3.0 `.xmp` sidecar adjacent to `asset_path`.
pub fn read_sidecar_v3_for_asset(
    asset_path: &Path,
) -> StoreResult<Option<(PathBuf, XmpSidecarV3Data)>> {
    let Some(path) = find_existing_sidecar(asset_path) else {
        return Ok(None);
    };
    if crate::is_cloud_evicted_path(&path) {
        return Ok(None);
    }
    let raw = fs::read_to_string(&path)?;
    Ok(Some((path, parse_xmp_v3_str(&raw))))
}

/// Atomically write or merge `data` into the asset's `.xmp` sidecar, preserving any
/// unrelated XMP namespace declarations, attributes, and element blocks.
///
/// Refuses to overwrite an unhydrated/cloud-evicted existing `.xmp` sidecar (`WouldBlock`)
/// so third-party Lightroom/Capture One/IPTC namespaces are never silently wiped.
pub fn write_sidecar_for_asset(asset_path: &Path, data: &XmpSidecarData) -> StoreResult<PathBuf> {
    ensure_no_evicted_sidecar(asset_path)?;
    let target = target_sidecar_path_for_write(asset_path);
    let existing = fs::read_to_string(&target).ok();
    let xml = merge_or_build_xmp_xml(existing.as_deref(), data);
    write_atomic_bytes(&target, xml.as_bytes())?;
    Ok(target)
}

/// Mode-guarded XMP 2.0 write for library operations: refuses to touch disk unless
/// `is_in_place == true && xmp_mode == XmpMode::ReadWrite`.
pub fn write_sidecar_for_asset_with_mode(
    asset_path: &Path,
    is_in_place: bool,
    xmp_mode: XmpMode,
    data: &XmpSidecarData,
) -> StoreResult<PathBuf> {
    ensure_xmp_write_allowed(is_in_place, xmp_mode)?;
    write_sidecar_for_asset(asset_path, data)
}

/// Atomically write or merge full XMP 3.0 `data` into the asset's `.xmp` sidecar.
/// Refuses to overwrite cloud-evicted `.xmp` placeholders (`WouldBlock`).
pub fn write_sidecar_v3_for_asset(
    asset_path: &Path,
    data: &XmpSidecarV3Data,
) -> StoreResult<PathBuf> {
    ensure_no_evicted_sidecar(asset_path)?;
    let target = target_sidecar_path_for_write(asset_path);
    let existing = fs::read_to_string(&target).ok();
    let xml = merge_or_build_xmp_v3_xml(existing.as_deref(), data);
    write_atomic_bytes(&target, xml.as_bytes())?;
    Ok(target)
}

/// Mode-guarded XMP 3.0 write for In-Place libraries: strictly refuses to write to disk
/// unless `is_in_place == true && xmp_mode == XmpMode::ReadWrite`.
pub fn write_sidecar_v3_for_asset_with_mode(
    asset_path: &Path,
    is_in_place: bool,
    xmp_mode: XmpMode,
    data: &XmpSidecarV3Data,
) -> StoreResult<PathBuf> {
    ensure_xmp_write_allowed(is_in_place, xmp_mode)?;
    write_sidecar_v3_for_asset(asset_path, data)
}

/// Escape text/attribute payload for XML.
pub fn xml_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 8);
    for ch in s.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&apos;"),
            _ => out.push(ch),
        }
    }
    out
}

/// Unescape standard XML entities (`&amp;`, `&lt;`, `&gt;`, `&quot;`, `&apos;`, `&#NN;`, `&#xHH;`).
fn xml_unescape(s: &str) -> String {
    if !s.contains('&') {
        return s.to_string();
    }
    let bytes = s.as_bytes();
    let mut out = String::with_capacity(s.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'&' {
            if let Some(rel_semi) = s[i..].find(';') {
                let entity = &s[i + 1..i + rel_semi];
                let decoded: Option<char> = match entity {
                    "amp" => Some('&'),
                    "lt" => Some('<'),
                    "gt" => Some('>'),
                    "quot" => Some('"'),
                    "apos" => Some('\''),
                    _ if entity.starts_with("#x") || entity.starts_with("#X") => {
                        u32::from_str_radix(&entity[2..], 16).ok().and_then(char::from_u32)
                    }
                    _ if entity.starts_with('#') => {
                        entity[1..].parse::<u32>().ok().and_then(char::from_u32)
                    }
                    _ => None,
                };
                if let Some(ch) = decoded {
                    out.push(ch);
                    i += rel_semi + 1;
                    continue;
                }
            }
        }
        let ch = s[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

/// Locate the byte span `(open_start, open_end, is_self_closing)` of an XML opening tag `<tag ...>`.
fn find_open_tag(xml: &str, tag_name: &str, from: usize) -> Option<(usize, usize, bool)> {
    let needle = format!("<{tag_name}");
    let mut search = from;
    while let Some(rel) = xml[search..].find(&needle) {
        let start = search + rel;
        let after_name = start + needle.len();
        let next_b = xml.as_bytes().get(after_name).copied();
        let boundary_ok = matches!(
            next_b,
            Some(b' ' | b'\t' | b'\r' | b'\n' | b'>' | b'/')
        );
        if !boundary_ok {
            search = after_name;
            continue;
        }
        // Scan forward to matching `>` while skipping quoted attribute strings.
        let mut idx = after_name;
        let b = xml.as_bytes();
        let mut quote: Option<u8> = None;
        while idx < b.len() {
            let c = b[idx];
            if let Some(q) = quote {
                if c == q {
                    quote = None;
                }
            } else if c == b'"' || c == b'\'' {
                quote = Some(c);
            } else if c == b'>' {
                let mut prev = idx;
                while prev > after_name && b[prev - 1].is_ascii_whitespace() {
                    prev -= 1;
                }
                let self_closing = prev > after_name && b[prev - 1] == b'/';
                return Some((start, idx + 1, self_closing));
            }
            idx += 1;
        }
        return None;
    }
    None
}

/// Scan past an XML tag starting at `lt` (`<...>`), respecting single/double quoted attribute values.
/// Returns `(tag_end_exclusive, self_closing)`.
fn scan_tag_end(xml: &str, lt: usize) -> Option<(usize, bool)> {
    let b = xml.as_bytes();
    let mut idx = lt + 1;
    let mut quote: Option<u8> = None;
    while idx < b.len() {
        let c = b[idx];
        if let Some(q) = quote {
            if c == q {
                quote = None;
            }
        } else if c == b'"' || c == b'\'' {
            quote = Some(c);
        } else if c == b'>' {
            let mut prev = idx;
            while prev > lt + 1 && b[prev - 1].is_ascii_whitespace() {
                prev -= 1;
            }
            let self_closing = prev > lt + 1 && b[prev - 1] == b'/';
            return Some((idx + 1, self_closing));
        }
        idx += 1;
    }
    None
}

/// Find the full outer byte span `(elem_start, elem_end)` and inner slice `(inner_start, inner_end)`
/// of an XML element `<tag ...>...</tag>` (or self-closing `<tag .../>`, where inner is empty).
/// Properly tracks nested identical tags (e.g. nested `<rdf:Description>` / `<rdf:li>`) and skips
/// XML comments, CDATA sections, and quoted attributes.
fn find_element_span(xml: &str, tag_name: &str, from: usize) -> Option<(usize, usize, usize, usize)> {
    let (open_start, open_end, self_closing) = find_open_tag(xml, tag_name, from)?;
    if self_closing {
        return Some((open_start, open_end, open_end, open_end));
    }
    let b = xml.as_bytes();
    let name_b = tag_name.as_bytes();
    let mut depth = 1usize;
    let mut pos = open_end;
    while pos < b.len() {
        let Some(rel_lt) = xml[pos..].find('<') else {
            return None;
        };
        let lt = pos + rel_lt;
        if b[lt..].starts_with(b"<!--") {
            let Some(rel_end) = xml[lt + 4..].find("-->") else {
                return None;
            };
            pos = lt + 4 + rel_end + 3;
            continue;
        }
        if b[lt..].starts_with(b"<![CDATA[") {
            let Some(rel_end) = xml[lt + 9..].find("]]>") else {
                return None;
            };
            pos = lt + 9 + rel_end + 3;
            continue;
        }
        if lt + 2 + name_b.len() <= b.len()
            && b[lt + 1] == b'/'
            && b[lt + 2..].starts_with(name_b)
        {
            let after_close = lt + 2 + name_b.len();
            let mut k = after_close;
            while k < b.len() && b[k].is_ascii_whitespace() {
                k += 1;
            }
            if k < b.len() && b[k] == b'>' {
                depth -= 1;
                if depth == 0 {
                    return Some((open_start, k + 1, open_end, lt));
                }
                pos = k + 1;
                continue;
            }
        }
        if lt + 1 + name_b.len() <= b.len() && b[lt + 1..].starts_with(name_b) {
            let after_name = lt + 1 + name_b.len();
            let boundary_ok = matches!(
                b.get(after_name).copied(),
                Some(b' ' | b'\t' | b'\r' | b'\n' | b'>' | b'/')
            );
            if boundary_ok {
                let (tag_end, sc) = scan_tag_end(xml, lt)?;
                if !sc {
                    depth += 1;
                }
                pos = tag_end;
                continue;
            }
        }
        if let Some((tag_end, _)) = scan_tag_end(xml, lt) {
            pos = tag_end;
        } else {
            return None;
        }
    }
    None
}

/// Find all top-level `<rdf:Description ...>` element spans (ignoring any `<rdf:Description>`
/// nested inside `mwg-rs:Regions`, `xmpDM:Tracks`, `xmpMM:DerivedFrom`, etc.).
/// Each tuple is `(elem_start, elem_end, open_end, close_start, self_closing)`.
fn find_top_level_descriptions(xml: &str) -> Vec<(usize, usize, usize, usize, bool)> {
    let mut out = Vec::new();
    let mut pos = 0usize;
    while let Some((es, ee, oe, cs)) = find_element_span(xml, "rdf:Description", pos) {
        let self_closing = oe == ee;
        out.push((es, ee, oe, cs, self_closing));
        pos = ee;
    }
    out
}

/// Find an attribute `attr_name="..."` or `attr_name='...'` within a tag slice, returning
/// `(attr_start, attr_end, value_start, value_end)` relative to `tag_slice`.
fn find_attr_span(tag_slice: &str, attr_name: &str) -> Option<(usize, usize, usize, usize)> {
    let b = tag_slice.as_bytes();
    let name_b = attr_name.as_bytes();
    let mut i = 0;
    let mut in_quote: Option<u8> = None;
    while i < b.len() {
        let c = b[i];
        if let Some(q) = in_quote {
            if c == q {
                in_quote = None;
            }
            i += 1;
            continue;
        }
        if c == b'"' || c == b'\'' {
            in_quote = Some(c);
            i += 1;
            continue;
        }
        if b[i..].starts_with(name_b) {
            let prev_ok = i == 0 || b[i - 1].is_ascii_whitespace();
            let mut j = i + name_b.len();
            if prev_ok {
                while j < b.len() && b[j].is_ascii_whitespace() {
                    j += 1;
                }
                if j < b.len() && b[j] == b'=' {
                    j += 1;
                    while j < b.len() && b[j].is_ascii_whitespace() {
                        j += 1;
                    }
                    if j < b.len() && (b[j] == b'"' || b[j] == b'\'') {
                        let q = b[j];
                        let val_start = j + 1;
                        let mut k = val_start;
                        while k < b.len() && b[k] != q {
                            k += 1;
                        }
                        if k < b.len() {
                            return Some((i, k + 1, val_start, k));
                        }
                    }
                }
            }
        }
        i += 1;
    }
    None
}

/// Extract all direct `<rdf:li ...>TEXT</rdf:li>` text entries from an XML fragment,
/// returning `(open_tag, unescaped_text)`.
fn extract_rdf_list_items(fragment: &str) -> Vec<(String, String)> {
    let mut out = Vec::new();
    let mut pos = 0;
    while let Some((es, ee, oe, cs)) = find_element_span(fragment, "rdf:li", pos) {
        if oe == ee {
            pos = ee;
            continue;
        }
        let attrs = fragment[es..oe].to_string();
        let raw_text = &fragment[oe..cs];
        out.push((attrs, xml_unescape(raw_text)));
        pos = ee;
    }
    out
}

/// Extract all direct `<rdf:li ...>...</rdf:li>` (or self-closing `<rdf:li .../>`)
/// structured entries from an XML fragment without unescaping inner markup.
fn extract_rdf_struct_items(fragment: &str) -> Vec<(String, String)> {
    let mut out = Vec::new();
    let mut pos = 0;
    while let Some((es, ee, oe, cs)) = find_element_span(fragment, "rdf:li", pos) {
        let open_tag = fragment[es..oe].to_string();
        let inner = if oe == ee {
            String::new()
        } else {
            fragment[oe..cs].to_string()
        };
        out.push((open_tag, inner));
        pos = ee;
    }
    out
}

fn attr_value_unescaped(tag_slice: &str, attr_name: &str) -> Option<String> {
    let (_, _, vs, ve) = find_attr_span(tag_slice, attr_name)?;
    let v = xml_unescape(&tag_slice[vs..ve]);
    (!v.trim().is_empty()).then_some(v)
}

/// Extract a scalar property from a resource element whose fields may be encoded as:
/// 1) an attribute on the resource's opening tag,
/// 2) an attribute on a nested `<rdf:Description ...>` child, or
/// 3) a child element `<prop>value</prop>` (or `<prop rdf:resource="..."/>`).
fn extract_resource_prop(open_tag: &str, inner: &str, prop: &str) -> Option<String> {
    if let Some(v) = attr_value_unescaped(open_tag, prop) {
        return Some(v);
    }
    if let Some((ds, de, _)) = find_open_tag(inner, "rdf:Description", 0) {
        if let Some(v) = attr_value_unescaped(&inner[ds..de], prop) {
            return Some(v);
        }
    }
    if let Some((es, ee, is, ie)) = find_element_span(inner, prop, 0) {
        if is == ie {
            let tag_s = &inner[es..ee];
            if let Some(res) = attr_value_unescaped(tag_s, "rdf:resource") {
                return Some(res);
            }
            return None;
        }
        let val = xml_unescape(inner[is..ie].trim());
        if !val.is_empty() {
            return Some(val);
        }
    }
    None
}

fn extract_resource_f64(open_tag: &str, inner: &str, prop: &str) -> Option<f64> {
    let raw = extract_resource_prop(open_tag, inner, prop)?;
    let v = raw.trim().parse::<f64>().ok()?;
    v.is_finite().then_some(v)
}

fn format_xmp_f64(val: f64) -> String {
    if !val.is_finite() {
        return "0".to_string();
    }
    let rounded_int = val.round();
    if (val - rounded_int).abs() < 1e-9 && rounded_int.abs() < 1e15 {
        return format!("{}", rounded_int as i64);
    }
    let s = format!("{val:.6}");
    let trimmed = s.trim_end_matches('0').trim_end_matches('.');
    if trimmed == "-0" || trimmed.is_empty() {
        "0".to_string()
    } else {
        trimmed.to_string()
    }
}

fn parse_rating_and_reject(raw: &str) -> (Option<u8>, Option<u8>) {
    let Ok(v) = raw.trim().parse::<i64>() else {
        return (None, None);
    };
    if v == -1 {
        // Adobe Bridge / XMP standard: Rating = -1 denotes Rejected!
        return (Some(0), Some(2));
    }
    if v <= 0 {
        (Some(0), None)
    } else {
        (Some(v.min(5) as u8), None)
    }
}

fn parse_triage_attr(raw: &str) -> Option<u8> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "true" | "1" | "pick" | "picked" | "flag" | "flagged" => Some(1),
        "false" | "-1" | "2" | "reject" | "rejected" => Some(2),
        "0" | "none" | "unflagged" => Some(0),
        _ => None,
    }
}

fn extract_alt_text(frag: &str) -> Option<String> {
    let items = extract_rdf_list_items(frag);
    if !items.is_empty() {
        let chosen = items
            .iter()
            .find(|(attrs, _)| {
                find_attr_span(attrs, "xml:lang")
                    .is_some_and(|(_, _, vs, ve)| attrs[vs..ve].eq_ignore_ascii_case("x-default"))
            })
            .or_else(|| items.first());
        return chosen.map(|(_, txt)| txt.clone());
    }
    let plain = xml_unescape(frag.trim());
    if !plain.is_empty() {
        Some(plain)
    } else {
        None
    }
}

/// Parse an XMP 2.0 XML document across ALL `<rdf:Description>` blocks (Capture One / ExifTool /
/// Lightroom / Adobe Bridge / Photo Mechanic compatible).
pub fn parse_xmp_str(xml: &str) -> XmpSidecarData {
    let mut out = XmpSidecarData::default();
    let mut seen_subjects = HashSet::new();
    let mut seen_hier = HashSet::new();

    // 1. Iterate EVERY top-level `<rdf:Description ...>` opening tag in the document
    //    (skipping nested `<rdf:Description>` inside `mwg-rs:Regions` / `xmpDM:Tracks`).
    for (desc_s, _, desc_e, _, _) in find_top_level_descriptions(xml) {
        let open_tag = &xml[desc_s..desc_e];
        if out.rating.is_none() {
            if let Some((_, _, vs, ve)) = find_attr_span(open_tag, "xmp:Rating") {
                let (r, rej) = parse_rating_and_reject(&xml_unescape(&open_tag[vs..ve]));
                if r.is_some() {
                    out.rating = r;
                }
                if rej.is_some() && out.triage.is_none() {
                    out.triage = rej;
                }
            }
        }
        if out.label.is_none() {
            if let Some((_, _, vs, ve)) = find_attr_span(open_tag, "xmp:Label") {
                let lbl = xml_unescape(&open_tag[vs..ve]).trim().to_string();
                if !lbl.is_empty() {
                    out.label = Some(lbl);
                }
            }
        }
        if out.triage.is_none() {
            for attr_name in ["xmpDM:good", "lr:pick", "xmp:Pick", "trove:Triage"] {
                if let Some((_, _, vs, ve)) = find_attr_span(open_tag, attr_name) {
                    if let Some(tr) = parse_triage_attr(&xml_unescape(&open_tag[vs..ve])) {
                        out.triage = Some(tr);
                        break;
                    }
                }
            }
        }
        if out.description.is_none() {
            if let Some((_, _, vs, ve)) = find_attr_span(open_tag, "dc:description") {
                let desc = xml_unescape(&open_tag[vs..ve]);
                if !desc.is_empty() {
                    out.description = Some(desc);
                }
            }
        }
        if out.title.is_none() {
            if let Some((_, _, vs, ve)) = find_attr_span(open_tag, "dc:title") {
                let title = xml_unescape(&open_tag[vs..ve]).trim().to_string();
                if !title.is_empty() {
                    out.title = Some(title);
                }
            }
        }
    }

    // 2. Element-form scalar fallbacks across the full document.
    if out.rating.is_none() {
        let mut p = 0;
        while let Some((_, end, is, ie)) = find_element_span(xml, "xmp:Rating", p) {
            let (r, rej) = parse_rating_and_reject(&xml_unescape(&xml[is..ie]));
            if r.is_some() {
                out.rating = r;
            }
            if rej.is_some() && out.triage.is_none() {
                out.triage = rej;
            }
            if out.rating.is_some() {
                break;
            }
            p = end;
        }
    }
    if out.label.is_none() {
        if let Some((_, _, is, ie)) = find_element_span(xml, "xmp:Label", 0) {
            let lbl = xml_unescape(&xml[is..ie]).trim().to_string();
            if !lbl.is_empty() {
                out.label = Some(lbl);
            }
        }
    }
    if out.triage.is_none() {
        for tag in ["xmpDM:good", "lr:pick", "xmp:Pick", "trove:Triage"] {
            if let Some((_, _, is, ie)) = find_element_span(xml, tag, 0) {
                if let Some(tr) = parse_triage_attr(&xml_unescape(&xml[is..ie])) {
                    out.triage = Some(tr);
                    break;
                }
            }
        }
    }

    // 3. Collect ALL `<dc:subject>` blocks across multiple `<rdf:Description>` sections.
    let mut p = 0;
    while let Some((_, end, is, ie)) = find_element_span(xml, "dc:subject", p) {
        out.has_subjects_block = true;
        let frag = &xml[is..ie];
        for (_, text) in extract_rdf_list_items(frag) {
            let clean = text.trim();
            if !clean.is_empty() && seen_subjects.insert(clean.to_lowercase()) {
                out.subjects.push(clean.to_string());
            }
        }
        p = end;
    }

    // 4. Collect ALL `<lr:hierarchicalSubject>` blocks (`Parent|Child|Leaf`).
    let mut hp = 0;
    while let Some((_, end, is, ie)) = find_element_span(xml, "lr:hierarchicalSubject", hp) {
        let frag = &xml[is..ie];
        for (_, text) in extract_rdf_list_items(frag) {
            let clean = text.trim();
            if !clean.is_empty() && seen_hier.insert(clean.to_lowercase()) {
                out.hierarchical_subjects.push(clean.to_string());
            }
        }
        hp = end;
    }

    // 5. `<dc:description>` -> `rdf:Alt` (prefer `xml:lang="x-default"`).
    let mut dp = 0;
    while let Some((_, end, is, ie)) = find_element_span(xml, "dc:description", dp) {
        if let Some(txt) = extract_alt_text(&xml[is..ie]) {
            out.description = Some(txt);
            break;
        }
        dp = end;
    }

    // 6. `<dc:title>` -> `rdf:Alt`.
    let mut tp = 0;
    while let Some((_, end, is, ie)) = find_element_span(xml, "dc:title", tp) {
        if let Some(txt) = extract_alt_text(&xml[is..ie]) {
            let clean = txt.trim().to_string();
            if !clean.is_empty() {
                out.title = Some(clean);
                break;
            }
        }
        tp = end;
    }

    out
}

fn parse_markers_fragment(
    markers_inner: &str,
    default_track_name: Option<&str>,
    default_frame_rate: Option<&str>,
    out: &mut Vec<XmpMarker>,
) {
    for (li_open, li_inner) in extract_rdf_struct_items(markers_inner) {
        let Some(start_time) = extract_resource_f64(&li_open, &li_inner, "xmpDM:startTime") else {
            continue;
        };
        let duration = extract_resource_f64(&li_open, &li_inner, "xmpDM:duration");
        let name = extract_resource_prop(&li_open, &li_inner, "xmpDM:name")
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let comment = extract_resource_prop(&li_open, &li_inner, "xmpDM:comment")
            .filter(|s| !s.is_empty());
        let marker_type = extract_resource_prop(&li_open, &li_inner, "xmpDM:type")
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let location = extract_resource_prop(&li_open, &li_inner, "xmpDM:location")
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let cue_point_type = extract_resource_prop(&li_open, &li_inner, "xmpDM:cuePointType")
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let frame_rate = extract_resource_prop(&li_open, &li_inner, "xmpDM:frameRate")
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .or_else(|| default_frame_rate.map(str::to_string));
        let track_name = extract_resource_prop(&li_open, &li_inner, "xmpDM:trackName")
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty())
            .or_else(|| default_track_name.map(str::to_string));
        let color = extract_resource_prop(&li_open, &li_inner, "xmpDM:color")
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        out.push(XmpMarker {
            start_time,
            duration,
            name,
            comment,
            marker_type,
            location,
            cue_point_type,
            frame_rate,
            track_name,
            color,
        });
    }
}

/// Parse an XMP 3.0 XML document across ALL top-level `<rdf:Description>` blocks,
/// extracting XMP 2.0 core fields plus:
/// - `xmpMM:DocumentID`, `xmpMM:InstanceID`, `xmpMM:OriginalDocumentID`, `xmpMM:DerivedFrom` (`stRef:*`)
/// - `xmpDM:Tracks` / `xmpDM:markers`
/// - `mwg-rs:Regions` (`AppliedToDimensions` + `RegionList` with `stArea:*`)
/// - `iptcExt:DigitalSourceType`, `DigitalImageGUID`, `Event`, `PersonInImage`,
///   `OrganisationInImageName`, and `dc:rights`
pub fn parse_xmp_v3_str(xml: &str) -> XmpSidecarV3Data {
    let base = parse_xmp_str(xml);
    let mut out = XmpSidecarV3Data {
        base,
        ..Default::default()
    };

    let top_descs = find_top_level_descriptions(xml);

    // 1. xmpMM:DocumentID / InstanceID / OriginalDocumentID / DerivedFrom
    let mut mm = XmpMediaManagement::default();
    for &(desc_s, _, desc_e, _, _) in &top_descs {
        let open_tag = &xml[desc_s..desc_e];
        if mm.document_id.is_none() {
            mm.document_id = attr_value_unescaped(open_tag, "xmpMM:DocumentID")
                .map(|s| s.trim().to_string());
        }
        if mm.instance_id.is_none() {
            mm.instance_id = attr_value_unescaped(open_tag, "xmpMM:InstanceID")
                .map(|s| s.trim().to_string());
        }
        if mm.original_document_id.is_none() {
            mm.original_document_id = attr_value_unescaped(open_tag, "xmpMM:OriginalDocumentID")
                .map(|s| s.trim().to_string());
        }
    }
    if mm.document_id.is_none() {
        if let Some((_, _, is, ie)) = find_element_span(xml, "xmpMM:DocumentID", 0) {
            let v = xml_unescape(xml[is..ie].trim());
            if !v.is_empty() {
                mm.document_id = Some(v);
            }
        }
    }
    if mm.instance_id.is_none() {
        if let Some((_, _, is, ie)) = find_element_span(xml, "xmpMM:InstanceID", 0) {
            let v = xml_unescape(xml[is..ie].trim());
            if !v.is_empty() {
                mm.instance_id = Some(v);
            }
        }
    }
    if mm.original_document_id.is_none() {
        if let Some((_, _, is, ie)) = find_element_span(xml, "xmpMM:OriginalDocumentID", 0) {
            let v = xml_unescape(xml[is..ie].trim());
            if !v.is_empty() {
                mm.original_document_id = Some(v);
            }
        }
    }
    if let Some((es, ee, is, ie)) = find_element_span(xml, "xmpMM:DerivedFrom", 0) {
        let open_tag = if is == ie { &xml[es..ee] } else { &xml[es..is] };
        let inner = &xml[is..ie];
        let df = XmpDerivedFrom {
            document_id: extract_resource_prop(open_tag, inner, "stRef:documentID")
                .map(|s| s.trim().to_string()),
            instance_id: extract_resource_prop(open_tag, inner, "stRef:instanceID")
                .map(|s| s.trim().to_string()),
            original_document_id: extract_resource_prop(
                open_tag,
                inner,
                "stRef:originalDocumentID",
            )
            .map(|s| s.trim().to_string()),
            rendition_class: extract_resource_prop(open_tag, inner, "stRef:renditionClass")
                .map(|s| s.trim().to_string()),
            file_path: extract_resource_prop(open_tag, inner, "stRef:filePath")
                .map(|s| s.trim().to_string()),
        };
        if !df.is_empty() {
            mm.derived_from = Some(df);
        }
    }
    if !mm.is_empty() {
        out.media_management = Some(mm);
    }

    // 2. xmpDM:Tracks / xmpDM:markers (both nested Premiere Tracks and standalone xmpDM:markers)
    let mut tracks_spans: Vec<(usize, usize)> = Vec::new();
    let mut tp = 0usize;
    while let Some((ts, te, is, ie)) = find_element_span(xml, "xmpDM:Tracks", tp) {
        tracks_spans.push((ts, te));
        let tracks_inner = &xml[is..ie];
        for (li_open, li_inner) in extract_rdf_struct_items(tracks_inner) {
            let track_name = extract_resource_prop(&li_open, &li_inner, "xmpDM:trackName")
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty());
            let frame_rate = extract_resource_prop(&li_open, &li_inner, "xmpDM:frameRate")
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty());
            let mut mp = 0usize;
            while let Some((_, me, mis, mie)) = find_element_span(&li_inner, "xmpDM:markers", mp) {
                parse_markers_fragment(
                    &li_inner[mis..mie],
                    track_name.as_deref(),
                    frame_rate.as_deref(),
                    &mut out.markers,
                );
                mp = me;
            }
        }
        tp = te;
    }
    // Standalone top-level `<xmpDM:markers>` outside `<xmpDM:Tracks>`
    let mut mp = 0usize;
    while let Some((ms, me, mis, mie)) = find_element_span(xml, "xmpDM:markers", mp) {
        let inside_tracks = tracks_spans.iter().any(|&(ts, te)| ms >= ts && me <= te);
        if !inside_tracks {
            parse_markers_fragment(&xml[mis..mie], None, None, &mut out.markers);
        }
        mp = me;
    }

    // 3. mwg-rs:Regions (AppliedToDimensions + RegionList with stArea:*)
    let mut rp = 0usize;
    while let Some((_, re, ris, rie)) = find_element_span(xml, "mwg-rs:Regions", rp) {
        let reg_inner = &xml[ris..rie];
        if out.region_applied_to.is_none() {
            if let Some((ds, de, dis, die)) =
                find_element_span(reg_inner, "mwg-rs:AppliedToDimensions", 0)
            {
                let d_open = if dis == die {
                    &reg_inner[ds..de]
                } else {
                    &reg_inner[ds..dis]
                };
                let d_inner = &reg_inner[dis..die];
                if let (Some(w), Some(h)) = (
                    extract_resource_f64(d_open, d_inner, "stDim:w"),
                    extract_resource_f64(d_open, d_inner, "stDim:h"),
                ) {
                    let unit = extract_resource_prop(d_open, d_inner, "stDim:unit")
                        .map(|s| s.trim().to_string())
                        .filter(|s| !s.is_empty())
                        .unwrap_or_else(default_dim_unit);
                    out.region_applied_to = Some(XmpRegionDimensions { w, h, unit });
                }
            }
        }
        let mut rlp = 0usize;
        while let Some((_, rle, rlis, rlie)) =
            find_element_span(reg_inner, "mwg-rs:RegionList", rlp)
        {
            for (li_open, li_inner) in extract_rdf_struct_items(&reg_inner[rlis..rlie]) {
                let name = extract_resource_prop(&li_open, &li_inner, "mwg-rs:Name")
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty());
                let region_type = extract_resource_prop(&li_open, &li_inner, "mwg-rs:Type")
                    .map(|s| s.trim().to_string())
                    .unwrap_or_default();
                let description = extract_resource_prop(&li_open, &li_inner, "mwg-rs:Description")
                    .filter(|s| !s.is_empty());
                let area = if let Some((as_, ae, ais, aie)) =
                    find_element_span(&li_inner, "mwg-rs:Area", 0)
                {
                    let a_open = if ais == aie {
                        &li_inner[as_..ae]
                    } else {
                        &li_inner[as_..ais]
                    };
                    let a_inner = &li_inner[ais..aie];
                    let x = extract_resource_f64(a_open, a_inner, "stArea:x");
                    let y = extract_resource_f64(a_open, a_inner, "stArea:y");
                    if let (Some(x), Some(y)) = (x, y) {
                        Some(XmpRegionArea {
                            x,
                            y,
                            w: extract_resource_f64(a_open, a_inner, "stArea:w"),
                            h: extract_resource_f64(a_open, a_inner, "stArea:h"),
                            d: extract_resource_f64(a_open, a_inner, "stArea:d"),
                            unit: extract_resource_prop(a_open, a_inner, "stArea:unit")
                                .map(|s| s.trim().to_string())
                                .filter(|s| !s.is_empty())
                                .unwrap_or_else(default_area_unit),
                        })
                    } else {
                        None
                    }
                } else {
                    None
                };
                if let Some(area) = area {
                    out.regions.push(XmpRegion {
                        name,
                        region_type,
                        description,
                        area,
                    });
                }
            }
            rlp = rle;
        }
        rp = re;
    }

    // 4. iptcExt:* + dc:rights
    let mut ie = XmpIptcExt::default();
    let mut seen_persons = HashSet::new();
    let mut seen_orgs = HashSet::new();
    for &(desc_s, _, desc_e, _, _) in &top_descs {
        let open_tag = &xml[desc_s..desc_e];
        if ie.digital_source_type.is_none() {
            ie.digital_source_type = attr_value_unescaped(open_tag, "iptcExt:DigitalSourceType")
                .map(|s| s.trim().to_string());
        }
        if ie.digital_image_guid.is_none() {
            ie.digital_image_guid = attr_value_unescaped(open_tag, "iptcExt:DigitalImageGUID")
                .map(|s| s.trim().to_string());
        }
        if ie.event.is_none() {
            ie.event = attr_value_unescaped(open_tag, "iptcExt:Event")
                .map(|s| s.trim().to_string());
        }
        if ie.rights.is_none() {
            ie.rights = attr_value_unescaped(open_tag, "dc:rights");
        }
    }
    if ie.digital_source_type.is_none() {
        if let Some((es, ee, is, ie_end)) = find_element_span(xml, "iptcExt:DigitalSourceType", 0) {
            if is == ie_end {
                ie.digital_source_type = attr_value_unescaped(&xml[es..ee], "rdf:resource")
                    .map(|s| s.trim().to_string());
            } else {
                let v = xml_unescape(xml[is..ie_end].trim());
                if !v.is_empty() {
                    ie.digital_source_type = Some(v);
                } else {
                    ie.digital_source_type = attr_value_unescaped(&xml[es..is], "rdf:resource")
                        .map(|s| s.trim().to_string());
                }
            }
        }
    }
    if ie.digital_image_guid.is_none() {
        if let Some((_, _, is, ie_end)) = find_element_span(xml, "iptcExt:DigitalImageGUID", 0) {
            let v = xml_unescape(xml[is..ie_end].trim());
            if !v.is_empty() {
                ie.digital_image_guid = Some(v);
            }
        }
    }
    if ie.event.is_none() {
        if let Some((_, _, is, ie_end)) = find_element_span(xml, "iptcExt:Event", 0) {
            if let Some(txt) = extract_alt_text(&xml[is..ie_end]) {
                let clean = txt.trim().to_string();
                if !clean.is_empty() {
                    ie.event = Some(clean);
                }
            }
        }
    }
    let mut pp = 0usize;
    while let Some((_, pe, is, ie_end)) = find_element_span(xml, "iptcExt:PersonInImage", pp) {
        for (_, txt) in extract_rdf_list_items(&xml[is..ie_end]) {
            let clean = txt.trim();
            if !clean.is_empty() && seen_persons.insert(clean.to_lowercase()) {
                ie.persons_in_image.push(clean.to_string());
            }
        }
        pp = pe;
    }
    let mut op = 0usize;
    while let Some((_, oe, is, ie_end)) =
        find_element_span(xml, "iptcExt:OrganisationInImageName", op)
    {
        for (_, txt) in extract_rdf_list_items(&xml[is..ie_end]) {
            let clean = txt.trim();
            if !clean.is_empty() && seen_orgs.insert(clean.to_lowercase()) {
                ie.organisations_in_image.push(clean.to_string());
            }
        }
        op = oe;
    }
    let mut rtp = 0usize;
    while let Some((_, rte, is, ie_end)) = find_element_span(xml, "dc:rights", rtp) {
        if let Some(txt) = extract_alt_text(&xml[is..ie_end]) {
            ie.rights = Some(txt);
            break;
        }
        rtp = rte;
    }
    if !ie.is_empty() {
        out.iptc_ext = Some(ie);
    }

    out
}

fn render_dc_subject_block(subjects: &[String]) -> Option<String> {
    let mut clean: Vec<&str> = Vec::new();
    let mut seen = HashSet::new();
    for s in subjects {
        let t = s.trim();
        if !t.is_empty() && seen.insert(t.to_lowercase()) {
            clean.push(t);
        }
    }
    if clean.is_empty() {
        return None;
    }
    let mut out = String::from("   <dc:subject>\n    <rdf:Bag>\n");
    for tag in clean {
        out.push_str("     <rdf:li>");
        out.push_str(&xml_escape(tag));
        out.push_str("</rdf:li>\n");
    }
    out.push_str("    </rdf:Bag>\n   </dc:subject>");
    Some(out)
}

fn render_lr_hierarchical_block(paths: &[String]) -> Option<String> {
    let mut clean: Vec<&str> = Vec::new();
    let mut seen = HashSet::new();
    for s in paths {
        let t = s.trim();
        if !t.is_empty() && seen.insert(t.to_lowercase()) {
            clean.push(t);
        }
    }
    if clean.is_empty() {
        return None;
    }
    let mut out = String::from("   <lr:hierarchicalSubject>\n    <rdf:Bag>\n");
    for path in clean {
        out.push_str("     <rdf:li>");
        out.push_str(&xml_escape(path));
        out.push_str("</rdf:li>\n");
    }
    out.push_str("    </rdf:Bag>\n   </lr:hierarchicalSubject>");
    Some(out)
}

fn render_dc_alt_block(tag_name: &str, text: Option<&str>) -> Option<String> {
    let val = text.filter(|d| !d.is_empty())?;
    Some(format!(
        "   <{tag_name}>\n    <rdf:Alt>\n     <rdf:li xml:lang=\"x-default\">{}</rdf:li>\n    </rdf:Alt>\n   </{tag_name}>",
        xml_escape(val)
    ))
}

fn render_dc_description_block(description: Option<&str>) -> Option<String> {
    render_dc_alt_block("dc:description", description)
}

fn render_dc_title_block(title: Option<&str>) -> Option<String> {
    render_dc_alt_block("dc:title", title)
}

fn remove_element_block(xml: &mut String, tag_name: &str) {
    while let Some((s, e, _, _)) = find_element_span(xml, tag_name, 0) {
        let mut del_s = s;
        // Trim leading indentation spaces/tabs on the same line
        while del_s > 0 && matches!(xml.as_bytes()[del_s - 1], b' ' | b'\t') {
            del_s -= 1;
        }
        let mut del_e = e;
        if xml.as_bytes().get(del_e) == Some(&b'\r') {
            del_e += 1;
        }
        if xml.as_bytes().get(del_e) == Some(&b'\n') {
            del_e += 1;
        }
        xml.replace_range(del_s..del_e, "");
    }
}

fn patch_attr(open_tag: &mut String, self_closing: bool, name: &str, value: Option<&str>) {
    if let Some(val) = value {
        let escaped = xml_escape(val);
        if let Some((_, _, vs, ve)) = find_attr_span(open_tag, name) {
            open_tag.replace_range(vs..ve, &escaped);
        } else {
            let insert_at = if self_closing {
                open_tag.rfind('/').unwrap_or(open_tag.len() - 1)
            } else {
                open_tag.len() - 1
            };
            open_tag.insert_str(insert_at, &format!(" {name}=\"{escaped}\""));
        }
    } else if let Some((a_s, a_e, _, _)) = find_attr_span(open_tag, name) {
        let mut trim_s = a_s;
        while trim_s > 0 && open_tag.as_bytes()[trim_s - 1].is_ascii_whitespace() {
            trim_s -= 1;
        }
        open_tag.replace_range(trim_s..a_e, "");
    }
}

fn render_rdf_bag_block(tag_name: &str, items: &[String]) -> Option<String> {
    let mut clean: Vec<&str> = Vec::new();
    let mut seen = HashSet::new();
    for s in items {
        let t = s.trim();
        if !t.is_empty() && seen.insert(t.to_lowercase()) {
            clean.push(t);
        }
    }
    if clean.is_empty() {
        return None;
    }
    let mut out = format!("   <{tag_name}>\n    <rdf:Bag>\n");
    for item in clean {
        out.push_str("     <rdf:li>");
        out.push_str(&xml_escape(item));
        out.push_str("</rdf:li>\n");
    }
    out.push_str(&format!("    </rdf:Bag>\n   </{tag_name}>"));
    Some(out)
}

fn render_derived_from_block(df: Option<&XmpDerivedFrom>) -> Option<String> {
    let df = df.filter(|d| !d.is_empty())?;
    let mut out = String::from("   <xmpMM:DerivedFrom rdf:parseType=\"Resource\">\n");
    if let Some(v) = df.document_id.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        out.push_str(&format!("    <stRef:documentID>{}</stRef:documentID>\n", xml_escape(v)));
    }
    if let Some(v) = df.instance_id.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        out.push_str(&format!("    <stRef:instanceID>{}</stRef:instanceID>\n", xml_escape(v)));
    }
    if let Some(v) = df
        .original_document_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        out.push_str(&format!(
            "    <stRef:originalDocumentID>{}</stRef:originalDocumentID>\n",
            xml_escape(v)
        ));
    }
    if let Some(v) = df
        .rendition_class
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        out.push_str(&format!(
            "    <stRef:renditionClass>{}</stRef:renditionClass>\n",
            xml_escape(v)
        ));
    }
    if let Some(v) = df.file_path.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        out.push_str(&format!("    <stRef:filePath>{}</stRef:filePath>\n", xml_escape(v)));
    }
    out.push_str("   </xmpMM:DerivedFrom>");
    Some(out)
}

fn render_xmpdm_tracks_block(markers: &[XmpMarker]) -> Option<String> {
    if markers.is_empty() {
        return None;
    }
    // Preserve caller order while grouping markers into tracks by (track_name, frame_rate).
    let mut groups: Vec<(String, String, Vec<&XmpMarker>)> = Vec::new();
    for m in markers {
        let tname = m
            .track_name
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("Comment")
            .to_string();
        let fps = m
            .frame_rate
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("1")
            .to_string();
        if let Some((_, _, list)) = groups
            .iter_mut()
            .find(|(tn, fr, _)| tn == &tname && fr == &fps)
        {
            list.push(m);
        } else {
            groups.push((tname, fps, vec![m]));
        }
    }
    let mut out = String::from("   <xmpDM:Tracks>\n    <rdf:Bag>\n");
    for (tname, fps, list) in groups {
        out.push_str("     <rdf:li rdf:parseType=\"Resource\">\n");
        out.push_str(&format!("      <xmpDM:trackName>{}</xmpDM:trackName>\n", xml_escape(&tname)));
        out.push_str("      <xmpDM:trackType>Cue</xmpDM:trackType>\n");
        out.push_str(&format!("      <xmpDM:frameRate>{}</xmpDM:frameRate>\n", xml_escape(&fps)));
        out.push_str("      <xmpDM:markers>\n       <rdf:Seq>\n");
        for m in list {
            out.push_str("        <rdf:li rdf:parseType=\"Resource\">\n");
            out.push_str(&format!(
                "         <xmpDM:startTime>{}</xmpDM:startTime>\n",
                format_xmp_f64(m.start_time)
            ));
            if let Some(dur) = m.duration.filter(|v| v.is_finite()) {
                out.push_str(&format!(
                    "         <xmpDM:duration>{}</xmpDM:duration>\n",
                    format_xmp_f64(dur)
                ));
            }
            if let Some(v) = m.name.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                out.push_str(&format!("         <xmpDM:name>{}</xmpDM:name>\n", xml_escape(v)));
            }
            if let Some(v) = m.comment.as_deref().filter(|s| !s.is_empty()) {
                out.push_str(&format!("         <xmpDM:comment>{}</xmpDM:comment>\n", xml_escape(v)));
            }
            if let Some(v) = m.marker_type.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                out.push_str(&format!("         <xmpDM:type>{}</xmpDM:type>\n", xml_escape(v)));
            }
            if let Some(v) = m.location.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                out.push_str(&format!("         <xmpDM:location>{}</xmpDM:location>\n", xml_escape(v)));
            }
            if let Some(v) = m.cue_point_type.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                out.push_str(&format!(
                    "         <xmpDM:cuePointType>{}</xmpDM:cuePointType>\n",
                    xml_escape(v)
                ));
            }
            if let Some(v) = m.color.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                out.push_str(&format!("         <xmpDM:color>{}</xmpDM:color>\n", xml_escape(v)));
            }
            out.push_str("        </rdf:li>\n");
        }
        out.push_str("       </rdf:Seq>\n      </xmpDM:markers>\n");
        out.push_str("     </rdf:li>\n");
    }
    out.push_str("    </rdf:Bag>\n   </xmpDM:Tracks>");
    Some(out)
}

fn render_mwg_regions_block(
    applied_to: Option<&XmpRegionDimensions>,
    regions: &[XmpRegion],
) -> Option<String> {
    if applied_to.is_none() && regions.is_empty() {
        return None;
    }
    let mut out = String::from("   <mwg-rs:Regions rdf:parseType=\"Resource\">\n");
    if let Some(dim) = applied_to {
        let unit = if dim.unit.trim().is_empty() {
            "pixel"
        } else {
            dim.unit.trim()
        };
        out.push_str(&format!(
            "    <mwg-rs:AppliedToDimensions stDim:w=\"{}\" stDim:h=\"{}\" stDim:unit=\"{}\"/>\n",
            format_xmp_f64(dim.w),
            format_xmp_f64(dim.h),
            xml_escape(unit),
        ));
    }
    if !regions.is_empty() {
        out.push_str("    <mwg-rs:RegionList>\n     <rdf:Bag>\n");
        for reg in regions {
            out.push_str("      <rdf:li rdf:parseType=\"Resource\">\n");
            if let Some(name) = reg.name.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                out.push_str(&format!("       <mwg-rs:Name>{}</mwg-rs:Name>\n", xml_escape(name)));
            }
            let rtype = reg.region_type.trim();
            if !rtype.is_empty() {
                out.push_str(&format!("       <mwg-rs:Type>{}</mwg-rs:Type>\n", xml_escape(rtype)));
            }
            if let Some(desc) = reg.description.as_deref().filter(|s| !s.is_empty()) {
                out.push_str(&format!(
                    "       <mwg-rs:Description>{}</mwg-rs:Description>\n",
                    xml_escape(desc)
                ));
            }
            let unit = if reg.area.unit.trim().is_empty() {
                "normalized"
            } else {
                reg.area.unit.trim()
            };
            out.push_str(&format!(
                "       <mwg-rs:Area stArea:x=\"{}\" stArea:y=\"{}\"",
                format_xmp_f64(reg.area.x),
                format_xmp_f64(reg.area.y),
            ));
            if let Some(w) = reg.area.w.filter(|v| v.is_finite()) {
                out.push_str(&format!(" stArea:w=\"{}\"", format_xmp_f64(w)));
            }
            if let Some(h) = reg.area.h.filter(|v| v.is_finite()) {
                out.push_str(&format!(" stArea:h=\"{}\"", format_xmp_f64(h)));
            }
            if let Some(d) = reg.area.d.filter(|v| v.is_finite()) {
                out.push_str(&format!(" stArea:d=\"{}\"", format_xmp_f64(d)));
            }
            out.push_str(&format!(" stArea:unit=\"{}\"/>\n", xml_escape(unit)));
            out.push_str("      </rdf:li>\n");
        }
        out.push_str("     </rdf:Bag>\n    </mwg-rs:RegionList>\n");
    }
    out.push_str("   </mwg-rs:Regions>");
    Some(out)
}

/// Build a fresh standard XMP 2.0 document or merge `data` into an existing XMP XML document
/// while preserving multi-`<rdf:Description>` structure, unrelated namespaces, attributes, and
/// element blocks (including any existing XMP 3.0 `xmpMM` / `xmpDM:Tracks` / `mwg-rs` / `iptcExt`).
pub fn merge_or_build_xmp_xml(existing: Option<&str>, data: &XmpSidecarData) -> String {
    merge_or_build_xmp_v3_xml(existing, &XmpSidecarV3Data::from_v2(data.clone()))
}

/// Build a fresh canonical XMP 3.0 document or merge `data` into an existing XMP XML document
/// while preserving multi-`<rdf:Description>` structure, nested `<rdf:Description>` resources,
/// and all unrelated namespaces/attributes/elements (`crs:*`, `exif:*`, `photoshop:*`,
/// `xmpMM:History`, `iptcExt:LocationCreated`, etc.).
pub fn merge_or_build_xmp_v3_xml(existing: Option<&str>, data: &XmpSidecarV3Data) -> String {
    let base = &data.base;
    // Adobe Bridge / Lightroom / Capture One standard: Rejected (`triage == 2`, without a positive
    // star override) is canonically written as `xmp:Rating="-1"` alongside `xmpDM:good="false"`.
    let rating_attr_val: Option<String> = if base.triage == Some(2) && base.rating.unwrap_or(0) == 0
    {
        Some("-1".to_string())
    } else {
        base.rating.map(|r| r.min(5).to_string())
    };
    let label_attr_val = base
        .label
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let triage_attr_val = match base.triage {
        Some(1) => Some("true"),
        Some(2) => Some("false"),
        _ => None,
    };
    let subject_block = render_dc_subject_block(&base.subjects);
    let hier_block = render_lr_hierarchical_block(&base.hierarchical_subjects);
    let desc_block = render_dc_description_block(base.description.as_deref());
    let title_block = render_dc_title_block(base.title.as_deref());

    // XMP 3.0 optional sections (None / !replace_* preserves existing third-party blocks untouched)
    let update_mm = data.media_management.is_some();
    let mm_doc_id = data
        .media_management
        .as_ref()
        .and_then(|m| m.document_id.as_deref())
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let mm_inst_id = data
        .media_management
        .as_ref()
        .and_then(|m| m.instance_id.as_deref())
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let mm_orig_doc_id = data
        .media_management
        .as_ref()
        .and_then(|m| m.original_document_id.as_deref())
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let derived_from_block = data
        .media_management
        .as_ref()
        .and_then(|m| render_derived_from_block(m.derived_from.as_ref()));

    let update_markers = !data.markers.is_empty() || data.replace_markers;
    let tracks_block = render_xmpdm_tracks_block(&data.markers);

    let update_regions =
        !data.regions.is_empty() || data.region_applied_to.is_some() || data.replace_regions;
    let regions_block = render_mwg_regions_block(data.region_applied_to.as_ref(), &data.regions);

    let update_iptc = data.iptc_ext.is_some();
    let iptc_dst = data
        .iptc_ext
        .as_ref()
        .and_then(|i| i.digital_source_type.as_deref())
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let iptc_guid = data
        .iptc_ext
        .as_ref()
        .and_then(|i| i.digital_image_guid.as_deref())
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let iptc_event_block = data
        .iptc_ext
        .as_ref()
        .and_then(|i| render_dc_alt_block("iptcExt:Event", i.event.as_deref()));
    let iptc_persons_block = data
        .iptc_ext
        .as_ref()
        .and_then(|i| render_rdf_bag_block("iptcExt:PersonInImage", &i.persons_in_image));
    let iptc_orgs_block = data
        .iptc_ext
        .as_ref()
        .and_then(|i| {
            render_rdf_bag_block("iptcExt:OrganisationInImageName", &i.organisations_in_image)
        });
    let rights_block = data
        .iptc_ext
        .as_ref()
        .and_then(|i| render_dc_alt_block("dc:rights", i.rights.as_deref()));

    let need_xmp = rating_attr_val.is_some() || label_attr_val.is_some();
    let need_dc = subject_block.is_some()
        || desc_block.is_some()
        || title_block.is_some()
        || rights_block.is_some();
    let need_lr = hier_block.is_some();
    let need_xmp_dm = triage_attr_val.is_some() || tracks_block.is_some();
    let need_xmp_mm = mm_doc_id.is_some()
        || mm_inst_id.is_some()
        || mm_orig_doc_id.is_some()
        || derived_from_block.is_some();
    let need_st_ref = derived_from_block.is_some();
    let need_mwg_rs = regions_block.is_some();
    let need_st_area = !data.regions.is_empty();
    let need_st_dim = data.region_applied_to.is_some();
    let need_iptc_ext = iptc_dst.is_some()
        || iptc_guid.is_some()
        || iptc_event_block.is_some()
        || iptc_persons_block.is_some()
        || iptc_orgs_block.is_some();

    let all_child_blocks: [&Option<String>; 11] = [
        &title_block,
        &subject_block,
        &hier_block,
        &desc_block,
        &rights_block,
        &derived_from_block,
        &tracks_block,
        &regions_block,
        &iptc_event_block,
        &iptc_persons_block,
        &iptc_orgs_block,
    ];

    if let Some(src) = existing {
        if !find_top_level_descriptions(src).is_empty() {
            let mut xml = src.to_string();

            // 1. Remove element-form blocks that we re-emit canonically.
            for tag in [
                "xmp:Rating",
                "xmpDM:good",
                "lr:pick",
                "xmp:Pick",
                "trove:Triage",
                "dc:subject",
                "dc:description",
                "dc:title",
                "lr:hierarchicalSubject",
            ] {
                remove_element_block(&mut xml, tag);
            }
            if label_attr_val.is_some() {
                remove_element_block(&mut xml, "xmp:Label");
            }
            if update_mm {
                for tag in [
                    "xmpMM:DocumentID",
                    "xmpMM:InstanceID",
                    "xmpMM:OriginalDocumentID",
                    "xmpMM:DerivedFrom",
                ] {
                    remove_element_block(&mut xml, tag);
                }
            }
            if update_markers {
                remove_element_block(&mut xml, "xmpDM:Tracks");
                remove_element_block(&mut xml, "xmpDM:markers");
            }
            if update_regions {
                remove_element_block(&mut xml, "mwg-rs:Regions");
            }
            if update_iptc {
                for tag in [
                    "iptcExt:DigitalSourceType",
                    "iptcExt:DigitalImageGUID",
                    "iptcExt:Event",
                    "iptcExt:PersonInImage",
                    "iptcExt:OrganisationInImageName",
                    "dc:rights",
                ] {
                    remove_element_block(&mut xml, tag);
                }
            }

            // 2. Clean conflicting managed attributes from subsequent top-level `<rdf:Description>`
            //    blocks (blocks 1..N) in reverse byte order so nested `<rdf:Description>` blocks
            //    inside preserved regions/tracks are never touched.
            let top_descs = find_top_level_descriptions(&xml);
            for &(d_s, _, d_open_e, _, d_self_closing) in top_descs.iter().skip(1).rev() {
                let mut tag = xml[d_s..d_open_e].to_string();
                for stale_attr in [
                    "dc:description",
                    "dc:title",
                    "xmp:Rating",
                    "xmpDM:good",
                    "lr:pick",
                    "xmp:Pick",
                    "trove:Triage",
                ] {
                    patch_attr(&mut tag, d_self_closing, stale_attr, None);
                }
                if label_attr_val.is_some() {
                    patch_attr(&mut tag, d_self_closing, "xmp:Label", None);
                }
                if update_mm {
                    for attr in [
                        "xmpMM:DocumentID",
                        "xmpMM:InstanceID",
                        "xmpMM:OriginalDocumentID",
                    ] {
                        patch_attr(&mut tag, d_self_closing, attr, None);
                    }
                }
                if update_iptc {
                    for attr in [
                        "iptcExt:DigitalSourceType",
                        "iptcExt:DigitalImageGUID",
                        "iptcExt:Event",
                        "dc:rights",
                    ] {
                        patch_attr(&mut tag, d_self_closing, attr, None);
                    }
                }
                xml.replace_range(d_s..d_open_e, &tag);
            }

            // 3. Patch first top-level `<rdf:Description ...>` opening tag and insert canonical children.
            if let Some(&(desc_s, _, desc_e, _, self_closing)) =
                find_top_level_descriptions(&xml).first()
            {
                let mut open_tag = xml[desc_s..desc_e].to_string();

                for stale_attr in [
                    "dc:description",
                    "dc:title",
                    "lr:pick",
                    "xmp:Pick",
                    "trove:Triage",
                ] {
                    patch_attr(&mut open_tag, self_closing, stale_attr, None);
                }
                patch_attr(
                    &mut open_tag,
                    self_closing,
                    "xmp:Rating",
                    rating_attr_val.as_deref(),
                );
                if label_attr_val.is_some() {
                    patch_attr(&mut open_tag, self_closing, "xmp:Label", label_attr_val);
                }
                patch_attr(&mut open_tag, self_closing, "xmpDM:good", triage_attr_val);

                if update_mm {
                    patch_attr(&mut open_tag, self_closing, "xmpMM:DocumentID", mm_doc_id);
                    patch_attr(&mut open_tag, self_closing, "xmpMM:InstanceID", mm_inst_id);
                    patch_attr(
                        &mut open_tag,
                        self_closing,
                        "xmpMM:OriginalDocumentID",
                        mm_orig_doc_id,
                    );
                }
                if update_iptc {
                    patch_attr(
                        &mut open_tag,
                        self_closing,
                        "iptcExt:DigitalSourceType",
                        iptc_dst,
                    );
                    patch_attr(
                        &mut open_tag,
                        self_closing,
                        "iptcExt:DigitalImageGUID",
                        iptc_guid,
                    );
                    patch_attr(&mut open_tag, self_closing, "iptcExt:Event", None);
                    patch_attr(&mut open_tag, self_closing, "dc:rights", None);
                }

                // Ensure required xmlns declarations exist in scope (on this tag or an ancestor).
                let ancestor_prefix = xml[..desc_s].to_string();
                let ensure_ns = |tag: &mut String, ns_attr: &str, uri: &str| {
                    if find_attr_span(tag, ns_attr).is_none() && !ancestor_prefix.contains(ns_attr) {
                        let at = if tag.ends_with("/>") {
                            tag.len() - 2
                        } else {
                            tag.len() - 1
                        };
                        tag.insert_str(at, &format!(" {ns_attr}=\"{uri}\""));
                    }
                };
                if need_xmp {
                    ensure_ns(&mut open_tag, "xmlns:xmp", NS_XMP);
                }
                if need_xmp_dm {
                    ensure_ns(&mut open_tag, "xmlns:xmpDM", NS_XMP_DM);
                }
                if need_dc {
                    ensure_ns(&mut open_tag, "xmlns:dc", NS_DC);
                }
                if need_lr {
                    ensure_ns(&mut open_tag, "xmlns:lr", NS_LR);
                }
                if need_xmp_mm {
                    ensure_ns(&mut open_tag, "xmlns:xmpMM", NS_XMP_MM);
                }
                if need_st_ref {
                    ensure_ns(&mut open_tag, "xmlns:stRef", NS_ST_REF);
                }
                if need_mwg_rs {
                    ensure_ns(&mut open_tag, "xmlns:mwg-rs", NS_MWG_RS);
                }
                if need_st_area {
                    ensure_ns(&mut open_tag, "xmlns:stArea", NS_ST_AREA);
                }
                if need_st_dim {
                    ensure_ns(&mut open_tag, "xmlns:stDim", NS_ST_DIM);
                }
                if need_iptc_ext {
                    ensure_ns(&mut open_tag, "xmlns:iptcExt", NS_IPTC_EXT);
                }

                let mut child_blocks = String::new();
                for blk in all_child_blocks {
                    if let Some(b) = blk {
                        child_blocks.push_str(b);
                        child_blocks.push('\n');
                    }
                }

                if self_closing {
                    if child_blocks.is_empty() {
                        xml.replace_range(desc_s..desc_e, &open_tag);
                    } else {
                        let slash_pos = open_tag.rfind('/').unwrap_or(open_tag.len() - 1);
                        let trimmed_open = open_tag[..slash_pos].trim_end();
                        let expanded =
                            format!("{trimmed_open}>\n{child_blocks}  </rdf:Description>");
                        xml.replace_range(desc_s..desc_e, &expanded);
                    }
                } else {
                    xml.replace_range(desc_s..desc_e, &open_tag);
                    if !child_blocks.is_empty() {
                        // Nesting-aware close lookup so nested `<rdf:Description>` inside preserved
                        // `mwg-rs:Regions` or `xmpDM:Tracks` never splits block 0 prematurely!
                        if let Some((_, _, _, close_pos)) =
                            find_element_span(&xml, "rdf:Description", desc_s)
                        {
                            let needs_nl =
                                close_pos > 0 && xml.as_bytes()[close_pos - 1] != b'\n';
                            let mut ins = String::new();
                            if needs_nl {
                                ins.push('\n');
                            }
                            ins.push_str(&child_blocks);
                            xml.insert_str(close_pos, &ins);
                        }
                    }
                }
                return xml;
            }
        }
    }

    // Build brand-new canonical Adobe XMP 3.0 packet
    let mut out = String::with_capacity(768);
    out.push_str("<?xpacket begin=\"\u{feff}\" id=\"W5M0MpCehiHzreSzNTczkc9d\"?>\n");
    out.push_str("<x:xmpmeta xmlns:x=\"adobe:ns:meta/\" x:xmptk=\"Trove\">\n");
    out.push_str(" <rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\">\n");
    out.push_str("  <rdf:Description rdf:about=\"\"\n");
    out.push_str(&format!("    xmlns:xmp=\"{NS_XMP}\"\n"));
    out.push_str(&format!("    xmlns:dc=\"{NS_DC}\""));
    if need_xmp_dm {
        out.push_str(&format!("\n    xmlns:xmpDM=\"{NS_XMP_DM}\""));
    }
    if need_lr {
        out.push_str(&format!("\n    xmlns:lr=\"{NS_LR}\""));
    }
    if need_xmp_mm {
        out.push_str(&format!("\n    xmlns:xmpMM=\"{NS_XMP_MM}\""));
    }
    if need_st_ref {
        out.push_str(&format!("\n    xmlns:stRef=\"{NS_ST_REF}\""));
    }
    if need_mwg_rs {
        out.push_str(&format!("\n    xmlns:mwg-rs=\"{NS_MWG_RS}\""));
    }
    if need_st_area {
        out.push_str(&format!("\n    xmlns:stArea=\"{NS_ST_AREA}\""));
    }
    if need_st_dim {
        out.push_str(&format!("\n    xmlns:stDim=\"{NS_ST_DIM}\""));
    }
    if need_iptc_ext {
        out.push_str(&format!("\n    xmlns:iptcExt=\"{NS_IPTC_EXT}\""));
    }
    if let Some(ref rv) = rating_attr_val {
        out.push_str(&format!("\n    xmp:Rating=\"{rv}\""));
    }
    if let Some(lbl) = label_attr_val {
        out.push_str(&format!("\n    xmp:Label=\"{}\"", xml_escape(lbl)));
    }
    if let Some(tv) = triage_attr_val {
        out.push_str(&format!("\n    xmpDM:good=\"{tv}\""));
    }
    if let Some(doc_id) = mm_doc_id {
        out.push_str(&format!("\n    xmpMM:DocumentID=\"{}\"", xml_escape(doc_id)));
    }
    if let Some(inst_id) = mm_inst_id {
        out.push_str(&format!("\n    xmpMM:InstanceID=\"{}\"", xml_escape(inst_id)));
    }
    if let Some(orig_id) = mm_orig_doc_id {
        out.push_str(&format!(
            "\n    xmpMM:OriginalDocumentID=\"{}\"",
            xml_escape(orig_id)
        ));
    }
    if let Some(dst) = iptc_dst {
        out.push_str(&format!(
            "\n    iptcExt:DigitalSourceType=\"{}\"",
            xml_escape(dst)
        ));
    }
    if let Some(guid) = iptc_guid {
        out.push_str(&format!(
            "\n    iptcExt:DigitalImageGUID=\"{}\"",
            xml_escape(guid)
        ));
    }
    let has_children = all_child_blocks.iter().any(|b| b.is_some());
    if !has_children {
        out.push_str("/>\n");
    } else {
        out.push_str(">\n");
        for blk in all_child_blocks {
            if let Some(b) = blk {
                out.push_str(b);
                out.push('\n');
            }
        }
        out.push_str("  </rdf:Description>\n");
    }
    out.push_str(" </rdf:RDF>\n");
    out.push_str("</x:xmpmeta>\n");
    out.push_str("<?xpacket end=\"w\"?>\n");
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    #[test]
    fn xmp_roundtrip_and_preserves_other_namespaces() {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir = std::env::temp_dir().join(format!("trove_xmp_test_{}_{nanos}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let img = dir.join("DSC_0001.jpg");
        fs::write(&img, b"JPG").unwrap();

        // 1. Fresh atomic write with XMP 2.0 fields
        let d1 = XmpSidecarData {
            rating: Some(4),
            subjects: vec!["设计".into(), "UI & UX".into(), "Hero <2026>".into()],
            description: Some("Client \"hero\" note & check".into()),
            label: Some("Green".into()),
            triage: Some(1),
            hierarchical_subjects: vec!["Design|UI & UX".into()],
            title: Some("Hero Banner".into()),
            has_subjects_block: true,
        };
        let written = write_sidecar_for_asset(&img, &d1).unwrap();
        assert_eq!(written, dir.join("DSC_0001.xmp"));
        let raw1 = fs::read_to_string(&written).unwrap();
        assert!(raw1.contains("xmp:Rating=\"4\""));
        assert!(raw1.contains("xmp:Label=\"Green\""));
        assert!(raw1.contains("xmpDM:good=\"true\""));
        assert!(raw1.contains("dc:title"));
        assert!(raw1.contains("lr:hierarchicalSubject"));
        assert!(raw1.contains("dc:subject"));
        assert!(raw1.contains("dc:description"));

        let (_, parsed1) = read_sidecar_for_asset(&img).unwrap().unwrap();
        assert_eq!(parsed1, d1);

        // 2. Existing Lightroom/CameraRaw XMP with crs:*, photoshop:*, exif:* namespaces preserved on update
        let lr_xmp = r#"<?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?>
<x:xmpmeta xmlns:x="adobe:ns:meta/">
 <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
  <rdf:Description rdf:about=""
    xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"
    xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/"
    xmlns:xmp="http://ns.adobe.com/xap/1.0/"
    crs:Exposure2012="+0.50"
    photoshop:ColorMode="3"
    xmp:Rating="2">
   <crs:ToneCurvePV2012>
    <rdf:Seq>
     <rdf:li>0, 0</rdf:li>
     <rdf:li>255, 255</rdf:li>
    </rdf:Seq>
   </crs:ToneCurvePV2012>
  </rdf:Description>
 </rdf:RDF>
</x:xmpmeta>
<?xpacket end="w"?>"#;
        fs::write(&written, lr_xmp).unwrap();

        let d2 = XmpSidecarData {
            rating: Some(5),
            subjects: vec!["portrait".into(), "select".into()],
            description: Some("Approved print".into()),
            has_subjects_block: true,
            ..Default::default()
        };
        write_sidecar_for_asset(&img, &d2).unwrap();
        let raw2 = fs::read_to_string(&written).unwrap();
        assert!(raw2.contains("crs:Exposure2012=\"+0.50\""), "must preserve crs attr");
        assert!(raw2.contains("photoshop:ColorMode=\"3\""), "must preserve photoshop attr");
        assert!(raw2.contains("<crs:ToneCurvePV2012>"), "must preserve crs element block");
        assert!(raw2.contains("xmp:Rating=\"5\""));

        let (_, parsed2) = read_sidecar_for_asset(&img).unwrap().unwrap();
        assert_eq!(parsed2, d2);

        // 3. Multi-block <rdf:Description> (Capture One / ExifTool style) + Rating=-1 (Reject)
        let multi_desc = r#"<x:xmpmeta xmlns:x="adobe:ns:meta/">
 <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
  <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:Rating="-1"/>
  <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:Label="Red"/>
  <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/">
   <dc:title><rdf:Alt><rdf:li xml:lang="x-default">Sunset Raw</rdf:li></rdf:Alt></dc:title>
   <dc:subject><rdf:Bag><rdf:li>sunset</rdf:li></rdf:Bag></dc:subject>
  </rdf:Description>
  <rdf:Description rdf:about="" xmlns:lr="http://ns.adobe.com/lightroom/1.0/">
   <lr:hierarchicalSubject><rdf:Bag><rdf:li>Nature|Sky|Sunset</rdf:li></rdf:Bag></lr:hierarchicalSubject>
  </rdf:Description>
 </rdf:RDF>
</x:xmpmeta>"#;
        let parsed_multi = parse_xmp_str(multi_desc);
        assert_eq!(parsed_multi.rating, Some(0));
        assert_eq!(parsed_multi.triage, Some(2));
        assert_eq!(parsed_multi.label.as_deref(), Some("Red"));
        assert_eq!(parsed_multi.title.as_deref(), Some("Sunset Raw"));
        assert_eq!(parsed_multi.subjects, vec!["sunset"]);
        assert_eq!(parsed_multi.hierarchical_subjects, vec!["Nature|Sky|Sunset"]);

        // 4. Supports <file>.xmp convention (e.g. photo.png.xmp)
        let img2 = dir.join("shot.png");
        fs::write(&img2, b"PNG").unwrap();
        let alt_xmp = dir.join("shot.png.xmp");
        fs::write(
            &alt_xmp,
            r#"<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/"><xmp:Rating>3</xmp:Rating></rdf:Description></rdf:RDF></x:xmpmeta>"#,
        )
        .unwrap();
        let (found_p, parsed3) = read_sidecar_for_asset(&img2).unwrap().unwrap();
        assert_eq!(found_p, alt_xmp);
        assert_eq!(parsed3.rating, Some(3));
        let written2 = write_sidecar_for_asset(
            &img2,
            &XmpSidecarData {
                rating: Some(5),
                subjects: vec!["keep".into()],
                description: None,
                ..Default::default()
            },
        )
        .unwrap();
        assert_eq!(written2, alt_xmp);
        assert_eq!(read_sidecar_for_asset(&img2).unwrap().unwrap().1.rating, Some(5));

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn write_sidecar_refuses_evicted_icloud_placeholder_without_wiping() {
        let dir = std::env::temp_dir().join(format!(
            "trove_xmp_evicted_{}_{}",
            std::process::id(),
            crate::now_ms()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();

        // 1. `<stem>.xmp` evicted into `.<stem>.xmp.icloud` placeholder
        let img1 = dir.join("hero.dng");
        fs::write(&img1, b"RAW").unwrap();
        let ph1 = dir.join(".hero.xmp.icloud");
        fs::write(&ph1, b"bplist-placeholder").unwrap();

        let err1 = write_sidecar_for_asset(
            &img1,
            &XmpSidecarData {
                rating: Some(5),
                ..Default::default()
            },
        )
        .expect_err("must refuse overwriting evicted <stem>.xmp sidecar");
        assert!(
            matches!(&err1, crate::StoreError::Io(e) if e.kind() == std::io::ErrorKind::WouldBlock),
            "expected WouldBlock, got {err1:?}"
        );
        assert!(!dir.join("hero.xmp").exists(), "must not create conflicting .xmp next to evicted placeholder");
        assert!(ph1.is_file(), "evicted placeholder must remain untouched");

        // 2. `<file>.xmp` evicted into `.<file>.xmp.icloud` placeholder (Darktable/DigiKam convention)
        let img2 = dir.join("shot.png");
        fs::write(&img2, b"PNG").unwrap();
        let ph2 = dir.join(".shot.png.xmp.icloud");
        fs::write(&ph2, b"bplist-placeholder").unwrap();

        let err2 = write_sidecar_for_asset(
            &img2,
            &XmpSidecarData {
                rating: Some(4),
                ..Default::default()
            },
        )
        .expect_err("must refuse overwriting evicted <file>.xmp sidecar");
        assert!(
            matches!(&err2, crate::StoreError::Io(e) if e.kind() == std::io::ErrorKind::WouldBlock),
            "expected WouldBlock, got {err2:?}"
        );
        assert!(!dir.join("shot.xmp").exists());
        assert!(!dir.join("shot.png.xmp").exists());

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn v095_b_xmp_multi_description_fidelity_and_reject_minus_one_writeback() {
        // 1. Fresh Reject (`triage: Some(2)`, `rating: Some(0)` or `None`) emits `xmp:Rating="-1"`
        //    and roundtrips back to `rating: Some(0), triage: Some(2)` (Adobe Bridge/Lightroom standard).
        let fresh_rej = merge_or_build_xmp_xml(
            None,
            &XmpSidecarData {
                rating: Some(0),
                triage: Some(2),
                ..Default::default()
            },
        );
        assert!(fresh_rej.contains("xmp:Rating=\"-1\""), "Reject must write xmp:Rating=\"-1\": {fresh_rej}");
        assert!(fresh_rej.contains("xmpDM:good=\"false\""));
        let parsed_rej = parse_xmp_str(&fresh_rej);
        assert_eq!(parsed_rej.rating, Some(0));
        assert_eq!(parsed_rej.triage, Some(2));

        // 2. Multi-<rdf:Description> (Capture One / ExifTool style):
        //    Block 0 has `crs:*` WITHOUT `xmlns:xmp`; Block 1 has `xmp:Rating="4" xmp:Label="Red" xmpDM:good="true"`;
        //    Block 2 has `exif:ISO="800" lr:pick="1" xmp:Pick="1" dc:title="Old"` + `<trove:Triage>2</trove:Triage>`.
        let multi_src = r#"<?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?>
<x:xmpmeta xmlns:x="adobe:ns:meta/">
 <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
  <rdf:Description rdf:about="" xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/" crs:Exposure2012="+0.75"/>
  <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmlns:xmpDM="http://ns.adobe.com/xmp/1.0/DynamicMedia/" xmp:Rating="4" xmp:Label="Red" xmpDM:good="true"/>
  <rdf:Description rdf:about="" xmlns:exif="http://ns.adobe.com/exif/1.0/" xmlns:lr="http://ns.adobe.com/lightroom/1.0/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:trove="http://trove.local/ns/1.0/" exif:ISO="800" lr:pick="1" xmp:Pick="1" dc:title="Old">
   <trove:Triage>2</trove:Triage>
  </rdf:Description>
 </rdf:RDF>
</x:xmpmeta>
<?xpacket end="w"?>"#;

        // 2a. Merge Reject (`rating: None, triage: Some(2), label: None, title: Some("Hero")`)
        let merged_rej = merge_or_build_xmp_xml(
            Some(multi_src),
            &XmpSidecarData {
                rating: None,
                triage: Some(2),
                label: None,
                title: Some("Hero".into()),
                subjects: vec!["editorial".into()],
                has_subjects_block: true,
                ..Default::default()
            },
        );
        // Must preserve all 3 <rdf:Description> blocks + crs/exif/xmp:Label untouched
        assert_eq!(
            merged_rej.matches("<rdf:Description").count(),
            3,
            "must preserve all multi-<rdf:Description> blocks: {merged_rej}"
        );
        assert!(merged_rej.contains("crs:Exposure2012=\"+0.75\""));
        assert!(merged_rej.contains("exif:ISO=\"800\""));
        assert!(merged_rej.contains("xmp:Label=\"Red\""), "unset label must preserve block #1 label");
        assert!(merged_rej.contains("xmp:Rating=\"-1\""));
        assert!(!merged_rej.contains("xmp:Rating=\"4\""), "stale block #1 rating must be stripped");
        assert!(!merged_rej.contains("lr:pick="), "stale lr:pick must be stripped");
        assert!(!merged_rej.contains("xmp:Pick="), "stale xmp:Pick must be stripped");
        assert!(!merged_rej.contains("<trove:Triage>"), "stale <trove:Triage> element must be stripped");

        // Block 0 itself must declare xmlns:xmp because xmlns:xmp was only on sibling Block 1
        let (b0_s, b0_e, _) = find_open_tag(&merged_rej, "rdf:Description", 0).unwrap();
        assert!(
            merged_rej[b0_s..b0_e].contains("xmlns:xmp=\"http://ns.adobe.com/xap/1.0/\""),
            "block 0 must declare xmlns:xmp in scope: {}",
            &merged_rej[b0_s..b0_e]
        );

        let parsed_a = parse_xmp_str(&merged_rej);
        assert_eq!(parsed_a.rating, Some(0));
        assert_eq!(parsed_a.triage, Some(2));
        assert_eq!(parsed_a.label.as_deref(), Some("Red"));
        assert_eq!(parsed_a.title.as_deref(), Some("Hero"));
        assert_eq!(parsed_a.subjects, vec!["editorial"]);

        // 2b. Clear rating & triage completely -> MUST NOT resurrect stale values from blocks 1..2!
        let merged_clear = merge_or_build_xmp_xml(
            Some(&merged_rej),
            &XmpSidecarData {
                rating: None,
                triage: None,
                label: None,
                ..Default::default()
            },
        );
        assert_eq!(merged_clear.matches("<rdf:Description").count(), 3);
        let parsed_clear = parse_xmp_str(&merged_clear);
        assert_eq!(parsed_clear.rating, None, "cleared rating must not resurrect: {merged_clear}");
        assert_eq!(parsed_clear.triage, None, "cleared triage must not resurrect: {merged_clear}");
        assert_eq!(parsed_clear.label.as_deref(), Some("Red"));
        assert!(merged_clear.contains("crs:Exposure2012=\"+0.75\""));
        assert!(merged_clear.contains("exif:ISO=\"800\""));
    }

    #[test]
    fn v100_xmp3_roundtrip_mm_markers_regions_iptc_ext_and_c2pa_mapping() {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "trove_xmp3_roundtrip_{}_{nanos}",
            std::process::id()
        ));
        fs::create_dir_all(&dir).unwrap();
        let asset = dir.join("hero_grade.mov");
        fs::write(&asset, b"MOV").unwrap();

        let v3 = XmpSidecarV3Data {
            base: XmpSidecarData {
                rating: Some(5),
                subjects: vec!["Color Grade".into(), "Campaign & Print".into()],
                description: Some("Master delivery <v2>".into()),
                label: Some("Blue".into()),
                triage: Some(1),
                hierarchical_subjects: vec!["Client|Brand|2026".into()],
                title: Some("Hero Cut".into()),
                has_subjects_block: true,
            },
            media_management: Some(XmpMediaManagement {
                document_id: Some("xmp.did:11111111-2222-3333-4444-555555555555".into()),
                instance_id: Some("xmp.iid:aaaa1111-bbbb-cccc-dddd-eeeeeeeeeeee".into()),
                original_document_id: Some("xmp.did:00000000-0000-0000-0000-000000000001".into()),
                derived_from: Some(XmpDerivedFrom {
                    document_id: Some("xmp.did:parent-doc-001".into()),
                    instance_id: Some("xmp.iid:parent-inst-009".into()),
                    original_document_id: Some("xmp.did:00000000-0000-0000-0000-000000000001".into()),
                    rendition_class: Some("proof:pdf".into()),
                    file_path: Some("raw/A001_C002 & Master.r3d".into()),
                }),
            }),
            markers: vec![
                XmpMarker {
                    start_time: 120.0,
                    duration: Some(48.0),
                    name: Some("Key Beat & Cut".into()),
                    comment: Some("Match flash frame <in>".into()),
                    marker_type: Some("Comment".into()),
                    location: Some("trove://a/trv_01/ITEM1?t=5.0,7.0".into()),
                    cue_point_type: Some("Navigation".into()),
                    frame_rate: Some("f24".into()),
                    track_name: Some("Trove Bookmarks".into()),
                    color: Some("#38BDF8".into()),
                },
                XmpMarker {
                    start_time: 360.0,
                    duration: None,
                    name: Some("End Slate".into()),
                    comment: None,
                    marker_type: Some("Chapter".into()),
                    location: None,
                    cue_point_type: None,
                    frame_rate: Some("f24".into()),
                    track_name: Some("Trove Bookmarks".into()),
                    color: None,
                },
                XmpMarker {
                    start_time: 12.5,
                    duration: Some(2.25),
                    name: Some("Audio Peak".into()),
                    comment: Some("Check -1 dBTP".into()),
                    marker_type: Some("Cue".into()),
                    location: None,
                    cue_point_type: None,
                    frame_rate: Some("1".into()),
                    track_name: Some("Audio QC".into()),
                    color: None,
                },
            ],
            region_applied_to: Some(XmpRegionDimensions {
                w: 3840.0,
                h: 2160.0,
                unit: "pixel".into(),
            }),
            regions: vec![
                XmpRegion {
                    name: Some("Ada Lovelace".into()),
                    region_type: "Face".into(),
                    description: Some("Lead Subject".into()),
                    area: XmpRegionArea {
                        x: 0.425,
                        y: 0.3125,
                        w: Some(0.18),
                        h: Some(0.24),
                        d: None,
                        unit: "normalized".into(),
                    },
                },
                XmpRegion {
                    name: Some("Focal Highlight".into()),
                    region_type: "Focus".into(),
                    description: None,
                    area: XmpRegionArea {
                        x: 0.75,
                        y: 0.5,
                        w: None,
                        h: None,
                        d: Some(0.12),
                        unit: "normalized".into(),
                    },
                },
            ],
            iptc_ext: Some(XmpIptcExt {
                digital_source_type: Some(
                    XmpIptcExt::digital_source_type_uri_for_c2pa("camera")
                        .unwrap()
                        .to_string(),
                ),
                digital_image_guid: Some("sha256:abcdef0123456789".into()),
                event: Some("Tokyo Autumn Shoot & Lookbook".into()),
                persons_in_image: vec!["Ada Lovelace".into(), "Alan Turing".into()],
                organisations_in_image: vec!["Trove Studio".into()],
                rights: Some("© 2026 Trove Studio. All rights reserved.".into()),
            }),
            replace_markers: false,
            replace_regions: false,
        };

        let sidecar = write_sidecar_v3_for_asset_with_mode(&asset, true, XmpMode::ReadWrite, &v3)
            .expect("In-Place + ReadWrite must succeed");
        assert_eq!(sidecar, dir.join("hero_grade.xmp"));
        let xml = fs::read_to_string(&sidecar).unwrap();
        assert!(xml.contains("xmlns:xmpMM="));
        assert!(xml.contains("xmlns:stRef="));
        assert!(xml.contains("xmlns:xmpDM="));
        assert!(xml.contains("xmlns:mwg-rs="));
        assert!(xml.contains("xmlns:stArea="));
        assert!(xml.contains("xmlns:stDim="));
        assert!(xml.contains("xmlns:iptcExt="));

        let (_, parsed) = read_sidecar_v3_for_asset(&asset).unwrap().unwrap();
        assert_eq!(parsed, v3);

        // Verify marker timebase conversions (`f24` & `1`)
        assert!((parsed.markers[0].start_seconds() - 5.0).abs() < 1e-9);
        assert!((parsed.markers[0].duration_seconds().unwrap() - 2.0).abs() < 1e-9);
        assert!((parsed.markers[2].start_seconds() - 12.5).abs() < 1e-9);
        assert_eq!(
            XmpMarker::parse_frame_rate_hz("1/1000"),
            Some(1000.0)
        );
        assert_eq!(
            XmpMarker::parse_frame_rate_hz("f254016000000"),
            Some(254_016_000_000.0)
        );

        // Verify bidirectional IPTC DigitalSourceType <-> C2PA mapping
        let ie = parsed.iptc_ext.as_ref().unwrap();
        assert_eq!(ie.normalized_digital_source_type_code(), Some("digitalCapture"));
        assert_eq!(ie.to_c2pa_source_kind(), Some("camera"));
        let ai_ie = XmpIptcExt {
            digital_source_type: Some(
                XmpIptcExt::digital_source_type_uri_for_c2pa("ai_generated")
                    .unwrap()
                    .into(),
            ),
            ..Default::default()
        };
        assert_eq!(ai_ie.to_c2pa_source_kind(), Some("ai_generated"));

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn v100_xmp3_parses_lightroom_nested_rdf_description_and_preserves_unknown_blocks_on_merge() {
        // Real-world Adobe Lightroom + Premiere + ExifTool XMP with:
        // - Nested `<rdf:Description>` inside `<mwg-rs:Regions>` and `<xmpDM:Tracks>`
        // - Self-closing `<xmpMM:DerivedFrom stRef:.../>` attribute shorthand
        // - `<iptcExt:DigitalSourceType rdf:resource="..."/>`
        // - Unrelated `crs:*`, `xmpMM:History`, and `iptcExt:LocationCreated` that must survive merges
        let lr_xmp3 = r#"<?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?>
<x:xmpmeta xmlns:x="adobe:ns:meta/">
 <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
  <rdf:Description rdf:about=""
    xmlns:xmp="http://ns.adobe.com/xap/1.0/"
    xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"
    xmlns:xmpMM="http://ns.adobe.com/xap/1.0/mm/"
    xmlns:stRef="http://ns.adobe.com/xap/1.0/sType/ResourceRef#"
    xmlns:xmpDM="http://ns.adobe.com/xmp/1.0/DynamicMedia/"
    xmlns:mwg-rs="http://www.metadataworkinggroup.com/schemas/regions/"
    xmlns:stArea="http://ns.adobe.com/xmp/sType/Area#"
    xmlns:stDim="http://ns.adobe.com/xap/1.0/sType/Dimensions#"
    xmlns:iptcExt="http://iptc.org/std/Iptc4xmpExt/2008-02-29/"
    crs:Exposure2012="+0.35"
    xmp:Rating="3"
    xmpMM:DocumentID="adobe:docid:photoshop:orig-99">
   <xmpMM:DerivedFrom stRef:documentID="adobe:docid:raw-01" stRef:instanceID="xmp.iid:raw-01"/>
   <xmpMM:History><rdf:Seq><rdf:li>saved</rdf:li></rdf:Seq></xmpMM:History>
   <mwg-rs:Regions rdf:parseType="Resource">
    <mwg-rs:AppliedToDimensions stDim:w="6000" stDim:h="4000" stDim:unit="pixel"/>
    <mwg-rs:RegionList>
     <rdf:Bag>
      <rdf:li>
       <rdf:Description mwg-rs:Name="Grace Hopper" mwg-rs:Type="Face">
        <mwg-rs:Area stArea:x="0.51" stArea:y="0.33" stArea:w="0.14" stArea:h="0.21" stArea:unit="normalized"/>
       </rdf:Description>
      </rdf:li>
     </rdf:Bag>
    </mwg-rs:RegionList>
   </mwg-rs:Regions>
   <xmpDM:Tracks>
    <rdf:Bag>
     <rdf:li>
      <rdf:Description xmpDM:trackName="Premiere Cue" xmpDM:frameRate="f30">
       <xmpDM:markers>
        <rdf:Seq>
         <rdf:li><rdf:Description xmpDM:startTime="90" xmpDM:duration="30" xmpDM:name="Intro Beat"/></rdf:li>
        </rdf:Seq>
       </xmpDM:markers>
      </rdf:Description>
     </rdf:li>
    </rdf:Bag>
   </xmpDM:Tracks>
   <iptcExt:DigitalSourceType rdf:resource="http://cv.iptc.org/newscodes/digitalsourcetype/trainedAlgorithmicMedia"/>
   <iptcExt:LocationCreated><rdf:Bag><rdf:li>Kyoto</rdf:li></rdf:Bag></iptcExt:LocationCreated>
  </rdf:Description>
 </rdf:RDF>
</x:xmpmeta>
<?xpacket end="w"?>"#;

        let parsed = parse_xmp_v3_str(lr_xmp3);
        assert_eq!(parsed.base.rating, Some(3));
        let mm = parsed.media_management.as_ref().expect("xmpMM parsed");
        assert_eq!(mm.document_id.as_deref(), Some("adobe:docid:photoshop:orig-99"));
        assert_eq!(
            mm.derived_from.as_ref().and_then(|d| d.document_id.as_deref()),
            Some("adobe:docid:raw-01")
        );
        assert_eq!(parsed.regions.len(), 1);
        assert_eq!(parsed.regions[0].name.as_deref(), Some("Grace Hopper"));
        assert_eq!(parsed.regions[0].region_type, "Face");
        assert!((parsed.regions[0].area.x - 0.51).abs() < 1e-9);
        assert_eq!(parsed.region_applied_to.as_ref().unwrap().w, 6000.0);
        assert_eq!(parsed.markers.len(), 1);
        assert_eq!(parsed.markers[0].name.as_deref(), Some("Intro Beat"));
        assert_eq!(parsed.markers[0].track_name.as_deref(), Some("Premiere Cue"));
        assert!((parsed.markers[0].start_seconds() - 3.0).abs() < 1e-9);
        assert_eq!(
            parsed.iptc_ext.as_ref().and_then(|i| i.to_c2pa_source_kind()),
            Some("ai_generated")
        );

        // Merging a v2-only update (rating=5 + tag) MUST NOT corrupt nested `<rdf:Description>`
        // and MUST preserve all v3 blocks (`xmpMM`, `mwg-rs:Regions`, `xmpDM:Tracks`, `iptcExt`, `crs`).
        let merged_v2 = merge_or_build_xmp_xml(
            Some(lr_xmp3),
            &XmpSidecarData {
                rating: Some(5),
                subjects: vec!["select".into()],
                has_subjects_block: true,
                ..Default::default()
            },
        );
        assert!(merged_v2.contains("crs:Exposure2012=\"+0.35\""));
        assert!(merged_v2.contains("<xmpMM:History>"));
        assert!(merged_v2.contains("<iptcExt:LocationCreated>"));
        // Verify <dc:subject> was inserted inside outer <rdf:Description>, NOT inside nested mwg-rs <rdf:Description>!
        let reg_span = find_element_span(&merged_v2, "mwg-rs:Regions", 0).unwrap();
        let subj_span = find_element_span(&merged_v2, "dc:subject", 0).unwrap();
        assert!(
            subj_span.0 >= reg_span.1 || subj_span.1 <= reg_span.0,
            "dc:subject must never be inserted inside nested mwg-rs:Regions: {merged_v2}"
        );

        let re_parsed = parse_xmp_v3_str(&merged_v2);
        assert_eq!(re_parsed.base.rating, Some(5));
        assert_eq!(re_parsed.base.subjects, vec!["select"]);
        assert_eq!(re_parsed.regions.len(), 1);
        assert_eq!(re_parsed.regions[0].name.as_deref(), Some("Grace Hopper"));
        assert_eq!(re_parsed.markers.len(), 1);
        assert_eq!(re_parsed.markers[0].name.as_deref(), Some("Intro Beat"));
        assert_eq!(
            re_parsed.media_management.as_ref().and_then(|m| m.document_id.as_deref()),
            Some("adobe:docid:photoshop:orig-99")
        );
        assert_eq!(
            re_parsed.iptc_ext.as_ref().and_then(|i| i.to_c2pa_source_kind()),
            Some("ai_generated")
        );
    }

    #[test]
    fn v100_xmp3_enforces_inplace_readwrite_guard_and_zero_pollution() {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "trove_xmp3_guard_{}_{nanos}",
            std::process::id()
        ));
        fs::create_dir_all(&dir).unwrap();
        let img = dir.join("clean_photo.jpg");
        fs::write(&img, b"JPG").unwrap();

        let payload = XmpSidecarV3Data {
            base: XmpSidecarData {
                rating: Some(4),
                ..Default::default()
            },
            media_management: Some(XmpMediaManagement {
                document_id: Some("xmp.did:guard-test".into()),
                ..Default::default()
            }),
            ..Default::default()
        };

        // 1. Managed (.trovelib) mode MUST be refused even with ReadWrite
        assert!(
            write_sidecar_v3_for_asset_with_mode(&img, false, XmpMode::ReadWrite, &payload).is_err()
        );
        assert!(!dir.join("clean_photo.xmp").exists());

        // 2. In-Place with Off or Read MUST be refused (0 files polluted)
        assert!(write_sidecar_v3_for_asset_with_mode(&img, true, XmpMode::Off, &payload).is_err());
        assert!(write_sidecar_v3_for_asset_with_mode(&img, true, XmpMode::Read, &payload).is_err());
        assert!(
            write_sidecar_for_asset_with_mode(&img, true, XmpMode::Read, &payload.base).is_err()
        );
        assert!(!dir.join("clean_photo.xmp").exists());

        // 3. Explicit In-Place + xmp_mode="readwrite" succeeds atomically
        let out = write_sidecar_v3_for_asset_with_mode(&img, true, XmpMode::ReadWrite, &payload)
            .expect("explicit In-Place readwrite must succeed");
        assert!(out.is_file());
        let (_, readback) = read_sidecar_v3_for_asset(&img).unwrap().unwrap();
        assert_eq!(
            readback.media_management.as_ref().and_then(|m| m.document_id.as_deref()),
            Some("xmp.did:guard-test")
        );

        let _ = fs::remove_dir_all(&dir);
    }
}
