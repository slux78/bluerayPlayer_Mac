#ifndef MEDIA_BRIDGE_H
#define MEDIA_BRIDGE_H

#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>
#include <CoreVideo/CoreVideo.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct MBBlurayContext MBBlurayContext;
typedef struct MBMediaSession MBMediaSession;

typedef struct {
    bool bluray_detected;
    bool aacs_detected;
    bool aacs_handled;
    int aacs_error_code;
    bool bdplus_detected;
    bool bdplus_handled;
    bool top_menu_supported;
    bool bdj_detected;
    int title_count;
    int main_title_index;
    char disc_name[256];
    char volume_id[128];
} MBDiscInfo;

typedef struct {
    int index;
    uint32_t playlist;
    double duration_seconds;
    int chapter_count;
    int clip_count;
    int audio_stream_count;
    int pg_stream_count;
    char primary_audio_lang[8];
    char audio_langs[128];    // comma-separated audio language codes
    char subtitle_langs[128]; // comma-separated subtitle language codes
} MBTitleInfo;

typedef struct {
    int index;
    double start_seconds;
    double duration_seconds;
} MBChapterInfo;

typedef enum {
    MB_STREAM_VIDEO = 0,
    MB_STREAM_AUDIO = 1,
    MB_STREAM_SUBTITLE_TEXT = 2,
    MB_STREAM_SUBTITLE_BITMAP = 3
} MBStreamKind;

typedef struct {
    int stream_index;
    int pid;
    MBStreamKind kind;
    char language[16];
    char title[128];
    char codec_name[64];
    int width;
    int height;
    int channels;
    int sample_rate;
    bool is_default;
    bool is_forced;
} MBStreamInfo;

typedef enum {
    MB_FRAME_NONE = 0,
    MB_FRAME_VIDEO = 1,
    MB_FRAME_AUDIO = 2,
    MB_FRAME_SUBTITLE_TEXT = 3,
    MB_FRAME_SUBTITLE_BITMAP = 4,
    MB_FRAME_EOF = 5,
    MB_FRAME_ERROR = 6,
    MB_FRAME_PLAYLIST_CHANGED = 7
} MBFrameKind;

typedef enum {
    MB_MENU_KEY_ROOT_MENU = 10,
    MB_MENU_KEY_POPUP = 11,
    MB_MENU_KEY_UP = 12,
    MB_MENU_KEY_DOWN = 13,
    MB_MENU_KEY_LEFT = 14,
    MB_MENU_KEY_RIGHT = 15,
    MB_MENU_KEY_ENTER = 16
} MBMenuKey;

typedef struct {
    MBFrameKind kind;
    double pts_seconds;
    double duration_seconds;

    // Video (retained CVPixelBufferRef; caller must call mb_frame_release)
    CVPixelBufferRef _Nullable pixel_buffer;
    int video_width;
    int video_height;

    // Audio (interleaved or planar float32 PCM @ 48kHz stereo, owned by frame)
    float * _Nullable audio_samples;
    int audio_frame_count;
    int audio_channels;
    int audio_sample_rate;

    // Subtitle text (UTF-8, owned by frame)
    char * _Nullable subtitle_text;
    double subtitle_end_seconds;

    // Subtitle bitmap (RGBA8888 premultiplied/straight, owned by frame)
    uint8_t * _Nullable bitmap_rgba;
    int bitmap_width;
    int bitmap_height;
    int bitmap_x;
    int bitmap_y;
    int canvas_width;
    int canvas_height;
    bool bitmap_clear; // true when PGS clears display
} MBDecodedFrame;

// MARK: - Blu-ray Disc Inspection

/// Opens a Blu-ray disc mount path, BDMV directory, or .iso image.
MBBlurayContext * _Nullable mb_bluray_open(const char * _Nonnull path,
                                           const char * _Nullable keyfile_path,
                                           char * _Nullable error_buf,
                                           size_t error_buf_len);

void mb_bluray_close(MBBlurayContext * _Nullable bd);

bool mb_bluray_get_disc_info(MBBlurayContext * _Nonnull bd, MBDiscInfo * _Nonnull out_info);

int mb_bluray_get_title_count(MBBlurayContext * _Nonnull bd);

bool mb_bluray_get_title_info(MBBlurayContext * _Nonnull bd,
                              int title_index,
                              MBTitleInfo * _Nonnull out_info);

int mb_bluray_get_chapters(MBBlurayContext * _Nonnull bd,
                           int title_index,
                           MBChapterInfo * _Nonnull out_chapters,
                           int max_chapters);

// MARK: - Unified Playback Session (File or Blu-ray Title)

/// Opens a standard media file (MKV, M2TS, MP4, MOV, TS, etc.)
MBMediaSession * _Nullable mb_session_open_file(const char * _Nonnull path,
                                                bool enable_hw_decode,
                                                char * _Nullable error_buf,
                                                size_t error_buf_len);

/// Opens a specific title on a Blu-ray disc / BDMV folder / ISO image.
MBMediaSession * _Nullable mb_session_open_bluray_title(const char * _Nonnull path,
                                                        const char * _Nullable keyfile_path,
                                                        int title_index,
                                                        bool enable_hw_decode,
                                                        char * _Nullable error_buf,
                                                        size_t error_buf_len);

