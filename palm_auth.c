#include "palm_usb.h"
#include "palm_vein.h"

#include <math.h>
#include <pwd.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>
#include <zlib.h>

static volatile sig_atomic_t g_stop = 0;

static void on_sigint(int sig) {
    (void)sig;
    g_stop = 1;
}

static double now_ms(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return (double)tv.tv_sec * 1000.0 + (double)tv.tv_usec / 1000.0;
}

static void get_default_db_path(char *buf, size_t len) {
    const char *home = getenv("HOME");
    if (!home || !home[0]) {
        struct passwd *pw = getpwuid(getuid());
        if (pw) home = pw->pw_dir;
    }
    if (!home) home = ".";
    char dir[512];
    snprintf(dir, sizeof(dir), "%s/.palmsecure", home);
    mkdir(dir, 0700);
    snprintf(buf, len, "%s/default.pvdb", dir);
}

static const char *extract_err_str(int rc) {
    switch (rc) {
        case -2: return "no hand (sensor dummy frame)";
        case -3: return "no IR 4-dot reflection";
        case -5: return "hand distance out of range";
        case -6: return "bad ROI brightness";
        case -7: return "insufficient vein texture";
        default: return "extraction failed";
    }
}

/* Capture one valid frame when hand is detected; returns 0 on success, 1 on timeout/stop */
static int capture_one_template(
    palm_dev_t *dev,
    double timeout_ms,
    int require_hand_clear_first,
    palm_template_t *out_tpl,
    palm_quality_t *out_qual
) {
    uint8_t *ch0_raw  = malloc(PALM_IMG_SIZE);
    uint8_t *ch0_on   = malloc(PALM_IMG_SIZE);
    uint8_t *ch0_off  = malloc(PALM_IMG_SIZE);
    uint8_t *ch0_diff = malloc(PALM_IMG_SIZE);
    uint8_t *ch3_on   = malloc(PALM_IMG_SIZE);
    uint8_t *ch3_off  = malloc(PALM_IMG_SIZE);
    uint8_t *ch3_diff = malloc(PALM_IMG_SIZE);
    if (!ch0_raw || !ch0_on || !ch0_off || !ch0_diff || !ch3_on || !ch3_off || !ch3_diff) {
        free(ch0_raw); free(ch0_on); free(ch0_off); free(ch0_diff);
        free(ch3_on); free(ch3_off); free(ch3_diff);
        return -1;
    }

    double t0 = now_ms();
    int first = 1;
    int waiting_clear = require_hand_clear_first;
    int stable_hits = 0;
    double prev_avg_dist = -1.0;
    int ret = 1;

    palm_lights_scan(dev, 1);

    while (!g_stop) {
        if (timeout_ms > 0 && (now_ms() - t0) > timeout_ms) {
            ret = 1;
            break;
        }

        palm_detect_t det;
        if (palm_detect(dev, first, &det) != 0) {
            usleep(100000);
            continue;
        }
        first = 0;

        int nonzero = 0, sum_dist = 0;
        for (int i = 0; i < 4; i++) {
            if (det.dist[i] > 0) { nonzero++; sum_dist += det.dist[i]; }
        }
        double avg_dist = nonzero > 0 ? (double)sum_dist / (double)nonzero : 0.0;
        int hand_present = (nonzero >= 3 && avg_dist >= 10.0 && avg_dist <= 155.0) || (det.bg_mean >= 20.0);

        if (waiting_clear) {
            if (!hand_present) {
                waiting_clear = 0;
                printf("\rReady — hold your palm 4-8cm above the sensor...                  \n");
                fflush(stdout);
            } else {
                printf("\rPlease lift your hand briefly... dist=(%3u,%3u,%3u,%3u)   ",
                       det.dist[0], det.dist[1], det.dist[2], det.dist[3]);
                fflush(stdout);
                usleep(120000);
                continue;
            }
        }

        if (hand_present) {
            if (prev_avg_dist >= 0.0 && fabs(avg_dist - prev_avg_dist) <= 8.0) {
                stable_hits++;
            } else {
                stable_hits = 1;
            }
            prev_avg_dist = avg_dist;
        } else {
            stable_hits = 0;
            prev_avg_dist = -1.0;
        }

        printf("\rScanning... dist=(%3u,%3u,%3u,%3u) bg=%4.1f hits=%d   ",
               det.dist[0], det.dist[1], det.dist[2], det.dist[3], det.bg_mean, stable_hits);
        fflush(stdout);

        if (stable_hits >= 2) {
            uint16_t exp_ch0 = (avg_dist <= 55.0) ? 0x5d0 : (avg_dist <= 68.0) ? 0x440 : (avg_dist <= 82.0) ? 0x300 : 0x220;
            int cr = -1, er = -1;
            palm_quality_t q;
            memset(&q, 0, sizeof(q));

            for (int ae = 0; ae < 2; ae++) {
                cr = palm_capture_all(dev, exp_ch0, 0x200,
                                      ch0_raw, ch0_on, ch0_off, ch0_diff,
                                      ch3_on, ch3_off, ch3_diff);
                if (cr != 0) break;
                er = palm_extract_template(ch0_diff, ch3_diff, PALM_WIDTH, PALM_HEIGHT, out_tpl, &q);
                int needs_ae = (ae == 0) && (
                    (er == 0 && (q.roi_mean > 185.0f || q.roi_mean < 65.0f)) ||
                    ((er == -6 || er == -7) && q.roi_mean > 180.0f)
                );
                if (needs_ae) {
                    double m = q.roi_mean > 25.0f ? (double)q.roi_mean : 25.0;
                    int nxt = (int)((double)exp_ch0 * 128.0 / m);
                    if (nxt < 0x120) nxt = 0x120;
                    if (nxt > 0x780) nxt = 0x780;
                    if ((uint16_t)nxt != exp_ch0) {
                        exp_ch0 = (uint16_t)nxt;
                        continue;
                    }
                }
                break;
            }
            /* Restore scan lights after capture */
            palm_lights_scan(dev, 1);
            first = 1;

            if (cr == 0) {
                if (er == 0) {
                    if (out_qual) *out_qual = q;
                    ret = 0;
                    break;
                } else {
                    printf("\rFrame skipped (%s: R=%.0f, mean=%.0f, exp=0x%x, E=%.4f)         \n",
                           extract_err_str(er), q.radius, q.roi_mean, exp_ch0, q.vein_energy);
                    stable_hits = 0;
                }
            }
        }
        usleep(100000);
    }

    free(ch0_raw); free(ch0_on); free(ch0_off); free(ch0_diff);
    free(ch3_on); free(ch3_off); free(ch3_diff);
    return ret;
}

