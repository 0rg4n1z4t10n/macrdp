// macrdp: joins two H.264 streams into one, picture by picture.
//
// AVC444 sends each frame as two 4:2:0 pictures (main and auxiliary), and
// clients decode them with one H.264 decoder: main 1, aux 1, main 2, aux 2...
// Encoding both through one encoder session makes every picture predict from
// the other kind of picture before it, which costs nearly a keyframe each
// time. Instead macrdp encodes them in two sessions, where each picture
// predicts from the previous picture of its own kind, and this rewrites the
// two outputs into one valid stream:
//  - the sequence parameter set allows two reference pictures;
//  - the auxiliary stream's picture parameter set gets id 1;
//  - every slice gets the joined stream's frame_num (and picture order count),
//    and P slices name their reference explicitly: the picture two back,
//    which is the previous picture of their own kind;
//  - only a pair of keyframes starts over (IDR); a keyframe in just one of the
//    streams becomes a plain intra picture, so the other stream's references
//    stay valid.
// Only the slice headers change; the coded picture data is copied.
#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct mrdp_h264_join mrdp_h264_join;

typedef enum
{
	MRDP_JOIN_OK,    // both outputs are ready to send
	MRDP_JOIN_WAIT,  // waiting for a pair of keyframes (send nothing)
	MRDP_JOIN_ERROR, // the streams use syntax this cannot rewrite
} mrdp_join_result;

mrdp_h264_join* mrdp_h264_join_new(void);
void mrdp_h264_join_free(mrdp_h264_join* join);

// Starts over: nothing is sent until the next pair of keyframes. Call when a
// pair was not sent (dropped), since later pictures may refer to it.
void mrdp_h264_join_reset(mrdp_h264_join* join);

// Rewrites one frame's two pictures (Annex B, one picture each, parameter
// sets allowed in front). On MRDP_JOIN_OK, *outMain and *outAux are malloc'd
// Annex B buffers for the caller to free, and *keyframe says whether the pair
// starts over. On MRDP_JOIN_ERROR, *error names what was not understood.
mrdp_join_result mrdp_h264_join_pair(mrdp_h264_join* join, const uint8_t* main, size_t mainLen,
                                     const uint8_t* aux, size_t auxLen, uint8_t** outMain,
                                     size_t* outMainLen, uint8_t** outAux, size_t* outAuxLen,
                                     bool* keyframe, const char** error);
