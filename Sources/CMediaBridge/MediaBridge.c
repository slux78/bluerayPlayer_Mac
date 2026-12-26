#include "MediaBridge.h"

#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <math.h>
#include <time.h>
#include <pthread.h>
#include <stdatomic.h>

#include <libbluray/bluray.h>
#include <libbluray/meta_data.h>
#include <libbluray/overlay.h>
#include <libbluray/keys.h>

#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libavutil/avutil.h>
#include <libavutil/imgutils.h>
#include <libavutil/opt.h>
#include <libavutil/channel_layout.h>
#include <libavutil/hwcontext.h>
#include <libswscale/swscale.h>
#include <libswresample/swresample.h>

#define BD_IO_BUFFER_SIZE (6144 * 16)
#define BD_SLOT_SIZE (6144 * 680)  // ~4.18 MB per slot (8.36 MB async double-buffer)
#define AUDIO_OUT_SAMPLE_RATE 48000
#define AUDIO_OUT_CHANNELS 2

// Global optical drive I/O arbiter: prevents laser head thrashing between
// live Blu-ray playback (high priority) and background subtitle extraction (low priority).
static pthread_mutex_t g_bd_io_mutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t  g_bd_io_cond  = PTHREAD_COND_INITIALIZER;
static atomic_int      g_bd_playback_priority = 0;

// MARK: - Internal Structs

struct MBBlurayContext {
    BLURAY *bd;
    int title_count;
    int main_title_index;
};

typedef struct {
    int pid;
    char lang[8];
} MBPidLang;

typedef struct {
    double start_time; // Playlist timeline start (seconds)
    double in_time;    // Clip MPEG-TS start PTS (seconds)
    double out_time;   // Clip MPEG-TS end PTS (seconds)
} MBClipTiming;

typedef struct {
    uint8_t *data;
    size_t pos;
    size_t len;
    double start_time;
    bool eof;
} BDReadSlot;

struct MBMediaSession {
    bool is_bluray;
    BLURAY *bd;
    AVIOContext *bd_avio;

    // Async double-buffered sequential read-ahead for stutter-free optical Blu-ray playback
    BDReadSlot bd_active;
    BDReadSlot bd_prefetch;
    pthread_t bd_prefetch_tid;
    bool bd_prefetch_started;
    pthread_mutex_t bd_buf_mutex;
    pthread_cond_t bd_buf_filled_cond;
    pthread_cond_t bd_buf_needed_cond;
    bool bd_prefetch_ready;
    bool bd_prefetch_in_io;
    bool bd_prefetch_paused;
    bool bd_prefetch_stop;

    int bd_title_index;
    double bd_title_duration;
    MBPidLang *bd_pid_langs;
    int bd_pid_lang_count;
    MBClipTiming *bd_clips;
    int bd_clip_count;

    // HDMV Interactive Blu-ray Menu Navigation Mode
    bool is_menu_mode;
    pthread_mutex_t nav_mutex;
    bool nav_mutex_init;
    atomic_bool nav_stop_requested;
    atomic_bool nav_menu_visible;
    atomic_bool nav_popup_available;
    atomic_bool nav_playlist_changed;
    atomic_bool nav_need_demux_reset;
    atomic_int  nav_current_playlist;
    atomic_int  nav_requested_audio_num; // 1-based BD audio stream
    atomic_int  nav_requested_pg_num;    // 1-based BD PG stream
    atomic_int_least64_t nav_last_pts_90k;
    atomic_int_least64_t nav_tell_time_90k;
    int nav_audio_pids[32];
    int nav_audio_pid_count;
    int nav_pg_pids[32];
    int nav_pg_pid_count;

    // HDMV Interactive Graphics (IG) Overlay Plane (RGBA8888)
    pthread_mutex_t ig_mutex;
    bool ig_mutex_init;
    uint8_t *ig_canvas;
    int ig_width;
    int ig_height;
    uint8_t *ig_snapshot;
    int ig_snap_width;
    int ig_snap_height;
    bool ig_visible;
    bool ig_dirty;

    AVFormatContext *fmt_ctx;

    int video_stream_idx;
    int audio_stream_idx;
    int subtitle_stream_idx;

    AVCodecContext *video_dec;
    AVCodecContext *audio_dec;
    AVCodecContext *subtitle_dec;

    AVBufferRef *hw_device_ctx;
    bool hw_decode_enabled;
    enum AVPixelFormat hw_pix_fmt;

    struct SwsContext *sws_ctx;
    int sws_src_w;
    int sws_src_h;
    enum AVPixelFormat sws_src_fmt;

    struct SwrContext *swr_ctx;
    int swr_in_rate;
    enum AVSampleFormat swr_in_fmt;
    AVChannelLayout swr_in_ch_layout;

    AVPacket *pkt;
    AVFrame *frame;

    // Track whether decoders still have pending frames to drain
    bool pending_video_drain;
    bool pending_audio_drain;
    bool has_deferred_pkt;
    double first_pts;
    bool has_first_pts;
};

// MARK: - Utility Helpers

static void set_error(char *buf, size_t len, const char *msg) {
    if (!buf || len == 0) return;
    snprintf(buf, len, "%s", msg ? msg : "Unknown error");
}

static void set_av_error(char *buf, size_t len, const char *prefix, int errnum) {
    if (!buf || len == 0) return;
    char av_err[AV_ERROR_MAX_STRING_SIZE] = {0};
    av_strerror(errnum, av_err, sizeof(av_err));
    snprintf(buf, len, "%s: %s", prefix, av_err);
}

static double pts_to_seconds(int64_t pts, AVRational time_base) {
    if (pts == AV_NOPTS_VALUE) return -1.0;
    return (double)pts * av_q2d(time_base);
}

static enum AVPixelFormat get_vt_hw_format(AVCodecContext *ctx, const enum AVPixelFormat *pix_fmts) {
    for (const enum AVPixelFormat *p = pix_fmts; *p != AV_PIX_FMT_NONE; p++) {
        if (*p == AV_PIX_FMT_VIDEOTOOLBOX) {
            return *p;
        }
    }
    // Fallback to first available software pixel format
    return pix_fmts[0];
}

// MARK: - Blu-ray Async Double-Buffered Prefetch Thread & Custom AVIO Callbacks

static void *bd_prefetch_thread_main(void *arg) {
    MBMediaSession *s = (MBMediaSession *)arg;

    while (true) {
        pthread_mutex_lock(&s->bd_buf_mutex);
        while (!s->bd_prefetch_stop && (s->bd_prefetch_ready || s->bd_prefetch_paused)) {
            pthread_cond_wait(&s->bd_buf_needed_cond, &s->bd_buf_mutex);
        }
        if (s->bd_prefetch_stop) {
            pthread_mutex_unlock(&s->bd_buf_mutex);
            break;
        }
        s->bd_prefetch_in_io = true;
        uint8_t *dst = s->bd_prefetch.data;
        pthread_mutex_unlock(&s->bd_buf_mutex);

        // Refill 4.18MB sequentially in background with optical drive priority
        atomic_fetch_add(&g_bd_playback_priority, 1);
        pthread_mutex_lock(&g_bd_io_mutex);

        double start_t = (double)bd_tell_time(s->bd) / 90000.0;
        size_t total = 0;
        const int chunk = BD_IO_BUFFER_SIZE;
        while (total + (size_t)chunk <= BD_SLOT_SIZE) {
            // Abort burst immediately if close/seek requested
            pthread_mutex_lock(&s->bd_buf_mutex);
            bool abort_now = s->bd_prefetch_stop || s->bd_prefetch_paused;
            pthread_mutex_unlock(&s->bd_buf_mutex);
            if (abort_now) break;

            int n = bd_read(s->bd, dst + total, chunk);
            if (n <= 0) break;
            total += (size_t)n;
        }

        pthread_mutex_unlock(&g_bd_io_mutex);
        if (atomic_fetch_sub(&g_bd_playback_priority, 1) == 1) {
            pthread_mutex_lock(&g_bd_io_mutex);
            pthread_cond_broadcast(&g_bd_io_cond);
            pthread_mutex_unlock(&g_bd_io_mutex);
        }

        pthread_mutex_lock(&s->bd_buf_mutex);
        s->bd_prefetch_in_io = false;
        if (!s->bd_prefetch_stop && !s->bd_prefetch_paused) {
            s->bd_prefetch.pos = 0;
            s->bd_prefetch.len = total;
            s->bd_prefetch.start_time = start_t;
            s->bd_prefetch.eof = (total == 0);
            s->bd_prefetch_ready = true;
        }
        pthread_cond_broadcast(&s->bd_buf_filled_cond);
        pthread_mutex_unlock(&s->bd_buf_mutex);
    }

    return NULL;
}

static void bd_prefetch_pause_and_drain(MBMediaSession *s) {
    if (!s->bd_prefetch_started) return;
    pthread_mutex_lock(&s->bd_buf_mutex);
    s->bd_prefetch_paused = true;
    pthread_cond_broadcast(&s->bd_buf_needed_cond);
    while (s->bd_prefetch_in_io) {
        pthread_cond_wait(&s->bd_buf_filled_cond, &s->bd_buf_mutex);
    }
    s->bd_active.pos = 0;
    s->bd_active.len = 0;
    s->bd_active.eof = false;
    s->bd_prefetch.pos = 0;
    s->bd_prefetch.len = 0;
    s->bd_prefetch.eof = false;
    s->bd_prefetch_ready = false;
    pthread_mutex_unlock(&s->bd_buf_mutex);
}

static void bd_prefetch_resume(MBMediaSession *s) {
    if (!s->bd_prefetch_started) return;
    pthread_mutex_lock(&s->bd_buf_mutex);
    s->bd_prefetch_paused = false;
    pthread_cond_broadcast(&s->bd_buf_needed_cond);
    pthread_mutex_unlock(&s->bd_buf_mutex);
}

static int bd_playback_avio_read(void *opaque, uint8_t *buf, int buf_size) {
    MBMediaSession *s = (MBMediaSession *)opaque;
    if (!s || !s->bd) return AVERROR_EOF;

    if (s->bd_prefetch_started) {
        // Fast path: serve from active 4MB RAM slot with zero locks & zero I/O!
        if (s->bd_active.pos < s->bd_active.len) {
            size_t avail = s->bd_active.len - s->bd_active.pos;
            size_t to_copy = (size_t)buf_size < avail ? (size_t)buf_size : avail;
            memcpy(buf, s->bd_active.data + s->bd_active.pos, to_copy);
            s->bd_active.pos += to_copy;
            return (int)to_copy;
        }

        // Swap with pre-filled background slot (< 0.01ms when prefetch finished ahead of time!)
        pthread_mutex_lock(&s->bd_buf_mutex);
        while (!s->bd_prefetch_ready && !s->bd_prefetch_stop) {
            pthread_cond_wait(&s->bd_buf_filled_cond, &s->bd_buf_mutex);
        }
        if (s->bd_prefetch_stop) {
            pthread_mutex_unlock(&s->bd_buf_mutex);
            return AVERROR_EOF;
        }
        BDReadSlot tmp = s->bd_active;
        s->bd_active = s->bd_prefetch;
        s->bd_prefetch = tmp;
        s->bd_prefetch.pos = 0;
        s->bd_prefetch.len = 0;
        s->bd_prefetch_ready = false;
        pthread_cond_signal(&s->bd_buf_needed_cond);
        pthread_mutex_unlock(&s->bd_buf_mutex);

        if (s->bd_active.eof || s->bd_active.len == 0) {
            return AVERROR_EOF;
        }
        size_t to_copy = (size_t)buf_size < s->bd_active.len ? (size_t)buf_size : s->bd_active.len;
        memcpy(buf, s->bd_active.data, to_copy);
        s->bd_active.pos = to_copy;
        return (int)to_copy;
    }

    int n = bd_read(s->bd, buf, buf_size);
    if (n <= 0) return AVERROR_EOF;
    return n;
}

static int64_t bd_playback_avio_seek(void *opaque, int64_t offset, int whence) {
    MBMediaSession *s = (MBMediaSession *)opaque;
    if (!s || !s->bd) return AVERROR(EINVAL);

    uint64_t size = bd_get_title_size(s->bd);
    if (whence == AVSEEK_SIZE) {
        return (int64_t)size;
    }

    bd_prefetch_pause_and_drain(s);

    int64_t current_logical = (int64_t)bd_tell(s->bd);
    int64_t target = 0;
    int base_whence = whence & ~AVSEEK_FORCE;
    if (base_whence == SEEK_SET) {
        target = offset;
    } else if (base_whence == SEEK_CUR) {
        target = current_logical + offset;
    } else if (base_whence == SEEK_END) {
        target = (int64_t)size + offset;
    } else {
        bd_prefetch_resume(s);
        return AVERROR(EINVAL);
    }

    if (target < 0) target = 0;
    if (size > 0 && (uint64_t)target > size) target = (int64_t)size;

    atomic_fetch_add(&g_bd_playback_priority, 1);
    pthread_mutex_lock(&g_bd_io_mutex);
    int64_t res = bd_seek(s->bd, (uint64_t)target);
    pthread_mutex_unlock(&g_bd_io_mutex);
    if (atomic_fetch_sub(&g_bd_playback_priority, 1) == 1) {
        pthread_mutex_lock(&g_bd_io_mutex);
        pthread_cond_broadcast(&g_bd_io_cond);
        pthread_mutex_unlock(&g_bd_io_mutex);
    }

    bd_prefetch_resume(s);
    return res;
}

static int bd_extract_avio_read(void *opaque, uint8_t *buf, int buf_size) {
    BLURAY *bd = (BLURAY *)opaque;
    if (!bd) return AVERROR_EOF;

    pthread_mutex_lock(&g_bd_io_mutex);
    // Immediately yield optical drive whenever live playback is refilling its buffer or seeking
    while (atomic_load(&g_bd_playback_priority) > 0) {
        pthread_cond_wait(&g_bd_io_cond, &g_bd_io_mutex);
    }
    int n = bd_read(bd, buf, buf_size);
    pthread_mutex_unlock(&g_bd_io_mutex);

    if (n <= 0) return AVERROR_EOF;
    return n;
}

