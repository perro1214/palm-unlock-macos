#include "palm_vein.h"

#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

#define ROI_N 128

static uint8_t g_cmask_initialized = 0;
static uint8_t g_cmask[PALM_FEAT_PIXELS];
static int     g_cmask_count = 0;

static void ensure_cmask(void) {
    if (g_cmask_initialized) return;
    float c = (PALM_FEAT_SIZE - 1) * 0.5f;
    float r2 = (PALM_FEAT_SIZE * 0.43f) * (PALM_FEAT_SIZE * 0.43f);
    int cnt = 0;
    for (int y = 0; y < PALM_FEAT_SIZE; y++) {
        float dy = (float)y - c;
        for (int x = 0; x < PALM_FEAT_SIZE; x++) {
            float dx = (float)x - c;
            if (dx * dx + dy * dy <= r2) {
                g_cmask[y * PALM_FEAT_SIZE + x] = 1;
                cnt++;
            } else {
                g_cmask[y * PALM_FEAT_SIZE + x] = 0;
            }
        }
    }
    g_cmask_count = cnt;
    g_cmask_initialized = 1;
}

int palm_is_dummy_frame(const uint8_t *img, int len) {
    /* When no hand is detected, PalmSecure SL outputs a 9-byte pattern where
       every byte with (i % 9 != 0) has upper nibble == 0xF. */
    int non_f = 0;
    for (int i = 0; i < len; i++) {
        if ((i % 9 != 0) && ((img[i] & 0xf0) != 0xf0)) {
            non_f++;
            if (non_f > 64) return 0;
        }
    }
    return 1;
}

static void gaussian_blur_2d(const float *src, float *dst, float *tmp, int w, int h, float sigma) {
    int r = (int)ceilf(3.0f * sigma);
    if (r < 1) r = 1;
    if (r > 32) r = 32;
    float k[65];
    float sum = 0.0f;
    for (int i = -r; i <= r; i++) {
        float v = expf(-0.5f * ((float)i / sigma) * ((float)i / sigma));
        k[i + r] = v;
        sum += v;
    }
    for (int i = 0; i <= 2 * r; i++) k[i] /= sum;

    /* Horizontal pass: src -> tmp */
    for (int y = 0; y < h; y++) {
        const float *row = src + y * w;
        float *out = tmp + y * w;
        for (int x = 0; x < w; x++) {
            float acc = 0.0f;
            for (int i = -r; i <= r; i++) {
                int xx = x + i;
                if (xx < 0) xx = 0;
                else if (xx >= w) xx = w - 1;
                acc += row[xx] * k[i + r];
            }
            out[x] = acc;
        }
    }

    /* Vertical pass: tmp -> dst */
    for (int y = 0; y < h; y++) {
        float *out = dst + y * w;
        for (int x = 0; x < w; x++) {
            float acc = 0.0f;
            for (int i = -r; i <= r; i++) {
                int yy = y + i;
                if (yy < 0) yy = 0;
                else if (yy >= h) yy = h - 1;
                acc += tmp[yy * w + x] * k[i + r];
            }
            out[x] = acc;
        }
    }
}

static float percentile_u8(const uint8_t *img, int len, float pct) {
    int hist[256];
    memset(hist, 0, sizeof(hist));
    for (int i = 0; i < len; i++) hist[img[i]]++;
    int target = (int)(pct * (float)len);
    int acc = 0;
    for (int v = 0; v < 256; v++) {
        acc += hist[v];
        if (acc >= target) return (float)v;
    }
    return 255.0f;
}