static int cmd_enroll(const char *db_path, int target_samples) {
    if (target_samples < 1) target_samples = 1;
    if (target_samples > PALM_MAX_TEMPLATES) target_samples = PALM_MAX_TEMPLATES;

    palm_dev_t dev;
    if (palm_open(&dev) != 0 || palm_init_session(&dev) != 0) {
        fprintf(stderr, "Error: Could not open/initialize PalmSecure sensor.\n");
        palm_close(&dev);
        return 1;
    }

    printf("PalmSecure Enroll (%s, PID=0x%04x)\n", dev.part_number, dev.pid);
    printf("Target DB: %s (%d samples)\n", db_path, target_samples);
    printf("Hold your palm 4-8cm above the sensor. Lift briefly between samples.\n\n");

    palm_db_t db;
    memset(&db, 0, sizeof(db));

    while ((int)db.count < target_samples && !g_stop) {
        printf("\n=== Sample %u / %d ===\n", db.count + 1, target_samples);
        palm_template_t tpl;
        palm_quality_t q;
        int rc = capture_one_template(&dev, 30000.0, db.count > 0 ? 1 : 0, &tpl, &q);
        if (rc != 0) {
            printf("\nEnrollment aborted or timed out.\n");
            palm_close(&dev);
            return 1;
        }

        if (db.count > 0) {
            palm_match_t m;
            palm_match_db(&tpl, &db, &m);
            printf("\n  Captured! R=%.1f rot=%.1f° fingers=%d energy=%.4f | self-match=%.3f (mag=%.3f ori=%.3f)\n",
                   q.radius, q.rot_deg, q.finger_count, q.vein_energy, m.score, m.score_mag, m.score_ori);
            if (m.score < 0.35f) {
                printf("  WARNING: Low consistency with previous sample (%.3f < 0.35). Please use the same palm and retry.\n", m.score);
                continue;
            }
        } else {
            printf("\n  Captured! R=%.1f rot=%.1f° fingers=%d energy=%.4f\n",
                   q.radius, q.rot_deg, q.finger_count, q.vein_energy);
        }

        db.items[db.count++] = tpl;
    }

    palm_close(&dev);

    if ((int)db.count < target_samples) return 1;

    if (palm_db_save(db_path, &db) != 0) {
        fprintf(stderr, "Error: Failed to save DB to %s\n", db_path);
        return 1;
    }

    printf("\nEnrollment complete! Saved %u templates to %s (mode 0600).\n", db.count, db_path);
    return 0;
}