static int64_t bd_extract_avio_seek(void *opaque, int64_t offset, int whence) {
    BLURAY *bd = (BLURAY *)opaque;
    if (!bd) return AVERROR(EINVAL);

    uint64_t size = bd_get_title_size(bd);
    if (whence == AVSEEK_SIZE) {
        return (int64_t)size;
    }

    int64_t target = 0;
    int base_whence = whence & ~AVSEEK_FORCE;
    if (base_whence == SEEK_SET) {
        target = offset;
    } else if (base_whence == SEEK_CUR) {
        target = (int64_t)bd_tell(bd) + offset;
    } else if (base_whence == SEEK_END) {
        target = (int64_t)size + offset;
    } else {
        return AVERROR(EINVAL);
    }

    if (target < 0) target = 0;
    if (size > 0 && (uint64_t)target > size) target = (int64_t)size;

    pthread_mutex_lock(&g_bd_io_mutex);
    while (atomic_load(&g_bd_playback_priority) > 0) {
        pthread_cond_wait(&g_bd_io_cond, &g_bd_io_mutex);
    }
    int64_t res = bd_seek(bd, (uint64_t)target);
    pthread_mutex_unlock(&g_bd_io_mutex);
    return res;
}

// MARK: - Blu-ray Disc Inspection

MBBlurayContext *mb_bluray_open(const char *path,
                                const char *keyfile_path,
                                char *error_buf,
                                size_t error_buf_len) {
    if (!path || path[0] == '\0') {
        set_error(error_buf, error_buf_len, "Invalid Blu-ray path.");
        return NULL;
    }

    BLURAY *bd = bd_open(path, (keyfile_path && keyfile_path[0] != '\0') ? keyfile_path : NULL);
    if (!bd) {
        set_error(error_buf, error_buf_len, "Failed to open Blu-ray disc/folder/ISO.");
        return NULL;
    }

    const BLURAY_DISC_INFO *info = bd_get_disc_info(bd);
    if (!info || !info->bluray_detected) {
        bd_close(bd);
        set_error(error_buf, error_buf_len, "No valid Blu-ray (BDMV) structure detected at this path.");
        return NULL;
    }

    MBBlurayContext *ctx = (MBBlurayContext *)calloc(1, sizeof(MBBlurayContext));
    if (!ctx) {
        bd_close(bd);
        set_error(error_buf, error_buf_len, "Out of memory.");
        return NULL;
    }

    ctx->bd = bd;
    // Enumerate relevant titles (minimum 10 seconds to filter dummy clips; fallback to all if 0)
    uint32_t count = bd_get_titles(bd, TITLES_RELEVANT, 10);
    if (count == 0) {
        count = bd_get_titles(bd, TITLES_ALL, 0);
    }
    ctx->title_count = (int)count;
    ctx->main_title_index = bd_get_main_title(bd);
    if (ctx->main_title_index < 0 || ctx->main_title_index >= ctx->title_count) {
        ctx->main_title_index = 0;
    }

    return ctx;
}

void mb_bluray_close(MBBlurayContext *bd) {
    if (!bd) return;
    if (bd->bd) {
        bd_close(bd->bd);
    }
    free(bd);
}

bool mb_bluray_get_disc_info(MBBlurayContext *bd, MBDiscInfo *out_info) {
    if (!bd || !bd->bd || !out_info) return false;
    memset(out_info, 0, sizeof(*out_info));

    const BLURAY_DISC_INFO *info = bd_get_disc_info(bd->bd);
    if (!info) return false;

    out_info->bluray_detected = info->bluray_detected != 0;
    out_info->aacs_detected = info->aacs_detected != 0;
    out_info->aacs_handled = info->aacs_handled != 0;
    out_info->aacs_error_code = info->aacs_error_code;
    out_info->bdplus_detected = info->bdplus_detected != 0;
    out_info->bdplus_handled = info->bdplus_handled != 0;
    out_info->top_menu_supported = info->top_menu_supported != 0;
    out_info->bdj_detected = info->bdj_detected != 0;
    out_info->title_count = bd->title_count;
    out_info->main_title_index = bd->main_title_index;

    const struct meta_dl *meta = bd_get_meta(bd->bd);
    if (meta && meta->di_name && meta->di_name[0] != '\0') {
        snprintf(out_info->disc_name, sizeof(out_info->disc_name), "%s", meta->di_name);
    } else if (info->disc_name && info->disc_name[0] != '\0') {
        snprintf(out_info->disc_name, sizeof(out_info->disc_name), "%s", info->disc_name);
    } else if (info->udf_volume_id && info->udf_volume_id[0] != '\0') {
        snprintf(out_info->disc_name, sizeof(out_info->disc_name), "%s", info->udf_volume_id);
    }

    if (info->udf_volume_id && info->udf_volume_id[0] != '\0') {
        snprintf(out_info->volume_id, sizeof(out_info->volume_id), "%s", info->udf_volume_id);
    }

    return true;
}

int mb_bluray_get_title_count(MBBlurayContext *bd) {
    return bd ? bd->title_count : 0;
}

bool mb_bluray_get_title_info(MBBlurayContext *bd, int title_index, MBTitleInfo *out_info) {
    if (!bd || !bd->bd || !out_info || title_index < 0 || title_index >= bd->title_count) {
        return false;
    }
    memset(out_info, 0, sizeof(*out_info));

    BLURAY_TITLE_INFO *ti = bd_get_title_info(bd->bd, (uint32_t)title_index, 0);
    if (!ti) return false;

    out_info->index = title_index;
    out_info->playlist = ti->playlist;
    out_info->duration_seconds = (double)ti->duration / 90000.0;
    out_info->chapter_count = (int)ti->chapter_count;
    out_info->clip_count = (int)ti->clip_count;

    if (ti->clip_count > 0 && ti->clips) {
        BLURAY_CLIP_INFO *clip = &ti->clips[0];
        out_info->audio_stream_count = (int)clip->audio_stream_count;
        out_info->pg_stream_count = (int)clip->pg_stream_count;

        if (clip->audio_stream_count > 0 && clip->audio_streams) {
            memcpy(out_info->primary_audio_lang, clip->audio_streams[0].lang, 3);
            out_info->primary_audio_lang[3] = '\0';

            size_t apos = 0;
            for (int i = 0; i < clip->audio_stream_count && apos + 5 < sizeof(out_info->audio_langs); i++) {
                char lang[4] = {0};
                memcpy(lang, clip->audio_streams[i].lang, 3);
                if (lang[0] == '\0') strcpy(lang, "und");
                if (i > 0) out_info->audio_langs[apos++] = ',';
                int w = snprintf(out_info->audio_langs + apos, sizeof(out_info->audio_langs) - apos, "%s", lang);
                if (w > 0) apos += (size_t)w;
            }
        }

        size_t pos = 0;
        for (int i = 0; i < clip->pg_stream_count && pos + 5 < sizeof(out_info->subtitle_langs); i++) {
            char lang[4] = {0};
            memcpy(lang, clip->pg_streams[i].lang, 3);
            if (lang[0] == '\0') strcpy(lang, "und");
            if (i > 0) {
                out_info->subtitle_langs[pos++] = ',';
            }
            int written = snprintf(out_info->subtitle_langs + pos,
                                   sizeof(out_info->subtitle_langs) - pos,
                                   "%s", lang);
            if (written > 0) pos += (size_t)written;
        }
    }

    bd_free_title_info(ti);
    return true;
}

int mb_bluray_get_chapters(MBBlurayContext *bd,
                           int title_index,
                           MBChapterInfo *out_chapters,
                           int max_chapters) {
    if (!bd || !bd->bd || !out_chapters || max_chapters <= 0) return 0;
    BLURAY_TITLE_INFO *ti = bd_get_title_info(bd->bd, (uint32_t)title_index, 0);
    if (!ti) return 0;

    int count = (int)ti->chapter_count;
    if (count > max_chapters) count = max_chapters;

    for (int i = 0; i < count; i++) {
        out_chapters[i].index = i;
        out_chapters[i].start_seconds = (double)ti->chapters[i].start / 90000.0;
        out_chapters[i].duration_seconds = (double)ti->chapters[i].duration / 90000.0;
    }

    bd_free_title_info(ti);
    return count;
}

// MARK: - Decoder Setup Helpers

static bool open_video_decoder(MBMediaSession *s, int stream_idx, char *error_buf, size_t error_buf_len) {
    if (s->video_dec) {
        avcodec_free_context(&s->video_dec);
    }
    if (s->hw_device_ctx) {
        av_buffer_unref(&s->hw_device_ctx);
    }

    if (stream_idx < 0 || stream_idx >= (int)s->fmt_ctx->nb_streams) {
        s->video_stream_idx = -1;
        return false;
    }

    AVStream *st = s->fmt_ctx->streams[stream_idx];
    const AVCodec *codec = avcodec_find_decoder(st->codecpar->codec_id);
    if (!codec) {
        set_error(error_buf, error_buf_len, "Unsupported video codec.");
        return false;
    }

    AVCodecContext *dec = avcodec_alloc_context3(codec);
    if (!dec) {
        set_error(error_buf, error_buf_len, "Failed to allocate video decoder context.");
        return false;
    }

    int ret = avcodec_parameters_to_context(dec, st->codecpar);
    if (ret < 0) {
        avcodec_free_context(&dec);
        set_av_error(error_buf, error_buf_len, "Failed to copy video codec parameters", ret);
        return false;
    }

    // Try VideoToolbox hardware acceleration if enabled and supported by codec
    if (s->hw_decode_enabled) {
        bool supports_vt = false;
        for (int i = 0;; i++) {
            const AVCodecHWConfig *cfg = avcodec_get_hw_config(codec, i);
            if (!cfg) break;
            if ((cfg->methods & AV_CODEC_HW_CONFIG_METHOD_HW_DEVICE_CTX) &&
                cfg->device_type == AV_HWDEVICE_TYPE_VIDEOTOOLBOX) {
                supports_vt = true;
                break;
            }
        }
        if (supports_vt) {
            if (av_hwdevice_ctx_create(&s->hw_device_ctx, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, NULL, NULL, 0) >= 0) {
                dec->hw_device_ctx = av_buffer_ref(s->hw_device_ctx);
                dec->get_format = get_vt_hw_format;
                s->hw_pix_fmt = AV_PIX_FMT_VIDEOTOOLBOX;
            }
        }
    }

    dec->thread_count = 0; // auto threads for software fallback
    ret = avcodec_open2(dec, codec, NULL);
    if (ret < 0 && s->hw_device_ctx) {
        // Retry pure software decode if VideoToolbox open fails
        avcodec_free_context(&dec);
        av_buffer_unref(&s->hw_device_ctx);
        dec = avcodec_alloc_context3(codec);
        avcodec_parameters_to_context(dec, st->codecpar);
        dec->thread_count = 0;
        ret = avcodec_open2(dec, codec, NULL);
    }

    if (ret < 0) {
        avcodec_free_context(&dec);
        set_av_error(error_buf, error_buf_len, "Failed to open video decoder", ret);
        return false;
    }

    s->video_dec = dec;
    s->video_stream_idx = stream_idx;
    return true;
}

static bool open_audio_decoder(MBMediaSession *s, int stream_idx) {
    if (s->audio_dec) {
        avcodec_free_context(&s->audio_dec);
    }
    if (s->swr_ctx) {
        swr_free(&s->swr_ctx);
    }
    av_channel_layout_uninit(&s->swr_in_ch_layout);

    if (stream_idx < 0 || stream_idx >= (int)s->fmt_ctx->nb_streams) {
        s->audio_stream_idx = -1;
        return false;
    }

    AVStream *st = s->fmt_ctx->streams[stream_idx];
    if (st->codecpar->codec_type != AVMEDIA_TYPE_AUDIO) {
        return false;
    }

    const AVCodec *codec = avcodec_find_decoder(st->codecpar->codec_id);
    if (!codec) return false;

    AVCodecContext *dec = avcodec_alloc_context3(codec);
    if (!dec) return false;

    if (avcodec_parameters_to_context(dec, st->codecpar) < 0) {
        avcodec_free_context(&dec);
        return false;
    }

    if (avcodec_open2(dec, codec, NULL) < 0) {
        avcodec_free_context(&dec);
        return false;
    }

    s->audio_dec = dec;
    s->audio_stream_idx = stream_idx;
    s->pending_audio_drain = false;
    return true;
}

static bool open_subtitle_decoder(MBMediaSession *s, int stream_idx) {
    if (s->subtitle_dec) {
        avcodec_free_context(&s->subtitle_dec);
    }

    if (stream_idx < 0) {
        s->subtitle_stream_idx = -1;
        return true;
    }

    if (stream_idx >= (int)s->fmt_ctx->nb_streams) {
        return false;
    }

    AVStream *st = s->fmt_ctx->streams[stream_idx];
    if (st->codecpar->codec_type != AVMEDIA_TYPE_SUBTITLE) {
        return false;
    }

    const AVCodec *codec = avcodec_find_decoder(st->codecpar->codec_id);
    if (!codec) return false;

    AVCodecContext *dec = avcodec_alloc_context3(codec);
    if (!dec) return false;

    if (avcodec_parameters_to_context(dec, st->codecpar) < 0) {
        avcodec_free_context(&dec);
        return false;
    }

    if (avcodec_open2(dec, codec, NULL) < 0) {
        avcodec_free_context(&dec);
        return false;
    }

    s->subtitle_dec = dec;
    s->subtitle_stream_idx = stream_idx;
    return true;
}

static const char *lookup_bd_lang_for_pid(MBMediaSession *s, int pid) {
    if (!s || !s->bd_pid_langs || pid <= 0) return NULL;
    for (int i = 0; i < s->bd_pid_lang_count; i++) {
        if (s->bd_pid_langs[i].pid == pid && s->bd_pid_langs[i].lang[0] != '\0') {
            return s->bd_pid_langs[i].lang;
        }
    }
    return NULL;
}