int palm_extract_template(
    const uint8_t *ch0_diff,
    const uint8_t *ch3_diff,
    int width,
    int height,
    palm_template_t *out_tpl,
    palm_quality_t *out_qual
) {
    ensure_cmask();
    if (!ch0_diff || !out_tpl || width <= 0 || height <= 0) return -1;

    int img_len = width * height;
    if (palm_is_dummy_frame(ch0_diff, img_len)) return -2;

    palm_quality_t q;
    memset(&q, 0, sizeof(q));

    /* Optional 4-dot check on ch3_diff */
    if (ch3_diff) {
        int peak = 0;
        for (int i = 0; i < img_len; i++) {
            if (ch3_diff[i] > peak) peak = ch3_diff[i];
        }
        q.dot_peak = peak;
        if (peak < 25) {
            if (out_qual) *out_qual = q;
            return -3; /* No hand reflection on 4-dot IR */
        }
    }

    /* 1. Downsample 2x and threshold to create hand mask */
    int sw = width / 2;
    int sh = height / 2;
    float p95 = percentile_u8(ch0_diff, img_len, 0.95f);
    float thr = p95 * 0.25f;
    if (thr < 24.0f) thr = 24.0f;

    float *dist = malloc((size_t)sw * (size_t)sh * sizeof(float));
    if (!dist) return -4;

    const float INF = 1e6f;
    for (int y = 0; y < sh; y++) {
        for (int x = 0; x < sw; x++) {
            if (x == 0 || y == 0 || x == sw - 1 || y == sh - 1) {
                dist[y * sw + x] = 0.0f;
            } else {
                uint8_t v = ch0_diff[(y * 2) * width + (x * 2)];
                dist[y * sw + x] = ((float)v > thr) ? INF : 0.0f;
            }
        }
    }

    /* 2. Two-pass Chamfer distance transform to find maximum inscribed circle */
    for (int y = 1; y < sh - 1; y++) {
        for (int x = 1; x < sw - 1; x++) {
            int idx = y * sw + x;
            float d = dist[idx];
            if (d > 0.0f) {
                float d1 = dist[idx - sw] + 1.0f;
                float d2 = dist[idx - 1] + 1.0f;
                float d3 = dist[idx - sw - 1] + 1.41421356f;
                float d4 = dist[idx - sw + 1] + 1.41421356f;
                if (d1 < d) d = d1;
                if (d2 < d) d = d2;
                if (d3 < d) d = d3;
                if (d4 < d) d = d4;
                dist[idx] = d;
            }
        }
    }
    float max_d = 0.0f;
    int best_x = 0, best_y = 0;
    for (int y = sh - 2; y >= 1; y--) {
        for (int x = sw - 2; x >= 1; x--) {
            int idx = y * sw + x;
            float d = dist[idx];
            if (d > 0.0f) {
                float d1 = dist[idx + sw] + 1.0f;
                float d2 = dist[idx + 1] + 1.0f;
                float d3 = dist[idx + sw + 1] + 1.41421356f;
                float d4 = dist[idx + sw - 1] + 1.41421356f;
                if (d1 < d) d = d1;
                if (d2 < d) d = d2;
                if (d3 < d) d = d3;
                if (d4 < d) d = d4;
                dist[idx] = d;
                if (d > max_d) {
                    max_d = d;
                    best_x = x;
                    best_y = y;
                }
            }
        }
    }
    free(dist);

    float R = max_d * 2.0f;
    float cx = (float)best_x * 2.0f;
    float cy = (float)best_y * 2.0f;
    q.cx = cx;
    q.cy = cy;
    q.radius = R;

    if (R < 55.0f || R > 190.0f) {
        if (out_qual) *out_qual = q;
        return -5; /* Palm too far, too close, or not present */
    }

    /* 3. Estimate hand orientation using finger lobes at r = 1.35 * R */
    uint8_t ring[360];
    for (int deg = 0; deg < 360; deg++) {
        float rad = (float)deg * (float)(M_PI / 180.0);
        int px = (int)lroundf(cx + cosf(rad) * R * 1.35f);
        int py = (int)lroundf(cy + sinf(rad) * R * 1.35f);
        ring[deg] = (px >= 0 && px < width && py >= 0 && py < height && (float)ch0_diff[py * width + px] > thr) ? 1 : 0;
    }

    int run_s[64], run_e[64], n_runs = 0;
    int in_run = 0, st = 0;
    for (int i = 0; i < 360; i++) {
        if (ring[i] && !in_run) {
            in_run = 1;
            st = i;
        } else if (!ring[i] && in_run) {
            in_run = 0;
            if (n_runs < 64) {
                run_s[n_runs] = st;
                run_e[n_runs] = i - 1;
                n_runs++;
            }
        }
    }
    if (in_run) {
        if (n_runs > 0 && run_s[0] == 0) {
            run_s[0] = st;
            run_e[0] += 360;
        } else if (n_runs < 64) {
            run_s[n_runs] = st;
            run_e[n_runs] = 359;
            n_runs++;
        }
    }

    /* Only consider finger lobes in the upper hemisphere (175..360 deg, plus wrap 0..5 deg)
       so wrist or thumb-base lobes in the lower hemisphere never flip orientation by 180 deg. */
    float finger_degs[64];
    int n_fingers = 0;
    for (int i = 0; i < n_runs; i++) {
        int w = run_e[i] - run_s[i] + 1;
        if (w >= 8 && w <= 32) {
            float c = fmodf(((float)(run_s[i] + run_e[i]) * 0.5f), 360.0f);
            if (c < 0.0f) c += 360.0f;
            if (c >= 175.0f || c <= 5.0f) {
                finger_degs[n_fingers++] = c;
            }
        }
    }

    /* Pick largest cluster of finger lobes within 95 degrees */
    float best_cl[64];
    int best_cl_n = 0;
    for (int i = 0; i < n_fingers; i++) {
        float base_d = finger_degs[i];
        float cl[64];
        int cl_n = 0;
        for (int j = 0; j < n_fingers; j++) {
            float diff = fmodf(finger_degs[j] - base_d + 360.0f, 360.0f);
            if (diff <= 95.0f || diff >= 355.0f) {
                cl[cl_n++] = finger_degs[j];
            }
        }
        if (cl_n > best_cl_n) {
            best_cl_n = cl_n;
            memcpy(best_cl, cl, (size_t)cl_n * sizeof(float));
        }
    }

    float finger_deg = 270.0f;
    q.finger_count = best_cl_n;
    /* Only trust finger-cluster average when at least 3 fingers are clearly separated;
       with 1-2 fingers, the average biases heavily toward whichever side fingers were visible. */
    if (best_cl_n >= 3) {
        float sx = 0.0f, sy = 0.0f;
        for (int i = 0; i < best_cl_n; i++) {
            float rad = best_cl[i] * (float)(M_PI / 180.0);
            sx += cosf(rad);
            sy += sinf(rad);
        }
        finger_deg = atan2f(sy, sx) * (float)(180.0 / M_PI);
        if (finger_deg < 0.0f) finger_deg += 360.0f;
    } else {
        /* Fallback when fingers are closed or partially cropped:
           1) Check for a merged upper-finger lobe (210..330 deg),
           2) Or point opposite to the wrist lobe in the bottom sector (45..135 deg),
           3) Otherwise default to upright (270 deg) and let ±30 deg matching align precisely. */
        int upper_i = -1, upper_w = -1;
        int lower_i = -1, lower_w = -1;
        for (int i = 0; i < n_runs; i++) {
            int w = run_e[i] - run_s[i] + 1;
            float c = fmodf(((float)(run_s[i] + run_e[i]) * 0.5f), 360.0f);
            if (c < 0.0f) c += 360.0f;
            if (c >= 210.0f && c <= 330.0f && w > upper_w) {
                upper_w = w;
                upper_i = i;
            }
            if (c >= 45.0f && c <= 135.0f && w >= 18 && w <= 75 && w > lower_w) {
                lower_w = w;
                lower_i = i;
            }
        }
        if (upper_i >= 0 && upper_w >= 30) {
            finger_deg = fmodf(((float)(run_s[upper_i] + run_e[upper_i]) * 0.5f), 360.0f);
        } else if (lower_i >= 0) {
            float wc = fmodf(((float)(run_s[lower_i] + run_e[lower_i]) * 0.5f), 360.0f);
            finger_deg = fmodf(wc + 180.0f, 360.0f);
        } else {
            finger_deg = 270.0f;
        }
    }

    float rot_deg = finger_deg - 270.0f;
    while (rot_deg > 180.0f) rot_deg -= 360.0f;
    while (rot_deg < -180.0f) rot_deg += 360.0f;
    /* Clamp extreme spurious rotations (sensor is desk-mounted, natural hand tilt is within ±45 deg) */
    if (rot_deg > 45.0f || rot_deg < -45.0f) {
        rot_deg = 0.0f;
        finger_deg = 270.0f;
    }
    q.finger_deg = finger_deg;
    q.rot_deg = rot_deg;

    /* 4. Sample normalized 128x128 ROI (heap-allocated to keep stack usage tiny on worker threads) */
    const size_t roi_bytes = (size_t)(ROI_N * ROI_N) * sizeof(float);
    float *work = malloc(roi_bytes * 8);
    if (!work) return -4;
    float *roi      = work + 0 * (ROI_N * ROI_N);
    float *bg       = work + 1 * (ROI_N * ROI_N);
    float *tmp      = work + 2 * (ROI_N * ROI_N);
    float *norm     = work + 3 * (ROI_N * ROI_N);
    float *blurred  = work + 4 * (ROI_N * ROI_N);
    float *best_mag = work + 5 * (ROI_N * ROI_N);
    float *best_c2  = work + 6 * (ROI_N * ROI_N);
    float *best_s2  = work + 7 * (ROI_N * ROI_N);

    float side = 1.55f * R;
    float rad = rot_deg * (float)(M_PI / 180.0);
    float ca = cosf(rad), sa = sinf(rad);
    double roi_sum = 0.0;

    for (int ry = 0; ry < ROI_N; ry++) {
        float uy = (((float)ry + 0.5f) / (float)ROI_N - 0.5f) * side;
        for (int rx = 0; rx < ROI_N; rx++) {
            float ux = (((float)rx + 0.5f) / (float)ROI_N - 0.5f) * side;
            float sx = cx + ux * ca - uy * sa;
            float sy = cy + ux * sa + uy * ca;
            int x0 = (int)floorf(sx);
            int y0 = (int)floorf(sy);
            float fx = sx - (float)x0;
            float fy = sy - (float)y0;
            float v = 0.0f;
            if (x0 >= 0 && x0 < width - 1 && y0 >= 0 && y0 < height - 1) {
                float p00 = (float)ch0_diff[y0 * width + x0];
                float p10 = (float)ch0_diff[y0 * width + x0 + 1];
                float p01 = (float)ch0_diff[(y0 + 1) * width + x0];
                float p11 = (float)ch0_diff[(y0 + 1) * width + x0 + 1];
                v = p00 * (1.0f - fx) * (1.0f - fy)
                  + p10 * fx * (1.0f - fy)
                  + p01 * (1.0f - fx) * fy
                  + p11 * fx * fy;
            }
            roi[ry * ROI_N + rx] = v;
            roi_sum += v;
        }
    }

    q.roi_mean = (float)(roi_sum / (ROI_N * ROI_N));
    if (q.roi_mean < 35.0f || q.roi_mean > 240.0f) {
        free(work);
        if (out_qual) *out_qual = q;
        return -6; /* Bad exposure / no palm */
    }

    /* 5. Illumination removal + multi-scale Hessian vein extraction */
    gaussian_blur_2d(roi, bg, tmp, ROI_N, ROI_N, 9.0f);
    for (int i = 0; i < ROI_N * ROI_N; i++) {
        norm[i] = (bg[i] - roi[i]) / (bg[i] + 15.0f);
        best_mag[i] = 0.0f;
        best_c2[i] = 0.0f;
        best_s2[i] = 0.0f;
    }

    const float sigmas[3] = {1.8f, 2.8f, 4.0f};
    for (int si = 0; si < 3; si++) {
        float sigma = sigmas[si];
        float s2 = sigma * sigma;
        gaussian_blur_2d(norm, blurred, tmp, ROI_N, ROI_N, sigma);

        for (int y = 1; y < ROI_N - 1; y++) {
            for (int x = 1; x < ROI_N - 1; x++) {
                int idx = y * ROI_N + x;
                float dxx = blurred[idx + 1] - 2.0f * blurred[idx] + blurred[idx - 1];
                float dyy = blurred[idx + ROI_N] - 2.0f * blurred[idx] + blurred[idx - ROI_N];
                float dxy = 0.25f * (blurred[idx + ROI_N + 1] - blurred[idx + ROI_N - 1]
                                   - blurred[idx - ROI_N + 1] + blurred[idx - ROI_N - 1]);
                float hxx = -dxx * s2;
                float hyy = -dyy * s2;
                float hxy = -dxy * s2;
                float tr = hxx + hyy;
                float diff = hxx - hyy;
                float disc2 = diff * diff + 4.0f * hxy * hxy;
                float disc = (disc2 > 0.0f) ? sqrtf(disc2) : 0.0f;
                float lam1 = 0.5f * (tr + disc);
                float lam2 = 0.5f * (tr - disc);
                float mag = lam1 - 0.5f * fabsf(lam2);
                if (mag > best_mag[idx]) {
                    best_mag[idx] = mag;
                    if (disc > 1e-6f) {
                        float inv_d = 1.0f / disc;
                        best_c2[idx] = diff * inv_d;
                        best_s2[idx] = (2.0f * hxy) * inv_d;
                    } else {
                        best_c2[idx] = 0.0f;
                        best_s2[idx] = 0.0f;
                    }
                }
            }
        }
    }

    /* 6. Downsample 2x2 to 64x64 template */
    memset(out_tpl, 0, sizeof(*out_tpl));
    double energy_sum = 0.0;
    for (int y = 0; y < PALM_FEAT_SIZE; y++) {
        for (int x = 0; x < PALM_FEAT_SIZE; x++) {
            int i00 = (y * 2) * ROI_N + (x * 2);
            int i10 = i00 + 1;
            int i01 = i00 + ROI_N;
            int i11 = i01 + 1;
            float m = 0.25f * (best_mag[i00] + best_mag[i10] + best_mag[i01] + best_mag[i11]);
            float vx = 0.25f * (best_mag[i00] * best_c2[i00] + best_mag[i10] * best_c2[i10]
                              + best_mag[i01] * best_c2[i01] + best_mag[i11] * best_c2[i11]);
            float vy = 0.25f * (best_mag[i00] * best_s2[i00] + best_mag[i10] * best_s2[i10]
                              + best_mag[i01] * best_s2[i01] + best_mag[i11] * best_s2[i11]);
            int oidx = y * PALM_FEAT_SIZE + x;
            out_tpl->mag[oidx] = m;
            out_tpl->vx[oidx] = vx;
            out_tpl->vy[oidx] = vy;
            if (g_cmask[oidx]) energy_sum += m;
        }
    }

    q.vein_energy = (float)(energy_sum / (double)g_cmask_count);
    out_tpl->vein_energy = q.vein_energy;
    out_tpl->radius = R;
    free(work);
    if (out_qual) *out_qual = q;

    if (q.vein_energy < 0.0020f) {
        return -7; /* Insufficient vascular texture (flat object / blur) */
    }

    return 0;
}

