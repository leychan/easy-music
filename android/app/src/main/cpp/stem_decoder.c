#include <jni.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define STB_VORBIS_HEADER_ONLY
#include "third_party/stb_vorbis.c"

/* 只保留解码与重采样能力，关闭音频设备、引擎、编码和线程，控制 .so 体积。 */
#define MA_NO_DEVICE_IO
#define MA_NO_THREADING
#define MA_NO_ENCODING
#define MA_NO_ENGINE
#define MA_NO_NODE_GRAPH
#define MA_NO_GENERATION
#define MA_NO_RESOURCE_MANAGER
#define MINIAUDIO_IMPLEMENTATION
#include "third_party/miniaudio.h"

#undef STB_VORBIS_HEADER_ONLY
#include "third_party/stb_vorbis.c"

enum {
    STEM_DECODE_UNSUPPORTED = -1,
    STEM_DECODE_ERROR = -2,
    STEM_DECODE_TOO_LONG = -3,
    STEM_DECODE_CANCELLED = -4,
};

/* 判断 4 字节是否为合法 MP3 帧头，显式排除 layer=00（AAC ADTS 同步头）。 */
static int is_valid_mp3_frame_header(const uint8_t h[4]) {
    if (h[0] != 0xFF || (h[1] & 0xE0) != 0xE0) return 0;
    const uint8_t version = (h[1] >> 3) & 0x03;
    const uint8_t layer = (h[1] >> 1) & 0x03;
    const uint8_t bitrate = (h[2] >> 4) & 0x0F;
    const uint8_t sample_rate = (h[2] >> 2) & 0x03;
    return version != 0x01 && layer != 0x00 && bitrate != 0x0F && sample_rate != 0x03;
}

/* 通过容器魔数识别格式，避免把 M4A/AAC/Ogg Opus 误判给 MP3 或 Vorbis 解码器。 */
static ma_encoding_format sniff_encoding_format(const char* path, int* format_code_out) {
    *format_code_out = 0;
    FILE* file = fopen(path, "rb");
    if (file == NULL) {
        return ma_encoding_format_unknown;
    }

    uint8_t header[128];
    size_t read_bytes = fread(header, 1, sizeof(header), file);
    if (read_bytes < 12) {
        fclose(file);
        return ma_encoding_format_unknown;
    }

    /* Ogg 容器内可能是 Vorbis、Opus 或 FLAC，这里仅匹配明确包含 Vorbis 识别头的流。 */
    if (memcmp(header, "OggS", 4) == 0) {
        static const uint8_t vorbis_sig[7] = {0x01, 'v', 'o', 'r', 'b', 'i', 's'};
        for (size_t i = 4; i + sizeof(vorbis_sig) <= read_bytes; ++i) {
            if (memcmp(header + i, vorbis_sig, sizeof(vorbis_sig)) == 0) {
                fclose(file);
                *format_code_out = 1;
                return ma_encoding_format_vorbis;
            }
        }
        fclose(file);
        return ma_encoding_format_unknown;
    }

    if (memcmp(header, "fLaC", 4) == 0) {
        fclose(file);
        *format_code_out = 2;
        return ma_encoding_format_flac;
    }

    if (memcmp(header, "RIFF", 4) == 0 && memcmp(header + 8, "WAVE", 4) == 0) {
        fclose(file);
        *format_code_out = 3;
        return ma_encoding_format_wav;
    }

    /* 跳过 MP3/FLAC 前置 ID3v2 标签，再检查真正的音频帧头。 */
    if (memcmp(header, "ID3", 3) == 0 &&
        (header[6] & 0x80) == 0 && (header[7] & 0x80) == 0 &&
        (header[8] & 0x80) == 0 && (header[9] & 0x80) == 0) {
        uint64_t tag_size = ((uint64_t)(header[6] & 0x7F) << 21) |
                            ((uint64_t)(header[7] & 0x7F) << 14) |
                            ((uint64_t)(header[8] & 0x7F) << 7) |
                            (uint64_t)(header[9] & 0x7F);
        uint64_t offset = 10 + tag_size + ((header[5] & 0x10) ? 10 : 0);
        if (fseeko(file, (off_t)offset, SEEK_SET) == 0) {
            uint8_t probe[4096];
            size_t probe_len = fread(probe, 1, sizeof(probe), file);
            size_t pos = 0;
            while (pos < probe_len && probe[pos] == 0x00) {
                pos++;
            }
            if (pos + 4 <= probe_len) {
                if (memcmp(probe + pos, "fLaC", 4) == 0) {
                    fclose(file);
                    *format_code_out = 2;
                    return ma_encoding_format_flac;
                }
                if (is_valid_mp3_frame_header(probe + pos)) {
                    fclose(file);
                    *format_code_out = 4;
                    return ma_encoding_format_mp3;
                }
            }
        }
        fclose(file);
        return ma_encoding_format_unknown;
    }

    if (is_valid_mp3_frame_header(header)) {
        fclose(file);
        *format_code_out = 4;
        return ma_encoding_format_mp3;
    }

    fclose(file);
    return ma_encoding_format_unknown;
}

static int is_cancelled(JNIEnv* env, jobject cancelled_flag, jmethodID get_method) {
    if (cancelled_flag == NULL || get_method == NULL) return 0;
    jboolean value = (*env)->CallBooleanMethod(env, cancelled_flag, get_method);
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
        return 1;
    }
    return value == JNI_TRUE;
}

/*
 * 将常见格式（Vorbis/FLAC/WAV/MP3）直接在进程内解码并重采样为 44.1 kHz 16-bit 立体声 PCM 文件。
 * 返回值：
 *   > 0 : 输出总帧数
 *   -1  : 不支持的格式或多声道，交由 MediaCodec 回退处理
 *   -2  : 解码或写入失败，交由 MediaCodec 回退处理
 *   -3  : 超出最大帧数上限
 *   -4  : 任务已取消
 */
