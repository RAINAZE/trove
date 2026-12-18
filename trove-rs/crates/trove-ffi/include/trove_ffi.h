#ifndef TROVE_FFI_H
#define TROVE_FFI_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct TroveLib TroveLib;
typedef struct TroveQuery TroveQuery;
typedef struct TroveGemmaTok TroveGemmaTok;
typedef struct TroveIngestRuntime TroveIngestRuntime;
typedef struct TroveImportJob TroveImportJob;
typedef struct TroveMigrateJob TroveMigrateJob;
typedef struct TroveVecIndex TroveVecIndex;

typedef void (*TroveIngestEventCallback)(
    void *user_data,
    uint32_t event_kind,
    uint64_t lib_rev,
    const char *payload_json_utf8
);

typedef enum TroveIngestEventKind {
    TROVE_INGEST_EVENT_LIBRARY_CHANGED = 1,
    TROVE_INGEST_EVENT_HTTP_COLLECT = 2,
    TROVE_INGEST_EVENT_WATCH_IMPORT = 3,
    TROVE_INGEST_EVENT_WATCH_ERROR = 4,
    TROVE_INGEST_EVENT_IMPORT_PROGRESS = 5,
    TROVE_INGEST_EVENT_IMPORT_FINISHED = 6,
    TROVE_INGEST_EVENT_HTTP_STATUS = 7,
} TroveIngestEventKind;

typedef enum TroveGroupBy {
    TROVE_GROUP_BY_NONE = 0,
    TROVE_GROUP_BY_FOLDER = 1,
    TROVE_GROUP_BY_TAG = 2,
    TROVE_GROUP_BY_PERSON = 3,
    TROVE_GROUP_BY_RATING = 4,
    TROVE_GROUP_BY_COLOR = 5,
    TROVE_GROUP_BY_FORMAT = 6,
    TROVE_GROUP_BY_SHAPE = 7,
    TROVE_GROUP_BY_DATE = 8,
    TROVE_GROUP_BY_SIZE = 9,
    TROVE_GROUP_BY_RESOLUTION = 10,
    TROVE_GROUP_BY_DOMAIN = 11,
    TROVE_GROUP_BY_REPRESENTATION = 12,
    TROVE_GROUP_BY_SUBTYPE = 13,
} TroveGroupBy;

typedef struct TroveCardRect {
    uint32_t item_idx;
    float x;
    float y;
    float w;
    float h;
    float aspect;
    uint8_t r;
    uint8_t g;
    uint8_t b;
    uint8_t has_thumb;
    uint8_t star;
    uint8_t is_deleted;
    uint8_t media_kind;
    uint8_t flags;
    float duration;
    uint32_t width_px;
    uint32_t height_px;
    uint16_t stack_count;
    uint8_t triage_flag;
    uint8_t domain_repr;      /* bits 0..=3 AssetDomain, bits 4..=5 AssetRepresentation */
    uint16_t thumb_max_dim;
    uint8_t grammar_compound; /* bits 0..=3 CardGrammar, bits 4..=7 CompoundKind */
    uint8_t traits_lo8;       /* low 8 bits of AssetTraits */
} TroveCardRect;

typedef struct TroveLayoutParamsV3 {
    float viewport_w;
    float card_w;
    float gap_x;
    float gap_y;
    float caption_h;
    float pad_x;
    float pad_top;
    float pad_bottom;
    float section_header_h;
    uint8_t mode;          /* 0=masonry, 1=grid, 2=justified, 3=list, 4=typoGrid, 5=fontWall, 6=swatchGrid, 7=videoFilmstrip */
    uint8_t group_by_code; /* TroveGroupBy (0..=13) */
    uint8_t _pad[2];       /* _pad[0] = lens_flags (bit 0=collapse_compounds, bit 1=expand_font_family),
                              _pad[1] = fitted columns for masonry / grid (0 = automatic) */
} TroveLayoutParamsV3;

typedef struct TroveIdBlob {
    const uint32_t *offsets;
    const uint8_t *data;
    size_t count;
    size_t data_len;
} TroveIdBlob;

TroveLib *trove_lib_open(const char *path_utf8, const char *cache_dir_utf8);
void trove_lib_free(TroveLib *lib);
uint64_t trove_lib_rev(const TroveLib *lib);
uint8_t trove_lib_cache_hit(const TroveLib *lib);
size_t trove_lib_item_count(const TroveLib *lib);
bool trove_lib_is_writable(const TroveLib *lib);
bool trove_lib_reload(TroveLib *lib);
char *trove_lib_summary_json(const TroveLib *lib);
int32_t trove_lib_set_ocr_json(TroveLib *lib, const char *json_utf8);
/* A plain item -> names map replaces the entire overlay. {"changes": map}
   replaces only the given items, with [] clearing an item's names. */
