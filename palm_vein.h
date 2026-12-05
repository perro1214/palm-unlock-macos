#ifndef PALM_VEIN_H
#define PALM_VEIN_H

#include <stdint.h>
#include <stddef.h>

#define PALM_FEAT_SIZE      64
#define PALM_FEAT_PIXELS    (PALM_FEAT_SIZE * PALM_FEAT_SIZE)
#define PALM_MAX_TEMPLATES  16
#define PALM_DB_MAGIC       0x50564442u /* "PVDB" */
#define PALM_DB_VERSION     1u

typedef struct {
    float cx;
    float cy;
    float radius;
    float finger_deg;
    float rot_deg;
    float roi_mean;
    float vein_energy;
    int   finger_count;
    int   dot_peak;
} palm_quality_t;

typedef struct {
    float mag[PALM_FEAT_PIXELS]; /* vein ridge magnitude (64x64) */
    float vx[PALM_FEAT_PIXELS];  /* mag * cos(2 * orientation)   */
    float vy[PALM_FEAT_PIXELS];  /* mag * sin(2 * orientation)   */
    float vein_energy;
    float radius;
} palm_template_t;

typedef struct {
    float score;      /* combined score [0..1] (may be <0 on anti-correlation) */
    float score_mag;  /* magnitude ZNCC */
    float score_ori;  /* complex orientation cosine similarity */
    float best_deg;   /* best angle offset in degrees */
    int   best_dx;
    int   best_dy;
    int   best_idx;   /* matched template index in DB */
} palm_match_t;

typedef struct {
    uint32_t count;
    palm_template_t items[PALM_MAX_TEMPLATES];
} palm_db_t;

/* Return 1 if ch0_on/diff looks like the 9-byte sensor no-hand dummy noise */
int palm_is_dummy_frame(const uint8_t *img, int len);

/* Extract normalized vein template from 640x480 ch0_diff (and optional ch3_diff) */
/* Returns 0 on success, negative error code if palm not detected or low quality */
int palm_extract_template(
    const uint8_t *ch0_diff,
    const uint8_t *ch3_diff, /* may be NULL */
    int width,
    int height,
    palm_template_t *out_tpl,
    palm_quality_t *out_qual /* may be NULL */
);

/* Match two single templates (rotation & shift invariant) */
void palm_match_pair(
    const palm_template_t *probe,
    const palm_template_t *ref,
    palm_match_t *out_match
);

/* Match probe against all templates in DB (returns best match) */
void palm_match_db(
    const palm_template_t *probe,
    const palm_db_t *db,
    palm_match_t *out_match
);

/* Save / load template DB (mode 0600 on save) */
int palm_db_save(const char *path, const palm_db_t *db);
int palm_db_load(const char *path, palm_db_t *db);

/* Optional: render 64x64 vein magnitude preview to grayscale 8-bit buffer */
void palm_template_to_gray(const palm_template_t *tpl, uint8_t out_gray[PALM_FEAT_PIXELS]);

#endif /* PALM_VEIN_H */