static void populate_bd_pid_langs(MBMediaSession *s, BLURAY_TITLE_INFO *ti) {
    if (!s || !ti || ti->clip_count == 0 || !ti->clips) return;
    if (s->bd_pid_langs) {
        free(s->bd_pid_langs);
        s->bd_pid_langs = NULL;
        s->bd_pid_lang_count = 0;
    }
    if (s->bd_clips) {
        free(s->bd_clips);
        s->bd_clips = NULL;
        s->bd_clip_count = 0;
    }
    s->nav_audio_pid_count = 0;
    s->nav_pg_pid_count = 0;

    // Store exact 90kHz clip timing table for millisecond-accurate PTS normalization
    // across single-clip titles, multi-clip playlists, seeks, and HDMV interactive menus.
    s->bd_clips = (MBClipTiming *)calloc((size_t)ti->clip_count, sizeof(MBClipTiming));
    if (s->bd_clips) {
        for (uint32_t c = 0; c < ti->clip_count; c++) {
            s->bd_clips[c].start_time = (double)ti->clips[c].start_time / 90000.0;
            s->bd_clips[c].in_time    = (double)ti->clips[c].in_time / 90000.0;
            s->bd_clips[c].out_time   = (double)ti->clips[c].out_time / 90000.0;
        }
        s->bd_clip_count = (int)ti->clip_count;
    }

    BLURAY_CLIP_INFO *clip = &ti->clips[0];
    int total = clip->audio_stream_count + clip->pg_stream_count;
    if (total <= 0) return;

    s->bd_pid_langs = (MBPidLang *)calloc((size_t)total, sizeof(MBPidLang));
    if (!s->bd_pid_langs) return;

    int idx = 0;
    for (int i = 0; i < clip->audio_stream_count; i++) {
        s->bd_pid_langs[idx].pid = clip->audio_streams[i].pid;
        memcpy(s->bd_pid_langs[idx].lang, clip->audio_streams[i].lang, 3);
        s->bd_pid_langs[idx].lang[3] = '\0';
        if (i < 32) {
            s->nav_audio_pids[s->nav_audio_pid_count++] = clip->audio_streams[i].pid;
        }
        idx++;
    }
    for (int i = 0; i < clip->pg_stream_count; i++) {
        s->bd_pid_langs[idx].pid = clip->pg_streams[i].pid;
        memcpy(s->bd_pid_langs[idx].lang, clip->pg_streams[i].lang, 3);
        s->bd_pid_langs[idx].lang[3] = '\0';
        if (i < 32) {
            s->nav_pg_pids[s->nav_pg_pid_count++] = clip->pg_streams[i].pid;
        }
        idx++;
    }
    s->bd_pid_lang_count = idx;
}

static bool init_session_streams(MBMediaSession *s, char *error_buf, size_t error_buf_len) {
    s->video_stream_idx = -1;
    s->audio_stream_idx = -1;
    s->subtitle_stream_idx = -1;

    int best_video = av_find_best_stream(s->fmt_ctx, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    if (best_video < 0) {
        set_error(error_buf, error_buf_len, "No video stream found in media.");
        return false;
    }

    if (!open_video_decoder(s, best_video, error_buf, error_buf_len)) {
        return false;
    }

    int best_audio = av_find_best_stream(s->fmt_ctx, AVMEDIA_TYPE_AUDIO, -1, best_video, NULL, 0);
    if (best_audio >= 0) {
        open_audio_decoder(s, best_audio);
    }

    // Prefer Korean subtitle stream if present, otherwise first English, otherwise first subtitle
    int first_sub = -1;
    int eng_sub = -1;
    int kor_sub = -1;

    for (unsigned int i = 0; i < s->fmt_ctx->nb_streams; i++) {
        AVStream *st = s->fmt_ctx->streams[i];
        if (st->codecpar->codec_type != AVMEDIA_TYPE_SUBTITLE) continue;
        if (first_sub < 0) first_sub = (int)i;

        const char *lang = NULL;
        AVDictionaryEntry *tag = av_dict_get(st->metadata, "language", NULL, 0);
        if (tag && tag->value) lang = tag->value;
        if ((!lang || strcmp(lang, "und") == 0) && s->is_bluray) {
            lang = lookup_bd_lang_for_pid(s, st->id);
        }
        if (lang) {
            if (kor_sub < 0 && (strncasecmp(lang, "kor", 3) == 0 || strncasecmp(lang, "ko", 2) == 0)) {
                kor_sub = (int)i;
            } else if (eng_sub < 0 && (strncasecmp(lang, "eng", 3) == 0 || strncasecmp(lang, "en", 2) == 0)) {
                eng_sub = (int)i;
            }
        }
    }

    int chosen_sub = (kor_sub >= 0) ? kor_sub : (eng_sub >= 0 ? eng_sub : first_sub);
    if (chosen_sub >= 0) {
        open_subtitle_decoder(s, chosen_sub);
    }

    s->pkt = av_packet_alloc();
    s->frame = av_frame_alloc();
    return s->pkt != NULL && s->frame != NULL;
}

// MARK: - Open Session (File & Blu-ray)

MBMediaSession *mb_session_open_file(const char *path,
                                     bool enable_hw_decode,
                                     char *error_buf,
                                     size_t error_buf_len) {
    if (!path || path[0] == '\0') {
        set_error(error_buf, error_buf_len, "Invalid file path.");
        return NULL;
    }

    MBMediaSession *s = (MBMediaSession *)calloc(1, sizeof(MBMediaSession));
    if (!s) {
        set_error(error_buf, error_buf_len, "Out of memory.");
        return NULL;
    }
    s->hw_decode_enabled = enable_hw_decode;

    int ret = avformat_open_input(&s->fmt_ctx, path, NULL, NULL);
    if (ret < 0) {
        set_av_error(error_buf, error_buf_len, "Failed to open media file", ret);
        mb_session_close(s);
        return NULL;
    }

    ret = avformat_find_stream_info(s->fmt_ctx, NULL);
    if (ret < 0) {
        set_av_error(error_buf, error_buf_len, "Failed to inspect media streams", ret);
        mb_session_close(s);
        return NULL;
    }

    if (!init_session_streams(s, error_buf, error_buf_len)) {
        mb_session_close(s);
        return NULL;
    }

    return s;
}

MBMediaSession *mb_session_open_bluray_title(const char *path,
                                             const char *keyfile_path,
                                             int title_index,
                                             bool enable_hw_decode,
                                             char *error_buf,
                                             size_t error_buf_len) {
    if (!path || path[0] == '\0') {
        set_error(error_buf, error_buf_len, "Invalid Blu-ray path.");
        return NULL;
    }

    BLURAY *bd = bd_open(path, (keyfile_path && keyfile_path[0] != '\0') ? keyfile_path : NULL);
    if (!bd) {
        set_error(error_buf, error_buf_len, "Failed to open Blu-ray disc.");
        return NULL;
    }

    const BLURAY_DISC_INFO *dinfo = bd_get_disc_info(bd);
    if (!dinfo || !dinfo->bluray_detected) {
        bd_close(bd);
        set_error(error_buf, error_buf_len, "Path is not a valid Blu-ray disc/BDMV/ISO.");
        return NULL;
    }

    if (dinfo->aacs_detected && !dinfo->aacs_handled) {
        bd_close(bd);
        set_error(error_buf, error_buf_len,
                  "This Blu-ray disc is AACS-encrypted. Please install KEYDB.cfg in ~/.config/aacs/KEYDB.cfg.");
        return NULL;
    }

    uint32_t count = bd_get_titles(bd, TITLES_RELEVANT, 10);
    if (count == 0) {
        count = bd_get_titles(bd, TITLES_ALL, 0);
    }
    if (count == 0) {
        bd_close(bd);
        set_error(error_buf, error_buf_len, "No playable titles found on Blu-ray disc.");
        return NULL;
    }

    if (title_index < 0 || title_index >= (int)count) {
        title_index = bd_get_main_title(bd);
        if (title_index < 0 || title_index >= (int)count) title_index = 0;
    }

    if (!bd_select_title(bd, (uint32_t)title_index)) {
        bd_close(bd);
        set_error(error_buf, error_buf_len, "Failed to select Blu-ray title.");
        return NULL;
    }

    MBMediaSession *s = (MBMediaSession *)calloc(1, sizeof(MBMediaSession));
    if (!s) {
        bd_close(bd);
        set_error(error_buf, error_buf_len, "Out of memory.");
        return NULL;
    }

    s->is_bluray = true;
    s->bd = bd;
    s->bd_title_index = title_index;
    s->hw_decode_enabled = enable_hw_decode;

    BLURAY_TITLE_INFO *ti = bd_get_title_info(bd, (uint32_t)title_index, 0);
    if (ti) {
        s->bd_title_duration = (double)ti->duration / 90000.0;
        if (ti->clip_count > 0 && ti->clips) {
            s->first_pts = (double)ti->clips[0].in_time / 90000.0;
            s->has_first_pts = true;
        }
        populate_bd_pid_langs(s, ti);
        bd_free_title_info(ti);
    }

    s->bd_active.data = (uint8_t *)malloc(BD_SLOT_SIZE);
    s->bd_prefetch.data = (uint8_t *)malloc(BD_SLOT_SIZE);
    if (s->bd_active.data && s->bd_prefetch.data) {
        pthread_mutex_init(&s->bd_buf_mutex, NULL);
        pthread_cond_init(&s->bd_buf_filled_cond, NULL);
        pthread_cond_init(&s->bd_buf_needed_cond, NULL);
        if (pthread_create(&s->bd_prefetch_tid, NULL, bd_prefetch_thread_main, s) == 0) {
            s->bd_prefetch_started = true;
        }
    }

    uint8_t *io_buf = (uint8_t *)av_malloc(BD_IO_BUFFER_SIZE);
    if (!io_buf) {
        set_error(error_buf, error_buf_len, "Failed to allocate AVIO buffer.");
        mb_session_close(s);
        return NULL;
    }

    s->bd_avio = avio_alloc_context(io_buf, BD_IO_BUFFER_SIZE, 0, s, bd_playback_avio_read, NULL, bd_playback_avio_seek);
    if (!s->bd_avio) {
        av_free(io_buf);
        set_error(error_buf, error_buf_len, "Failed to create Blu-ray AVIO context.");
        mb_session_close(s);
        return NULL;
    }

    s->fmt_ctx = avformat_alloc_context();
    if (!s->fmt_ctx) {
        set_error(error_buf, error_buf_len, "Failed to allocate AVFormatContext.");
        mb_session_close(s);
        return NULL;
    }
    s->fmt_ctx->pb = s->bd_avio;
    s->fmt_ctx->flags |= AVFMT_FLAG_CUSTOM_IO;

    const AVInputFormat *mpegts_fmt = av_find_input_format("mpegts");
    AVDictionary *opts = NULL;
    av_dict_set(&opts, "probesize", "5000000", 0);
    av_dict_set(&opts, "analyzeduration", "5000000", 0);

    int ret = avformat_open_input(&s->fmt_ctx, NULL, mpegts_fmt, &opts);
    av_dict_free(&opts);
    if (ret < 0) {
        set_av_error(error_buf, error_buf_len, "Failed to demux Blu-ray MPEG-TS stream", ret);
        mb_session_close(s);
        return NULL;
    }

    ret = avformat_find_stream_info(s->fmt_ctx, NULL);
    if (ret < 0) {
        set_av_error(error_buf, error_buf_len, "Failed to analyze Blu-ray streams", ret);
        mb_session_close(s);
        return NULL;
    }

    if (!init_session_streams(s, error_buf, error_buf_len)) {
        mb_session_close(s);
        return NULL;
    }

    return s;
}

void mb_session_close(MBMediaSession *s) {
    if (!s) return;

    atomic_store(&s->nav_stop_requested, true);

    if (s->pkt) av_packet_free(&s->pkt);
    if (s->frame) av_frame_free(&s->frame);
    if (s->sws_ctx) sws_freeContext(s->sws_ctx);
    if (s->swr_ctx) swr_free(&s->swr_ctx);
    av_channel_layout_uninit(&s->swr_in_ch_layout);

    if (s->video_dec) avcodec_free_context(&s->video_dec);
    if (s->audio_dec) avcodec_free_context(&s->audio_dec);
    if (s->subtitle_dec) avcodec_free_context(&s->subtitle_dec);
    if (s->hw_device_ctx) av_buffer_unref(&s->hw_device_ctx);

    if (s->fmt_ctx) {
        avformat_close_input(&s->fmt_ctx);
    }
    if (s->bd_avio) {
        av_freep(&s->bd_avio->buffer);
        avio_context_free(&s->bd_avio);
    }
    if (s->bd_prefetch_started) {
        pthread_mutex_lock(&s->bd_buf_mutex);
        s->bd_prefetch_stop = true;
        pthread_cond_broadcast(&s->bd_buf_needed_cond);
        pthread_cond_broadcast(&s->bd_buf_filled_cond);
        pthread_mutex_unlock(&s->bd_buf_mutex);
        pthread_join(s->bd_prefetch_tid, NULL);
        pthread_mutex_destroy(&s->bd_buf_mutex);
        pthread_cond_destroy(&s->bd_buf_filled_cond);
        pthread_cond_destroy(&s->bd_buf_needed_cond);
        s->bd_prefetch_started = false;
    }
    if (s->bd_active.data) {
        free(s->bd_active.data);
        s->bd_active.data = NULL;
    }
    if (s->bd_prefetch.data) {
        free(s->bd_prefetch.data);
        s->bd_prefetch.data = NULL;
    }
    if (s->bd) {
        if (s->is_menu_mode) {
            bd_register_overlay_proc(s->bd, NULL, NULL);
        }
        bd_close(s->bd);
    }
    if (s->nav_mutex_init) {
        pthread_mutex_destroy(&s->nav_mutex);
    }
    if (s->ig_mutex_init) {
        pthread_mutex_destroy(&s->ig_mutex);
    }
    if (s->ig_canvas) free(s->ig_canvas);
    if (s->ig_snapshot) free(s->ig_snapshot);
    if (s->bd_pid_langs) {
        free(s->bd_pid_langs);
    }
    if (s->bd_clips) {
        free(s->bd_clips);
    }

    free(s);
}

// MARK: - Session Properties & Track Selection

double mb_session_get_duration(MBMediaSession *s) {
    if (!s) return 0.0;
    if (s->is_bluray && s->bd_title_duration > 0.0) {
        return s->bd_title_duration;
    }
    if (s->fmt_ctx && s->fmt_ctx->duration != AV_NOPTS_VALUE && s->fmt_ctx->duration > 0) {
        return (double)s->fmt_ctx->duration / (double)AV_TIME_BASE;
    }
    return 0.0;
}

double mb_session_get_fps(MBMediaSession *s) {
    if (!s || !s->fmt_ctx || s->video_stream_idx < 0) return 24.0;
    AVStream *st = s->fmt_ctx->streams[s->video_stream_idx];
    AVRational r = av_guess_frame_rate(s->fmt_ctx, st, NULL);
    if (r.num > 0 && r.den > 0) {
        double fps = av_q2d(r);
        if (fps > 1.0 && fps < 240.0) return fps;
    }
    return 24.0;
}

int mb_session_get_video_width(MBMediaSession *s) {
    if (!s || !s->video_dec) return 0;
    return s->video_dec->width;
}

int mb_session_get_video_height(MBMediaSession *s) {
    if (!s || !s->video_dec) return 0;
    return s->video_dec->height;
}

int mb_session_get_stream_count(MBMediaSession *s) {
    if (!s || !s->fmt_ctx) return 0;
    int count = 0;
    for (unsigned int i = 0; i < s->fmt_ctx->nb_streams; i++) {
        enum AVMediaType t = s->fmt_ctx->streams[i]->codecpar->codec_type;
        if (t == AVMEDIA_TYPE_VIDEO || t == AVMEDIA_TYPE_AUDIO || t == AVMEDIA_TYPE_SUBTITLE) {
            count++;
        }
    }
    return count;
}

static bool is_bitmap_subtitle_codec(enum AVCodecID id) {
    return id == AV_CODEC_ID_HDMV_PGS_SUBTITLE ||
           id == AV_CODEC_ID_DVD_SUBTITLE ||
           id == AV_CODEC_ID_DVB_SUBTITLE ||
           id == AV_CODEC_ID_XSUB;
}

bool mb_session_get_stream_info(MBMediaSession *s, int list_index, MBStreamInfo *out_info) {
    if (!s || !s->fmt_ctx || !out_info || list_index < 0) return false;
    memset(out_info, 0, sizeof(*out_info));

    int cur = 0;
    for (unsigned int i = 0; i < s->fmt_ctx->nb_streams; i++) {
        AVStream *st = s->fmt_ctx->streams[i];
        enum AVMediaType t = st->codecpar->codec_type;
        if (t != AVMEDIA_TYPE_VIDEO && t != AVMEDIA_TYPE_AUDIO && t != AVMEDIA_TYPE_SUBTITLE) {
            continue;
        }
        if (cur == list_index) {
            out_info->stream_index = (int)i;
            out_info->pid = st->id;

            if (t == AVMEDIA_TYPE_VIDEO) {
                out_info->kind = MB_STREAM_VIDEO;
                out_info->width = st->codecpar->width;
                out_info->height = st->codecpar->height;
            } else if (t == AVMEDIA_TYPE_AUDIO) {
                out_info->kind = MB_STREAM_AUDIO;
                out_info->channels = st->codecpar->ch_layout.nb_channels;
                out_info->sample_rate = st->codecpar->sample_rate;
            } else {
                out_info->kind = is_bitmap_subtitle_codec(st->codecpar->codec_id)
                    ? MB_STREAM_SUBTITLE_BITMAP
                    : MB_STREAM_SUBTITLE_TEXT;
            }

            const AVCodecDescriptor *desc = avcodec_descriptor_get(st->codecpar->codec_id);
            if (desc && desc->name) {
                snprintf(out_info->codec_name, sizeof(out_info->codec_name), "%s", desc->name);
            }

            const char *lang = NULL;
            AVDictionaryEntry *lang_tag = av_dict_get(st->metadata, "language", NULL, 0);
            if (lang_tag && lang_tag->value) lang = lang_tag->value;
            if ((!lang || strcmp(lang, "und") == 0) && s->is_bluray) {
                const char *bd_lang = lookup_bd_lang_for_pid(s, st->id);
                if (bd_lang) lang = bd_lang;
            }
            snprintf(out_info->language, sizeof(out_info->language), "%s", lang ? lang : "und");

            AVDictionaryEntry *title_tag = av_dict_get(st->metadata, "title", NULL, 0);
            if (title_tag && title_tag->value) {
                snprintf(out_info->title, sizeof(out_info->title), "%s", title_tag->value);
            }

            out_info->is_default = (st->disposition & AV_DISPOSITION_DEFAULT) != 0;
            out_info->is_forced = (st->disposition & AV_DISPOSITION_FORCED) != 0;
            return true;
        }
        cur++;
    }
    return false;
}

int mb_session_get_active_audio_stream(MBMediaSession *s) {
    return s ? s->audio_stream_idx : -1;
}

int mb_session_get_active_subtitle_stream(MBMediaSession *s) {
    return s ? s->subtitle_stream_idx : -1;
}

bool mb_session_select_audio_stream(MBMediaSession *s, int stream_index) {
    if (!s) return false;
    return open_audio_decoder(s, stream_index);
}

bool mb_session_select_subtitle_stream(MBMediaSession *s, int stream_index) {
    if (!s) return false;
    return open_subtitle_decoder(s, stream_index);
}

bool mb_session_seek(MBMediaSession *s, double seconds) {
    if (!s || !s->fmt_ctx) return false;
    if (seconds < 0.0) seconds = 0.0;

    if (s->is_bluray && s->bd && s->is_menu_mode) {
        uint64_t ticks = (uint64_t)(seconds * 90000.0);
        pthread_mutex_lock(&s->nav_mutex);
        bd_seek_time(s->bd, ticks);
        atomic_store(&s->nav_tell_time_90k, (int64_t)bd_tell_time(s->bd));
        pthread_mutex_unlock(&s->nav_mutex);
        if (s->bd_avio) {
            // Discard stale pre-seek MPEG-TS bytes from AVIO buffer so next read starts
            // cleanly on a 192-byte M2TS packet boundary at the seek destination.
            s->bd_avio->buf_ptr = s->bd_avio->buf_end;
            s->bd_avio->eof_reached = 0;
        }
        avformat_flush(s->fmt_ctx);
        s->has_first_pts = false;
    } else if (s->is_bluray && s->bd) {
        uint64_t ticks = (uint64_t)(seconds * 90000.0);
        bd_prefetch_pause_and_drain(s);

        atomic_fetch_add(&g_bd_playback_priority, 1);
        pthread_mutex_lock(&g_bd_io_mutex);
        int64_t new_pos = bd_seek_time(s->bd, ticks);
        if (new_pos < 0) {
            new_pos = (int64_t)bd_tell(s->bd);
        }
        pthread_mutex_unlock(&g_bd_io_mutex);
        if (atomic_fetch_sub(&g_bd_playback_priority, 1) == 1) {
            pthread_mutex_lock(&g_bd_io_mutex);
            pthread_cond_broadcast(&g_bd_io_cond);
            pthread_mutex_unlock(&g_bd_io_mutex);
        }

        bd_prefetch_resume(s);

        if (s->bd_avio) {
            s->bd_avio->eof_reached = 0;
            avio_seek(s->bd_avio, new_pos, SEEK_SET);
        }
        avformat_flush(s->fmt_ctx);
        // Re-anchor first_pts on next decoded packet using bd_tell_time() for multi-clip playlists
        s->has_first_pts = false;
    } else {
        int64_t ts = (int64_t)(seconds * (double)AV_TIME_BASE);
        int ret = av_seek_frame(s->fmt_ctx, -1, ts, AVSEEK_FLAG_BACKWARD);
        if (ret < 0) return false;
    }

    if (s->video_dec) avcodec_flush_buffers(s->video_dec);
    if (s->audio_dec) avcodec_flush_buffers(s->audio_dec);
    if (s->subtitle_dec) avcodec_flush_buffers(s->subtitle_dec);

    s->pending_video_drain = false;
    s->pending_audio_drain = false;
    if (s->has_deferred_pkt && s->pkt) {
        av_packet_unref(s->pkt);
        s->has_deferred_pkt = false;
    }
    return true;
}

// MARK: - Frame Conversion Helpers

static CVPixelBufferRef convert_video_frame_to_pixel_buffer(MBMediaSession *s, AVFrame *frame) {
    if (!frame) return NULL;

    // Zero-copy path for VideoToolbox hardware-decoded frames
    if (frame->format == AV_PIX_FMT_VIDEOTOOLBOX && frame->data[3] != NULL) {
        CVPixelBufferRef pb = (CVPixelBufferRef)frame->data[3];
        CVPixelBufferRetain(pb);
        return pb;
    }

    // Software fallback: convert to 32BGRA CVPixelBuffer via libswscale
    int w = frame->width;
    int h = frame->height;
    if (w <= 0 || h <= 0) return NULL;

    if (!s->sws_ctx || s->sws_src_w != w || s->sws_src_h != h || s->sws_src_fmt != (enum AVPixelFormat)frame->format) {
        if (s->sws_ctx) sws_freeContext(s->sws_ctx);
        s->sws_ctx = sws_getContext(w, h, (enum AVPixelFormat)frame->format,
                                    w, h, AV_PIX_FMT_BGRA,
                                    SWS_BILINEAR, NULL, NULL, NULL);
        s->sws_src_w = w;
        s->sws_src_h = h;
        s->sws_src_fmt = (enum AVPixelFormat)frame->format;
    }
    if (!s->sws_ctx) return NULL;

    CVPixelBufferRef pb = NULL;
    CFMutableDictionaryRef io_attrs = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 1,
        &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks
    );
    CFMutableDictionaryRef iosurface = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 0,
        &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks
    );
    CFDictionarySetValue(io_attrs, kCVPixelBufferIOSurfacePropertiesKey, iosurface);

    CVReturn cv_ret = CVPixelBufferCreate(
        kCFAllocatorDefault,
        (size_t)w, (size_t)h,
        kCVPixelFormatType_32BGRA,
        io_attrs,
        &pb
    );
    CFRelease(iosurface);
    CFRelease(io_attrs);

    if (cv_ret != kCVReturnSuccess || !pb) return NULL;

    CVPixelBufferLockBaseAddress(pb, 0);
    uint8_t *dst_data[4] = { (uint8_t *)CVPixelBufferGetBaseAddress(pb), NULL, NULL, NULL };
    int dst_linesize[4] = { (int)CVPixelBufferGetBytesPerRow(pb), 0, 0, 0 };

    sws_scale(s->sws_ctx,
              (const uint8_t *const *)frame->data,
              frame->linesize,
              0, h,
              dst_data,
              dst_linesize);

    CVPixelBufferUnlockBaseAddress(pb, 0);
    return pb;
}