int32_t trove_lib_replace_people_json(TroveLib *lib, const char *json_utf8);
char *trove_lib_oklab_similar_json(const TroveLib *lib, uint32_t item_idx, uint32_t limit);

TroveGemmaTok *trove_gemma_tok_load(const char *json_path_utf8);
void trove_gemma_tok_free(TroveGemmaTok *tok);
size_t trove_gemma_tok_encode(
    const TroveGemmaTok *tok,
    const char *text_utf8,
    bool lowercase,
    size_t max_len,
    int32_t *out_ids
);

TroveQuery *trove_query_run_v2(
    const TroveLib *lib,
    const char *q_utf8,
    const char *folder_utf8,
    const char *tag_utf8,
    const char *ext_utf8,
    const char *sort_utf8,
    const char *id_whitelist_json_utf8,
    const char *conditions_json_utf8,
    bool include_deleted,
    bool deleted_only,
    bool unfiled,
    bool untagged,
    bool missing,
    uint64_t rand_seed
);
void trove_query_free(TroveQuery *q);
size_t trove_query_total(const TroveQuery *q);
uint64_t trove_query_total_bytes(const TroveQuery *q);
uint32_t trove_query_item_idx(const TroveQuery *q, size_t pos);
uint32_t trove_query_pos_for_item(const TroveQuery *q, uint32_t item_idx);
char *trove_query_facets_json(const TroveLib *lib, const TroveQuery *q);

uint64_t trove_lib_set_view_meta_json(
    TroveLib *lib,
    const char *collapsed_groups_json_utf8,
    const char *stacks_json_utf8,
    const char *triage_json_utf8
);

TroveIdBlob *trove_lib_all_item_ids_blob(const TroveLib *lib);
void trove_id_blob_free(TroveIdBlob *blob);
bool trove_item_media_info(
    const TroveLib *lib,
    uint32_t item_idx,
    uint16_t *out_thumb_max_dim,
    uint32_t *out_orig_max_dim,
    int64_t *out_mtime_ns
);

char *trove_item_thumb_path(const TroveLib *lib, uint32_t item_idx);
char *trove_item_original_path(const TroveLib *lib, uint32_t item_idx);
char *trove_item_id(const TroveLib *lib, uint32_t item_idx);
char *trove_item_brief_json(const TroveLib *lib, uint32_t item_idx);
char *trove_item_detail_json(const TroveLib *lib, uint32_t item_idx);

char *trove_item_update_json(
    TroveLib *lib,
    const char *ids_json_utf8,
    const char *spec_json_utf8,
    const char *journal_dir_utf8
);
char *trove_undo_json(TroveLib *lib, const char *journal_dir_utf8);
char *trove_action_run_json(
    TroveLib *lib,
    const char *action_utf8,
    const char *params_json_utf8,
    bool dry_run,
    const char *journal_dir_utf8
);
bool trove_reveal_item(const TroveLib *lib, uint32_t item_idx);
void trove_string_free(char *s);

/* === M1 (+15 -> 54): Embedded Ingest, Watch Folder, Streaming Import, Self-Write Guard === */
TroveIngestRuntime *trove_ingest_runtime_create(
    const char *state_dir_utf8,
    TroveIngestEventCallback cb,
    void *user_data
);
void trove_ingest_runtime_free(TroveIngestRuntime *rt);
bool trove_ingest_bind_library(
    TroveIngestRuntime *rt,
    TroveLib *lib,
    const char *journal_dir_utf8
);
bool trove_ingest_http_start(
    TroveIngestRuntime *rt,
    uint16_t preferred_port,
    uint16_t fallback_span,
    const char *auth_token_utf8
);
void trove_ingest_http_stop(TroveIngestRuntime *rt);
bool trove_ingest_http_set_token(
    TroveIngestRuntime *rt,
    const char *auth_token_utf8
);
char *trove_ingest_status_json(const TroveIngestRuntime *rt);
char *trove_ingest_collect_json(
    TroveIngestRuntime *rt,
    const char *request_json_utf8
);
char *trove_watch_configure_json(
    TroveIngestRuntime *rt,
    const char *config_json_utf8
);
bool trove_watch_scan_now(TroveIngestRuntime *rt);
TroveImportJob *trove_import_start_json(
    TroveLib *lib,
    const char *req_json_utf8,
    const char *jdir_utf8,
    TroveIngestEventCallback cb,
    void *user_data
);
void trove_import_cancel(TroveImportJob *job);
char *trove_import_status_json(const TroveImportJob *job);
void trove_import_job_free(TroveImportJob *job);
uint64_t trove_lib_last_self_write_ms(const TroveLib *lib);