JNIEXPORT jlong JNICALL
Java_dev_easymusic_easy_1music_StemNativeDecoder_nativeDecodeToPcm(
    JNIEnv* env,
    jclass clazz,
    jstring j_input_path,
    jstring j_output_path,
    jint target_sample_rate,
    jlong max_frames,
    jobject cancelled_flag,
    jintArray j_meta_out
) {
    (void)clazz;
    if (j_input_path == NULL || j_output_path == NULL || target_sample_rate <= 0 || max_frames <= 0) {
        return STEM_DECODE_ERROR;
    }

    const char* input_path = (*env)->GetStringUTFChars(env, j_input_path, NULL);
    const char* output_path = (*env)->GetStringUTFChars(env, j_output_path, NULL);
    if (input_path == NULL || output_path == NULL) {
        if (input_path != NULL) (*env)->ReleaseStringUTFChars(env, j_input_path, input_path);
        if (output_path != NULL) (*env)->ReleaseStringUTFChars(env, j_output_path, output_path);
        return STEM_DECODE_ERROR;
    }

    jmethodID get_method = NULL;
    if (cancelled_flag != NULL) {
        jclass flag_class = (*env)->GetObjectClass(env, cancelled_flag);
        if (flag_class != NULL) {
            get_method = (*env)->GetMethodID(env, flag_class, "get", "()Z");
            (*env)->DeleteLocalRef(env, flag_class);
        }
    }

    jlong result_code = STEM_DECODE_UNSUPPORTED;
    int format_code = 0;
    ma_encoding_format encoding = sniff_encoding_format(input_path, &format_code);
    if (encoding == ma_encoding_format_unknown) {
        goto cleanup_strings;
    }

    ma_decoder_config config = ma_decoder_config_init(ma_format_s16, 2, (ma_uint32)target_sample_rate);
    config.encodingFormat = encoding;

    ma_decoder decoder;
    if (ma_decoder_init_file(input_path, &config, &decoder) != MA_SUCCESS) {
        result_code = STEM_DECODE_UNSUPPORTED;
        goto cleanup_strings;
    }

    /* 保持与原有校验一致：只接受单声道或立体声输入，其余交给回退链路报错或处理。 */
    if (decoder.converter.channelsIn < 1 || decoder.converter.channelsIn > 2 || decoder.converter.sampleRateIn == 0) {
        ma_decoder_uninit(&decoder);
        result_code = STEM_DECODE_UNSUPPORTED;
        goto cleanup_strings;
    }

    if (j_meta_out != NULL && (*env)->GetArrayLength(env, j_meta_out) >= 3) {
        jint meta[3] = {
            (jint)format_code,
            (jint)decoder.converter.sampleRateIn,
            (jint)decoder.converter.channelsIn,
        };
        (*env)->SetIntArrayRegion(env, j_meta_out, 0, 3, meta);
    }

    FILE* out = fopen(output_path, "wb");
    if (out == NULL) {
        ma_decoder_uninit(&decoder);
        result_code = STEM_DECODE_ERROR;
        goto cleanup_strings;
    }

    char* io_buf = (char*)malloc(256 * 1024);
    if (io_buf != NULL) {
        setvbuf(out, io_buf, _IOFBF, 256 * 1024);
    }

    /* 每次解 16384 帧（64 KB 立体声 S16），兼顾缓存局部性与取消响应速度。 */
    const ma_uint64 chunk_frames = 16384;
    int16_t* pcm_buf = (int16_t*)malloc((size_t)(chunk_frames * 2 * sizeof(int16_t)));
    if (pcm_buf == NULL) {
        fclose(out);
        free(io_buf);
        ma_decoder_uninit(&decoder);
        result_code = STEM_DECODE_ERROR;
        goto cleanup_strings;
    }

    uint64_t total_frames = 0;
    uint32_t iterations = 0;
    int failed = 0;

    while (1) {
        if ((iterations++ & 3u) == 0u && is_cancelled(env, cancelled_flag, get_method)) {
            result_code = STEM_DECODE_CANCELLED;
            failed = 1;
            break;
        }
        ma_uint64 frames_read = 0;
        ma_result read_res = ma_decoder_read_pcm_frames(&decoder, pcm_buf, chunk_frames, &frames_read);
        if (frames_read > 0) {
            if (total_frames + frames_read > (uint64_t)max_frames) {
                result_code = STEM_DECODE_TOO_LONG;
                failed = 1;
                break;
            }
            if (fwrite(pcm_buf, 4, (size_t)frames_read, out) != (size_t)frames_read) {
                result_code = STEM_DECODE_ERROR;
                failed = 1;
                break;
            }
            total_frames += frames_read;
        }
        if (read_res == MA_AT_END || frames_read == 0) {
            break;
        }
        if (read_res != MA_SUCCESS) {
            result_code = STEM_DECODE_ERROR;
            failed = 1;
            break;
        }
    }

    if (!failed && fflush(out) != 0) {
        result_code = STEM_DECODE_ERROR;
        failed = 1;
    }
    fclose(out);
    free(pcm_buf);
    free(io_buf);
    ma_decoder_uninit(&decoder);

    if (!failed) {
        result_code = total_frames > 0 ? (jlong)total_frames : STEM_DECODE_ERROR;
    }

cleanup_strings:
    (*env)->ReleaseStringUTFChars(env, j_input_path, input_path);
    (*env)->ReleaseStringUTFChars(env, j_output_path, output_path);
    return result_code;
}