static bool convert_audio_frame(MBMediaSession *s, AVFrame *frame, MBDecodedFrame *out_frame) {
    if (!frame || frame->nb_samples <= 0) return false;

    AVChannelLayout out_ch_layout = AV_CHANNEL_LAYOUT_STEREO;
    bool need_init = (!s->swr_ctx) ||
                     (s->swr_in_rate != frame->sample_rate) ||
                     (s->swr_in_fmt != (enum AVSampleFormat)frame->format) ||
                     (av_channel_layout_compare(&s->swr_in_ch_layout, &frame->ch_layout) != 0);

    if (need_init) {
        if (s->swr_ctx) swr_free(&s->swr_ctx);
        av_channel_layout_uninit(&s->swr_in_ch_layout);

        AVChannelLayout in_layout;
        if (frame->ch_layout.nb_channels > 0) {
            av_channel_layout_copy(&in_layout, &frame->ch_layout);
        } else {
            av_channel_layout_default(&in_layout, 2);
        }

        int ret = swr_alloc_set_opts2(
            &s->swr_ctx,
            &out_ch_layout, AV_SAMPLE_FMT_FLT, AUDIO_OUT_SAMPLE_RATE,
            &in_layout, (enum AVSampleFormat)frame->format, frame->sample_rate,
            0, NULL
        );
        if (ret < 0 || swr_init(s->swr_ctx) < 0) {
            av_channel_layout_uninit(&in_layout);
            if (s->swr_ctx) swr_free(&s->swr_ctx);
            return false;
        }
        av_channel_layout_copy(&s->swr_in_ch_layout, &in_layout);
        av_channel_layout_uninit(&in_layout);
        s->swr_in_rate = frame->sample_rate;
        s->swr_in_fmt = (enum AVSampleFormat)frame->format;
    }

    int out_samples_cap = (int)av_rescale_rnd(
        swr_get_delay(s->swr_ctx, frame->sample_rate) + frame->nb_samples,
        AUDIO_OUT_SAMPLE_RATE,
        frame->sample_rate,
        AV_ROUND_UP
    ) + 64;

    float *pcm = (float *)malloc((size_t)out_samples_cap * AUDIO_OUT_CHANNELS * sizeof(float));
    if (!pcm) return false;

    uint8_t *out_planes[1] = { (uint8_t *)pcm };
    int converted = swr_convert(
        s->swr_ctx,
        out_planes,
        out_samples_cap,
        (const uint8_t **)frame->extended_data,
        frame->nb_samples
    );

    if (converted <= 0) {
        free(pcm);
        return false;
    }

    out_frame->kind = MB_FRAME_AUDIO;
    out_frame->audio_samples = pcm;
    out_frame->audio_frame_count = converted;
    out_frame->audio_channels = AUDIO_OUT_CHANNELS;
    out_frame->audio_sample_rate = AUDIO_OUT_SAMPLE_RATE;
    return true;
}

static char *extract_clean_subtitle_text(const AVSubtitle *sub) {
    if (!sub || sub->num_rects == 0) return NULL;

    size_t total_cap = 256;
    char *result = (char *)calloc(1, total_cap);
    if (!result) return NULL;
    size_t len = 0;

    for (unsigned int i = 0; i < sub->num_rects; i++) {
        AVSubtitleRect *rect = sub->rects[i];
        const char *src = NULL;
        if (rect->type == SUBTITLE_TEXT && rect->text) {
            src = rect->text;
        } else if (rect->type == SUBTITLE_ASS && rect->ass) {
            // FFmpeg ASS packet format:
            // Either "Dialogue: 0,start,end,Style,Name,MarginL,MarginR,MarginV,Effect,Text" (9 commas)
            // Or     "ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text" (8 commas)
            const char *p = rect->ass;
            int commas_to_skip = (strncmp(p, "Dialogue:", 9) == 0) ? 9 : 8;
            int commas = 0;
            while (*p && commas < commas_to_skip) {
                if (*p == ',') commas++;
                p++;
            }
            src = (commas == commas_to_skip) ? p : rect->ass;
        }
        if (!src || src[0] == '\0') continue;

        size_t slen = strlen(src);
        if (len + slen + 4 >= total_cap) {
            total_cap = (len + slen + 4) * 2;
            char *grown = (char *)realloc(result, total_cap);
            if (!grown) {
                free(result);
                return NULL;
            }
            result = grown;
        }
        if (len > 0) {
            result[len++] = '\n';
        }
        memcpy(result + len, src, slen);
        len += slen;
        result[len] = '\0';
    }

    if (len == 0) {
        free(result);
        return NULL;
    }
    return result;
}