/* === M2 (+9 -> 63): .trovelib lifecycle, true Redo, async migration handle, WAL checkpoint === */
char *trove_lib_create_managed_json(const char *path_utf8, const char *name_utf8);
char *trove_lib_probe_json(const char *path_utf8, const char *state_dir_utf8);
char *trove_redo_json(TroveLib *lib);
char *trove_lib_history_state_json(const TroveLib *lib);
bool trove_lib_checkpoint(TroveLib *lib, bool truncate);
TroveMigrateJob *trove_migrate_eagle_start(
    const char *src_utf8,
    const char *dst_utf8,
    const char *state_dir_utf8,
    const char *opts_json_utf8
);
char *trove_migrate_poll_json(const TroveMigrateJob *job);
void trove_migrate_cancel(TroveMigrateJob *job);
void trove_migrate_free(TroveMigrateJob *job);

/* === M3 (+4 -> 67): In-Place mount, deterministic reconcile, SQLite workflow metadata === */
TroveLib *trove_lib_open_inplace(
    const char *root_dir_utf8,
    const char *state_dir_utf8,
    const char *options_json_utf8
);
char *trove_lib_reconcile_paths_json(
    TroveLib *lib,
    const char *changed_paths_json_utf8,
    bool full_scan
);
char *trove_lib_workflow_get_json(
    const TroveLib *lib,
    const char *section_utf8
);
char *trove_lib_workflow_mutate_json(
    TroveLib *lib,
    const char *op_utf8,
    const char *payload_json_utf8
);

/* === v0.8.0 (+8 -> 75): f64 500k Layout V4, Rev Delta, Batch Captions, Last Error, Pure-Rust mmap VecIndex === */
typedef struct TroveCardRectV4 {
    uint64_t item_uid;
    double y;
    uint32_t item_idx;
    float x;
    float w;
    float h;
    float aspect;
    float duration;
    uint32_t width_px;
    uint32_t height_px;
    uint32_t media_flags;
    uint16_t ext_code;
    uint16_t stack_count;
    uint16_t thumb_max_dim;
    uint8_t r;
    uint8_t g;
    uint8_t b;
    uint8_t has_thumb;
    uint8_t star;
    uint8_t is_deleted;
    uint8_t media_kind;
    uint8_t flags;
    uint8_t triage_flag;
    uint8_t focal_x;
    uint8_t focal_y;
    uint8_t rotation_q;
    uint8_t domain_repr;      /* bits 0..=3 AssetDomain, bits 4..=5 AssetRepresentation */
    uint8_t grammar_compound; /* bits 0..=3 CardGrammar, bits 4..=7 CompoundKind */
} TroveCardRectV4;

typedef struct TroveLayoutSummaryV4 {
    double total_height;
    size_t total_count;
    uint32_t written_count;
    uint32_t cols;
} TroveLayoutSummaryV4;

size_t trove_layout_compute_v4(
    const TroveLib *lib,
    const TroveQuery *q,
    const TroveLayoutParamsV3 *params,
    TroveCardRectV4 *out_rects,
    size_t rects_cap,
    TroveLayoutSummaryV4 *out_summary
);
char *trove_lib_delta_since_rev(const TroveLib *lib, uint64_t since_rev);
TroveIdBlob *trove_items_captions_slab(
    const TroveLib *lib,
    const uint32_t *item_indices,
    size_t count,
    bool include_name,
    bool include_dims,
    bool include_size
);
char *trove_last_error_json(void);

TroveVecIndex *trove_vec_open(const char *index_dir_utf8, uint32_t dim);
void trove_vec_free(TroveVecIndex *idx);
int32_t trove_vec_upsert_batch(
    TroveVecIndex *idx,
    const uint64_t *item_uids,
    const float *vectors_f32,
    size_t count,
    uint32_t dim
);
char *trove_vec_search_scoped_rrf(
    const TroveVecIndex *idx,
    const float *query_vec_f32,
    uint32_t dim,
    const char *req_json_utf8
);

/* === v0.8.0-unified (+2 -> 77): In-process MCP 2.0 server & local AI semantic bridge === */
typedef char *(*TroveSemanticBridgeCallback)(
    void *user_data,
    const char *request_json_utf8
);
int32_t trove_mcp_run_stdio(int32_t argc, const char *const *argv);
bool trove_ingest_set_semantic_bridge(
    TroveIngestRuntime *rt,
    TroveSemanticBridgeCallback cb,
    void *user_data
);