/// Opens a Blu-ray disc / BDMV folder / ISO in native HDMV Interactive Menu navigation mode.
MBMediaSession * _Nullable mb_session_open_bluray_menu(const char * _Nonnull path,
                                                       const char * _Nullable keyfile_path,
                                                       bool enable_hw_decode,
                                                       char * _Nullable error_buf,
                                                       size_t error_buf_len);

void mb_session_close(MBMediaSession * _Nullable session);

// MARK: - Blu-ray Interactive Menu Navigation Controls

bool mb_session_is_menu_mode(MBMediaSession * _Nonnull session);
bool mb_session_is_menu_visible(MBMediaSession * _Nonnull session);
bool mb_session_is_popup_available(MBMediaSession * _Nonnull session);
int  mb_session_get_current_playlist(MBMediaSession * _Nonnull session);
bool mb_session_send_menu_key(MBMediaSession * _Nonnull session, MBMenuKey key);
bool mb_session_menu_mouse_move(MBMediaSession * _Nonnull session, int x, int y);
bool mb_session_menu_mouse_click(MBMediaSession * _Nonnull session, int x, int y);
bool mb_session_call_top_menu(MBMediaSession * _Nonnull session);
/// Signals navigation read loop to wake up immediately before closing.
void mb_session_request_stop(MBMediaSession * _Nonnull session);

/// Polls latest HDMV Interactive Graphics (IG) RGBA menu overlay if updated since last poll.
/// If this returns true and *out_rgba != NULL, caller must free(*out_rgba).
bool mb_session_poll_menu_overlay(MBMediaSession * _Nonnull session,
                                  uint8_t * _Nullable * _Nonnull out_rgba,
                                  int * _Nonnull out_width,
                                  int * _Nonnull out_height,
                                  bool * _Nonnull out_visible);

double mb_session_get_duration(MBMediaSession * _Nonnull session);
double mb_session_get_fps(MBMediaSession * _Nonnull session);
int mb_session_get_video_width(MBMediaSession * _Nonnull session);
int mb_session_get_video_height(MBMediaSession * _Nonnull session);

int mb_session_get_stream_count(MBMediaSession * _Nonnull session);
bool mb_session_get_stream_info(MBMediaSession * _Nonnull session,
                                int list_index,
                                MBStreamInfo * _Nonnull out_info);

int mb_session_get_active_audio_stream(MBMediaSession * _Nonnull session);
int mb_session_get_active_subtitle_stream(MBMediaSession * _Nonnull session);

bool mb_session_select_audio_stream(MBMediaSession * _Nonnull session, int stream_index);
/// Pass stream_index = -1 to disable embedded subtitle decoding.
bool mb_session_select_subtitle_stream(MBMediaSession * _Nonnull session, int stream_index);

/// Seeks to timestamp in seconds.
bool mb_session_seek(MBMediaSession * _Nonnull session, double seconds);

/// Reads and decodes the next video, audio, or subtitle frame.
/// Caller MUST call mb_frame_release(&frame) when done.
MBFrameKind mb_session_read_next_frame(MBMediaSession * _Nonnull session,
                                       MBDecodedFrame * _Nonnull out_frame);

void mb_frame_release(MBDecodedFrame * _Nonnull frame);

// MARK: - Fast Offline Subtitle Track Extraction (for Pre-Translation)

typedef bool (*MBSubtitleExtractCallback)(void * _Nullable user_data,
                                          double progress_fraction,
                                          const MBDecodedFrame * _Nonnull subtitle_frame);

/// Scans only subtitle packets from a media file or Blu-ray title without decoding video/audio.
/// Return false from callback to cancel early.
bool mb_extract_subtitle_track_file(const char * _Nonnull path,
                                    int stream_index,
                                    MBSubtitleExtractCallback _Nonnull callback,
                                    void * _Nullable user_data,
                                    char * _Nullable error_buf,
                                    size_t error_buf_len);

bool mb_extract_subtitle_track_bluray(const char * _Nonnull path,
                                      const char * _Nullable keyfile_path,
                                      int title_index,
                                      int stream_index,
                                      MBSubtitleExtractCallback _Nonnull callback,
                                      void * _Nullable user_data,
                                      char * _Nullable error_buf,
                                      size_t error_buf_len);

// MARK: - Fast Audio Track Extraction to 16kHz Mono WAV (for Speech-to-Text / Whisper)

typedef bool (*MBProgressCallback)(void * _Nullable user_data, double progress_fraction);

/// Extracts a single audio stream from a media file to a 16kHz mono 16-bit PCM WAV file (skipping video decode).
/// Pass `max_seconds <= 0` for the entire track. Return false from callback to cancel.
bool mb_extract_audio_wav_file(const char * _Nonnull path,
                               int stream_index,
                               const char * _Nonnull output_wav_path,
                               double max_seconds,
                               MBProgressCallback _Nullable callback,
                               void * _Nullable user_data,
                               char * _Nullable error_buf,
                               size_t error_buf_len);

/// Extracts a single audio stream from a Blu-ray title to a 16kHz mono 16-bit PCM WAV file.
bool mb_extract_audio_wav_bluray(const char * _Nonnull path,
                                 const char * _Nullable keyfile_path,
                                 int title_index,
                                 int stream_index,
                                 const char * _Nonnull output_wav_path,
                                 double max_seconds,
                                 MBProgressCallback _Nullable callback,
                                 void * _Nullable user_data,
                                 char * _Nullable error_buf,
                                 size_t error_buf_len);

#ifdef __cplusplus
}
#endif

#endif /* MEDIA_BRIDGE_H */