static bool populate_subtitle_frame(AVSubtitle *sub,
                                    AVCodecContext *sub_dec,
                                    AVPacket *pkt,
                                    AVStream *st,
                                    MBDecodedFrame *out_frame) {
    double pts = 0.0;
    if (sub->pts != AV_NOPTS_VALUE) {
        pts = (double)sub->pts / (double)AV_TIME_BASE;
    } else if (pkt && pkt->pts != AV_NOPTS_VALUE) {
        pts = pts_to_seconds(pkt->pts, st->time_base);
    } else if (pkt && pkt->dts != AV_NOPTS_VALUE) {
        pts = pts_to_seconds(pkt->dts, st->time_base);
    }

    double start_s = pts + (double)sub->start_display_time / 1000.0;
    double end_s = start_s;
    if (sub->end_display_time > sub->start_display_time && sub->end_display_time < 300000) {
        end_s = pts + (double)sub->end_display_time / 1000.0;
    } else if (pkt && pkt->duration > 0) {
        end_s = start_s + (double)pkt->duration * av_q2d(st->time_base);
    } else {
        end_s = start_s + 5.0; // default display window until next clear/cue
    }

    out_frame->pts_seconds = start_s;
    out_frame->subtitle_end_seconds = end_s;
    out_frame->duration_seconds = (end_s > start_s) ? (end_s - start_s) : 0.0;

    // PGS clear-screen packet has 0 rects
    if (sub->num_rects == 0) {
        if (is_bitmap_subtitle_codec(st->codecpar->codec_id)) {
            out_frame->kind = MB_FRAME_SUBTITLE_BITMAP;
            out_frame->bitmap_clear = true;
            return true;
        }
        return false;
    }

    // Check if bitmap or text
    bool has_bitmap = false;
    for (unsigned int i = 0; i < sub->num_rects; i++) {
        if (sub->rects[i]->type == SUBTITLE_BITMAP) {
            has_bitmap = true;
            break;
        }
    }

    if (has_bitmap) {
        int min_x = INT32_MAX, min_y = INT32_MAX;
        int max_x = 0, max_y = 0;

        for (unsigned int i = 0; i < sub->num_rects; i++) {
            AVSubtitleRect *r = sub->rects[i];
            if (r->type != SUBTITLE_BITMAP || r->w <= 0 || r->h <= 0 || !r->data[0] || !r->data[1]) {
                continue;
            }
            if (r->x < min_x) min_x = r->x;
            if (r->y < min_y) min_y = r->y;
            if (r->x + r->w > max_x) max_x = r->x + r->w;
            if (r->y + r->h > max_y) max_y = r->y + r->h;
        }

        if (min_x >= max_x || min_y >= max_y) {
            out_frame->kind = MB_FRAME_SUBTITLE_BITMAP;
            out_frame->bitmap_clear = true;
            return true;
        }

        int w = max_x - min_x;
        int h = max_y - min_y;
        uint8_t *rgba = (uint8_t *)calloc((size_t)w * (size_t)h * 4, 1);
        if (!rgba) return false;

        for (unsigned int i = 0; i < sub->num_rects; i++) {
            AVSubtitleRect *r = sub->rects[i];
            if (r->type != SUBTITLE_BITMAP || r->w <= 0 || r->h <= 0 || !r->data[0] || !r->data[1]) {
                continue;
            }
            const uint32_t *palette = (const uint32_t *)r->data[1];
            for (int y = 0; y < r->h; y++) {
                const uint8_t *src_row = r->data[0] + y * r->linesize[0];
                int dst_y = (r->y - min_y) + y;
                for (int x = 0; x < r->w; x++) {
                    uint8_t idx = src_row[x];
                    uint32_t argb = palette[idx];
                    uint8_t a = (uint8_t)((argb >> 24) & 0xFF);
                    if (a == 0) continue;
                    uint8_t red = (uint8_t)((argb >> 16) & 0xFF);
                    uint8_t green = (uint8_t)((argb >> 8) & 0xFF);
                    uint8_t blue = (uint8_t)(argb & 0xFF);

                    int dst_x = (r->x - min_x) + x;
                    size_t off = ((size_t)dst_y * (size_t)w + (size_t)dst_x) * 4;
                    rgba[off + 0] = red;
                    rgba[off + 1] = green;
                    rgba[off + 2] = blue;
                    rgba[off + 3] = a;
                }
            }
        }

        out_frame->kind = MB_FRAME_SUBTITLE_BITMAP;
        out_frame->bitmap_rgba = rgba;
        out_frame->bitmap_width = w;
        out_frame->bitmap_height = h;
        out_frame->bitmap_x = min_x;
        out_frame->bitmap_y = min_y;
        out_frame->canvas_width = (sub_dec && sub_dec->width > 0) ? sub_dec->width : 1920;
        out_frame->canvas_height = (sub_dec && sub_dec->height > 0) ? sub_dec->height : 1080;
        out_frame->bitmap_clear = false;
        return true;
    }

    char *text = extract_clean_subtitle_text(sub);
    if (!text) return false;

    out_frame->kind = MB_FRAME_SUBTITLE_TEXT;
    out_frame->subtitle_text = text;
    return true;
}

// Forward declarations for HDMV Interactive Menu Navigation Mode
static bool reopen_nav_demuxer(MBMediaSession *s, char *error_buf, size_t error_buf_len);
static void apply_nav_stream_selections(MBMediaSession *s);

static inline uint8_t clamp_u8(int v) {
    return (uint8_t)(v < 0 ? 0 : (v > 255 ? 255 : v));
}

static void bd_ig_overlay_callback(void *handle, const BD_OVERLAY * const ov) {
    MBMediaSession *s = (MBMediaSession *)handle;
    if (!s || !ov) return;
    // We render HDMV Interactive Graphics (IG) menu plane here; PG subtitles come through FFmpeg + OCR/Translation.
    if (ov->plane != BD_OVERLAY_IG) return;

    pthread_mutex_lock(&s->ig_mutex);

    switch (ov->cmd) {
    case BD_OVERLAY_INIT:
        if (s->ig_canvas) {
            free(s->ig_canvas);
            s->ig_canvas = NULL;
        }
        s->ig_width = ov->w > 0 ? ov->w : 1920;
        s->ig_height = ov->h > 0 ? ov->h : 1080;
        s->ig_canvas = (uint8_t *)calloc((size_t)s->ig_width * (size_t)s->ig_height * 4, 1);
        s->ig_visible = false;
        s->ig_dirty = true;
        break;

    case BD_OVERLAY_CLOSE:
        if (s->ig_canvas) {
            free(s->ig_canvas);
            s->ig_canvas = NULL;
        }
        s->ig_visible = false;
        s->ig_dirty = true;
        break;

    case BD_OVERLAY_CLEAR:
        if (s->ig_canvas && s->ig_width > 0 && s->ig_height > 0) {
            memset(s->ig_canvas, 0, (size_t)s->ig_width * (size_t)s->ig_height * 4);
        }
        break;

    case BD_OVERLAY_WIPE:
        if (s->ig_canvas && s->ig_width > 0 && s->ig_height > 0) {
            int x0 = ov->x;
            int y0 = ov->y;
            int x1 = x0 + ov->w;
            int y1 = y0 + ov->h;
            if (x0 < 0) x0 = 0;
            if (y0 < 0) y0 = 0;
            if (x1 > s->ig_width) x1 = s->ig_width;
            if (y1 > s->ig_height) y1 = s->ig_height;
            for (int y = y0; y < y1; y++) {
                memset(s->ig_canvas + ((size_t)y * (size_t)s->ig_width + (size_t)x0) * 4,
                       0, (size_t)(x1 - x0) * 4);
            }
        }
        break;

    case BD_OVERLAY_DRAW:
        if (s->ig_canvas && ov->img && ov->palette && ov->w > 0 && ov->h > 0) {
            // Convert 256-entry BT.709 YCbCr palette -> RGBA8888
            uint8_t rgba_pal[256][4];
            for (int i = 0; i < 256; i++) {
                const BD_PG_PALETTE_ENTRY p = ov->palette[i];
                int y  = (int)p.Y - 16;
                int cb = (int)p.Cb - 128;
                int cr = (int)p.Cr - 128;
                rgba_pal[i][0] = clamp_u8((298 * y + 459 * cr + 128) >> 8);
                rgba_pal[i][1] = clamp_u8((298 * y - 55 * cb - 136 * cr + 128) >> 8);
                rgba_pal[i][2] = clamp_u8((298 * y + 541 * cb + 128) >> 8);
                rgba_pal[i][3] = p.T;
            }

            const BD_PG_RLE_ELEM *rle = ov->img;
            int rx = 0;
            int ry = 0;
            // In libbluray's BD_PG_RLE_ELEM format, every scanline is terminated by {len == 0}.
            // Do NOT advance `ry` when `rx == ov->w`, or the following EOL marker would double-increment `ry`!
            while (ry < ov->h) {
                uint16_t run_len = rle->len;
                uint16_t color = rle->color;
                rle++;

                if (run_len == 0) {
                    rx = 0;
                    ry++;
                    continue;
                }

                uint8_t c_idx = (uint8_t)(color & 0xFF);
                uint8_t r = rgba_pal[c_idx][0];
                uint8_t g = rgba_pal[c_idx][1];
                uint8_t b = rgba_pal[c_idx][2];
                uint8_t a = rgba_pal[c_idx][3];

                int dst_y = ov->y + ry;
                if (dst_y >= 0 && dst_y < s->ig_height) {
                    int draw_len = (int)run_len;
                    if (rx + draw_len > ov->w) {
                        draw_len = ov->w - rx;
                    }
                    for (int k = 0; k < draw_len; k++) {
                        int dst_x = ov->x + rx + k;
                        if (dst_x >= 0 && dst_x < s->ig_width) {
                            size_t off = ((size_t)dst_y * (size_t)s->ig_width + (size_t)dst_x) * 4;
                            s->ig_canvas[off + 0] = r;
                            s->ig_canvas[off + 1] = g;
                            s->ig_canvas[off + 2] = b;
                            s->ig_canvas[off + 3] = a;
                        }
                    }
                }
                rx += (int)run_len;
            }
            s->ig_visible = true;
        }
        break;

    case BD_OVERLAY_HIDE:
        s->ig_visible = false;
        s->ig_dirty = true;
        break;

    case BD_OVERLAY_FLUSH:
        if (s->ig_canvas && s->ig_width > 0 && s->ig_height > 0) {
            size_t bytes = (size_t)s->ig_width * (size_t)s->ig_height * 4;
            if (!s->ig_snapshot || s->ig_snap_width != s->ig_width || s->ig_snap_height != s->ig_height) {
                if (s->ig_snapshot) free(s->ig_snapshot);
                s->ig_snapshot = (uint8_t *)malloc(bytes);
                s->ig_snap_width = s->ig_width;
                s->ig_snap_height = s->ig_height;
            }
            if (s->ig_snapshot) {
                memcpy(s->ig_snapshot, s->ig_canvas, bytes);
            }
            s->ig_dirty = true;
        }
        break;

    default:
        break;
    }

    pthread_mutex_unlock(&s->ig_mutex);
}

static void bd_nav_process_event(MBMediaSession *s, const BD_EVENT *ev) {
    if (!s || !ev) return;

    switch (ev->event) {
    case BD_EVENT_MENU:
        atomic_store(&s->nav_menu_visible, ev->param != 0);
        break;
    case BD_EVENT_POPUP:
        atomic_store(&s->nav_popup_available, ev->param != 0);
        break;
    case BD_EVENT_PLAYLIST: {
        int prev_pl = atomic_exchange(&s->nav_current_playlist, (int)ev->param);
        BLURAY_TITLE_INFO *ti = bd_get_playlist_info(s->bd, ev->param, 0);
        if (ti) {
            s->bd_title_duration = (double)ti->duration / 90000.0;
            populate_bd_pid_langs(s, ti);
            bd_free_title_info(ti);
        }
        atomic_store(&s->nav_playlist_changed, true);
        if (prev_pl >= 0 && prev_pl != (int)ev->param) {
            atomic_store(&s->nav_need_demux_reset, true);
        }
        break;
    }
    case BD_EVENT_PLAYLIST_STOP:
        atomic_store(&s->nav_need_demux_reset, true);
        break;
    case BD_EVENT_AUDIO_STREAM:
        if (ev->param >= 1 && ev->param <= 32) {
            atomic_store(&s->nav_requested_audio_num, (int)ev->param);
        }
        break;
    case BD_EVENT_PG_TEXTST_STREAM:
        if (ev->param >= 1 && ev->param <= 32) {
            atomic_store(&s->nav_requested_pg_num, (int)ev->param);
        }
        break;
    default:
        break;
    }
}

static int bd_nav_avio_read(void *opaque, uint8_t *buf, int buf_size) {
    MBMediaSession *s = (MBMediaSession *)opaque;
    if (!s || !s->bd) return AVERROR_EOF;

    while (!atomic_load(&s->nav_stop_requested)) {
        if (atomic_load(&s->nav_need_demux_reset)) {
            return AVERROR_EOF;
        }

        BD_EVENT ev;
        memset(&ev, 0, sizeof(ev));

        pthread_mutex_lock(&s->nav_mutex);
        uint64_t pre_read_time = bd_tell_time(s->bd);
        int n = bd_read_ext(s->bd, buf, buf_size, &ev);
        if (n > 0) {
            atomic_store(&s->nav_tell_time_90k, (int64_t)pre_read_time);
        }
        if (ev.event != BD_EVENT_NONE) {
            bd_nav_process_event(s, &ev);
        }
        // Drain any additional queued events quickly
        BD_EVENT extra;
        while (bd_get_event(s->bd, &extra)) {
            if (extra.event == BD_EVENT_NONE) break;
            bd_nav_process_event(s, &extra);
        }
        pthread_mutex_unlock(&s->nav_mutex);

        if (n > 0) {
            return n;
        }
        if (n < 0) {
            return AVERROR_EOF;
        }

        // n == 0: event / still frame / idle menu state
        if (atomic_load(&s->nav_need_demux_reset)) {
            return AVERROR_EOF;
        }
        if (ev.event == BD_EVENT_STILL_TIME || ev.event == BD_EVENT_IDLE || ev.event == BD_EVENT_STILL) {
            struct timespec ts = { 0, 15000000L }; // 15ms sleep while still menu awaits mouse/key input
            nanosleep(&ts, NULL);
            continue;
        }
        if (ev.event == BD_EVENT_END_OF_TITLE || ev.event == BD_EVENT_ERROR) {
            // Stay responsive if menu is still active; otherwise sleep briefly
            struct timespec ts = { 0, 15000000L };
            nanosleep(&ts, NULL);
            continue;
        }
    }

    return AVERROR_EOF;
}

static void apply_nav_stream_selections(MBMediaSession *s) {
    if (!s || !s->fmt_ctx) return;

    int req_audio = atomic_exchange(&s->nav_requested_audio_num, 0);
    if (req_audio >= 1 && req_audio <= s->nav_audio_pid_count) {
        int target_pid = s->nav_audio_pids[req_audio - 1];
        for (unsigned int i = 0; i < s->fmt_ctx->nb_streams; i++) {
            AVStream *st = s->fmt_ctx->streams[i];
            if (st->codecpar->codec_type == AVMEDIA_TYPE_AUDIO && st->id == target_pid) {
                if ((int)i != s->audio_stream_idx) {
                    open_audio_decoder(s, (int)i);
                }
                break;
            }
        }
    }

    int req_pg = atomic_exchange(&s->nav_requested_pg_num, 0);
    if (req_pg >= 1 && req_pg <= s->nav_pg_pid_count) {
        int target_pid = s->nav_pg_pids[req_pg - 1];
        for (unsigned int i = 0; i < s->fmt_ctx->nb_streams; i++) {
            AVStream *st = s->fmt_ctx->streams[i];
            if (st->codecpar->codec_type == AVMEDIA_TYPE_SUBTITLE && st->id == target_pid) {
                if ((int)i != s->subtitle_stream_idx) {
                    open_subtitle_decoder(s, (int)i);
                }
                break;
            }
        }
    }
}