/* === v0.9.0 (74 active after retiring 4 dead V3 slots): Viewport batched heterogeneous card metadata slab === */
/* fields_mask bits: 0=compound, 1=textSnippet, 2=swatchCurve, 3=audioSummary, 4=fontSummary, 5=archiveDoc, 6=videoSummary, 7=quality, 8=aiEnrichment, 9=revLinkCounts, 10=c2paSummary */
TroveIdBlob *trove_items_card_meta_slab(
    const TroveLib *lib,
    const uint32_t *item_indices,
    size_t count,
    uint32_t fields_mask
);

/* === v1.0.0 Internal C-ABI v1 (+4 -> 78/78): ABI handshake, TLS-free V4 layout_ex + terrain, binary VecIndex, shared CLI runner === */
#define TROVE_TERRAIN_BUCKETS_MAX 256

typedef struct TroveAbiInfo {
    uint32_t struct_size;
    uint32_t abi_major;
    uint32_t abi_minor;
    uint32_t schema_version;
    uint64_t feature_flags;
    uint32_t rect_v4_size;
    uint32_t params_v3_size;
    uint32_t summary_v4_size;
    uint32_t _reserved;
} TroveAbiInfo;

typedef struct TroveTerrainBucketV4 {
    uint32_t count;
    uint8_t avg_r;
    uint8_t avg_g;
    uint8_t avg_b;
    uint8_t flags; /* bit 0=video, bit 1=HDR, bit 2=star4+, bit 3=audio, bit 4=3D */
} TroveTerrainBucketV4;

typedef struct TroveLayoutExOutV4 {
    TroveLayoutSummaryV4 summary;
    char *sections_json_utf8;     /* caller frees via trove_string_free; NULL if empty */
    uint32_t section_count;
    uint32_t terrain_bucket_count; /* in: capacity (0..=256); out: written count */
    TroveTerrainBucketV4 *terrain_buckets;
} TroveLayoutExOutV4;

typedef enum TroveVecBinaryOp {
    TROVE_VEC_BIN_GET_F32_BATCH = 1,
    TROVE_VEC_BIN_SEARCH_SCOPED_BITMAP = 2,
    TROVE_VEC_BIN_CLUSTER_GRAPH = 3,
    TROVE_VEC_BIN_SEARCH_DPP = 4,
    TROVE_VEC_BIN_SET_CENTROID_EXCLUDED = 5,
    /* Pure fusion, idx may be NULL. uids_ptr and query_vec_f32 contain
       uids_len semantic IDs and cosines (dim == uids_len). lexical_uids_ptr
       carries the keyword ranking. out_hits_cap limits the output. */
    TROVE_VEC_BIN_FUSE_RANKED = 6,
} TroveVecBinaryOp;

typedef struct TroveVecBinaryHit {
    uint64_t item_uid;
    float score;
    float cosine;
    uint32_t vec_rank; /* 0 = none, else 1-based */
    uint32_t fts_rank; /* 0 = none, else 1-based */
} TroveVecBinaryHit;

typedef struct TroveVecBinaryReq {
    uint32_t op;
    uint32_t dim;
    const uint64_t *uids_ptr;
    size_t uids_len;
    float *out_f32_ptr;
    uint8_t *out_found_mask;
    const float *query_vec_f32;
    const TroveLib *lib;
    const uint8_t *scope_bitmap_ptr;
    size_t scope_bitmap_bits;
    const uint64_t *scope_uids_ptr;
    size_t scope_uids_len;
    const uint64_t *lexical_uids_ptr;
    size_t lexical_uids_len;
    uint32_t top_k;
    uint32_t coarse_k;
    float min_score;
    float rrf_k;
    float vec_weight;
    float lex_weight;
    TroveVecBinaryHit *out_hits_ptr;
    size_t out_hits_cap;
} TroveVecBinaryReq;

bool trove_abi_info(TroveAbiInfo *out_info);
size_t trove_layout_compute_v4_ex(
    const TroveLib *lib,
    const TroveQuery *q,
    const TroveLayoutParamsV3 *params,
    TroveCardRectV4 *out_rects,
    size_t rects_cap,
    TroveLayoutExOutV4 *out_ex
);
int32_t trove_vec_transfer_binary(
    const TroveVecIndex *idx,
    const TroveVecBinaryReq *req
);
int32_t trove_cli_run(int32_t argc, const char *const *argv);

#ifdef __cplusplus
}
#endif

#endif