static void transform_template(
    const palm_template_t *ref,
    float ddeg,
    float scale,
    float rmag[PALM_FEAT_PIXELS],
    float rvx[PALM_FEAT_PIXELS],
    float rvy[PALM_FEAT_PIXELS]
) {
    const int M = PALM_FEAT_SIZE;
    const float half = (float)(M - 1) * 0.5f;
    float rad = ddeg * (float)(M_PI / 180.0);
    float ca = cosf(rad) / scale, sa = sinf(rad) / scale;
    float c2a = cosf(2.0f * rad), s2a = sinf(2.0f * rad);

    for (int y = 0; y < M; y++) {
        float uy = (float)y - half;
        for (int x = 0; x < M; x++) {
            float ux = (float)x - half;
            float sx = half + ux * ca + uy * sa;
            float sy = half - ux * sa + uy * ca;
            int x0 = (int)floorf(sx);
            int y0 = (int)floorf(sy);
            float fx = sx - (float)x0;
            float fy = sy - (float)y0;
            int idx = y * M + x;

            float pm = 0.0f, pvx = 0.0f, pvy = 0.0f;
            if (x0 >= 0 && x0 < M - 1 && y0 >= 0 && y0 < M - 1) {
                float w00 = (1.0f - fx) * (1.0f - fy);
                float w10 = fx * (1.0f - fy);
                float w01 = (1.0f - fx) * fy;
                float w11 = fx * fy;
                int i00 = y0 * M + x0;
                int i10 = i00 + 1;
                int i01 = i00 + M;
                int i11 = i01 + 1;
                pm  = ref->mag[i00]*w00 + ref->mag[i10]*w10 + ref->mag[i01]*w01 + ref->mag[i11]*w11;
                pvx = ref->vx[i00]*w00  + ref->vx[i10]*w10  + ref->vx[i01]*w01  + ref->vx[i11]*w11;
                pvy = ref->vy[i00]*w00  + ref->vy[i10]*w10  + ref->vy[i01]*w01  + ref->vy[i11]*w11;
            }
            rmag[idx] = pm;
            rvx[idx]  =  pvx * c2a + pvy * s2a;
            rvy[idx]  = -pvx * s2a + pvy * c2a;
        }
    }
}