static bool reopen_nav_demuxer(MBMediaSession *s, char *error_buf, size_t error_buf_len) {
    if (!s || !s->bd) return false;

    atomic_store(&s->nav_need_demux_reset, false);

    if (s->video_dec) avcodec_free_context(&s->video_dec);
    if (s->audio_dec) avcodec_free_context(&s->audio_dec);
    if (s->subtitle_dec) avcodec_free_context(&s->subtitle_dec);
    if (s->hw_device_ctx) av_buffer_unref(&s->hw_device_ctx);
    if (s->fmt_ctx) {
        avformat_close_input(&s->fmt_ctx);
    }
    if (s->bd_avio) {
        av_freep(&s->bd_avio->buffer);
        avio_context_free(&s->bd_avio);
    }

    s->pending_video_drain = false;
    s->pending_audio_drain = false;
    s->has_deferred_pkt = false;
    s->has_first_pts = false;

    uint8_t *io_buf = (uint8_t *)av_malloc(BD_IO_BUFFER_SIZE);
    if (!io_buf) {
        set_error(error_buf, error_buf_len, "Out of memory allocating nav AVIO buffer.");
        return false;
    }

    s->bd_avio = avio_alloc_context(io_buf, BD_IO_BUFFER_SIZE, 0, s, bd_nav_avio_read, NULL, NULL);
    if (!s->bd_avio) {
        av_free(io_buf);
        set_error(error_buf, error_buf_len, "Failed to allocate nav AVIO context.");
        return false;
    }

    s->fmt_ctx = avformat_alloc_context();
    if (!s->fmt_ctx) {
        set_error(error_buf, error_buf_len, "Failed to allocate AVFormatContext.");
        return false;
    }
    s->fmt_ctx->pb = s->bd_avio;
    s->fmt_ctx->flags |= AVFMT_FLAG_CUSTOM_IO;

    const AVInputFormat *mpegts_fmt = av_find_input_format("mpegts");
    AVDictionary *opts = NULL;
    av_dict_set(&opts, "probesize", "3000000", 0);
    av_dict_set(&opts, "analyzeduration", "2500000", 0);

    int ret = avformat_open_input(&s->fmt_ctx, NULL, mpegts_fmt, &opts);
    av_dict_free(&opts);
    if (ret < 0) {
        set_av_error(error_buf, error_buf_len, "Failed to open Blu-ray menu MPEG-TS stream", ret);
        return false;
    }

    ret = avformat_find_stream_info(s->fmt_ctx, NULL);
    if (ret < 0) {
        set_av_error(error_buf, error_buf_len, "Failed to inspect Blu-ray menu streams", ret);
        return false;
    }

    if (!init_session_streams(s, error_buf, error_buf_len)) {
        return false;
    }
    apply_nav_stream_selections(s);
    return true;
}

MBMediaSession *mb_session_open_bluray_menu(const char *path,
                                            const char *keyfile_path,
                                            bool enable_hw_decode,
                                            char *error_buf,
                                            size_t error_buf_len) {
    if (!path || path[0] == '\0') {
        set_error(error_buf, error_buf_len, "Invalid Blu-ray path.");
        return NULL;
    }

    BLURAY *bd = bd_open(path, (keyfile_path && keyfile_path[0] != '\0') ? keyfile_path : NULL);
    if (!bd) {
        set_error(error_buf, error_buf_len, "Failed to open Blu-ray disc.");
        return NULL;
    }

    const BLURAY_DISC_INFO *dinfo = bd_get_disc_info(bd);
    if (!dinfo || !dinfo->bluray_detected) {
        bd_close(bd);
        set_error(error_buf, error_buf_len, "Path is not a valid Blu-ray disc.");
        return NULL;
    }
    if (dinfo->aacs_detected && !dinfo->aacs_handled) {
        bd_close(bd);
        set_error(error_buf, error_buf_len, "AACS-encrypted disc requires ~/.config/aacs/KEYDB.cfg.");
        return NULL;
    }
    if (dinfo->no_menu_support) {
        bd_close(bd);
        set_error(error_buf, error_buf_len, "This Blu-ray disc does not support on-disc interactive menus.");
        return NULL;
    }

    MBMediaSession *s = (MBMediaSession *)calloc(1, sizeof(MBMediaSession));
    if (!s) {
        bd_close(bd);
        set_error(error_buf, error_buf_len, "Out of memory.");
        return NULL;
    }

    s->is_bluray = true;
    s->is_menu_mode = true;
    s->bd = bd;
    s->hw_decode_enabled = enable_hw_decode;
    atomic_store(&s->nav_current_playlist, -1);
    atomic_store(&s->nav_last_pts_90k, -1);
    atomic_store(&s->nav_tell_time_90k, 0);

    pthread_mutex_init(&s->nav_mutex, NULL);
    s->nav_mutex_init = true;
    pthread_mutex_init(&s->ig_mutex, NULL);
    s->ig_mutex_init = true;

    bd_get_event(bd, NULL); // Initialize libbluray event queue
    bd_register_overlay_proc(bd, s, bd_ig_overlay_callback);

    // MUST call bd_play(bd) first to initialize the HDMV VM & Graphics Controller!
    if (!bd_play(bd)) {
        set_error(error_buf, error_buf_len, "Failed to start Blu-ray interactive navigation.");
        mb_session_close(s);
        return NULL;
    }

    // Pump initial HDMV VM startup events until the first playable playlist starts
    uint8_t dummy_buf[6144];
    for (int step = 0; step < 200; step++) {
        BD_EVENT ev;
        memset(&ev, 0, sizeof(ev));
        int r = bd_read_ext(bd, dummy_buf, 0, &ev);
        if (ev.event != BD_EVENT_NONE) {
            bd_nav_process_event(s, &ev);
        }
        if (atomic_load(&s->nav_current_playlist) >= 0) {
            break;
        }
        if (r < 0) break;
        if (ev.event == BD_EVENT_IDLE) {
            struct timespec ts = { 0, 10000000L };
            nanosleep(&ts, NULL);
        }
    }
    // Now that HDMV VM is running, jump straight to Top Menu if supported!
    if (dinfo->top_menu_supported && !atomic_load(&s->nav_menu_visible)) {
        bd_play_title(bd, BLURAY_TITLE_TOP_MENU);
        for (int step = 0; step < 200; step++) {
            BD_EVENT ev;
            memset(&ev, 0, sizeof(ev));
            bd_read_ext(bd, dummy_buf, 0, &ev);
            if (ev.event != BD_EVENT_NONE) {
                bd_nav_process_event(s, &ev);
            }
            if (atomic_load(&s->nav_menu_visible) || atomic_load(&s->nav_current_playlist) >= 0) {
                if (ev.event == BD_EVENT_NONE) break;
            }
        }
    }
    atomic_store(&s->nav_need_demux_reset, false);
    atomic_store(&s->nav_playlist_changed, false);

    if (!reopen_nav_demuxer(s, error_buf, error_buf_len)) {
        mb_session_close(s);
        return NULL;
    }

    return s;
}

bool mb_session_is_menu_mode(MBMediaSession *s) {
    return s && s->is_menu_mode;
}

bool mb_session_is_menu_visible(MBMediaSession *s) {
    if (!s || !s->is_menu_mode) return false;
    bool ev_vis = atomic_load(&s->nav_menu_visible);
    pthread_mutex_lock(&s->ig_mutex);
    bool ig_vis = s->ig_visible;
    pthread_mutex_unlock(&s->ig_mutex);
    return ev_vis || ig_vis;
}

bool mb_session_is_popup_available(MBMediaSession *s) {
    return s && s->is_menu_mode && atomic_load(&s->nav_popup_available);
}

int mb_session_get_current_playlist(MBMediaSession *s) {
    return s ? atomic_load(&s->nav_current_playlist) : -1;
}

void mb_session_request_stop(MBMediaSession *s) {
    if (!s) return;
    atomic_store(&s->nav_stop_requested, true);
}

bool mb_session_send_menu_key(MBMediaSession *s, MBMenuKey key) {
    if (!s || !s->is_menu_mode || !s->bd) return false;
    int64_t pts = atomic_load(&s->nav_last_pts_90k);
    pthread_mutex_lock(&s->nav_mutex);
    int ret = bd_user_input(s->bd, pts, (uint32_t)key);
    BD_EVENT ev;
    while (bd_get_event(s->bd, &ev)) {
        if (ev.event == BD_EVENT_NONE) break;
        bd_nav_process_event(s, &ev);
    }
    pthread_mutex_unlock(&s->nav_mutex);
    return ret >= 0;
}

bool mb_session_menu_mouse_move(MBMediaSession *s, int x, int y) {
    if (!s || !s->is_menu_mode || !s->bd) return false;
    if (x < 0) x = 0;
    if (y < 0) y = 0;
    int64_t pts = atomic_load(&s->nav_last_pts_90k);
    pthread_mutex_lock(&s->nav_mutex);
    int ret = bd_mouse_select(s->bd, pts, (uint16_t)x, (uint16_t)y);
    BD_EVENT ev;
    while (bd_get_event(s->bd, &ev)) {
        if (ev.event == BD_EVENT_NONE) break;
        bd_nav_process_event(s, &ev);
    }
    pthread_mutex_unlock(&s->nav_mutex);
    return ret > 0;
}

bool mb_session_menu_mouse_click(MBMediaSession *s, int x, int y) {
    if (!s || !s->is_menu_mode || !s->bd) return false;
    if (x < 0) x = 0;
    if (y < 0) y = 0;
    int64_t pts = atomic_load(&s->nav_last_pts_90k);
    pthread_mutex_lock(&s->nav_mutex);
    bd_mouse_select(s->bd, pts, (uint16_t)x, (uint16_t)y);
    int ret = bd_user_input(s->bd, pts, BD_VK_MOUSE_ACTIVATE);
    BD_EVENT ev;
    while (bd_get_event(s->bd, &ev)) {
        if (ev.event == BD_EVENT_NONE) break;
        bd_nav_process_event(s, &ev);
    }
    pthread_mutex_unlock(&s->nav_mutex);
    return ret >= 0;
}

bool mb_session_call_top_menu(MBMediaSession *s) {
    if (!s || !s->is_menu_mode || !s->bd) return false;
    int64_t pts = atomic_load(&s->nav_last_pts_90k);
    pthread_mutex_lock(&s->nav_mutex);
    int ret = bd_menu_call(s->bd, pts);
    if (!ret) {
        ret = bd_play_title(s->bd, BLURAY_TITLE_TOP_MENU);
    }
    BD_EVENT ev;
    while (bd_get_event(s->bd, &ev)) {
        if (ev.event == BD_EVENT_NONE) break;
        bd_nav_process_event(s, &ev);
    }
    pthread_mutex_unlock(&s->nav_mutex);
    return ret != 0;
}

bool mb_session_poll_menu_overlay(MBMediaSession *s,
                                  uint8_t **out_rgba,
                                  int *out_width,
                                  int *out_height,
                                  bool *out_visible) {
    if (!s || !s->is_menu_mode || !s->ig_mutex_init || !out_rgba || !out_width || !out_height || !out_visible) {
        return false;
    }

    pthread_mutex_lock(&s->ig_mutex);
    if (!s->ig_dirty) {
        pthread_mutex_unlock(&s->ig_mutex);
        return false;
    }
    s->ig_dirty = false;
    *out_visible = s->ig_visible;
    *out_width = s->ig_snap_width;
    *out_height = s->ig_snap_height;

    if (s->ig_visible && s->ig_snapshot && s->ig_snap_width > 0 && s->ig_snap_height > 0) {
        size_t bytes = (size_t)s->ig_snap_width * (size_t)s->ig_snap_height * 4;
        uint8_t *copy = (uint8_t *)malloc(bytes);
        if (copy) {
            memcpy(copy, s->ig_snapshot, bytes);
        }
        *out_rgba = copy;
    } else {
        *out_rgba = NULL;
    }
    pthread_mutex_unlock(&s->ig_mutex);
    return true;
}

// MARK: - Main Frame Read Loop

static double normalize_pts(MBMediaSession *s, double raw_pts) {
    if (raw_pts < 0.0) return 0.0;
    if (s->is_bluray) {
        double bd_time = 0.0;
        if (s->bd_prefetch_started) {
            bd_time = s->bd_active.start_time;
        } else if (s->is_menu_mode) {
            bd_time = (double)atomic_load(&s->nav_tell_time_90k) / 90000.0;
        } else if (s->bd) {
            bd_time = (double)bd_tell_time(s->bd) / 90000.0;
        }

        // Exact 90kHz MPLS clip-table PTS mapping: immune to avformat_find_stream_info
        // read-ahead (+2.5s offset in menu mode), seeks, and multi-clip boundaries!
        if (s->is_menu_mode && s->nav_mutex_init) {
            pthread_mutex_lock(&s->nav_mutex);
        }
        bool mapped = false;
        double mapped_pts = 0.0;
        if (s->bd_clips && s->bd_clip_count > 0) {
            if (s->bd_clip_count == 1) {
                mapped_pts = s->bd_clips[0].start_time + (raw_pts - s->bd_clips[0].in_time);
                mapped = true;
            } else {
                // Multi-clip playlist (e.g., Play All): pick the clip whose PTS range covers
                // raw_pts and produces a timeline position closest to bd_time.
                int best_idx = -1;
                double best_diff = 1e18;
                double best_rel = 0.0;
                for (int i = 0; i < s->bd_clip_count; i++) {
                    double in_t = s->bd_clips[i].in_time;
                    double out_t = s->bd_clips[i].out_time;
                    if (raw_pts >= in_t - 2.0 && raw_pts <= out_t + 2.0) {
                        double cand = s->bd_clips[i].start_time + (raw_pts - in_t);
                        double diff = fabs(cand - bd_time);
                        if (diff < best_diff) {
                            best_diff = diff;
                            best_idx = i;
                            best_rel = cand;
                        }
                    }
                }
                if (best_idx >= 0) {
                    mapped_pts = best_rel;
                    mapped = true;
                }
            }
        }
        if (s->is_menu_mode && s->nav_mutex_init) {
            pthread_mutex_unlock(&s->nav_mutex);
        }
        if (mapped) {
            return mapped_pts >= 0.0 ? mapped_pts : 0.0;
        }

        if (!s->has_first_pts) {
            s->first_pts = raw_pts - bd_time;
            s->has_first_pts = true;
        }
        double rel = raw_pts - s->first_pts;
        // Handle clip PTS discontinuities across multi-clip Blu-ray playlists
        if (s->bd && fabs(rel - bd_time) > 8.0) {
            s->first_pts = raw_pts - bd_time;
            rel = bd_time;
        }
        return rel >= 0.0 ? rel : 0.0;
    }
    return raw_pts;
}

