// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#include "encoder.h"

#include <libavcodec/avcodec.h>
#include <libavutil/opt.h>
#include <libavutil/version.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct ovrl_encoder {
    AVCodecContext *context;
    AVFrame *frame;
    AVPacket *packet;
    int64_t pictures;
};

static void fail(char *error, int size, const char *what, int code) {
    char reason[128] = "";
    if (code) av_strerror(code, reason, sizeof reason);
    snprintf(error, size, "%s%s%s", what, code ? ": " : "", reason);
}

/// Applies low-latency defaults per encoder family so each input frame produces an access unit immediately.
static void set_defaults(AVCodecContext *context, const char *name) {
    void *own = context->priv_data;
    if (strstr(name, "nvenc")) {
        av_opt_set(own, "preset", "p1", 0);
        av_opt_set(own, "tune", "ull", 0);
        av_opt_set(own, "rc", "cbr", 0);
        av_opt_set(own, "zerolatency", "1", 0);
        av_opt_set(own, "delay", "0", 0);
        av_opt_set(own, "forced-idr", "1", 0);
    } else if (strstr(name, "videotoolbox")) {
        av_opt_set(own, "realtime", "1", 0);
        av_opt_set(own, "prio_speed", "1", 0);
        av_opt_set(own, "allow_sw", "1", 0);
    } else if (!strcmp(name, "libx264")) {
        av_opt_set(own, "preset", "superfast", 0);
        av_opt_set(own, "tune", "zerolatency", 0);
        av_opt_set(own, "forced-idr", "1", 0);
    } else if (!strcmp(name, "libx265")) {
        av_opt_set(own, "preset", "ultrafast", 0);
        av_opt_set(own, "tune", "zerolatency", 0);
        av_opt_set(own, "forced-idr", "1", 0);
        av_opt_set(own, "x265-params", "log-level=error:repeat-headers=1", 0);
    }
}

ovrl_encoder *ovrl_encoder_open(const char *name, int width, int height, int fps, int64_t bitrate,
                                const char *options, char *error, int error_size) {
    const AVCodec *codec = avcodec_find_encoder_by_name(name);
    if (!codec) {
        fail(error, error_size, "encoder not found in libavcodec", 0);
        return NULL;
    }
    ovrl_encoder *encoder = calloc(1, sizeof *encoder);
    AVCodecContext *context = encoder->context = avcodec_alloc_context3(codec);
    encoder->frame = av_frame_alloc();
    encoder->packet = av_packet_alloc();
    if (!context || !encoder->frame || !encoder->packet) {
        fail(error, error_size, "out of memory", 0);
        ovrl_encoder_close(encoder);
        return NULL;
    }
    context->width = width;
    context->height = height;
    context->time_base = (AVRational){1, fps};
    context->framerate = (AVRational){fps, 1};
    context->pix_fmt = AV_PIX_FMT_YUV420P;
    context->bit_rate = bitrate;
    context->rc_max_rate = bitrate;
    context->rc_buffer_size = (int)(bitrate / 4);
    // Disable periodic keyframes; emit IDR frames only when requested by the client.
    context->gop_size = INT_MAX;
    context->max_b_frames = 0;
    context->flags |= AV_CODEC_FLAG_LOW_DELAY;
    context->color_range = AVCOL_RANGE_MPEG;
    context->colorspace = AVCOL_SPC_BT709;
    context->color_primaries = AVCOL_PRI_BT709;
    context->color_trc = AVCOL_TRC_BT709;
    set_defaults(context, name);
    if (options && *options) {
        char *copy = strdup(options), *rest = copy, *pair;
        while ((pair = strsep(&rest, ","))) {
            char *value = strchr(pair, '=');
            if (!value) continue;
            *value++ = 0;
            if (av_opt_set(context, pair, value, AV_OPT_SEARCH_CHILDREN) < 0)
                fprintf(stderr, "encoder %s: failed to set option %s=%s\n", name, pair, value);
        }
        free(copy);
    }
    int result = avcodec_open2(context, codec, NULL);
    if (result < 0) {
        fail(error, error_size, "avcodec_open2 failed", result);
        ovrl_encoder_close(encoder);
        return NULL;
    }
    encoder->frame->format = context->pix_fmt;
    encoder->frame->width = width;
    encoder->frame->height = height;
    encoder->frame->color_range = context->color_range;
    encoder->frame->colorspace = context->colorspace;
    encoder->frame->color_primaries = context->color_primaries;
    encoder->frame->color_trc = context->color_trc;
    result = av_frame_get_buffer(encoder->frame, 0);
    if (result < 0) {
        fail(error, error_size, "failed to allocate frame buffer", result);
        ovrl_encoder_close(encoder);
        return NULL;
    }
    return encoder;
}

static void copy_plane(uint8_t *to, int to_stride, const uint8_t *from, int from_stride, int width, int height) {
    for (int row = 0; row < height; row++) memcpy(to + (size_t)row * to_stride, from + (size_t)row * from_stride, width);
}

int ovrl_encoder_encode(ovrl_encoder *encoder, const uint8_t *y, int y_stride, const uint8_t *u, int u_stride,
                        const uint8_t *v, int v_stride, int keyframe, const uint8_t **out, int *out_size,
                        int *out_is_keyframe) {
    AVFrame *frame = encoder->frame;
    int result = av_frame_make_writable(frame);
    if (result < 0) return result;
    copy_plane(frame->data[0], frame->linesize[0], y, y_stride, frame->width, frame->height);
    copy_plane(frame->data[1], frame->linesize[1], u, u_stride, frame->width / 2, frame->height / 2);
    copy_plane(frame->data[2], frame->linesize[2], v, v_stride, frame->width / 2, frame->height / 2);
    frame->pts = encoder->pictures++;
    frame->pict_type = keyframe ? AV_PICTURE_TYPE_I : AV_PICTURE_TYPE_NONE;
#if LIBAVUTIL_VERSION_MAJOR >= 58
    if (keyframe) frame->flags |= AV_FRAME_FLAG_KEY;
    else frame->flags &= ~AV_FRAME_FLAG_KEY;
#endif
    result = avcodec_send_frame(encoder->context, frame);
    if (result < 0) return result;
    av_packet_unref(encoder->packet);
    result = avcodec_receive_packet(encoder->context, encoder->packet);
    if (result == AVERROR(EAGAIN)) return 1;
    if (result < 0) return result;
    *out = encoder->packet->data;
    *out_size = encoder->packet->size;
    *out_is_keyframe = (encoder->packet->flags & AV_PKT_FLAG_KEY) != 0;
    return 0;
}

int ovrl_encoder_set_bitrate(ovrl_encoder *encoder, int64_t bitrate) {
    const char *name = encoder->context->codec->name;
    // libavcodec's NVENC and libx264 wrappers check these fields on each frame and reconfigure live.
    if (!strstr(name, "nvenc") && strcmp(name, "libx264")) return 0;
    encoder->context->bit_rate = bitrate;
    encoder->context->rc_max_rate = bitrate;
    encoder->context->rc_buffer_size = (int)(bitrate / 4);
    return 1;
}

void ovrl_encoder_close(ovrl_encoder *encoder) {
    if (!encoder) return;
    avcodec_free_context(&encoder->context);
    av_frame_free(&encoder->frame);
    av_packet_free(&encoder->packet);
    free(encoder);
}