static void eval_shift(
    const float *m1z,
    const float *vx1,
    const float *vy1,
    float vnorm1,
    const float *rmag,
    const float *rvx,
    const float *rvy,
    int dx,
    int dy,
    float *out_score,
    float *out_mag,
    float *out_ori
) {
    const int M = PALM_FEAT_SIZE;
    double m2_sum = 0.0;
    double m2_sq_sum = 0.0;
    double dot_mag = 0.0;
    double v2_sq = 0.0;
    double dot_ori = 0.0;

    for (int y = 0; y < M; y++) {
        int sy = y - dy;
        int valid_y = (sy >= 0 && sy < M);
        for (int x = 0; x < M; x++) {
            int idx = y * M + x;
            if (!g_cmask[idx]) continue;
            int sx = x - dx;
            float pm = 0.0f, pvx = 0.0f, pvy = 0.0f;
            if (valid_y && sx >= 0 && sx < M) {
                int sidx = sy * M + sx;
                pm  = rmag[sidx];
                pvx = rvx[sidx];
                pvy = rvy[sidx];
            }
            m2_sum    += pm;
            m2_sq_sum += (double)pm * pm;
            dot_mag   += (double)m1z[idx] * pm; /* valid since sum(m1z) == 0 */
            v2_sq     += (double)pvx * pvx + (double)pvy * pvy;
            dot_ori   += (double)vx1[idx] * pvx + (double)vy1[idx] * pvy;
        }
    }

    double var2 = m2_sq_sum - (m2_sum * m2_sum) / (double)g_cmask_count;
    if (var2 < 0.0) var2 = 0.0;

    float s_mag = (float)(dot_mag / (sqrt(var2) + 1e-6));
    float s_ori = (float)(dot_ori / ((double)vnorm1 * sqrt(v2_sq) + 1e-6));
    *out_mag = s_mag;
    *out_ori = s_ori;
    *out_score = 0.5f * s_mag + 0.5f * s_ori;
}