MBFrameKind mb_session_read_next_frame(MBMediaSession *s, MBDecodedFrame *out_frame) {
    if (!s || !s->fmt_ctx || !out_frame) return MB_FRAME_ERROR;
    memset(out_frame, 0, sizeof(*out_frame));

    while (true) {
        if (s->is_menu_mode) {
            if (atomic_load(&s->nav_stop_requested)) {
                out_frame->kind = MB_FRAME_EOF;
                return MB_FRAME_EOF;
            }
            if (atomic_load(&s->nav_need_demux_reset)) {
                char err[256] = {0};
                if (reopen_nav_demuxer(s, err, sizeof(err))) {
                    atomic_store(&s->nav_playlist_changed, false);
                    out_frame->kind = MB_FRAME_PLAYLIST_CHANGED;
                    return MB_FRAME_PLAYLIST_CHANGED;
                }
                if (atomic_load(&s->nav_stop_requested)) {
                    out_frame->kind = MB_FRAME_EOF;
                    return MB_FRAME_EOF;
                }
                struct timespec ts = { 0, 20000000L };
                nanosleep(&ts, NULL);
                continue;
            }
            if (atomic_exchange(&s->nav_playlist_changed, false)) {
                apply_nav_stream_selections(s);
                out_frame->kind = MB_FRAME_PLAYLIST_CHANGED;
                return MB_FRAME_PLAYLIST_CHANGED;
            }
            apply_nav_stream_selections(s);
        }

        // 1. Drain pending video frame if available
        if (s->pending_video_drain && s->video_dec) {
            int ret = avcodec_receive_frame(s->video_dec, s->frame);
            if (ret == 0) {
                AVStream *st = s->fmt_ctx->streams[s->video_stream_idx];
                int64_t best_ts = (s->frame->best_effort_timestamp != AV_NOPTS_VALUE)
                    ? s->frame->best_effort_timestamp
                    : s->frame->pts;
                double raw_pts = pts_to_seconds(best_ts, st->time_base);
                if (s->is_menu_mode && raw_pts >= 0.0) {
                    int64_t pts90k = (int64_t)(raw_pts * 90000.0);
                    atomic_store(&s->nav_last_pts_90k, pts90k);
                    if (pthread_mutex_trylock(&s->nav_mutex) == 0) {
                        bd_set_scr(s->bd, pts90k);
                        pthread_mutex_unlock(&s->nav_mutex);
                    }
                }
                double pts = normalize_pts(s, raw_pts);
                CVPixelBufferRef pb = convert_video_frame_to_pixel_buffer(s, s->frame);
                av_frame_unref(s->frame);
                if (pb) {
                    out_frame->kind = MB_FRAME_VIDEO;
                    out_frame->pts_seconds = pts;
                    out_frame->duration_seconds = 1.0 / mb_session_get_fps(s);
                    out_frame->pixel_buffer = pb;
                    out_frame->video_width = (int)CVPixelBufferGetWidth(pb);
                    out_frame->video_height = (int)CVPixelBufferGetHeight(pb);
                    return MB_FRAME_VIDEO;
                }
                continue;
            } else {
                s->pending_video_drain = false;
            }
        }

        // 2. Drain pending audio frame if available
        if (s->pending_audio_drain && s->audio_dec) {
            int ret = avcodec_receive_frame(s->audio_dec, s->frame);
            if (ret == 0) {
                AVStream *st = s->fmt_ctx->streams[s->audio_stream_idx];
                int64_t best_ts = (s->frame->best_effort_timestamp != AV_NOPTS_VALUE)
                    ? s->frame->best_effort_timestamp
                    : s->frame->pts;
                double pts = normalize_pts(s, pts_to_seconds(best_ts, st->time_base));
                bool ok = convert_audio_frame(s, s->frame, out_frame);
                av_frame_unref(s->frame);
                if (ok) {
                    out_frame->pts_seconds = pts;
                    out_frame->duration_seconds = (double)out_frame->audio_frame_count / (double)AUDIO_OUT_SAMPLE_RATE;
                    return MB_FRAME_AUDIO;
                }
                continue;
            } else {
                s->pending_audio_drain = false;
            }
        }

        // 3. Read next packet from demuxer (or reuse deferred EAGAIN packet)
        if (!s->has_deferred_pkt) {
            int read_ret = av_read_frame(s->fmt_ctx, s->pkt);
            if (read_ret < 0) {
                if (s->is_menu_mode && !atomic_load(&s->nav_stop_requested)) {
                    // Playlist ended or menu switched playlists -> reopen demuxer smoothly
                    atomic_store(&s->nav_need_demux_reset, true);
                    continue;
                }
                if (read_ret == AVERROR_EOF) {
                    out_frame->kind = MB_FRAME_EOF;
                    return MB_FRAME_EOF;
                }
                out_frame->kind = MB_FRAME_ERROR;
                return MB_FRAME_ERROR;
            }
        } else {
            s->has_deferred_pkt = false;
        }

        int stream_idx = s->pkt->stream_index;

        if (stream_idx == s->video_stream_idx && s->video_dec) {
            int send_ret = avcodec_send_packet(s->video_dec, s->pkt);
            if (send_ret == AVERROR(EAGAIN)) {
                s->has_deferred_pkt = true;
                s->pending_video_drain = true;
                continue;
            }
            av_packet_unref(s->pkt);
            if (send_ret >= 0) {
                s->pending_video_drain = true;
            }
            continue;
        }

        if (stream_idx == s->audio_stream_idx && s->audio_dec) {
            int send_ret = avcodec_send_packet(s->audio_dec, s->pkt);
            if (send_ret == AVERROR(EAGAIN)) {
                s->has_deferred_pkt = true;
                s->pending_audio_drain = true;
                continue;
            }
            av_packet_unref(s->pkt);
            if (send_ret >= 0) {
                s->pending_audio_drain = true;
            }
            continue;
        }

        if (stream_idx == s->subtitle_stream_idx && s->subtitle_dec) {
            AVSubtitle sub;
            memset(&sub, 0, sizeof(sub));
            int got_sub = 0;
            int dec_ret = avcodec_decode_subtitle2(s->subtitle_dec, &sub, &got_sub, s->pkt);
            AVStream *st = s->fmt_ctx->streams[stream_idx];
            bool produced = false;
            if (dec_ret >= 0 && got_sub) {
                produced = populate_subtitle_frame(&sub, s->subtitle_dec, s->pkt, st, out_frame);
                if (produced) {
                    double start_norm = normalize_pts(s, out_frame->pts_seconds);
                    double dur = out_frame->duration_seconds;
                    out_frame->pts_seconds = start_norm;
                    out_frame->subtitle_end_seconds = start_norm + dur;
                }
                avsubtitle_free(&sub);
            }
            av_packet_unref(s->pkt);
            if (produced) {
                return out_frame->kind;
            }
            continue;
        }

        av_packet_unref(s->pkt);
    }
}

void mb_frame_release(MBDecodedFrame *frame) {
    if (!frame) return;
    if (frame->pixel_buffer) {
        CVPixelBufferRelease(frame->pixel_buffer);
        frame->pixel_buffer = NULL;
    }
    if (frame->audio_samples) {
        free(frame->audio_samples);
        frame->audio_samples = NULL;
    }
    if (frame->subtitle_text) {
        free(frame->subtitle_text);
        frame->subtitle_text = NULL;
    }
    if (frame->bitmap_rgba) {
        free(frame->bitmap_rgba);
        frame->bitmap_rgba = NULL;
    }
    frame->kind = MB_FRAME_NONE;
}

// MARK: - Fast Offline Subtitle Extraction

static bool extract_subtitle_loop(AVFormatContext *fmt_ctx,
                                  int stream_index,
                                  bool is_bluray,
                                  double base_pts_offset,
                                  double total_duration,
                                  MBSubtitleExtractCallback callback,
                                  void *user_data,
                                  char *error_buf,
                                  size_t error_buf_len) {
    if (stream_index < 0 || stream_index >= (int)fmt_ctx->nb_streams) {
        set_error(error_buf, error_buf_len, "Invalid subtitle stream index.");
        return false;
    }

    AVStream *sub_st = fmt_ctx->streams[stream_index];
    if (sub_st->codecpar->codec_type != AVMEDIA_TYPE_SUBTITLE) {
        set_error(error_buf, error_buf_len, "Selected stream is not a subtitle stream.");
        return false;
    }

    // Discard all non-subtitle streams for fast demuxing
    for (unsigned int i = 0; i < fmt_ctx->nb_streams; i++) {
        if ((int)i != stream_index) {
            fmt_ctx->streams[i]->discard = AVDISCARD_ALL;
        }
    }

    const AVCodec *codec = avcodec_find_decoder(sub_st->codecpar->codec_id);
    if (!codec) {
        set_error(error_buf, error_buf_len, "Unsupported subtitle codec.");
        return false;
    }

    AVCodecContext *dec = avcodec_alloc_context3(codec);
    if (!dec) {
        set_error(error_buf, error_buf_len, "Failed to allocate subtitle decoder.");
        return false;
    }

    if (avcodec_parameters_to_context(dec, sub_st->codecpar) < 0 || avcodec_open2(dec, codec, NULL) < 0) {
        avcodec_free_context(&dec);
        set_error(error_buf, error_buf_len, "Failed to open subtitle decoder.");
        return false;
    }

    AVPacket *pkt = av_packet_alloc();
    if (!pkt) {
        avcodec_free_context(&dec);
        set_error(error_buf, error_buf_len, "Out of memory.");
        return false;
    }

    double first_pts = base_pts_offset;
    bool ok = true;
    uint64_t pkt_counter = 0;

    while (av_read_frame(fmt_ctx, pkt) >= 0) {
        pkt_counter++;
        // Cooperative I/O yield & periodic progress/cancellation poll so concurrent playback is never starved
        if ((pkt_counter & 0x3FF) == 0) {
            struct timespec ts = { 0, is_bluray ? 1500000L : 500000L };
            nanosleep(&ts, NULL);

            double progress = 0.0;
            if (total_duration > 0.0 && pkt->pts != AV_NOPTS_VALUE && pkt->stream_index < (int)fmt_ctx->nb_streams) {
                double p = pts_to_seconds(pkt->pts, fmt_ctx->streams[pkt->stream_index]->time_base);
                if (is_bluray && first_pts >= 0.0) p = fmax(0.0, p - first_pts);
                progress = fmin(1.0, fmax(0.0, p / total_duration));
            }
            MBDecodedFrame ping;
            memset(&ping, 0, sizeof(ping));
            ping.kind = MB_FRAME_NONE;
            if (!callback(user_data, progress, &ping)) {
                av_packet_unref(pkt);
                ok = false;
                break;
            }
        }
        if (pkt->stream_index != stream_index) {
            av_packet_unref(pkt);
            continue;
        }

        AVSubtitle sub;
        memset(&sub, 0, sizeof(sub));
        int got_sub = 0;
        int ret = avcodec_decode_subtitle2(dec, &sub, &got_sub, pkt);
        if (ret >= 0 && got_sub) {
            MBDecodedFrame frame;
            memset(&frame, 0, sizeof(frame));
            if (populate_subtitle_frame(&sub, dec, pkt, sub_st, &frame)) {
                if (is_bluray && first_pts >= 0.0) {
                    double dur = frame.duration_seconds;
                    frame.pts_seconds = fmax(0.0, frame.pts_seconds - first_pts);
                    frame.subtitle_end_seconds = frame.pts_seconds + dur;
                }
                double progress = (total_duration > 0.0)
                    ? fmin(1.0, fmax(0.0, frame.pts_seconds / total_duration))
                    : 0.0;
                bool keep_going = callback(user_data, progress, &frame);
                mb_frame_release(&frame);
                if (!keep_going) {
                    avsubtitle_free(&sub);
                    av_packet_unref(pkt);
                    ok = false;
                    break;
                }
            }
            avsubtitle_free(&sub);
        }
        av_packet_unref(pkt);
    }

    av_packet_free(&pkt);
    avcodec_free_context(&dec);
    return ok;
}

bool mb_extract_subtitle_track_file(const char *path,
                                    int stream_index,
                                    MBSubtitleExtractCallback callback,
                                    void *user_data,
                                    char *error_buf,
                                    size_t error_buf_len) {
    if (!path || !callback) {
        set_error(error_buf, error_buf_len, "Invalid arguments.");
        return false;
    }

    AVFormatContext *fmt_ctx = NULL;
    int ret = avformat_open_input(&fmt_ctx, path, NULL, NULL);
    if (ret < 0) {
        set_av_error(error_buf, error_buf_len, "Failed to open media file for subtitle extraction", ret);
        return false;
    }

    if (avformat_find_stream_info(fmt_ctx, NULL) < 0) {
        avformat_close_input(&fmt_ctx);
        set_error(error_buf, error_buf_len, "Failed to read stream info.");
        return false;
    }

    double duration = (fmt_ctx->duration != AV_NOPTS_VALUE && fmt_ctx->duration > 0)
        ? (double)fmt_ctx->duration / (double)AV_TIME_BASE
        : 0.0;

    bool ok = extract_subtitle_loop(fmt_ctx, stream_index, false, -1.0, duration, callback, user_data, error_buf, error_buf_len);
    avformat_close_input(&fmt_ctx);
    return ok;
}

