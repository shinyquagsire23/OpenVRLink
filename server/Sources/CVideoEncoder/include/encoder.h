// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#ifndef OVRL_ENCODER_H
#define OVRL_ENCODER_H

#include <stdint.h>

/// Low-latency H.264/HEVC encoder wrapper around libavcodec. Configured with no B-frames, on-demand
/// keyframes with inline parameter sets, and 8-bit YUV 4:2:0 input (BT.709, MPEG range).
typedef struct ovrl_encoder ovrl_encoder;

/// Opens the libavcodec encoder named `name` (`hevc_nvenc`, `libx264`, ...). `options` is an optional
/// comma-separated list of `key=value` private options applied on top of the low-latency defaults.
/// Returns NULL and writes a description into `error` if the encoder is unavailable or fails to open.
ovrl_encoder *ovrl_encoder_open(const char *name, int width, int height, int fps, int64_t bitrate,
                                const char *options, char *error, int error_size);

/// Encodes one frame. Returns 0 with `*out` and `*out_size` pointing to an Annex B access unit valid
/// until the next call, 1 if the encoder accepted the frame without emitting a packet yet, or a negative
/// AVERROR code on failure.
int ovrl_encoder_encode(ovrl_encoder *encoder, const uint8_t *y, int y_stride, const uint8_t *u, int u_stride,
                        const uint8_t *v, int v_stride, int keyframe, const uint8_t **out, int *out_size,
                        int *out_is_keyframe);

/// Updates the target bitrate for subsequent frames. Returns 1 if the encoder supports live bitrate
/// changes (NVENC and libx264), or 0 if the encoder must be reopened.
int ovrl_encoder_set_bitrate(ovrl_encoder *encoder, int64_t bitrate);

void ovrl_encoder_close(ovrl_encoder *encoder);

#endif