void palm_match_pair(
    const palm_template_t *probe,
    const palm_template_t *ref,
    palm_match_t *out_match
) {
    ensure_cmask();

    /* Pre-normalize probe magnitude & complex tensor norm */
    double m1_sum = 0.0, v1_sq = 0.0;
    for (int i = 0; i < PALM_FEAT_PIXELS; i++) {
        if (!g_cmask[i]) continue;
        m1_sum += probe->mag[i];
        v1_sq += (double)probe->vx[i] * probe->vx[i] + (double)probe->vy[i] * probe->vy[i];
    }
    float m1_mean = (float)(m1_sum / (double)g_cmask_count);
    double m1_sq = 0.0;
    for (int i = 0; i < PALM_FEAT_PIXELS; i++) {
        if (!g_cmask[i]) continue;
        float d = probe->mag[i] - m1_mean;
        m1_sq += (double)d * d;
    }
    float m1_inv = 1.0f / (float)(sqrt(m1_sq) + 1e-6);
    float m1z[PALM_FEAT_PIXELS];
    for (int i = 0; i < PALM_FEAT_PIXELS; i++) {
        m1z[i] = g_cmask[i] ? (probe->mag[i] - m1_mean) * m1_inv : 0.0f;
    }
    float vnorm1 = (float)(sqrt(v1_sq) + 1e-6);

    palm_match_t best;
    memset(&best, 0, sizeof(best));
    best.score = -2.0f;

    float rmag[PALM_FEAT_PIXELS], rvx[PALM_FEAT_PIXELS], rvy[PALM_FEAT_PIXELS];

    /* Stage 1: Coarse search (-30..+30 deg step 5, -6..+6 px step 2) */
    for (int deg = -30; deg <= 30; deg += 5) {
        transform_template(ref, (float)deg, 1.0f, rmag, rvx, rvy);
        for (int dy = -6; dy <= 6; dy += 2) {
            for (int dx = -6; dx <= 6; dx += 2) {
                float sc, sm, so;
                eval_shift(m1z, probe->vx, probe->vy, vnorm1, rmag, rvx, rvy, dx, dy, &sc, &sm, &so);
                if (sc > best.score) {
                    best.score = sc;
                    best.score_mag = sm;
                    best.score_ori = so;
                    best.best_deg = (float)deg;
                    best.best_dx = dx;
                    best.best_dy = dy;
                }
            }
        }
    }

    /* Stage 2: Fine search around coarse optimum (±3 deg step 1, scale 0.92..1.08, ±1 px step 1) */
    float cdeg = best.best_deg;
    int cdx = best.best_dx;
    int cdy = best.best_dy;
    const float scales[5] = {0.92f, 0.96f, 1.00f, 1.04f, 1.08f};
    for (int si = 0; si < 5; si++) {
        for (int ddeg = -3; ddeg <= 3; ddeg++) {
            transform_template(ref, cdeg + (float)ddeg, scales[si], rmag, rvx, rvy);
            for (int ddy = -1; ddy <= 1; ddy++) {
                for (int ddx = -1; ddx <= 1; ddx++) {
                    float sc, sm, so;
                    eval_shift(m1z, probe->vx, probe->vy, vnorm1, rmag, rvx, rvy, cdx + ddx, cdy + ddy, &sc, &sm, &so);
                    if (sc > best.score) {
                        best.score = sc;
                        best.score_mag = sm;
                        best.score_ori = so;
                        best.best_deg = cdeg + (float)ddeg;
                        best.best_dx = cdx + ddx;
                        best.best_dy = cdy + ddy;
                    }
                }
            }
        }
    }

    *out_match = best;
}