bool mb_extract_subtitle_track_bluray(const char *path,
                                      const char *keyfile_path,
                                      int title_index,
                                      int stream_index,
                                      MBSubtitleExtractCallback callback,
                                      void *user_data,
                                      char *error_buf,
                                      size_t error_buf_len) {
    if (!path || !callback) {
        set_error(error_buf, error_buf_len, "Invalid arguments.");
        return false;
    }

    BLURAY *bd = bd_open(path, (keyfile_path && keyfile_path[0] != '\0') ? keyfile_path : NULL);
    if (!bd) {
        set_error(error_buf, error_buf_len, "Failed to open Blu-ray for subtitle extraction.");
        return false;
    }

    uint32_t count = bd_get_titles(bd, TITLES_RELEVANT, 10);
    if (count == 0) count = bd_get_titles(bd, TITLES_ALL, 0);
    if (title_index < 0 || title_index >= (int)count) {
        title_index = bd_get_main_title(bd);
        if (title_index < 0) title_index = 0;
    }

    if (!bd_select_title(bd, (uint32_t)title_index)) {
        bd_close(bd);
        set_error(error_buf, error_buf_len, "Failed to select Blu-ray title.");
        return false;
    }

    double duration = 0.0;
    double base_pts_offset = -1.0;
    BLURAY_TITLE_INFO *ti = bd_get_title_info(bd, (uint32_t)title_index, 0);
    if (ti) {
        duration = (double)ti->duration / 90000.0;
        if (ti->clip_count > 0 && ti->clips) {
            base_pts_offset = (double)ti->clips[0].in_time / 90000.0;
        }
        bd_free_title_info(ti);
    }

    uint8_t *io_buf = (uint8_t *)av_malloc(BD_IO_BUFFER_SIZE);
    AVIOContext *avio = avio_alloc_context(io_buf, BD_IO_BUFFER_SIZE, 0, bd, bd_extract_avio_read, NULL, bd_extract_avio_seek);
    AVFormatContext *fmt_ctx = avformat_alloc_context();
    fmt_ctx->pb = avio;
    fmt_ctx->flags |= AVFMT_FLAG_CUSTOM_IO;

    const AVInputFormat *mpegts_fmt = av_find_input_format("mpegts");
    int ret = avformat_open_input(&fmt_ctx, NULL, mpegts_fmt, NULL);
    if (ret < 0 || avformat_find_stream_info(fmt_ctx, NULL) < 0) {
        if (fmt_ctx) avformat_close_input(&fmt_ctx);
        if (avio) {
            av_freep(&avio->buffer);
            avio_context_free(&avio);
        }
        bd_close(bd);
        set_error(error_buf, error_buf_len, "Failed to demux Blu-ray streams for subtitle extraction.");
        return false;
    }

    bool ok = extract_subtitle_loop(fmt_ctx, stream_index, true, base_pts_offset, duration, callback, user_data, error_buf, error_buf_len);

    avformat_close_input(&fmt_ctx);
    av_freep(&avio->buffer);
    avio_context_free(&avio);
    bd_close(bd);
    return ok;
}

// MARK: - Fast Audio Track Extraction to 16kHz Mono 16-bit PCM WAV (for Whisper STT)

static void write_u32_le(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v & 0xFF);
    p[1] = (uint8_t)((v >> 8) & 0xFF);
    p[2] = (uint8_t)((v >> 16) & 0xFF);
    p[3] = (uint8_t)((v >> 24) & 0xFF);
}

static void write_u16_le(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)(v & 0xFF);
    p[1] = (uint8_t)((v >> 8) & 0xFF);
}

static bool write_wav_header(FILE *fp, uint32_t data_bytes, uint32_t sample_rate, uint16_t channels, uint16_t bits) {
    uint8_t hdr[44];
    memcpy(hdr + 0, "RIFF", 4);
    write_u32_le(hdr + 4, 36 + data_bytes);
    memcpy(hdr + 8, "WAVE", 4);
    memcpy(hdr + 12, "fmt ", 4);
    write_u32_le(hdr + 16, 16);
    write_u16_le(hdr + 20, 1); // PCM
    write_u16_le(hdr + 22, channels);
    write_u32_le(hdr + 24, sample_rate);
    write_u32_le(hdr + 28, sample_rate * channels * (bits / 8));
    write_u16_le(hdr + 32, channels * (bits / 8));
    write_u16_le(hdr + 34, bits);
    memcpy(hdr + 36, "data", 4);
    write_u32_le(hdr + 40, data_bytes);
    return fwrite(hdr, 1, 44, fp) == 44;
}

static bool extract_audio_wav_loop(AVFormatContext *fmt_ctx,
                                   int stream_index,
                                   bool is_bluray,
                                   double base_pts_offset,
                                   double total_duration,
                                   const char *output_wav_path,
                                   double max_seconds,
                                   MBProgressCallback callback,
                                   void *user_data,
                                   char *error_buf,
                                   size_t error_buf_len) {
    if (stream_index < 0 || stream_index >= (int)fmt_ctx->nb_streams) {
        stream_index = av_find_best_stream(fmt_ctx, AVMEDIA_TYPE_AUDIO, -1, -1, NULL, 0);
    }
    if (stream_index < 0 || fmt_ctx->streams[stream_index]->codecpar->codec_type != AVMEDIA_TYPE_AUDIO) {
        set_error(error_buf, error_buf_len, "Selected audio stream not found.");
        return false;
    }

    for (unsigned int i = 0; i < fmt_ctx->nb_streams; i++) {
        if ((int)i != stream_index) {
            fmt_ctx->streams[i]->discard = AVDISCARD_ALL;
        }
    }

    AVStream *aud_st = fmt_ctx->streams[stream_index];
    const AVCodec *codec = avcodec_find_decoder(aud_st->codecpar->codec_id);
    if (!codec) {
        set_error(error_buf, error_buf_len, "Unsupported audio codec.");
        return false;
    }

    AVCodecContext *dec = avcodec_alloc_context3(codec);
    if (!dec || avcodec_parameters_to_context(dec, aud_st->codecpar) < 0 || avcodec_open2(dec, codec, NULL) < 0) {
        if (dec) avcodec_free_context(&dec);
        set_error(error_buf, error_buf_len, "Failed to open audio decoder.");
        return false;
    }

    FILE *fp = fopen(output_wav_path, "wb");
    if (!fp) {
        avcodec_free_context(&dec);
        set_error(error_buf, error_buf_len, "Failed to create output WAV file.");
        return false;
    }

    const int out_rate = 16000;
    write_wav_header(fp, 0, (uint32_t)out_rate, 1, 16);

    AVPacket *pkt = av_packet_alloc();
    AVFrame *frame = av_frame_alloc();
    struct SwrContext *swr = NULL;
    int swr_in_rate = 0;
    enum AVSampleFormat swr_in_fmt = AV_SAMPLE_FMT_NONE;
    AVChannelLayout swr_in_layout;
    memset(&swr_in_layout, 0, sizeof(swr_in_layout));

    uint64_t total_out_samples = 0;
    uint64_t max_out_samples = (max_seconds > 0.0) ? (uint64_t)(max_seconds * (double)out_rate) : 0;
    uint64_t pkt_counter = 0;
    bool ok = true;
    bool reached_limit = false;

    while (av_read_frame(fmt_ctx, pkt) >= 0) {
        pkt_counter++;
        if ((pkt_counter & 0x3FF) == 0 && callback) {
            double prog = 0.0;
            if (max_out_samples > 0) {
                prog = fmin(1.0, (double)total_out_samples / (double)max_out_samples);
            } else if (total_duration > 0.0) {
                prog = fmin(1.0, ((double)total_out_samples / (double)out_rate) / total_duration);
            }
            if (!callback(user_data, prog)) {
                av_packet_unref(pkt);
                ok = false;
                break;
            }
        }

        if (pkt->stream_index != stream_index) {
            av_packet_unref(pkt);
            continue;
        }

        if (avcodec_send_packet(dec, pkt) >= 0) {
            while (avcodec_receive_frame(dec, frame) == 0) {
                AVChannelLayout out_layout = AV_CHANNEL_LAYOUT_MONO;
                bool need_init = (!swr) ||
                                 (swr_in_rate != frame->sample_rate) ||
                                 (swr_in_fmt != (enum AVSampleFormat)frame->format) ||
                                 (av_channel_layout_compare(&swr_in_layout, &frame->ch_layout) != 0);
                if (need_init) {
                    if (swr) swr_free(&swr);
                    av_channel_layout_uninit(&swr_in_layout);
                    AVChannelLayout in_l;
                    if (frame->ch_layout.nb_channels > 0) {
                        av_channel_layout_copy(&in_l, &frame->ch_layout);
                    } else {
                        av_channel_layout_default(&in_l, 2);
                    }
                    if (swr_alloc_set_opts2(&swr,
                                            &out_layout, AV_SAMPLE_FMT_S16, out_rate,
                                            &in_l, (enum AVSampleFormat)frame->format, frame->sample_rate,
                                            0, NULL) < 0 || swr_init(swr) < 0) {
                        av_channel_layout_uninit(&in_l);
                        av_frame_unref(frame);
                        continue;
                    }
                    av_channel_layout_copy(&swr_in_layout, &in_l);
                    av_channel_layout_uninit(&in_l);
                    swr_in_rate = frame->sample_rate;
                    swr_in_fmt = (enum AVSampleFormat)frame->format;
                }

                int out_cap = (int)av_rescale_rnd(
                    swr_get_delay(swr, frame->sample_rate) + frame->nb_samples,
                    out_rate, frame->sample_rate, AV_ROUND_UP
                ) + 32;
                int16_t *out_buf = (int16_t *)malloc((size_t)out_cap * sizeof(int16_t));
                if (out_buf) {
                    uint8_t *out_planes[1] = { (uint8_t *)out_buf };
                    int conv = swr_convert(swr, out_planes, out_cap, (const uint8_t **)frame->extended_data, frame->nb_samples);
                    if (conv > 0) {
                        fwrite(out_buf, sizeof(int16_t), (size_t)conv, fp);
                        total_out_samples += (uint64_t)conv;
                    }
                    free(out_buf);
                }
                av_frame_unref(frame);

                if (max_out_samples > 0 && total_out_samples >= max_out_samples) {
                    reached_limit = true;
                    break;
                }
            }
        }
        av_packet_unref(pkt);
        if (reached_limit) break;
    }

    (void)is_bluray;
    (void)base_pts_offset;

    uint64_t data_bytes64 = total_out_samples * sizeof(int16_t);
    uint32_t data_bytes = (data_bytes64 > 0xFFFFFF00ULL) ? 0xFFFFFF00U : (uint32_t)data_bytes64;
    fseek(fp, 0, SEEK_SET);
    write_wav_header(fp, data_bytes, (uint32_t)out_rate, 1, 16);
    fclose(fp);

    if (swr) swr_free(&swr);
    av_channel_layout_uninit(&swr_in_layout);
    av_frame_free(&frame);
    av_packet_free(&pkt);
    avcodec_free_context(&dec);

    if (!ok) {
        remove(output_wav_path);
        return false;
    }
    if (total_out_samples == 0) {
        remove(output_wav_path);
        set_error(error_buf, error_buf_len, "No audio samples extracted.");
        return false;
    }
    if (callback) callback(user_data, 1.0);
    return true;
}

bool mb_extract_audio_wav_file(const char *path,
                               int stream_index,
                               const char *output_wav_path,
                               double max_seconds,
                               MBProgressCallback callback,
                               void *user_data,
                               char *error_buf,
                               size_t error_buf_len) {
    if (!path || !output_wav_path) {
        set_error(error_buf, error_buf_len, "Invalid arguments.");
        return false;
    }

    AVFormatContext *fmt_ctx = NULL;
    int ret = avformat_open_input(&fmt_ctx, path, NULL, NULL);
    if (ret < 0 || avformat_find_stream_info(fmt_ctx, NULL) < 0) {
        if (fmt_ctx) avformat_close_input(&fmt_ctx);
        set_error(error_buf, error_buf_len, "Failed to open media file for audio extraction.");
        return false;
    }

    double duration = (fmt_ctx->duration != AV_NOPTS_VALUE && fmt_ctx->duration > 0)
        ? (double)fmt_ctx->duration / (double)AV_TIME_BASE
        : 0.0;

    bool ok = extract_audio_wav_loop(fmt_ctx, stream_index, false, -1.0, duration, output_wav_path, max_seconds, callback, user_data, error_buf, error_buf_len);
    avformat_close_input(&fmt_ctx);
    return ok;
}

bool mb_extract_audio_wav_bluray(const char *path,
                                 const char *keyfile_path,
                                 int title_index,
                                 int stream_index,
                                 const char *output_wav_path,
                                 double max_seconds,
                                 MBProgressCallback callback,
                                 void *user_data,
                                 char *error_buf,
                                 size_t error_buf_len) {
    if (!path || !output_wav_path) {
        set_error(error_buf, error_buf_len, "Invalid arguments.");
        return false;
    }

    BLURAY *bd = bd_open(path, (keyfile_path && keyfile_path[0] != '\0') ? keyfile_path : NULL);
    if (!bd) {
        set_error(error_buf, error_buf_len, "Failed to open Blu-ray for audio extraction.");
        return false;
    }

    uint32_t count = bd_get_titles(bd, TITLES_RELEVANT, 10);
    if (count == 0) count = bd_get_titles(bd, TITLES_ALL, 0);
    if (title_index < 0 || title_index >= (int)count) {
        title_index = bd_get_main_title(bd);
        if (title_index < 0) title_index = 0;
    }

    if (!bd_select_title(bd, (uint32_t)title_index)) {
        bd_close(bd);
        set_error(error_buf, error_buf_len, "Failed to select Blu-ray title.");
        return false;
    }

    double duration = 0.0;
    double base_pts_offset = -1.0;
    BLURAY_TITLE_INFO *ti = bd_get_title_info(bd, (uint32_t)title_index, 0);
    if (ti) {
        duration = (double)ti->duration / 90000.0;
        if (ti->clip_count > 0 && ti->clips) {
            base_pts_offset = (double)ti->clips[0].in_time / 90000.0;
        }
        bd_free_title_info(ti);
    }

    uint8_t *io_buf = (uint8_t *)av_malloc(BD_IO_BUFFER_SIZE);
    AVIOContext *avio = avio_alloc_context(io_buf, BD_IO_BUFFER_SIZE, 0, bd, bd_extract_avio_read, NULL, bd_extract_avio_seek);
    AVFormatContext *fmt_ctx = avformat_alloc_context();
    fmt_ctx->pb = avio;
    fmt_ctx->flags |= AVFMT_FLAG_CUSTOM_IO;

    const AVInputFormat *mpegts_fmt = av_find_input_format("mpegts");
    int ret = avformat_open_input(&fmt_ctx, NULL, mpegts_fmt, NULL);
    if (ret < 0 || avformat_find_stream_info(fmt_ctx, NULL) < 0) {
        if (fmt_ctx) avformat_close_input(&fmt_ctx);
        if (avio) {
            av_freep(&avio->buffer);
            avio_context_free(&avio);
        }
        bd_close(bd);
        set_error(error_buf, error_buf_len, "Failed to demux Blu-ray streams for audio extraction.");
        return false;
    }

    bool ok = extract_audio_wav_loop(fmt_ctx, stream_index, true, base_pts_offset, duration, output_wav_path, max_seconds, callback, user_data, error_buf, error_buf_len);

    avformat_close_input(&fmt_ctx);
    av_freep(&avio->buffer);
    avio_context_free(&avio);
    bd_close(bd);
    return ok;
}