static int cmd_verify(const char *db_path, float threshold, double timeout_sec) {
    palm_db_t db;
    if (palm_db_load(db_path, &db) != 0 || db.count == 0) {
        fprintf(stderr, "Error: Could not load template DB from %s (run 'enroll' first).\n", db_path);
        return 2;
    }

    palm_dev_t dev;
    if (palm_open(&dev) != 0 || palm_init_session(&dev) != 0) {
        fprintf(stderr, "Error: Could not open/initialize PalmSecure sensor.\n");
        palm_close(&dev);
        return 2;
    }

    printf("PalmSecure Verify (DB: %u templates, threshold=%.2f, timeout=%.0fs)\n",
           db.count, threshold, timeout_sec);
    printf("Hold your palm 4-8cm above the sensor...\n");

    double t_start = now_ms();
    double deadline = t_start + timeout_sec * 1000.0;
    palm_match_t best_overall;
    memset(&best_overall, 0, sizeof(best_overall));
    best_overall.score = -2.0f;
    int attempts = 0;
    int authenticated = 0;

    while (!g_stop && now_ms() < deadline) {
        double rem = deadline - now_ms();
        palm_template_t probe;
        palm_quality_t q;
        int rc = capture_one_template(&dev, rem, 0, &probe, &q);
        if (rc != 0) break;

        double m_t0 = now_ms();
        palm_match_t m;
        palm_match_db(&probe, &db, &m);
        double m_ms = now_ms() - m_t0;
        attempts++;

        printf("\n[Attempt %d] score=%.3f (mag=%.3f, ori=%.3f, tpl=#%d, ddeg=%.0f°, dx=%d, dy=%d, %.1fms) R=%.1f E=%.4f\n",
               attempts, m.score, m.score_mag, m.score_ori, m.best_idx,
               m.best_deg, m.best_dx, m.best_dy, m_ms, q.radius, q.vein_energy);

        if (m.score > best_overall.score) best_overall = m;

        if (m.score >= threshold && m.score_mag >= threshold * 0.85f && m.score_ori >= threshold * 0.85f) {
            authenticated = 1;
            break;
        }
        printf("  Below threshold (%.2f) — retrying...\n", threshold);
        usleep(200000);
    }

    palm_close(&dev);

    if (authenticated) {
        printf("\n==> AUTHENTICATED (score=%.3f >= %.2f)\n", best_overall.score, threshold);
        return 0;
    } else {
        printf("\n==> DENIED (best score=%.3f < %.2f, attempts=%d)\n",
               best_overall.score > -1.5f ? best_overall.score : 0.0f, threshold, attempts);
        return 1;
    }
}

static int cmd_info(const char *db_path) {
    palm_db_t db;
    if (palm_db_load(db_path, &db) != 0) {
        fprintf(stderr, "Error: Could not load DB from %s\n", db_path);
        return 1;
    }
    printf("DB: %s (%u templates)\n", db_path, db.count);
    for (uint32_t i = 0; i < db.count; i++) {
        printf("  #%u: radius=%.1f, vein_energy=%.5f\n", i, db.items[i].radius, db.items[i].vein_energy);
    }
    if (db.count >= 2) {
        printf("\nPairwise similarity matrix:\n");
        for (uint32_t i = 0; i < db.count; i++) {
            printf("  #%u:", i);
            for (uint32_t j = 0; j < db.count; j++) {
                palm_match_t m;
                palm_match_pair(&db.items[i], &db.items[j], &m);
                printf(" %5.3f", m.score);
            }
            printf("\n");
        }
    }
    return 0;
}

/* Minimal PNG reader for 8-bit grayscale (filter 0) for offline bench-self testing */
static int read_png_gray_simple(const char *path, uint8_t **out_buf, int *out_w, int *out_h) {
    FILE *f = fopen(path, "rb");
    if (!f) return -1;
    fseek(f, 0, SEEK_END);
    long fsz = ftell(f);
    fseek(f, 0, SEEK_SET);
    uint8_t *file = malloc((size_t)fsz);
    if (!file) { fclose(f); return -2; }
    fread(file, 1, (size_t)fsz, f);
    fclose(f);

    uint8_t *idat = malloc((size_t)fsz);
    size_t idat_len = 0;
    int w = 0, h = 0;
    size_t pos = 8;
    while (pos + 12 <= (size_t)fsz) {
        uint32_t ln = ((uint32_t)file[pos] << 24) | ((uint32_t)file[pos+1] << 16)
                    | ((uint32_t)file[pos+2] << 8) | (uint32_t)file[pos+3];
        const char *ct = (const char *)&file[pos + 4];
        const uint8_t *cd = &file[pos + 8];
        if (memcmp(ct, "IHDR", 4) == 0) {
            w = (int)(((uint32_t)cd[0] << 24) | ((uint32_t)cd[1] << 16) | ((uint32_t)cd[2] << 8) | cd[3]);
            h = (int)(((uint32_t)cd[4] << 24) | ((uint32_t)cd[5] << 16) | ((uint32_t)cd[6] << 8) | cd[7]);
        } else if (memcmp(ct, "IDAT", 4) == 0) {
            memcpy(idat + idat_len, cd, ln);
            idat_len += ln;
        }
        pos += 12 + ln;
    }
    free(file);

    uLongf raw_len = (uLongf)((size_t)h * (size_t)(w + 1));
    uint8_t *raw = malloc(raw_len);
    int zr = uncompress(raw, &raw_len, idat, (uLong)idat_len);
    free(idat);
    if (zr != Z_OK) { free(raw); return -3; }

    uint8_t *gray = malloc((size_t)w * (size_t)h);
    for (int y = 0; y < h; y++) {
        memcpy(gray + y * w, raw + y * (w + 1) + 1, (size_t)w);
    }
    free(raw);
    *out_buf = gray;
    *out_w = w;
    *out_h = h;
    return 0;
}