void palm_match_db(
    const palm_template_t *probe,
    const palm_db_t *db,
    palm_match_t *out_match
) {
    memset(out_match, 0, sizeof(*out_match));
    out_match->score = -2.0f;
    out_match->best_idx = -1;
    if (!probe || !db || db->count == 0) return;

    for (uint32_t i = 0; i < db->count && i < PALM_MAX_TEMPLATES; i++) {
        palm_match_t m;
        palm_match_pair(probe, &db->items[i], &m);
        if (m.score > out_match->score) {
            *out_match = m;
            out_match->best_idx = (int)i;
        }
    }
}

typedef struct {
    uint32_t magic;
    uint32_t version;
    uint32_t feat_size;
    uint32_t count;
} palm_db_header_t;

int palm_db_save(const char *path, const palm_db_t *db) {
    if (!path || !db || db->count > PALM_MAX_TEMPLATES) return -1;
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (fd < 0) return -2;

    palm_db_header_t hdr;
    hdr.magic = PALM_DB_MAGIC;
    hdr.version = PALM_DB_VERSION;
    hdr.feat_size = PALM_FEAT_SIZE;
    hdr.count = db->count;

    ssize_t w1 = write(fd, &hdr, sizeof(hdr));
    size_t body_len = (size_t)db->count * sizeof(palm_template_t);
    ssize_t w2 = (body_len > 0) ? write(fd, db->items, body_len) : 0;
    close(fd);
    if (w1 != (ssize_t)sizeof(hdr) || w2 != (ssize_t)body_len) return -3;
    return 0;
}