static int cmd_bench_self(const char *png_path) {
    uint8_t *img = NULL;
    int w = 0, h = 0;
    if (read_png_gray_simple(png_path, &img, &w, &h) != 0) {
        fprintf(stderr, "Failed to read PNG: %s\n", png_path);
        return 1;
    }

    double t0 = now_ms();
    palm_template_t tpl1;
    palm_quality_t q1;
    int er = palm_extract_template(img, NULL, w, h, &tpl1, &q1);
    double t_ext = now_ms() - t0;
    printf("Extract (%dx%d): rc=%d in %.2f ms | center=(%.1f,%.1f) R=%.1f finger_deg=%.1f rot=%.1f° fingers=%d roi_mean=%.1f E=%.5f\n",
           w, h, er, t_ext, q1.cx, q1.cy, q1.radius, q1.finger_deg, q1.rot_deg, q1.finger_count, q1.roi_mean, q1.vein_energy);
    if (er != 0) { free(img); return 1; }

    /* Horizontally flipped image = simulated opposite hand */
    uint8_t *flip = malloc((size_t)w * (size_t)h);
    for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) flip[y * w + x] = img[y * w + (w - 1 - x)];
    }
    palm_template_t tpl_flip;
    palm_extract_template(flip, NULL, w, h, &tpl_flip, NULL);
    free(flip);
    free(img);

    double tm0 = now_ms();
    palm_match_t m_self, m_flip;
    palm_match_pair(&tpl1, &tpl1, &m_self);
    double t_match = now_ms() - tm0;
    palm_match_pair(&tpl1, &tpl_flip, &m_flip);

    printf("Self match:     score=%.3f (mag=%.3f, ori=%.3f) in %.2f ms\n",
           m_self.score, m_self.score_mag, m_self.score_ori, t_match);
    printf("Flipped match:  score=%.3f (mag=%.3f, ori=%.3f)\n",
           m_flip.score, m_flip.score_mag, m_flip.score_ori);
    return 0;
}

static void usage(const char *prog) {
    printf("Usage:\n");
    printf("  %s enroll [--samples N] [--db PATH]              Enroll palm vein templates\n", prog);
    printf("  %s verify [--threshold T] [--timeout S] [--db P] Verify palm against enrolled DB\n", prog);
    printf("  %s info [--db PATH]                              Inspect enrolled template DB\n", prog);
    printf("  %s bench-self <ch0_diff.png>                     Offline extraction/match benchmark\n", prog);
}

int main(int argc, char **argv) {
    if (argc < 2) {
        usage(argv[0]);
        return 1;
    }

    signal(SIGINT, on_sigint);
    signal(SIGTERM, on_sigint);

    const char *cmd = argv[1];
    char db_path[512];
    get_default_db_path(db_path, sizeof(db_path));

    int samples = 5;
    float threshold = 0.50f;
    double timeout_sec = 10.0;

    for (int i = 2; i < argc; i++) {
        if (strcmp(argv[i], "--db") == 0 && i + 1 < argc) {
            snprintf(db_path, sizeof(db_path), "%s", argv[++i]);
        } else if (strcmp(argv[i], "--samples") == 0 && i + 1 < argc) {
            samples = atoi(argv[++i]);
        } else if (strcmp(argv[i], "--threshold") == 0 && i + 1 < argc) {
            threshold = strtof(argv[++i], NULL);
        } else if (strcmp(argv[i], "--timeout") == 0 && i + 1 < argc) {
            timeout_sec = strtod(argv[++i], NULL);
        }
    }

    if (strcmp(cmd, "enroll") == 0) {
        return cmd_enroll(db_path, samples);
    } else if (strcmp(cmd, "verify") == 0) {
        return cmd_verify(db_path, threshold, timeout_sec);
    } else if (strcmp(cmd, "info") == 0) {
        return cmd_info(db_path);
    } else if (strcmp(cmd, "bench-self") == 0 && argc >= 3) {
        return cmd_bench_self(argv[2]);
    }

    usage(argv[0]);
    return 1;
}