int palm_db_load(const char *path, palm_db_t *db) {
    if (!path || !db) return -1;
    memset(db, 0, sizeof(*db));
    int fd = open(path, O_RDONLY);
    if (fd < 0) return -2;

    palm_db_header_t hdr;
    if (read(fd, &hdr, sizeof(hdr)) != (ssize_t)sizeof(hdr)) {
        close(fd);
        return -3;
    }
    if (hdr.magic != PALM_DB_MAGIC || hdr.version != PALM_DB_VERSION ||
        hdr.feat_size != PALM_FEAT_SIZE || hdr.count > PALM_MAX_TEMPLATES) {
        close(fd);
        return -4;
    }
    size_t body_len = (size_t)hdr.count * sizeof(palm_template_t);
    if (body_len > 0 && read(fd, db->items, body_len) != (ssize_t)body_len) {
        close(fd);
        return -5;
    }
    close(fd);
    db->count = hdr.count;
    return 0;
}

void palm_template_to_gray(const palm_template_t *tpl, uint8_t out_gray[PALM_FEAT_PIXELS]) {
    ensure_cmask();
    float mx = 1e-6f;
    for (int i = 0; i < PALM_FEAT_PIXELS; i++) {
        if (g_cmask[i] && tpl->mag[i] > mx) mx = tpl->mag[i];
    }
    for (int i = 0; i < PALM_FEAT_PIXELS; i++) {
        if (!g_cmask[i]) {
            out_gray[i] = 0;
        } else {
            float v = (tpl->mag[i] / mx) * 255.0f;
            if (v < 0.0f) v = 0.0f;
            if (v > 255.0f) v = 255.0f;
            out_gray[i] = (uint8_t)v;
        }
    }
}
